//! Approving and rejecting account requests (2d spec, section 9). ui.zig has checked the session,
//! that the viewer is an admin and, for a POST, the Origin and the token before anything here runs,
//! and that mail is on and approval is required.
const std = @import("std");
const Allocator = std.mem.Allocator;
const admin_ui = @import("admin_ui.zig");
const clock = @import("../clock.zig");
const forms = @import("forms.zig");
const model = @import("../model.zig");
const outbox = @import("../mail/outbox.zig");
const pages = @import("pages.zig");
const texts = @import("../mail/texts.zig");
const tz = @import("tz.zig");
const ui = @import("ui.zig");
const uploads_ui = @import("uploads_ui.zig");
const view = @import("requests_pages.zig");
const fixture = @import("ui_fixture.zig");

fn requireConfirmed(self: anytype) bool {
    return self.cfg.require_email_verification;
}

/// Waits for an answer: not banned, not approved, and confirmed when that is required.
fn waiting(self: anytype, a: model.Account) bool {
    return !a.banned and !a.enabled and (!requireConfirmed(self) or a.confirmed);
}

pub fn list(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer) !ui.Response {
    const prefs = (try self.db.findPreferences(arena, v.user.id)) orelse model.Preferences{};
    const per = uploads_ui.perPage(prefs);
    const last = uploads_ui.lastPage(try self.db.countRequests(requireConfirmed(self)), per);
    const page = uploads_ui.pageNumber(try forms.field(arena, req.query, "page"), last);
    const accounts = try self.db.listRequests(arena, requireConfirmed(self), per, (page - 1) * per);
    const zone = try tz.open(arena, self.io, self.state.zone_dir, prefs.timezone);
    const rows = try arena.alloc(view.Row, accounts.len);
    for (accounts, rows) |a, *row| {
        var stamp: [tz.stamp_len]u8 = undefined;
        row.* = .{
            .id = a.id,
            .name = a.name,
            .email = a.email,
            .registered = if (a.created) |t| try arena.dupe(u8, tz.format(&stamp, zone, t)) else "-",
        };
    }
    return .{ .body = try view.list(arena, self.ctx(), .{
        .signed = try self.signed(v),
        .message = pages.doneMessage(try forms.field(arena, req.query, "done")),
        .rows = rows,
        .page = page,
        .last_page = last,
    }) };
}

/// A POST: the account is approved, and then told.
pub fn accept(self: anytype, arena: Allocator, v: ui.Viewer, id: u64, now_ms: i64) !ui.Response {
    const mail = self.state.mail orelse return self.notFound(arena);
    const target = (try self.db.findAccount(arena, id)) orelse return self.notFound(arena);
    if (!waiting(self, target)) return self.notFound(arena);
    if (!admin_ui.mayManage(v.user.id, target)) return admin_ui.refused(self, arena, v, id, "accept", true);
    var buf: [19]u8 = undefined;
    const now = clock.formatUtc(&buf, @intCast(@divFloor(now_ms, 1000)));
    if (!try self.db.acceptUser(v.user.id, id, requireConfirmed(self), now)) {
        // No row changed. The rule comes before the state, as in 2c: a refused write is never
        // taken for one already done.
        const now_is = (try self.db.findAccount(arena, id)) orelse return self.notFound(arena);
        if (!admin_ui.mayManage(v.user.id, now_is)) return admin_ui.refused(self, arena, v, id, "accept", true);
        // Someone else approved it first: the result is what was asked for, and they sent the mail.
        if (now_is.enabled and !now_is.banned) return self.redirect(arena, .see_other, "/a/users/requests?done=accepted");
        if (!waiting(self, now_is)) return self.notFound(arena);
        return error.AdminWriteFailed;
    }
    const login_url = try std.fmt.allocPrint(arena, "{s}{s}/login", .{ self.cfg.app_url, self.cfg.ui_base_path });
    mail.enqueue(.{
        .kind = .accepted,
        .user_id = id,
        .to = target.email,
        .subject = texts.subject_accepted,
        .body = try texts.accepted(arena, self.cfg.site_name, target.name, login_url),
    });
    self.state.audit.record(.{ .event = .user_accepted, .user = v.user.id, .ip = v.ip, .target = id, .target_name = target.name });
    return self.redirect(arena, .see_other, "/a/users/requests?done=accepted");
}

