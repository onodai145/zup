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
    /// Emulates a case-insensitive PAD SPACE collation for findDownloadTarget.
    loose_name_match: bool = false,
    /// When set, the next findUserByEmail / findUserById fails with this error.
    fail_find_login_once: ?anyerror = null,
    /// Runs while `findUserByEmail` is under way, so a test can send another request before this
    /// one has its answer.
    during_find_login: ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } = null,
    /// When set, the next updatePassword fails with this error.
    fail_update_password_once: ?anyerror = null,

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
        /// `password` was allocated by updatePassword and is freed by deinit.
        owns_password: bool = false,
    };
    pub const Row = struct {
        id: u64,
        user_id: u64,
        name: []const u8,
        hash: []const u8,
        size: u64,
        original_name: []const u8,
        original_hash: []const u8,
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
        for (self.logins.items) |r| if (r.owns_password) self.gpa.free(r.password);
        self.logins.deinit(self.gpa);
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

    fn loginUser(arena: std.mem.Allocator, r: LoginRow) !model.LoginUser {
        return .{
            .id = r.id,
            .name = try arena.dupe(u8, r.name),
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
