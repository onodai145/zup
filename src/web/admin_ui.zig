//! The admin pages (2c spec). ui.zig has checked the session, that the viewer is an admin and,
//! for a POST, the Origin and the token before anything here runs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const clock = @import("../clock.zig");
const format = @import("../format.zig");
const forms = @import("forms.zig");
const model = @import("../model.zig");
const pages = @import("pages.zig");
const tz = @import("tz.zig");
const ui = @import("ui.zig");
const uploads_ui = @import("uploads_ui.zig");
const view = @import("admin_pages.zig");

const log = std.log.scoped(.ui);

/// Ban, unban and delete (2c spec, section 4). `actor` is an admin.
pub fn mayManage(actor: u64, target: model.Account) bool {
    if (target.id == 1 or target.id == actor) return false;
    return !target.isPrivileged() or actor == 1;
}

/// Deleting a file of `target` (2c spec, section 4).
pub fn mayDeleteUploads(actor: u64, target: model.Account) bool {
    return actor == 1 or actor == target.id or !target.isPrivileged();
}

fn filterOf(cfg: anytype) model.AccountFilter {
    return .{ .require_confirmed = cfg.require_email_verification, .require_enabled = cfg.require_user_approval };
}

/// The account behind `{id}`; null when there is none or it still waits (2c spec, section 3).
fn findTarget(self: anytype, arena: Allocator, id: u64) !?model.Account {
    const account = (try self.db.findAccount(arena, id)) orelse return null;
    const f = filterOf(self.cfg);
    if (f.require_confirmed and !account.confirmed) return null;
    if (f.require_enabled and !account.enabled) return null;
    return account;
}

fn refused(self: anytype, arena: Allocator, v: ui.Viewer, id: u64, action: []const u8) !ui.Response {
    log.warn("refused an admin action: by user {d}, {s} of user {d}", .{ v.user.id, action, id });
    return self.refused(arena);
}

/// `2 (30 B)`
fn usage(arena: Allocator, a: model.Account) ![]const u8 {
    var size: [48]u8 = undefined;
    return std.fmt.allocPrint(arena, "{d} ({s})", .{ a.upload_count, try format.formatBytes(&size, a.upload_bytes) });
}

pub fn users(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer) !ui.Response {
    const prefs = (try self.db.findPreferences(arena, v.user.id)) orelse model.Preferences{};
    const per = uploads_ui.perPage(prefs);
    const filter = filterOf(self.cfg);
    const last = uploads_ui.lastPage(try self.db.countAccounts(filter), per);
    const page = uploads_ui.pageNumber(try forms.field(arena, req.query, "page"), last);
    const accounts = try self.db.listAccounts(arena, filter, per, (page - 1) * per);

    const zone = try tz.open(arena, self.io, self.state.zone_dir, prefs.timezone);
    const rows = try arena.alloc(view.UserRow, accounts.len);
    for (accounts, rows) |a, *row| {
        var stamp: [tz.stamp_len]u8 = undefined;
        row.* = .{
            .id = a.id,
            .name = a.name,
            .email = a.email,
            .registered = if (a.created) |t| try arena.dupe(u8, tz.format(&stamp, zone, t)) else "-",
            .usage = try usage(arena, a),
            .admin = a.isPrivileged(),
            .banned = a.banned,
            .manageable = mayManage(v.user.id, a),
        };
    }
    return .{ .body = try view.users(arena, self.ctx(), .{
        .signed = try self.signed(v),
        .message = pages.doneMessage(try forms.field(arena, req.query, "done")),
        .rows = rows,
        .page = page,
        .last_page = last,
    }) };
}

