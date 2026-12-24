//! Removes metadata (EXIF, XMP, comments, ...) from JPEG and PNG files without decoding them
//! (spec 3a, section 3). The output keeps every byte of the picture data: only the segments
//! and chunks that carry no picture are left out. Streaming; the only buffer that grows is one
//! EXIF block (at most 64 KiB), read to find the Orientation.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Kind = enum { jpeg, png };

const jpeg_magic = [_]u8{ 0xFF, 0xD8, 0xFF };
const png_magic = [_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };

/// What the first bytes of a file say it is; null for anything else (including GIF and WebP).
pub fn detect(head: []const u8) ?Kind {
    if (std.mem.startsWith(u8, head, &png_magic)) return .png;
    if (std.mem.startsWith(u8, head, &jpeg_magic)) return .jpeg;
    return null;
}

/// `Malformed`: the structure cannot be walked (truncated, a length that overruns the file,
/// a missing IHDR/IEND/EOI, an unknown critical chunk). Nothing about the picture is checked.
pub const Error = error{ Malformed, ReadFailed, WriteFailed, OutOfMemory };

/// Copies `r` to `w` without the metadata, then flushes `w`. `kind` comes from `detect`.
pub fn strip(gpa: Allocator, kind: Kind, r: *Io.Reader, w: *Io.Writer) Error!void {
    switch (kind) {
        .jpeg => try stripJpeg(gpa, r, w),
        .png => try stripPng(gpa, r, w),
    }
    try w.flush();
}

fn readErr(e: Io.Reader.Error) Error {
    return switch (e) {
        error.EndOfStream => error.Malformed,
        error.ReadFailed => error.ReadFailed,
    };
}

fn streamErr(e: Io.Reader.StreamError) Error {
    return switch (e) {
        error.EndOfStream => error.Malformed,
        error.ReadFailed => error.ReadFailed,
        error.WriteFailed => error.WriteFailed,
    };
}

fn peekN(r: *Io.Reader, n: usize) Error![]u8 {
    return r.peek(n) catch |e| return readErr(e);
}

/// Copies exactly `n` bytes.
fn copyN(r: *Io.Reader, w: *Io.Writer, n: u64) Error!void {
    r.streamExact64(w, n) catch |e| return streamErr(e);
}

fn skipN(r: *Io.Reader, n: u64) Error!void {
    r.discardAll64(n) catch |e| return readErr(e);
}

// ---- Orientation ----------------------------------------------------------------

/// The Orientation (1 to 8) in IFD0 of a TIFF block (the part of an EXIF block after
/// `Exif\0\0`), or null. Every offset and count is checked against the block; any mismatch is null.
pub fn orientationOf(t: []const u8) ?u8 {
    if (t.len < 8) return null;
    const endian: std.builtin.Endian = if (std.mem.eql(u8, t[0..2], "MM"))
        .big
    else if (std.mem.eql(u8, t[0..2], "II"))
        .little
    else
        return null;
    if (std.mem.readInt(u16, t[2..4], endian) != 42) return null;
    const off: usize = std.mem.readInt(u32, t[4..8], endian);
    if (off > t.len or t.len - off < 2) return null;
    const count: usize = std.mem.readInt(u16, t[off..][0..2], endian);
    const entries = off + 2;
    if (count * 12 > t.len - entries) return null;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const e = t[entries + i * 12 ..][0..12];
        if (std.mem.readInt(u16, e[0..2], endian) != 0x0112) continue;
        if (std.mem.readInt(u16, e[2..4], endian) != 3) return null; // SHORT
        if (std.mem.readInt(u32, e[4..8], endian) != 1) return null; // one value
        const v = std.mem.readInt(u16, e[8..10], endian);
        return if (v >= 1 and v <= 8) @intCast(v) else null;
    }
    return null;
}

/// A TIFF block holding the Orientation and nothing else (26 bytes).
fn minimalTiff(orientation: u8) [26]u8 {
    return .{
        'M', 'M', 0, 42, 0, 0, 0, 8, // byte order, magic, IFD0 at 8
        0, 1, // one entry
        0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, orientation, 0, 0, // Orientation, SHORT, 1, value
        0, 0, 0, 0, // no next IFD
    };
}

// ---- JPEG -------------------------------------------------------------------------

