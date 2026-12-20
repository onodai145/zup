//! The API key, the preferences, the resources and the FAQ (2b spec, sections 6, 7 and 9).
//! ui.zig has checked the session and, for a POST, the Origin and the token.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const clock = @import("../clock.zig");
const forms = @import("forms.zig");
const model = @import("../model.zig");
const pages = @import("pages.zig");
const ui = @import("ui.zig");
const view = @import("account_pages.zig");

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

/// 4..50, digits only (the rule of uPste's validator).
fn parseItems(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    for (raw) |ch| if (!std.ascii.isDigit(ch)) return null;
    const n = std.fmt.parseInt(i64, raw, 10) catch return null;
    if (n < model.Preferences.min_items or n > model.Preferences.max_items) return null;
    return n;
}

pub fn preferences(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer, now_ms: i64) !ui.Response {
    const stored = (try self.db.findPreferences(arena, v.user.id)) orelse model.Preferences{};
    var shown: view.PreferencesView = .{
        .signed = try self.signed(v),
        .zones = self.state.zones.names,
        .timezone = stored.timezone,
        .items = std.math.clamp(stored.pagination_items, model.Preferences.min_items, model.Preferences.max_items),
    };
    if (req.method != .POST) {
        shown.message = pages.doneMessage(try forms.field(arena, req.query, "done"));
        return .{ .body = try view.preferences(arena, self.ctx(), shown) };
    }
    const zone = (try forms.field(arena, req.body, "timezone")) orelse "";
    const items = parseItems((try forms.field(arena, req.body, "pagination-items")) orelse "");
    var problem: ?[]const u8 = null;
    if (!self.state.zones.has(zone) and !std.mem.eql(u8, zone, stored.timezone)) problem = "Choose a timezone from the list.";
    if (items == null) problem = "Uploads per page must be a number from 4 to 50.";
    if (problem) |text| {
        shown.message = .{ .is_error = true, .text = text };
        return .{ .status = .bad_request, .body = try view.preferences(arena, self.ctx(), shown) };
    }
    var buf: [19]u8 = undefined;
    const now = clock.formatUtc(&buf, @intCast(@divFloor(now_ms, 1000)));
    try self.db.savePreferences(v.user.id, zone, items.?, now);
    return self.redirect(arena, .see_other, "/u/preferences?done=saved");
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

test "preferences: defaults without a row, save, and the list page follows" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "a.png", "a.png", 1, 1797768000);
    const me = try fx.signIn(t0);
    const fresh = try fx.get("/u/preferences", me, t0);
    try testing.expectEqual(std.http.Status.ok, fresh.status);
    try testing.expect(has(fresh.body, "<option selected>UTC</option>") and has(fresh.body, "value=\"6\""));
    const saved = try fx.signedPost("/u/preferences", me, "timezone=Asia%2FTokyo&pagination-items=50", t0);
    try testing.expectEqualStrings("/u/preferences?done=saved", saved.location.?);
    const again = try fx.getQuery("/u/preferences", "done=saved", me, t0);
    try testing.expect(has(again.body, "<option selected>Asia/Tokyo</option>") and has(again.body, "value=\"50\""));
    try testing.expect(has(again.body, "Your preferences have been saved."));
    try testing.expect(has((try fx.get("/u/uploads", me, t0)).body, "2026-12-20 21:00:00 JST"));
}

test "preferences: what is not allowed is a 400 and changes nothing" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedPreferences(7, "Old/Name", 9);
    const me = try fx.signIn(t0);
    for ([_][]const u8{
        "timezone=Mars%2FBase&pagination-items=9",
        "timezone=..%2F..%2Fetc%2Fpasswd&pagination-items=9",
        "pagination-items=9",
        "timezone=UTC&pagination-items=3",
        "timezone=UTC&pagination-items=51",
        "timezone=UTC&pagination-items=abc",
        "timezone=UTC&pagination-items=",
        "timezone=UTC&pagination-items=-9",
        "timezone=UTC",
    }) |fields| {
        const r = try fx.signedPost("/u/preferences", me, fields, t0);
        try testing.expectEqual(std.http.Status.bad_request, r.status);
        try testing.expect(has(r.body, "role=\"alert\""));
    }
    try testing.expectEqualStrings("Old/Name", fx.db.prefs.items[0].timezone);
    try testing.expectEqual(@as(i64, 9), fx.db.prefs.items[0].pagination_items);
    // The stored value may be kept, even though the list does not offer it.
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/u/preferences", me, "timezone=Old%2FName&pagination-items=4", t0)).status);
    try testing.expectEqual(std.http.Status.forbidden, (try fx.post("/u/preferences", "timezone=UTC&pagination-items=9", me, t0)).status);
}