/// Makes the account banned or not. Null when it is so; otherwise the answer to send.
fn writeBanned(self: anytype, arena: Allocator, v: ui.Viewer, id: u64, banned_now: bool, now_ms: i64) !?ui.Response {
    var buf: [19]u8 = undefined;
    const now = clock.formatUtc(&buf, @intCast(@divFloor(now_ms, 1000)));
    const action = if (banned_now) "ban" else "unban";
    if (!try self.db.setBanned(v.user.id, id, banned_now, now)) {
        // No row changed. The rule comes before the state, so that a refused write is never
        // taken for one already done (2c spec, section 4).
        const now_is = (try findTarget(self, arena, id)) orelse return try self.notFound(arena);
        if (!mayManage(v.user.id, now_is)) return try refused(self, arena, v, id, action);
        if (now_is.banned != banned_now) return error.AdminWriteFailed;
    }
    // A ban signs the account out; lifting it must not bring an old session back.
    if (banned_now) _ = self.state.sessions.destroyAllForUser(self.io, id);
    return null;
}

pub fn setBanned(self: anytype, arena: Allocator, v: ui.Viewer, id: u64, banned_now: bool, now_ms: i64) !ui.Response {
    const target = (try findTarget(self, arena, id)) orelse return self.notFound(arena);
    if (!mayManage(v.user.id, target)) return refused(self, arena, v, id, if (banned_now) "ban" else "unban");
    if (try writeBanned(self, arena, v, id, banned_now, now_ms)) |answer| return answer;
    log.info("admin {d} {s} user {d} \"{f}\"", .{ v.user.id, if (banned_now) "banned" else "unbanned", id, std.zig.fmtString(target.name) });
    return self.redirect(arena, .see_other, if (banned_now) "/a/users?done=banned" else "/a/users?done=unbanned");
}

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;
const fixture = @import("ui_fixture.zig");
const Fx = fixture.Fx;
const t0 = fixture.t0;
const has = fixture.has;

/// #1 "owner", #2 "boss" (another admin), #7 "me" (made an admin), #8 "user".
fn cast(fx: *Fx, base: []const u8) !void {
    try fx.setup(base);
    fx.db.logins.items[0].admin = true;
    try fx.addAccount(1, "owner", "owner@example.com", true);
    try fx.addAccount(2, "boss", "boss@example.com", true);
    try fx.addAccount(8, "user", "user@example.com", false);
}

fn banned(fx: *Fx, id: u64) !bool {
    return (try fx.db.findAccount(fx.arena(), id)).?.banned;
}

test "the rules of the spec's table" {
    const cases = [_]struct { actor: u64, target: u64, admin: bool, manage: bool, uploads: bool }{
        .{ .actor = 1, .target = 1, .admin = true, .manage = false, .uploads = true },
        .{ .actor = 7, .target = 1, .admin = true, .manage = false, .uploads = false },
        .{ .actor = 7, .target = 1, .admin = false, .manage = false, .uploads = false }, // #1 without the flag
        .{ .actor = 1, .target = 2, .admin = true, .manage = true, .uploads = true },
        .{ .actor = 7, .target = 2, .admin = true, .manage = false, .uploads = false },
        .{ .actor = 7, .target = 7, .admin = true, .manage = false, .uploads = true },
        .{ .actor = 1, .target = 8, .admin = false, .manage = true, .uploads = true },
        .{ .actor = 7, .target = 8, .admin = false, .manage = true, .uploads = true },
    };
    for (cases) |c| {
        const target: model.Account = .{ .id = c.target, .name = "", .email = "", .admin = c.admin, .enabled = true, .banned = false, .confirmed = true, .created = null, .upload_count = 0, .upload_bytes = 0 };
        try testing.expectEqual(c.manage, mayManage(c.actor, target));
        try testing.expectEqual(c.uploads, mayDeleteUploads(c.actor, target));
    }
}

