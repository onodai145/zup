//! Integration tests against the throwaway MySQL from scripts/test-db.sh.
//!   scripts/test-db.sh start
//!   zig build test-db [-Dmariadb-prefix=...]
const std = @import("std");
const mysql = @import("db/mysql.zig");
const model = @import("model.zig");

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