/// GET asks; POST deletes the account, and then tells the applicant. The name and the address are
/// read before the row goes, and the mail is queued only once it is gone.
pub fn reject(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer, id: u64) !ui.Response {
    const mail = self.state.mail orelse return self.notFound(arena);
    const write = req.method == .POST;
    const target = (try self.db.findAccount(arena, id)) orelse return self.notFound(arena);
    if (!waiting(self, target)) return self.notFound(arena);
    if (!admin_ui.mayManage(v.user.id, target)) return admin_ui.refused(self, arena, v, id, "reject", write);
    if (!write) {
        return .{ .body = try view.confirmReject(arena, self.ctx(), .{ .signed = try self.signed(v), .id = id, .name = target.name, .email = target.email }) };
    }
    if (!try self.db.rejectUser(v.user.id, id, requireConfirmed(self))) {
        const now_is = (try self.db.findAccount(arena, id)) orelse return self.notFound(arena);
        if (!admin_ui.mayManage(v.user.id, now_is)) return admin_ui.refused(self, arena, v, id, "reject", true);
        if (!waiting(self, now_is)) return self.notFound(arena);
        return error.AdminWriteFailed;
    }
    mail.enqueue(.{
        .kind = .rejected,
        .user_id = id,
        .to = target.email,
        .subject = texts.subject_rejected,
        .body = try texts.rejected(arena, self.cfg.site_name, target.name, self.cfg.irc_channel, self.cfg.irc_server),
    });
    self.state.audit.record(.{ .event = .user_rejected, .user = v.user.id, .ip = v.ip, .target = id, .target_name = target.name });
    return self.redirect(arena, .see_other, "/a/users/requests?done=rejected");
}

// ---- tests ------------------------------------------------------------------------------------

const testing = std.testing;
const http = std.http;
const Fx = fixture.Fx;
const Mailbox = fixture.Mailbox;
const has = fixture.has;
const t0 = fixture.t0;

fn addRequest(fx: *Fx, id: u64, name: []const u8, confirmed: bool, on: bool, banned: bool, admin: bool) !void {
    const email = try std.fmt.allocPrint(fx.arena(), "{s}@example.com", .{name});
    try fx.db.addLogin(.{ .id = id, .name = name, .email = email, .apikey = name, .password = &fx.hash, .admin = admin, .enabled = on, .banned = banned, .confirmed = confirmed, .created = 1797768000 + @as(i64, @intCast(id)) });
}

/// #7 "me" an admin, #1 "owner" an admin; #8 "waiting" and #9 "later" wait for approval, #10 has not
/// confirmed its address, #11 waits but is banned, #12 is approved, #13 is an admin who waits.
fn cast(fx: *Fx, box: *Mailbox, base: []const u8) !void {
    try fx.setup(base);
    try box.start(fx);
    fx.db.logins.items[0].admin = true;
    try fx.addAccount(1, "owner", "owner@example.com", true);
    try addRequest(fx, 8, "waiting", true, false, false, false);
    try addRequest(fx, 9, "later", true, false, false, false);
    try addRequest(fx, 10, "unconfirmed", false, false, false, false);
    try addRequest(fx, 11, "bannedwait", true, false, true, false);
    try addRequest(fx, 12, "approved", true, true, false, false);
    try addRequest(fx, 13, "adminwait", true, false, false, true);
}

fn enabled(fx: *Fx, id: u64) !bool {
    return (try fx.db.findAccount(fx.arena(), id)).?.enabled;
}

fn exists(fx: *Fx, id: u64) !bool {
    return (try fx.db.findAccount(fx.arena(), id)) != null;
}