test "/a is a 404 to anyone who is not an admin, whatever the method; strangers go to the login page" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    const paths = [_][]const u8{ "/a", "/a/users", "/a/users/7/ban", "/a/users/7/unban", "/a/users/7/delete", "/a/users/7/uploads", "/a/users/7/uploads/x.png/delete" };
    for (paths) |path| {
        try testing.expectEqualStrings("/login", (try fx.get(path, null, t0)).location.?);
        try testing.expectEqualStrings("/login", (try fx.post(path, "", null, t0)).location.?);
    }
    const plain = try fx.signInAs("user%40example.com", t0);
    const token = try fx.csrfOf(plain, t0);
    const good = try std.fmt.allocPrint(fx.arena(), "csrf={s}", .{token});
    for (paths) |path| {
        try testing.expectEqual(std.http.Status.not_found, (try fx.get(path, plain, t0)).status);
        try testing.expectEqual(std.http.Status.not_found, (try fx.post(path, good, plain, t0)).status);
        try testing.expectEqual(std.http.Status.not_found, (try fx.post(path, "", plain, t0)).status); // no token: still 404
    }
    try testing.expect(!try banned(&fx, 7));
    try testing.expect(!has((try fx.get("/", plain, t0)).body, ">Admin</a>"));

    const me = try fx.signIn(t0);
    try testing.expect(has((try fx.get("/", me, t0)).body, "href=\"/a/users\">Admin</a>"));
    try testing.expectEqualStrings("/a/users", (try fx.get("/a", me, t0)).location.?);
    try testing.expectEqual(std.http.Status.method_not_allowed, (try fx.get("/a/users/8/ban", me, t0)).status);
    try testing.expectEqual(std.http.Status.method_not_allowed, (try fx.signedPost("/a/users", me, "", t0)).status);
    for ([_][]const u8{ "/a/", "/a/nope", "/a/users/", "/a/users/8", "/a/users/x/ban", "/a/users/-1/ban", "/a/users/99999999999999999999999/ban", "/a/users/8/uploads/delete", "/a/users/8/uploads//delete", "/a/users/8/uploads/a/b/delete" }) |path| {
        try testing.expectEqual(std.http.Status.not_found, (try fx.get(path, me, t0)).status);
    }
}

test "the list: accounts by id, buttons only where the viewer may, pages of the viewer's size" {
    var fx: Fx = undefined;
    try cast(&fx, "/z");
    defer fx.deinit();
    try fx.addAccount(9, "nine", "9@example.com", false);
    try fx.addAccount(10, "ten", "10@example.com", false);
    fx.db.logins.items[3].created = 1797768000; // #8
    try fx.db.seedUploadAt(8, "a.txt", "a.txt", 10, 1);
    try fx.db.seedUploadAt(8, "b.txt", "b.txt", 20, 1);
    try fx.db.seedPreferences(7, "Asia/Tokyo", 5);
    const me = try fx.signIn(t0);
    const r = try fx.get("/z/a/users", me, t0);
    try testing.expectEqual(std.http.Status.ok, r.status);
    const at = struct {
        fn of(body: []const u8, needle: []const u8) usize {
            return std.mem.indexOf(u8, body, needle).?;
        }
    }.of;
    try testing.expect(at(r.body, "/a/users/1/uploads") < at(r.body, "/a/users/2/uploads"));
    try testing.expect(at(r.body, "/a/users/2/uploads") < at(r.body, "/a/users/7/uploads"));
    try testing.expect(at(r.body, "/a/users/7/uploads") < at(r.body, "/a/users/8/uploads"));
    try testing.expect(has(r.body, "action=\"/z/a/users/8/ban\""));
    for ([_][]const u8{ "/a/users/1/ban", "/a/users/2/ban", "/a/users/7/ban" }) |no| try testing.expect(!has(r.body, no));
    try testing.expect(has(r.body, "2 (30 B)") and has(r.body, "2026-12-20 21:00:00 JST"));
    try testing.expect(has(r.body, "Page 1 of 2") and !has(r.body, "/a/users/10/uploads"));
    try testing.expect(has((try fx.getQuery("/z/a/users", "page=2", me, t0)).body, "/a/users/10/uploads"));
    try testing.expect(has((try fx.getQuery("/z/a/users", "done=user_deleted", me, t0)).body, "The user has been deleted."));

    // #1 may act on the other admins, not on itself
    const owner = try fx.signInAs("owner%40example.com", t0);
    const as_owner = (try fx.get("/z/a/users", owner, t0)).body;
    try testing.expect(has(as_owner, "action=\"/z/a/users/2/ban\"") and has(as_owner, "action=\"/z/a/users/7/ban\""));
    try testing.expect(!has(as_owner, "/a/users/1/ban") and !has(as_owner, "/a/users/1/delete"));
}

