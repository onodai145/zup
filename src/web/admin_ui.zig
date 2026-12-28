//! The admin pages (2c spec). ui.zig has checked the session, that the viewer is an admin and,
//! for a POST, the Origin and the token before anything here runs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const clock = @import("../clock.zig");
const format = @import("../format.zig");
const forms = @import("forms.zig");
const model = @import("../model.zig");
const names = @import("../names.zig");
const pages = @import("pages.zig");
const session = @import("session.zig");
const storage_path = @import("../storage_path.zig");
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

/// A refused write is recorded; a GET that only asks is answered the same way but nothing was tried.
pub fn refused(self: anytype, arena: Allocator, v: ui.Viewer, id: u64, action: []const u8, write: bool) !ui.Response {
    if (write) self.state.audit.record(.{ .event = .admin_refused, .user = v.user.id, .ip = v.ip, .target = id, .action = action });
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

const Write = union(enum) {
    changed,
    /// It was so already: nothing to record.
    unchanged,
    /// Not done: the answer to send.
    answer: ui.Response,
};

/// Makes the account banned or not.
/// `action` names what the admin asked for, for the log of a refusal: a deletion bans first.
/// `why` is what the holders of the account's sessions are told of in the log.
fn writeBanned(self: anytype, arena: Allocator, v: ui.Viewer, id: u64, banned_now: bool, action: []const u8, why: session.Revocation, now_ms: i64) !Write {
    var buf: [19]u8 = undefined;
    const now = clock.formatUtc(&buf, @intCast(@divFloor(now_ms, 1000)));
    const changed = try self.db.setBanned(v.user.id, id, banned_now, now);
    if (!changed) {
        // No row changed. The rule comes before the state, so that a refused write is never
        // taken for one already done (2c spec, section 4).
        const now_is = (try findTarget(self, arena, id)) orelse return .{ .answer = try self.notFound(arena) };
        if (!mayManage(v.user.id, now_is)) return .{ .answer = try refused(self, arena, v, id, action, true) };
        if (now_is.banned != banned_now) return error.AdminWriteFailed;
    }
    // A ban signs the account out. Lifting it signs it out too: a login that read the row before
    // the ban may have made its session after the ban, and must not come back to life now.
    // An unban of an account that was not banned changes nothing, and nothing is told of it (#53).
    _ = self.state.sessions.destroyAllForUser(self.io, now_ms, id, if (changed or banned_now) why else null);
    return if (changed) .changed else .unchanged;
}

pub fn setBanned(self: anytype, arena: Allocator, v: ui.Viewer, id: u64, banned_now: bool, now_ms: i64) !ui.Response {
    const target = (try findTarget(self, arena, id)) orelse return self.notFound(arena);
    if (!mayManage(v.user.id, target)) return refused(self, arena, v, id, if (banned_now) "ban" else "unban", true);
    switch (try writeBanned(self, arena, v, id, banned_now, if (banned_now) "ban" else "unban", .banned, now_ms)) {
        .answer => |answer| return answer,
        .unchanged => {},
        .changed => self.state.audit.record(.{ .event = if (banned_now) .user_banned else .user_unbanned, .user = v.user.id, .ip = v.ip, .target = id, .target_name = target.name }),
    }
    return self.redirect(arena, .see_other, if (banned_now) "/a/users?done=banned" else "/a/users?done=unbanned");
}

pub fn uploads(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer, id: u64) !ui.Response {
    const target = (try findTarget(self, arena, id)) orelse return self.notFound(arena);
    const prefs = (try self.db.findPreferences(arena, v.user.id)) orelse model.Preferences{};
    const per = uploads_ui.perPage(prefs);
    const last = uploads_ui.lastPage(target.upload_count, per);
    const page = uploads_ui.pageNumber(try forms.field(arena, req.query, "page"), last);
    const rows = try self.db.listUploads(arena, id, .{}, per, (page - 1) * per);
    return .{ .body = try view.userUploads(arena, self.ctx(), .{
        .signed = try self.signed(v),
        .message = pages.doneMessage(try forms.field(arena, req.query, "done")),
        .name = target.name,
        .usage = try usage(arena, target),
        .table = .{
            .csrf = v.csrf,
            .upload_url = self.cfg.upload_url,
            .rows = try uploads_ui.viewRows(self, arena, prefs.timezone, rows),
            .delete_under = try std.fmt.allocPrint(arena, "/a/users/{d}/uploads", .{id}),
            .served = !target.banned,
            .can_delete = mayDeleteUploads(v.user.id, target),
        },
        .page = page,
        .last_page = last,
    }) };
}

/// GET asks; POST deletes the row first (which stops zup serving it), then the files.
pub fn deleteUpload(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer, id: u64, name: []const u8) !ui.Response {
    const target = (try findTarget(self, arena, id)) orelse return self.notFound(arena);
    if (!mayDeleteUploads(v.user.id, target)) return refused(self, arena, v, id, "delete_upload", req.method == .POST);
    if (!names.isValidName(name)) return self.notFound(arena);
    const up = (try self.db.findUploadByName(arena, id, name)) orelse return self.notFound(arena);
    // A looser column collation may match another spelling: only the exact name may be deleted.
    if (!std.mem.eql(u8, up.name, name)) return self.notFound(arena);
    if (req.method != .POST) {
        return .{ .body = try view.confirmDeleteUpload(arena, self.ctx(), .{ .signed = try self.signed(v), .id = id, .owner = target.name, .name = up.name, .original_name = up.original_name }) };
    }
    if (!try self.db.adminDeleteUpload(v.user.id, id, up.id)) {
        // No row changed: the rule first, then whether the row is still there.
        const now_is = (try findTarget(self, arena, id)) orelse return self.notFound(arena);
        if (!mayDeleteUploads(v.user.id, now_is)) return refused(self, arena, v, id, "delete_upload", true);
        if ((try self.db.findUploadByName(arena, id, name)) == null) return self.notFound(arena);
        return error.AdminWriteFailed;
    }
    uploads_ui.removeFiles(self.io, self.root, id, up.name);
    self.state.audit.record(.{ .event = .upload_deleted, .user = v.user.id, .ip = v.ip, .target = id, .target_name = target.name, .file = up.name });
    return self.redirect(arena, .see_other, try std.fmt.allocPrint(arena, "/a/users/{d}/uploads?done=deleted", .{id}));
}

/// Everything left under the user's two directories, rows or not. Called after the row is gone:
/// an upload still running looks its row up once its file is placed, finds none and removes the
/// file itself (2c spec, section 7).
fn removeUserDirs(io: Io, root: Io.Dir, user_id: u64) void {
    for ([_][]const u8{ "uploads", "thumbnails" }) |top| {
        var buf: [64]u8 = undefined;
        const dir = storage_path.userDir(&buf, top, user_id) catch unreachable;
        // The row is gone, so nothing under it is served; what stays only takes up space.
        root.deleteTree(io, dir) catch |err| log.warn("could not delete {s}: {s}", .{ dir, @errorName(err) });
    }
}

/// The row is gone (removed by someone else, or by a statement that was retried, or by an earlier
/// press whose answer was an error): whatever its files left behind goes now, and the log says so,
/// because no other line records this deletion.
fn alreadyGone(self: anytype, arena: Allocator, v: ui.Viewer, id: u64) !ui.Response {
    removeUserDirs(self.io, self.root, id);
    log.warn("admin {d}: user {d} was already gone, its directories were removed", .{ v.user.id, id });
    return self.notFound(arena);
}

/// GET asks; POST bans, deletes the uploads, then the account, then what is left on disk.
pub fn deleteUser(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer, id: u64, now_ms: i64) !ui.Response {
    const target = (try findTarget(self, arena, id)) orelse {
        // A row that exists but is hidden (it waits for approval) keeps its files.
        if (req.method == .POST and (try self.db.findAccount(arena, id)) == null) return alreadyGone(self, arena, v, id);
        return self.notFound(arena);
    };
    if (!mayManage(v.user.id, target)) return refused(self, arena, v, id, "delete", req.method == .POST);
    if (req.method != .POST) {
        return .{ .body = try view.confirmDeleteUser(arena, self.ctx(), .{ .signed = try self.signed(v), .id = id, .name = target.name, .email = target.email, .usage = try usage(arena, target) }) };
    }

    // No new sign-in and no new upload while the files go.
    switch (try writeBanned(self, arena, v, id, true, "delete", .account_deleted, now_ms)) {
        .answer => |answer| return answer,
        .changed, .unchanged => {},
    }

    const Db = @TypeOf(self.db);
    const Rows = struct {
        db: Db,
        target: u64,
        actor: u64,
        pub fn delete(rows: @This(), upload_id: u64, _: []const u8) !bool {
            return rows.db.adminDeleteUpload(rows.actor, rows.target, upload_id);
        }
    };
    try uploads_ui.deleteExisting(self, arena, id, Rows{ .db = self.db, .target = id, .actor = v.user.id });

    // Preferences, and any upload made meanwhile, go by the foreign keys.
    if (!try self.db.deleteUser(v.user.id, id)) {
        // Is the row still there? findTarget cannot say: it also hides an account that waits again.
        if ((try self.db.findAccount(arena, id)) != null) {
            const now_is = (try findTarget(self, arena, id)) orelse return self.notFound(arena);
            if (!mayManage(v.user.id, now_is)) return refused(self, arena, v, id, "delete", true);
            return error.AdminWriteFailed;
        }
        return alreadyGone(self, arena, v, id);
    }
    removeUserDirs(self.io, self.root, id);
    self.state.audit.record(.{ .event = .user_deleted, .user = v.user.id, .ip = v.ip, .target = id, .target_name = target.name });
    return self.redirect(arena, .see_other, "/a/users?done=user_deleted");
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

test "the holder of a session that a ban or a deletion ended is recorded with that reason" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try fx.addAccount(9, "nine", "nine@example.com", false);
    const me = try fx.signIn(t0);
    const theirs = try fx.signInAs("user%40example.com", t0);
    const deleted = try fx.signInAs("nine%40example.com", t0);
    _ = try fx.signedPost("/a/users/8/ban", me, "", t0);
    _ = try fx.signedPost("/a/users/8/unban", me, "", t0);
    _ = try fx.signedPost("/a/users/9/delete", me, "", t0);
    _ = try fx.takeAudit();
    _ = try fx.get("/", theirs, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=session_revoked reason=banned user=8 ip=203.0.113.5\n", try fx.takeAudit());
    _ = try fx.get("/", deleted, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=session_revoked reason=account_deleted user=9 ip=203.0.113.5\n", try fx.takeAudit());
}

test "an unban that changes nothing ends the sessions and records nothing" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const theirs = try fx.signInAs("user%40example.com", t0);
    _ = try fx.takeAudit();
    _ = try fx.signedPost("/a/users/8/unban", me, "", t0);
    try testing.expectEqualStrings("/login", (try fx.get("/", theirs, t0)).location.?);
    try testing.expectEqualStrings("", try fx.takeAudit());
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

fn seed(fx: *Fx, user_id: u64, name: []const u8) !void {
    try fx.db.seedUploadAt(user_id, name, name, 10, 1797768000);
    try fx.putFile(user_id, name);
}

fn fileOf(fx: *Fx, user_id: u64, name: []const u8) !bool {
    var a: [160]u8 = undefined;
    return fx.hasFile(try storage_path.relativePath(&a, user_id, name));
}

test "a user's uploads: the list, and no link or picture for a banned one" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try seed(&fx, 8, "aaa.png");
    try seed(&fx, 2, "bbb.png");
    const me = try fx.signIn(t0);
    const r = try fx.get("/a/users/8/uploads", me, t0);
    try testing.expectEqual(std.http.Status.ok, r.status);
    try testing.expect(has(r.body, "Uploads of user") and has(r.body, "1 (10 B)"));
    try testing.expect(has(r.body, "src=\"/aaa.png\"") and has(r.body, "action=\"/a/users/8/uploads/aaa.png/delete\""));
    try testing.expect(!has(r.body, "bbb.png") and !has(r.body, "Delete all"));
    // another admin's files can be seen, not deleted
    const boss = (try fx.get("/a/users/2/uploads", me, t0)).body;
    try testing.expect(has(boss, "bbb.png") and !has(boss, "/uploads/bbb.png/delete"));

    fx.db.logins.items[3].banned = true;
    const hidden = (try fx.get("/a/users/8/uploads", me, t0)).body;
    try testing.expect(has(hidden, "aaa.png") and !has(hidden, "<img") and !has(hidden, "https://files.example.com/aaa.png"));
    try testing.expect(has(hidden, "action=\"/a/users/8/uploads/aaa.png/delete\""));
}

test "an admin deletes one upload: GET asks, POST removes the row, the file and the thumbnail" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try seed(&fx, 8, "aaa.png");
    const me = try fx.signIn(t0);
    const asked = try fx.get("/a/users/8/uploads/aaa.png/delete", me, t0);
    try testing.expectEqual(std.http.Status.ok, asked.status);
    try testing.expect(has(asked.body, "aaa.png") and has(asked.body, "of user"));
    try testing.expect(try fileOf(&fx, 8, "aaa.png"));
    try testing.expectEqual(std.http.Status.forbidden, (try fx.post("/a/users/8/uploads/aaa.png/delete", "", me, t0)).status);
    const done = try fx.signedPost("/a/users/8/uploads/aaa.png/delete", me, "", t0);
    try testing.expectEqualStrings("/a/users/8/uploads?done=deleted", done.location.?);
    var b: [160]u8 = undefined;
    try testing.expect(!try fileOf(&fx, 8, "aaa.png") and !fx.hasFile(try storage_path.thumbnailPath(&b, 8, "aaa.png")));
    try testing.expectEqual(@as(u64, 0), (try fx.db.userUploadStats(8)).count);
    try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost("/a/users/8/uploads/aaa.png/delete", me, "", t0)).status);
}

