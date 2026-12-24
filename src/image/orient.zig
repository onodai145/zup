//! The Orientation of a picture, applied to its thumbnail. The upload keeps the Orientation of a JPEG or a PNG and nothing
//! else of its EXIF (3a spec, section 3.4), and a browser turns the picture by it; the decoders do not, so the
//! thumbnail is turned here, and it carries no Orientation of its own. Pure Zig: the worker decodes, this only looks
//! and moves pixels.
const std = @import("std");
const strip = @import("strip.zig");
const thumb = @import("thumb.zig");

const n = thumb.size;

/// The Orientation (1 to 8) of a JPEG or a PNG, from the first EXIF block that is there; 1 when there is none, when
/// the picture is of another kind, or when nothing can be read (a thumbnail is not refused for that).
pub fn of(data: []const u8) u8 {
    const o = if (data.len >= 2 and data[0] == 0xff and data[1] == 0xd8)
        jpeg(data)
    else if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n"))
        png(data)
    else
        null;
    return o orelse 1;
}

/// The first APP1 that starts with `Exif\0\0`, before the first scan.
fn jpeg(d: []const u8) ?u8 {
    var i: usize = 2;
    while (i + 4 <= d.len) {
        if (d[i] != 0xff) {
            i += 1; // bytes between segments: the stripper skips them too
            continue;
        }
        const m = d[i + 1];
        if (m == 0xff) {
            i += 1; // fill
            continue;
        }
        if (m == 0x00 or m == 0x01 or m == 0xd8 or (m >= 0xd0 and m <= 0xd7)) {
            i += 2; // no length
            continue;
        }
        if (m == 0xda or m == 0xd9) return null; // the scan or the end: no EXIF after this
        const len: usize = std.mem.readInt(u16, d[i + 2 ..][0..2], .big);
        if (len < 2 or len > d.len - i - 2) return null;
        const seg = d[i + 4 .. i + 2 + len];
        if (m == 0xe1 and std.mem.startsWith(u8, seg, "Exif\x00\x00")) return strip.orientationOf(seg[6..]);
        i += 2 + len;
    }
    return null;
}

/// The eXIf chunk, before the first IDAT.
fn png(d: []const u8) ?u8 {
    var i: usize = 8;
    while (d.len - i >= 12) {
        const len: usize = std.mem.readInt(u32, d[i..][0..4], .big);
        const ty = d[i + 4 ..][0..4];
        if (std.mem.eql(u8, ty, "IDAT") or std.mem.eql(u8, ty, "IEND")) return null;
        if (len > d.len - i - 12) return null;
        if (std.mem.eql(u8, ty, "eXIf")) return strip.orientationOf(d[i + 8 ..][0..len]);
        i += 12 + len;
    }
    return null;
}

/// Turns the thumbnail (RGBA, `size` x `size`) as the Orientation says the picture is to be shown: 2 is a mirror
/// image, 3 is upside down, 4 is upside down and mirrored, 5 to 8 are turned a quarter (and mirrored for 5 and 7).
/// 1, and any other number, leave it as it is. Because the thumbnail is a square, a turn is a move of its pixels.
pub fn apply(px: *[thumb.bytes]u8, orientation: u8) void {
    if (orientation < 2 or orientation > 8) return;
    var from: [thumb.bytes]u8 = undefined;
    @memcpy(&from, px);
    for (0..n) |y| {
        for (0..n) |x| {
            const sx, const sy = switch (orientation) {
                2 => .{ n - 1 - x, y },
                3 => .{ n - 1 - x, n - 1 - y },
                4 => .{ x, n - 1 - y },
                5 => .{ y, x },
                6 => .{ y, n - 1 - x },
                7 => .{ n - 1 - y, n - 1 - x },
                8 => .{ n - 1 - y, x },
                else => unreachable,
            };
            @memcpy(px[(y * n + x) * 4 ..][0..4], from[(sy * n + sx) * 4 ..][0..4]);
        }
    }
}

// ---- tests -----------------------------------------------------------------------------------------------------------

const testing = std.testing;

