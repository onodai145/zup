//! In-memory stand-in for the MySQL layer. Test-only: import from tests.
const std = @import("std");
const model = @import("model.zig");

pub const FakeDb = struct {
    gpa: std.mem.Allocator,
    users: std.ArrayList(Entry) = .empty,
    logins: std.ArrayList(LoginRow) = .empty,
    uploads: std.ArrayList(Row) = .empty,
    next_id: u64 = 1,
    views: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    /// When set, insertUpload fails with this error once (e.g. error.Boom).
    fail_insert_once: ?anyerror = null,
    /// When set, the next findUserByApiKey fails with this error.
    fail_find_api_key_once: ?anyerror = null,
    /// Emulates a case-insensitive PAD SPACE collation for findDownloadTarget.
    loose_name_match: bool = false,
    /// When set, another upload of this many bytes by the same user is recorded just before the next
    /// insertUpload, as if it had finished after this one's quota check.
    racing_upload_once: ?u64 = null,
    /// The row of the next upload is gone as soon as it is inserted, as if deleted meanwhile.
    delete_after_insert: bool = false,
    /// When set, findUploadByName fails with ConnectionLost.
    fail_find_upload_by_name: bool = false,
    /// When set, the next findUserByEmail / findUserById fails with this error.
    fail_find_login_once: ?anyerror = null,
    /// Runs while `findUserByEmail` is under way, so a test can send another request before this
    /// one has its answer.
    during_find_login: ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } = null,
    /// The same for `findUserById`, the check of every request with a session.
    during_find_user: ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } = null,
    /// When set, the next updatePassword fails with this error.
    fail_update_password_once: ?anyerror = null,
    prefs: std.ArrayList(PrefRow) = .empty,
    resets: std.ArrayList(ResetRow) = .empty,
    /// When set, the next replaceResetToken fails with this error.
    fail_replace_reset_once: ?anyerror = null,
    /// When set, another post takes the token just before the next resetPassword needs it.
    take_reset_token_once: bool = false,
    /// When set, the next register fails with this error.
    fail_register_once: ?anyerror = null,
    /// When set, another post makes the name just before the next register does.
    lose_race_once: bool = false,
    /// When set, another press of the same link confirms the account just before the next confirmUser does.
    lose_confirm_once: bool = false,
    /// When set, an admin bans the account just after the next confirmUser changes it.
    ban_after_confirm_once: bool = false,
    /// This many `updateApiKey` calls fail with DuplicateName first.
    duplicate_api_keys: u32 = 0,
    /// When set, `deleteUpload` fails with ConnectionLost after this many more deletions.
    fail_delete_after: ?u32 = null,
    /// Runs inside `deleteUpload`, so a test can add a row while a deletion is under way.
    during_delete: ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } = null,
    /// How often `listUploadsBetween` was asked.
    list_batches: u32 = 0,
    /// How often `countUploads` was asked.
    upload_counts: u32 = 0,
    /// Runs inside the admin's writes, before their guard, so a test can change the target in between.
    during_admin_write: ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } = null,
    /// When set, the next `deleteUser` fails with this error.
    fail_delete_user_once: ?anyerror = null,
    /// When set, the next userUploadStats (the header of every signed-in page) fails with this error.
    fail_user_stats_once: ?anyerror = null,

    pub const ResetRow = struct { email: []const u8, token: []const u8, created: i64 };

    pub const PrefRow = struct { user_id: u64, timezone: []const u8, pagination_items: i64 };

    pub const Entry = struct { api_key: []const u8, user: model.User, banned_owner: bool = false };
    /// A user as the web UI sees it (all slices are borrowed from the test).
    pub const LoginRow = struct {
        id: u64,
        name: []const u8,
        email: []const u8,
        apikey: []const u8,
        password: []const u8,
        admin: bool = false,
        enabled: bool = true,
        banned: bool = false,
        confirmed: bool = true,
        created: ?i64 = null,
        /// What the PHP application's "Remember Me" cookie must match.
        remember_token: [64]u8 = @splat('0'),
        /// `password` was allocated by updatePassword and is freed by deinit.
        owns_password: bool = false,
        /// `apikey` was allocated by updateApiKey and is freed by deinit.
        owns_apikey: bool = false,
        /// The code of an address that is not confirmed yet; empty when there is none.
        confirmation_code: []const u8 = "",
        /// `name`, `email` and `confirmation_code` were allocated by `register` and are freed by deinit.
        owns_text: bool = false,
    };
    pub const Row = struct {
        id: u64,
        user_id: u64,
        name: []const u8,
        hash: []const u8,
        size: u64,
        original_name: []const u8,
        original_hash: []const u8,
        created: ?i64 = null,
    };

    pub fn init(gpa: std.mem.Allocator) FakeDb {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *FakeDb) void {
        for (self.uploads.items) |r| {
            self.gpa.free(r.name);
            self.gpa.free(r.hash);
            self.gpa.free(r.original_name);
            self.gpa.free(r.original_hash);
        }
        self.uploads.deinit(self.gpa);
        for (self.logins.items) |r| {
            if (r.owns_password) self.gpa.free(r.password);
            if (r.owns_apikey) self.gpa.free(r.apikey);
            if (r.owns_text) {
                self.gpa.free(r.name);
                self.gpa.free(r.email);
                self.gpa.free(r.confirmation_code);
            }
        }
        self.logins.deinit(self.gpa);
        for (self.prefs.items) |p| self.gpa.free(p.timezone);
        self.prefs.deinit(self.gpa);
        for (self.resets.items) |r| {
            self.gpa.free(r.email);
            self.gpa.free(r.token);
        }
        self.resets.deinit(self.gpa);
        self.users.deinit(self.gpa);
        self.views.deinit(self.gpa);
    }

    pub fn addUser(self: *FakeDb, api_key: []const u8, user: model.User) !void {
        try self.users.append(self.gpa, .{ .api_key = api_key, .user = user });
    }

    pub fn addLogin(self: *FakeDb, row: LoginRow) !void {
        try self.logins.append(self.gpa, row);
    }

    /// The stored hash of a login user (for tests that watch rehashing).
    pub fn passwordOf(self: *const FakeDb, id: u64) ?[]const u8 {
        for (self.logins.items) |r| if (r.id == id) return r.password;
        return null;
    }

    /// Seeds an upload row directly (as if made by the PHP app).
    pub fn seedUpload(self: *FakeDb, user_id: u64, name: []const u8, size: u64, original_name: []const u8, original_hash: []const u8) !void {
        try self.insertUpload(.{
            .user_id = user_id,
            .hash = original_hash,
            .name = name,
            .size = size,
            .original_name = original_name,
            .original_hash = original_hash,
            .now = "2016-01-01 00:00:00",
        });
    }

    // ---- the DB interface used by handlers --------------------------------

    pub fn findUserByApiKey(self: *FakeDb, arena: std.mem.Allocator, key: []const u8) !?model.User {
        _ = arena;
        if (self.fail_find_api_key_once) |e| {
            self.fail_find_api_key_once = null;
            return e;
        }
        for (self.users.items) |e| if (std.mem.eql(u8, e.api_key, key)) return e.user;
        return null;
    }

    pub fn findUserByEmail(self: *FakeDb, arena: std.mem.Allocator, email: []const u8) !?model.LoginUser {
        if (self.during_find_login) |hook| hook.run(hook.ctx);
        if (self.fail_find_login_once) |e| {
            self.fail_find_login_once = null;
            return e;
        }
        for (self.logins.items) |r| if (std.mem.eql(u8, r.email, email)) return try loginUser(arena, r);
        return null;
    }

    pub fn findUserById(self: *FakeDb, arena: std.mem.Allocator, id: u64) !?model.LoginUser {
        if (self.during_find_user) |hook| hook.run(hook.ctx);
        if (self.fail_find_login_once) |e| {
            self.fail_find_login_once = null;
            return e;
        }
        for (self.logins.items) |r| if (r.id == id) return try loginUser(arena, r);
        return null;
    }

    pub fn updatePassword(self: *FakeDb, id: u64, hash: []const u8, now: []const u8) !void {
        _ = now;
        if (self.fail_update_password_once) |e| {
            self.fail_update_password_once = null;
            return e;
        }
        for (self.logins.items) |*r| if (r.id == id) {
            const copy = try self.gpa.dupe(u8, hash);
            if (r.owns_password) self.gpa.free(r.password);
            r.password = copy;
            r.owns_password = true;
        };
    }

    pub fn replaceResetToken(self: *FakeDb, email: []const u8, token_hash: []const u8, now: []const u8) !void {
        if (self.fail_replace_reset_once) |e| {
            self.fail_replace_reset_once = null;
            return e;
        }
        self.removeResets(email);
        const owned_email = try self.gpa.dupe(u8, email);
        errdefer self.gpa.free(owned_email);
        const owned_token = try self.gpa.dupe(u8, token_hash);
        errdefer self.gpa.free(owned_token);
        try self.resets.append(self.gpa, .{ .email = owned_email, .token = owned_token, .created = try secondsOf(now) });
    }

    pub fn findResetToken(self: *FakeDb, arena: std.mem.Allocator, token_hash: []const u8) !?model.ResetToken {
        for (self.resets.items) |r| if (std.mem.eql(u8, r.token, token_hash))
            return .{ .email = try arena.dupe(u8, r.email), .created = r.created };
        return null;
    }

    pub fn deleteResetTokens(self: *FakeDb, email: []const u8) !void {
        self.removeResets(email);
    }

    fn removeResets(self: *FakeDb, email: []const u8) void {
        var i: usize = 0;
        while (i < self.resets.items.len) {
            if (std.mem.eql(u8, self.resets.items[i].email, email)) {
                const r = self.resets.orderedRemove(i);
                self.gpa.free(r.email);
                self.gpa.free(r.token);
            } else i += 1;
        }
    }

    /// `YYYY-MM-DD HH:MM:SS` in UTC, as `clock.formatUtc` writes it, back to seconds from 1970.
    fn secondsOf(s: []const u8) !i64 {
        const year = try std.fmt.parseInt(u16, s[0..4], 10);
        const month = try std.fmt.parseInt(u4, s[5..7], 10);
        var days: i64 = try std.fmt.parseInt(i64, s[8..10], 10) - 1;
        var y: u16 = 1970;
        while (y < year) : (y += 1) days += std.time.epoch.getDaysInYear(y);
        var m: u4 = 1;
        while (m < month) : (m += 1) days += std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(m)));
        const hour = try std.fmt.parseInt(i64, s[11..13], 10);
        const minute = try std.fmt.parseInt(i64, s[14..16], 10);
        const second = try std.fmt.parseInt(i64, s[17..19], 10);
        return days * 86400 + hour * 3600 + minute * 60 + second;
    }

    /// The token of `email` taken, `updatePassword` and the remember token: all together or none
    /// (the token is still there when the password could not be stored).
    pub fn resetPassword(self: *FakeDb, id: u64, email: []const u8, token_hash: []const u8, hash: []const u8, remember_token: []const u8, now: []const u8) !void {
        if (self.take_reset_token_once) {
            self.take_reset_token_once = false;
            self.removeResets(email);
        }
        const held = for (self.resets.items) |r| {
            if (std.mem.eql(u8, r.email, email) and std.mem.eql(u8, r.token, token_hash)) break true;
        } else false;
        if (!held) return error.TokenGone;
        try self.updatePassword(id, hash, now);
        for (self.logins.items) |*r| if (r.id == id) @memcpy(&r.remember_token, remember_token);
        self.removeResets(email);
    }

    pub fn nameTaken(self: *FakeDb, name: []const u8) !bool {
        for (self.logins.items) |r| if (std.mem.eql(u8, r.name, name)) return true;
        return false;
    }

    pub fn emailTaken(self: *FakeDb, email: []const u8) !bool {
        for (self.logins.items) |r| if (std.mem.eql(u8, r.email, email)) return true;
        return false;
    }

    pub fn codeTaken(self: *FakeDb, code: []const u8) !bool {
        if (code.len == 0) return false;
        for (self.logins.items) |r| if (std.mem.eql(u8, r.confirmation_code, code)) return true;
        return false;
    }

    /// The account and its first-user rule, as the statement of the real database does them. A new
    /// row is the last one of `logins`.
    pub fn register(self: *FakeDb, n: model.NewUser) !model.Registered {
        if (self.fail_register_once) |e| {
            self.fail_register_once = null;
            return e;
        }
        var next: u64 = 1;
        for (self.logins.items) |r| next = @max(next, r.id + 1);
        if (self.lose_race_once) {
            self.lose_race_once = false;
            // Someone else's post made the name an instant ago.
            try self.addLogin(.{ .id = next, .name = n.name, .email = "other@example.net", .apikey = "OTHERKEY", .password = "x" });
            return error.DuplicateName;
        }
        if (self.duplicate_api_keys > 0) {
            self.duplicate_api_keys -= 1;
            return error.DuplicateName;
        }
        for (self.logins.items) |r| {
            if (std.mem.eql(u8, r.name, n.name) or std.mem.eql(u8, r.email, n.email) or std.mem.eql(u8, r.apikey, n.apikey))
                return error.DuplicateName;
        }
        const first = self.logins.items.len == 0;
        const confirmed = first or !n.require_confirmation;
        const enabled = first or !n.require_approval;
        const name = try self.gpa.dupe(u8, n.name);
        errdefer self.gpa.free(name);
        const email = try self.gpa.dupe(u8, n.email);
        errdefer self.gpa.free(email);
        const apikey = try self.gpa.dupe(u8, n.apikey);
        errdefer self.gpa.free(apikey);
        const pw = try self.gpa.dupe(u8, n.password);
        errdefer self.gpa.free(pw);
        const code = try self.gpa.dupe(u8, if (confirmed) "" else n.confirmation_code);
        errdefer self.gpa.free(code);
        try self.logins.append(self.gpa, .{
            .id = next,
            .name = name,
            .email = email,
            .apikey = apikey,
            .password = pw,
            .admin = first,
            .enabled = enabled,
            .confirmed = confirmed,
            .confirmation_code = code,
            .created = try secondsOf(n.now),
            .owns_password = true,
            .owns_apikey = true,
            .owns_text = true,
        });
        return .{ .id = next, .first = first, .enabled = enabled, .confirmed = confirmed };
    }

    pub fn findUserByCode(self: *FakeDb, arena: std.mem.Allocator, code: []const u8) !?model.LoginUser {
        if (code.len == 0) return null;
        for (self.logins.items) |r| if (std.mem.eql(u8, r.confirmation_code, code)) return try loginUser(arena, r);
        return null;
    }

    pub fn confirmUser(self: *FakeDb, id: u64, code: []const u8, now: []const u8) !bool {
        _ = now;
        if (code.len == 0) return false;
        if (self.lose_confirm_once) {
            self.lose_confirm_once = false;
            // The other press was first: the code is spent, and this one changes nothing.
            for (self.logins.items) |*r| {
                if (r.id != id) continue;
                r.confirmed = true;
                if (r.owns_text) self.gpa.free(r.confirmation_code);
                r.confirmation_code = "";
            }
            return false;
        }
        for (self.logins.items) |*r| {
            if (r.id != id or !std.mem.eql(u8, r.confirmation_code, code)) continue;
            r.confirmed = true;
            if (r.owns_text) self.gpa.free(r.confirmation_code);
            r.confirmation_code = "";
            if (self.ban_after_confirm_once) {
                self.ban_after_confirm_once = false;
                r.banned = true;
            }
            return true;
        }
        return false;
    }

    fn loginUser(arena: std.mem.Allocator, r: LoginRow) !model.LoginUser {
        return .{
            .id = r.id,
            .name = try arena.dupe(u8, r.name),
            .email = try arena.dupe(u8, r.email),
            .apikey = try arena.dupe(u8, r.apikey),
            .password = try arena.dupe(u8, r.password),
            .admin = r.admin,
            .enabled = r.enabled,
            .banned = r.banned,
            .confirmed = r.confirmed,
        };
    }

    pub fn sumUserUploadSize(self: *FakeDb, user_id: u64) !u64 {
        var total: u64 = 0;
        for (self.uploads.items) |r| if (r.user_id == user_id) {
            total += r.size;
        };
        return total;
    }

    pub fn findUploadByOriginalHash(self: *FakeDb, arena: std.mem.Allocator, user_id: u64, original_hash: []const u8) !?model.Upload {
        // Newest first, like `ORDER BY id DESC` in the MySQL layer.
        var i = self.uploads.items.len;
        while (i > 0) {
            i -= 1;
            const r = self.uploads.items[i];
            if (r.user_id == user_id and std.mem.eql(u8, r.original_hash, original_hash)) {
                return .{
                    .id = r.id,
                    .user_id = r.user_id,
                    .name = try arena.dupe(u8, r.name),
                    .original_name = try arena.dupe(u8, r.original_name),
                };
            }
        }
        return null;
    }

    pub fn updateOriginalName(self: *FakeDb, id: u64, original_name: []const u8, now: []const u8) !void {
        _ = now;
        for (self.uploads.items) |*r| if (r.id == id) {
            self.gpa.free(r.original_name);
            r.original_name = try self.gpa.dupe(u8, original_name);
        };
    }

    pub fn insertUpload(self: *FakeDb, n: model.NewUpload) anyerror!void {
        if (self.racing_upload_once) |size| {
            self.racing_upload_once = null;
            try self.seedUpload(n.user_id, "racer.bin", size, "racer.bin", "racer");
        }
        if (self.fail_insert_once) |e| {
            self.fail_insert_once = null;
            return e;
        }
        for (self.uploads.items) |r| if (std.mem.eql(u8, r.name, n.name)) return error.DuplicateName;
        const id = self.next_id;
        self.next_id += 1;
        try self.uploads.append(self.gpa, .{
            .id = id,
            .user_id = n.user_id,
            .name = try self.gpa.dupe(u8, n.name),
            .hash = try self.gpa.dupe(u8, n.hash),
            .size = n.size,
            .original_name = try self.gpa.dupe(u8, n.original_name),
            .original_hash = try self.gpa.dupe(u8, n.original_hash),
        });
        if (self.delete_after_insert) try self.deleteUploadByName(n.name);
    }

    pub fn deleteUploadByName(self: *FakeDb, name: []const u8) !void {
        for (self.uploads.items, 0..) |r, i| if (std.mem.eql(u8, r.name, name)) {
            self.gpa.free(r.name);
            self.gpa.free(r.hash);
            self.gpa.free(r.original_name);
            self.gpa.free(r.original_hash);
            _ = self.uploads.orderedRemove(i);
            return;
        };
    }

    pub fn findDownloadTarget(self: *FakeDb, arena: std.mem.Allocator, name: []const u8) !?model.DownloadTarget {
        for (self.uploads.items) |r| if (self.nameMatches(r.name, name)) {
            var banned = false;
            for (self.users.items) |e| if (e.user.id == r.user_id) {
                banned = e.user.banned;
            };
            return .{
                .upload_id = r.id,
                .user_id = r.user_id,
                .name = try arena.dupe(u8, r.name),
                .original_name = try arena.dupe(u8, r.original_name),
                .user_banned = banned,
            };
        };
        return null;
    }

    fn nameMatches(self: *const FakeDb, stored: []const u8, wanted: []const u8) bool {
        if (!self.loose_name_match) return std.mem.eql(u8, stored, wanted);
        return std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, stored, " "), std.mem.trimEnd(u8, wanted, " "));
    }

    pub fn incrementViews(self: *FakeDb, upload_id: u64) !void {
        const g = try self.views.getOrPut(self.gpa, upload_id);
        if (!g.found_existing) g.value_ptr.* = 0;
        g.value_ptr.* += 1;
    }

    pub fn seedUploadAt(self: *FakeDb, user_id: u64, name: []const u8, original_name: []const u8, size: u64, created: ?i64) !void {
        try self.seedUpload(user_id, name, size, original_name, "seeded");
        self.uploads.items[self.uploads.items.len - 1].created = created;
    }

    pub fn seedPreferences(self: *FakeDb, user_id: u64, timezone: []const u8, pagination_items: i64) !void {
        try self.prefs.append(self.gpa, .{ .user_id = user_id, .timezone = try self.gpa.dupe(u8, timezone), .pagination_items = pagination_items });
    }

    pub fn userUploadStats(self: *FakeDb, user_id: u64) !model.UploadStats {
        if (self.fail_user_stats_once) |e| {
            self.fail_user_stats_once = null;
            return e;
        }
        var out: model.UploadStats = .{ .count = 0, .bytes = 0 };
        for (self.uploads.items) |r| if (r.user_id == user_id) {
            out.count += 1;
            out.bytes += r.size;
        };
        return out;
    }

    pub fn listUploads(self: *FakeDb, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter, limit: u64, offset: u64) ![]const model.UploadRow {
        var all: std.ArrayList(model.UploadRow) = .empty;
        for (self.uploads.items) |r| if (r.user_id == user_id and inFilter(filter, r.name, r.original_name, r.size, r.created)) try all.append(arena, .{
            .id = r.id,
            .name = try arena.dupe(u8, r.name),
            .original_name = try arena.dupe(u8, r.original_name),
            .size = r.size,
            .views = self.views.get(r.id) orelse 0,
            .created = r.created,
        });
        std.mem.sort(model.UploadRow, all.items, {}, newerFirst);
        const start: usize = @intCast(@min(offset, all.items.len));
        const end: usize = @intCast(@min(start +| limit, all.items.len));
        return all.items[start..end];
    }

    pub fn countUploads(self: *FakeDb, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter) !u64 {
        _ = arena;
        self.upload_counts += 1;
        var n: u64 = 0;
        for (self.uploads.items) |r| if (r.user_id == user_id and inFilter(filter, r.name, r.original_name, r.size, r.created)) {
            n += 1;
        };
        return n;
    }

    /// The conditions of the real one, but the names are compared without ASCII case only: the collation's folding
    /// is tested against the database (db_tests.zig).
    fn inFilter(f: model.UploadFilter, name: []const u8, original_name: []const u8, size: u64, created: ?i64) bool {
        if (f.term) |t| {
            if (std.ascii.findIgnoreCasePos(original_name, 0, t) == null and std.ascii.findIgnoreCasePos(name, 0, t) == null) return false;
        }
        if (f.ext) |e| {
            if (name.len <= e.len or name[name.len - e.len - 1] != '.') return false;
            if (!std.ascii.eqlIgnoreCase(name[name.len - e.len ..], e)) return false;
        }
        if (f.min_size) |min| if (size < min) return false;
        if (f.max_size) |max| if (size > max) return false;
        if (f.from) |from| if (created == null or created.? < from) return false;
        if (f.until) |until| if (created == null or created.? >= until) return false;
        return true;
    }

    /// `ORDER BY created_at DESC, id DESC`: a NULL date sorts last.
    fn newerFirst(_: void, a: model.UploadRow, b: model.UploadRow) bool {
        const at = a.created orelse std.math.minInt(i64);
        const bt = b.created orelse std.math.minInt(i64);
        if (at != bt) return at > bt;
        return a.id > b.id;
    }

    fn uploadOf(arena: std.mem.Allocator, r: Row) !model.Upload {
        return .{ .id = r.id, .user_id = r.user_id, .name = try arena.dupe(u8, r.name), .original_name = try arena.dupe(u8, r.original_name) };
    }

    pub fn findUploadByName(self: *FakeDb, arena: std.mem.Allocator, user_id: u64, name: []const u8) !?model.Upload {
        if (self.fail_find_upload_by_name) return error.ConnectionLost;
        for (self.uploads.items) |r| if (r.user_id == user_id and self.nameMatches(r.name, name)) return try uploadOf(arena, r);
        return null;
    }

    pub fn findUploadById(self: *FakeDb, arena: std.mem.Allocator, user_id: u64, id: u64) !?model.Upload {
        for (self.uploads.items) |r| if (r.user_id == user_id and r.id == id) return try uploadOf(arena, r);
        return null;
    }

    fn removeUpload(self: *FakeDb, id: u64, user_id: u64) !bool {
        if (self.fail_delete_after) |left| {
            if (left == 0) {
                self.fail_delete_after = null;
                return error.ConnectionLost;
            }
            self.fail_delete_after = left - 1;
        }
        if (self.during_delete) |hook| hook.run(hook.ctx);
        for (self.uploads.items, 0..) |r, i| if (r.id == id and r.user_id == user_id) {
            self.gpa.free(r.name);
            self.gpa.free(r.hash);
            self.gpa.free(r.original_name);
            self.gpa.free(r.original_hash);
            _ = self.uploads.orderedRemove(i);
            return true;
        };
        return false;
    }

    pub fn deleteUpload(self: *FakeDb, id: u64, user_id: u64) !bool {
        return self.removeUpload(id, user_id);
    }

    pub fn maxUploadId(self: *FakeDb, user_id: u64) !u64 {
        var max: u64 = 0;
        for (self.uploads.items) |r| if (r.user_id == user_id) {
            max = @max(max, r.id);
        };
        return max;
    }

    pub fn listUploadsBetween(self: *FakeDb, arena: std.mem.Allocator, user_id: u64, after_id: u64, max_id: u64, limit: u64) ![]const model.Upload {
        self.list_batches += 1;
        var out: std.ArrayList(model.Upload) = .empty;
        // Rows are kept in insertion order, which is id order.
        for (self.uploads.items) |r| {
            if (out.items.len >= limit) break;
            if (r.user_id == user_id and r.id > after_id and r.id <= max_id) try out.append(arena, try uploadOf(arena, r));
        }
        return out.items;
    }

    pub fn findPreferences(self: *FakeDb, arena: std.mem.Allocator, user_id: u64) !?model.Preferences {
        for (self.prefs.items) |p| if (p.user_id == user_id) {
            return .{ .timezone = try arena.dupe(u8, p.timezone), .pagination_items = p.pagination_items };
        };
        return null;
    }

    pub fn savePreferences(self: *FakeDb, user_id: u64, timezone: []const u8, pagination_items: i64, now: []const u8) !void {
        _ = now;
        var found = false;
        for (self.prefs.items) |*p| if (p.user_id == user_id) {
            const copy = try self.gpa.dupe(u8, timezone);
            self.gpa.free(p.timezone);
            p.timezone = copy;
            p.pagination_items = pagination_items;
            found = true;
        };
        if (!found) try self.seedPreferences(user_id, timezone, pagination_items);
    }

    pub fn updateApiKey(self: *FakeDb, id: u64, key: []const u8, now: []const u8) !void {
        _ = now;
        if (self.duplicate_api_keys > 0) {
            self.duplicate_api_keys -= 1;
            return error.DuplicateName;
        }
        for (self.logins.items) |r| if (r.id != id and std.mem.eql(u8, r.apikey, key)) return error.DuplicateName;
        for (self.logins.items) |*r| if (r.id == id) {
            const copy = try self.gpa.dupe(u8, key);
            if (r.owns_apikey) self.gpa.free(r.apikey);
            r.apikey = copy;
            r.owns_apikey = true;
        };
    }

    // ---- the admin pages (2c spec) ----------------------------------------

    fn accountOf(self: *FakeDb, arena: std.mem.Allocator, r: LoginRow) !model.Account {
        const stats = try self.userUploadStats(r.id);
        return .{
            .id = r.id,
            .name = try arena.dupe(u8, r.name),
            .email = try arena.dupe(u8, r.email),
            .admin = r.admin,
            .enabled = r.enabled,
            .banned = r.banned,
            .confirmed = r.confirmed,
            .created = r.created,
            .upload_count = stats.count,
            .upload_bytes = stats.bytes,
        };
    }

    fn listed(r: LoginRow, f: model.AccountFilter) bool {
        return (!f.require_confirmed or r.confirmed) and (!f.require_enabled or r.enabled);
    }

    pub fn countAccounts(self: *FakeDb, f: model.AccountFilter) !u64 {
        var n: u64 = 0;
        for (self.logins.items) |r| {
            if (listed(r, f)) n += 1;
        }
        return n;
    }

    pub fn listAccounts(self: *FakeDb, arena: std.mem.Allocator, f: model.AccountFilter, limit: u64, offset: u64) ![]const model.Account {
        var all: std.ArrayList(model.Account) = .empty;
        for (self.logins.items) |r| {
            if (listed(r, f)) try all.append(arena, try self.accountOf(arena, r));
        }
        std.mem.sort(model.Account, all.items, {}, byId);
        const start: usize = @intCast(@min(offset, all.items.len));
        const end: usize = @intCast(@min(start +| limit, all.items.len));
        return all.items[start..end];
    }

    fn byId(_: void, a: model.Account, b: model.Account) bool {
        return a.id < b.id;
    }

    pub fn findAccount(self: *FakeDb, arena: std.mem.Allocator, id: u64) !?model.Account {
        for (self.logins.items) |r| if (r.id == id) return try self.accountOf(arena, r);
        return null;
    }

    fn loginRow(self: *FakeDb, id: u64) ?*LoginRow {
        for (self.logins.items) |*r| if (r.id == id) return r;
        return null;
    }

    /// The condition of the SQL (2c spec, section 4), written apart from the handler's rule.
    fn writable(actor_id: u64, target: *const LoginRow) bool {
        return target.id != 1 and target.id != actor_id and (!target.admin or actor_id == 1);
    }

    fn adminWrite(self: *FakeDb) void {
        if (self.during_admin_write) |hook| hook.run(hook.ctx);
    }

    /// Who waits for an answer (the SQL's `request_condition`).
    fn waiting(r: LoginRow, require_confirmed: bool) bool {
        return !r.enabled and !r.banned and (!require_confirmed or r.confirmed);
    }

    pub fn countRequests(self: *FakeDb, require_confirmed: bool) !u64 {
        var n: u64 = 0;
        for (self.logins.items) |r| {
            if (waiting(r, require_confirmed)) n += 1;
        }
        return n;
    }

    pub fn listRequests(self: *FakeDb, arena: std.mem.Allocator, require_confirmed: bool, limit: u64, offset: u64) ![]const model.Account {
        var all: std.ArrayList(model.Account) = .empty;
        for (self.logins.items) |r| {
            if (waiting(r, require_confirmed)) try all.append(arena, try self.accountOf(arena, r));
        }
        std.mem.sort(model.Account, all.items, {}, byId);
        const start: usize = @intCast(@min(offset, all.items.len));
        const end: usize = @intCast(@min(start +| limit, all.items.len));
        return all.items[start..end];
    }

    pub fn acceptUser(self: *FakeDb, actor_id: u64, target_id: u64, require_confirmed: bool, now: []const u8) !bool {
        _ = now;
        self.adminWrite();
        const r = self.loginRow(target_id) orelse return false;
        if (!writable(actor_id, r) or !waiting(r.*, require_confirmed)) return false;
        r.enabled = true;
        return true;
    }

    pub fn rejectUser(self: *FakeDb, actor_id: u64, target_id: u64, require_confirmed: bool) !bool {
        self.adminWrite();
        const r = self.loginRow(target_id) orelse return false;
        if (!waiting(r.*, require_confirmed)) return false;
        return self.deleteRow(actor_id, target_id);
    }

    pub fn setBanned(self: *FakeDb, actor_id: u64, target_id: u64, banned: bool, now: []const u8) !bool {
        _ = now;
        self.adminWrite();
        const r = self.loginRow(target_id) orelse return false;
        if (!writable(actor_id, r) or r.banned == banned) return false;
        r.banned = banned;
        return true;
    }

    pub fn deleteUser(self: *FakeDb, actor_id: u64, target_id: u64) !bool {
        if (self.fail_delete_user_once) |e| {
            self.fail_delete_user_once = null;
            return e;
        }
        self.adminWrite();
        return self.deleteRow(actor_id, target_id);
    }

    /// The row and what hangs on it, when the rule lets `actor_id` do it.
    fn deleteRow(self: *FakeDb, actor_id: u64, target_id: u64) !bool {
        const index = for (self.logins.items, 0..) |r, at| {
            if (r.id == target_id) break at;
        } else return false;
        const r = &self.logins.items[index];
        if (!writable(actor_id, r)) return false;
        if (r.owns_password) self.gpa.free(r.password);
        if (r.owns_apikey) self.gpa.free(r.apikey);
        if (r.owns_text) {
            self.gpa.free(r.name);
            self.gpa.free(r.email);
            self.gpa.free(r.confirmation_code);
        }
        _ = self.logins.orderedRemove(index);
        // The foreign keys: preferences and uploads go with the user.
        var i: usize = 0;
        while (i < self.prefs.items.len) {
            if (self.prefs.items[i].user_id == target_id) {
                self.gpa.free(self.prefs.items[i].timezone);
                _ = self.prefs.orderedRemove(i);
            } else i += 1;
        }
        i = 0;
        while (i < self.uploads.items.len) {
            const u = self.uploads.items[i];
            if (u.user_id == target_id) {
                self.gpa.free(u.name);
                self.gpa.free(u.hash);
                self.gpa.free(u.original_name);
                self.gpa.free(u.original_hash);
                _ = self.uploads.orderedRemove(i);
            } else i += 1;
        }
        return true;
    }

    pub fn adminDeleteUpload(self: *FakeDb, actor_id: u64, target_id: u64, upload_id: u64) !bool {
        self.adminWrite();
        const r = self.loginRow(target_id) orelse return false;
        if (!(actor_id == 1 or r.id == actor_id or (r.id != 1 and !r.admin))) return false;
        return self.removeUpload(upload_id, target_id);
    }
};