test "deleting one upload: only the account's own names, only where the rules allow" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try seed(&fx, 8, "aaa.png");
    try seed(&fx, 2, "bbb.png");
    try seed(&fx, 1, "ccc.png");
    try seed(&fx, 7, "ddd.png");
    const me = try fx.signIn(t0);
    // somebody else's name under this id, and names that are none
    for ([_][]const u8{ "/a/users/8/uploads/bbb.png/delete", "/a/users/8/uploads/..png/delete", "/a/users/8/uploads/a%2Fb/delete", "/a/users/99/uploads/aaa.png/delete" }) |path| {
        try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost(path, me, "", t0)).status);
    }
    fx.db.loose_name_match = true;
    try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost("/a/users/8/uploads/AAA.PNG/delete", me, "", t0)).status);
    fx.db.loose_name_match = false;
    for ([_][]const u8{ "/a/users/2/uploads/bbb.png/delete", "/a/users/1/uploads/ccc.png/delete" }) |path| {
        try testing.expectEqual(std.http.Status.forbidden, (try fx.get(path, me, t0)).status);
        try testing.expectEqual(std.http.Status.forbidden, (try fx.signedPost(path, me, "", t0)).status);
    }
    try testing.expect(try fileOf(&fx, 8, "aaa.png") and try fileOf(&fx, 2, "bbb.png") and try fileOf(&fx, 1, "ccc.png"));
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/a/users/7/uploads/ddd.png/delete", me, "", t0)).status); // one's own
    const owner = try fx.signInAs("owner%40example.com", t0);
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/a/users/2/uploads/bbb.png/delete", owner, "", t0)).status);
    try testing.expect(!try fileOf(&fx, 2, "bbb.png"));
}