test "the screens are 404 unless mail is on and approval is required; /a goes to the requests only then" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    fx.db.logins.items[0].admin = true;
    try addRequest(&fx, 8, "waiting", true, false, false, false);
    const me = try fx.signIn(t0);
    const paths = [_][]const u8{ "/a/users/requests", "/a/users/8/accept", "/a/users/8/reject" };
    // no mail
    for (paths) |path| try testing.expectEqual(http.Status.not_found, (try fx.get(path, me, t0)).status);
    try testing.expectEqual(http.Status.not_found, (try fx.signedPost("/a/users/8/accept", me, "", t0)).status);
    try testing.expectEqualStrings("/a/users", (try fx.get("/a", me, t0)).location.?);
    // mail, no approval
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.cfg.require_user_approval = false;
    for (paths) |path| try testing.expectEqual(http.Status.not_found, (try fx.get(path, me, t0)).status);
    try testing.expectEqualStrings("/a/users", (try fx.get("/a", me, t0)).location.?);
    try testing.expect(!has((try fx.get("/", me, t0)).body, "Requests"));
    // both
    fx.cfg.require_user_approval = true;
    try testing.expectEqual(http.Status.ok, (try fx.get("/a/users/requests", me, t0)).status);
    try testing.expectEqualStrings("/a/users/requests", (try fx.get("/a", me, t0)).location.?);
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "a stranger goes to the login page, a user who is not an admin sees 404, whatever the method" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "");
    defer fx.deinit();
    defer box.deinit();
    fx.db.logins.items[0].admin = false;
    const paths = [_][]const u8{ "/a/users/requests", "/a/users/8/accept", "/a/users/8/reject" };
    for (paths) |path| {
        try testing.expectEqualStrings("/login", (try fx.get(path, null, t0)).location.?);
        try testing.expectEqualStrings("/login", (try fx.post(path, "", null, t0)).location.?);
    }
    const plain = try fx.signIn(t0);
    for (paths) |path| {
        try testing.expectEqual(http.Status.not_found, (try fx.get(path, plain, t0)).status);
        try testing.expectEqual(http.Status.not_found, (try fx.signedPost(path, plain, "", t0)).status);
    }
    try testing.expect(!try enabled(&fx, 8));
    try testing.expect(!has((try fx.get("/", plain, t0)).body, "Requests"));
}

test "the list: who waits, oldest first, as text; the count is in the admin's navigation" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "/z");
    defer fx.deinit();
    defer box.deinit();
    try addRequest(&fx, 14, "<i>x", true, false, false, false);
    const me = try fx.signIn(t0);
    const r = try fx.get("/z/a/users/requests", me, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(has(r.body, "<h1>Account Requests</h1>"));
    const w = std.mem.indexOf(u8, r.body, "waiting@example.com").?;
    const l = std.mem.indexOf(u8, r.body, "later@example.com").?;
    const a = std.mem.indexOf(u8, r.body, "adminwait@example.com").?;
    try testing.expect(w < l and l < a);
    for ([_][]const u8{ "unconfirmed@example.com", "bannedwait@example.com", "approved@example.com" }) |no| try testing.expect(!has(r.body, no));
    try testing.expect(has(r.body, "&lt;i&gt;x"));
    try testing.expect(!has(r.body, "<i>x"));
    try testing.expect(!has(r.body, "mailto:"));
    try testing.expect(has(r.body, "action=\"/z/a/users/8/accept\""));
    try testing.expect(has(r.body, "href=\"/z/a/users/8/reject\""));
    try testing.expect(has(r.body, "<td>2026-12-"));
    // the navigation of every page of an admin: four waiting accounts (#8, #9, #13, #14)
    try testing.expect(has(r.body, "href=\"/z/a/users/requests\">Requests (4)</a>"));
    try testing.expect(has((try fx.get("/z/", me, t0)).body, "Requests (4)"));
    // an account that has not confirmed does not count when confirmation is not required
    fx.cfg.require_email_verification = false;
    try testing.expect(has((try fx.get("/z/", me, t0)).body, "Requests (5)"));
}

