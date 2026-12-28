//! POST /api/upload. See spec section 7.2.
//!
//! Generic over `db` (duck-typed, see fake_db.zig for the full interface) and
//! `rng` (anything with `random(buf)`; std.Io qualifies), so the whole flow is
//! testable without MySQL or a network.
const std = @import("std");
const Io = std.Io;
const audit = @import("audit.zig");
const Config = @import("config.zig").Config;
const format = @import("format.zig");
const json = @import("json.zig");
const model = @import("model.zig");
const multipart = @import("multipart.zig");
const names = @import("names.zig");
const slug = @import("slug.zig");
const storage = @import("storage.zig");
const storage_path = @import("storage_path.zig");

const log = std.log.scoped(.zup);

pub const Reply = struct {
    status: u16,
    /// JSON text, allocated from the request arena.
    body: []const u8,
    /// Why the sender was refused.
    refused: ?audit.Reason = null,
    /// The public name the answer gives.
    file: ?[]const u8 = null,
};

pub const Request = struct {
    /// `key` from the query string (the multipart `key` field wins over it).
    query_key: ?[]const u8,
    /// Request Host header and scheme, used to build delete_url.
    host: []const u8,
    scheme: []const u8,
    /// Current UTC time as `Y-m-d H:i:s`.
    now: []const u8,
};

const File = union(enum) {
    none,
    too_large,
    stored: struct { temp: []const u8, sha1: storage.Sha1Hex, size: u64, original_name: []const u8 },
};

fn errReply(arena: std.mem.Allocator, status: u16, message: []const u8) !Reply {
    return .{ .status = status, .body = try json.errorArray(arena, message) };
}

fn refuseReply(arena: std.mem.Allocator, status: u16, message: []const u8, why: audit.Reason) !Reply {
    var r = try errReply(arena, status, message);
    r.refused = why;
    return r;
}

pub fn limitMessage(arena: std.mem.Allocator, comptime before: []const u8, limit: u64, comptime after: []const u8) ![]const u8 {
    var buf: [48]u8 = undefined;
    const human = try format.formatBytes(&buf, limit);
    return std.fmt.allocPrint(arena, before ++ "{s}" ++ after, .{human});
}

