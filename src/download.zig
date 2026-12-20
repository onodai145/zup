//! GET /{name} on the upload host. See spec sections 7.3-7.5.
const std = @import("std");
const Io = std.Io;
const Config = @import("config.zig").Config;
const Sendfile = @import("config.zig").Sendfile;
const disposition = @import("disposition.zig");
const names = @import("names.zig");
const storage = @import("storage.zig");
const storage_path = @import("storage_path.zig");

pub const Found = struct {
    upload_id: u64,
    /// The uploader (a signed-in owner viewing their own file is not counted).
    user_id: u64,
    /// Relative to STORAGE_PATH: uploads/<md5>/<md5>/<name>
    rel_path: []const u8,
    original_name: []const u8,
    name: []const u8,
};

pub const Plan = union(enum) {
    not_found,
    found: Found,
};

/// Steps 1-4 of spec 7.3: validate, look up, check the file, check the ban.
/// Anything wrong is `.not_found`; the caller never learns which check failed.
pub fn resolve(arena: std.mem.Allocator, io: Io, db: anytype, root: Io.Dir, name: []const u8) !Plan {
    if (!names.isValidName(name)) return .not_found;
    const target = (try db.findDownloadTarget(arena, name)) orelse return .not_found;
    // The DB collation may match loosely (PAD SPACE, case/accent folding). Only
    // the exact requested name may reach the path and the response headers.
    if (!std.mem.eql(u8, target.name, name) or !names.isValidName(target.name)) return .not_found;
    var buf: [160]u8 = undefined;
    const rel = try storage_path.relativePath(&buf, target.user_id, target.name);
    if (!storage.exists(io, root, rel)) return .not_found;
    if (target.user_banned) return .not_found;
    return .{ .found = .{
        .upload_id = target.upload_id,
        .user_id = target.user_id,
        .rel_path = try arena.dupe(u8, rel),
        .original_name = target.original_name,
        .name = target.name,
    } };
}

pub const Body = union(enum) {
    /// `X-Accel-Redirect` value; nginx serves the file.
    x_accel: []const u8,
    /// `X-Sendfile` value (absolute path); Apache serves the file.
    x_sendfile: []const u8,
    /// zup streams the file itself with this Content-Type.
    direct: []const u8,
};

pub const Prepared = struct {
    /// Complete `Content-Disposition` header value.
    content_disposition: []const u8,
    body: Body,
};

pub fn prepare(arena: std.mem.Allocator, cfg: *const Config, found: Found) !Prepared {
    var fname_buf: [names.max_original_name_bytes]u8 = undefined;
    const fname = disposition.sanitizeFilename(&fname_buf, found.original_name);
    const cd = try std.fmt.allocPrint(arena, "inline; filename=\"{s}\"", .{fname});
    const body: Body = switch (cfg.sendfile) {
        .x_accel => .{ .x_accel = try std.fmt.allocPrint(arena, "/{s}", .{found.rel_path}) },
        .x_sendfile => .{ .x_sendfile = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, cfg.storage_path, "/"), found.rel_path }) },
        .none => .{ .direct = contentTypeFor(names.extensionOf(found.name)) },
    };
    return .{ .content_disposition = cd, .body = body };
}

/// Content-Type for direct mode. Anything a browser could execute or render
/// as markup (html, svg, js, xml, ...) is served as text/plain on purpose.
pub fn contentTypeFor(ext: []const u8) []const u8 {
    var buf: [names.max_ext_len]u8 = undefined;
    if (ext.len == 0 or ext.len > buf.len) return "application/octet-stream";
    const lower = std.ascii.lowerString(&buf, ext);
    const map = [_]struct { []const u8, []const u8 }{
        .{ "png", "image/png" },       .{ "jpg", "image/jpeg" },      .{ "jpeg", "image/jpeg" },
        .{ "gif", "image/gif" },       .{ "webp", "image/webp" },     .{ "bmp", "image/bmp" },
        .{ "avif", "image/avif" },     .{ "ico", "image/x-icon" },    .{ "pdf", "application/pdf" },
        .{ "zip", "application/zip" }, .{ "gz", "application/gzip" }, .{ "mp4", "video/mp4" },
        .{ "webm", "video/webm" },     .{ "mp3", "audio/mpeg" },      .{ "ogg", "audio/ogg" },
        .{ "wav", "audio/wav" },       .{ "flac", "audio/flac" },
    };
    for (map) |e| if (std.mem.eql(u8, lower, e[0])) return e[1];
    const texty = [_][]const u8{ "txt", "html", "htm", "svg", "js", "mjs", "css", "json", "xml", "md", "log", "sh", "py", "c", "h", "zig", "rs", "go", "php", "yml", "yaml", "toml", "ini", "conf", "csv", "diff", "patch", "shtml", "xhtml", "xht", "mml", "svgz", "atom", "rss", "kml", "xspf", "xsl", "xslt" };
    for (texty) |t| if (std.mem.eql(u8, lower, t)) return "text/plain; charset=utf-8";
    return "application/octet-stream";
}