test "login lookups and password updates" {
    var db = FakeDb.init(std.testing.allocator);
    defer db.deinit();
    try db.addLogin(.{ .id = 1, .name = "me", .email = "me@example.com", .apikey = "K", .password = "old" });
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("me", (try db.findUserByEmail(a, "me@example.com")).?.name);
    try std.testing.expect((try db.findUserByEmail(a, "ME@example.com")) == null); // exact, like utf8mb3_bin
    try std.testing.expectEqual(@as(u64, 1), (try db.findUserById(a, 1)).?.id);
    try db.updatePassword(1, "new1", "now");
    try db.updatePassword(1, "new2", "now"); // frees the first copy
    try std.testing.expectEqualStrings("new2", db.passwordOf(1).?);
    db.fail_find_login_once = error.ConnectionLost;
    try std.testing.expectError(error.ConnectionLost, db.findUserById(a, 1));
    try std.testing.expect((try db.findUserById(a, 1)) != null); // once
}

test "upload list, stats, ownership and batches" {
    var db = FakeDb.init(std.testing.allocator);
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try db.seedUploadAt(1, "old.png", "old.png", 10, 100);
    try db.seedUploadAt(1, "nul.png", "nul.png", 30, null);
    try db.seedUploadAt(1, "new.png", "new.png", 20, 200);
    try db.seedUploadAt(2, "oth.png", "oth.png", 40, 300);

    try std.testing.expectEqual(model.UploadStats{ .count = 3, .bytes = 60 }, try db.userUploadStats(1));
    const rows = try db.listUploads(a, 1, .{}, 10, 0);
    try std.testing.expectEqualStrings("new.png", rows[0].name);
    try std.testing.expectEqualStrings("old.png", rows[1].name);
    try std.testing.expectEqualStrings("nul.png", rows[2].name); // a NULL date sorts last
    try std.testing.expectEqualStrings("old.png", (try db.listUploads(a, 1, .{}, 1, 1))[0].name);
    try std.testing.expectEqual(@as(usize, 0), (try db.listUploads(a, 1, .{}, 6, 30)).len);

    try std.testing.expect((try db.findUploadByName(a, 1, "oth.png")) == null);
    const new = (try db.findUploadByName(a, 1, "new.png")).?;
    // By number, as the real one does: only the owner's.
    try std.testing.expectEqualStrings("new.png", (try db.findUploadById(a, 1, new.id)).?.name);
    try std.testing.expect((try db.findUploadById(a, 2, new.id)) == null);
    try std.testing.expect((try db.findUploadById(a, 1, 99_999)) == null);
    const max = try db.maxUploadId(1);
    try std.testing.expectEqual(new.id, max);
    const first = try db.listUploadsBetween(a, 1, 0, max, 2);
    try std.testing.expectEqual(@as(usize, 2), first.len);
    try std.testing.expectEqualStrings("old.png", first[0].name);
    const rest = try db.listUploadsBetween(a, 1, first[1].id, max, 2);
    try std.testing.expectEqualStrings("new.png", rest[0].name);

    try std.testing.expect(!try db.deleteUpload(new.id, 2)); // not the owner: nothing happens
    try std.testing.expect((try db.findUploadByName(a, 1, "new.png")) != null);
    try std.testing.expect(try db.deleteUpload(new.id, 1));
    try std.testing.expect((try db.findUploadByName(a, 1, "new.png")) == null);
}