/// Handles one upload. `account` is set to the key's account as soon as the key has named one, so
/// the caller has it also when this fails. Unexpected failures (DB, filesystem) are returned as
/// errors for the caller to turn into a generic 500.
pub fn handle(
    arena: std.mem.Allocator,
    io: Io,
    rng: anytype,
    cfg: *const Config,
    db: anytype,
    root: Io.Dir,
    parser: *multipart.Parser,
    req: Request,
    account: *?u64,
) !Reply {
    var key: ?[]const u8 = req.query_key;
    var file: File = .none;
    var seen_file = false;
    var placed = false;
    defer if (!placed) switch (file) {
        .stored => |s| storage.discard(io, root, s.temp),
        else => {},
    };

    // ---- parse the body (any part order) ------------------------------------
    var header_buf: [2048]u8 = undefined; // a 255-character name of 4-byte characters is ~1020 bytes
    var key_buf: [256]u8 = undefined;
    while (try parser.next(&header_buf)) |part| {
        if (std.mem.eql(u8, part.name, "key")) {
            const v = parser.readField(&key_buf) catch |e| switch (e) {
                error.PartTooLarge => return refuseReply(arena, 401, "invalid_api_key", .invalid_api_key),
                else => return e,
            };
            key = try arena.dupe(u8, v);
        } else if (std.mem.eql(u8, part.name, "file") and part.filename != null and !seen_file) {
            seen_file = true;
            const original_name = try arena.dupe(u8, names.baseName(part.filename.?));
            var tmp_buf: [storage.tmp_dir.len + 1 + 16]u8 = undefined;
            const temp = try arena.dupe(u8, storage.tempName(rng, &tmp_buf));
            // uPste rejects size >= limit, so the largest accepted size is limit - 1.
            const max_accepted = cfg.per_upload_limit -| 1;
            if (storage.storeStream(io, root, temp, parser, max_accepted)) |s| {
                file = .{ .stored = .{ .temp = temp, .sha1 = s.sha1, .size = s.size, .original_name = original_name } };
            } else |e| switch (e) {
                error.TooLarge => file = .too_large,
                else => return e,
            }
        }
    }

    // ---- authentication (same order as uPste's ApiAuthenticate) ----------------
    const k = key orelse return refuseReply(arena, 401, "missing_api_key", .missing_api_key);
    const user = (try db.findUserByApiKey(arena, k)) orelse return refuseReply(arena, 401, "invalid_api_key", .invalid_api_key);
    account.* = user.id;
    if (cfg.require_email_verification and !user.confirmed) return refuseReply(arena, 401, "email_not_confirmed", .not_confirmed);
    if (cfg.require_user_approval and !user.enabled) return refuseReply(arena, 401, "account_not_approved", .not_approved);
    if (user.banned) return refuseReply(arena, 401, "user_banned", .banned);

    // ---- upload checks (same order as UploadController::post) ------------------
    const stored = switch (file) {
        .none => return errReply(arena, 400, "You didn't supply a file to upload."),
        .too_large => return errReply(arena, 413, try limitMessage(arena, "This file exceeds the max upload size of ", cfg.per_upload_limit, ".")),
        .stored => |s| s,
    };
    if (!names.isStorableOriginalName(stored.original_name)) {
        return errReply(arena, 400, "The file you're trying to upload isn't a valid form upload.");
    }
    // The legacy columns are utf8 (3 bytes per character): 4-byte characters would be rejected.
    const original_name = try names.replaceNonBmp(arena, stored.original_name);
    if (cfg.user_storage_quota > 0 and !user.isPrivileged()) {
        const used = try db.sumUserUploadSize(user.id);
        if (used +| stored.size >= cfg.user_storage_quota) return quotaReply(arena, cfg);
    }

    // ---- duplicate of an earlier upload by the same user ----------------------
    // Reuse it only when its file is still there; a row without a file (an
    // orphan) must not be handed out again, upload as new instead.
    if (try db.findUploadByOriginalHash(arena, user.id, &stored.sha1)) |existing| reuse: {
        var epath: [160]u8 = undefined;
        const erel = storage_path.relativePath(&epath, user.id, existing.name) catch break :reuse;
        if (!names.isValidName(existing.name) or !storage.exists(io, root, erel)) break :reuse;
        if (!std.mem.eql(u8, existing.original_name, original_name)) {
            try db.updateOriginalName(existing.id, original_name, req.now);
        }
        return success(arena, cfg, req, existing.name);
    }

    // ---- remove the metadata of a JPEG or PNG (spec 3a, section 3.1) -------------
    // The row keeps the hash of what was received (`original_hash`, for the duplicate check above)
    // and the hash and size of what is stored.
    var kept: storage.Stored = .{ .sha1 = stored.sha1, .size = stored.size };
    var final_temp = stored.temp;
    if (cfg.strip_exif) {
        const clean_temp = try std.fmt.allocPrint(arena, "{s}.clean", .{stored.temp});
        const copy = storage.stripCopy(io, arena, root, stored.temp, clean_temp) catch |e| switch (e) {
            error.MalformedImage => return errReply(arena, 400, "The file you're trying to upload isn't a valid image."),
            else => return e,
        };
        if (copy) |c| {
            storage.discard(io, root, stored.temp);
            // From here the copy is the temp file the cleanup above removes on a later failure.
            file = .{ .stored = .{ .temp = clean_temp, .sha1 = c.sha1, .size = c.size, .original_name = stored.original_name } };
            kept = c;
            final_temp = clean_temp;
        }
    }

    // ---- reserve a unique name, then move the file into place -------------------
    const ext = names.sanitizeExt(names.extensionOf(original_name));
    var name_buf: [names.max_name_len]u8 = undefined;
    var len = cfg.slug_length;
    // Set once the row exists; any later failure removes it again.
    var inserted: ?[]const u8 = null;
    errdefer if (inserted) |n| db.deleteUploadByName(n) catch |e| {
        log.warn("could not roll back upload row {s}: {s}", .{ n, @errorName(e) });
    };
    const candidate: []const u8 = while (true) {
        const c = slug.makeName(&name_buf, rng, len, ext) catch |e| switch (e) {
            error.NameTooLong => return error.NameSpaceExhausted,
        };
        db.insertUpload(.{
            .user_id = user.id,
            .hash = &kept.sha1,
            .name = c,
            .size = kept.size,
            .original_name = original_name,
            .original_hash = &stored.sha1,
            .now = req.now,
        }) catch |e| {
            if (e == error.DuplicateName) {
                len += 1;
                continue;
            }
            return e;
        };
        inserted = c;
        break c;
    };

    // Uploads running beside this one passed the check above on the same total. Count again with this
    // one recorded: of any two, the later count sees both, so what is kept stays under the quota. (Near
    // the quota this can turn away both; either can be sent again.)
    if (cfg.user_storage_quota > 0 and !user.isPrivileged()) {
        if (try db.sumUserUploadSize(user.id) >= cfg.user_storage_quota) {
            try db.deleteUploadByName(candidate);
            inserted = null;
            return quotaReply(arena, cfg);
        }
    }

    var path_buf: [160]u8 = undefined;
    const rel = try storage_path.relativePath(&path_buf, user.id, candidate);
    const name = try arena.dupe(u8, candidate);
    // Everything that can fail except placing the file happens before it.
    const reply = try success(arena, cfg, req, name);
    try storage.place(io, root, final_temp, rel);
    placed = true;
    // A deletion between the insert and here found no file to remove: look again, or the file
    // stays without a row. A deletion that commits after this look removes the file itself.
    if (db.findUploadByName(arena, user.id, name)) |row| {
        if (row == null) root.deleteFile(io, rel) catch |e| log.warn("could not remove {s}, deleted while it was stored: {s}", .{ rel, @errorName(e) });
    } else |e| log.warn("could not look up {s} again: {s}", .{ name, @errorName(e) });
    return reply;
}