test "the list: pages of the admin's own size" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "");
    defer fx.deinit();
    defer box.deinit();
    // waiting: #8, #9, #13 and these three, in the order of their ids
    for (20..23) |id| try addRequest(&fx, @intCast(id), try std.fmt.allocPrint(fx.arena(), "w{d}", .{id}), true, false, false, false);
    try fx.db.savePreferences(7, "UTC", 4, "2026-12-23 00:00:00");
    const me = try fx.signIn(t0);
    const first = try fx.get("/a/users/requests", me, t0);
    try testing.expect(has(first.body, "waiting@example.com") and has(first.body, "adminwait@example.com") and has(first.body, "w20@example.com"));
    try testing.expect(!has(first.body, "w21@example.com"));
    try testing.expect(has(first.body, "Page 1 of 2"));
    const second = try fx.getQuery("/a/users/requests", "page=2", me, t0);
    try testing.expect(has(second.body, "w21@example.com") and has(second.body, "w22@example.com") and !has(second.body, "w20@example.com"));
    try testing.expect(has((try fx.getQuery("/a/users/requests", "page=99", me, t0)).body, "Page 2 of 2"));
    try testing.expect(has((try fx.getQuery("/a/users/requests", "page=x", me, t0)).body, "Page 1 of 2"));
}

test "the list: nobody waiting says so" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try fx.setup("");
    defer fx.deinit();
    try box.start(&fx);
    defer box.deinit();
    fx.db.logins.items[0].admin = true;
    const me = try fx.signIn(t0);
    const none = try fx.get("/a/users/requests", me, t0);
    try testing.expect(has(none.body, "No pending requests."));
    try testing.expect(!has(none.body, "<table"));
    try testing.expect(has((try fx.get("/", me, t0)).body, "Requests (0)"));
}

test "accept: the account is approved and the applicant is told; a second press finds nothing" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "/z");
    defer fx.deinit();
    defer box.deinit();
    const me = try fx.signIn(t0);
    const r = try fx.signedPost("/z/a/users/8/accept", me, "", t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/z/a/users/requests?done=accepted", r.location.?);
    try testing.expect(try enabled(&fx, 8));
    try testing.expect(!try enabled(&fx, 9));
    try testing.expectEqual(@as(usize, 1), try box.sent());
    const m = box.mail(0);
    try testing.expectEqual(.accepted, m.kind);
    try testing.expectEqual(@as(?u64, 8), m.user_id);
    try testing.expectEqualStrings("waiting@example.com", m.to);
    try testing.expectEqualStrings("Account Request Accepted", m.subject);
    try testing.expect(has(m.body, "Hi waiting,"));
    try testing.expect(has(m.body, "Log in at https://app.example.com/z/login"));
    // no longer a request: 404, and no second mail
    try testing.expectEqual(http.Status.not_found, (try fx.signedPost("/z/a/users/8/accept", me, "", t0)).status);
    try testing.expectEqual(@as(usize, 1), try box.sent());
    const shown = try fx.getQuery("/z/a/users/requests", "done=accepted", me, t0);
    try testing.expect(has(shown.body, "The account has been accepted."));
    // the person can sign in now
    _ = try fx.signInAs("waiting%40example.com", t0 + 1000);
}

test "accept: what is not a request is 404; a request the rules forbid is 403; neither changes anything or mails" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "");
    defer fx.deinit();
    defer box.deinit();
    const me = try fx.signIn(t0);
    // not requests: not confirmed, banned, approved already (#1, oneself), unknown
    for ([_]u64{ 10, 11, 12, 1, 7, 99 }) |id| {
        const path = try std.fmt.allocPrint(fx.arena(), "/a/users/{d}/accept", .{id});
        try testing.expectEqual(http.Status.not_found, (try fx.signedPost(path, me, "", t0)).status);
    }
    try testing.expect(!try enabled(&fx, 10) and !try enabled(&fx, 11));
    // the rules: another admin's request, by #7, who is not the owner
    try testing.expectEqual(http.Status.forbidden, (try fx.signedPost("/a/users/13/accept", me, "", t0)).status);
    try testing.expect(!try enabled(&fx, 13));
    try testing.expectEqual(@as(usize, 0), try box.sent());
    // the owner may accept an admin
    const owner = try fx.signInAs("owner%40example.com", t0);
    try testing.expectEqual(http.Status.see_other, (try fx.signedPost("/a/users/13/accept", owner, "", t0)).status);
    try testing.expect(try enabled(&fx, 13));
    try testing.expectEqual(@as(usize, 1), try box.sent());
}

