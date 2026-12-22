//! Passwords, compatible with the PHP application (2a spec, section 7).
//! PHP stores `$2y$` bcrypt hashes and truncates passwords at 72 bytes; Zig's bcrypt writes
//! `$2b$` and, unless told otherwise, pre-hashes long passwords. Both are bridged here.
const std = @import("std");
const bcrypt = std.crypto.pwhash.bcrypt;

pub const hash_len = bcrypt.hash_length;
pub const Hash = [hash_len]u8;

/// Does `password` match the stored `$2y$`/`$2a$`/`$2b$` hash? Anything unusable (wrong length
/// or prefix, a NUL byte in the password) is a mismatch, never an error.
///
/// `$2y$` and `$2b$` only differ in the prefix (both mean the fixed bcrypt); the stored prefix
/// is rewritten to `$2b$` because Zig's `strVerify` compares against its own `$2b$` output.
pub fn verify(stored: []const u8, password: []const u8) bool {
    // PHP's crypt() reads the password as a C string: a NUL would end it there.
    if (std.mem.indexOfScalar(u8, password, 0) != null) return false;
    if (!isHash(stored)) return false;
    var buf: Hash = undefined;
    @memcpy(&buf, stored);
    buf[2] = 'b';
    bcrypt.strVerify(&buf, password, .{ .silently_truncate_password = true }) catch return false;
    return true;
}

/// Fewest characters and most bytes of a new password (2d spec, section 6.1). bcrypt reads 72 bytes:
/// anything longer is refused rather than cut.
pub const min_new_chars = 8;
pub const max_new_bytes = 72;

/// Why `pw`, typed a second time as `confirmation`, may not become a password; null when it may.
/// The text is for the form.
pub fn newPasswordProblem(pw: []const u8, confirmation: []const u8) ?[]const u8 {
    if (pw.len == 0) return "The password field is required.";
    if (!std.mem.eql(u8, pw, confirmation)) return "The password confirmation does not match.";
    if (pw.len > max_new_bytes) return "The password is too long (at most 72 bytes).";
    // `verify` turns a NUL away, so such a password could be set and never used.
    if (std.mem.indexOfScalar(u8, pw, 0) != null) return "The password contains characters that cannot be used.";
    const chars = std.unicode.utf8CountCodepoints(pw) catch return "The password contains characters that cannot be used.";
    if (chars < min_new_chars) return "The password must be at least 8 characters.";
    return null;
}

/// Is `stored` shaped like a bcrypt hash that `verify` can check at all?
pub fn isHash(stored: []const u8) bool {
    if (stored.len != hash_len) return false;
    return std.mem.startsWith(u8, stored, "$2y$") or std.mem.startsWith(u8, stored, "$2a$") or std.mem.startsWith(u8, stored, "$2b$");
}

/// A new hash in the form PHP writes (`$2y$`), so the PHP application can still verify it.
pub fn hash(io: std.Io, password: []const u8, rounds: u6) std.crypto.pwhash.Error!Hash {
    var out: Hash = undefined;
    const h = try bcrypt.strHash(password, .{
        .params = .{ .rounds_log = rounds, .silently_truncate_password = true },
        .encoding = .crypt,
    }, &out, io);
    std.debug.assert(h.len == hash_len);
    out[2] = 'y';
    return out;
}

/// True when the stored hash was made with another cost than `rounds` (PHP: `Hash::needsRehash`).
pub fn needsRehash(stored: []const u8, rounds: u6) bool {
    if (stored.len != hash_len) return false;
    const cost = std.fmt.parseInt(u6, stored[4..6], 10) catch return false;
    return cost != rounds;
}

/// SHA-256 of the stored hash: a session remembers it, and stops being valid when the password changes.
pub fn fingerprint(stored: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(stored, &out, .{});
    return out;
}

// Hashes made by PHP 8.5 (`password_hash($p, PASSWORD_BCRYPT, ["cost" => 4])`).
const php_correct_horse = "$2y$04$t2ineQWtS3RL9.YJ9fJvmOkL3GTuc8zsTNqKjttx9pHTaQzvJ4tt2";
const php_80_a = "$2y$04$.kD6MacBIpZ79ti/pBG6lOxgSbX0aFF86nZmmLoLizvF9QtQtMWb6";
const php_japanese = "$2y$04$WlWikifr/aSlW4vD0wjmFe2ar6bIrBUWlsa3gkA5dBlWsbpFybAa2";
// Made by `hash()` below for 80 times "a" at cost 10, and accepted by PHP's `password_verify`.
const zup_80_a_cost10 = "$2y$10$.Os16OwYO6hly9lNKkns4.jrTGpjCc2LKjMezdvqxgUAMQpKXb1D6";

fn repeat(buf: []u8, ch: u8) []const u8 {
    @memset(buf, ch);
    return buf;
}

test "hashes made by PHP verify" {
    try std.testing.expect(verify(php_correct_horse, "correct horse"));
    try std.testing.expect(!verify(php_correct_horse, "correct horse "));
    try std.testing.expect(!verify(php_correct_horse, "Correct horse"));
    try std.testing.expect(!verify(php_correct_horse, ""));
    try std.testing.expect(verify(php_japanese, "日本語パスワード"));
}

