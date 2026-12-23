//! The picture of a thumbnail: a centred square of the source, scaled to `size` x `size` by area average
//! (3a spec, section 4.2). Pure Zig, no C library: the worker decodes and encodes, this only does the arithmetic.
const std = @import("std");

/// Width and height of a thumbnail.
pub const size: u32 = 128;
/// A picture with more pixels than this is not decoded (a compression bomb, spec 5.3).
pub const max_pixels: u64 = 40_000_000;
/// Bytes of a thumbnail picture, RGBA.
pub const bytes: usize = size * size * 4;

/// Scales the centred `min(w, h)` square of `src` (RGBA, row after row, `w * h * 4` bytes) to `size` x `size`.
/// Every pixel of the result is the average of the source area it covers, weighted by the share of each
/// source pixel and by its alpha, so that a transparent pixel does not darken its neighbours. A source
/// smaller than `size` is enlarged (its pixels become blocks). Integer arithmetic only: the result of a
/// picture is the same on every machine.
pub fn fit(out: *[bytes]u8, src: []const u8, w: u32, h: u32) void {
    std.debug.assert(w > 0 and h > 0 and src.len == @as(usize, w) * h * 4);
    const side: u64 = @min(w, h);
    const x0: u64 = (w - side) / 2;
    const y0: u64 = (h - side) / 2;
    // In units of 1/size of a source pixel, source pixel i covers [i*size, (i+1)*size) and output pixel o
    // covers [o*side, (o+1)*side): the overlaps are whole numbers.
    var oy: u64 = 0;
    while (oy < size) : (oy += 1) {
        const ya = oy * side;
        const yb = ya + side;
        var ox: u64 = 0;
        while (ox < size) : (ox += 1) {
            const xa = ox * side;
            const xb = xa + side;
            var sum_a: u64 = 0;
            var sum_r: u64 = 0;
            var sum_g: u64 = 0;
            var sum_b: u64 = 0;
            var sy = ya / size;
            while (sy * size < yb) : (sy += 1) {
                const wy = overlap(ya, yb, sy * size, (sy + 1) * size);
                var sx = xa / size;
                while (sx * size < xb) : (sx += 1) {
                    const wx = overlap(xa, xb, sx * size, (sx + 1) * size);
                    const at = ((y0 + sy) * w + (x0 + sx)) * 4;
                    const wt = wx * wy;
                    const a: u64 = src[at + 3];
                    sum_a += wt * a;
                    sum_r += wt * a * src[at];
                    sum_g += wt * a * src[at + 1];
                    sum_b += wt * a * src[at + 2];
                }
            }
            const o = (oy * size + ox) * 4;
            const area = side * side;
            if (sum_a == 0) {
                @memset(out[o..][0..4], 0);
            } else {
                out[o] = @intCast(div(sum_r, sum_a));
                out[o + 1] = @intCast(div(sum_g, sum_a));
                out[o + 2] = @intCast(div(sum_b, sum_a));
                out[o + 3] = @intCast(div(sum_a, area));
            }
        }
    }
}

fn overlap(a0: u64, a1: u64, b0: u64, b1: u64) u64 {
    const lo = @max(a0, b0);
    const hi = @min(a1, b1);
    return if (hi > lo) hi - lo else 0;
}

/// Rounded division.
fn div(n: u64, d: u64) u64 {
    return (n + d / 2) / d;
}

fn solid(comptime w: u32, comptime h: u32, px: [4]u8) [w * h * 4]u8 {
    var a: [w * h * 4]u8 = undefined;
    var i: usize = 0;
    while (i < a.len) : (i += 4) a[i..][0..4].* = px;
    return a;
}

test "a solid colour stays that colour, at any source size" {
    var out: [bytes]u8 = undefined;
    inline for (.{ .{ 1, 1 }, .{ 7, 3 }, .{ 128, 128 }, .{ 129, 300 }, .{ 500, 200 } }) |wh| {
        const src = solid(wh[0], wh[1], .{ 10, 200, 30, 255 });
        fit(&out, &src, wh[0], wh[1]);
        var i: usize = 0;
        while (i < bytes) : (i += 4) try std.testing.expectEqualSlices(u8, &.{ 10, 200, 30, 255 }, out[i..][0..4]);
    }
}

test "a 128 pixel square is copied" {
    var src: [bytes]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = @truncate(i *% 7);
    var out: [bytes]u8 = undefined;
    // Alpha makes the average weighted: give every pixel a full alpha so that the copy is exact.
    var i: usize = 3;
    while (i < bytes) : (i += 4) src[i] = 255;
    fit(&out, &src, 128, 128);
    try std.testing.expectEqualSlices(u8, &src, &out);
}

test "the centre square is taken: a wide picture loses its sides" {
    // 4 x 2: columns 0..3 are red, green, blue, white. The centred 2 x 2 square is the middle two.
    const px = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255 };
    var src: [4 * 2 * 4]u8 = undefined;
    @memcpy(src[0..16], &px);
    @memcpy(src[16..32], &px);
    var out: [bytes]u8 = undefined;
    fit(&out, &src, 4, 2);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, out[0..4]); // top left: green
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, out[(size - 1) * 4 ..][0..4]); // top right: blue
}

test "a tall picture loses its top and bottom" {
    var src: [2 * 4 * 4]u8 = undefined;
    const rows = [_][4]u8{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 }, .{ 0, 0, 255, 255 }, .{ 255, 255, 255, 255 } };
    for (rows, 0..) |c, y| {
        for (0..2) |x| src[(y * 2 + x) * 4 ..][0..4].* = c;
    }
    var out: [bytes]u8 = undefined;
    fit(&out, &src, 2, 4);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, out[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, out[(size - 1) * size * 4 ..][0..4]);
}

test "area average: a checkerboard of black and white halves to grey" {
    var src: [256 * 256 * 4]u8 = undefined;
    for (0..256) |y| for (0..256) |x| {
        const v: u8 = if ((x + y) % 2 == 0) 0 else 255;
        src[(y * 256 + x) * 4 ..][0..4].* = .{ v, v, v, 255 };
    };
    var out: [bytes]u8 = undefined;
    fit(&out, &src, 256, 256);
    try std.testing.expect(out[0] >= 127 and out[0] <= 128);
}

test "transparent pixels do not darken their neighbours" {
    // Left half opaque red, right half fully transparent black: the colour of the covered area stays red.
    var src: [2 * 2 * 4]u8 = undefined;
    src[0..4].* = .{ 255, 0, 0, 255 };
    src[4..8].* = .{ 0, 0, 0, 0 };
    src[8..12].* = .{ 255, 0, 0, 255 };
    src[12..16].* = .{ 0, 0, 0, 0 };
    var out: [bytes]u8 = undefined;
    fit(&out, &src, 2, 2);
    // Output pixel (63, 0) covers source columns 0 and 1 partly: it is red with partial alpha.
    const mid = (size / 2 - 1) * 4;
    try std.testing.expectEqual(@as(u8, 255), out[mid]);
    try std.testing.expectEqual(@as(u8, 0), out[mid + 1]);
    try std.testing.expectEqual(@as(u8, 0), out[(size - 1) * 4 + 3]); // right edge: fully transparent
    try std.testing.expectEqual(@as(u8, 255), out[3]); // left edge: opaque
}

test "the sums of the biggest allowed picture fit in 64 bits" {
    // The weights of one output pixel add up to side * side, and each term is at most 255 * 255.
    const side: u64 = 6324; // floor(sqrt(max_pixels))
    try std.testing.expect(side * side <= max_pixels);
    try std.testing.expect(side * side * 255 * 255 < std.math.maxInt(u64));
}