fn quotaReply(arena: std.mem.Allocator, cfg: *const Config) !Reply {
    return refuseReply(arena, 403, try limitMessage(arena, "You have reached the per-user storage quota of ", cfg.user_storage_quota, "."), .quota);
}

fn success(arena: std.mem.Allocator, cfg: *const Config, req: Request, name: []const u8) !Reply {
    const url = try std.fmt.allocPrint(arena, "{s}{s}", .{ cfg.upload_url, name });
    const delete_url = try std.fmt.allocPrint(arena, "{s}://{s}/u/uploads/{s}/delete", .{ req.scheme, req.host, name });
    return .{ .status = 201, .body = try json.uploadResult(arena, url, delete_url), .file = name };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;
const FakeDb = @import("fake_db.zig").FakeDb;

const FakeRng = struct {
    byte: u8 = 0,
    pub fn random(self: *FakeRng, out: []u8) void {
        @memset(out, self.byte);
    }
};

fn testConfig() Config {
    return .{
        .db_host = "",
        .db_port = 3306,
        .db_database = "",
        .db_username = "",
        .db_password = "",
        .upload_url = "https://a.example.com/",
        .upload_host = "a.example.com",
        .slug_length = 3,
        .per_upload_limit = 20_000_000,
        .user_storage_quota = 0,
        .require_user_approval = true,
        .require_email_verification = false,
        .sendfile = .none,
        .storage_path = "",
        .listen_host = "127.0.0.1",
        .listen_port = 0,
    };
}

const good_user: model.User = .{ .id = 7, .admin = false, .enabled = true, .banned = false, .confirmed = true };

fn body(comptime first: []const u8, comptime second: []const u8) []const u8 {
    return first ++ second ++ "--XB--\r\n";
}
const key_part = "--XB\r\nContent-Disposition: form-data; name=\"key\"\r\n\r\nK1\r\n";
fn filePart(comptime filename: []const u8, comptime data: []const u8) []const u8 {
    return "--XB\r\nContent-Disposition: form-data; name=\"file\"; filename=\"" ++ filename ++ "\"\r\n\r\n" ++ data ++ "\r\n";
}

const Harness = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    db: FakeDb,
    cfg: Config,
    rng: FakeRng = .{},
    /// What the last `run` said about its sender.
    account: ?u64 = null,

    fn init() !*Harness {
        const h = try testing.allocator.create(Harness);
        h.* = .{
            .arena_state = std.heap.ArenaAllocator.init(testing.allocator),
            .tmp = testing.tmpDir(.{}),
            .db = FakeDb.init(testing.allocator),
            .cfg = testConfig(),
        };
        try h.db.addUser("K1", good_user);
        return h;
    }
    fn deinit(h: *Harness) void {
        h.db.deinit();
        h.tmp.cleanup();
        h.arena_state.deinit();
        testing.allocator.destroy(h);
    }
    fn run(h: *Harness, raw: []const u8, query_key: ?[]const u8) !Reply {
        var r: Io.Reader = .fixed(raw);
        var parser = multipart.Parser.init(&r, "XB", .{});
        h.account = null;
        return handle(h.arena_state.allocator(), testing.io, &h.rng, &h.cfg, &h.db, h.tmp.dir, &parser, .{
            .query_key = query_key,
            .host = "u.example.com",
            .scheme = "https",
            .now = "2026-12-18 00:00:00",
        }, &h.account);
    }
    fn tmpIsEmpty(h: *Harness) !bool {
        var d = h.tmp.dir.openDir(testing.io, "tmp", .{ .iterate = true }) catch return true;
        defer d.close(testing.io);
        var it = d.iterate();
        return (try it.next(testing.io)) == null;
    }
};

test "success: row inserted, file placed, 201 with urls" {
    const h = try Harness.init();
    defer h.deinit();
    const reply = try h.run(comptime body(key_part, filePart("My Photo.PNG", "PNGDATA")), null);
    try testing.expectEqual(@as(u16, 201), reply.status);
    try testing.expectEqualStrings(
        "{\"url\":\"https://a.example.com/AAA.PNG\",\"delete_url\":\"https://u.example.com/u/uploads/AAA.PNG/delete\"}",
        reply.body,
    );
    try testing.expectEqual(@as(usize, 1), h.db.uploads.items.len);
    const row = h.db.uploads.items[0];
    try testing.expectEqual(@as(u64, 7), row.user_id);
    try testing.expectEqual(@as(u64, 7), row.size);
    try testing.expectEqualStrings("My Photo.PNG", row.original_name);

    var path_buf: [160]u8 = undefined;
    const rel = try storage_path.relativePath(&path_buf, 7, "AAA.PNG");
    var f = try h.tmp.dir.openFile(testing.io, rel, .{});
    defer f.close(testing.io);
    var rb: [16]u8 = undefined;
    var fr = f.reader(testing.io, &rb);
    var out: [16]u8 = undefined;
    const n = try fr.interface.readSliceShort(&out);
    try testing.expectEqualStrings("PNGDATA", out[0..n]);
    try testing.expect(try h.tmpIsEmpty());
}