test "accept: without the token, from another origin or by GET, nothing happens" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "");
    defer fx.deinit();
    defer box.deinit();
    const me = try fx.signIn(t0);
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/a/users/8/accept", "", me, t0)).status);
    try testing.expectEqual(http.Status.method_not_allowed, (try fx.get("/a/users/8/accept", me, t0)).status);
    const token = try fx.csrfOf(me, t0);
    const body = try std.fmt.allocPrint(fx.arena(), "csrf={s}", .{token});
    const foreign = try fx.call(.{ .method = .POST, .path = "/a/users/8/accept", .host = fixture.host, .origin = "https://evil.example", .cookie = me, .body = body, .client_ip = "203.0.113.5" }, t0);
    try testing.expectEqual(http.Status.forbidden, foreign.status);
    try testing.expect(!try enabled(&fx, 8));
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

/// What another admin does between this one's look and this one's write.
const Meanwhile = struct {
    fx: *Fx,
    id: u64,
    what: enum { accept, ban, promote, vanish },
    fn run(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.fx.db.during_admin_write = null;
        switch (self.what) {
            .vanish => _ = self.fx.db.deleteUser(1, self.id) catch {},
            else => for (self.fx.db.logins.items) |*r| {
                if (r.id != self.id) continue;
                switch (self.what) {
                    .accept => r.enabled = true,
                    .ban => r.banned = true,
                    .promote => r.admin = true,
                    .vanish => unreachable,
                }
            },
        }
    }
};

test "accept: a request that changes before the write is answered by what it is now" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "");
    defer fx.deinit();
    defer box.deinit();
    const me = try fx.signIn(t0);
    var meanwhile: Meanwhile = .{ .fx = &fx, .id = 8, .what = .accept };
    fx.db.during_admin_write = .{ .ctx = &meanwhile, .run = Meanwhile.run };
    // someone else approved it first: a success, and no second mail
    try testing.expectEqual(http.Status.see_other, (try fx.signedPost("/a/users/8/accept", me, "", t0)).status);
    try testing.expectEqual(@as(usize, 0), try box.sent());
    meanwhile = .{ .fx = &fx, .id = 9, .what = .ban };
    fx.db.during_admin_write = .{ .ctx = &meanwhile, .run = Meanwhile.run };
    try testing.expectEqual(http.Status.not_found, (try fx.signedPost("/a/users/9/accept", me, "", t0)).status);
    try testing.expect(!try enabled(&fx, 9));
    try addRequest(&fx, 15, "late", true, false, false, false);
    meanwhile = .{ .fx = &fx, .id = 15, .what = .promote };
    fx.db.during_admin_write = .{ .ctx = &meanwhile, .run = Meanwhile.run };
    try testing.expectEqual(http.Status.forbidden, (try fx.signedPost("/a/users/15/accept", me, "", t0)).status);
    try testing.expect(!try enabled(&fx, 15));
    meanwhile = .{ .fx = &fx, .id = 13, .what = .vanish };
    fx.db.during_admin_write = .{ .ctx = &meanwhile, .run = Meanwhile.run };
    const owner = try fx.signInAs("owner%40example.com", t0);
    try testing.expectEqual(http.Status.not_found, (try fx.signedPost("/a/users/13/accept", owner, "", t0)).status);
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "reject: GET asks and changes nothing; POST deletes the account and then tells the applicant" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "/z");
    defer fx.deinit();
    defer box.deinit();
    fx.cfg.irc_channel = "#zup";
    fx.cfg.irc_server = "irc.example.com";
    try fx.db.savePreferences(8, "UTC", 6, "2026-12-23 00:00:00");
    const me = try fx.signIn(t0);
    const ask = try fx.get("/z/a/users/8/reject", me, t0);
    try testing.expectEqual(http.Status.ok, ask.status);
    try testing.expect(has(ask.body, "waiting") and has(ask.body, "waiting@example.com"));
    try testing.expect(has(ask.body, "action=\"/z/a/users/8/reject\""));
    try testing.expect(has(ask.body, "href=\"/z/a/users/requests\">Back to Requests</a>"));
    try testing.expect(try exists(&fx, 8));
    try testing.expectEqual(@as(usize, 0), try box.sent());

    const r = try fx.signedPost("/z/a/users/8/reject", me, "", t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/z/a/users/requests?done=rejected", r.location.?);
    try testing.expect(!try exists(&fx, 8));
    try testing.expect((try fx.db.findPreferences(fx.arena(), 8)) == null);
    try testing.expectEqual(@as(usize, 1), try box.sent());
    const m = box.mail(0);
    try testing.expectEqual(.rejected, m.kind);
    try testing.expectEqual(@as(?u64, 8), m.user_id);
    try testing.expectEqualStrings("waiting@example.com", m.to);
    try testing.expectEqualStrings("Account Request Rejected", m.subject);
    try testing.expect(has(m.body, "Hi waiting,"));
    try testing.expect(has(m.body, "come by #zup on irc.example.com"));
    // once it is gone, a second press finds nothing, and no second mail goes
    try testing.expectEqual(http.Status.not_found, (try fx.signedPost("/z/a/users/8/reject", me, "", t0)).status);
    try testing.expectEqual(@as(usize, 1), try box.sent());
    try testing.expect(has((try fx.getQuery("/z/a/users/requests", "done=rejected", me, t0)).body, "The account has been rejected."));
}

