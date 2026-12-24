//! The image worker against the real libraries, and the sandbox against the real kernel (`zig build test-image`).
//! The worker and the probe are separate programs that the build makes: nothing here links a C library, so
//! a worker that is killed, or a library that is missing, fails a test and not this test program.
const std = @import("std");
const Io = std.Io;
const options = @import("worker_options");
const protocol = @import("protocol.zig");
const strip = @import("strip.zig");

const testing = std.testing;
const gpa = testing.allocator;

const jpeg = @embedFile("testdata/exif-gps.jpg");
const jpeg_progressive = @embedFile("testdata/progressive.jpg");
const jpeg_cmyk = @embedFile("testdata/cmyk.jpg");
const png = @embedFile("testdata/text-exif.png");
const png_interlaced = @embedFile("testdata/interlaced-alpha.png");
const gif = @embedFile("testdata/two-frames.gif");
const png_oriented = @embedFile("testdata/orient8.png");

const Run = struct {
    term: std.process.Child.Term,
    out: []u8,

    fn deinit(r: Run) void {
        gpa.free(r.out);
    }
    fn status(r: Run) u8 {
        return if (r.out.len > 0) r.out[0] else 255;
    }
    /// The thumbnail of a reply that says success.
    fn body(r: Run) ![]const u8 {
        try testing.expectEqual(@as(u8, 0), r.status());
        try testing.expectEqual(@as(usize, r.out.len - 5), std.mem.readInt(u32, r.out[1..5], .big));
        return r.out[5..];
    }
};

