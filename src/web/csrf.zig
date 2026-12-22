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

/// What a `my_time` signs, ahead of the seconds. The login form's token is made with the same key
/// from a value the visitor chooses (the login cookie), so without a prefix of its own the one
/// could be passed off as the other.
const time_prefix = "zup-my-time-v1:";
/// A form must have waited this long (seconds), and may be this old at most (2d spec, section 11).
pub const min_form_age_s: i64 = 5;
pub const max_form_age_s: i64 = 24 * 60 * 60;

fn timeMac(key: *const LoginKey, issued_s: i64) [Hmac.mac_length]u8 {
    var buf: [time_prefix.len + 20]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, time_prefix ++ "{d}", .{issued_s}) catch unreachable;
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, msg, key);
    return mac;
}

/// The `my_time` of a form made at `now_s`: the second, a dot, and its signature in hex.
pub fn timeToken(arena: std.mem.Allocator, key: *const LoginKey, now_s: i64) std.mem.Allocator.Error![]u8 {
    const hex = std.fmt.bytesToHex(timeMac(key, now_s), .lower);
    return std.fmt.allocPrint(arena, "{d}.{s}", .{ now_s, &hex });
}

pub const TimeVerdict = enum { ok, too_early, stale, forged };

/// Is `submitted` a `my_time` of this server, and is the form of the right age? The server keeps
/// nothing: the signature is the whole proof (a restart changes the key, so old forms are "forged").
pub fn checkTime(key: *const LoginKey, submitted: ?[]const u8, now_s: i64) TimeVerdict {
    const s = submitted orelse return .forged;
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse return .forged;
    if (dot == 0 or dot > 19 or s.len - dot - 1 != Hmac.mac_length * 2) return .forged;
    for (s[0..dot]) |ch| if (!std.ascii.isDigit(ch)) return .forged;
    const issued = std.fmt.parseInt(i64, s[0..dot], 10) catch return .forged;
    var got: [Hmac.mac_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&got, s[dot + 1 ..]) catch return .forged;
    if (!std.crypto.timing_safe.eql([Hmac.mac_length]u8, timeMac(key, issued), got)) return .forged;
    const age = now_s - issued;
    if (age < min_form_age_s) return .too_early;
    if (age > max_form_age_s) return .stale;
    return .ok;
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

test "timeToken: the seconds, a dot, and the HMAC of a prefixed message in hex" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const key: LoginKey = @splat(0x0b);
    // computed independently (Python: hmac.new(bytes([0x0b])*32, b"zup-my-time-v1:1800000000", sha256))
    try std.testing.expectEqualStrings(
        "1800000000.15bc977da233aa0678f61467bcb7fab8d8f051713255037c732e0eb4f84729f4",
        try timeToken(a, &key, 1800000000),
    );
    try std.testing.expectEqualStrings(
        "7.ce0639d1edcb6ba17e8f722269de5f6dbd2f96450d6e771bb3f2d0cae93e09fc",
        try timeToken(a, &key, 7),
    );
}

test "checkTime: five seconds to a day, signed by this key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const key: LoginKey = @splat(0x0b);
    const made: i64 = 1800000000;
    const token = try timeToken(a, &key, made);
    try std.testing.expectEqual(TimeVerdict.too_early, checkTime(&key, token, made));
    try std.testing.expectEqual(TimeVerdict.too_early, checkTime(&key, token, made + 4));
    try std.testing.expectEqual(TimeVerdict.ok, checkTime(&key, token, made + 5));
    try std.testing.expectEqual(TimeVerdict.ok, checkTime(&key, token, made + 86400));
    try std.testing.expectEqual(TimeVerdict.stale, checkTime(&key, token, made + 86401));
    // a form from the future is not a form that has waited
    try std.testing.expectEqual(TimeVerdict.too_early, checkTime(&key, token, made - 100));
}

test "checkTime: a value that is not ours is forged, whatever else it says" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const key: LoginKey = @splat(0x0b);
    const other: LoginKey = @splat(0x0c);
    const token = try timeToken(a, &key, 1800000000);
    const now: i64 = 1800000100;
    try std.testing.expectEqual(TimeVerdict.forged, checkTime(&other, token, now));
    try std.testing.expectEqual(TimeVerdict.forged, checkTime(&key, null, now));
    try std.testing.expectEqual(TimeVerdict.forged, checkTime(&key, "", now));
    try std.testing.expectEqual(TimeVerdict.forged, checkTime(&key, "1800000000", now));
    try std.testing.expectEqual(TimeVerdict.forged, checkTime(&key, ".", now));
    try std.testing.expectEqual(TimeVerdict.forged, checkTime(&key, "x.0000000000000000000000000000000000000000000000000000000000000000", now));
    // another time with this signature
    var moved = try a.dupe(u8, token);
    moved[9] = '1';
    try std.testing.expectEqual(TimeVerdict.forged, checkTime(&key, moved, now));
    // a signature one hex digit short, or one long
    try std.testing.expectEqual(TimeVerdict.forged, checkTime(&key, token[0 .. token.len - 1], now));
    const longer = try std.fmt.allocPrint(a, "{s}0", .{token});
    try std.testing.expectEqual(TimeVerdict.forged, checkTime(&key, longer, now));
    // a number that does not fit
    try std.testing.expectEqual(TimeVerdict.forged, checkTime(&key, "99999999999999999999.0000000000000000000000000000000000000000000000000000000000000000", now));
}

test "checkTime: the login form's signature cannot stand in for one of this prefix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const key: LoginKey = @splat(0x0b);
    // The login cookie is chosen by the visitor: with "1800000000" as that value, the token the
    // server hands out is HMAC(key, "1800000000"), the same key and no prefix.
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, "1800000000", &key);
    const hex = std.fmt.bytesToHex(mac, .lower);
    const lifted = try std.fmt.allocPrint(a, "1800000000.{s}", .{&hex});
    try std.testing.expectEqual(TimeVerdict.forged, checkTime(&key, lifted, 1800000100));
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
