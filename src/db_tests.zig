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
    try root.execRaw("DELETE FROM password_resets");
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
    try testing.expectEqualStrings("o@example.com", by_email.email);
    try testing.expectEqualStrings("KEY1", by_email.apikey);
    try testing.expectEqualStrings("x", by_email.password);
    try testing.expect(by_email.admin and by_email.enabled and by_email.confirmed and !by_email.banned);

    const by_id = (try db.findUserById(a, 2)).?;
    try testing.expectEqualStrings("b@example.com", by_id.email);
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
    try testing.expectError(error.QueryFailed, db.execRaw("INSERT INTO users (name, email, apikey, password, banned) VALUES ('n', 'n@example.com', 'KEYN', 'x', 1)"));
}

test "uploads: stats, the list's order, lookup by owner, deletion and batches" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    try root.execRaw("INSERT INTO uploads (user_id, hash, name, size, original_name, original_hash, created_at, views) VALUES " ++
        "(1, 'h', 'old.png', 10, 'old.png', 'a', '2016-01-01 00:00:00', 5), " ++
        "(1, 'h', 'new.png', 20, '新しい.png', 'b', '2026-12-20 12:00:00', 0), " ++
        "(1, 'h', 'nul.png', 30, 'nul.png', 'c', NULL, 0), " ++
        "(2, 'h', 'oth.png', 40, 'oth.png', 'd', '2026-01-01 00:00:00', 0)");
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try testing.expectEqual(model.UploadStats{ .count = 3, .bytes = 60 }, try db.userUploadStats(1));
    try testing.expectEqual(model.UploadStats{ .count = 0, .bytes = 0 }, try db.userUploadStats(3));

    const rows = try db.listUploads(a, 1, .{}, 10, 0);
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("new.png", rows[0].name);
    try testing.expectEqualStrings("新しい.png", rows[0].original_name);
    try testing.expectEqual(@as(?i64, 1797768000), rows[0].created);
    try testing.expectEqualStrings("old.png", rows[1].name);
    try testing.expectEqual(@as(?i64, 1451606400), rows[1].created);
    try testing.expectEqual(@as(u64, 5), rows[1].views);
    try testing.expectEqual(@as(u64, 10), rows[1].size);
    try testing.expectEqual(@as(?i64, null), rows[2].created);
    const second = try db.listUploads(a, 1, .{}, 1, 1);
    try testing.expectEqual(@as(usize, 1), second.len);
    try testing.expectEqualStrings("old.png", second[0].name);
    // The calendar asks for a whole month: the largest limit there is.
    try testing.expectEqual(@as(usize, 3), (try db.listUploads(a, 1, .{}, std.math.maxInt(u64), 0)).len);

    const new = (try db.findUploadByName(a, 1, "new.png")).?;
    try testing.expectEqualStrings("新しい.png", new.original_name);
    try testing.expect((try db.findUploadByName(a, 1, "oth.png")) == null);
    try testing.expect((try db.findUploadByName(a, 1, "NEW.png")) == null);
    try testing.expect((try db.findUploadByName(a, 1, "new.png' OR '1'='1")) == null);

    // By number: only the owner's.
    const by_id = (try db.findUploadById(a, 1, new.id)).?;
    try testing.expectEqualStrings("new.png", by_id.name);
    try testing.expectEqual(new.id, by_id.id);
    try testing.expect((try db.findUploadById(a, 2, new.id)) == null);
    try testing.expect((try db.findUploadById(a, 1, 99_999_999)) == null);

    const max = try db.maxUploadId(1);
    try testing.expectEqual(@as(u64, 0), try db.maxUploadId(3));
    const batch = try db.listUploadsBetween(a, 1, 0, max, 2);
    try testing.expectEqual(@as(usize, 2), batch.len);
    try testing.expectEqualStrings("old.png", batch[0].name);
    const rest = try db.listUploadsBetween(a, 1, batch[1].id, max, 2);
    try testing.expectEqual(@as(usize, 1), rest.len);
    try testing.expectEqualStrings("nul.png", rest[0].name);

    try testing.expect(!try db.deleteUpload(new.id, 2)); // not the owner: nothing happens
    try testing.expect((try db.findUploadByName(a, 1, "new.png")) != null);
    try testing.expect(try db.deleteUpload(new.id, 1));
    try testing.expect(!try db.deleteUpload(new.id, 1)); // already gone
    try testing.expect((try db.findUploadByName(a, 1, "new.png")) == null);
}

/// The public names the filter leaves of user 1's uploads, in the list's order; the count must agree.
fn searched(db: *mysql.Db, a: std.mem.Allocator, filter: model.UploadFilter) ![]const u8 {
    const rows = try db.listUploads(a, 1, filter, 50, 0);
    try testing.expectEqual(@as(u64, rows.len), try db.countUploads(a, 1, filter));
    const list = try a.alloc([]const u8, rows.len);
    for (rows, list) |r, *name| name.* = r.name;
    return std.mem.join(a, ",", list);
}

fn expectFound(db: *mysql.Db, a: std.mem.Allocator, expected: []const u8, filter: model.UploadFilter) !void {
    try testing.expectEqualStrings(expected, try searched(db, a, filter));
}