test "deleted while it was being stored: no file is left without a row" {
    const h = try Harness.init();
    defer h.deinit();
    h.db.delete_after_insert = true;
    const reply = try h.run(comptime body(key_part, filePart("a.txt", "x")), null);
    try testing.expectEqual(@as(u16, 201), reply.status);
    var path_buf: [160]u8 = undefined;
    try testing.expect(!storage.exists(testing.io, h.tmp.dir, try storage_path.relativePath(&path_buf, 7, "AAA.txt")));
    try testing.expect(try h.tmpIsEmpty());
}

test "the second look failing does not fail the upload" {
    const h = try Harness.init();
    defer h.deinit();
    h.db.fail_find_upload_by_name = true;
    const reply = try h.run(comptime body(key_part, filePart("a.txt", "x")), null);
    try testing.expectEqual(@as(u16, 201), reply.status);
    var path_buf: [160]u8 = undefined;
    try testing.expect(storage.exists(testing.io, h.tmp.dir, try storage_path.relativePath(&path_buf, 7, "AAA.txt")));
}

test "authentication failures use the uPste codes and leave nothing behind" {
    const h = try Harness.init();
    defer h.deinit();
    const f = comptime filePart("a.txt", "x");

    var r = try h.run(comptime "--XB\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\n1\r\n" ++ f ++ "--XB--\r\n", null);
    try testing.expectEqual(@as(u16, 401), r.status);
    try testing.expectEqualStrings("[\"missing_api_key\"]", r.body);

    r = try h.run(comptime "--XB\r\nContent-Disposition: form-data; name=\"key\"\r\n\r\nnope\r\n" ++ f ++ "--XB--\r\n", null);
    try testing.expectEqualStrings("[\"invalid_api_key\"]", r.body);

    try h.db.addUser("K2", .{ .id = 8, .admin = false, .enabled = false, .banned = false, .confirmed = true });
    r = try h.run(comptime "--XB\r\nContent-Disposition: form-data; name=\"key\"\r\n\r\nK2\r\n" ++ f ++ "--XB--\r\n", null);
    try testing.expectEqualStrings("[\"account_not_approved\"]", r.body);
    try testing.expectEqual(audit.Reason.not_approved, r.refused.?);
    try testing.expectEqual(@as(?u64, 8), h.account);

    try h.db.addUser("K3", .{ .id = 9, .admin = false, .enabled = true, .banned = true, .confirmed = true });
    r = try h.run(comptime "--XB\r\nContent-Disposition: form-data; name=\"key\"\r\n\r\nK3\r\n" ++ f ++ "--XB--\r\n", null);
    try testing.expectEqualStrings("[\"user_banned\"]", r.body);
    try testing.expectEqual(audit.Reason.banned, r.refused.?);
    try testing.expectEqual(@as(?u64, 9), h.account);

    h.cfg.require_email_verification = true;
    try h.db.addUser("K4", .{ .id = 10, .admin = false, .enabled = true, .banned = false, .confirmed = false });
    r = try h.run(comptime "--XB\r\nContent-Disposition: form-data; name=\"key\"\r\n\r\nK4\r\n" ++ f ++ "--XB--\r\n", null);
    try testing.expectEqualStrings("[\"email_not_confirmed\"]", r.body);
    try testing.expectEqual(audit.Reason.not_confirmed, r.refused.?);
    try testing.expectEqual(@as(?u64, 10), h.account);

    try testing.expectEqual(@as(usize, 0), h.db.uploads.items.len);
    try testing.expect(try h.tmpIsEmpty());
}

test "key may come from the query string or after the file part" {
    const h = try Harness.init();
    defer h.deinit();
    var r = try h.run(comptime "" ++ filePart("a.txt", "x") ++ "--XB--\r\n", "K1");
    try testing.expectEqual(@as(u16, 201), r.status);
    r = try h.run(comptime filePart("b.txt", "y") ++ key_part ++ "--XB--\r\n", null);
    try testing.expectEqual(@as(u16, 201), r.status);
    try testing.expectEqual(@as(usize, 2), h.db.uploads.items.len);
}

test "missing file part is 400 with the uPste message" {
    const h = try Harness.init();
    defer h.deinit();
    const r = try h.run(comptime key_part ++ "--XB--\r\n", null);
    try testing.expectEqual(@as(u16, 400), r.status);
    try testing.expectEqualStrings("[\"You didn't supply a file to upload.\"]", r.body);
}

test "size >= PER_UPLOAD_LIMIT is 413 and the temp file is removed" {
    const h = try Harness.init();
    defer h.deinit();
    h.cfg.per_upload_limit = 5_000_000; // keep the message short: "5 MB"
    // exactly at the limit is refused; we shrink the limit to 5 bytes for the data
    h.cfg.per_upload_limit = 5;
    const r = try h.run(comptime body(key_part, filePart("a.bin", "12345")), null);
    try testing.expectEqual(@as(u16, 413), r.status);
    try testing.expectEqualStrings("[\"This file exceeds the max upload size of 5 B.\"]", r.body);
    try testing.expect(try h.tmpIsEmpty());
    const ok = try h.run(comptime body(key_part, filePart("a.bin", "1234")), null);
    try testing.expectEqual(@as(u16, 201), ok.status);
}

