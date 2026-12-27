//! MySQL access through libmariadb (MariaDB Connector/C) prepared statements.
//! Implements the duck-typed DB interface used by upload.zig / download.zig
//! (see fake_db.zig for the reference semantics).
const std = @import("std");
const Io = std.Io;
const model = @import("../model.zig");

/// MariaDB Connector/C, translated by build.zig (src/db/c.h).
pub const c = @import("c");

pub const Options = struct {
    host: []const u8,
    port: u16,
    database: []const u8,
    username: []const u8,
    password: []const u8,
    /// Number of pooled connections (one per concurrently running request).
    pool_size: usize = 8,
    /// Seconds to wait for the TCP connect and handshake.
    connect_timeout_s: c_uint = default_connect_timeout_s,
    /// Seconds to wait for a read or write on an open connection (a silent
    /// server then surfaces as ConnectionLost instead of hanging the pool).
    io_timeout_s: c_uint = default_io_timeout_s,
};

pub const default_connect_timeout_s: c_uint = 5;
pub const default_io_timeout_s: c_uint = 30;

pub const Error = error{
    ConnectFailed,
    QueryFailed,
    /// The server closed the connection (CR_SERVER_GONE_ERROR / CR_SERVER_LOST).
    ConnectionLost,
    /// The connection was lost before the statement was sent, so it did not run. Only inside `Db`:
    /// `run` reports it as `ConnectionLost`.
    NotSent,
    DuplicateName,
    /// A reset found its token gone: another post took it first, or it never was this address's.
    TokenGone,
    OutOfMemory,
};

const log = std.log.scoped(.mysql);

/// The success type of an operation `fn (...) Error!T`.
fn Payload(comptime op: anytype) type {
    const ret = @typeInfo(@TypeOf(op)).@"fn".return_type.?;
    return @typeInfo(ret).error_union.payload;
}