test "an owner promoted before the write keeps the file" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try seed(&fx, 8, "aaa.png");
    const me = try fx.signIn(t0);
    var promote: Promote = .{ .fx = &fx };
    fx.db.during_admin_write = .{ .ctx = &promote, .run = Promote.run };
    try testing.expectEqual(std.http.Status.forbidden, (try fx.signedPost("/a/users/8/uploads/aaa.png/delete", me, "", t0)).status);
    try testing.expect(try fileOf(&fx, 8, "aaa.png"));
    try testing.expectEqual(@as(u64, 1), (try fx.db.userUploadStats(8)).count);
}

fn dirOf(fx: *Fx, top: []const u8, user_id: u64) !bool {
    var buf: [64]u8 = undefined;
    return fx.hasFile(try storage_path.userDir(&buf, top, user_id));
}

test "deleting a user: GET only asks; POST removes the account, every row, file and directory" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    for (0..150) |i| {
        const name = try std.fmt.allocPrint(fx.arena(), "n{d}.txt", .{i});
        try fx.db.seedUploadAt(8, name, name, 1, 1);
    }
    try fx.putFile(8, "n0.txt");
    try fx.putFile(8, "n149.txt");
    try fx.putFile(8, "orphan.png"); // a file without a row
    try seed(&fx, 2, "boss.png");
    try fx.db.seedPreferences(8, "UTC", 6);
    const me = try fx.signIn(t0);
    const theirs = try fx.signInAs("user%40example.com", t0);

    const asked = try fx.get("/a/users/8/delete", me, t0);
    try testing.expectEqual(std.http.Status.ok, asked.status);
    try testing.expect(has(asked.body, "user@example.com") and has(asked.body, "150 (150 B)"));
    const head = try fx.call(.{ .method = .HEAD, .path = "/a/users/8/delete", .host = fixture.host, .cookie = me, .client_ip = "203.0.113.5" }, t0);
    try testing.expectEqual(std.http.Status.ok, head.status);
    try testing.expect(!try banned(&fx, 8) and try dirOf(&fx, "uploads", 8));
    try testing.expectEqual(std.http.Status.forbidden, (try fx.post("/a/users/8/delete", "", me, t0)).status);

    const done = try fx.signedPost("/a/users/8/delete", me, "", t0);
    try testing.expectEqualStrings("/a/users?done=user_deleted", done.location.?);
    try testing.expect((try fx.db.findAccount(fx.arena(), 8)) == null);
    try testing.expect((try fx.db.findPreferences(fx.arena(), 8)) == null);
    try testing.expectEqual(@as(u64, 0), (try fx.db.userUploadStats(8)).count);
    try testing.expect(fx.db.list_batches >= 2);
    try testing.expect(!try dirOf(&fx, "uploads", 8) and !try dirOf(&fx, "thumbnails", 8));
    try testing.expect(try fileOf(&fx, 2, "boss.png"));
    try testing.expectEqualStrings("/login", (try fx.get("/", theirs, t0)).location.?);
    try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost("/a/users/8/delete", me, "", t0)).status);
}

