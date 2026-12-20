//! CSRF tokens and the `Origin` check (2a spec, section 8). The token (the session's, or before
//! sign-in the one derived from a cookie) is the protection; `Origin` is a second line, and compares the host only, not the scheme: TLS
//! is usually ended at a proxy, so the scheme seen here may differ from the one the browser used.
const std = @import("std");
const session = @import("session.zig");
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

/// Key of the tokens for visitors without a session. Made at startup and kept in memory only.
pub const LoginKey = [32]u8;

/// The login form's token for the visitor whose login cookie has this value. The server keeps
/// nothing per visitor: opening the form cannot use anything up.
pub fn loginToken(key: *const LoginKey, cookie_value: []const u8) session.Token {
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, cookie_value, key);
    var out: session.Token = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&out, &mac);
    return out;
}

/// Constant-time comparison of the submitted token with the session's.
pub fn tokenMatches(expected: *const session.Token, submitted: ?[]const u8) bool {
    const got = submitted orelse return false;
    if (got.len != session.id_len) return false;
    return std.crypto.timing_safe.eql(session.Token, expected.*, got[0..session.id_len].*);
}

/// False only when an `Origin` header is present and names another host than `host_header`
/// (the request's `Host`, port included). `Origin: null` is refused.
pub fn originOk(origin: ?[]const u8, host_header: []const u8) bool {
    const o = origin orelse return true;
    const rest = if (std.mem.startsWith(u8, o, "https://"))
        o["https://".len..]
    else if (std.mem.startsWith(u8, o, "http://"))
        o["http://".len..]
    else
        return false;
    return rest.len > 0 and std.ascii.eqlIgnoreCase(rest, host_header);
}

test "tokenMatches needs the exact token" {
    const t: session.Token = ("abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG").*;
    try std.testing.expect(tokenMatches(&t, &t));
    try std.testing.expect(!tokenMatches(&t, null));
    try std.testing.expect(!tokenMatches(&t, ""));
    try std.testing.expect(!tokenMatches(&t, t[0..42]));
    var other = t;
    other[42] = 'H';
    try std.testing.expect(!tokenMatches(&t, &other));
    var longer: [44]u8 = undefined;
    @memcpy(longer[0..43], &t);
    longer[43] = 'x';
    try std.testing.expect(!tokenMatches(&t, &longer));
}

test "loginToken is the HMAC-SHA256 of the cookie value, in base64url" {
    const key: LoginKey = @splat(0x0b);
    // computed independently (Python: hmac.new(bytes([0x0b])*32, b"cookie-value", sha256))
    try std.testing.expectEqualStrings("iQMopaYAkdFWXg1yBlP7Ufjwb9gBV8dQhDnYxhkNqt8", &loginToken(&key, "cookie-value"));
    const other: LoginKey = @splat(0x0c);
    try std.testing.expect(!std.mem.eql(u8, &loginToken(&key, "cookie-value"), &loginToken(&other, "cookie-value")));
    try std.testing.expect(!std.mem.eql(u8, &loginToken(&key, "cookie-value"), &loginToken(&key, "cookie-valuf")));
}

test "originOk" {
    try std.testing.expect(originOk(null, "a.example.com"));
    try std.testing.expect(originOk("https://a.example.com", "a.example.com"));
    try std.testing.expect(originOk("http://a.example.com", "a.example.com")); // scheme is not compared
    try std.testing.expect(originOk("https://A.Example.com", "a.example.com"));
    try std.testing.expect(originOk("http://127.0.0.1:18080", "127.0.0.1:18080"));
    try std.testing.expect(!originOk("https://evil.example", "a.example.com"));
    try std.testing.expect(!originOk("https://a.example.com.evil.example", "a.example.com"));
    try std.testing.expect(!originOk("https://a.example.com:8443", "a.example.com"));
    try std.testing.expect(!originOk("https://a.example.com/path", "a.example.com"));
    try std.testing.expect(!originOk("null", "a.example.com"));
    try std.testing.expect(!originOk("", "a.example.com"));
    try std.testing.expect(!originOk("https://", ""));
    try std.testing.expect(!originOk("file://a.example.com", "a.example.com"));
}