test "uploads: the search conditions" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    try root.execRaw("INSERT INTO uploads (user_id, hash, name, size, original_name, original_hash, created_at) VALUES " ++
        "(1, 'h', 'aaa.png', 100, 'Photo.PNG', 'a', '2026-01-10 00:00:00'), " ++
        "(1, 'h', 'bbb.txt', 200, 'ＡＢＣ　ｶﾀｶﾅ.txt', 'b', '2026-01-11 00:00:00'), " ++
        "(1, 'h', 'ccc.gz', 300, '100%_!.tar.gz', 'c', '2026-01-12 00:00:00'), " ++
        "(1, 'h', 'ddd.jpg', 400, 'パパ.jpg', 'd', NULL), " ++
        "(2, 'h', 'eee.png', 100, 'Photo.PNG', 'e', '2026-01-10 00:00:00')");
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const all = "ccc.gz,bbb.txt,aaa.png,ddd.jpg";

    try expectFound(&db, a, all, .{});
    // the name: either of the two, case, width, kana and voicing marks folded (spec 2.1)
    try expectFound(&db, a, "aaa.png", .{ .term = "photo" });
    try expectFound(&db, a, "aaa.png", .{ .term = "AAA" });
    try expectFound(&db, a, "bbb.txt", .{ .term = "abc カタカナ" });
    try expectFound(&db, a, "bbb.txt", .{ .term = "かたかな" });
    try expectFound(&db, a, "ddd.jpg", .{ .term = "ハハ" });
    // what LIKE would read as a pattern is text
    try expectFound(&db, a, "ccc.gz", .{ .term = "%" });
    try expectFound(&db, a, "ccc.gz", .{ .term = "_" });
    try expectFound(&db, a, "ccc.gz", .{ .term = "!" });
    try expectFound(&db, a, "ccc.gz", .{ .term = "0%_!" });
    try expectFound(&db, a, "", .{ .term = "a%c" });
    try expectFound(&db, a, "", .{ .term = "x' OR '1'='1" });
    // the extension is that of the public name
    try expectFound(&db, a, "aaa.png", .{ .ext = "PNG" });
    try expectFound(&db, a, "ccc.gz", .{ .ext = "gz" });
    try expectFound(&db, a, "", .{ .ext = "tar.gz" });
    try expectFound(&db, a, "", .{ .ext = "ng" });
    // both ends of a size count
    try expectFound(&db, a, "ccc.gz,bbb.txt,ddd.jpg", .{ .min_size = 200 });
    try expectFound(&db, a, "bbb.txt,aaa.png", .{ .max_size = 200 });
    try expectFound(&db, a, "bbb.txt", .{ .min_size = 200, .max_size = 200 });
    try expectFound(&db, a, "", .{ .min_size = 400, .max_size = 100 });
    try expectFound(&db, a, all, .{ .min_size = 0, .max_size = std.math.maxInt(u64) });
    // from is in, until is out; a row without a date is in no range
    const jan11: i64 = 1768089600;
    try expectFound(&db, a, "ccc.gz,bbb.txt", .{ .from = jan11 });
    try expectFound(&db, a, "aaa.png", .{ .until = jan11 });
    try expectFound(&db, a, "", .{ .from = jan11, .until = jan11 });
    // together, and paged
    try expectFound(&db, a, "aaa.png", .{ .term = "aaa", .ext = "png", .min_size = 100, .max_size = 100 });
    const second = try db.listUploads(a, 1, .{ .min_size = 200 }, 1, 1);
    try testing.expectEqual(@as(usize, 1), second.len);
    try testing.expectEqualStrings("bbb.txt", second[0].name);
    // the longest term that upload_filter.zig lets through, every byte of it escaped
    try expectFound(&db, a, "", .{ .term = &@as([255]u8, @splat('%')) });
}

test "preferences and API keys: exactly the grants of spec 2b" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const now = "2026-12-20 01:02:03";

    try testing.expect((try db.findPreferences(a, 1)) == null);
    try db.savePreferences(1, "Asia/Tokyo", 9, now);
    const saved = (try db.findPreferences(a, 1)).?;
    try testing.expectEqualStrings("Asia/Tokyo", saved.timezone);
    try testing.expectEqual(@as(i64, 9), saved.pagination_items);
    try db.savePreferences(1, "UTC", 4, now);
    try testing.expectEqualStrings("UTC", (try db.findPreferences(a, 1)).?.timezone);
    try db.savePreferences(1, "UTC", 4, now); // an unchanged save must not fail

    const key: [64]u8 = @splat('k');
    try db.updateApiKey(1, &key, now);
    try testing.expect((try db.findUserByApiKey(a, &key)) != null);
    try testing.expect((try db.findUserByApiKey(a, "KEY1")) == null);
    try testing.expectError(error.DuplicateName, db.updateApiKey(3, "KEY2", now));

    try testing.expectError(error.QueryFailed, db.execRaw("DELETE FROM preferences WHERE user_id = 1"));
    try testing.expectError(error.QueryFailed, db.execRaw("UPDATE users SET email = 'x@example.com' WHERE id = 1"));
}

test "preferences: of duplicate rows, the one updated last is read" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    // The older row first: without an order the server hands out rows as they were inserted.
    try root.execRaw("INSERT INTO preferences (user_id, timezone, pagination_items, updated_at) VALUES (1, 'Asia/Tokyo', 9, '2016-01-01 00:00:00')");
    try root.execRaw("INSERT INTO preferences (user_id, timezone, pagination_items, updated_at) VALUES (1, 'UTC', 4, '2020-01-01 00:00:00')");
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const read = (try db.findPreferences(arena_state.allocator(), 1)).?;
    try testing.expectEqualStrings("UTC", read.timezone);
    try testing.expectEqual(@as(i64, 4), read.pagination_items);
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
    try testing.expectError(error.QueryFailed, db.execRaw("UPDATE users SET email = 'x@example.com'"));
    try testing.expectError(error.QueryFailed, db.execRaw("INSERT INTO users (name, email, apikey, password, banned) VALUES ('n', 'n@example.com', 'KEYN', 'x', 1)"));
    try testing.expectError(error.QueryFailed, db.execRaw("DELETE FROM preferences"));
    try testing.expectError(error.QueryFailed, db.execRaw("DROP TABLE uploads"));
}