test "deleting a user: what the rules refuse changes nothing" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try seed(&fx, 1, "one.png");
    try seed(&fx, 2, "two.png");
    try seed(&fx, 7, "me.png");
    const me = try fx.signIn(t0);
    for ([_][]const u8{ "/a/users/1/delete", "/a/users/2/delete", "/a/users/7/delete" }) |path| {
        try testing.expectEqual(std.http.Status.forbidden, (try fx.get(path, me, t0)).status);
        try testing.expectEqual(std.http.Status.forbidden, (try fx.signedPost(path, me, "", t0)).status);
    }
    try testing.expect(try fileOf(&fx, 1, "one.png") and try fileOf(&fx, 2, "two.png") and try fileOf(&fx, 7, "me.png"));
    try testing.expect(!try banned(&fx, 1) and !try banned(&fx, 2) and !try banned(&fx, 7));
}

test "deleting a user: a target promoted before the write keeps everything" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try seed(&fx, 8, "aaa.png");
    const me = try fx.signIn(t0);
    var promote: Promote = .{ .fx = &fx };
    fx.db.during_admin_write = .{ .ctx = &promote, .run = Promote.run };
    try testing.expectEqual(std.http.Status.forbidden, (try fx.signedPost("/a/users/8/delete", me, "", t0)).status);
    try testing.expect(try fileOf(&fx, 8, "aaa.png"));
    try testing.expectEqual(@as(u64, 1), (try fx.db.userUploadStats(8)).count);
}