test "quota: reached is 403, privileged users are exempt" {
    const h = try Harness.init();
    defer h.deinit();
    h.cfg.user_storage_quota = 10;
    try h.db.seedUpload(7, "old.txt", 6, "old.txt", "deadbeef");
    var r = try h.run(comptime body(key_part, filePart("a.txt", "1234")), null);
    try testing.expectEqual(@as(u16, 403), r.status); // 6 + 4 >= 10
    try testing.expectEqual(audit.Reason.quota, r.refused.?);
    try testing.expectEqual(@as(?u64, 7), h.account);
    try testing.expectEqualStrings("[\"You have reached the per-user storage quota of 10 B.\"]", r.body);
    r = try h.run(comptime body(key_part, filePart("a.txt", "123")), null);
    try testing.expectEqual(@as(u16, 201), r.status); // 6 + 3 < 10

    h.db.users.items[0].user.admin = true;
    r = try h.run(comptime body(key_part, filePart("big.txt", "123456789012")), null);
    try testing.expectEqual(@as(u16, 201), r.status);
}

test "quota: an upload that another one overtook between the check and the insert is taken back" {
    const h = try Harness.init();
    defer h.deinit();
    h.cfg.user_storage_quota = 10;
    h.db.racing_upload_once = 6; // 0 + 4 < 10 at the check, 6 + 4 >= 10 once both are recorded
    const r = try h.run(comptime body(key_part, filePart("a.txt", "1234")), null);
    try testing.expectEqual(@as(u16, 403), r.status);
    try testing.expectEqual(audit.Reason.quota, r.refused.?);
    try testing.expectEqual(@as(?u64, 7), h.account);
    try testing.expect(r.file == null);
    try testing.expectEqualStrings("[\"You have reached the per-user storage quota of 10 B.\"]", r.body);
    try testing.expectEqual(@as(usize, 1), h.db.uploads.items.len); // only the other one
    try testing.expectEqualStrings("racer.bin", h.db.uploads.items[0].name);
    var path_buf: [160]u8 = undefined;
    try testing.expect(!storage.exists(testing.io, h.tmp.dir, try storage_path.relativePath(&path_buf, 7, "AAA.txt")));
    try testing.expect(try h.tmpIsEmpty());
}

test "quota: an upload that still fits beside the one that overtook it stays" {
    const h = try Harness.init();
    defer h.deinit();
    h.cfg.user_storage_quota = 10;
    h.db.racing_upload_once = 5; // 5 + 4 < 10
    const r = try h.run(comptime body(key_part, filePart("a.txt", "1234")), null);
    try testing.expectEqual(@as(u16, 201), r.status);
    try testing.expectEqual(@as(usize, 2), h.db.uploads.items.len);
}

test "duplicate content returns the existing url and refreshes original_name" {
    const h = try Harness.init();
    defer h.deinit();
    var r = try h.run(comptime body(key_part, filePart("first.txt", "same")), null);
    try testing.expectEqual(@as(u16, 201), r.status);
    r = try h.run(comptime body(key_part, filePart("second.txt", "same")), null);
    try testing.expectEqual(@as(u16, 201), r.status);
    try testing.expectEqual(@as(usize, 1), h.db.uploads.items.len);
    try testing.expectEqualStrings("second.txt", h.db.uploads.items[0].original_name);
    try testing.expect(try h.tmpIsEmpty());
}

test "name collisions lengthen the slug" {
    const h = try Harness.init();
    defer h.deinit();
    try h.db.seedUpload(1, "AAA.txt", 1, "x", "h1");
    const r = try h.run(comptime body(key_part, filePart("a.txt", "z")), null);
    try testing.expectEqual(@as(u16, 201), r.status);
    try testing.expect(std.mem.indexOf(u8, r.body, "https://a.example.com/AAAA.txt") != null);
}

test "extensions: odd client extensions fall back to txt, directories are stripped" {
    const h = try Harness.init();
    defer h.deinit();
    var r = try h.run(comptime body(key_part, filePart("../../etc/pass wd.p/hp", "1")), null);
    try testing.expect(std.mem.indexOf(u8, r.body, "AAA.txt") != null);
    try testing.expectEqualStrings("hp", names.baseName("../../etc/pass wd.p/hp"));
    h.rng.byte = 1;
    r = try h.run(comptime body(key_part, filePart("a b.c d", "2")), null);
    try testing.expect(std.mem.indexOf(u8, r.body, "BBB.txt") != null);
}

test "an insert failure leaves no temp file and surfaces the error" {
    const h = try Harness.init();
    defer h.deinit();
    h.db.fail_insert_once = error.Boom;
    try testing.expectError(error.Boom, h.run(comptime body(key_part, filePart("a.txt", "q")), null));
    try testing.expect(try h.tmpIsEmpty());
}