test "passwords are truncated at 72 bytes like PHP" {
    var buf: [80]u8 = undefined;
    const a80 = repeat(&buf, 'a');
    try std.testing.expect(verify(php_80_a, a80));
    // the 73rd byte on does not matter, in either direction
    try std.testing.expect(verify(php_80_a, a80[0..72]));
    var other: [75]u8 = undefined;
    @memset(other[0..72], 'a');
    @memcpy(other[72..], "XYZ");
    try std.testing.expect(verify(php_80_a, &other));
    try std.testing.expect(!verify(php_80_a, a80[0..71]));
}

test "a hash made by zup, which PHP accepted, verifies" {
    var buf: [80]u8 = undefined;
    try std.testing.expect(verify(zup_80_a_cost10, repeat(&buf, 'a')));
}

test "other prefixes of the same algorithm are read, unknown or broken hashes are a mismatch" {
    var as_b: [hash_len]u8 = undefined;
    @memcpy(&as_b, php_correct_horse);
    as_b[2] = 'b';
    try std.testing.expect(verify(&as_b, "correct horse"));
    as_b[2] = 'a';
    try std.testing.expect(verify(&as_b, "correct horse"));
    as_b[2] = 'x';
    try std.testing.expect(!verify(&as_b, "correct horse"));
    try std.testing.expect(!verify("", "correct horse"));
    try std.testing.expect(!verify("x", "correct horse"));
    try std.testing.expect(!verify(php_correct_horse[0..59], "correct horse"));
    try std.testing.expect(!verify("$1$aaaaaaaa$aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "x"));
    // a stored value of the right length that is not a hash at all
    try std.testing.expect(!verify("$2y$04$!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!", "x"));
}

test "a NUL byte in the password never matches" {
    // PHP would have hashed only what precedes the NUL, so this must not match "correct horse".
    try std.testing.expect(!verify(php_correct_horse, "correct horse\x00 and more"));
}

test "hash writes the PHP prefix and verifies" {
    const io = std.testing.io;
    const h = try hash(io, "s3cret", 4);
    try std.testing.expect(std.mem.startsWith(u8, &h, "$2y$04$"));
    try std.testing.expect(verify(&h, "s3cret"));
    try std.testing.expect(!verify(&h, "s3cret!"));
    const h2 = try hash(io, "s3cret", 4);
    try std.testing.expect(!std.mem.eql(u8, &h, &h2)); // fresh salt every time
}

test "a long password is hashed the way PHP does: only its first 72 bytes count" {
    const io = std.testing.io;
    var buf: [80]u8 = undefined;
    const a80 = repeat(&buf, 'a');
    const h = try hash(io, a80, 4);
    var other: [75]u8 = undefined;
    @memset(other[0..72], 'a');
    @memcpy(other[72..], "XYZ");
    try std.testing.expect(verify(&h, &other)); // PHP would accept this too
    try std.testing.expect(verify(&h, a80[0..72]));
    try std.testing.expect(!verify(&h, a80[0..71]));
}

test "needsRehash compares the cost" {
    try std.testing.expect(!needsRehash(php_correct_horse, 4));
    try std.testing.expect(needsRehash(php_correct_horse, 10));
    try std.testing.expect(needsRehash(zup_80_a_cost10, 12));
    try std.testing.expect(!needsRehash(zup_80_a_cost10, 10));
    try std.testing.expect(!needsRehash("garbage", 10));
}

test "fingerprint tells hashes apart" {
    try std.testing.expect(!std.mem.eql(u8, &fingerprint(php_correct_horse), &fingerprint(php_80_a)));
    try std.testing.expectEqualSlices(u8, &fingerprint(php_80_a), &fingerprint(php_80_a));
}

test "newPasswordProblem: eight characters to 72 bytes, typed twice" {
    const t = std.testing;
    try t.expect(newPasswordProblem("abcdefgh", "abcdefgh") == null);
    try t.expectEqualStrings("The password field is required.", newPasswordProblem("", "").?);
    try t.expectEqualStrings("The password confirmation does not match.", newPasswordProblem("abcdefgh", "abcdefgH").?);
    try t.expectEqualStrings("The password must be at least 8 characters.", newPasswordProblem("abcdefg", "abcdefg").?);
    // characters, not bytes: seven of them in 21 bytes are still seven
    try t.expectEqualStrings("The password must be at least 8 characters.", newPasswordProblem("あいうえおかき", "あいうえおかき").?);
    try t.expect(newPasswordProblem("あいうえおかきく", "あいうえおかきく") == null);
    const at_limit: [72]u8 = @splat('x');
    const over: [73]u8 = @splat('x');
    try t.expect(newPasswordProblem(&at_limit, &at_limit) == null);
    try t.expectEqualStrings("The password is too long (at most 72 bytes).", newPasswordProblem(&over, &over).?);
}

test "newPasswordProblem: what a sign-in could never match is refused" {
    const t = std.testing;
    const nul = "abcd\x00efgh";
    try t.expectEqualStrings("The password contains characters that cannot be used.", newPasswordProblem(nul, nul).?);
    const not_utf8 = "abcdefg\xff";
    try t.expectEqualStrings("The password contains characters that cannot be used.", newPasswordProblem(not_utf8, not_utf8).?);
    // the reason for the first: `verify` turns every password with a NUL away
    const h = try hash(t.io, nul, 4);
    try t.expect(!verify(&h, nul));
}