test "deleting a user stopped by the database leaves the account banned; again finishes it" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    for (0..5) |i| {
        const name = try std.fmt.allocPrint(fx.arena(), "n{d}.txt", .{i});
        try seed(&fx, 8, name);
    }
    const me = try fx.signIn(t0);
    fx.db.fail_delete_after = 2;
    try testing.expectError(error.ConnectionLost, fx.signedPost("/a/users/8/delete", me, "", t0));
    try testing.expect(try banned(&fx, 8));
    try testing.expectEqual(@as(u64, 3), (try fx.db.userUploadStats(8)).count);
    fx.db.fail_delete_user_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, fx.signedPost("/a/users/8/delete", me, "", t0));
    try testing.expect((try fx.db.findAccount(fx.arena(), 8)) != null);
    try testing.expect(try dirOf(&fx, "uploads", 8));
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/a/users/8/delete", me, "", t0)).status);
    try testing.expect((try fx.db.findAccount(fx.arena(), 8)) == null);
    try testing.expect(!try dirOf(&fx, "uploads", 8));
}

test "deleting a user whose row is gone at the last step: 404, and the directories still go" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try fx.putFile(8, "orphan.png");
    const me = try fx.signIn(t0);
    // Another admin (or a retried statement) removed the row first. The account has no uploads,
    // so the only admin writes are the ban and the delete.
    const Gone = struct {
        fx: *Fx,
        calls: u32 = 0,
        fn run(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.calls == 2) _ = self.fx.db.logins.orderedRemove(3);
        }
    };
    var gone: Gone = .{ .fx = &fx };
    fx.db.during_admin_write = .{ .ctx = &gone, .run = Gone.run };
    try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost("/a/users/8/delete", me, "", t0)).status);
    try testing.expect(!try dirOf(&fx, "uploads", 8));
}