test "admin: accounts with their counts, the guards of spec 2c, and the foreign keys" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    try root.execRaw("INSERT INTO users (id, name, email, apikey, password, admin, enabled, banned, confirmed, created_at) VALUES " ++
        "(4, 'admin2', 'a2@example.com', 'KEY4', 'x', 1, 1, 0, 1, '2016-01-01 03:04:05'), " ++
        "(5, 'user', 'u@example.com', 'KEY5', 'x', 0, 1, 0, 1, NULL), " ++
        "(6, 'admin3', 'a3@example.com', 'KEY6', 'x', 1, 1, 0, 1, NULL)");
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const now = "2026-12-20 01:02:03";

    const uploads = [_]struct { u64, []const u8, u64 }{
        .{ 5, "five1.txt", 10 }, .{ 5, "five2.txt", 20 }, .{ 4, "four1.txt", 1 }, .{ 4, "four2.txt", 2 }, .{ 1, "one.txt", 4 },
    };
    for (uploads) |u| try db.insertUpload(.{ .user_id = u[0], .hash = "h", .name = u[1], .size = u[2], .original_name = u[1], .original_hash = u[1], .now = now });

    const both: model.AccountFilter = .{ .require_confirmed = true, .require_enabled = true };
    try testing.expectEqual(@as(u64, 5), try db.countAccounts(both)); // 3 is pending
    try testing.expectEqual(@as(u64, 6), try db.countAccounts(.{ .require_confirmed = false, .require_enabled = false }));
    const page = try db.listAccounts(a, both, 2, 2);
    try testing.expectEqual(@as(usize, 2), page.len);
    try testing.expectEqual(@as(u64, 4), page[0].id);
    try testing.expectEqual(@as(u64, 5), page[1].id);
    try testing.expectEqual(@as(?i64, 1451617445), page[0].created);
    try testing.expectEqualStrings("a2@example.com", page[0].email);
    try testing.expect(page[0].admin and page[0].enabled and page[0].confirmed and !page[0].banned);
    try testing.expectEqual(@as(?i64, null), page[1].created);
    try testing.expectEqual(@as(u64, 2), page[1].upload_count);
    try testing.expectEqual(@as(u64, 30), page[1].upload_bytes);
    const none = (try db.findAccount(a, 2)).?;
    try testing.expectEqual(@as(u64, 0), none.upload_count);
    try testing.expectEqual(@as(u64, 0), none.upload_bytes);
    try testing.expect((try db.findAccount(a, 3)) != null); // pending: the caller filters
    try testing.expect((try db.findAccount(a, 99)) == null);

    // ban and unban: never #1, never oneself, another admin only by #1
    try testing.expect(!try db.setBanned(4, 1, true, now));
    try testing.expect(!try db.setBanned(4, 4, true, now));
    try testing.expect(!try db.setBanned(4, 6, true, now));
    try testing.expect(!try db.setBanned(1, 1, true, now));
    try testing.expect(!(try db.findAccount(a, 1)).?.banned and !(try db.findAccount(a, 6)).?.banned);
    try testing.expect(try db.setBanned(4, 5, true, now));
    try testing.expect((try db.findAccount(a, 5)).?.banned);
    // The same again in a later second changes no row, though `updated_at` would differ.
    try testing.expect(!try db.setBanned(4, 5, true, "2026-12-20 01:02:04"));
    try testing.expect(try db.setBanned(4, 5, false, now));
    try testing.expect(try db.setBanned(1, 6, true, now));

    // an admin's deletion of a file
    const one = (try db.findUploadByName(a, 1, "one.txt")).?;
    try testing.expect(!try db.adminDeleteUpload(4, 1, one.id));
    const four1 = (try db.findUploadByName(a, 4, "four1.txt")).?;
    const four2 = (try db.findUploadByName(a, 4, "four2.txt")).?;
    try testing.expect(!try db.adminDeleteUpload(6, 4, four1.id)); // another admin
    try testing.expect(try db.adminDeleteUpload(4, 4, four1.id)); // one's own
    try testing.expect(try db.adminDeleteUpload(1, 4, four2.id)); // #1
    const five1 = (try db.findUploadByName(a, 5, "five1.txt")).?;
    try testing.expect(!try db.adminDeleteUpload(1, 4, five1.id)); // not that account's
    try testing.expect(try db.adminDeleteUpload(4, 5, five1.id));

    // deleting a user: the guard, then the cascade (zup has no DELETE on preferences)
    try db.savePreferences(5, "UTC", 6, now);
    try testing.expect(!try db.deleteUser(4, 1));
    try testing.expect(!try db.deleteUser(4, 4));
    try testing.expect(!try db.deleteUser(4, 6));
    try testing.expect(try db.deleteUser(4, 5));
    try testing.expect((try db.findAccount(a, 5)) == null);
    try testing.expect((try db.findPreferences(a, 5)) == null);
    try testing.expect((try db.findDownloadTarget(a, "five2.txt")) == null);
    try testing.expect((try db.findDownloadTarget(a, "one.txt")) != null);
    try testing.expect(!try db.deleteUser(1, 5));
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
    if (c.mysql_query(conn, "SELECT id FROM information_schema.processlist WHERE user = 'zup' AND command <> 'Killed'") != 0) return error.QueryFailed;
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

/// Two overlapping statements open (or reopen) both pooled connections.
fn openBoth(db: *mysql.Db) !void {
    const Worker = struct {
        fn run(d: *mysql.Db) void {
            d.execRaw("DO SLEEP(1)") catch {};
        }
    };
    var group: std.Io.Group = .init;
    var n: usize = 0;
    while (n < 2) : (n += 1) try group.concurrent(testing.io, Worker.run, .{db});
    try group.await(testing.io);
}