/// Segments that carry the picture or its colours stay; everything else goes (spec 3.2).
fn stripJpeg(gpa: Allocator, r: *Io.Reader, w: *Io.Writer) Error!void {
    const soi = try peekN(r, 2);
    if (soi[0] != 0xFF or soi[1] != 0xD8) return error.Malformed;
    r.toss(2);
    try w.writeAll(&.{ 0xFF, 0xD8 });

    var seen_sof = false;
    var seen_sos = false;
    var exif_done = false;
    while (true) {
        const m = try jpegMarker(r);
        switch (m) {
            0xD9 => { // EOI: whatever follows is dropped
                if (!seen_sos) return error.Malformed;
                try w.writeAll(&.{ 0xFF, 0xD9 });
                return;
            },
            0xD8, 0xD0...0xD7 => return error.Malformed, // a second SOI, or RSTn outside a scan
            0x01 => continue, // TEM has no length
            else => {},
        }

        const len_bytes = try peekN(r, 2);
        const seg_len: usize = std.mem.readInt(u16, len_bytes[0..2], .big);
        if (seg_len < 2) return error.Malformed;
        const payload: u64 = seg_len - 2;
        r.toss(2);
        const head = try peekN(r, @intCast(@min(payload, 12)));

        if (m == 0xE1 and !exif_done and std.mem.startsWith(u8, head, "Exif\x00\x00")) {
            exif_done = true;
            const block = try gpa.alloc(u8, @intCast(payload));
            defer gpa.free(block);
            r.readSliceAll(block) catch |e| return readErr(e);
            if (orientationOf(block[6..])) |o| {
                if (o >= 2) {
                    const tiff = minimalTiff(o);
                    try w.writeAll(&.{ 0xFF, 0xE1, 0x00, 0x22, 'E', 'x', 'i', 'f', 0, 0 });
                    try w.writeAll(&tiff);
                }
            }
            continue;
        }

        if (m == 0xE0 and std.mem.startsWith(u8, head, "JFIF\x00")) {
            // Only the 14-byte header stays (version, density, and a thumbnail size of 0 x 0): a
            // thumbnail or any other bytes after it are picture data of a second kind, or not
            // picture data at all. A segment too short to be a JFIF header is dropped.
            if (payload >= 14) {
                var header: [14]u8 = undefined;
                r.readSliceAll(&header) catch |e| return readErr(e);
                header[12] = 0;
                header[13] = 0;
                try w.writeAll(&.{ 0xFF, 0xE0, 0x00, 0x10 });
                try w.writeAll(&header);
                try skipN(r, payload - 14);
            } else {
                try skipN(r, payload);
            }
            continue;
        }

        const keep = switch (m) {
            0xC0...0xC7, 0xC9...0xCF => true, // SOFn, DHT (C4), DAC (CC)
            0xDB, 0xDC, 0xDD, 0xDA => true, // DQT, DNL, DRI, SOS
            0xE2 => std.mem.startsWith(u8, head, "ICC_PROFILE\x00"),
            0xEE => std.mem.startsWith(u8, head, "Adobe"),
            else => false,
        };
        if (!keep) {
            try skipN(r, payload);
            continue;
        }

        switch (m) {
            0xC0...0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => seen_sof = true,
            0xDA => {
                if (!seen_sof) return error.Malformed;
                seen_sos = true;
            },
            else => {},
        }
        var seg_head: [4]u8 = .{ 0xFF, m, 0, 0 };
        std.mem.writeInt(u16, seg_head[2..4], @intCast(seg_len), .big);
        try w.writeAll(&seg_head);
        try copyN(r, w, payload);
        if (m == 0xDA) try copyScan(r, w);
    }
}

/// The marker code after the next `FF`. Bytes before it are skipped and not copied (libjpeg does
/// the same: "extraneous bytes before marker"), and so are extra `FF` fill bytes and `FF 00`.
fn jpegMarker(r: *Io.Reader) Error!u8 {
    while (true) {
        var b = r.takeByte() catch |e| return readErr(e);
        if (b != 0xFF) continue;
        while (b == 0xFF) b = r.takeByte() catch |e| return readErr(e);
        if (b != 0x00) return b;
    }
}

/// Copies entropy-coded data up to, not including, the next real marker (`FF 00` and RSTn belong
/// to the data).
fn copyScan(r: *Io.Reader, w: *Io.Writer) Error!void {
    while (true) {
        const buf = r.peekGreedy(1) catch |e| return readErr(e);
        if (std.mem.indexOfScalar(u8, buf, 0xFF)) |i| {
            try w.writeAll(buf[0..i]);
            r.toss(i);
            const two = try peekN(r, 2);
            const next = two[1];
            if (next == 0x00 or (next >= 0xD0 and next <= 0xD7)) {
                try w.writeAll(two);
                r.toss(2);
            } else if (next == 0xFF) {
                try w.writeByte(0xFF);
                r.toss(1);
            } else {
                return;
            }
        } else {
            try w.writeAll(buf);
            r.toss(buf.len);
        }
    }
}

// ---- PNG --------------------------------------------------------------------------

const png_kept = [_][]const u8{
    "IHDR", "PLTE", "IDAT", "IEND", "tRNS", "gAMA", "cHRM", "sRGB",
    "iCCP", "sBIT", "bKGD", "pHYs", "hIST", "acTL", "fcTL", "fdAT",
    "cICP", "mDCV", "cLLI", // PNG 3rd edition: colour description and HDR levels
};

