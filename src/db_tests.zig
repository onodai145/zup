//! Integration tests against the throwaway MySQL from scripts/test-db.sh.
//!   scripts/test-db.sh start
//!   zig build test-db [-Dmariadb-prefix=...]
const std = @import("std");
const mysql = @import("db/mysql.zig");
const model = @import("model.zig");
const names = @import("names.zig");

const testing = std.testing;

fn connectAs(user: []const u8, pass: []const u8) !mysql.Db {
    return mysql.Db.init(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 13306,
        .database = "upste",
        .username = user,
        .password = pass,
        .pool_size = 2,
    });
}

fn reset(root: *mysql.Db) !void {
    try root.execRaw("DELETE FROM uploads");
    try root.execRaw("DELETE FROM users");
    try root.execRaw("INSERT INTO users (id, name, email, apikey, password, admin, enabled, banned, confirmed) VALUES " ++
        "(1, 'owner', 'o@example.com', 'KEY1', 'x', 1, 1, 0, 1), " ++
        "(2, 'banned', 'b@example.com', 'KEY2', 'x', 0, 1, 1, 1), " ++
        "(3, 'pending', 'p@example.com', 'KEY3', 'x', 0, 0, 0, 0)");
}

test "users: lookup by api key maps every flag" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try testing.expect((try db.findUserByApiKey(a, "nope")) == null);
    const owner = (try db.findUserByApiKey(a, "KEY1")).?;
    try testing.expectEqual(model.User{ .id = 1, .admin = true, .enabled = true, .banned = false, .confirmed = true }, owner);
    const banned_user = (try db.findUserByApiKey(a, "KEY2")).?;
    try testing.expect(banned_user.banned and !banned_user.admin);
    const pending = (try db.findUserByApiKey(a, "KEY3")).?;
    try testing.expect(!pending.enabled and !pending.confirmed);
    // quote characters are data, not SQL
    try testing.expect((try db.findUserByApiKey(a, "KEY1' OR '1'='1")) == null);
}

test "users: lookup by email and id maps every field" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const by_email = (try db.findUserByEmail(a, "o@example.com")).?;
    try testing.expectEqual(@as(u64, 1), by_email.id);
    try testing.expectEqualStrings("owner", by_email.name);
    try testing.expectEqualStrings("KEY1", by_email.apikey);
    try testing.expectEqualStrings("x", by_email.password);
    try testing.expect(by_email.admin and by_email.enabled and by_email.confirmed and !by_email.banned);

    const by_id = (try db.findUserById(a, 2)).?;
    try testing.expectEqualStrings("banned", by_id.name);
    try testing.expect(by_id.banned and !by_id.admin);
    const pending = (try db.findUserById(a, 3)).?;
    try testing.expect(!pending.enabled and !pending.confirmed);

    try testing.expect((try db.findUserByEmail(a, "nobody@example.com")) == null);
    try testing.expect((try db.findUserById(a, 99)) == null);
    // the email column is utf8mb3_bin: an exact match, case included, and quotes are data
    try testing.expect((try db.findUserByEmail(a, "O@example.com")) == null);
    try testing.expect((try db.findUserByEmail(a, "o@example.com' OR '1'='1")) == null);
}

test "users: updatePassword writes the hash and the time, and zup may change nothing else of users" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const hash = "$2y$10$.Os16OwYO6hly9lNKkns4.jrTGpjCc2LKjMezdvqxgUAMQpKXb1D6";
    try db.updatePassword(1, hash, "2026-12-18 05:06:07");
    try testing.expectEqualStrings(hash, (try db.findUserById(a, 1)).?.password);
    try testing.expectEqualStrings("x", (try db.findUserById(a, 2)).?.password); // only that row

    // least privilege (spec 2a, section 4): the grant is for two columns of users
    try testing.expectError(error.QueryFailed, db.execRaw("UPDATE users SET admin = 1 WHERE id = 3"));
    try testing.expectError(error.QueryFailed, db.execRaw("UPDATE users SET banned = 0 WHERE id = 2"));
    try testing.expectError(error.QueryFailed, db.execRaw("DELETE FROM users WHERE id = 3"));
    try testing.expectError(error.QueryFailed, db.execRaw("INSERT INTO users (name, email, apikey, password) VALUES ('n', 'n@example.com', 'KEYN', 'x')"));
}