test "upload search: ASCII case only, the same ends and dates as the real one" {
    var db = FakeDb.init(std.testing.allocator);
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try db.seedUploadAt(1, "aaa.png", "Photo.PNG", 100, 100);
    try db.seedUploadAt(1, "bbb.txt", "notes.txt", 200, null);
    try db.seedUploadAt(2, "ccc.png", "Photo.PNG", 100, 100);

    for ([_]model.UploadFilter{
        .{ .term = "photo" },
        .{ .term = "AAA" },
        .{ .ext = "PNG" },
        .{ .max_size = 100 },
        .{ .from = 100 },
        .{ .until = 101 },
    }) |f| {
        const rows = try db.listUploads(a, 1, f, 10, 0);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("aaa.png", rows[0].name);
        try std.testing.expectEqual(@as(u64, 1), try db.countUploads(a, 1, f));
    }
    try std.testing.expectEqual(@as(u64, 0), try db.countUploads(a, 1, .{ .ext = "ng" }));
    try std.testing.expectEqual(@as(u64, 0), try db.countUploads(a, 1, .{ .until = 100 }));
    try std.testing.expectEqual(@as(u64, 2), try db.countUploads(a, 1, .{}));
}

test "preferences and the API key" {
    var db = FakeDb.init(std.testing.allocator);
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expect((try db.findPreferences(a, 1)) == null);
    try db.savePreferences(1, "Asia/Tokyo", 9, "now");
    try db.savePreferences(1, "UTC", 4, "now");
    try std.testing.expectEqual(@as(usize, 1), db.prefs.items.len);
    try std.testing.expectEqualStrings("UTC", (try db.findPreferences(a, 1)).?.timezone);

    try db.addLogin(.{ .id = 1, .name = "me", .email = "me@example.com", .apikey = "OLD", .password = "x" });
    try db.addLogin(.{ .id = 2, .name = "you", .email = "you@example.com", .apikey = "YOURS", .password = "x" });
    try db.updateApiKey(1, "NEW1", "now");
    try db.updateApiKey(1, "NEW2", "now"); // frees the first copy
    try std.testing.expectEqualStrings("NEW2", (try db.findUserById(a, 1)).?.apikey);
    try std.testing.expectError(error.DuplicateName, db.updateApiKey(1, "YOURS", "now"));
    db.duplicate_api_keys = 1;
    try std.testing.expectError(error.DuplicateName, db.updateApiKey(1, "NEW3", "now"));
    try db.updateApiKey(1, "NEW3", "now");
}