/// Chunks that carry the picture or its colours stay; text, time, EXIF and unknown ancillary
/// chunks go (spec 3.3). CRCs are not checked: kept chunks are copied with theirs.
fn stripPng(gpa: Allocator, r: *Io.Reader, w: *Io.Writer) Error!void {
    const sig = try peekN(r, 8);
    if (!std.mem.eql(u8, sig, &png_magic)) return error.Malformed;
    try w.writeAll(sig);
    r.toss(8);

    var first = true;
    var seen_idat = false;
    var exif_done = false;
    while (true) {
        const hdr = try peekN(r, 8);
        const len: u64 = std.mem.readInt(u32, hdr[0..4], .big);
        const ty: [4]u8 = hdr[4..8].*;
        if (len > 0x7FFF_FFFF) return error.Malformed;
        if (first) {
            if (!std.mem.eql(u8, &ty, "IHDR") or len != 13) return error.Malformed;
            first = false;
        }
        const is_end = std.mem.eql(u8, &ty, "IEND");
        if (is_end and !seen_idat) return error.Malformed;

        var keep = false;
        inline for (png_kept) |k| {
            if (std.mem.eql(u8, &ty, k)) keep = true;
        }
        if (keep) {
            if (std.mem.eql(u8, &ty, "IDAT")) seen_idat = true;
            try w.writeAll(hdr[0..8]);
            r.toss(8);
            try copyN(r, w, len + 4); // data and CRC
            if (is_end) return; // whatever follows is dropped
        } else if (std.mem.eql(u8, &ty, "eXIf") and !exif_done) {
            exif_done = true;
            r.toss(8);
            if (len <= 65536) {
                const block = try gpa.alloc(u8, @intCast(len));
                defer gpa.free(block);
                r.readSliceAll(block) catch |e| return readErr(e);
                try skipN(r, 4);
                if (orientationOf(block)) |o| {
                    if (o >= 2) try writePngExif(w, minimalTiff(o));
                }
            } else {
                try skipN(r, len + 4);
            }
        } else if (ty[0] & 0x20 != 0) { // ancillary (lower case first letter): drop
            r.toss(8);
            try skipN(r, len + 4);
        } else {
            return error.Malformed; // an unknown critical chunk
        }
    }
}

fn writePngExif(w: *Io.Writer, tiff: [26]u8) Error!void {
    var covered: [4 + 26]u8 = undefined; // type and data: what the CRC covers
    @memcpy(covered[0..4], "eXIf");
    @memcpy(covered[4..], &tiff);
    var len_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_bytes, 26, .big);
    var crc_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_bytes, std.hash.Crc32.hash(&covered), .big);
    try w.writeAll(&len_bytes);
    try w.writeAll(&covered);
    try w.writeAll(&crc_bytes);
}

// ---- tests ------------------------------------------------------------------------

const testing = std.testing;
const A = testing.allocator;
const List = std.ArrayList(u8);

fn run(kind: Kind, input: []const u8, out: *Io.Writer.Allocating) Error!void {
    var r: Io.Reader = .fixed(input);
    return strip(A, kind, &r, &out.writer);
}

fn expectStripped(kind: Kind, input: []const u8, expected: []const u8) !void {
    var out: Io.Writer.Allocating = .init(A);
    defer out.deinit();
    try run(kind, input, &out);
    try testing.expectEqualSlices(u8, expected, out.written());
}

fn expectMalformed(kind: Kind, input: []const u8) !void {
    var out: Io.Writer.Allocating = .init(A);
    defer out.deinit();
    try testing.expectError(error.Malformed, run(kind, input, &out));
}

/// A TIFF block with Make, Orientation and a GPS pointer (50 bytes), as a camera writes it.
fn testTiff(endian: std.builtin.Endian, orientation: u16) [50]u8 {
    var t: [50]u8 = @splat(0);
    t[0] = if (endian == .big) 'M' else 'I';
    t[1] = t[0];
    std.mem.writeInt(u16, t[2..4], 42, endian);
    std.mem.writeInt(u32, t[4..8], 8, endian);
    std.mem.writeInt(u16, t[8..10], 3, endian);
    const entries = [_]struct { tag: u16, ty: u16, count: u32, value: u32 }{
        .{ .tag = 0x010F, .ty = 2, .count = 4, .value = 0x41424300 }, // Make: "ABC"
        .{ .tag = 0x0112, .ty = 3, .count = 1, .value = @as(u32, orientation) << 16 },
        .{ .tag = 0x8825, .ty = 4, .count = 1, .value = 1234 }, // GPS IFD pointer
    };
    for (entries, 0..) |e, i| {
        const at = 10 + i * 12;
        std.mem.writeInt(u16, t[at..][0..2], e.tag, endian);
        std.mem.writeInt(u16, t[at + 2 ..][0..2], e.ty, endian);
        std.mem.writeInt(u32, t[at + 4 ..][0..4], e.count, endian);
        if (e.ty == 3) {
            std.mem.writeInt(u16, t[at + 8 ..][0..2], @intCast(e.value >> 16), endian);
        } else {
            std.mem.writeInt(u32, t[at + 8 ..][0..4], e.value, endian);
        }
    }
    return t;
}

test "detect: JPEG and PNG by their first bytes, nothing else" {
    try testing.expectEqual(Kind.jpeg, detect("\xFF\xD8\xFF\xE0").?);
    try testing.expectEqual(Kind.png, detect("\x89PNG\r\n\x1a\n\x00").?);
    try testing.expect(detect("GIF89a") == null);
    try testing.expect(detect("RIFF....WEBP") == null);
    try testing.expect(detect("\xFF\xD8") == null);
    try testing.expect(detect("") == null);
}