/// Starts the program with an empty environment and `input` on its standard input.
fn spawn(argv: []const []const u8, input: []const u8) !Run {
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var child = try std.process.spawn(testing.io, .{ .argv = argv, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
    child.stdin.?.writeStreamingAll(testing.io, input) catch {};
    child.stdin.?.close(testing.io);
    child.stdin = null;
    var buf: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(testing.io, &buf);
    const out = try reader.interface.allocRemaining(gpa, .limited(1 << 20));
    errdefer gpa.free(out);
    return .{ .term = try child.wait(testing.io), .out = out };
}

fn work(input: []const u8) !Run {
    return spawn(&.{options.worker_path}, input);
}

fn expectStatus(want: protocol.Status, input: []const u8) !void {
    const r = try work(input);
    defer r.deinit();
    try testing.expectEqual(@backingInt(want), r.status());
    try testing.expectEqual(@as(usize, 5), r.out.len);
    try testing.expect(r.term == .exited and r.term.exited == 1);
}

// ---- reading a thumbnail back ---------------------------------------------------------------------------

/// The pixels of a PNG made by the worker: 8 bit RGBA, not interlaced (what `encodePng` writes).
fn pngPixels(png_bytes: []const u8) ![]u8 {
    try testing.expect(std.mem.startsWith(u8, png_bytes, "\x89PNG\r\n\x1A\n"));
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    var pos: usize = 8;
    while (pos + 8 <= png_bytes.len) {
        const len = std.mem.readInt(u32, png_bytes[pos..][0..4], .big);
        const kind = png_bytes[pos + 4 ..][0..4];
        const data = png_bytes[pos + 8 ..][0..len];
        if (std.mem.eql(u8, kind, "IHDR")) {
            try testing.expectEqual(@as(u32, 128), std.mem.readInt(u32, data[0..4], .big));
            try testing.expectEqual(@as(u32, 128), std.mem.readInt(u32, data[4..8], .big));
            try testing.expectEqualSlices(u8, &.{ 8, 6, 0, 0, 0 }, data[8..13]); // 8 bit, RGBA, plain
        } else if (std.mem.eql(u8, kind, "IDAT")) try idat.appendSlice(gpa, data);
        pos += 12 + len;
    }
    var in: Io.Reader = .fixed(idat.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&in, .zlib, &window);
    const raw = try inflate.reader.allocRemaining(gpa, .limited(128 * 129 * 4));
    defer gpa.free(raw);
    try testing.expectEqual(@as(usize, 128 * (1 + 128 * 4)), raw.len);
    const px = try gpa.alloc(u8, 128 * 128 * 4);
    errdefer gpa.free(px);
    // Undo the row filters.
    const stride = 128 * 4;
    for (0..128) |y| {
        const f = raw[y * (stride + 1)];
        const line = raw[y * (stride + 1) + 1 ..][0..stride];
        const out = px[y * stride ..][0..stride];
        const up = if (y > 0) px[(y - 1) * stride ..][0..stride] else null;
        for (0..stride) |i| {
            const a: u8 = if (i >= 4) out[i - 4] else 0;
            const b: u8 = if (up) |u| u[i] else 0;
            const c: u8 = if (up != null and i >= 4) up.?[i - 4] else 0;
            out[i] = line[i] +% switch (f) {
                0 => 0,
                1 => a,
                2 => b,
                3 => @as(u8, @intCast((@as(u16, a) + b) / 2)),
                4 => paeth(a, b, c),
                else => return error.BadFilter,
            };
        }
    }
    return px;
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i32, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
}

fn pixel(px: []const u8, x: usize, y: usize) [4]u8 {
    return px[(y * 128 + x) * 4 ..][0..4].*;
}

/// Where a JPEG says its size is: the SOF0 or SOF2 segment.
fn jpegSize(bytes: []const u8) !struct { w: u16, h: u16 } {
    var i: usize = 2;
    while (i + 9 < bytes.len) {
        try testing.expectEqual(@as(u8, 0xFF), bytes[i]);
        const m = bytes[i + 1];
        const len = std.mem.readInt(u16, bytes[i + 2 ..][0..2], .big);
        if (m == 0xC0 or m == 0xC2) return .{ .h = std.mem.readInt(u16, bytes[i + 5 ..][0..2], .big), .w = std.mem.readInt(u16, bytes[i + 7 ..][0..2], .big) };
        i += 2 + len;
    }
    return error.NoSof;
}

fn expectWellFormed(kind: strip.Kind, bytes: []const u8) !void {
    var r: Io.Reader = .fixed(bytes);
    var sink: Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    try strip.strip(gpa, kind, &r, &sink.writer);
}

// ---- tests ---------------------------------------------------------------------------------------------

test "a JPEG gives a 128 x 128 JPEG that keeps no metadata" {
    const r = try work(jpeg);
    defer r.deinit();
    const t = try r.body();
    try testing.expect(std.mem.startsWith(u8, t, "\xFF\xD8\xFF"));
    const size = try jpegSize(t);
    try testing.expectEqual(@as(u16, 128), size.w);
    try testing.expectEqual(@as(u16, 128), size.h);
    try expectWellFormed(.jpeg, t);
    try testing.expect(std.mem.indexOf(u8, t, "zup-test-camera") == null);
    try testing.expect(t.len < protocol.max_output);
}

test "a progressive JPEG is taken, at a reduced size" {
    const r = try work(jpeg_progressive);
    defer r.deinit();
    const size = try jpegSize(try r.body());
    try testing.expectEqual(@as(u16, 128), size.w);
}

test "a PNG gives a 128 x 128 PNG with the picture of the original" {
    const r = try work(png);
    defer r.deinit();
    const px = try pngPixels(try r.body());
    defer gpa.free(px);
    // The original is a 32 x 32 gradient (red grows to the right, green downward, see the fixture's maker) with
    // Orientation 6, so it is shown turned a quarter clockwise: its dark top left corner is at the top right.
    const dark = pixel(px, 127, 0);
    const bright = pixel(px, 0, 127);
    try testing.expect(dark[0] < 16 and dark[1] < 16);
    try testing.expect(bright[0] > 230 and bright[1] > 230);
    try testing.expectEqual(@as(u8, 255), dark[3]);
}

test "a PNG with an Orientation gives a thumbnail turned as a browser shows the picture" {
    // 64 x 32, red on the left and blue on the right, Orientation 8: shown turned a quarter counterclockwise, so the
    // red is at the bottom and the blue at the top.
    const r = try work(png_oriented);
    defer r.deinit();
    const px = try pngPixels(try r.body());
    defer gpa.free(px);
    const top = pixel(px, 32, 10);
    const bottom = pixel(px, 32, 118);
    try testing.expect(top[2] > 230 and top[0] < 20);
    try testing.expect(bottom[0] > 230 and bottom[2] < 20);
}

test "an interlaced PNG with an alpha channel keeps its transparency" {
    const r = try work(png_interlaced);
    defer r.deinit();
    const px = try pngPixels(try r.body());
    defer gpa.free(px);
    // 60 % alpha over the whole picture (`gradient:red-blue`).
    const a = pixel(px, 64, 64)[3];
    try testing.expect(a >= 150 and a <= 156);
    try testing.expect(pixel(px, 64, 5)[0] > pixel(px, 64, 120)[0]); // the gradient runs from red (top) to blue
}

test "a GIF gives a PNG of its first picture only, its transparent colour transparent" {
    const r = try work(gif);
    defer r.deinit();
    const px = try pngPixels(try r.body());
    defer gpa.free(px);
    // 60 x 40: the centred 40 x 40 square is x 10..50. Colour 0 is transparent; a 20 x 20 square of colour 1
    // (red) sits at x 20..40, y 10..30 of the frame, i.e. at x 10..30, y 10..30 of the square, which is the
    // output's x 32..96, y 32..96. The second frame has green there.
    try testing.expectEqual(@as(u8, 0), pixel(px, 127, 2)[3]); // the corner: transparent
    try testing.expectEqual(@as(u8, 0), pixel(px, 5, 64)[3]);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, &pixel(px, 64, 64)); // red: the first frame, not green
}

test "pictures the worker cannot or will not take say why" {
    try expectStatus(.unsupported, jpeg_cmyk);
    try expectStatus(.bad_image, "");
    try expectStatus(.bad_image, "not a picture at all");
    try expectStatus(.bad_image, jpeg[0 .. jpeg.len / 2]);
    try expectStatus(.bad_image, png[0 .. png.len / 2]);
    try expectStatus(.bad_image, gif[0 .. gif.len / 2]);
    try expectStatus(.bad_image, "\xFF\xD8\xFF");
    try expectStatus(.bad_image, "GIF89a");
}

/// The signature, an IHDR that says `w` x `h` (8 bit RGB), a small IDAT and IEND: no picture data to speak of.
fn pngHeader(w: u32, h: u32) [8 + 25 + 16 + 12]u8 {
    var b: [8 + 25 + 16 + 12]u8 = undefined;
    @memcpy(b[0..8], "\x89PNG\r\n\x1A\n");
    std.mem.writeInt(u32, b[8..12], 13, .big);
    @memcpy(b[12..16], "IHDR");
    std.mem.writeInt(u32, b[16..20], w, .big);
    std.mem.writeInt(u32, b[20..24], h, .big);
    @memcpy(b[24..29], &[_]u8{ 8, 2, 0, 0, 0 });
    std.mem.writeInt(u32, b[29..33], std.hash.Crc32.hash(b[12..29]), .big);
    std.mem.writeInt(u32, b[33..37], 4, .big);
    @memcpy(b[37..41], "IDAT");
    @memcpy(b[41..45], "\x00\x00\x00\x00");
    std.mem.writeInt(u32, b[45..49], std.hash.Crc32.hash(b[37..45]), .big);
    @memcpy(b[49..61], "\x00\x00\x00\x00IEND\xAE\x42\x60\x82");
    return b;
}

test "a picture with too many pixels is turned away before it is decoded" {
    // Headers only: 40000 x 40000 would be 1.6 Gpx. A decoder that tried would die of the memory limit,
    // not answer `too_large`.
    try expectStatus(.too_large, &pngHeader(40000, 40000));
    try expectStatus(.too_large, &pngHeader(6325, 6325)); // 40.01 Mpx: one pixel row over
    var g: [14]u8 = undefined;
    @memcpy(g[0..6], "GIF89a");
    std.mem.writeInt(u16, g[6..8], 40000, .little);
    std.mem.writeInt(u16, g[8..10], 40000, .little);
    @memcpy(g[10..14], "\x00\x00\x00;");
    try expectStatus(.too_large, &g);
}

test "an input over 32 MiB is turned away" {
    const big = try gpa.alloc(u8, protocol.max_input + 1);
    defer gpa.free(big);
    @memset(big, 0);
    @memcpy(big[0..3], "\xFF\xD8\xFF");
    try expectStatus(.too_large, big);
}

test "the same picture always gives the same thumbnail" {
    const a = try work(png);
    defer a.deinit();
    const b = try work(png);
    defer b.deinit();
    try testing.expectEqualSlices(u8, a.out, b.out);
}

// ---- the sandbox -----------------------------------------------------------------------------------

fn probe(mode: []const u8, action: []const u8) !Run {
    return spawn(&.{ options.probe_path, mode, action }, "");
}

test "the sandbox kills the process at once for what the worker never does" {
    for ([_][]const u8{ "open", "socket", "fork", "clone", "execve", "kill", "ptrace" }) |action| {
        // The same action, unconfined, goes through: the sandbox is what stops it.
        const free = try probe("unconfined", action);
        defer free.deinit();
        try testing.expect(free.term == .exited and free.term.exited == 0);
        const r = try probe("confined", action);
        defer r.deinit();
        // SECCOMP_RET_KILL_PROCESS ends the process with SIGSYS, not SIGKILL.
        try testing.expect(r.term == .signal);
        try testing.expectEqual(std.posix.SIG.SYS, r.term.signal);
    }
}

test "a process that asks for nothing is let alone by the sandbox" {
    const r = try probe("confined", "nothing");
    defer r.deinit();
    try testing.expect(r.term == .exited and r.term.exited == 0);
}

test "a process without a sandbox can write to a descriptor it inherited, a sandboxed one cannot" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    const file = try std.fmt.allocPrint(gpa, "{s}/fd3", .{dir});
    defer gpa.free(file);
    const script = try std.fmt.allocPrint(gpa, "exec \"$0\" \"$@\" 3>'{s}'", .{file});
    defer gpa.free(script);
    for ([_]struct { mode: []const u8, bytes: u64 }{ .{ .mode = "unconfined", .bytes = 1 }, .{ .mode = "confined", .bytes = 0 } }) |c| {
        tmp.dir.deleteFile(testing.io, "fd3") catch {};
        const r = try spawn(&.{ "/bin/sh", "-c", script, options.probe_path, c.mode, "write3" }, "");
        defer r.deinit();
        try testing.expect(r.term == .exited and r.term.exited == 0);
        const st = try tmp.dir.statFile(testing.io, "fd3", .{});
        try testing.expectEqual(c.bytes, st.size);
    }
}