test "uploads: full lifecycle and duplicate names" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const now = "2026-12-18 03:04:05";
    try db.insertUpload(.{ .user_id = 1, .hash = "h1", .name = "aB3.png", .size = 100, .original_name = "日本語 name.png", .original_hash = "oh1", .now = now });
    try testing.expectError(error.DuplicateName, db.insertUpload(.{ .user_id = 1, .hash = "h2", .name = "aB3.png", .size = 1, .original_name = "x", .original_hash = "oh2", .now = now }));
    try db.insertUpload(.{ .user_id = 1, .hash = "h3", .name = "cD4.txt", .size = 5_000_000_000, .original_name = "big.txt", .original_hash = "oh3", .now = now });

    try testing.expectEqual(@as(u64, 5_000_000_100), try db.sumUserUploadSize(1));
    try testing.expectEqual(@as(u64, 0), try db.sumUserUploadSize(2));

    const dup = (try db.findUploadByOriginalHash(a, 1, "oh1")).?;
    try testing.expectEqualStrings("aB3.png", dup.name);
    try testing.expectEqualStrings("日本語 name.png", dup.original_name);
    try testing.expect((try db.findUploadByOriginalHash(a, 2, "oh1")) == null);

    try db.updateOriginalName(dup.id, "renamed.png", "2026-12-18 04:00:00");
    const t = (try db.findDownloadTarget(a, "aB3.png")).?;
    try testing.expectEqualStrings("renamed.png", t.original_name);
    try testing.expectEqual(@as(u64, 1), t.user_id);
    try testing.expect(!t.user_banned);
    try testing.expect((try db.findDownloadTarget(a, "missing.png")) == null);

    try db.incrementViews(t.upload_id);
    try db.incrementViews(t.upload_id);
    try db.deleteUploadByName("cD4.txt");
    try testing.expect((try db.findDownloadTarget(a, "cD4.txt")) == null);
}

test "findUploadByOriginalHash returns the newest row" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const now = "2026-12-18 00:00:00";
    try db.insertUpload(.{ .user_id = 1, .hash = "h", .name = "old.txt", .size = 1, .original_name = "x", .original_hash = "same", .now = now });
    try db.insertUpload(.{ .user_id = 1, .hash = "h", .name = "new.txt", .size = 1, .original_name = "x", .original_hash = "same", .now = now });
    try testing.expectEqualStrings("new.txt", (try db.findUploadByOriginalHash(a, 1, "same")).?.name);
}

/// `n` copies of `s` (Zig 0.17 has no `**`).
fn repeated(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const out = comptime blk: {
        var buf: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        const final = buf;
        break :blk final;
    };
    return &out;
}

test "charset: 255 three-byte characters round-trip, emoji are stored as U+FFFD" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const now = "2026-12-18 00:00:00";

    // 255 characters x 3 bytes = 765 bytes in a varchar(255) utf8mb3 column
    const long = repeated("あ", 255);
    try db.insertUpload(.{ .user_id = 1, .hash = "h", .name = "long.txt", .size = 1, .original_name = long, .original_hash = "oh-long", .now = now });
    const got = (try db.findUploadByOriginalHash(a, 1, "oh-long")).?;
    try testing.expectEqualStrings(long, got.original_name);
    try testing.expectEqualStrings(long, (try db.findDownloadTarget(a, "long.txt")).?.original_name);

    // The tables are utf8 (utf8mb3): a raw 4-byte character is refused in strict mode ...
    try testing.expectError(error.QueryFailed, db.insertUpload(.{ .user_id = 1, .hash = "h", .name = "emo.txt", .size = 1, .original_name = "a\u{1F600}b.png", .original_hash = "oh-emo", .now = now }));
    // ... which is why the upload path replaces them first.
    const clean = try names.replaceNonBmp(a, "a\u{1F600}b.png");
    try db.insertUpload(.{ .user_id = 1, .hash = "h", .name = "emo.txt", .size = 1, .original_name = clean, .original_hash = "oh-emo", .now = now });
    try testing.expectEqualStrings("a\u{FFFD}b.png", (try db.findUploadByOriginalHash(a, 1, "oh-emo")).?.original_name);
    try db.updateOriginalName(got.id, clean, now);
    try testing.expectEqualStrings("a\u{FFFD}b.png", (try db.findDownloadTarget(a, "long.txt")).?.original_name);
}

test "a legacy multibyte name (varchar(32) of 3-byte characters) is not truncated" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const legacy = repeated("あ", 32); // 32 characters, 96 bytes: more than the old 64-byte buffer
    try root.execRaw("INSERT INTO uploads (user_id, hash, name, size, original_name, original_hash) VALUES " ++
        "(1, 'h', '" ++ legacy ++ "', 1, 'x', 'oh-legacy')");
    const t = (try db.findDownloadTarget(a, legacy)).?;
    try testing.expectEqualStrings(legacy, t.name);
    try testing.expectEqualStrings(legacy, (try db.findUploadByOriginalHash(a, 1, "oh-legacy")).?.name);
}