pub const Db = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    io: Io,
    mutex: Io.Mutex = .init,
    slots: []Slot,
    /// Counts slots that are not leased, so acquire() blocks when all are busy.
    available: Io.Semaphore,

    const Slot = struct {
        /// null: not connected yet, or dropped after an error.
        conn: ?*c.MYSQL = null,
        in_use: bool = false,
    };

    pub fn init(gpa: std.mem.Allocator, io: Io, opts: Options) !Db {
        if (c.mysql_library_init(0, null, null) != 0) return error.ConnectFailed;
        const slots = try gpa.alloc(Slot, opts.pool_size);
        errdefer gpa.free(slots);
        @memset(slots, .{});
        var db: Db = .{ .gpa = gpa, .opts = opts, .io = io, .slots = slots, .available = .{ .permits = opts.pool_size } };
        // Fail fast on bad credentials: open the first connection now.
        db.slots[0].conn = try db.connect();
        return db;
    }

    pub fn deinit(self: *Db) void {
        for (self.slots) |s| if (s.conn) |conn| c.mysql_close(conn);
        self.gpa.free(self.slots);
        c.mysql_library_end();
    }

    fn connect(self: *Db) Error!*c.MYSQL {
        const conn = c.mysql_init(null) orelse return error.ConnectFailed;
        errdefer c.mysql_close(conn);
        _ = c.mysql_options(conn, c.MYSQL_SET_CHARSET_NAME, @as([*:0]const u8, "utf8mb4"));
        var connect_timeout = self.opts.connect_timeout_s;
        var io_timeout = self.opts.io_timeout_s;
        _ = c.mysql_options(conn, c.MYSQL_OPT_CONNECT_TIMEOUT, &connect_timeout);
        _ = c.mysql_options(conn, c.MYSQL_OPT_READ_TIMEOUT, &io_timeout);
        _ = c.mysql_options(conn, c.MYSQL_OPT_WRITE_TIMEOUT, &io_timeout);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const host = a.dupeSentinel(u8, self.opts.host, 0) catch return error.OutOfMemory;
        const user = a.dupeSentinel(u8, self.opts.username, 0) catch return error.OutOfMemory;
        const pass = a.dupeSentinel(u8, self.opts.password, 0) catch return error.OutOfMemory;
        const name = a.dupeSentinel(u8, self.opts.database, 0) catch return error.OutOfMemory;
        if (c.mysql_real_connect(conn, host.ptr, user.ptr, pass.ptr, name.ptr, self.opts.port, null, 0) == null) {
            log.warn("connect failed: {s}", .{c.mysql_error(conn)});
            return error.ConnectFailed;
        }
        return conn;
    }

    const Lease = struct { index: usize, conn: *c.MYSQL };

    /// Leases a slot. With `fresh`, a pooled connection is never reused: the
    /// retry after ConnectionLost must not land on another stale connection.
    fn acquire(self: *Db, fresh: bool) Error!Lease {
        self.available.waitUncancelable(self.io);
        errdefer self.available.post(self.io);

        self.mutex.lockUncancelable(self.io);
        var take: ?usize = null;
        for (self.slots, 0..) |s, i| {
            if (s.in_use) continue;
            if (s.conn != null and !fresh) {
                take = i;
                break;
            }
            if (take == null or (s.conn == null and self.slots[take.?].conn != null)) take = i; // prefer a free, unconnected slot
        }
        const index = take.?; // the semaphore guarantees a free slot
        self.slots[index].in_use = true;
        const stale = if (fresh) self.slots[index].conn else null;
        const existing = if (fresh) null else self.slots[index].conn;
        if (fresh) self.slots[index].conn = null;
        self.mutex.unlock(self.io);
        if (stale) |conn| c.mysql_close(conn);

        const conn = existing orelse self.connect() catch |err| {
            self.mutex.lockUncancelable(self.io);
            self.slots[index].in_use = false;
            self.mutex.unlock(self.io);
            return err;
        };
        return .{ .index = index, .conn = conn };
    }

    /// Returns the connection to the pool, or closes it when `healthy` is false.
    fn release(self: *Db, lease: Lease, healthy: bool) void {
        if (!healthy) c.mysql_close(lease.conn);
        self.mutex.lockUncancelable(self.io);
        self.slots[lease.index] = .{ .conn = if (healthy) lease.conn else null, .in_use = false };
        self.mutex.unlock(self.io);
        self.available.post(self.io);
    }

    /// Test helper: runs one statement without parameters or results.
    pub fn execRaw(self: *Db, sql: []const u8) Error!void {
        return self.run(execRawOp, .{sql});
    }

    /// Runs `op(conn, args...)`; on a lost connection reconnects once and retries.
    fn run(self: *Db, comptime op: anytype, args: anytype) !Payload(op) {
        return (try self.runCounted(op, args)).value;
    }

    /// For a statement that says whether it changed a row. When the connection was lost while it ran,
    /// a retry that changes no row cannot tell "no row may" from "the first attempt did": `check`
    /// (1 when the row is as the statement would leave it, and the statement's own rule lets it) tells
    /// them apart, so that the change is recorded and followed up (spec 2026-12-27-zup-audit-precision,
    /// section 4).
    fn runChange(self: *Db, comptime op: anytype, args: anytype, comptime check: anytype, check_args: anytype) !bool {
        const r = try self.runCounted(op, args);
        if (r.value or !r.maybe_applied) return r.value;
        return try self.run(check, check_args) == 1;
    }

    /// `maybe_applied`: the answer is a retry's, and the first attempt had been sent.
    fn runCounted(self: *Db, comptime op: anytype, args: anytype) !struct { value: Payload(op), maybe_applied: bool } {
        var attempt: usize = 0;
        var maybe_applied = false;
        while (true) : (attempt += 1) {
            const lease = try self.acquire(attempt > 0);
            const result = @call(.auto, op, .{lease.conn} ++ args);
            if (result) |v| {
                self.release(lease, true);
                return .{ .value = v, .maybe_applied = maybe_applied };
            } else |err| {
                const lost = err == error.ConnectionLost or err == error.NotSent;
                self.release(lease, !lost);
                if (lost and attempt == 0) {
                    maybe_applied = err == error.ConnectionLost;
                    continue;
                }
                return if (err == error.NotSent) error.ConnectionLost else err;
            }
        }
    }

    // ---- DB interface ----------------------------------------------------------

    pub fn findUserByApiKey(self: *Db, arena: std.mem.Allocator, key: []const u8) !?model.User {
        _ = arena;
        return self.run(findUserByApiKeyOp, .{key});
    }
    pub fn findUserByEmail(self: *Db, arena: std.mem.Allocator, email: []const u8) !?model.LoginUser {
        return self.run(findLoginUserOp, .{ arena, LoginKey{ .email = email } });
    }
    pub fn findUserById(self: *Db, arena: std.mem.Allocator, id: u64) !?model.LoginUser {
        return self.run(findLoginUserOp, .{ arena, LoginKey{ .id = id } });
    }
    pub fn updatePassword(self: *Db, id: u64, hash: []const u8, now: []const u8) !void {
        return self.run(updatePasswordOp, .{ id, hash, now });
    }
    pub fn replaceResetToken(self: *Db, email: []const u8, token_hash: []const u8, now: []const u8) !void {
        return self.run(replaceResetTokenOp, .{ email, token_hash, now });
    }
    pub fn findResetToken(self: *Db, arena: std.mem.Allocator, token_hash: []const u8) !?model.ResetToken {
        return self.run(findResetTokenOp, .{ arena, token_hash });
    }
    pub fn deleteResetTokens(self: *Db, email: []const u8) !void {
        return self.run(deleteResetTokensOp, .{email});
    }
    pub fn resetPassword(self: *Db, id: u64, email: []const u8, token_hash: []const u8, hash: []const u8, remember_token: []const u8, now: []const u8) !void {
        return self.run(resetPasswordOp, .{ id, email, token_hash, hash, remember_token, now });
    }
    pub fn nameTaken(self: *Db, name: []const u8) !bool {
        return self.run(existsOp, .{ "SELECT 1 FROM users WHERE name = ? LIMIT 1", name });
    }
    pub fn emailTaken(self: *Db, email: []const u8) !bool {
        return self.run(existsOp, .{ "SELECT 1 FROM users WHERE email = ? LIMIT 1", email });
    }
    pub fn codeTaken(self: *Db, code: []const u8) !bool {
        return self.run(existsOp, .{ "SELECT 1 FROM users WHERE confirmation_code = ? LIMIT 1", code });
    }
    pub fn register(self: *Db, n: model.NewUser) !model.Registered {
        return self.run(registerOp, .{n});
    }
    pub fn findUserByCode(self: *Db, arena: std.mem.Allocator, code: []const u8) !?model.LoginUser {
        return self.run(findLoginUserOp, .{ arena, LoginKey{ .code = code } });
    }
    pub fn confirmUser(self: *Db, id: u64, code: []const u8, now: []const u8) !bool {
        return self.run(confirmUserOp, .{ id, code, now });
    }
    pub fn sumUserUploadSize(self: *Db, user_id: u64) !u64 {
        return self.run(sumUserUploadSizeOp, .{user_id});
    }
    pub fn findUploadByOriginalHash(self: *Db, arena: std.mem.Allocator, user_id: u64, original_hash: []const u8) !?model.Upload {
        return self.run(findUploadByOriginalHashOp, .{ arena, user_id, original_hash });
    }
    pub fn updateOriginalName(self: *Db, id: u64, original_name: []const u8, now: []const u8) !void {
        return self.run(updateOriginalNameOp, .{ id, original_name, now });
    }
    pub fn insertUpload(self: *Db, n: model.NewUpload) !void {
        return self.run(insertUploadOp, .{n});
    }
    pub fn deleteUploadByName(self: *Db, name: []const u8) !void {
        return self.run(deleteUploadByNameOp, .{name});
    }
    pub fn findDownloadTarget(self: *Db, arena: std.mem.Allocator, name: []const u8) !?model.DownloadTarget {
        return self.run(findDownloadTargetOp, .{ arena, name });
    }
    pub fn incrementViews(self: *Db, upload_id: u64) !void {
        return self.run(incrementViewsOp, .{upload_id});
    }
    pub fn userUploadStats(self: *Db, user_id: u64) !model.UploadStats {
        return self.run(userUploadStatsOp, .{user_id});
    }
    pub fn listUploads(self: *Db, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter, limit: u64, offset: u64) ![]const model.UploadRow {
        return self.run(listUploadsOp, .{ arena, user_id, filter, limit, offset });
    }
    pub fn countUploads(self: *Db, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter) !u64 {
        return self.run(countUploadsOp, .{ arena, user_id, filter });
    }
    pub fn findUploadByName(self: *Db, arena: std.mem.Allocator, user_id: u64, name: []const u8) !?model.Upload {
        return self.run(findUploadByNameOp, .{ arena, user_id, name });
    }
    pub fn findUploadById(self: *Db, arena: std.mem.Allocator, user_id: u64, id: u64) !?model.Upload {
        return self.run(findUploadByIdOp, .{ arena, user_id, id });
    }
    pub fn deleteUpload(self: *Db, id: u64, user_id: u64) !bool {
        return self.runChange(deleteUploadOp, .{ id, user_id }, countByUser, .{ upload_gone, id });
    }
    pub fn maxUploadId(self: *Db, user_id: u64) !u64 {
        return self.run(maxUploadIdOp, .{user_id});
    }
    pub fn listUploadsBetween(self: *Db, arena: std.mem.Allocator, user_id: u64, after_id: u64, max_id: u64, limit: u64) ![]const model.Upload {
        return self.run(listUploadsBetweenOp, .{ arena, user_id, after_id, max_id, limit });
    }
    pub fn findPreferences(self: *Db, arena: std.mem.Allocator, user_id: u64) !?model.Preferences {
        return self.run(findPreferencesOp, .{ arena, user_id });
    }
    pub fn savePreferences(self: *Db, user_id: u64, timezone: []const u8, pagination_items: i64, now: []const u8) !void {
        return self.run(savePreferencesOp, .{ user_id, timezone, pagination_items, now });
    }
    pub fn updateApiKey(self: *Db, id: u64, key: []const u8, now: []const u8) !void {
        return self.run(updateApiKeyOp, .{ id, key, now });
    }
    pub fn countAccounts(self: *Db, f: model.AccountFilter) !u64 {
        return self.run(countAccountsOp, .{f});
    }
    pub fn listAccounts(self: *Db, arena: std.mem.Allocator, f: model.AccountFilter, limit: u64, offset: u64) ![]const model.Account {
        return self.run(listAccountsOp, .{ arena, f, limit, offset });
    }
    pub fn findAccount(self: *Db, arena: std.mem.Allocator, id: u64) !?model.Account {
        return self.run(findAccountOp, .{ arena, id });
    }
    pub fn setBanned(self: *Db, actor_id: u64, target_id: u64, banned: bool, now: []const u8) !bool {
        return self.runChange(setBannedOp, .{ actor_id, target_id, banned, now }, countByActor, .{ if (banned) user_banned else user_not_banned, target_id, actor_id });
    }
    pub fn deleteUser(self: *Db, actor_id: u64, target_id: u64) !bool {
        return self.runChange(deleteUserOp, .{ actor_id, target_id }, countByUser, .{ user_gone, target_id });
    }
    pub fn adminDeleteUpload(self: *Db, actor_id: u64, target_id: u64, upload_id: u64) !bool {
        return self.runChange(adminDeleteUploadOp, .{ actor_id, target_id, upload_id }, countByUser, .{ upload_gone, upload_id });
    }
    pub fn countRequests(self: *Db, require_confirmed: bool) !u64 {
        return self.run(countRequestsOp, .{require_confirmed});
    }
    pub fn listRequests(self: *Db, arena: std.mem.Allocator, require_confirmed: bool, limit: u64, offset: u64) ![]const model.Account {
        return self.run(listRequestsOp, .{ arena, require_confirmed, limit, offset });
    }
    pub fn acceptUser(self: *Db, actor_id: u64, target_id: u64, require_confirmed: bool, now: []const u8) !bool {
        return self.runChange(acceptUserOp, .{ actor_id, target_id, require_confirmed, now }, countByActor, .{ user_accepted, target_id, actor_id });
    }
    pub fn rejectUser(self: *Db, actor_id: u64, target_id: u64, require_confirmed: bool) !bool {
        return self.runChange(rejectUserOp, .{ actor_id, target_id, require_confirmed }, countByUser, .{ user_gone, target_id });
    }
};

// ---- prepared statement helpers -------------------------------------------------