/// Both pooled connections open, then both cut on the server side.
fn cut(db: *mysql.Db) !void {
    try openBoth(db);
    try killZupConnections();
}

/// What a test does to the server itself, on a connection of its own that can hold rows locked.
const Server = struct {
    conn: *mysql.c.MYSQL,

    fn open() !Server {
        const c = mysql.c;
        const conn = c.mysql_init(null) orelse return error.ConnectFailed;
        errdefer c.mysql_close(conn);
        if (c.mysql_real_connect(conn, "127.0.0.1", "root", "zup-test-root", "upste", 13306, null, 0) == null) return error.ConnectFailed;
        return .{ .conn = conn };
    }

    fn close(s: Server) void {
        mysql.c.mysql_close(s.conn);
    }

    /// The first column of the first row; null when the statement gives no row.
    fn query(s: Server, sql: [*:0]const u8) !?u64 {
        const c = mysql.c;
        if (c.mysql_query(s.conn, sql) != 0) return error.QueryFailed;
        const res = c.mysql_store_result(s.conn) orelse return null;
        defer c.mysql_free_result(res);
        const row = c.mysql_fetch_row(res) orelse return null;
        return try std.fmt.parseInt(u64, std.mem.span(row[0].?), 10);
    }

    /// How many connections the server has been asked for since it started.
    fn connections(s: Server) !u64 {
        const c = mysql.c;
        if (c.mysql_query(s.conn, "SHOW GLOBAL STATUS LIKE 'Connections'") != 0) return error.QueryFailed;
        const res = c.mysql_store_result(s.conn) orelse return error.QueryFailed;
        defer c.mysql_free_result(res);
        const row = c.mysql_fetch_row(res) orelse return error.QueryFailed;
        return std.fmt.parseInt(u64, std.mem.span(row[1].?), 10);
    }

    /// Waits for a connection of `zup`, other than `other`, that is executing a statement.
    fn waitExecuting(s: Server, other: u64) !u64 {
        var buf: [192]u8 = undefined;
        const sql = try std.fmt.bufPrint(&buf, "SELECT id FROM information_schema.processlist " ++
            "WHERE user = 'zup' AND command = 'Execute' AND id <> {d} ORDER BY id DESC LIMIT 1\x00", .{other});
        for (0..500) |_| {
            if (try s.query(@ptrCast(sql.ptr))) |id| return id;
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.StatementNeverRan;
    }
};

const Change = *const fn (db: *mysql.Db) anyerror!bool;

fn runChangeOf(db: *mysql.Db, change: Change, out: *anyerror!bool) void {
    out.* = change(db);
}

/// Runs `change` while every row is locked and `meanwhile` is done but not committed. The client
/// gives up on the statement after its read timeout and retries; once the retry is waiting too,
/// `meanwhile` is committed. The answer is therefore the retry's, and the first attempt had been sent.
fn lostWhileRunning(server: Server, db: *mysql.Db, meanwhile: ?[*:0]const u8, change: Change) !bool {
    _ = try server.query("BEGIN");
    errdefer _ = server.query("ROLLBACK") catch {};
    _ = try server.query("SELECT id FROM users FORCE INDEX (PRIMARY) FOR UPDATE");
    _ = try server.query("SELECT id FROM uploads FORCE INDEX (PRIMARY) FOR UPDATE");
    if (meanwhile) |sql| _ = try server.query(sql);
    var result: anyerror!bool = error.NeverRan;
    var group: std.Io.Group = .init;
    errdefer group.cancel(testing.io);
    try group.concurrent(testing.io, runChangeOf, .{ db, change, &result });
    const first = try server.waitExecuting(0);
    _ = try server.waitExecuting(first);
    _ = try server.query("COMMIT");
    try group.await(testing.io);
    return result;
}

/// Accounts and uploads for the two tests below. 1: owner; 2: banned; 3: pending, unconfirmed;
/// 4 and 6: admins; 5: user; 7: pending, confirmed.
fn seedRetried(root: *mysql.Db) !void {
    try reset(root);
    try root.execRaw("INSERT INTO users (id, name, email, apikey, password, admin, enabled, banned, confirmed) VALUES " ++
        "(4, 'admin2', 'a2@example.com', 'KEY4', 'x', 1, 1, 0, 1), " ++
        "(5, 'user', 'u@example.com', 'KEY5', 'x', 0, 1, 0, 1), " ++
        "(6, 'admin3', 'a3@example.com', 'KEY6', 'x', 1, 1, 0, 1), " ++
        "(7, 'waiting', 'w@example.com', 'KEY7', 'x', 0, 0, 0, 1)");
    try root.execRaw("INSERT INTO uploads (id, user_id, hash, name, size, original_name, original_hash) VALUES " ++
        "(100, 5, 'h', 'a.txt', 1, 'a', 'a'), (101, 5, 'h', 'b.txt', 1, 'b', 'b'), " ++
        "(102, 5, 'h', 'c.txt', 1, 'c', 'c'), (103, 6, 'h', 'd.txt', 1, 'd', 'd')");
}

/// `cut`, and the connections the server has had by then.
fn cutAndCount(server: Server, db: *mysql.Db) !u64 {
    try cut(db);
    return server.connections();
}

test "a change that was lost before it was sent says what the retry did" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try seedRetried(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    const server = try Server.open();
    defer server.close();
    const none: u64 = 99_999_999;
    const now = "2026-12-20 01:02:03";

    // The row is as asked for, but this statement cannot have made it so. A call that was retried
    // has opened a connection of its own.
    var before: u64 = 0;
    before = try cutAndCount(server, &db);
    try testing.expect(!try db.deleteUpload(none, 5));
    try testing.expect(try server.connections() > before);
    before = try cutAndCount(server, &db);
    try testing.expect(!try db.adminDeleteUpload(4, 5, none));
    try testing.expect(try server.connections() > before);
    before = try cutAndCount(server, &db);
    try testing.expect(!try db.setBanned(4, 2, true, now));
    try testing.expect(try server.connections() > before);
    before = try cutAndCount(server, &db);
    try testing.expect(!try db.acceptUser(4, 5, false, now));
    try testing.expect(try server.connections() > before);
    before = try cutAndCount(server, &db);
    try testing.expect(!try db.rejectUser(4, none, false));
    try testing.expect(try server.connections() > before);
    before = try cutAndCount(server, &db);
    try testing.expect(!try db.deleteUser(4, none));
    try testing.expect(try server.connections() > before);

    before = try cutAndCount(server, &db);
    try testing.expect(try db.setBanned(4, 5, true, now));
    try testing.expect(try server.connections() > before);
}

test "a change that was lost while it ran counts as done when the row is as it would leave it" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try seedRetried(&root);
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
    const server = try Server.open();
    defer server.close();
    const at = "2026-12-20 01:02:03";

    const Case = struct { meanwhile: ?[*:0]const u8, done: bool, change: Change };
    const cases = [_]Case{
        // Refused by the statement's own rule, although the row may look done: never counted.
        .{
            .meanwhile = "UPDATE users SET banned = 1 WHERE id = 6",
            .done = false,
            .change = struct {
                fn f(d: *mysql.Db) anyerror!bool {
                    return d.setBanned(4, 6, true, at); // another admin only by #1
                }
            }.f,
        },
        .{ .meanwhile = null, .done = false, .change = struct {
            fn f(d: *mysql.Db) anyerror!bool {
                return d.acceptUser(4, 6, false, at);
            }
        }.f },
        .{ .meanwhile = null, .done = false, .change = struct {
            fn f(d: *mysql.Db) anyerror!bool {
                return d.rejectUser(4, 6, false);
            }
        }.f },
        .{ .meanwhile = null, .done = false, .change = struct {
            fn f(d: *mysql.Db) anyerror!bool {
                return d.deleteUser(4, 6);
            }
        }.f },
        .{
            .meanwhile = null,
            .done = false,
            .change = struct {
                fn f(d: *mysql.Db) anyerror!bool {
                    return d.deleteUpload(102, 6); // not the owner
                }
            }.f,
        },
        .{ .meanwhile = null, .done = false, .change = struct {
            fn f(d: *mysql.Db) anyerror!bool {
                return d.adminDeleteUpload(4, 6, 103);
            }
        }.f },
        // The row ended up as asked for: the first attempt may have done it.
        .{ .meanwhile = "DELETE FROM uploads WHERE id = 100", .done = true, .change = struct {
            fn f(d: *mysql.Db) anyerror!bool {
                return d.deleteUpload(100, 5);
            }
        }.f },
        .{ .meanwhile = "DELETE FROM uploads WHERE id = 101", .done = true, .change = struct {
            fn f(d: *mysql.Db) anyerror!bool {
                return d.adminDeleteUpload(4, 5, 101);
            }
        }.f },
        .{ .meanwhile = "UPDATE users SET banned = 1 WHERE id = 5", .done = true, .change = struct {
            fn f(d: *mysql.Db) anyerror!bool {
                return d.setBanned(4, 5, true, at);
            }
        }.f },
        .{ .meanwhile = "UPDATE users SET banned = 0 WHERE id = 5", .done = true, .change = struct {
            fn f(d: *mysql.Db) anyerror!bool {
                return d.setBanned(4, 5, false, at);
            }
        }.f },
        .{ .meanwhile = "UPDATE users SET enabled = 1 WHERE id = 7", .done = true, .change = struct {
            fn f(d: *mysql.Db) anyerror!bool {
                return d.acceptUser(4, 7, true, at);
            }
        }.f },
        .{ .meanwhile = "DELETE FROM users WHERE id = 3", .done = true, .change = struct {
            fn f(d: *mysql.Db) anyerror!bool {
                return d.rejectUser(4, 3, false);
            }
        }.f },
        .{ .meanwhile = "DELETE FROM users WHERE id = 5", .done = true, .change = struct {
            fn f(d: *mysql.Db) anyerror!bool {
                return d.deleteUser(4, 5);
            }
        }.f },
    };
    for (cases, 0..) |case, i| {
        const got = try lostWhileRunning(server, &db, case.meanwhile, case.change);
        testing.expectEqual(case.done, got) catch |err| {
            std.debug.print("case {d}\n", .{i});
            return err;
        };
    }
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

test "password_resets: one token per address, found by its hash, gone with the address" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const first: [64]u8 = @splat('1');
    const second: [64]u8 = @splat('2');
    const other: [64]u8 = @splat('3');
    try testing.expect((try db.findResetToken(a, &first)) == null);
    try db.replaceResetToken("o@example.com", &first, "2026-12-22 01:02:03");
    try db.replaceResetToken("b@example.com", &other, "2026-12-22 01:02:03");
    const found = (try db.findResetToken(a, &first)).?;
    try testing.expectEqualStrings("o@example.com", found.email);
    try testing.expectEqual(@as(i64, 1797901323), found.created); // the time as it was written, read as UTC

    // a new token takes the place of the old one of that address only
    try db.replaceResetToken("o@example.com", &second, "2026-12-22 02:00:00");
    try testing.expect((try db.findResetToken(a, &first)) == null);
    try testing.expect((try db.findResetToken(a, &second)) != null);
    try testing.expect((try db.findResetToken(a, &other)) != null);

    // utf8_bin: the address is matched exactly
    try db.deleteResetTokens("O@example.com");
    try testing.expect((try db.findResetToken(a, &second)) != null);
    try db.deleteResetTokens("o@example.com");
    try testing.expect((try db.findResetToken(a, &second)) == null);
    try testing.expect((try db.findResetToken(a, &other)) != null);

    // least privilege (spec 2d, section 12): rows come and go, none is changed
    try testing.expectError(error.QueryFailed, db.execRaw("UPDATE password_resets SET email = 'x@example.com'"));
}

