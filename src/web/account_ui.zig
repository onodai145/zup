//! The API key, the preferences, the resources and the FAQ (2b spec, sections 6, 7 and 9).
//! ui.zig has checked the session and, for a POST, the Origin and the token.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const clock = @import("../clock.zig");
const forms = @import("forms.zig");
const model = @import("../model.zig");
const outbox = @import("../mail/outbox.zig");
const pages = @import("pages.zig");
const texts = @import("../mail/texts.zig");
const ui = @import("ui.zig");
const view = @import("account_pages.zig");

/// uPste's `str_random(64)`: letters and digits.
const key_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
pub const key_len = 64;

/// `scheme://host[:port]/api/upload` of `UPLOAD_URL`. The API is not under the UI's prefix, and
/// the request's Host is not used: this ends up in commands people run.
pub fn apiUrl(arena: Allocator, upload_url: []const u8) Allocator.Error![]const u8 {
    const after_scheme = if (std.mem.indexOf(u8, upload_url, "://")) |i| i + 3 else 0;
    const end = std.mem.indexOfScalarPos(u8, upload_url, after_scheme, '/') orelse upload_url.len;
    return std.fmt.allocPrint(arena, "{s}/api/upload", .{upload_url[0..end]});
}

/// `n` letters and digits, each as likely as the others (the bytes that would favour some are skipped).
/// API keys are 64 of them (uPste's `str_random(64)`), confirmation codes 32.
pub fn randomText(io: Io, comptime n: usize) ![n]u8 {
    var out: [n]u8 = undefined;
    var made: usize = 0;
    while (made < out.len) {
        var raw: [n]u8 = undefined;
        try io.randomSecure(&raw);
        for (raw) |b| {
            // 248 = 4 * 62: the bytes above it would favour the first eight characters.
            if (b >= 248 or made == out.len) continue;
            out[made] = key_alphabet[b % key_alphabet.len];
            made += 1;
        }
    }
    return out;
}

fn randomKey(io: Io) ![key_len]u8 {
    return randomText(io, key_len);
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
    self.state.audit.record(.{ .event = .apikey_reset, .user = v.user.id, .ip = v.ip });
    try notifyKeyReset(self, arena, v.user);
    return self.redirect(arena, .see_other, "/?done=apikey");
}

/// Tells the owner by mail that the key was reset (spec 2d, section 10). The mail waits in the
/// queue: the page does not wait for the mail server.
fn notifyKeyReset(self: anytype, arena: Allocator, user: model.LoginUser) !void {
    const queue = self.state.mail orelse return;
    // zup's own reset page, under the UI's prefix: mail is on, or there would be no queue.
    const reset_url = try std.fmt.allocPrint(arena, "{s}{s}/password/email", .{ self.cfg.app_url, self.cfg.ui_base_path });
    queue.enqueue(.{
        .kind = .api_key_reset,
        .user_id = user.id,
        .to = user.email,
        .subject = texts.subject_api_key_reset,
        .body = try texts.apiKeyReset(arena, self.cfg.site_name, user.name, reset_url),
    });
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
    var problems: [2][]const u8 = undefined;
    var wrong: usize = 0;
    if (!self.state.zones.has(zone) and !std.mem.eql(u8, zone, stored.timezone)) {
        problems[wrong] = "Choose a timezone from the list.";
        wrong += 1;
    }
    if (items == null) {
        problems[wrong] = "Uploads per page must be a number from 4 to 50.";
        wrong += 1;
    }
    if (wrong > 0) {
        shown.message = .{ .is_error = true, .text = try std.mem.join(arena, " ", problems[0..wrong]) };
        return .{ .status = .bad_request, .body = try view.preferences(arena, self.ctx(), shown) };
    }
    var buf: [19]u8 = undefined;
    const now = clock.formatUtc(&buf, @intCast(@divFloor(now_ms, 1000)));
    // Looked at before the write: a save that changes nothing is not recorded (spec 4.5).
    const changed = !std.mem.eql(u8, zone, stored.timezone) or items.? != stored.pagination_items;
    try self.db.savePreferences(v.user.id, zone, items.?, now);
    if (changed) self.state.audit.record(.{ .event = .preferences_changed, .user = v.user.id, .ip = v.ip });
    return self.redirect(arena, .see_other, "/u/preferences?done=saved");
}

/// bash script of the original, with the two bugs fixed (2b spec, section 9).
const script_template = @embedFile("pstepw.sh");