test "a duplicate whose file is missing is uploaded as new, not reused" {
    const h = try Harness.init();
    defer h.deinit();
    // The row exists (e.g. the file was deleted by hand) but there is no file for it.
    try h.db.seedUpload(7, "orph.txt", 4, "old.txt", "a9993e364706816aba3e25717850c26c9cd0d89d");
    const r = try h.run(comptime body(key_part, filePart("abc.txt", "abc")), null); // sha1("abc") above
    try testing.expectEqual(@as(u16, 201), r.status);
    try testing.expect(std.mem.indexOf(u8, r.body, "orph.txt") == null);
    try testing.expect(std.mem.indexOf(u8, r.body, "AAA.txt") != null);
    try testing.expectEqual(@as(usize, 2), h.db.uploads.items.len);
    var path_buf: [160]u8 = undefined;
    try testing.expect(storage.exists(testing.io, h.tmp.dir, try storage_path.relativePath(&path_buf, 7, "AAA.txt")));
    // The next identical upload now finds the newest row (with its file), not the orphan.
    const again = try h.run(comptime body(key_part, filePart("abc.txt", "abc")), null);
    try testing.expect(std.mem.indexOf(u8, again.body, "AAA.txt") != null);
    try testing.expectEqual(@as(usize, 2), h.db.uploads.items.len);
}

test "a failure while placing the file removes the reserved row" {
    const h = try Harness.init();
    defer h.deinit();
    // A regular file where the uploads/ directory belongs: creating the target directory fails.
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "uploads", .data = "not a directory" });
    if (h.run(comptime body(key_part, filePart("a.txt", "q")), null)) |_| {
        return error.TestExpectedError;
    } else |_| {}
    try testing.expectEqual(@as(usize, 0), h.db.uploads.items.len);
    try testing.expect(try h.tmpIsEmpty());
}

test "4-byte characters in the file name are stored as U+FFFD" {
    const h = try Harness.init();
    defer h.deinit();
    const r = try h.run(comptime body(key_part, filePart("a\u{1F600}b\u{1F4A9}.png", "e")), null);
    try testing.expectEqual(@as(u16, 201), r.status);
    try testing.expectEqualStrings("a\u{FFFD}b\u{FFFD}.png", h.db.uploads.items[0].original_name);
    // a duplicate upload refreshes the name with the sanitised spelling too
    const r2 = try h.run(comptime body(key_part, filePart("x\u{1F600}.png", "e")), null);
    try testing.expectEqual(@as(u16, 201), r2.status);
    try testing.expectEqual(@as(usize, 1), h.db.uploads.items.len);
    try testing.expectEqualStrings("x\u{FFFD}.png", h.db.uploads.items[0].original_name);
    // 255 emoji: valid, and fits the buffers after replacement
    const r3 = try h.run(comptime body(key_part, filePart(repeat("\u{1F600}", 255), "f")), null);
    try testing.expectEqual(@as(u16, 201), r3.status);
    try testing.expectEqual(@as(usize, 255 * 3), h.db.uploads.items[1].original_name.len);
}

/// Test helper: `s` repeated `n` times (Zig 0.17 has no `**` operator).
fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const out = comptime blk: {
        var buf: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        const final = buf;
        break :blk final;
    };
    return &out;
}

test "invalid UTF-8 or over-long file names are a 400, not a database error" {
    const h = try Harness.init();
    defer h.deinit();
    var r = try h.run(comptime body(key_part, filePart("bad\xff.png", "1")), null);
    try testing.expectEqual(@as(u16, 400), r.status);
    try testing.expectEqualStrings("[\"The file you're trying to upload isn't a valid form upload.\"]", r.body);
    r = try h.run(comptime body(key_part, filePart(repeat("あ", 256) ++ ".png", "2")), null);
    try testing.expectEqual(@as(u16, 400), r.status);
    // 255 characters (> 255 bytes) is fine
    r = try h.run(comptime body(key_part, filePart(repeat("あ", 250) ++ ".png", "3")), null);
    try testing.expectEqual(@as(u16, 201), r.status);
    try testing.expect(try h.tmpIsEmpty());
}

test "a form field called file without a filename is not a file" {
    const h = try Harness.init();
    defer h.deinit();
    const r = try h.run(comptime key_part ++ "--XB\r\nContent-Disposition: form-data; name=\"file\"\r\n\r\ntext\r\n--XB--\r\n", null);
    try testing.expectEqual(@as(u16, 400), r.status);
    try testing.expectEqualStrings("[\"You didn't supply a file to upload.\"]", r.body);
}

test "oversize file followed by the key: auth is decided first, nothing is left behind" {
    const h = try Harness.init();
    defer h.deinit();
    h.cfg.per_upload_limit = 3;
    var r = try h.run(comptime filePart("a.bin", "toolong") ++ key_part ++ "--XB--\r\n", null);
    try testing.expectEqual(@as(u16, 413), r.status);
    r = try h.run(comptime filePart("a.bin", "toolong") ++ "--XB--\r\n", null);
    try testing.expectEqual(@as(u16, 401), r.status); // no key at all: 401 wins over 413
    try testing.expect(try h.tmpIsEmpty());
}