test "users: a reset takes its token, writes the password and a new remember token together" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    try root.execRaw("UPDATE users SET remember_token = 'old' WHERE id IN (1, 2)");
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const hash = "$2y$10$.Os16OwYO6hly9lNKkns4.jrTGpjCc2LKjMezdvqxgUAMQpKXb1D6";
    const token: [64]u8 = @splat('r');
    const mine: [64]u8 = @splat('m');
    const spare: [64]u8 = @splat('s');
    const theirs: [64]u8 = @splat('t');
    const now = "2026-12-22 01:02:03";
    try db.replaceResetToken("o@example.com", &mine, now);
    try db.replaceResetToken("b@example.com", &theirs, now);
    // a token left from the PHP application's own resets goes with it
    try root.execRaw("INSERT INTO password_resets (email, token, created_at) VALUES ('o@example.com', 'legacy', NOW())");

    // not the address of that token, or no such token: nothing is written, nothing is taken
    try testing.expectError(error.TokenGone, db.resetPassword(1, "b@example.com", &mine, hash, &token, now));
    try testing.expectError(error.TokenGone, db.resetPassword(1, "o@example.com", &spare, hash, &token, now));
    try testing.expect(!std.mem.eql(u8, hash, (try db.findUserById(a, 1)).?.password));
    try testing.expect((try db.findResetToken(a, &mine)) != null);
    // the password column cannot take this, so the write fails after the token was taken: it is back
    const too_long: [300]u8 = @splat('x');
    try testing.expectError(error.QueryFailed, db.resetPassword(1, "o@example.com", &mine, &too_long, &token, now));
    try testing.expect((try db.findResetToken(a, &mine)) != null);
    try testing.expect((try db.findResetToken(a, "legacy")) != null);

    try db.resetPassword(1, "o@example.com", &mine, hash, &token, now);
    try testing.expectEqualStrings(hash, (try db.findUserById(a, 1)).?.password);
    // the token is spent, whoever else comes with it; the tokens of other addresses stay
    try testing.expect((try db.findResetToken(a, &mine)) == null);
    try testing.expect((try db.findResetToken(a, "legacy")) == null);
    try testing.expect((try db.findResetToken(a, &theirs)) != null);
    try testing.expectError(error.TokenGone, db.resetPassword(1, "o@example.com", &mine, hash, &token, now));
    // zup never reads the column: the rows tell through their names what it holds
    try root.execRaw("UPDATE users SET name = CONCAT(name, '-new') WHERE remember_token = REPEAT('r', 64)");
    try root.execRaw("UPDATE users SET name = CONCAT(name, '-old') WHERE remember_token = 'old'");
    try testing.expectEqualStrings("owner-new", (try db.findUserById(a, 1)).?.name);
    try testing.expectEqualStrings("banned-old", (try db.findUserById(a, 2)).?.name);
}