const Stmt = struct {
    s: *c.MYSQL_STMT,
    conn: *c.MYSQL,

    fn open(conn: *c.MYSQL, sql: []const u8) Error!Stmt {
        const s = c.mysql_stmt_init(conn) orelse return error.QueryFailed;
        if (c.mysql_stmt_prepare(s, sql.ptr, sql.len) != 0) {
            const err = classify(c.mysql_stmt_errno(s));
            log.warn("prepare failed: {s}", .{c.mysql_stmt_error(s)});
            _ = c.mysql_stmt_close(s);
            return if (err == error.ConnectionLost) error.NotSent else err;
        }
        return .{ .s = s, .conn = conn };
    }

    fn close(self: Stmt) void {
        _ = c.mysql_stmt_close(self.s);
    }

    fn fail(self: Stmt) Error {
        const errno = c.mysql_stmt_errno(self.s);
        if (errno != c.ER_DUP_ENTRY) log.warn("statement failed ({d}): {s}", .{ errno, c.mysql_stmt_error(self.s) });
        return classify(errno);
    }

    fn execute(self: Stmt, params: []c.MYSQL_BIND) Error!void {
        if (params.len > 0 and c.mysql_stmt_bind_param(self.s, params.ptr) != 0) return self.fail();
        if (c.mysql_stmt_execute(self.s) != 0) return self.fail();
    }

    fn bindResult(self: Stmt, results: []c.MYSQL_BIND) Error!void {
        if (c.mysql_stmt_bind_result(self.s, results.ptr) != 0) return self.fail();
        if (c.mysql_stmt_store_result(self.s) != 0) return self.fail();
    }

    /// true when a row was fetched into the bound result buffers.
    fn fetch(self: Stmt) Error!bool {
        const rc = c.mysql_stmt_fetch(self.s);
        if (rc == 0) return true;
        if (rc == c.MYSQL_NO_DATA) return false;
        if (rc == c.MYSQL_DATA_TRUNCATED) return error.QueryFailed;
        return self.fail();
    }

    fn affected(self: Stmt) u64 {
        return c.mysql_stmt_affected_rows(self.s);
    }
    fn insertId(self: Stmt) u64 {
        return c.mysql_stmt_insert_id(self.s);
    }
};

fn classify(errno: c_uint) Error {
    return switch (errno) {
        c.ER_DUP_ENTRY => error.DuplicateName,
        c.CR_SERVER_GONE_ERROR, c.CR_SERVER_LOST => error.ConnectionLost,
        else => error.QueryFailed,
    };
}

fn zeroBind() c.MYSQL_BIND {
    return std.mem.zeroes(c.MYSQL_BIND);
}

fn inStr(b: *c.MYSQL_BIND, s: []const u8, len: *c_ulong) void {
    len.* = s.len;
    b.* = zeroBind();
    b.buffer_type = c.MYSQL_TYPE_STRING;
    b.buffer = @ptrCast(@constCast(s.ptr));
    b.buffer_length = s.len;
    b.length = len;
}

fn inU64(b: *c.MYSQL_BIND, v: *u64) void {
    b.* = zeroBind();
    b.buffer_type = c.MYSQL_TYPE_LONGLONG;
    b.buffer = @ptrCast(v);
    b.is_unsigned = 1;
}

fn outU64(b: *c.MYSQL_BIND, v: *u64) void {
    inU64(b, v);
}

/// A signed BIGINT, in or out.
fn bindI64(b: *c.MYSQL_BIND, v: *i64) void {
    b.* = zeroBind();
    b.buffer_type = c.MYSQL_TYPE_LONGLONG;
    b.buffer = @ptrCast(v);
}

fn outBool(b: *c.MYSQL_BIND, v: *i8) void {
    b.* = zeroBind();
    b.buffer_type = c.MYSQL_TYPE_TINY;
    b.buffer = @ptrCast(v);
}

fn outStr(b: *c.MYSQL_BIND, buf: []u8, len: *c_ulong) void {
    b.* = zeroBind();
    b.buffer_type = c.MYSQL_TYPE_STRING;
    b.buffer = @ptrCast(buf.ptr);
    b.buffer_length = buf.len;
    b.length = len;
}

// ---- the operations (each runs on one leased connection) --------------------------

fn findUserByApiKeyOp(conn: *c.MYSQL, key: []const u8) Error!?model.User {
    const st = try Stmt.open(conn, "SELECT id, admin, enabled, banned, confirmed FROM users WHERE apikey = ? LIMIT 1");
    defer st.close();
    var key_len: c_ulong = undefined;
    var params: [1]c.MYSQL_BIND = undefined;
    inStr(&params[0], key, &key_len);
    try st.execute(&params);

    var id: u64 = 0;
    var admin: i8 = 0;
    var enabled: i8 = 0;
    var banned: i8 = 0;
    var confirmed: i8 = 0;
    var res: [5]c.MYSQL_BIND = undefined;
    outU64(&res[0], &id);
    outBool(&res[1], &admin);
    outBool(&res[2], &enabled);
    outBool(&res[3], &banned);
    outBool(&res[4], &confirmed);
    try st.bindResult(&res);
    if (!try st.fetch()) return null;
    return .{ .id = id, .admin = admin != 0, .enabled = enabled != 0, .banned = banned != 0, .confirmed = confirmed != 0 };
}

const LoginKey = union(enum) { email: []const u8, id: u64, code: []const u8 };

/// `users.name` / `email` / `password` are varchar(255): up to 1020 bytes, buffers of 1100 as for original_name.
fn findLoginUserOp(conn: *c.MYSQL, arena: std.mem.Allocator, key: LoginKey) Error!?model.LoginUser {
    const base = "SELECT id, name, email, apikey, password, admin, enabled, banned, confirmed FROM users WHERE ";
    const st = try Stmt.open(conn, switch (key) {
        .email => base ++ "email = ? LIMIT 1",
        .id => base ++ "id = ? LIMIT 1",
        .code => base ++ "confirmation_code = ? LIMIT 1",
    });
    defer st.close();
    var email_len: c_ulong = undefined;
    var id_in: u64 = 0;
    var params: [1]c.MYSQL_BIND = undefined;
    switch (key) {
        .email => |e| inStr(&params[0], e, &email_len),
        .code => |code| inStr(&params[0], code, &email_len),
        .id => |i| {
            id_in = i;
            inU64(&params[0], &id_in);
        },
    }
    try st.execute(&params);

    var id: u64 = 0;
    var name_buf: [1100]u8 = undefined;
    var name_len: c_ulong = 0;
    var email_buf: [1100]u8 = undefined;
    var email_out_len: c_ulong = 0;
    var key_buf: [300]u8 = undefined;
    var key_len: c_ulong = 0;
    var pw_buf: [1100]u8 = undefined;
    var pw_len: c_ulong = 0;
    var admin: i8 = 0;
    var enabled: i8 = 0;
    var banned: i8 = 0;
    var confirmed: i8 = 0;
    var res: [9]c.MYSQL_BIND = undefined;
    outU64(&res[0], &id);
    outStr(&res[1], &name_buf, &name_len);
    outStr(&res[2], &email_buf, &email_out_len);
    outStr(&res[3], &key_buf, &key_len);
    outStr(&res[4], &pw_buf, &pw_len);
    outBool(&res[5], &admin);
    outBool(&res[6], &enabled);
    outBool(&res[7], &banned);
    outBool(&res[8], &confirmed);
    try st.bindResult(&res);
    if (!try st.fetch()) return null;
    return .{
        .id = id,
        .name = arena.dupe(u8, name_buf[0..name_len]) catch return error.OutOfMemory,
        .email = arena.dupe(u8, email_buf[0..email_out_len]) catch return error.OutOfMemory,
        .apikey = arena.dupe(u8, key_buf[0..key_len]) catch return error.OutOfMemory,
        .password = arena.dupe(u8, pw_buf[0..pw_len]) catch return error.OutOfMemory,
        .admin = admin != 0,
        .enabled = enabled != 0,
        .banned = banned != 0,
        .confirmed = confirmed != 0,
    };
}

fn updatePasswordOp(conn: *c.MYSQL, id_in: u64, hash: []const u8, now: []const u8) Error!void {
    const st = try Stmt.open(conn, "UPDATE users SET password = ?, updated_at = ? WHERE id = ?");
    defer st.close();
    var id = id_in;
    var l1: c_ulong = undefined;
    var l2: c_ulong = undefined;
    var params: [3]c.MYSQL_BIND = undefined;
    inStr(&params[0], hash, &l1);
    inStr(&params[1], now, &l2);
    inU64(&params[2], &id);
    try st.execute(&params);
}

