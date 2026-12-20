//! Parsing of the two request inputs the UI reads: an `application/x-www-form-urlencoded`
//! string (a POST body or the query) and the `Cookie` header. Both are bounded by the callers.
const std = @import("std");

/// Largest POST body the UI reads (413 above this).
pub const max_body: usize = 8 * 1024;

/// The percent-decoded value of the first field called `name`; null when absent.
/// `+` is a space; an invalid `%` sequence is kept as written.
pub fn field(arena: std.mem.Allocator, encoded: []const u8, name: []const u8) std.mem.Allocator.Error!?[]const u8 {
    var pairs = std.mem.splitScalar(u8, encoded, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        if (!std.mem.eql(u8, try decode(arena, pair[0..eq]), name)) continue;
        return try decode(arena, if (eq < pair.len) pair[eq + 1 ..] else "");
    }
    return null;
}

fn decode(arena: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, s);
    for (out) |*ch| {
        if (ch.* == '+') ch.* = ' ';
    }
    return std.Uri.percentDecodeInPlace(out);
}

/// The value of the cookie `name`. Null when it is absent, and also when it appears more than
/// once: with duplicates the browser's order is not something to trust (a sibling host can plant
/// a second cookie of the same name), so such a request is treated as having no session.
pub fn cookie(header: ?[]const u8, name: []const u8) ?[]const u8 {
    const h = header orelse return null;
    var found: ?[]const u8 = null;
    var parts = std.mem.splitScalar(u8, h, ';');
    while (parts.next()) |part| {
        const p = std.mem.trim(u8, part, " \t");
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse continue;
        if (!std.mem.eql(u8, p[0..eq], name)) continue;
        if (found != null) return null;
        found = p[eq + 1 ..];
    }
    return found;
}

test "field decodes percent escapes and plus" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const body = "email=a%40b.example&password=p%26w+d%3D&csrf=T";
    try std.testing.expectEqualStrings("a@b.example", (try field(a, body, "email")).?);
    try std.testing.expectEqualStrings("p&w d=", (try field(a, body, "password")).?);
    try std.testing.expectEqualStrings("T", (try field(a, body, "csrf")).?);
    try std.testing.expect((try field(a, body, "missing")) == null);
}

test "field: first occurrence wins, empty values, no value, bad escapes, utf-8" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("1", (try field(a, "k=1&k=2", "k")).?);
    try std.testing.expectEqualStrings("", (try field(a, "k=&j=2", "k")).?);
    try std.testing.expectEqualStrings("", (try field(a, "k&j=2", "k")).?);
    try std.testing.expectEqualStrings("100%zz", (try field(a, "k=100%25zz", "k")).?);
    try std.testing.expectEqualStrings("%zz", (try field(a, "k=%zz", "k")).?);
    try std.testing.expectEqualStrings("日本", (try field(a, "k=%E6%97%A5%E6%9C%AC", "k")).?);
    try std.testing.expect((try field(a, "", "k")) == null);
    // an encoded key matches too
    try std.testing.expectEqualStrings("v", (try field(a, "%6B=v", "k")).?);
    // the value of another field containing "k=" does not count
    try std.testing.expect((try field(a, "x=k%3D1", "k")) == null);
}

test "cookie picks the named one out of a header" {
    try std.testing.expectEqualStrings("abc", cookie("zup_session=abc", "zup_session").?);
    try std.testing.expectEqualStrings("abc", cookie("a=1; zup_session=abc; b=2", "zup_session").?);
    try std.testing.expectEqualStrings("abc", cookie("a=1;zup_session=abc", "zup_session").?);
    try std.testing.expect(cookie("a=1; b=2", "zup_session") == null);
    try std.testing.expect(cookie(null, "zup_session") == null);
    try std.testing.expect(cookie("", "zup_session") == null);
    // a longer name that merely starts with the wanted one is another cookie
    try std.testing.expect(cookie("zup_session2=abc", "zup_session") == null);
    try std.testing.expect(cookie("xzup_session=abc", "zup_session") == null);
}

test "cookie sent twice counts as absent" {
    try std.testing.expect(cookie("zup_session=a; zup_session=b", "zup_session") == null);
    try std.testing.expect(cookie("zup_session=a; x=1; zup_session=a", "zup_session") == null);
}