test "orientationOf reads big and little endian, and refuses anything that does not fit" {
    try testing.expectEqual(@as(?u8, 6), orientationOf(&testTiff(.big, 6)));
    try testing.expectEqual(@as(?u8, 8), orientationOf(&testTiff(.little, 8)));
    try testing.expectEqual(@as(?u8, 1), orientationOf(&testTiff(.big, 1)));
    try testing.expectEqual(@as(?u8, null), orientationOf(&testTiff(.big, 0)));
    try testing.expectEqual(@as(?u8, null), orientationOf(&testTiff(.big, 9)));
    const t = testTiff(.big, 6);
    // Cut anywhere: never read past the block.
    for (0..t.len) |n| _ = orientationOf(t[0..n]);
    try testing.expectEqual(@as(?u8, null), orientationOf(t[0..30])); // the entry table is cut
    var bad = t;
    bad[3] = 43; // not the TIFF magic
    try testing.expectEqual(@as(?u8, null), orientationOf(&bad));
    bad = t;
    std.mem.writeInt(u32, bad[4..8], 0xFFFF_FFF0, .big); // IFD0 far outside the block
    try testing.expectEqual(@as(?u8, null), orientationOf(&bad));
    bad = t;
    std.mem.writeInt(u16, bad[8..10], 0xFFFF, .big); // more entries than bytes
    try testing.expectEqual(@as(?u8, null), orientationOf(&bad));
    bad = t;
    std.mem.writeInt(u16, bad[24..26], 4, .big); // Orientation stored as LONG
    try testing.expectEqual(@as(?u8, null), orientationOf(&bad));
}

// ---- JPEG tests ---------------------------------------------------------------------

/// Appends `FF marker length payload`.
fn seg(list: *List, marker: u8, payload: []const u8) !void {
    try list.appendSlice(A, &.{ 0xFF, marker });
    var len: [2]u8 = undefined;
    std.mem.writeInt(u16, &len, @intCast(payload.len + 2), .big);
    try list.appendSlice(A, &len);
    try list.appendSlice(A, payload);
}

const jpeg_scan = [_]u8{ 0x12, 0xFF, 0x00, 0x34, 0xFF, 0xD0, 0x56, 0x78 }; // FF00 stuffing and RST0

/// The parts after the APPn segments: DQT, SOF0, DHT, one scan, EOI.
fn jpegTail(list: *List) !void {
    try seg(list, 0xDB, "\x00\x07\x07\x07\x07");
    try seg(list, 0xC0, "\x08\x00\x10\x00\x10\x01\x01\x11\x00");
    try seg(list, 0xC4, "\x00\x01\x02\x03");
    try seg(list, 0xDA, "\x01\x01\x00\x00\x3F\x00");
    try list.appendSlice(A, &jpeg_scan);
    try list.appendSlice(A, &.{ 0xFF, 0xD9 });
}

/// A JPEG made of the parts that must survive, with `exif` (a whole APP1 payload) right after
/// SOI when given, and with metadata segments and trailing bytes when `junk`.
fn buildJpeg(list: *List, exif: ?[]const u8, junk: bool) !void {
    try list.appendSlice(A, &.{ 0xFF, 0xD8 });
    if (exif) |p| try seg(list, 0xE1, p);
    try seg(list, 0xE0, "JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00");
    if (junk) {
        try seg(list, 0xE1, "http://ns.adobe.com/xap/1.0/\x00<x:xmpmeta/>");
        try seg(list, 0xFE, "taken at the secret place");
        try seg(list, 0xED, "Photoshop 3.0\x008BIM");
        try seg(list, 0xEC, "Ducky");
        try seg(list, 0xE0, "JFXX\x00thumbnail");
    }
    try seg(list, 0xE2, "ICC_PROFILE\x00\x01\x01profile-bytes");
    try seg(list, 0xEE, "Adobe\x00\x64\x00\x00\x00\x00\x01");
    try seg(list, 0xDB, "\x00\x07\x07\x07\x07");
    try seg(list, 0xC0, "\x08\x00\x10\x00\x10\x01\x01\x11\x00");
    try seg(list, 0xC4, "\x00\x01\x02\x03");
    try seg(list, 0xDA, "\x01\x01\x00\x00\x3F\x00");
    try list.appendSlice(A, &jpeg_scan);
    try list.appendSlice(A, &.{ 0xFF, 0xD9 });
    if (junk) try list.appendSlice(A, "TRAILER-after-EOI");
}

fn exifPayload(list: *List, tiff: []const u8) ![]const u8 {
    list.clearRetainingCapacity();
    try list.appendSlice(A, "Exif\x00\x00");
    try list.appendSlice(A, tiff);
    return list.items;
}

test "jpeg: metadata segments and trailing bytes go, every other byte is copied" {
    var clean: List = .empty;
    defer clean.deinit(A);
    try buildJpeg(&clean, null, false);

    var tmp: List = .empty;
    defer tmp.deinit(A);
    const exif = try exifPayload(&tmp, &testTiff(.big, 1)); // Orientation 1: nothing to keep
    var dirty: List = .empty;
    defer dirty.deinit(A);
    try buildJpeg(&dirty, exif, true);

    try testing.expect(dirty.items.len > clean.items.len);
    try expectStripped(.jpeg, dirty.items, clean.items);
    // Already clean: unchanged.
    try expectStripped(.jpeg, clean.items, clean.items);
}