/// One token per address: the old rows go first. Run again after a lost connection, it ends the same.
fn replaceResetTokenOp(conn: *c.MYSQL, email: []const u8, token_hash: []const u8, now: []const u8) Error!void {
    try deleteResetTokensOp(conn, email);
    const st = try Stmt.open(conn, "INSERT INTO password_resets (email, token, created_at) VALUES (?, ?, ?)");
    defer st.close();
    var l1: c_ulong = undefined;
    var l2: c_ulong = undefined;
    var l3: c_ulong = undefined;
    var params: [3]c.MYSQL_BIND = undefined;
    inStr(&params[0], email, &l1);
    inStr(&params[1], token_hash, &l2);
    inStr(&params[2], now, &l3);
    try st.execute(&params);
}

/// `created_at` is read as in `listUploadsOp`: through the session time zone that wrote it.
fn findResetTokenOp(conn: *c.MYSQL, arena: std.mem.Allocator, token_hash: []const u8) Error!?model.ResetToken {
    const st = try Stmt.open(conn, "SELECT email, COALESCE(TIMESTAMPDIFF(SECOND, '1970-01-01 00:00:00', created_at), -1) " ++
        "FROM password_resets WHERE token = ? LIMIT 1");
    defer st.close();
    var hash_len: c_ulong = undefined;
    var params: [1]c.MYSQL_BIND = undefined;
    inStr(&params[0], token_hash, &hash_len);
    try st.execute(&params);

    var email_buf: [1100]u8 = undefined;
    var email_len: c_ulong = 0;
    var created: i64 = 0;
    var res: [2]c.MYSQL_BIND = undefined;
    outStr(&res[0], &email_buf, &email_len);
    bindI64(&res[1], &created);
    try st.bindResult(&res);
    if (!try st.fetch()) return null;
    return .{
        .email = arena.dupe(u8, email_buf[0..email_len]) catch return error.OutOfMemory,
        .created = created,
    };
}

fn deleteResetTokensOp(conn: *c.MYSQL, email: []const u8) Error!void {
    const st = try Stmt.open(conn, "DELETE FROM password_resets WHERE email = ?");
    defer st.close();
    var l1: c_ulong = undefined;
    var params: [1]c.MYSQL_BIND = undefined;
    inStr(&params[0], email, &l1);
    try st.execute(&params);
}

/// A reset, in one transaction: the token of `email` taken (one post at a time gets it, and
/// `TokenGone` is the other), the rest of that address's tokens with it, and the password. A new
/// `remember_token` with the password ends the PHP application's "Remember Me" cookies, as that
/// application's own reset does. Whatever fails leaves all of it as it was.
fn resetPasswordOp(conn: *c.MYSQL, id_in: u64, email: []const u8, token_hash: []const u8, hash: []const u8, remember_token: []const u8, now: []const u8) Error!void {
    try execRawOp(conn, "START TRANSACTION");
    errdefer _ = c.mysql_real_query(conn, "ROLLBACK", 8);
    {
        const st = try Stmt.open(conn, "DELETE FROM password_resets WHERE token = ? AND email = ?");
        defer st.close();
        var l1: c_ulong = undefined;
        var l2: c_ulong = undefined;
        var params: [2]c.MYSQL_BIND = undefined;
        inStr(&params[0], token_hash, &l1);
        inStr(&params[1], email, &l2);
        try st.execute(&params);
        if (st.affected() == 0) return error.TokenGone;
    }
    try deleteResetTokensOp(conn, email);
    {
        const st = try Stmt.open(conn, "UPDATE users SET password = ?, remember_token = ?, updated_at = ? WHERE id = ?");
        defer st.close();
        var id = id_in;
        var l1: c_ulong = undefined;
        var l2: c_ulong = undefined;
        var l3: c_ulong = undefined;
        var params: [4]c.MYSQL_BIND = undefined;
        inStr(&params[0], hash, &l1);
        inStr(&params[1], remember_token, &l2);
        inStr(&params[2], now, &l3);
        inU64(&params[3], &id);
        try st.execute(&params);
    }
    try execRawOp(conn, "COMMIT");
}

/// Does a row match? `sql` takes one text parameter.
fn existsOp(conn: *c.MYSQL, sql: []const u8, value: []const u8) Error!bool {
    const st = try Stmt.open(conn, sql);
    defer st.close();
    var l: c_ulong = undefined;
    var params: [1]c.MYSQL_BIND = undefined;
    inStr(&params[0], value, &l);
    try st.execute(&params);
    var one: i64 = 0;
    var res: [1]c.MYSQL_BIND = undefined;
    bindI64(&res[0], &one);
    try st.bindResult(&res);
    return try st.fetch();
}