test "reject: the same 404 and 403 as accept; an admin's request only by the owner" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "");
    defer fx.deinit();
    defer box.deinit();
    const me = try fx.signIn(t0);
    for ([_]u64{ 10, 11, 12, 1, 7, 99 }) |id| {
        const path = try std.fmt.allocPrint(fx.arena(), "/a/users/{d}/reject", .{id});
        try testing.expectEqual(http.Status.not_found, (try fx.get(path, me, t0)).status);
        try testing.expectEqual(http.Status.not_found, (try fx.signedPost(path, me, "", t0)).status);
    }
    try testing.expectEqual(http.Status.forbidden, (try fx.get("/a/users/13/reject", me, t0)).status);
    try testing.expectEqual(http.Status.forbidden, (try fx.signedPost("/a/users/13/reject", me, "", t0)).status);
    for ([_]u64{ 1, 7, 10, 11, 12, 13 }) |id| try testing.expect(try exists(&fx, id));
    try testing.expectEqual(@as(usize, 0), try box.sent());
    const owner = try fx.signInAs("owner%40example.com", t0);
    try testing.expectEqual(http.Status.see_other, (try fx.signedPost("/a/users/13/reject", owner, "", t0)).status);
    try testing.expect(!try exists(&fx, 13));
    try testing.expectEqual(http.Status.method_not_allowed, (try fx.call(.{ .method = .PUT, .path = "/a/users/8/reject", .host = fixture.host, .cookie = me, .client_ip = "203.0.113.5" }, t0)).status);
}

test "reject: a request that is approved or removed meanwhile is neither deleted nor mailed" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "");
    defer fx.deinit();
    defer box.deinit();
    const me = try fx.signIn(t0);
    var meanwhile: Meanwhile = .{ .fx = &fx, .id = 8, .what = .accept };
    fx.db.during_admin_write = .{ .ctx = &meanwhile, .run = Meanwhile.run };
    try testing.expectEqual(http.Status.not_found, (try fx.signedPost("/a/users/8/reject", me, "", t0)).status);
    try testing.expect(try exists(&fx, 8) and try enabled(&fx, 8));
    meanwhile = .{ .fx = &fx, .id = 9, .what = .vanish };
    fx.db.during_admin_write = .{ .ctx = &meanwhile, .run = Meanwhile.run };
    try testing.expectEqual(http.Status.not_found, (try fx.signedPost("/a/users/9/reject", me, "", t0)).status);
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "accepting and rejecting a request are recorded" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "/z");
    defer fx.deinit();
    defer box.deinit();
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    _ = try fx.get("/z/a/users/9/reject", me, t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
    _ = try fx.signedPost("/z/a/users/8/accept", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_accepted user=7 ip=203.0.113.5 target=8 target_name=waiting\n", try fx.takeAudit());
    _ = try fx.signedPost("/z/a/users/9/reject", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_rejected user=7 ip=203.0.113.5 target=9 target_name=later\n", try fx.takeAudit());
}