fn newUser(name: []const u8, email: []const u8, apikey: []const u8, code: []const u8, confirmation: bool, approval: bool) model.NewUser {
    return .{
        .name = name,
        .email = email,
        .apikey = apikey,
        .password = "$2y$10$.Os16OwYO6hly9lNKkns4.jrTGpjCc2LKjMezdvqxgUAMQpKXb1D6",
        .confirmation_code = code,
        .require_confirmation = confirmation,
        .require_approval = approval,
        .now = "2026-12-23 01:02:03",
    };
}

test "register: the first account is an admin, confirmed and enabled; later ones wait as the flags say" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    try root.execRaw("DELETE FROM users");
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const code1 = repeated("1", 32);
    const first = try db.register(newUser("first", "first@example.com", "KEYFIRST", code1, true, true));
    try testing.expect(first.first and first.enabled and first.confirmed);
    const row = (try db.findUserById(a, first.id)).?;
    try testing.expect(row.admin and row.enabled and row.confirmed and !row.banned);
    try testing.expect((try db.findUserByCode(a, code1)) == null); // confirmed: no code is kept

    const code2 = repeated("2", 32);
    const second = try db.register(newUser("second", "second@example.com", "KEYSECOND", code2, true, true));
    try testing.expect(!second.first and !second.enabled and !second.confirmed);
    const waiting = (try db.findUserByCode(a, code2)).?;
    try testing.expectEqualStrings("second", waiting.name);
    try testing.expect(!waiting.admin and !waiting.enabled and !waiting.confirmed);

    // nothing wanted: confirmed and enabled at once, and no code kept
    const code3 = repeated("3", 32);
    const third = try db.register(newUser("third", "third@example.com", "KEYTHIRD", code3, false, false));
    try testing.expect(!third.first and third.enabled and third.confirmed);
    try testing.expect((try db.findUserByCode(a, code3)) == null);
    // only the approval wanted
    const fourth = try db.register(newUser("fourth", "fourth@example.com", "KEYFOURTH", repeated("4", 32), false, true));
    try testing.expect(fourth.confirmed and !fourth.enabled);

    // the preferences row comes with it, with the defaults
    const prefs = (try db.findPreferences(a, second.id)).?;
    try testing.expectEqualStrings("UTC", prefs.timezone);
    try testing.expectEqual(@as(i64, 6), prefs.pagination_items);
}