/// The account and its preferences row, in one transaction (2d spec, section 6.2). Whether this is
/// the first account is decided inside the INSERT, from the table itself: the first is an admin,
/// confirmed and enabled, and keeps no confirmation code. `DuplicateName`: the name, the address
/// or the key exists (the caller finds out which). Whatever fails leaves nothing.
fn registerOp(conn: *c.MYSQL, n: model.NewUser) Error!model.Registered {
    // The first-user rule rests on the locks the SELECT side of the INSERT takes (a gap lock on an empty
    // table, so that two posts at once deadlock and one is rolled back). That is REPEATABLE READ's doing:
    // under READ COMMITTED the SELECT takes none, and both posts would become admins. So the level is set
    // here, for this transaction only, whatever the server's default is.
    // The first account takes the number 1 by name: InnoDB does not give a number back when a transaction
    // rolls back, and the rules of 2c and 2d ("number 1" is the owner) must not point at nobody.
    try execRawOp(conn, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ");
    try execRawOp(conn, "START TRANSACTION");
    errdefer _ = c.mysql_real_query(conn, "ROLLBACK", 8);
    var id: u64 = 0;
    {
        const st = try Stmt.open(conn, "INSERT INTO users (id, name, email, apikey, password, admin, enabled, confirmed, confirmation_code, created_at, updated_at) " ++
            "SELECT IF(f.is_first, 1, NULL), ?, ?, ?, ?, f.is_first, f.is_first OR ? = 0, f.is_first OR ? = 0, IF(f.is_first OR ? = 0, NULL, ?), ?, ? " ++
            "FROM (SELECT NOT EXISTS (SELECT 1 FROM users) AS is_first) AS f");
        defer st.close();
        var approval: u64 = @intFromBool(n.require_approval);
        var confirmation: u64 = @intFromBool(n.require_confirmation);
        var confirmation_again: u64 = confirmation;
        var lens: [7]c_ulong = undefined;
        var params: [10]c.MYSQL_BIND = undefined;
        inStr(&params[0], n.name, &lens[0]);
        inStr(&params[1], n.email, &lens[1]);
        inStr(&params[2], n.apikey, &lens[2]);
        inStr(&params[3], n.password, &lens[3]);
        inU64(&params[4], &approval);
        inU64(&params[5], &confirmation);
        inU64(&params[6], &confirmation_again);
        inStr(&params[7], n.confirmation_code, &lens[4]);
        inStr(&params[8], n.now, &lens[5]);
        inStr(&params[9], n.now, &lens[6]);
        try st.execute(&params);
        id = st.insertId();
    }
    {
        const st = try Stmt.open(conn, "INSERT INTO preferences (user_id, created_at, updated_at) VALUES (?, ?, ?)");
        defer st.close();
        var l1: c_ulong = undefined;
        var l2: c_ulong = undefined;
        var params: [3]c.MYSQL_BIND = undefined;
        inU64(&params[0], &id);
        inStr(&params[1], n.now, &l1);
        inStr(&params[2], n.now, &l2);
        try st.execute(&params);
    }
    var admin: i8 = 0;
    var enabled: i8 = 0;
    var confirmed: i8 = 0;
    {
        const st = try Stmt.open(conn, "SELECT admin, enabled, confirmed FROM users WHERE id = ?");
        defer st.close();
        var params: [1]c.MYSQL_BIND = undefined;
        inU64(&params[0], &id);
        try st.execute(&params);
        var res: [3]c.MYSQL_BIND = undefined;
        outBool(&res[0], &admin);
        outBool(&res[1], &enabled);
        outBool(&res[2], &confirmed);
        try st.bindResult(&res);
        if (!try st.fetch()) return error.QueryFailed;
    }
    try execRawOp(conn, "COMMIT");
    return .{ .id = id, .first = admin != 0, .enabled = enabled != 0, .confirmed = confirmed != 0 };
}

/// The address is confirmed, and the code is spent: only the row that holds this code changes,
/// so the second press finds nothing.
fn confirmUserOp(conn: *c.MYSQL, id_in: u64, code: []const u8, now: []const u8) Error!bool {
    const st = try Stmt.open(conn, "UPDATE users SET confirmed = 1, confirmation_code = NULL, updated_at = ? " ++
        "WHERE id = ? AND confirmation_code = ?");
    defer st.close();
    var id = id_in;
    var l1: c_ulong = undefined;
    var l2: c_ulong = undefined;
    var params: [3]c.MYSQL_BIND = undefined;
    inStr(&params[0], now, &l1);
    inU64(&params[1], &id);
    inStr(&params[2], code, &l2);
    try st.execute(&params);
    return st.affected() > 0;
}

fn sumUserUploadSizeOp(conn: *c.MYSQL, user_id_in: u64) Error!u64 {
    const st = try Stmt.open(conn, "SELECT CAST(COALESCE(SUM(size), 0) AS UNSIGNED) FROM uploads WHERE user_id = ?");
    defer st.close();
    var user_id = user_id_in;
    var params: [1]c.MYSQL_BIND = undefined;
    inU64(&params[0], &user_id);
    try st.execute(&params);
    var total: u64 = 0;
    var res: [1]c.MYSQL_BIND = undefined;
    outU64(&res[0], &total);
    try st.bindResult(&res);
    _ = try st.fetch();
    return total;
}

fn findUploadByOriginalHashOp(conn: *c.MYSQL, arena: std.mem.Allocator, user_id_in: u64, original_hash: []const u8) Error!?model.Upload {
    const st = try Stmt.open(conn, "SELECT id, name, original_name FROM uploads WHERE user_id = ? AND original_hash = ? ORDER BY id DESC LIMIT 1");
    defer st.close();
    var user_id = user_id_in;
    var hash_len: c_ulong = undefined;
    var params: [2]c.MYSQL_BIND = undefined;
    inU64(&params[0], &user_id);
    inStr(&params[1], original_hash, &hash_len);
    try st.execute(&params);

    var id: u64 = 0;
    var name_buf: [128]u8 = undefined; // varchar(32) holds up to 96 (utf8mb3) / 128 (utf8mb4) bytes in legacy rows
    var name_len: c_ulong = 0;
    var oname_buf: [1100]u8 = undefined; // 255 characters, up to 4 bytes each
    var oname_len: c_ulong = 0;
    var res: [3]c.MYSQL_BIND = undefined;
    outU64(&res[0], &id);
    outStr(&res[1], &name_buf, &name_len);
    outStr(&res[2], &oname_buf, &oname_len);
    try st.bindResult(&res);
    if (!try st.fetch()) return null;
    return .{
        .id = id,
        .user_id = user_id_in,
        .name = arena.dupe(u8, name_buf[0..name_len]) catch return error.OutOfMemory,
        .original_name = arena.dupe(u8, oname_buf[0..oname_len]) catch return error.OutOfMemory,
    };
}

fn updateOriginalNameOp(conn: *c.MYSQL, id_in: u64, original_name: []const u8, now: []const u8) Error!void {
    const st = try Stmt.open(conn, "UPDATE uploads SET original_name = ?, updated_at = ? WHERE id = ?");
    defer st.close();
    var id = id_in;
    var l1: c_ulong = undefined;
    var l2: c_ulong = undefined;
    var params: [3]c.MYSQL_BIND = undefined;
    inStr(&params[0], original_name, &l1);
    inStr(&params[1], now, &l2);
    inU64(&params[2], &id);
    try st.execute(&params);
}

fn insertUploadOp(conn: *c.MYSQL, n: model.NewUpload) Error!void {
    const st = try Stmt.open(conn, "INSERT INTO uploads (user_id, hash, name, size, original_name, original_hash, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)");
    defer st.close();
    var user_id = n.user_id;
    var size = n.size;
    var l: [6]c_ulong = undefined;
    var params: [8]c.MYSQL_BIND = undefined;
    inU64(&params[0], &user_id);
    inStr(&params[1], n.hash, &l[0]);
    inStr(&params[2], n.name, &l[1]);
    inU64(&params[3], &size);
    inStr(&params[4], n.original_name, &l[2]);
    inStr(&params[5], n.original_hash, &l[3]);
    inStr(&params[6], n.now, &l[4]);
    inStr(&params[7], n.now, &l[5]);
    try st.execute(&params);
}

fn deleteUploadByNameOp(conn: *c.MYSQL, name: []const u8) Error!void {
    const st = try Stmt.open(conn, "DELETE FROM uploads WHERE name = ?");
    defer st.close();
    var l: c_ulong = undefined;
    var params: [1]c.MYSQL_BIND = undefined;
    inStr(&params[0], name, &l);
    try st.execute(&params);
}

fn findDownloadTargetOp(conn: *c.MYSQL, arena: std.mem.Allocator, name: []const u8) Error!?model.DownloadTarget {
    const st = try Stmt.open(conn, "SELECT u.id, u.user_id, u.name, u.original_name, o.banned FROM uploads u JOIN users o ON o.id = u.user_id WHERE u.name = ? LIMIT 1");
    defer st.close();
    var l: c_ulong = undefined;
    var params: [1]c.MYSQL_BIND = undefined;
    inStr(&params[0], name, &l);
    try st.execute(&params);

    var id: u64 = 0;
    var user_id: u64 = 0;
    var name_buf: [128]u8 = undefined; // varchar(32) holds up to 96 (utf8mb3) / 128 (utf8mb4) bytes in legacy rows
    var name_len: c_ulong = 0;
    var oname_buf: [1100]u8 = undefined;
    var oname_len: c_ulong = 0;
    var banned: i8 = 0;
    var res: [5]c.MYSQL_BIND = undefined;
    outU64(&res[0], &id);
    outU64(&res[1], &user_id);
    outStr(&res[2], &name_buf, &name_len);
    outStr(&res[3], &oname_buf, &oname_len);
    outBool(&res[4], &banned);
    try st.bindResult(&res);
    if (!try st.fetch()) return null;
    return .{
        .upload_id = id,
        .user_id = user_id,
        .name = arena.dupe(u8, name_buf[0..name_len]) catch return error.OutOfMemory,
        .original_name = arena.dupe(u8, oname_buf[0..oname_len]) catch return error.OutOfMemory,
        .user_banned = banned != 0,
    };
}

fn incrementViewsOp(conn: *c.MYSQL, upload_id: u64) Error!void {
    const st = try Stmt.open(conn, "UPDATE uploads SET views = views + 1 WHERE id = ?");
    defer st.close();
    var id = upload_id;
    var params: [1]c.MYSQL_BIND = undefined;
    inU64(&params[0], &id);
    try st.execute(&params);
}

fn userUploadStatsOp(conn: *c.MYSQL, user_id_in: u64) Error!model.UploadStats {
    const st = try Stmt.open(conn, "SELECT COUNT(*), CAST(COALESCE(SUM(size), 0) AS UNSIGNED) FROM uploads WHERE user_id = ?");
    defer st.close();
    var user_id = user_id_in;
    var params: [1]c.MYSQL_BIND = undefined;
    inU64(&params[0], &user_id);
    try st.execute(&params);
    var out: model.UploadStats = .{ .count = 0, .bytes = 0 };
    var res: [2]c.MYSQL_BIND = undefined;
    outU64(&res[0], &out.count);
    outU64(&res[1], &out.bytes);
    try st.bindResult(&res);
    _ = try st.fetch();
    return out;
}

/// The rows of a user's list. A condition the filter does not have is turned off by its value, so the statement is
/// the same text every time. The names are compared without case, width or kana type (upload search spec 2.1).
const upload_where =
    "FROM uploads WHERE user_id = ? " ++
    "AND (? = 0 OR CONVERT(original_name USING utf8mb4) COLLATE utf8mb4_unicode_ci LIKE ? ESCAPE '!' " ++
    "OR CONVERT(name USING utf8mb4) COLLATE utf8mb4_unicode_ci LIKE ? ESCAPE '!') " ++
    "AND (? = 0 OR CONVERT(name USING utf8mb4) COLLATE utf8mb4_unicode_ci LIKE ? ESCAPE '!') " ++
    "AND size >= ? AND size <= ? " ++
    "AND (? = 0 OR TIMESTAMPDIFF(SECOND, '1970-01-01 00:00:00', created_at) >= ?) " ++
    "AND (? = 0 OR TIMESTAMPDIFF(SECOND, '1970-01-01 00:00:00', created_at) < ?) ";

/// The parameters of `upload_where`. The value must not move between `bind` and the execution: the binds point
/// into it.
const UploadParams = struct {
    user_id: u64,
    has_term: u64,
    term: []const u8,
    term_len: c_ulong = 0,
    has_ext: u64,
    ext: []const u8,
    ext_len: c_ulong = 0,
    min_size: u64,
    max_size: u64,
    has_from: u64,
    from: i64,
    has_until: u64,
    until: i64,

    const count = 12;

    fn init(arena: std.mem.Allocator, user_id: u64, f: model.UploadFilter) Error!UploadParams {
        return .{
            .user_id = user_id,
            .has_term = @intFromBool(f.term != null),
            .term = if (f.term) |t| try likePattern(arena, "%", t, "%") else "",
            .has_ext = @intFromBool(f.ext != null),
            .ext = if (f.ext) |e| try likePattern(arena, "%.", e, "") else "",
            .min_size = f.min_size orelse 0,
            .max_size = f.max_size orelse std.math.maxInt(u64),
            .has_from = @intFromBool(f.from != null),
            .from = f.from orelse 0,
            .has_until = @intFromBool(f.until != null),
            .until = f.until orelse 0,
        };
    }

    fn bind(self: *UploadParams, params: *[count]c.MYSQL_BIND) void {
        inU64(&params[0], &self.user_id);
        inU64(&params[1], &self.has_term);
        inStr(&params[2], self.term, &self.term_len);
        inStr(&params[3], self.term, &self.term_len);
        inU64(&params[4], &self.has_ext);
        inStr(&params[5], self.ext, &self.ext_len);
        inU64(&params[6], &self.min_size);
        inU64(&params[7], &self.max_size);
        inU64(&params[8], &self.has_from);
        bindI64(&params[9], &self.from);
        inU64(&params[10], &self.has_until);
        bindI64(&params[11], &self.until);
    }
};

/// `before`, `text` with what `LIKE ... ESCAPE '!'` reads as a pattern escaped, `after`. `!` and not the backslash:
/// what a backslash means depends on the server's sql_mode.
fn likePattern(arena: std.mem.Allocator, before: []const u8, text: []const u8, after: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(arena, before) catch return error.OutOfMemory;
    for (text) |ch| {
        if (ch == '!' or ch == '%' or ch == '_') out.append(arena, '!') catch return error.OutOfMemory;
        out.append(arena, ch) catch return error.OutOfMemory;
    }
    out.appendSlice(arena, after) catch return error.OutOfMemory;
    return out.items;
}

fn countUploadsOp(conn: *c.MYSQL, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter) Error!u64 {
    const st = try Stmt.open(conn, "SELECT COUNT(*) " ++ upload_where);
    defer st.close();
    var where = try UploadParams.init(arena, user_id, filter);
    var params: [UploadParams.count]c.MYSQL_BIND = undefined;
    where.bind(&params);
    try st.execute(&params);
    var n: u64 = 0;
    var res: [1]c.MYSQL_BIND = undefined;
    outU64(&res[0], &n);
    try st.bindResult(&res);
    _ = try st.fetch();
    return n;
}

/// `created_at` comes back as the seconds between 1970 and the stored wall time: the column holds
/// UTC, and reading it through the same session time zone that wrote it gives that value back.
fn listUploadsOp(conn: *c.MYSQL, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter, limit_in: u64, offset_in: u64) Error![]const model.UploadRow {
    const st = try Stmt.open(conn, "SELECT id, name, original_name, size, views, " ++
        "COALESCE(TIMESTAMPDIFF(SECOND, '1970-01-01 00:00:00', created_at), -1) " ++
        upload_where ++ "ORDER BY created_at DESC, id DESC LIMIT ? OFFSET ?");
    defer st.close();
    var where = try UploadParams.init(arena, user_id, filter);
    var limit = limit_in;
    var offset = offset_in;
    var params: [UploadParams.count + 2]c.MYSQL_BIND = undefined;
    where.bind(params[0..UploadParams.count]);
    inU64(&params[UploadParams.count], &limit);
    inU64(&params[UploadParams.count + 1], &offset);
    try st.execute(&params);

    var id: u64 = 0;
    var name_buf: [128]u8 = undefined;
    var name_len: c_ulong = 0;
    var oname_buf: [1100]u8 = undefined;
    var oname_len: c_ulong = 0;
    var size: u64 = 0;
    var views: u64 = 0;
    var created: i64 = 0;
    var res: [6]c.MYSQL_BIND = undefined;
    outU64(&res[0], &id);
    outStr(&res[1], &name_buf, &name_len);
    outStr(&res[2], &oname_buf, &oname_len);
    outU64(&res[3], &size);
    outU64(&res[4], &views);
    bindI64(&res[5], &created);
    try st.bindResult(&res);
    var list: std.ArrayList(model.UploadRow) = .empty;
    while (try st.fetch()) {
        list.append(arena, .{
            .id = id,
            .name = arena.dupe(u8, name_buf[0..name_len]) catch return error.OutOfMemory,
            .original_name = arena.dupe(u8, oname_buf[0..oname_len]) catch return error.OutOfMemory,
            .size = size,
            .views = views,
            .created = if (created < 0) null else created,
        }) catch return error.OutOfMemory;
    }
    return list.items;
}

/// Rows of `SELECT id, name, original_name`.
fn fetchUploads(st: Stmt, arena: std.mem.Allocator, user_id: u64) Error![]const model.Upload {
    var id: u64 = 0;
    var name_buf: [128]u8 = undefined;
    var name_len: c_ulong = 0;
    var oname_buf: [1100]u8 = undefined;
    var oname_len: c_ulong = 0;
    var res: [3]c.MYSQL_BIND = undefined;
    outU64(&res[0], &id);
    outStr(&res[1], &name_buf, &name_len);
    outStr(&res[2], &oname_buf, &oname_len);
    try st.bindResult(&res);
    var list: std.ArrayList(model.Upload) = .empty;
    while (try st.fetch()) {
        list.append(arena, .{
            .id = id,
            .user_id = user_id,
            .name = arena.dupe(u8, name_buf[0..name_len]) catch return error.OutOfMemory,
            .original_name = arena.dupe(u8, oname_buf[0..oname_len]) catch return error.OutOfMemory,
        }) catch return error.OutOfMemory;
    }
    return list.items;
}

fn findUploadByNameOp(conn: *c.MYSQL, arena: std.mem.Allocator, user_id_in: u64, name: []const u8) Error!?model.Upload {
    const st = try Stmt.open(conn, "SELECT id, name, original_name FROM uploads WHERE user_id = ? AND name = ? LIMIT 1");
    defer st.close();
    var user_id = user_id_in;
    var l: c_ulong = undefined;
    var params: [2]c.MYSQL_BIND = undefined;
    inU64(&params[0], &user_id);
    inStr(&params[1], name, &l);
    try st.execute(&params);
    const rows = try fetchUploads(st, arena, user_id_in);
    return if (rows.len == 0) null else rows[0];
}

fn findUploadByIdOp(conn: *c.MYSQL, arena: std.mem.Allocator, user_id_in: u64, id_in: u64) Error!?model.Upload {
    const st = try Stmt.open(conn, "SELECT id, name, original_name FROM uploads WHERE user_id = ? AND id = ? LIMIT 1");
    defer st.close();
    var user_id = user_id_in;
    var id = id_in;
    var params: [2]c.MYSQL_BIND = undefined;
    inU64(&params[0], &user_id);
    inU64(&params[1], &id);
    try st.execute(&params);
    const rows = try fetchUploads(st, arena, user_id_in);
    return if (rows.len == 0) null else rows[0];
}

fn listUploadsBetweenOp(conn: *c.MYSQL, arena: std.mem.Allocator, user_id_in: u64, after_in: u64, max_in: u64, limit_in: u64) Error![]const model.Upload {
    const st = try Stmt.open(conn, "SELECT id, name, original_name FROM uploads WHERE user_id = ? AND id > ? AND id <= ? ORDER BY id LIMIT ?");
    defer st.close();
    var user_id = user_id_in;
    var after = after_in;
    var max = max_in;
    var limit = limit_in;
    var params: [4]c.MYSQL_BIND = undefined;
    inU64(&params[0], &user_id);
    inU64(&params[1], &after);
    inU64(&params[2], &max);
    inU64(&params[3], &limit);
    try st.execute(&params);
    return fetchUploads(st, arena, user_id_in);
}

fn deleteUploadOp(conn: *c.MYSQL, id_in: u64, user_id_in: u64) Error!bool {
    const st = try Stmt.open(conn, "DELETE FROM uploads WHERE id = ? AND user_id = ?");
    defer st.close();
    var id = id_in;
    var user_id = user_id_in;
    var params: [2]c.MYSQL_BIND = undefined;
    inU64(&params[0], &id);
    inU64(&params[1], &user_id);
    try st.execute(&params);
    return st.affected() > 0;
}

// What `runChange` asks after a retry that changed no row: 1 when the row is as wanted. A row that a
// deletion's own rule keeps is still there; the updates repeat their rule (2c spec, section 4).
const upload_gone = "SELECT CAST(COUNT(*) = 0 AS UNSIGNED) FROM uploads WHERE id = ?";
const user_gone = "SELECT CAST(COUNT(*) = 0 AS UNSIGNED) FROM users WHERE id = ?";
const may_write = "SELECT COUNT(*) FROM users WHERE id = ? AND id <> 1 AND id <> ? AND (admin = 0 OR ? = 1) AND ";
const user_banned = may_write ++ "banned = 1";
const user_not_banned = may_write ++ "banned = 0";
const user_accepted = may_write ++ "enabled = 1 AND banned = 0";

/// One number from a statement whose parameters are the account written to, then the writer twice.
fn countByActor(conn: *c.MYSQL, sql: []const u8, target_in: u64, actor_in: u64) Error!u64 {
    const st = try Stmt.open(conn, sql);
    defer st.close();
    var target = target_in;
    var actor = actor_in;
    var params: [3]c.MYSQL_BIND = undefined;
    inU64(&params[0], &target);
    inU64(&params[1], &actor);
    inU64(&params[2], &actor);
    try st.execute(&params);
    var n: u64 = 0;
    var res: [1]c.MYSQL_BIND = undefined;
    outU64(&res[0], &n);
    try st.bindResult(&res);
    _ = try st.fetch();
    return n;
}

/// One number from a statement whose only parameter is an id.
fn countByUser(conn: *c.MYSQL, sql: []const u8, user_id_in: u64) Error!u64 {
    const st = try Stmt.open(conn, sql);
    defer st.close();
    var user_id = user_id_in;
    var params: [1]c.MYSQL_BIND = undefined;
    inU64(&params[0], &user_id);
    try st.execute(&params);
    var n: u64 = 0;
    var res: [1]c.MYSQL_BIND = undefined;
    outU64(&res[0], &n);
    try st.bindResult(&res);
    _ = try st.fetch();
    return n;
}

fn maxUploadIdOp(conn: *c.MYSQL, user_id: u64) Error!u64 {
    return countByUser(conn, "SELECT CAST(COALESCE(MAX(id), 0) AS UNSIGNED) FROM uploads WHERE user_id = ?", user_id);
}

fn findPreferencesOp(conn: *c.MYSQL, arena: std.mem.Allocator, user_id_in: u64) Error!?model.Preferences {
    // PHP's table has no key: of duplicate rows, read the one saved last (NULL sorts last).
    const st = try Stmt.open(conn, "SELECT COALESCE(timezone, 'UTC'), COALESCE(pagination_items, 6) FROM preferences WHERE user_id = ? " ++
        "ORDER BY updated_at DESC, created_at DESC, timezone, pagination_items LIMIT 1");
    defer st.close();
    var user_id = user_id_in;
    var params: [1]c.MYSQL_BIND = undefined;
    inU64(&params[0], &user_id);
    try st.execute(&params);
    var tz_buf: [1100]u8 = undefined;
    var tz_len: c_ulong = 0;
    var items: i64 = 0;
    var res: [2]c.MYSQL_BIND = undefined;
    outStr(&res[0], &tz_buf, &tz_len);
    bindI64(&res[1], &items);
    try st.bindResult(&res);
    if (!try st.fetch()) return null;
    return .{
        .timezone = arena.dupe(u8, tz_buf[0..tz_len]) catch return error.OutOfMemory,
        .pagination_items = items,
    };
}

/// `preferences.user_id` has no unique key, so there is no upsert; and "update, then insert when
/// nothing changed" would add a row on every unchanged save. Hence: look first.
fn savePreferencesOp(conn: *c.MYSQL, user_id_in: u64, timezone: []const u8, items_in: i64, now: []const u8) Error!void {
    const exists = try countByUser(conn, "SELECT COUNT(*) FROM preferences WHERE user_id = ?", user_id_in) > 0;
    const st = try Stmt.open(conn, if (exists)
        "UPDATE preferences SET timezone = ?, pagination_items = ?, updated_at = ? WHERE user_id = ?"
    else
        "INSERT INTO preferences (timezone, pagination_items, updated_at, user_id, created_at) VALUES (?, ?, ?, ?, ?)");
    defer st.close();
    var user_id = user_id_in;
    var items = items_in;
    var l1: c_ulong = undefined;
    var l2: c_ulong = undefined;
    var l3: c_ulong = undefined;
    var params: [5]c.MYSQL_BIND = undefined;
    inStr(&params[0], timezone, &l1);
    bindI64(&params[1], &items);
    inStr(&params[2], now, &l2);
    inU64(&params[3], &user_id);
    inStr(&params[4], now, &l3);
    // The UPDATE takes the first four.
    try st.execute(if (exists) params[0..4] else params[0..5]);
}

fn updateApiKeyOp(conn: *c.MYSQL, id_in: u64, key: []const u8, now: []const u8) Error!void {
    const st = try Stmt.open(conn, "UPDATE users SET apikey = ?, updated_at = ? WHERE id = ?");
    defer st.close();
    var id = id_in;
    var l1: c_ulong = undefined;
    var l2: c_ulong = undefined;
    var params: [3]c.MYSQL_BIND = undefined;
    inStr(&params[0], key, &l1);
    inStr(&params[1], now, &l2);
    inU64(&params[2], &id);
    try st.execute(&params);
}

fn execRawOp(conn: *c.MYSQL, sql: []const u8) Error!void {
    if (c.mysql_real_query(conn, sql.ptr, sql.len) != 0) {
        const errno = c.mysql_errno(conn);
        if (errno != c.ER_DUP_ENTRY) log.warn("raw query failed ({d}): {s}", .{ errno, c.mysql_error(conn) });
        return classify(errno);
    }
}

// ---- the admin pages (2c spec) ----------------------------------------------------

/// An account with its uploads counted, in one statement.
const account_select = "SELECT u.id, u.name, u.email, u.admin, u.enabled, u.banned, u.confirmed, " ++
    "COALESCE(TIMESTAMPDIFF(SECOND, '1970-01-01 00:00:00', u.created_at), -1), " ++
    "COUNT(o.id), CAST(COALESCE(SUM(o.size), 0) AS UNSIGNED) " ++
    "FROM users u LEFT JOIN uploads o ON o.user_id = u.id ";

/// Every users column selected: not every server infers that they depend on the key.
const account_group = " GROUP BY u.id, u.name, u.email, u.admin, u.enabled, u.banned, u.confirmed, u.created_at";

/// Two parameters: whether confirmation is required, and whether approval is.
const account_filter = "WHERE (? = 0 OR u.confirmed = 1) AND (? = 0 OR u.enabled = 1)";

fn fetchAccounts(st: Stmt, arena: std.mem.Allocator) Error![]const model.Account {
    var id: u64 = 0;
    var name_buf: [1100]u8 = undefined;
    var name_len: c_ulong = 0;
    var email_buf: [1100]u8 = undefined;
    var email_len: c_ulong = 0;
    var admin: i8 = 0;
    var enabled: i8 = 0;
    var banned: i8 = 0;
    var confirmed: i8 = 0;
    var created: i64 = 0;
    var count: u64 = 0;
    var bytes: u64 = 0;
    var res: [10]c.MYSQL_BIND = undefined;
    outU64(&res[0], &id);
    outStr(&res[1], &name_buf, &name_len);
    outStr(&res[2], &email_buf, &email_len);
    outBool(&res[3], &admin);
    outBool(&res[4], &enabled);
    outBool(&res[5], &banned);
    outBool(&res[6], &confirmed);
    bindI64(&res[7], &created);
    outU64(&res[8], &count);
    outU64(&res[9], &bytes);
    try st.bindResult(&res);
    var list: std.ArrayList(model.Account) = .empty;
    while (try st.fetch()) {
        list.append(arena, .{
            .id = id,
            .name = arena.dupe(u8, name_buf[0..name_len]) catch return error.OutOfMemory,
            .email = arena.dupe(u8, email_buf[0..email_len]) catch return error.OutOfMemory,
            .admin = admin != 0,
            .enabled = enabled != 0,
            .banned = banned != 0,
            .confirmed = confirmed != 0,
            .created = if (created < 0) null else created,
            .upload_count = count,
            .upload_bytes = bytes,
        }) catch return error.OutOfMemory;
    }
    return list.items;
}

fn countAccountsOp(conn: *c.MYSQL, f: model.AccountFilter) Error!u64 {
    const st = try Stmt.open(conn, "SELECT COUNT(*) FROM users u " ++ account_filter);
    defer st.close();
    var confirmed: u64 = @intFromBool(f.require_confirmed);
    var enabled: u64 = @intFromBool(f.require_enabled);
    var params: [2]c.MYSQL_BIND = undefined;
    inU64(&params[0], &confirmed);
    inU64(&params[1], &enabled);
    try st.execute(&params);
    var n: u64 = 0;
    var res: [1]c.MYSQL_BIND = undefined;
    outU64(&res[0], &n);
    try st.bindResult(&res);
    _ = try st.fetch();
    return n;
}

fn listAccountsOp(conn: *c.MYSQL, arena: std.mem.Allocator, f: model.AccountFilter, limit_in: u64, offset_in: u64) Error![]const model.Account {
    const st = try Stmt.open(conn, account_select ++ account_filter ++ account_group ++ " ORDER BY u.id LIMIT ? OFFSET ?");
    defer st.close();
    var confirmed: u64 = @intFromBool(f.require_confirmed);
    var enabled: u64 = @intFromBool(f.require_enabled);
    var limit = limit_in;
    var offset = offset_in;
    var params: [4]c.MYSQL_BIND = undefined;
    inU64(&params[0], &confirmed);
    inU64(&params[1], &enabled);
    inU64(&params[2], &limit);
    inU64(&params[3], &offset);
    try st.execute(&params);
    return fetchAccounts(st, arena);
}

// ---- the requests (2d spec, section 9) ---------------------------------------------------------

/// Who waits for an answer: not banned, not approved, and confirmed when that is required.
/// One parameter: whether confirmation is required.
const request_condition = "(? = 0 OR u.confirmed = 1) AND u.enabled = 0 AND u.banned = 0";

fn countRequestsOp(conn: *c.MYSQL, require_confirmed: bool) Error!u64 {
    const st = try Stmt.open(conn, "SELECT COUNT(*) FROM users u WHERE " ++ request_condition);
    defer st.close();
    var confirmed: u64 = @intFromBool(require_confirmed);
    var params: [1]c.MYSQL_BIND = undefined;
    inU64(&params[0], &confirmed);
    try st.execute(&params);
    var n: u64 = 0;
    var res: [1]c.MYSQL_BIND = undefined;
    outU64(&res[0], &n);
    try st.bindResult(&res);
    _ = try st.fetch();
    return n;
}

fn listRequestsOp(conn: *c.MYSQL, arena: std.mem.Allocator, require_confirmed: bool, limit_in: u64, offset_in: u64) Error![]const model.Account {
    const st = try Stmt.open(conn, account_select ++ "WHERE " ++ request_condition ++ account_group ++ " ORDER BY u.id LIMIT ? OFFSET ?");
    defer st.close();
    var confirmed: u64 = @intFromBool(require_confirmed);
    var limit = limit_in;
    var offset = offset_in;
    var params: [3]c.MYSQL_BIND = undefined;
    inU64(&params[0], &confirmed);
    inU64(&params[1], &limit);
    inU64(&params[2], &offset);
    try st.execute(&params);
    return fetchAccounts(st, arena);
}

/// The rules of 2c spec, section 4 (never #1, never oneself, another admin only by #1) and the
/// state of a request, repeated against a mistake in the handler or a change since it looked.
const answer_condition = "id = ? AND id <> 1 AND id <> ? AND (admin = 0 OR ? = 1) " ++
    "AND enabled = 0 AND banned = 0 AND (? = 0 OR confirmed = 1)";

fn acceptUserOp(conn: *c.MYSQL, actor_in: u64, target_in: u64, require_confirmed: bool, now: []const u8) Error!bool {
    const st = try Stmt.open(conn, "UPDATE users SET enabled = 1, updated_at = ? WHERE " ++ answer_condition);
    defer st.close();
    var target = target_in;
    var actor = actor_in;
    var confirmed: u64 = @intFromBool(require_confirmed);
    var l: c_ulong = undefined;
    var params: [5]c.MYSQL_BIND = undefined;
    inStr(&params[0], now, &l);
    inU64(&params[1], &target);
    inU64(&params[2], &actor);
    inU64(&params[3], &actor);
    inU64(&params[4], &confirmed);
    try st.execute(&params);
    return st.affected() > 0;
}

fn rejectUserOp(conn: *c.MYSQL, actor_in: u64, target_in: u64, require_confirmed: bool) Error!bool {
    const st = try Stmt.open(conn, "DELETE FROM users WHERE " ++ answer_condition);
    defer st.close();
    var target = target_in;
    var actor = actor_in;
    var confirmed: u64 = @intFromBool(require_confirmed);
    var params: [4]c.MYSQL_BIND = undefined;
    inU64(&params[0], &target);
    inU64(&params[1], &actor);
    inU64(&params[2], &actor);
    inU64(&params[3], &confirmed);
    try st.execute(&params);
    return st.affected() > 0;
}

fn findAccountOp(conn: *c.MYSQL, arena: std.mem.Allocator, id_in: u64) Error!?model.Account {
    const st = try Stmt.open(conn, account_select ++ "WHERE u.id = ?" ++ account_group);
    defer st.close();
    var id = id_in;
    var params: [1]c.MYSQL_BIND = undefined;
    inU64(&params[0], &id);
    try st.execute(&params);
    const rows = try fetchAccounts(st, arena);
    return if (rows.len == 0) null else rows[0];
}

// The conditions below repeat the rules of 2c spec, section 4, against a mistake in the handler:
// never #1, never oneself, another admin only by #1.

fn setBannedOp(conn: *c.MYSQL, actor_in: u64, target_in: u64, banned_in: bool, now: []const u8) Error!bool {
    const st = try Stmt.open(conn, "UPDATE users SET banned = ?, updated_at = ? " ++
        "WHERE id = ? AND id <> 1 AND id <> ? AND (admin = 0 OR ? = 1) AND banned <> ?");
    defer st.close();
    var banned: u64 = @intFromBool(banned_in);
    var target = target_in;
    var actor = actor_in;
    var l: c_ulong = undefined;
    var params: [6]c.MYSQL_BIND = undefined;
    inU64(&params[0], &banned);
    inStr(&params[1], now, &l);
    inU64(&params[2], &target);
    inU64(&params[3], &actor);
    inU64(&params[4], &actor);
    inU64(&params[5], &banned);
    try st.execute(&params);
    return st.affected() > 0;
}

fn deleteUserOp(conn: *c.MYSQL, actor_in: u64, target_in: u64) Error!bool {
    const st = try Stmt.open(conn, "DELETE FROM users WHERE id = ? AND id <> 1 AND id <> ? AND (admin = 0 OR ? = 1)");
    defer st.close();
    var target = target_in;
    var actor = actor_in;
    var params: [3]c.MYSQL_BIND = undefined;
    inU64(&params[0], &target);
    inU64(&params[1], &actor);
    inU64(&params[2], &actor);
    try st.execute(&params);
    return st.affected() > 0;
}

fn adminDeleteUploadOp(conn: *c.MYSQL, actor_in: u64, target_in: u64, upload_in: u64) Error!bool {
    const st = try Stmt.open(conn, "DELETE FROM uploads WHERE id = ? AND user_id = ? AND EXISTS " ++
        "(SELECT 1 FROM users u WHERE u.id = uploads.user_id AND (? = 1 OR u.id = ? OR (u.id <> 1 AND u.admin = 0)))");
    defer st.close();
    var upload = upload_in;
    var target = target_in;
    var actor = actor_in;
    var params: [4]c.MYSQL_BIND = undefined;
    inU64(&params[0], &upload);
    inU64(&params[1], &target);
    inU64(&params[2], &actor);
    inU64(&params[3], &actor);
    try st.execute(&params);
    return st.affected() > 0;
}