/// One shell word, whatever is in it.
pub fn shellQuote(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "'{s}'", .{try std.mem.replaceOwned(u8, arena, s, "'", "'\\''")});
}

pub fn renderScript(arena: Allocator, upload_url: []const u8) Allocator.Error![]const u8 {
    const quoted = try shellQuote(arena, try apiUrl(arena, upload_url));
    return std.mem.replaceOwned(u8, arena, script_template, "@@API_URL@@", quoted);
}

fn sampleConfig(arena: Allocator, api_key: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena,
        \\#!/bin/bash
        \\
        \\# DO NOT SHARE YOUR KEY
        \\key={s}
        \\# Log URLs
        \\log=false
        \\# Log file location (if relevant)
        \\logfile="$HOME/.pstepw"
        \\# Copy links to clipboard after upload (requires xclip)
        \\clipboard=true
        \\# Send a notification when done
        \\notify=true
        \\# Open URL in browser
        \\browser=true
        \\
    , .{try shellQuote(arena, api_key)});
}

pub fn resources(self: anytype, arena: Allocator, v: ui.Viewer) !ui.Response {
    return .{ .body = try view.resources(arena, self.ctx(), .{
        .signed = try self.signed(v),
        .config = try sampleConfig(arena, v.user.apikey),
        .script = try renderScript(arena, self.cfg.upload_url),
    }) };
}

pub fn script(self: anytype, arena: Allocator) !ui.Response {
    return .{ .body = try renderScript(arena, self.cfg.upload_url), .content_type = "text/plain; charset=utf-8" };
}

pub fn faq(self: anytype, arena: Allocator, v: ui.Viewer) !ui.Response {
    return .{ .body = try view.faq(arena, self.ctx(), .{
        .signed = try self.signed(v),
        .owner_name = self.cfg.owner_name,
        .owner_email = self.cfg.owner_email,
        .owner_gpg = self.cfg.owner_gpg,
        .quota = self.cfg.user_storage_quota,
        .strip_exif = self.cfg.strip_exif,
    }) };
}

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;
const Outbox = outbox.Outbox;
const Recorder = @import("../mail/recorder.zig").Recorder;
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

test "reset key: the owner is told by mail, and the link comes from APP_URL" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    fx.cfg.app_url = "https://app.example.com";
    var rec: Recorder = .{ .gpa = testing.allocator, .io = testing.io };
    defer rec.deinit();
    var queue = try Outbox.init(testing.allocator, testing.io, rec.deliverer(), 8);
    defer queue.deinit();
    try queue.start();
    fx.state.mail = &queue;
    const me = try fx.signIn(t0);
    // under a prefix the fixture's helper (which fetches "/") does not apply: take the token by hand
    const token = fixture.tokenIn((try fx.get("/z/", me, t0)).body);
    const r = try fx.post("/z/u/resetkey", try std.fmt.allocPrint(fx.arena(), "csrf={s}", .{token}), me, t0);
    try testing.expectEqual(std.http.Status.see_other, r.status);
    try testing.expectEqualStrings("/z/?done=apikey", r.location.?);
    try rec.waitFor(1);
    const m = rec.get(0);
    try testing.expectEqual(outbox.Kind.api_key_reset, m.kind);
    try testing.expectEqual(@as(?u64, 7), m.user_id);
    try testing.expectEqualStrings("me@example.com", m.to);
    try testing.expectEqualStrings("API Key Reset", m.subject);
    try testing.expect(std.mem.startsWith(u8, m.body, "Hi me,\n\nSomebody, probably you, just reset your API key at uPste.\n"));
    try testing.expect(has(m.body, "resetting your password at https://app.example.com/z/password/email (you'll need"));
    // neither the old key nor the new one is in the mail
    try testing.expect(!has(m.body, "APIKEY7") and !has(m.body, fx.db.logins.items[0].apikey));
}

test "reset key: the page does not wait for the mail server" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    fx.cfg.app_url = "https://app.example.com";
    var gate: Io.Semaphore = .{};
    var rec: Recorder = .{ .gpa = testing.allocator, .io = testing.io, .gate = &gate };
    defer rec.deinit();
    var queue = try Outbox.init(testing.allocator, testing.io, rec.deliverer(), 8);
    defer queue.deinit();
    try queue.start();
    fx.state.mail = &queue;
    const me = try fx.signIn(t0);
    // the transport is stuck (the gate is shut) and the answer comes all the same
    const r = try fx.signedPost("/u/resetkey", me, "", t0);
    try testing.expectEqual(std.http.Status.see_other, r.status);
    try rec.waitStarted(1);
    gate.post(testing.io);
    try rec.waitFor(1);
    try testing.expectEqual(@as(usize, 1), rec.count());
}