test "an account still waiting is neither listed nor reachable, unless its flag is off" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    for ([_]bool{ true, false }) |approval| {
        fx.db.logins.items[3].enabled = !approval;
        fx.db.logins.items[3].confirmed = approval;
        try testing.expect(!has((try fx.get("/a/users", me, t0)).body, "/a/users/8/uploads"));
        try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost("/a/users/8/ban", me, "", t0)).status);
        try testing.expectEqual(std.http.Status.not_found, (try fx.get("/a/users/8/uploads", me, t0)).status);
        try testing.expect(!try banned(&fx, 8));
    }
    fx.db.logins.items[3].enabled = false;
    fx.db.logins.items[3].confirmed = true;
    fx.cfg.require_user_approval = false;
    try testing.expect(has((try fx.get("/a/users", me, t0)).body, "/a/users/8/uploads"));
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/a/users/8/ban", me, "", t0)).status);
    try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost("/a/users/99/ban", me, "", t0)).status);
}

test "ban and unban: token and Origin needed; the old session does not come back" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const theirs = try fx.signInAs("user%40example.com", t0);
    const token = try fx.csrfOf(me, t0);
    try testing.expectEqual(std.http.Status.forbidden, (try fx.post("/a/users/8/ban", "", me, t0)).status);
    try testing.expectEqual(std.http.Status.forbidden, (try fx.post("/a/users/8/ban", "csrf=wrong", me, t0)).status);
    const good = try std.fmt.allocPrint(fx.arena(), "csrf={s}", .{token});
    const foreign = try fx.call(.{ .method = .POST, .path = "/a/users/8/ban", .host = fixture.host, .origin = "https://evil.example", .cookie = me, .body = good, .client_ip = "203.0.113.5" }, t0);
    try testing.expectEqual(std.http.Status.forbidden, foreign.status);
    try testing.expect(!try banned(&fx, 8));

    const done = try fx.signedPost("/a/users/8/ban", me, "", t0);
    try testing.expectEqualStrings("/a/users?done=banned", done.location.?);
    try testing.expect(try banned(&fx, 8));
    try testing.expect(has((try fx.get("/a/users", me, t0)).body, "action=\"/a/users/8/unban\""));
    // banned again (a second tab): still a success, not an error
    try testing.expectEqualStrings("/a/users?done=banned", (try fx.signedPost("/a/users/8/ban", me, "", t0)).location.?);

    try testing.expectEqualStrings("/a/users?done=unbanned", (try fx.signedPost("/a/users/8/unban", me, "", t0)).location.?);
    try testing.expect(!try banned(&fx, 8));
    try testing.expectEqualStrings("/login", (try fx.get("/", theirs, t0)).location.?);
}

test "ban: what the rules refuse is a 403 and changes nothing; #1 may act on an admin" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    for ([_][]const u8{ "/a/users/1/ban", "/a/users/2/ban", "/a/users/7/ban", "/a/users/2/unban" }) |path| {
        try testing.expectEqual(std.http.Status.forbidden, (try fx.signedPost(path, me, "", t0)).status);
    }
    try testing.expect(!try banned(&fx, 1) and !try banned(&fx, 2) and !try banned(&fx, 7));
    const owner = try fx.signInAs("owner%40example.com", t0);
    try testing.expectEqualStrings("/a/users?done=banned", (try fx.signedPost("/a/users/2/ban", owner, "", t0)).location.?);
    try testing.expect(try banned(&fx, 2));
    try testing.expectEqual(std.http.Status.forbidden, (try fx.signedPost("/a/users/1/ban", owner, "", t0)).status);
}

/// Makes #8 a banned admin, as if PHP had promoted them between the page's check and its write.
const Promote = struct {
    fx: *Fx,
    fn run(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.fx.db.logins.items[3].admin = true;
        self.fx.db.logins.items[3].banned = true;
    }
};

test "a target that changes before the write is refused, not taken as already done" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    var promote: Promote = .{ .fx = &fx };
    fx.db.during_admin_write = .{ .ctx = &promote, .run = Promote.run };
    try testing.expectEqual(std.http.Status.forbidden, (try fx.signedPost("/a/users/8/ban", me, "", t0)).status);
}