/// Whether a served file gets `Content-Security-Policy: sandbox`: all of them but PDF, video and
/// audio, which some browsers cannot show sandboxed (spec 2a, section 18). The web UI shares the
/// origin of the files, so this does not depend on what stands in front of zup.
pub fn sandboxed(name: []const u8) bool {
    const ct = contentTypeFor(names.extensionOf(name));
    if (std.mem.eql(u8, ct, "application/pdf")) return false;
    return !std.mem.startsWith(u8, ct, "video/") and !std.mem.startsWith(u8, ct, "audio/");
}

pub const Range = struct { start: u64, end_inclusive: u64 };

/// Single `bytes=a-b` / `bytes=a-` / `bytes=-n` range. Null means "serve the
/// whole file" (absent, malformed, multi-range) and `error.Unsatisfiable`
/// means 416.
pub fn parseRange(header: ?[]const u8, size: u64) error{Unsatisfiable}!?Range {
    const h = header orelse return null;
    if (!std.mem.startsWith(u8, h, "bytes=")) return null;
    const spec = std.mem.trim(u8, h["bytes=".len..], " ");
    if (std.mem.indexOfScalar(u8, spec, ',') != null) return null;
    const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return null;
    const a = spec[0..dash];
    const b = spec[dash + 1 ..];
    if (a.len == 0) {
        const n = std.fmt.parseInt(u64, b, 10) catch return null;
        if (n == 0 or size == 0) return error.Unsatisfiable;
        return .{ .start = size -| n, .end_inclusive = size - 1 };
    }
    const start = std.fmt.parseInt(u64, a, 10) catch return null;
    if (start >= size) return error.Unsatisfiable;
    if (b.len == 0) return .{ .start = start, .end_inclusive = size - 1 };
    const end = std.fmt.parseInt(u64, b, 10) catch return null;
    if (end < start) return null;
    return .{ .start = start, .end_inclusive = @min(end, size - 1) };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;
const FakeDb = @import("fake_db.zig").FakeDb;
const model = @import("model.zig");

fn cfgFor(sendfile: Sendfile) Config {
    return .{
        .db_host = "",
        .db_port = 3306,
        .db_database = "",
        .db_username = "",
        .db_password = "",
        .upload_url = "https://a.example.com/",
        .upload_host = "a.example.com",
        .slug_length = 3,
        .per_upload_limit = 1,
        .user_storage_quota = 0,
        .require_user_approval = true,
        .require_email_verification = false,
        .sendfile = sendfile,
        .storage_path = "/srv/upste/storage/app/",
        .listen_host = "",
        .listen_port = 0,
    };
}

fn put(root: Io.Dir, user_id: u64, name: []const u8, data: []const u8) !void {
    var buf: [160]u8 = undefined;
    const rel = try storage_path.relativePath(&buf, user_id, name);
    try root.createDirPath(testing.io, std.fs.path.dirname(rel).?);
    try root.writeFile(testing.io, .{ .sub_path = rel, .data = data });
}

test "resolve finds files, hides banned owners, missing files and bad names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db = FakeDb.init(testing.allocator);
    defer db.deinit();
    try db.addUser("k", .{ .id = 7, .admin = false, .enabled = true, .banned = false, .confirmed = true });
    try db.addUser("k2", .{ .id = 8, .admin = false, .enabled = true, .banned = true, .confirmed = true });
    try db.seedUpload(7, "aB3.png", 3, "cat.png", "h1");
    try db.seedUpload(7, "gone.png", 3, "gone.png", "h2"); // row but no file
    try db.seedUpload(8, "bad.png", 3, "bad.png", "h3");
    try put(tmp.dir, 7, "aB3.png", "png");
    try put(tmp.dir, 8, "bad.png", "png");

    const ok = try resolve(arena, testing.io, &db, tmp.dir, "aB3.png");
    try testing.expectEqualStrings("cat.png", ok.found.original_name);
    try testing.expectEqual(@as(u64, 7), ok.found.user_id);
    try testing.expect(std.mem.startsWith(u8, ok.found.rel_path, "uploads/"));
    try testing.expect((try resolve(arena, testing.io, &db, tmp.dir, "gone.png")) == .not_found);
    try testing.expect((try resolve(arena, testing.io, &db, tmp.dir, "bad.png")) == .not_found);
    try testing.expect((try resolve(arena, testing.io, &db, tmp.dir, "nope.png")) == .not_found);
    try testing.expect((try resolve(arena, testing.io, &db, tmp.dir, "../etc/passwd")) == .not_found);
    try testing.expect((try resolve(arena, testing.io, &db, tmp.dir, "a..b")) == .not_found);
}