test "register: a taken name, address or key is DuplicateName and leaves nothing behind" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();

    try testing.expectError(error.DuplicateName, db.register(newUser("owner", "new@example.com", "KEYNEW1", repeated("5", 32), true, true)));
    try testing.expectError(error.DuplicateName, db.register(newUser("new", "o@example.com", "KEYNEW2", repeated("5", 32), true, true)));
    try testing.expectError(error.DuplicateName, db.register(newUser("new", "new@example.com", "KEY1", repeated("5", 32), true, true)));
    try testing.expect(!try db.nameTaken("new"));
    try testing.expect(!try db.emailTaken("new@example.com"));
    // utf8_bin: names and addresses are matched exactly
    try testing.expect(try db.nameTaken("owner"));
    try testing.expect(!try db.nameTaken("Owner"));
    try testing.expect(try db.emailTaken("o@example.com"));
    try testing.expect(!try db.emailTaken("O@example.com"));
    try testing.expect(!try db.codeTaken(repeated("5", 32)));
    _ = try db.register(newUser("new", "new@example.com", "KEYNEW", repeated("5", 32), true, true));
    try testing.expect(try db.codeTaken(repeated("5", 32)));
    try testing.expect(!try db.codeTaken(repeated("6", 32)));
}

test "confirm: the code is used once, and only the matching row changes" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const code = repeated("A", 32);
    const made = try db.register(newUser("later", "later@example.com", "KEYLATER", code, true, true));
    const other = try db.register(newUser("other", "other@example.com", "KEYOTHER", repeated("B", 32), true, true));
    try testing.expect(!try db.confirmUser(made.id, repeated("a", 32), "2026-12-23 02:00:00")); // utf8_bin: not the same code
    try testing.expect(!try db.confirmUser(other.id, code, "2026-12-23 02:00:00")); // another account's id
    try testing.expect(try db.confirmUser(made.id, code, "2026-12-23 02:00:00"));
    try testing.expect(!try db.confirmUser(made.id, code, "2026-12-23 02:00:00")); // the second press
    const row = (try db.findUserById(a, made.id)).?;
    try testing.expect(row.confirmed and !row.enabled);
    try testing.expect((try db.findUserByCode(a, code)) == null);
    try testing.expect(!(try db.findUserById(a, other.id)).?.confirmed);
}

/// Two registrations into an empty `users` at once, `rounds` times: whoever gets in, exactly one of them is
/// an admin. (One of the two may lose to a deadlock: the person registers again from the error page.)
fn raceForAdmins(root: *mysql.Db, rounds: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const Racer = struct {
        fn run(d: *mysql.Db, name: []const u8, email: []const u8, key: []const u8, code: []const u8, ready: *std.atomic.Value(u8)) void {
            // Both are here before either goes on.
            _ = ready.fetchAdd(1, .acq_rel);
            while (ready.load(.acquire) < 2) std.atomic.spinLoopHint();
            _ = d.register(newUser(name, email, key, code, true, true)) catch return;
        }
    };

    // The connections are made after the server's default was set: two pooled connections, one per racer.
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    for (0..rounds) |_| {
        try root.execRaw("DELETE FROM users");
        var ready: std.atomic.Value(u8) = .init(0);
        var group: std.Io.Group = .init;
        try group.concurrent(testing.io, Racer.run, .{ &db, "ra", "ra@example.com", "KEYRA", repeated("7", 32), &ready });
        try group.concurrent(testing.io, Racer.run, .{ &db, "rb", "rb@example.com", "KEYRB", repeated("8", 32), &ready });
        try group.await(testing.io);
        const rows = try db.listAccounts(a, .{ .require_confirmed = false, .require_enabled = false }, 10, 0);
        var admins: usize = 0;
        for (rows) |r| {
            if (r.admin) admins += 1;
        }
        try testing.expect(rows.len >= 1); // someone got in
        try testing.expectEqual(@as(usize, 1), admins); // and the first one is the admin
    }
}

/// The default isolation level of new connections. The variable is `transaction_isolation` (MySQL, MariaDB 11.1
/// and later) or `tx_isolation` (older MariaDB).
fn setServerIsolation(root: *mysql.Db, level: []const u8) !void {
    var buf: [96]u8 = undefined;
    root.execRaw(try std.fmt.bufPrint(&buf, "SET GLOBAL transaction_isolation = '{s}'", .{level})) catch {
        try root.execRaw(try std.fmt.bufPrint(&buf, "SET GLOBAL tx_isolation = '{s}'", .{level}));
    };
}

test "register: two posts into an empty table never make two admins" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    try raceForAdmins(&root, 20);
}

test "register: the first-user rule also holds on a server that defaults to READ COMMITTED" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    try setServerIsolation(&root, "READ-COMMITTED");
    defer setServerIsolation(&root, "REPEATABLE-READ") catch {};
    try raceForAdmins(&root, 40);
}

test "register: the first account is number 1 even when failed attempts used up numbers" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    try root.execRaw("DELETE FROM users");
    // InnoDB does not give a number back when a transaction rolls back: the next one is 50 here.
    try root.execRaw("ALTER TABLE users AUTO_INCREMENT = 50");
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    const first = try db.register(newUser("first", "first@example.com", "KEYFIRST", repeated("1", 32), true, true));
    try testing.expect(first.first);
    try testing.expectEqual(@as(u64, 1), first.id); // the rules of 2c and 2d are keyed on "number 1"
    const second = try db.register(newUser("second", "second@example.com", "KEYSECOND", repeated("2", 32), true, true));
    try testing.expect(!second.first and second.id > 1);
}