test "reset key: a key that could not be stored sends no mail" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.addAccount(8, "other", "other@example.com", false);
    fx.cfg.app_url = "https://app.example.com";
    var rec: Recorder = .{ .gpa = testing.allocator, .io = testing.io };
    defer rec.deinit();
    var queue = try Outbox.init(testing.allocator, testing.io, rec.deliverer(), 8);
    defer queue.deinit();
    try queue.start();
    fx.state.mail = &queue;
    const me = try fx.signIn(t0);
    const other = try fx.signInAs("other%40example.com", t0);
    fx.db.duplicate_api_keys = 3;
    try testing.expectError(error.DuplicateName, fx.signedPost("/u/resetkey", me, "", t0));
    // the next mail to arrive is the other user's: nothing was queued for the one that failed
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/u/resetkey", other, "", t0)).status);
    try rec.waitFor(1);
    try testing.expectEqual(@as(?u64, 8), rec.get(0).user_id);
    try testing.expectEqualStrings("other@example.com", rec.get(0).to);
}

test "reset key: an address the mail rules refuse costs the page nothing" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    // uPste's validator let this through; the mail rules (spec 2d, section 4.1) do not
    try fx.addAccount(9, "odd", "\"odd name\"@example.com", false);
    try fx.addAccount(8, "other", "other@example.com", false);
    fx.cfg.app_url = "https://app.example.com";
    var rec: Recorder = .{ .gpa = testing.allocator, .io = testing.io };
    defer rec.deinit();
    var queue = try Outbox.init(testing.allocator, testing.io, rec.deliverer(), 8);
    defer queue.deinit();
    try queue.start();
    fx.state.mail = &queue;
    const odd = try fx.signInAs("%22odd%20name%22%40example.com", t0);
    const other = try fx.signInAs("other%40example.com", t0);
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/u/resetkey", odd, "", t0)).status);
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/u/resetkey", other, "", t0)).status);
    try rec.waitFor(1);
    try testing.expectEqual(@as(?u64, 8), rec.get(0).user_id);
}

test "preferences: defaults without a row, save, and the list page follows" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "a.png", "a.png", 1, 1797768000);
    const me = try fx.signIn(t0);
    const fresh = try fx.get("/u/preferences", me, t0);
    try testing.expectEqual(std.http.Status.ok, fresh.status);
    try testing.expect(has(fresh.body, "<option value=\"UTC\" selected>UTC</option>") and has(fresh.body, "value=\"6\""));
    const saved = try fx.signedPost("/u/preferences", me, "timezone=Asia%2FTokyo&pagination-items=50", t0);
    try testing.expectEqualStrings("/u/preferences?done=saved", saved.location.?);
    const again = try fx.getQuery("/u/preferences", "done=saved", me, t0);
    try testing.expect(has(again.body, "<option value=\"Asia/Tokyo\" selected>Asia/Tokyo</option>") and has(again.body, "value=\"50\""));
    try testing.expect(has(again.body, "Your preferences have been saved."));
    try testing.expect(has((try fx.get("/u/uploads", me, t0)).body, "2026-12-20 21:00:00 JST"));
}

test "preferences: a stored zone with stray spaces is sent back as it is" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedPreferences(7, "UTC ", 6);
    const me = try fx.signIn(t0);
    // Without a value attribute a browser would send the text with the space trimmed.
    try testing.expect(has((try fx.get("/u/preferences", me, t0)).body, "<option value=\"UTC \" selected>"));
}

test "preferences: when both fields are wrong, both are named" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const r = try fx.signedPost("/u/preferences", me, "timezone=Mars%2FBase&pagination-items=3", t0);
    try testing.expectEqual(std.http.Status.bad_request, r.status);
    try testing.expect(has(r.body, "Choose a timezone from the list. Uploads per page must be a number from 4 to 50."));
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