test "jpeg: the Orientation survives as a minimal EXIF block where the original stood" {
    for ([_]std.builtin.Endian{ .big, .little }) |endian| {
        for ([_]u8{ 2, 3, 4, 5, 6, 7, 8 }) |o| {
            var tmp: List = .empty;
            defer tmp.deinit(A);
            var dirty: List = .empty;
            defer dirty.deinit(A);
            try buildJpeg(&dirty, try exifPayload(&tmp, &testTiff(endian, o)), true);

            var tmp2: List = .empty;
            defer tmp2.deinit(A);
            var expected: List = .empty;
            defer expected.deinit(A);
            try buildJpeg(&expected, try exifPayload(&tmp2, &minimalTiff(o)), false);
            try expectStripped(.jpeg, dirty.items, expected.items);
        }
    }
}

test "jpeg: an EXIF block without a usable Orientation leaves no EXIF block" {
    var clean: List = .empty;
    defer clean.deinit(A);
    try buildJpeg(&clean, null, false);

    const t = testTiff(.big, 6);
    var cut = t;
    std.mem.writeInt(u16, cut[8..10], 9, .big); // claims 9 entries, holds 3
    var wrong_type = t;
    std.mem.writeInt(u16, wrong_type[24..26], 4, .big);
    const cases = [_][]const u8{ t[0..20], &cut, &wrong_type, "garbage", "" };
    for (cases) |tiff| {
        var tmp: List = .empty;
        defer tmp.deinit(A);
        var input: List = .empty;
        defer input.deinit(A);
        try buildJpeg(&input, try exifPayload(&tmp, tiff), false);
        try expectStripped(.jpeg, input.items, clean.items);
    }
}

test "jpeg: only the first EXIF block counts, a second one is dropped" {
    var tmp: List = .empty;
    defer tmp.deinit(A);
    var input: List = .empty;
    defer input.deinit(A);
    try input.appendSlice(A, &.{ 0xFF, 0xD8 });
    try seg(&input, 0xE1, try exifPayload(&tmp, &testTiff(.big, 3)));
    var tmp2: List = .empty;
    defer tmp2.deinit(A);
    try seg(&input, 0xE1, try exifPayload(&tmp2, &testTiff(.big, 8)));
    const tail = [_]u8{ 0xFF, 0xDB, 0x00, 0x03, 0x00, 0xFF, 0xC0, 0x00, 0x02, 0xFF, 0xDA, 0x00, 0x02, 0x55, 0xFF, 0xD9 };
    try input.appendSlice(A, &tail);

    var out: Io.Writer.Allocating = .init(A);
    defer out.deinit();
    try run(.jpeg, input.items, &out);
    const o = out.written();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, o, "Exif\x00\x00"));
    const at = std.mem.indexOf(u8, o, "Exif\x00\x00").?;
    try testing.expectEqual(@as(u8, 3), o[at + 6 + 19]); // Orientation of the first block
}

test "jpeg: every truncation is Malformed, never a crash" {
    var tmp: List = .empty;
    defer tmp.deinit(A);
    var full: List = .empty;
    defer full.deinit(A);
    try buildJpeg(&full, try exifPayload(&tmp, &testTiff(.big, 6)), false);
    for (0..full.items.len) |n| try expectMalformed(.jpeg, full.items[0..n]);
    var out: Io.Writer.Allocating = .init(A);
    defer out.deinit();
    try run(.jpeg, full.items, &out); // the whole file is fine
}

test "jpeg: a broken structure is Malformed" {
    const cases = [_][]const u8{
        "\xFF\xD9", // no SOI
        "\xFF\xD8", // nothing after SOI
        "\xFF\xD8\xFF\xD9", // EOI before any scan
        "\xFF\xD8\xFF\xDB\x00\x01", // a segment shorter than its own length field
        "\xFF\xD8\xFF\xDB\x00\x00",
        "\xFF\xD8\xFF\xE0\xFF\xFF", // length reaches far past the end
        "\xFF\xD8\xFF\xDA\x00\x02\x55\xFF\xD9", // a scan before any frame header
        "\xFF\xD8x\xFF\xD9", // a stray byte between segments
        "\xFF\xD8\xFF\x00", // FF 00 outside a scan
        "\xFF\xD8\xFF\xD8", // second SOI
        "\xFF\xD8\xFF\xD3\xFF\xD9", // RSTn outside a scan
    };
    for (cases) |c| try expectMalformed(.jpeg, c);
}

test "jpeg: random damage never crashes and a success is still a JPEG" {
    var tmp: List = .empty;
    defer tmp.deinit(A);
    var base: List = .empty;
    defer base.deinit(A);
    try buildJpeg(&base, try exifPayload(&tmp, &testTiff(.little, 6)), true);

    var prng = std.Random.DefaultPrng.init(0x3A01);
    const rnd = prng.random();
    const work = try A.alloc(u8, base.items.len);
    defer A.free(work);
    for (0..30_000) |_| {
        @memcpy(work, base.items);
        for (0..rnd.intRangeAtMost(usize, 1, 4)) |_| work[rnd.uintLessThan(usize, work.len)] = rnd.int(u8);
        const used = if (rnd.boolean()) work else work[0..rnd.uintLessThan(usize, work.len)];
        var out: Io.Writer.Allocating = .init(A);
        defer out.deinit();
        run(.jpeg, used, &out) catch |e| {
            try testing.expect(e == error.Malformed);
            continue;
        };
        const o = out.written();
        try testing.expect(std.mem.startsWith(u8, o, "\xFF\xD8") and std.mem.endsWith(u8, o, "\xFF\xD9"));
    }
}