test "register: the columns granted are the only ones zup may write when it makes an account" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    try testing.expectError(error.QueryFailed, db.execRaw("INSERT INTO users (name, email, apikey, password, banned) VALUES ('n', 'n@example.com', 'KEYN', 'x', 1)"));
    try testing.expectError(error.QueryFailed, db.execRaw("INSERT INTO users (name, email, apikey, password, remember_token) VALUES ('n', 'n@example.com', 'KEYN', 'x', 'r')"));
    try testing.expectError(error.QueryFailed, db.execRaw("UPDATE users SET admin = 1 WHERE id = 2"));
    try testing.expectError(error.QueryFailed, db.execRaw("UPDATE users SET banned = 0, email = 'x@example.com' WHERE id = 2"));
}

/// #20 waits for approval, #21 has not confirmed its address, #22 waits but is banned, #23 is approved,
/// #24 is an admin who waits, #25 is an admin (not the owner) who may answer requests.
fn seedRequests(root: *mysql.Db) !void {
    try reset(root);
    try root.execRaw("INSERT INTO users (id, name, email, apikey, password, admin, enabled, banned, confirmed) VALUES " ++
        "(20, 'wait', 'w@example.com', 'KEY20', 'x', 0, 0, 0, 1), " ++
        "(21, 'unconfirmed', 'u@example.com', 'KEY21', 'x', 0, 0, 0, 0), " ++
        "(22, 'bannedwait', 'bw@example.com', 'KEY22', 'x', 0, 0, 1, 1), " ++
        "(23, 'approved', 'a@example.com', 'KEY23', 'x', 0, 1, 0, 1), " ++
        "(24, 'adminwait', 'aw@example.com', 'KEY24', 'x', 1, 0, 0, 1), " ++
        "(25, 'admin2', 'a2@example.com', 'KEY25', 'x', 1, 1, 0, 1)");
    try root.execRaw("INSERT INTO preferences (user_id, timezone, pagination_items) VALUES (20, 'UTC', 6), (24, 'UTC', 6)");
}

fn idsOf(rows: []const model.Account, buf: []u64) []const u64 {
    for (rows, 0..) |r, i| buf[i] = r.id;
    return buf[0..rows.len];
}

test "requests: the waiting, confirmed when that is required, oldest first, paged" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try seedRequests(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [8]u64 = undefined;

    try testing.expectEqual(@as(u64, 2), try db.countRequests(true)); // 20 and 24; 3 (reset's) has not confirmed
    try testing.expectEqual(@as(u64, 4), try db.countRequests(false)); // and 3 and 21; 22 is banned
    try testing.expectEqualSlices(u64, &.{ 20, 24 }, idsOf(try db.listRequests(a, true, 10, 0), &buf));
    try testing.expectEqualSlices(u64, &.{ 3, 20, 21, 24 }, idsOf(try db.listRequests(a, false, 10, 0), &buf));
    try testing.expectEqualSlices(u64, &.{24}, idsOf(try db.listRequests(a, true, 1, 1), &buf));
    try testing.expectEqualSlices(u64, &.{}, idsOf(try db.listRequests(a, true, 1, 2), &buf));
}

test "requests: accept is one conditional UPDATE with the rules of 2c" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try seedRequests(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const now = "2026-12-23 03:00:00";

    try testing.expect(!try db.acceptUser(25, 24, true, now)); // an admin, and 25 is not the owner
    try testing.expect(!try db.acceptUser(25, 22, true, now)); // banned
    try testing.expect(!try db.acceptUser(25, 21, true, now)); // its address is not confirmed
    try testing.expect(!try db.acceptUser(25, 23, true, now)); // already approved
    try testing.expect(!try db.acceptUser(25, 1, true, now)); // never #1
    try testing.expect(!try db.acceptUser(25, 99, true, now)); // not there
    try testing.expect(!(try db.findUserById(a, 24)).?.enabled);
    try testing.expect(try db.acceptUser(25, 20, true, now));
    try testing.expect(!try db.acceptUser(25, 20, true, now)); // the second press
    try testing.expect((try db.findUserById(a, 20)).?.enabled);
    try testing.expect(try db.acceptUser(1, 24, true, now)); // the owner may accept an admin
    try testing.expect((try db.findUserById(a, 24)).?.enabled);
    // without the need for a confirmed address, 21 may be approved
    try testing.expect(try db.acceptUser(25, 21, false, now));
    // and nothing but `enabled` and the time changed
    const row = (try db.findUserById(a, 21)).?;
    try testing.expect(!row.confirmed and !row.admin and !row.banned);
}

test "requests: reject is one conditional DELETE, and the preferences row goes with it" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try seedRequests(&root);
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try testing.expect(!try db.rejectUser(25, 24, true)); // an admin, and 25 is not the owner
    try testing.expect(!try db.rejectUser(25, 23, true)); // approved: not a request
    try testing.expect(!try db.rejectUser(25, 22, true)); // banned
    try testing.expect(!try db.rejectUser(25, 21, true)); // not confirmed
    try testing.expect(!try db.rejectUser(25, 25, true)); // oneself
    try testing.expect(!try db.rejectUser(25, 1, true));
    try testing.expect((try db.findUserById(a, 24)) != null and (try db.findUserById(a, 23)) != null);
    try testing.expect((try db.findPreferences(a, 20)) != null);
    try testing.expect(try db.rejectUser(25, 20, true));
    try testing.expect(!try db.rejectUser(25, 20, true));
    try testing.expect((try db.findUserById(a, 20)) == null);
    try testing.expect((try db.findPreferences(a, 20)) == null);
    try testing.expect(try db.rejectUser(1, 24, true));
    try testing.expect((try db.findUserById(a, 24)) == null);
}