test "preferences: a change is recorded once, a save that changes nothing is not" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    const line = "level=info scope=audit event=preferences_changed user=7 ip=203.0.113.5\n";
    const cases = [_]struct { fields: []const u8, record: []const u8 }{
        // no row yet: the defaults are what is stored
        .{ .fields = "timezone=UTC&pagination-items=6", .record = "" },
        .{ .fields = "timezone=UTC&pagination-items=9", .record = line },
        .{ .fields = "timezone=UTC&pagination-items=9", .record = "" },
        .{ .fields = "timezone=Asia%2FTokyo&pagination-items=9", .record = line },
        // refused: nothing is saved
        .{ .fields = "timezone=Mars%2FBase&pagination-items=4", .record = "" },
    };
    for (cases) |c| {
        _ = try fx.signedPost("/u/preferences", me, c.fields, t0);
        try testing.expectEqualStrings(c.record, try fx.takeAudit());
    }
    // a stored zone that the list no longer has, sent back as it is
    try fx.db.savePreferences(7, "Old/Name", 9, "now");
    _ = try fx.signedPost("/u/preferences", me, "timezone=Old%2FName&pagination-items=9", t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
}

test "shellQuote keeps a quote inside the word" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("'abc'", try shellQuote(a, "abc"));
    try testing.expectEqualStrings("'a'\\''; rm -rf ~; '\\'''", try shellQuote(a, "a'; rm -rf ~; '"));
    try testing.expectEqualStrings("'$(x)`y`'", try shellQuote(a, "$(x)`y`"));
}

test "the script: the API URL once, quoted; the two bugs of the original are gone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const s = try renderScript(arena_state.allocator(), "https://files.example.com/");
    try testing.expect(std.mem.startsWith(u8, s, "#!/bin/bash\n"));
    try testing.expect(has(s, "api_url='https://files.example.com/api/upload'\n"));
    try testing.expect(!has(s, "@@"));
    try testing.expect(has(s, "\"$api_url\""));
    try testing.expect(has(s, "grep -o '\"url\":\"[^\"]*\"' | cut -d'\"' -f4"));
    try testing.expect(!has(s, "if [[ \"$#\" -eq 0 ]]"));
}

test "resources, script and FAQ" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    const page = try fx.loginPage("/z/login", t0);
    const signed_in = try fx.post("/z/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0);
    const me = fixture.cookiePair(signed_in.set_cookie.?);

    const res = try fx.get("/z/u/resources", me, t0);
    try testing.expect(has(res.body, "key=&#x27;APIKEY7&#x27;"));
    try testing.expect(has(res.body, "href=\"/z/u/resources/scripts/bash\""));
    try testing.expect(has(res.body, "pstepw"));

    const script_reply = try fx.get("/z/u/resources/scripts/bash", me, t0);
    try testing.expectEqualStrings("text/plain; charset=utf-8", script_reply.content_type);
    try testing.expect(std.mem.startsWith(u8, script_reply.body, "#!/bin/bash\n"));
    try testing.expect(!has(script_reply.body, "APIKEY7")); // the key lives in the config file only

    const unlimited = try fx.get("/z/u/faq", me, t0);
    try testing.expect(has(unlimited.body, "Yes, for JPEG and PNG files: EXIF data"));
    try testing.expect(!has(unlimited.body, "No. Files are stored exactly"));
    try testing.expect(has(unlimited.body, "There is no per-user storage limit."));
    try testing.expect(has(unlimited.body, "mailto:me@example.com"));
    try testing.expect(has(unlimited.body, "https://github.com/onodai145/zup/issues"));
    try testing.expect(!has(unlimited.body, "GPG"));
    fx.cfg.user_storage_quota = 100_000_000;
    fx.cfg.owner_gpg = "https://example.com/key.asc";
    const limited = try fx.get("/z/u/faq", me, t0);
    try testing.expect(has(limited.body, "Each user may store up to 100 MB."));
    try testing.expect(has(limited.body, "href=\"https://example.com/key.asc\""));
    fx.cfg.strip_exif = false;
    const kept = try fx.get("/z/u/faq", me, t0);
    try testing.expect(has(kept.body, "No. Files are stored exactly as you upload them"));
    try testing.expect(!has(kept.body, "Yes, for JPEG and PNG files"));

    for ([_][]const u8{ "/z/u/resources", "/z/u/resources/scripts/bash", "/z/u/faq", "/z/u/preferences" }) |path| {
        try testing.expectEqualStrings("/z/login", (try fx.get(path, null, t0)).location.?);
    }
}

test "a new API key is recorded, and the key is not" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    _ = try fx.signedPost("/u/resetkey", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=apikey_reset user=7 ip=203.0.113.5\n", try fx.takeAudit());
}