test "jpeg: a progressive file keeps every scan, the tables between them and the DNL" {
    var input: List = .empty;
    defer input.deinit(A);
    var expected: List = .empty;
    defer expected.deinit(A);
    for ([_]*List{ &input, &expected }, 0..) |list, i| {
        try list.appendSlice(A, &.{ 0xFF, 0xD8 });
        try seg(list, 0xC2, "\x08\x00\x10\x00\x10\x01\x01\x11\x00"); // SOF2, progressive
        try seg(list, 0xC4, "\x00\x01");
        try seg(list, 0xDA, "\x01\x01\x00\x00\x3F\x00");
        try list.appendSlice(A, &jpeg_scan);
        if (i == 0) try seg(list, 0xED, "dropped between two scans");
        try seg(list, 0xC4, "\x10\x02");
        try seg(list, 0xDA, "\x01\x01\x00\x01\x3F\x00");
        try list.appendSlice(A, "\x9A\xFF\x00\xFF\xD7\xBC");
        try seg(list, 0xDC, "\x00\x10");
        try list.appendSlice(A, &.{ 0xFF, 0xD9 });
    }
    try expectStripped(.jpeg, input.items, expected.items);
}

test "jpeg: dropped segments are skipped, not held in memory" {
    var clean: List = .empty;
    defer clean.deinit(A);
    try buildJpeg(&clean, null, false);

    const filler = try A.alloc(u8, 65_533);
    defer A.free(filler);
    @memset(filler, 'x');
    var input: List = .empty;
    defer input.deinit(A);
    try input.appendSlice(A, &.{ 0xFF, 0xD8 });
    for (0..100) |_| try seg(&input, 0xFE, filler); // 6.5 MB of comments
    try input.appendSlice(A, clean.items[2..]);

    var small: [1024]u8 = undefined; // all the memory strip may use when there is no EXIF block
    var fba = std.heap.FixedBufferAllocator.init(&small);
    var r: Io.Reader = .fixed(input.items);
    var out: Io.Writer.Allocating = .init(A);
    defer out.deinit();
    try strip(fba.allocator(), .jpeg, &r, &out.writer);
    try testing.expectEqualSlices(u8, clean.items, out.written());
}

test "jpeg: a failing output is WriteFailed, not a bad image" {
    var clean: List = .empty;
    defer clean.deinit(A);
    try buildJpeg(&clean, null, false);
    var buf: [10]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var r: Io.Reader = .fixed(clean.items);
    try testing.expectError(error.WriteFailed, strip(A, .jpeg, &r, &w));
}

test "jpeg: only the 14-byte JFIF header stays: a thumbnail and anything after it go" {
    // JFIF 1.02, 72 dpi, with a 2x1 thumbnail (6 bytes) and text after it.
    const fat = "JFIF\x00\x01\x02\x01\x00\x48\x00\x48\x02\x01" ++ "\x01\x02\x03\x04\x05\x06" ++ "GPS 10.0N 20.0E secret";
    const thin = "JFIF\x00\x01\x02\x01\x00\x48\x00\x48\x00\x00";
    var input: List = .empty;
    defer input.deinit(A);
    var expected: List = .empty;
    defer expected.deinit(A);
    for ([_]*List{ &input, &expected }, [_][]const u8{ fat, thin }) |list, payload| {
        try list.appendSlice(A, &.{ 0xFF, 0xD8 });
        try seg(list, 0xE0, payload);
        try jpegTail(list);
    }
    try expectStripped(.jpeg, input.items, expected.items);
}

test "jpeg: a JFIF segment too short to be one is dropped" {
    var input: List = .empty;
    defer input.deinit(A);
    var expected: List = .empty;
    defer expected.deinit(A);
    try input.appendSlice(A, &.{ 0xFF, 0xD8 });
    try seg(&input, 0xE0, "JFIF\x00\x01\x02");
    try jpegTail(&input);
    try expected.appendSlice(A, &.{ 0xFF, 0xD8 });
    try jpegTail(&expected);
    try expectStripped(.jpeg, input.items, expected.items);
}

test "jpeg: bytes between segments are skipped, as libjpeg does, and not copied" {
    var input: List = .empty;
    defer input.deinit(A);
    var expected: List = .empty;
    defer expected.deinit(A);
    try input.appendSlice(A, &.{ 0xFF, 0xD8 });
    try expected.appendSlice(A, &.{ 0xFF, 0xD8 });
    try seg(&input, 0xE0, "JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00");
    try seg(&expected, 0xE0, "JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00");
    try input.appendSlice(A, "\x00\x00GPS-in-the-gap\xFF\x00\x42");
    try jpegTail(&input);
    try jpegTail(&expected);
    try expectStripped(.jpeg, input.items, expected.items);
}

// ---- PNG tests ----------------------------------------------------------------------

/// Appends one chunk with a correct CRC.
fn chunk(list: *List, ty: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try list.appendSlice(A, &len);
    var crc = std.hash.Crc32.init();
    crc.update(ty);
    crc.update(data);
    try list.appendSlice(A, ty);
    try list.appendSlice(A, data);
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, crc.final(), .big);
    try list.appendSlice(A, &sum);
}

const png_ihdr = "\x00\x00\x00\x10\x00\x00\x00\x10\x08\x02\x00\x00\x00";