test "accounts: listed by the flags with their uploads; writes guarded like the SQL" {
    var db = FakeDb.init(std.testing.allocator);
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // out of id order on purpose
    try db.addLogin(.{ .id = 8, .name = "user", .email = "u@example.com", .apikey = "K8", .password = "x", .created = 100 });
    try db.addLogin(.{ .id = 1, .name = "owner", .email = "o@example.com", .apikey = "K1", .password = "x", .admin = true });
    try db.addLogin(.{ .id = 2, .name = "boss", .email = "b@example.com", .apikey = "K2", .password = "x", .admin = true });
    try db.addLogin(.{ .id = 3, .name = "wait", .email = "w@example.com", .apikey = "K3", .password = "x", .enabled = false });
    try db.addLogin(.{ .id = 4, .name = "unconfirmed", .email = "n@example.com", .apikey = "K4", .password = "x", .confirmed = false });
    try db.seedUpload(8, "a.txt", 10, "a.txt", "h1");
    try db.seedUpload(8, "b.txt", 20, "b.txt", "h2");
    try db.seedUpload(2, "c.txt", 40, "c.txt", "h3");
    try db.seedPreferences(8, "UTC", 6);

    const both: model.AccountFilter = .{ .require_confirmed = true, .require_enabled = true };
    try std.testing.expectEqual(@as(u64, 3), try db.countAccounts(both));
    try std.testing.expectEqual(@as(u64, 5), try db.countAccounts(.{ .require_confirmed = false, .require_enabled = false }));
    const page = try db.listAccounts(a, both, 2, 1);
    try std.testing.expectEqual(@as(usize, 2), page.len);
    try std.testing.expectEqual(@as(u64, 2), page[0].id);
    try std.testing.expectEqual(@as(u64, 8), page[1].id);
    try std.testing.expectEqual(@as(u64, 2), page[1].upload_count);
    try std.testing.expectEqual(@as(u64, 30), page[1].upload_bytes);
    try std.testing.expectEqual(@as(?i64, 100), page[1].created);
    try std.testing.expectEqualStrings("wait", (try db.findAccount(a, 3)).?.name); // the caller filters
    try std.testing.expect((try db.findAccount(a, 99)) == null);

    // the guard: never #1, never oneself, an admin only by #1
    try std.testing.expect(!try db.setBanned(2, 1, true, "now"));
    try std.testing.expect(!try db.setBanned(2, 2, true, "now"));
    try std.testing.expect(!try db.setBanned(8, 2, true, "now"));
    try std.testing.expect(try db.setBanned(2, 8, true, "now"));
    try std.testing.expect((try db.findAccount(a, 8)).?.banned);
    try std.testing.expect(!try db.setBanned(2, 8, true, "now")); // already so: the fake reports no change (MySQL may, as updated_at moves)
    try std.testing.expect(try db.setBanned(2, 8, false, "now"));
    try std.testing.expect(try db.setBanned(1, 2, true, "now"));

    const owners = (try db.findUploadByName(a, 2, "c.txt")).?;
    try std.testing.expect(!try db.adminDeleteUpload(8, 2, owners.id)); // a plain id may not touch an admin's file
    try std.testing.expect(!try db.adminDeleteUpload(1, 8, owners.id)); // the upload is not that account's
    try std.testing.expect(try db.adminDeleteUpload(2, 2, owners.id)); // one's own

    try std.testing.expect(!try db.deleteUser(2, 1));
    try std.testing.expect(!try db.deleteUser(2, 2));
    try std.testing.expect(try db.deleteUser(2, 8));
    try std.testing.expect((try db.findAccount(a, 8)) == null);
    try std.testing.expect((try db.findPreferences(a, 8)) == null); // the foreign keys
    try std.testing.expectEqual(@as(u64, 0), (try db.userUploadStats(8)).count);
    try std.testing.expect(!try db.deleteUser(1, 8));
}

