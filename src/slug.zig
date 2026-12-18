//! Random upload names. See spec section 9.
const std = @import("std");
const names = @import("names.zig");
const config = @import("config.zig");

pub const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
comptime {
    std.debug.assert(alphabet.len == 62);
}

/// Fills `out` with characters of `alphabet`, uniformly (rejection sampling,
/// 248 = 62 * 4 is the largest multiple of 62 that fits in a byte).
/// `rng` is anything with `fn random(rng, buf: []u8) void`; `std.Io` qualifies.
pub fn fill(rng: anytype, out: []u8) void {
    var b: [1]u8 = undefined;
    var i: usize = 0;
    while (i < out.len) {
        rng.random(&b);
        if (b[0] >= 248) continue;
        out[i] = alphabet[b[0] % 62];
        i += 1;
    }
}

pub const NameError = error{NameTooLong};

/// Builds `<slug>.<ext>` into `buf`. `ext` must come from names.sanitizeExt.
pub fn makeName(buf: *[names.max_name_len]u8, rng: anytype, slug_len: usize, ext: []const u8) NameError![]u8 {
    // Written so that no value of slug_len can overflow.
    if (slug_len == 0 or ext.len + 1 >= names.max_name_len or slug_len > names.max_name_len - 1 - ext.len) return error.NameTooLong;
    fill(rng, buf[0..slug_len]);
    buf[slug_len] = '.';
    @memcpy(buf[slug_len + 1 ..][0..ext.len], ext);
    return buf[0 .. slug_len + 1 + ext.len];
}

const FakeRng = struct {
    bytes: []const u8,
    pos: usize = 0,
    pub fn random(self: *FakeRng, out: []u8) void {
        for (out) |*o| {
            o.* = self.bytes[self.pos % self.bytes.len];
            self.pos += 1;
        }
    }
};

test "fill maps bytes through the alphabet and rejects >= 248" {
    var rng: FakeRng = .{ .bytes = &.{ 255, 0, 248, 61, 62, 247 } };
    var out: [4]u8 = undefined;
    fill(&rng, &out);
    // 255 and 248 rejected; 0->'A', 61->'9', 62->'A' (62%62=0), 247->247%62=61->'9'
    try std.testing.expectEqualStrings("A9A9", &out);
}

test "makeName appends the extension" {
    var rng: FakeRng = .{ .bytes = &.{ 0, 1, 2 } };
    var buf: [names.max_name_len]u8 = undefined;
    const n = try makeName(&buf, &rng, 3, "png");
    try std.testing.expectEqualStrings("ABC.png", n);
    try std.testing.expect(names.isValidName(n));
}

test "makeName refuses names longer than the column" {
    var rng: FakeRng = .{ .bytes = &.{0} };
    var buf: [names.max_name_len]u8 = undefined;
    try std.testing.expectError(error.NameTooLong, makeName(&buf, &rng, 30, "png"));
    try std.testing.expectError(error.NameTooLong, makeName(&buf, &rng, 0, "png"));
    _ = try makeName(&buf, &rng, 28, "png"); // 28 + 1 + 3 = 32
    try std.testing.expectError(error.NameTooLong, makeName(&buf, &rng, std.math.maxInt(usize), "png"));
    try std.testing.expectError(error.NameTooLong, makeName(&buf, &rng, std.math.maxInt(usize) - 1, ""));
    // every slug length that passes config validation fits, with the longest extension too
    for (1..config.max_slug_length + 1) |n| _ = try makeName(&buf, &rng, n, "abcdefghij");
    try std.testing.expectError(error.NameTooLong, makeName(&buf, &rng, config.max_slug_length + 1, "abcdefghij"));
}

test "fill works with a real std.Io" {
    var out: [16]u8 = undefined;
    fill(std.testing.io, &out);
    for (out) |c| try std.testing.expect(std.mem.indexOfScalar(u8, alphabet, c) != null);
}