/// A PNG made of the parts that must survive; `exif` (an eXIf chunk's data) right after IHDR when
/// given; metadata chunks and trailing bytes when `junk`.
fn buildPng(list: *List, exif: ?[]const u8, junk: bool) !void {
    try list.appendSlice(A, "\x89PNG\r\n\x1a\n");
    try chunk(list, "IHDR", png_ihdr);
    if (exif) |d| try chunk(list, "eXIf", d);
    try chunk(list, "gAMA", "\x00\x01\x86\xA0");
    try chunk(list, "cICP", "\x09\x10\x00\x01"); // PNG 3rd edition colour description
    try chunk(list, "mDCV", "0123456789abcdef01234567");
    try chunk(list, "cLLI", "\x00\x00\x27\x10\x00\x00\x03\xE8");
    try chunk(list, "acTL", "\x00\x00\x00\x02\x00\x00\x00\x00"); // APNG: two frames, loop forever
    if (junk) {
        try chunk(list, "tEXt", "Comment\x00taken at the secret place");
        try chunk(list, "zTXt", "Title\x00\x00xx");
        try chunk(list, "iTXt", "XML:com.adobe.xmp\x00\x00\x00\x00\x00<x/>");
        try chunk(list, "tIME", "\x07\xE8\x0C\x17\x0A\x00\x00");
        try chunk(list, "sPLT", "pal\x00\x08");
        try chunk(list, "prVt", "private ancillary");
    }
    try chunk(list, "iCCP", "icc\x00\x00xx");
    try chunk(list, "pHYs", "\x00\x00\x0E\xC4\x00\x00\x0E\xC4\x01");
    try chunk(list, "fcTL", "\x00\x00\x00\x00\x00\x00\x00\x10\x00\x00\x00\x10\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x0A\x00\x00");
    try chunk(list, "IDAT", "\x78\x9C\x01\x02\x03");
    try chunk(list, "IDAT", "\x04\x05");
    try chunk(list, "fdAT", "\x00\x00\x00\x01\x06\x07");
    try chunk(list, "IEND", "");
    if (junk) try list.appendSlice(A, "TRAILER-after-IEND");
}

test "png: metadata chunks and trailing bytes go, every other byte is copied" {
    var clean: List = .empty;
    defer clean.deinit(A);
    try buildPng(&clean, null, false);

    const t = testTiff(.big, 1);
    var dirty: List = .empty;
    defer dirty.deinit(A);
    try buildPng(&dirty, &t, true);

    try testing.expect(dirty.items.len > clean.items.len);
    try expectStripped(.png, dirty.items, clean.items);
    try expectStripped(.png, clean.items, clean.items);
}

test "png: the Orientation survives as a minimal eXIf chunk with a valid CRC" {
    for ([_]std.builtin.Endian{ .big, .little }) |endian| {
        for ([_]u8{ 2, 3, 4, 5, 6, 7, 8 }) |o| {
            var dirty: List = .empty;
            defer dirty.deinit(A);
            try buildPng(&dirty, &testTiff(endian, o), true);
            var expected: List = .empty;
            defer expected.deinit(A);
            try buildPng(&expected, &minimalTiff(o), false);
            try expectStripped(.png, dirty.items, expected.items);
        }
    }
}

test "png: an eXIf chunk without a usable Orientation leaves no eXIf chunk, a huge one is skipped unread" {
    var clean: List = .empty;
    defer clean.deinit(A);
    try buildPng(&clean, null, false);
    const t = testTiff(.big, 6);
    const huge = try A.alloc(u8, 70_000);
    defer A.free(huge);
    @memset(huge, 0);
    const cases = [_][]const u8{ t[0..20], "garbage", "", huge };
    for (cases) |d| {
        var input: List = .empty;
        defer input.deinit(A);
        try buildPng(&input, d, false);
        try expectStripped(.png, input.items, clean.items);
    }
}

test "png: every truncation is Malformed, never a crash" {
    var full: List = .empty;
    defer full.deinit(A);
    try buildPng(&full, &testTiff(.big, 6), false);
    for (0..full.items.len) |n| try expectMalformed(.png, full.items[0..n]);
}

test "png: a broken structure is Malformed" {
    var no_idat: List = .empty;
    defer no_idat.deinit(A);
    try no_idat.appendSlice(A, "\x89PNG\r\n\x1a\n");
    try chunk(&no_idat, "IHDR", png_ihdr);
    try chunk(&no_idat, "IEND", "");

    var not_first: List = .empty;
    defer not_first.deinit(A);
    try not_first.appendSlice(A, "\x89PNG\r\n\x1a\n");
    try chunk(&not_first, "gAMA", "\x00\x01\x86\xA0");
    try chunk(&not_first, "IHDR", png_ihdr);
    try chunk(&not_first, "IDAT", "x");
    try chunk(&not_first, "IEND", "");

    var critical: List = .empty;
    defer critical.deinit(A);
    try critical.appendSlice(A, "\x89PNG\r\n\x1a\n");
    try chunk(&critical, "IHDR", png_ihdr);
    try chunk(&critical, "XTRA", "unknown critical chunk");
    try chunk(&critical, "IDAT", "x");
    try chunk(&critical, "IEND", "");

    var short_ihdr: List = .empty;
    defer short_ihdr.deinit(A);
    try short_ihdr.appendSlice(A, "\x89PNG\r\n\x1a\n");
    try chunk(&short_ihdr, "IHDR", "\x00\x00");
    try chunk(&short_ihdr, "IDAT", "x");
    try chunk(&short_ihdr, "IEND", "");

    const cases = [_][]const u8{
        "",            "\x89PNG",       "GIF89a",       "\x89PNG\r\n\x1a\n",
        no_idat.items, not_first.items, critical.items, short_ihdr.items,
        "\x89PNG\r\n\x1a\n\xFF\xFF\xFF\xFFIHDR", // a length above 2^31 - 1
    };
    for (cases) |c| try expectMalformed(.png, c);
}