test "resolve refuses legacy names outside the allowlist" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db = FakeDb.init(testing.allocator);
    defer db.deinit();
    try db.addUser("k", .{ .id = 7, .admin = false, .enabled = true, .banned = false, .confirmed = true });
    // rows PHP could have created from odd client extensions
    try db.seedUpload(7, "abc.tar-gz", 1, "x", "h1");
    try db.seedUpload(7, "abc.é", 1, "x", "h2");
    try put(tmp.dir, 7, "abc.tar-gz", "x");
    try testing.expect((try resolve(arena_state.allocator(), testing.io, &db, tmp.dir, "abc.tar-gz")) == .not_found);
    try testing.expect((try resolve(arena_state.allocator(), testing.io, &db, tmp.dir, "abc.é")) == .not_found);
}

test "resolve ignores rows the collation matched loosely" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var db = FakeDb.init(testing.allocator);
    defer db.deinit();
    db.loose_name_match = true;
    try db.addUser("k", .{ .id = 7, .admin = false, .enabled = true, .banned = false, .confirmed = true });
    try db.seedUpload(7, "aB3.png", 3, "cat.png", "h1");
    try put(tmp.dir, 7, "aB3.png", "png");
    try testing.expect((try resolve(arena, testing.io, &db, tmp.dir, "aB3.png")) == .found);
    // case-insensitive match from the DB must not be served under another spelling
    try testing.expect((try resolve(arena, testing.io, &db, tmp.dir, "ab3.png")) == .not_found);
    try testing.expect((try resolve(arena, testing.io, &db, tmp.dir, "AB3.PNG")) == .not_found);
}

test "prepare builds the three sendfile variants" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const f: Found = .{ .upload_id = 1, .user_id = 1, .rel_path = "uploads/aa/bb/x.png", .original_name = "my \"cat\"\r\n.png", .name = "x.png" };

    const accel = try prepare(arena, &cfgFor(.x_accel), f);
    try testing.expectEqualStrings("/uploads/aa/bb/x.png", accel.body.x_accel);
    try testing.expectEqualStrings("inline; filename=\"my cat.png\"", accel.content_disposition);

    const sf = try prepare(arena, &cfgFor(.x_sendfile), f);
    try testing.expectEqualStrings("/srv/upste/storage/app/uploads/aa/bb/x.png", sf.body.x_sendfile);

    const direct = try prepare(arena, &cfgFor(.none), f);
    try testing.expectEqualStrings("image/png", direct.body.direct);
}

test "contentTypeFor never lets markup through" {
    try testing.expectEqualStrings("image/png", contentTypeFor("PNG"));
    try testing.expectEqualStrings("text/plain; charset=utf-8", contentTypeFor("html"));
    try testing.expectEqualStrings("text/plain; charset=utf-8", contentTypeFor("SVG"));
    try testing.expectEqualStrings("text/plain; charset=utf-8", contentTypeFor("js"));
    // XML dialects a browser renders or scripts (nginx's mime.types knows them as active types)
    for ([_][]const u8{ "xhtml", "XHT", "mml", "svgz", "atom", "rss", "kml", "xspf", "xsl", "xslt", "shtml" }) |e| {
        try testing.expectEqualStrings("text/plain; charset=utf-8", contentTypeFor(e));
    }
    try testing.expectEqualStrings("application/octet-stream", contentTypeFor("exe"));
    try testing.expectEqualStrings("application/octet-stream", contentTypeFor(""));
}

test "sandboxed: everything but PDF, video and audio" {
    for ([_][]const u8{ "a.txt", "a.html", "a.SVG", "a.png", "a.zip", "a.exe", "a", "a.pdf.html" }) |name| {
        try testing.expect(sandboxed(name));
    }
    for ([_][]const u8{ "a.pdf", "a.PDF", "a.mp4", "a.webm", "a.mp3", "a.ogg", "a.wav", "a.flac", "a.b.Mp4" }) |name| {
        try testing.expect(!sandboxed(name));
    }
}

test "parseRange" {
    try testing.expect((try parseRange(null, 100)) == null);
    try testing.expect((try parseRange("items=0-5", 100)) == null);
    try testing.expect((try parseRange("bytes=0-1,5-6", 100)) == null);
    const r1 = (try parseRange("bytes=0-9", 100)).?;
    try testing.expectEqual(@as(u64, 0), r1.start);
    try testing.expectEqual(@as(u64, 9), r1.end_inclusive);
    const r2 = (try parseRange("bytes=90-", 100)).?;
    try testing.expectEqual(@as(u64, 99), r2.end_inclusive);
    const r3 = (try parseRange("bytes=-10", 100)).?;
    try testing.expectEqual(@as(u64, 90), r3.start);
    const r4 = (try parseRange("bytes=95-500", 100)).?;
    try testing.expectEqual(@as(u64, 99), r4.end_inclusive);
    try testing.expectError(error.Unsatisfiable, parseRange("bytes=100-", 100));
    try testing.expectError(error.Unsatisfiable, parseRange("bytes=-0", 100));
    try testing.expect((try parseRange("bytes=9-3", 100)) == null);
}