test "reset tokens: one per address, found by its hash, gone with the address" {
    var db = FakeDb.init(std.testing.allocator);
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try db.replaceResetToken("a@example.com", "h1", "2026-12-22 01:02:03");
    try db.replaceResetToken("b@example.com", "h2", "1970-01-01 00:00:10");
    try std.testing.expectEqual(@as(i64, 1797901323), (try db.findResetToken(a, "h1")).?.created);
    try std.testing.expectEqual(@as(i64, 10), (try db.findResetToken(a, "h2")).?.created);
    try db.replaceResetToken("a@example.com", "h3", "2026-12-22 02:00:00");
    try std.testing.expect((try db.findResetToken(a, "h1")) == null);
    try db.deleteResetTokens("a@example.com");
    try std.testing.expect((try db.findResetToken(a, "h3")) == null);
    try std.testing.expectEqualStrings("b@example.com", (try db.findResetToken(a, "h2")).?.email);
}

test "register and confirm follow the rules of the statement" {
    var db = FakeDb.init(std.testing.allocator);
    defer db.deinit();
    const code: *const [32]u8 = &@as([32]u8, @splat('C'));
    const base: model.NewUser = .{ .name = "first", .email = "first@example.com", .apikey = "K1", .password = "x", .confirmation_code = code, .require_confirmation = true, .require_approval = true, .now = "2026-12-23 01:02:03" };
    const first = try db.register(base);
    try std.testing.expect(first.first and first.enabled and first.confirmed);
    var second_in = base;
    second_in.name = "second";
    second_in.email = "second@example.com";
    second_in.apikey = "K2";
    const second = try db.register(second_in);
    try std.testing.expect(!second.first and !second.enabled and !second.confirmed);
    try std.testing.expect(try db.codeTaken(code));
    try std.testing.expectError(error.DuplicateName, db.register(second_in));
    try std.testing.expect(!try db.confirmUser(second.id, &@as([32]u8, @splat('D')), "2026-12-23 02:00:00"));
    try std.testing.expect(try db.confirmUser(second.id, code, "2026-12-23 02:00:00"));
    try std.testing.expect(!try db.confirmUser(second.id, code, "2026-12-23 02:00:00"));
    try std.testing.expect(!try db.codeTaken(code));
}