test "png: random damage never crashes and a success is still a PNG" {
    var base: List = .empty;
    defer base.deinit(A);
    try buildPng(&base, &testTiff(.little, 6), true);

    var prng = std.Random.DefaultPrng.init(0x3A02);
    const rnd = prng.random();
    const work = try A.alloc(u8, base.items.len);
    defer A.free(work);
    for (0..30_000) |_| {
        @memcpy(work, base.items);
        for (0..rnd.intRangeAtMost(usize, 1, 4)) |_| work[rnd.uintLessThan(usize, work.len)] = rnd.int(u8);
        const used = if (rnd.boolean()) work else work[0..rnd.uintLessThan(usize, work.len)];
        var out: Io.Writer.Allocating = .init(A);
        defer out.deinit();
        run(.png, used, &out) catch |e| {
            try testing.expect(e == error.Malformed);
            continue;
        };
        const o = out.written();
        // Nothing is verified but the structure: a damaged length or CRC is copied as it is.
        try testing.expect(std.mem.startsWith(u8, o, "\x89PNG\r\n\x1a\n") and std.mem.indexOf(u8, o, "IEND") != null);
    }
}

test "png: a failing output is WriteFailed, not a bad image" {
    var clean: List = .empty;
    defer clean.deinit(A);
    try buildPng(&clean, null, false);
    var buf: [10]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var r: Io.Reader = .fixed(clean.items);
    try testing.expectError(error.WriteFailed, strip(A, .png, &r, &w));
}

// ---- real files ---------------------------------------------------------------------
// `testdata/` holds a 32x32 picture written by Pillow with a fake camera name, GPS position,
// comment, author, XMP packet and ICC profile, and Orientation 6.

test "a real JPEG loses its camera data and keeps its picture data byte for byte" {
    const input = @embedFile("testdata/exif-gps.jpg");
    var out: Io.Writer.Allocating = .init(A);
    defer out.deinit();
    try run(.jpeg, input, &out);
    const o = out.written();
    try testing.expect(o.len < input.len);
    try testing.expect(std.mem.indexOf(u8, o, "zup-test-camera") == null);
    try testing.expect(std.mem.indexOf(u8, o, "secret comment") == null);
    // The file also carries an XMP packet, which goes, and an ICC profile, which stays.
    try testing.expect(std.mem.indexOf(u8, input, "secret-xmp") != null);
    try testing.expect(std.mem.indexOf(u8, o, "secret-xmp") == null);
    try testing.expect(std.mem.indexOf(u8, o, "ns.adobe.com/xap") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, input, "ICC_PROFILE\x00"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, o, "ICC_PROFILE\x00"));
    // The scan is everything from the last SOS marker to EOI: `FF DA` cannot occur inside entropy-coded data.
    const sos_in = std.mem.lastIndexOf(u8, input, "\xFF\xDA").?;
    const sos_out = std.mem.lastIndexOf(u8, o, "\xFF\xDA").?;
    try testing.expectEqualSlices(u8, input[sos_in..], o[sos_out..]);
    // The Orientation (6) is all that is left of the EXIF block: one 34-byte APP1 segment.
    const at = std.mem.indexOf(u8, o, "Exif\x00\x00").?;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, o, "Exif\x00\x00"));
    try testing.expectEqual(@as(u8, 6), o[at + 6 + 19]);
}

test "a real PNG loses its text and EXIF chunks and keeps its picture data byte for byte" {
    const input = @embedFile("testdata/text-exif.png");
    var out: Io.Writer.Allocating = .init(A);
    defer out.deinit();
    try run(.png, input, &out);
    const o = out.written();
    try testing.expect(o.len < input.len);
    for ([_][]const u8{ "tEXt", "zup-test-author", "secret comment", "zup-test-camera", "iTXt", "secret-xmp" }) |gone| {
        try testing.expect(std.mem.indexOf(u8, o, gone) == null);
    }
    // An iTXt chunk with an XMP packet went; the ICC profile (iCCP) stays.
    try testing.expect(std.mem.indexOf(u8, input, "iTXt") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, input, "iCCP"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, o, "iCCP"));
    // From the first IDAT chunk (its length is the 4 bytes before the type) to the end nothing changes.
    const idat_in = std.mem.indexOf(u8, input, "IDAT").? - 4;
    const idat_out = std.mem.indexOf(u8, o, "IDAT").? - 4;
    try testing.expectEqualSlices(u8, input[idat_in..], o[idat_out..]);
    const at = std.mem.indexOf(u8, o, "eXIf").?;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, o, "eXIf"));
    try testing.expectEqual(@as(u8, 6), o[at + 4 + 19]);
}
