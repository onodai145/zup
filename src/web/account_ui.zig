//! The API key, the preferences, the resources and the FAQ (2b spec, sections 6, 7 and 9).
//! ui.zig has checked the session and, for a POST, the Origin and the token.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const clock = @import("../clock.zig");
const ui = @import("ui.zig");

/// uPste's `str_random(64)`: letters and digits.
const key_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
const key_len = 64;

/// `scheme://host[:port]/api/upload` of `UPLOAD_URL`. The API is not under the UI's prefix, and
/// the request's Host is not used: this ends up in commands people run.
pub fn apiUrl(arena: Allocator, upload_url: []const u8) Allocator.Error![]const u8 {
    const after_scheme = if (std.mem.indexOf(u8, upload_url, "://")) |i| i + 3 else 0;
    const end = std.mem.indexOfScalarPos(u8, upload_url, after_scheme, '/') orelse upload_url.len;
    return std.fmt.allocPrint(arena, "{s}/api/upload", .{upload_url[0..end]});
}

fn randomKey(io: Io) ![key_len]u8 {
    var out: [key_len]u8 = undefined;
    var n: usize = 0;
    while (n < out.len) {
        var raw: [key_len]u8 = undefined;
        try io.randomSecure(&raw);
        for (raw) |b| {
            // 248 = 4 * 62: the bytes above it would favour the first eight characters.
            if (b >= 248 or n == out.len) continue;
            out[n] = key_alphabet[b % key_alphabet.len];
            n += 1;
        }
    }
    return out;
}

/// The old key stops working at once. Sessions stay: they hang on the password, not the key.
pub fn resetKey(self: anytype, arena: Allocator, v: ui.Viewer, now_ms: i64) !ui.Response {
    var buf: [19]u8 = undefined;
    const now = clock.formatUtc(&buf, @intCast(@divFloor(now_ms, 1000)));
    var attempts: u32 = 1;
    while (true) : (attempts += 1) {
        const key = try randomKey(self.io);
        self.db.updateApiKey(v.user.id, &key, now) catch |err| {
            if (err == error.DuplicateName and attempts < 3) continue;
            return err;
        };
        break;
    }
    return self.redirect(arena, .see_other, "/?done=apikey");
}

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;
const fixture = @import("ui_fixture.zig");
const Fx = fixture.Fx;
const t0 = fixture.t0;
const has = fixture.has;

test "apiUrl is the origin of UPLOAD_URL, not the UI's prefix or the file path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("https://files.example.com/api/upload", try apiUrl(a, "https://files.example.com/"));
    try testing.expectEqualStrings("http://files.localhost:18080/api/upload", try apiUrl(a, "http://files.localhost:18080/f/"));
}

test "reset key: a new 64 character key, shown on the account page" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const before = try fx.get("/", me, t0);
    try testing.expect(has(before.body, "action=\"/u/resetkey\""));
    try testing.expect(has(before.body, "curl -F key=APIKEY7 -F file=@example.png https://files.example.com/api/upload"));
    const r = try fx.signedPost("/u/resetkey", me, "", t0);
    try testing.expectEqual(std.http.Status.see_other, r.status);
    try testing.expectEqualStrings("/?done=apikey", r.location.?);
    const key = fx.db.logins.items[0].apikey;
    try testing.expectEqual(@as(usize, 64), key.len);
    for (key) |ch| try testing.expect(std.ascii.isAlphanumeric(ch));
    const after = try fx.getQuery("/", "done=apikey", me, t0);
    try testing.expect(has(after.body, "Your API key has been changed.") and has(after.body, key));
    const first = try fx.arena().dupe(u8, key);
    _ = try fx.signedPost("/u/resetkey", me, "", t0);
    try testing.expect(!std.mem.eql(u8, first, fx.db.logins.items[0].apikey));
}

test "reset key: needs a POST with the token; a taken key is drawn again, three times at most" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    try testing.expectEqual(std.http.Status.method_not_allowed, (try fx.get("/u/resetkey", me, t0)).status);
    try testing.expectEqual(std.http.Status.forbidden, (try fx.post("/u/resetkey", "", me, t0)).status);
    try testing.expectEqualStrings("APIKEY7", fx.db.logins.items[0].apikey);
    fx.db.duplicate_api_keys = 2;
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/u/resetkey", me, "", t0)).status);
    fx.db.duplicate_api_keys = 3;
    try testing.expectError(error.DuplicateName, fx.signedPost("/u/resetkey", me, "", t0));
}