test "deleting a user: a row that stays but is no longer listed keeps its files" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try fx.putFile(8, "orphan.png");
    const me = try fx.signIn(t0);
    // At the second admin write (the delete) the target has become an admin and is waiting
    // for confirmation again: the guard refuses, and findTarget no longer sees the account.
    const Late = struct {
        fx: *Fx,
        calls: u32 = 0,
        fn run(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.calls == 2) {
                self.fx.db.logins.items[3].admin = true;
                self.fx.db.logins.items[3].confirmed = false;
            }
        }
    };
    var late: Late = .{ .fx = &fx };
    fx.db.during_admin_write = .{ .ctx = &late, .run = Late.run };
    try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost("/a/users/8/delete", me, "", t0)).status);
    try testing.expect(try dirOf(&fx, "uploads", 8));
    try testing.expect((try fx.db.findAccount(fx.arena(), 8)) != null);
}

test "unban also drops sessions that a login racing the ban created" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const theirs = try fx.signInAs("user%40example.com", t0);
    // The ban reached the database after the login had read the row but before it made its
    // session: the account is banned and holds a session.
    fx.db.logins.items[3].banned = true;
    try testing.expectEqualStrings("/a/users?done=unbanned", (try fx.signedPost("/a/users/8/unban", me, "", t0)).location.?);
    try testing.expectEqualStrings("/login", (try fx.get("/", theirs, t0)).location.?);
}

test "deleting a user whose row is already gone: a second press still clears the directories" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try fx.putFile(8, "orphan.png");
    const me = try fx.signIn(t0);
    // The row went in an earlier press whose answer was an error: the files stayed behind.
    _ = fx.db.logins.orderedRemove(3);
    try testing.expect(try dirOf(&fx, "uploads", 8));
    try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost("/a/users/8/delete", me, "", t0)).status);
    try testing.expect(!try dirOf(&fx, "uploads", 8));
}

test "a GET of a deletion for a row that is gone clears nothing" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try fx.putFile(8, "orphan.png");
    const me = try fx.signIn(t0);
    _ = fx.db.logins.orderedRemove(3);
    try testing.expectEqual(std.http.Status.not_found, (try fx.get("/a/users/8/delete", me, t0)).status);
    try testing.expect(try dirOf(&fx, "uploads", 8));
}

test "a POST for an account that still waits keeps its files" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try fx.putFile(8, "kept.png");
    const me = try fx.signIn(t0);
    fx.db.logins.items[3].confirmed = false;
    try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost("/a/users/8/delete", me, "", t0)).status);
    try testing.expect(try dirOf(&fx, "uploads", 8));
}

test "what an admin does is recorded with the target, and what is refused too" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    for ([_][]const u8{ "aaa.png", "bbb.png", "ccc.png" }) |name| try seed(&fx, 8, name);
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    // Asking is not doing.
    _ = try fx.get("/a/users/8/delete", me, t0);
    try testing.expectEqualStrings("", try fx.takeAudit());

    _ = try fx.signedPost("/a/users/2/ban", me, "", t0);
    try testing.expectEqualStrings("level=warn scope=audit event=admin_refused user=7 ip=203.0.113.5 target=2 action=ban\n", try fx.takeAudit());
    // Lifting a ban that is not there changes nothing.
    _ = try fx.signedPost("/a/users/8/unban", me, "", t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
    _ = try fx.signedPost("/a/users/8/ban", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_banned user=7 ip=203.0.113.5 target=8 target_name=user\n", try fx.takeAudit());
    try testing.expectEqualStrings("/a/users?done=banned", (try fx.signedPost("/a/users/8/ban", me, "", t0)).location.?);
    try testing.expectEqualStrings("", try fx.takeAudit());
    _ = try fx.signedPost("/a/users/8/unban", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_unbanned user=7 ip=203.0.113.5 target=8 target_name=user\n", try fx.takeAudit());
    _ = try fx.signedPost("/a/users/8/unban", me, "", t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
    _ = try fx.signedPost("/a/users/8/uploads/aaa.png/delete", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=upload_deleted user=7 ip=203.0.113.5 target=8 target_name=user file=aaa.png\n", try fx.takeAudit());
    // One record for the account, none for each of its files; a ban already there does not stop it.
    _ = try fx.signedPost("/a/users/8/ban", me, "", t0);
    _ = try fx.takeAudit();
    _ = try fx.signedPost("/a/users/8/delete", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_deleted user=7 ip=203.0.113.5 target=8 target_name=user\n", try fx.takeAudit());
}