// ---- metadata removal (spec 3a, section 3) ----------------------------------------

const jpeg_clean = "\xFF\xD8\xFF\xDB\x00\x03\x00\xFF\xC0\x00\x02\xFF\xDA\x00\x02\x55\xFF\xD9";
const jpeg_dirty = "\xFF\xD8\xFF\xE1\x00\x08Exif\x00\x00\xFF\xFE\x00\x07where\xFF\xDB\x00\x03\x00\xFF\xC0\x00\x02\xFF\xDA\x00\x02\x55\xFF\xD9TRAILER";
const png_head = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0DIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x00\x00\x00\x00";
const png_text = "\x00\x00\x00\x0AtEXtk\x00secret!!\x00\x00\x00\x00";
const png_tail = "\x00\x00\x00\x02IDATxx\x00\x00\x00\x00\x00\x00\x00\x00IEND\x00\x00\x00\x00";

fn sha1Hex(data: []const u8) [40]u8 {
    var d: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(data, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

fn storedBytes(h: *Harness, name: []const u8) ![]u8 {
    var path_buf: [160]u8 = undefined;
    const rel = try storage_path.relativePath(&path_buf, 7, name);
    return h.tmp.dir.readFileAlloc(testing.io, rel, h.arena_state.allocator(), .limited(1 << 20));
}

test "a JPEG is stored without its metadata; the row describes the stored file and remembers the received one" {
    const h = try Harness.init();
    defer h.deinit();
    const reply = try h.run(comptime body(key_part, filePart("p.jpg", jpeg_dirty)), null);
    try testing.expectEqual(@as(u16, 201), reply.status);
    try testing.expectEqualStrings(jpeg_clean, try storedBytes(h, "AAA.jpg"));
    const row = h.db.uploads.items[0];
    try testing.expectEqual(@as(u64, jpeg_clean.len), row.size);
    try testing.expectEqualStrings(&sha1Hex(jpeg_clean), row.hash);
    try testing.expectEqualStrings(&sha1Hex(jpeg_dirty), row.original_hash);
    try testing.expect(try h.tmpIsEmpty());
}

test "a PNG is stored without its text chunks" {
    const h = try Harness.init();
    defer h.deinit();
    const reply = try h.run(comptime body(key_part, filePart("p.png", png_head ++ png_text ++ png_tail ++ "TRAILER")), null);
    try testing.expectEqual(@as(u16, 201), reply.status);
    try testing.expectEqualStrings(png_head ++ png_tail, try storedBytes(h, "AAA.png"));
    try testing.expect(try h.tmpIsEmpty());
}

test "the same photo uploaded twice is one row: the duplicate check sees the received file" {
    const h = try Harness.init();
    defer h.deinit();
    const raw = comptime body(key_part, filePart("p.jpg", jpeg_dirty));
    const first = try h.run(raw, null);
    const second = try h.run(raw, null);
    try testing.expectEqual(@as(u16, 201), second.status);
    try testing.expectEqualStrings(first.body, second.body);
    try testing.expectEqual(@as(usize, 1), h.db.uploads.items.len);
    try testing.expect(try h.tmpIsEmpty());
}

test "STRIP_EXIF=false stores the file as it came" {
    const h = try Harness.init();
    defer h.deinit();
    h.cfg.strip_exif = false;
    const reply = try h.run(comptime body(key_part, filePart("p.jpg", jpeg_dirty)), null);
    try testing.expectEqual(@as(u16, 201), reply.status);
    try testing.expectEqualStrings(jpeg_dirty, try storedBytes(h, "AAA.jpg"));
    try testing.expectEqualStrings(&sha1Hex(jpeg_dirty), h.db.uploads.items[0].hash);
}

test "a GIF and a text file are stored untouched" {
    const h = try Harness.init();
    defer h.deinit();
    const gif = "GIF89a\x01\x00\x01\x00\x00\x00\x00;";
    _ = try h.run(comptime body(key_part, filePart("p.gif", gif)), null);
    try testing.expectEqualStrings(gif, try storedBytes(h, "AAA.gif"));
    h.rng.byte = 1;
    _ = try h.run(comptime body(key_part, filePart("p.txt", "FF D8 FF in words")), null);
    try testing.expectEqualStrings("FF D8 FF in words", try storedBytes(h, "BBB.txt"));
}

test "a JPEG or PNG that cannot be walked is a 400 and leaves nothing behind" {
    const h = try Harness.init();
    defer h.deinit();
    const cases = [_][]const u8{
        comptime body(key_part, filePart("p.jpg", "\xFF\xD8\xFF\xE1\x00\x20cut short")),
        comptime body(key_part, filePart("p.png", png_head ++ png_tail[0..10])),
    };
    for (cases) |raw| {
        const reply = try h.run(raw, null);
        try testing.expectEqual(@as(u16, 400), reply.status);
        try testing.expectEqualStrings("[\"The file you're trying to upload isn't a valid image.\"]", reply.body);
    }
    try testing.expectEqual(@as(usize, 0), h.db.uploads.items.len);
    try testing.expect(try h.tmpIsEmpty());
}

test "the quota counts what was received, not what is left after the removal" {
    const h = try Harness.init();
    defer h.deinit();
    h.cfg.user_storage_quota = jpeg_dirty.len; // used 0 + received >= quota
    const reply = try h.run(comptime body(key_part, filePart("p.jpg", jpeg_dirty)), null);
    try testing.expectEqual(@as(u16, 403), reply.status);
    try testing.expect(try h.tmpIsEmpty());
}

test "a failure after the removal removes the stripped copy too" {
    const h = try Harness.init();
    defer h.deinit();
    h.db.fail_insert_once = error.Boom;
    try testing.expectError(error.Boom, h.run(comptime body(key_part, filePart("p.jpg", jpeg_dirty)), null));
    try testing.expect(try h.tmpIsEmpty());
}

test "the kind comes from the content, not from the name" {
    const h = try Harness.init();
    defer h.deinit();
    _ = try h.run(comptime body(key_part, filePart("looks-like.png", jpeg_dirty)), null);
    try testing.expectEqualStrings(jpeg_clean, try storedBytes(h, "AAA.png"));
    h.rng.byte = 1;
    _ = try h.run(comptime body(key_part, filePart("looks-like.jpg", "plain text, not a picture")), null);
    try testing.expectEqualStrings("plain text, not a picture", try storedBytes(h, "BBB.jpg"));
}

test "an empty file and a bare PNG signature" {
    const h = try Harness.init();
    defer h.deinit();
    const empty = try h.run(comptime body(key_part, filePart("e.png", "")), null);
    try testing.expectEqual(@as(u16, 201), empty.status); // nothing to strip
    h.rng.byte = 1;
    const bare = try h.run(comptime body(key_part, filePart("b.png", "\x89PNG\r\n\x1a\n")), null);
    try testing.expectEqual(@as(u16, 400), bare.status); // it says PNG and has no chunks
    try testing.expect(try h.tmpIsEmpty());
}

test "a copy that cannot be made is an error for the caller (a 500), not a bad image, and nothing is left" {
    const h = try Harness.init();
    defer h.deinit();
    // The name the copy would get is taken: the copy fails for a reason that is not the picture's.
    try h.tmp.dir.createDirPath(testing.io, "tmp");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "tmp/AAAAAAAAAAAAAAAA.clean", .data = "in the way" });
    try testing.expectError(error.PathAlreadyExists, h.run(comptime body(key_part, filePart("p.jpg", jpeg_dirty)), null));
    try testing.expect(!storage.exists(testing.io, h.tmp.dir, "tmp/AAAAAAAAAAAAAAAA")); // the received file is gone
    try testing.expectEqual(@as(usize, 0), h.db.uploads.items.len);
}