/// A thumbnail whose four corners are 1 (top left), 2 (top right), 3 (bottom left) and 4 (bottom right) in the red
/// channel, the rest 0.
fn corners() [thumb.bytes]u8 {
    var px: [thumb.bytes]u8 = @splat(0);
    for ([_][3]usize{ .{ 0, 0, 1 }, .{ n - 1, 0, 2 }, .{ 0, n - 1, 3 }, .{ n - 1, n - 1, 4 } }) |c| px[(c[1] * n + c[0]) * 4] = @intCast(c[2]);
    return px;
}

fn cornersOf(px: *const [thumb.bytes]u8) [4]u8 {
    return .{ px[0], px[(n - 1) * 4], px[((n - 1) * n) * 4], px[((n - 1) * n + n - 1) * 4] };
}

test "apply: where the four corners go, for each of the eight orientations" {
    // top left, top right, bottom left, bottom right, as the numbers of the source corners
    const want = [_][4]u8{
        .{ 1, 2, 3, 4 }, // 1: as it is
        .{ 2, 1, 4, 3 }, // 2: mirrored
        .{ 4, 3, 2, 1 }, // 3: upside down
        .{ 3, 4, 1, 2 }, // 4: upside down and mirrored
        .{ 1, 3, 2, 4 }, // 5: along the diagonal
        .{ 3, 1, 4, 2 }, // 6: a quarter turn clockwise
        .{ 4, 2, 3, 1 }, // 7: along the other diagonal
        .{ 2, 4, 1, 3 }, // 8: a quarter turn counterclockwise
    };
    for (want, 1..) |w, o| {
        var px = corners();
        apply(&px, @intCast(o));
        try testing.expectEqual(w, cornersOf(&px));
    }
}

test "apply: a number that is no orientation leaves the picture alone, and a picture that is turned is whole" {
    var px = corners();
    apply(&px, 0);
    apply(&px, 9);
    apply(&px, 255);
    try testing.expectEqual(corners(), px);
    // Turned four times it is as it was, and no pixel is lost on the way.
    var ramp: [thumb.bytes]u8 = undefined;
    for (&ramp, 0..) |*b, i| b.* = @truncate(i *% 7 +% (i / 251));
    var turned = ramp;
    for (0..4) |_| apply(&turned, 6);
    try testing.expectEqual(ramp, turned);
    var flipped = ramp;
    apply(&flipped, 2);
    apply(&flipped, 2);
    try testing.expectEqual(ramp, flipped);
}

const jpeg_6 = @embedFile("testdata/orient6.jpg");
const png_8 = @embedFile("testdata/orient8.png");

test "of: the Orientation a JPEG and a PNG carry" {
    try testing.expectEqual(@as(u8, 6), of(jpeg_6));
    try testing.expectEqual(@as(u8, 8), of(png_8));
    // What the upload leaves of an EXIF block is read as well as what a camera writes.
    try testing.expectEqual(@as(u8, 6), of(@embedFile("testdata/exif-gps.jpg")));
}

test "of: no Orientation, another kind, and every cut of a picture are 1, and never a crash" {
    try testing.expectEqual(@as(u8, 1), of(@embedFile("testdata/selftest.jpg")));
    try testing.expectEqual(@as(u8, 1), of(@embedFile("testdata/selftest.png")));
    try testing.expectEqual(@as(u8, 1), of(@embedFile("testdata/selftest.gif")));
    try testing.expectEqual(@as(u8, 1), of(""));
    try testing.expectEqual(@as(u8, 1), of("\xff"));
    for ([_][]const u8{ jpeg_6, png_8, @embedFile("testdata/exif-gps.jpg"), @embedFile("testdata/text-exif.png") }) |whole| {
        for (0..whole.len) |cut| _ = of(whole[0..cut]);
        // And with every byte in turn made as long a length as it can be.
        var copy: [4096]u8 = undefined;
        const len = @min(whole.len, copy.len);
        for (0..len) |at| {
            @memcpy(copy[0..len], whole[0..len]);
            copy[at] = 0xff;
            _ = of(copy[0..len]);
        }
    }
}