test "download target reports the owner's ban" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try db.insertUpload(.{ .user_id = 2, .hash = "h", .name = "ban.txt", .size = 1, .original_name = "ban.txt", .original_hash = "oh", .now = "2026-12-18 00:00:00" });
    const t = (try db.findDownloadTarget(arena_state.allocator(), "ban.txt")).?;
    try testing.expect(t.user_banned);
}

test "least privilege: zup cannot modify users or drop tables" {
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    try testing.expectError(error.QueryFailed, db.execRaw("UPDATE users SET admin = 1"));
    try testing.expectError(error.QueryFailed, db.execRaw("DELETE FROM users"));
    try testing.expectError(error.QueryFailed, db.execRaw("DROP TABLE uploads"));
}

test "bad credentials fail fast" {
    try testing.expectError(error.ConnectFailed, connectAs("zup", "wrong"));
}

test "pool serves more concurrent callers than connections" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();

    const Worker = struct {
        fn run(d: *mysql.Db, ok: *std.atomic.Value(u32)) void {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            var i: usize = 0;
            while (i < 20) : (i += 1) {
                const u = d.findUserByApiKey(arena_state.allocator(), "KEY1") catch return;
                if (u != null) _ = ok.fetchAdd(1, .monotonic);
            }
        }
    };
    var ok: std.atomic.Value(u32) = .init(0);
    var group: std.Io.Group = .init;
    var n: usize = 0;
    while (n < 6) : (n += 1) try group.concurrent(testing.io, Worker.run, .{ &db, &ok });
    try group.await(testing.io);
    try testing.expectEqual(@as(u32, 120), ok.load(.monotonic));
}

/// Kills every server-side connection of the `zup` user, so the pooled client
/// connections become stale (as after a DB restart or wait_timeout).
fn killZupConnections() !void {
    const c = mysql.c;
    const conn = c.mysql_init(null) orelse return error.ConnectFailed;
    defer c.mysql_close(conn);
    if (c.mysql_real_connect(conn, "127.0.0.1", "root", "zup-test-root", "upste", 13306, null, 0) == null) return error.ConnectFailed;
    if (c.mysql_query(conn, "SELECT id FROM information_schema.processlist WHERE user = 'zup'") != 0) return error.QueryFailed;
    const res = c.mysql_store_result(conn) orelse return error.QueryFailed;
    var ids: [16]u64 = undefined;
    var n: usize = 0;
    while (c.mysql_fetch_row(res)) |row| : (n += 1) ids[n] = try std.fmt.parseInt(u64, std.mem.span(row[0].?), 10);
    c.mysql_free_result(res);
    try testing.expect(n >= 2); // both pooled connections exist
    for (ids[0..n]) |id| {
        var buf: [32]u8 = undefined;
        const sql = try std.fmt.bufPrint(&buf, "KILL CONNECTION {d}\x00", .{id});
        if (c.mysql_query(conn, sql.ptr) != 0) return error.QueryFailed;
    }
}

test "every pooled connection stale: the single retry gets a fresh connection" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();

    // Two overlapping statements force the pool to open both of its connections.
    const Worker = struct {
        fn run(d: *mysql.Db) void {
            d.execRaw("DO SLEEP(1)") catch {};
        }
    };
    var group: std.Io.Group = .init;
    var n: usize = 0;
    while (n < 2) : (n += 1) try group.concurrent(testing.io, Worker.run, .{&db});
    try group.await(testing.io);

    try killZupConnections();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // Attempt 1 hits a stale connection; the retry must not pick the other stale one.
    const u = (try db.findUserByApiKey(arena_state.allocator(), "KEY1")).?;
    try testing.expect(u.admin);
    // ...and the pool keeps working afterwards.
    try testing.expect((try db.findUserByApiKey(arena_state.allocator(), "KEY1")) != null);
}

test "a silent server times out as ConnectionLost" {
    var db = try mysql.Db.init(testing.allocator, testing.io, .{
        .host = "127.0.0.1",
        .port = 13306,
        .database = "upste",
        .username = "zup",
        .password = "zup-test-pw",
        .pool_size = 2,
        .io_timeout_s = 1,
    });
    defer db.deinit();
    // Not a SELECT on a table: the zup account may run DO, and DO SLEEP outlasts the 1 s read timeout.
    try testing.expectError(error.ConnectionLost, db.execRaw("DO SLEEP(3)"));
    // The timed-out connection was dropped; the pool recovers.
    try db.execRaw("DO 1");
}