test "the reply says who sent it, why it was refused and what was stored" {
    const h = try Harness.init();
    defer h.deinit();
    const ok = try h.run(comptime body(key_part, filePart("a.txt", "hello")), null);
    try testing.expectEqual(@as(u16, 201), ok.status);
    try testing.expectEqual(@as(?u64, 7), h.account);
    try testing.expect(ok.refused == null);
    try testing.expect(std.mem.indexOf(u8, ok.body, ok.file.?) != null);
    // The same file again: nothing new is stored, and the answer names it all the same.
    const again = try h.run(comptime body(key_part, filePart("a.txt", "hello")), null);
    try testing.expectEqualStrings(ok.file.?, again.file.?);

    const none = try h.run(comptime body("", filePart("a.txt", "hello")), null);
    try testing.expectEqual(audit.Reason.missing_api_key, none.refused.?);
    try testing.expect(h.account == null and none.file == null);
    const wrong = try h.run(comptime body("", filePart("a.txt", "hello")), "nope");
    try testing.expectEqual(audit.Reason.invalid_api_key, wrong.refused.?);
    try testing.expect(h.account == null);
    // Not an authentication refusal: the sender is known, nothing is recorded.
    const empty = try h.run(comptime body(key_part, ""), null);
    try testing.expectEqual(@as(u16, 400), empty.status);
    try testing.expectEqual(@as(?u64, 7), h.account);
    try testing.expect(empty.refused == null and empty.file == null);
}

test "an upload that fails after its key was taken still says whose it was" {
    const h = try Harness.init();
    defer h.deinit();
    h.db.fail_insert_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, h.run(comptime body(key_part, filePart("a.txt", "x")), null));
    try testing.expectEqual(@as(?u64, 7), h.account);
    try testing.expect(try h.tmpIsEmpty());
}

test "an upload that fails while its key is looked up names nobody" {
    const h = try Harness.init();
    defer h.deinit();
    h.db.fail_find_api_key_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, h.run(comptime body(key_part, filePart("a.txt", "x")), null));
    try testing.expect(h.account == null);
    try testing.expect(try h.tmpIsEmpty());
}