test "requests: the fake follows the SQL's conditions" {
    var db = FakeDb.init(std.testing.allocator);
    defer db.deinit();
    try db.addLogin(.{ .id = 1, .name = "owner", .email = "o@example.com", .apikey = "K1", .password = "x", .admin = true });
    try db.addLogin(.{ .id = 20, .name = "wait", .email = "w@example.com", .apikey = "K20", .password = "x", .enabled = false });
    try db.addLogin(.{ .id = 21, .name = "unconfirmed", .email = "u@example.com", .apikey = "K21", .password = "x", .enabled = false, .confirmed = false });
    try db.addLogin(.{ .id = 24, .name = "adminwait", .email = "a@example.com", .apikey = "K24", .password = "x", .admin = true, .enabled = false });
    try db.addLogin(.{ .id = 25, .name = "admin2", .email = "a2@example.com", .apikey = "K25", .password = "x", .admin = true });
    try std.testing.expectEqual(@as(u64, 2), try db.countRequests(true));
    try std.testing.expectEqual(@as(u64, 3), try db.countRequests(false));
    try std.testing.expect(!try db.acceptUser(25, 24, true, ""));
    try std.testing.expect(!try db.acceptUser(25, 21, true, ""));
    try std.testing.expect(try db.acceptUser(25, 20, true, ""));
    try std.testing.expect(!try db.acceptUser(25, 20, true, ""));
    try std.testing.expect(!try db.rejectUser(25, 24, true));
    try std.testing.expect(!try db.rejectUser(25, 20, true)); // approved now
    try std.testing.expect(try db.rejectUser(1, 24, true));
    try std.testing.expect(db.loginRow(24) == null);
}
