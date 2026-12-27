//! Static files of the UI, embedded in the binary (2a spec, section 13). The ETag is a digest of
//! the content, worked out once at startup.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Asset = struct {
    name: []const u8,
    content_type: []const u8,
    body: []const u8,
};

pub const list = [_]Asset{
    .{ .name = "pico.min.css", .content_type = "text/css; charset=utf-8", .body = @embedFile("assets/pico.min.css") },
    .{ .name = "app.css", .content_type = "text/css; charset=utf-8", .body = @embedFile("assets/app.css") },
    .{ .name = "upload.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("assets/upload.js") },
    .{ .name = "calendar.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("assets/calendar.js") },
    .{ .name = "favicon.svg", .content_type = "image/svg+xml", .body = @embedFile("assets/favicon.svg") },
};

/// `"` + 32 hex digits + `"`.
pub const etag_len = 34;

pub const Found = struct {
    asset: *const Asset,
    etag: []const u8,
};

pub const Table = struct {
    etags: [list.len][etag_len]u8,

    pub fn init() Table {
        var t: Table = undefined;
        for (list, 0..) |a, i| {
            var digest: [Sha256.digest_length]u8 = undefined;
            Sha256.hash(a.body, &digest, .{});
            _ = std.fmt.bufPrint(&t.etags[i], "\"{x}\"", .{digest[0..16]}) catch unreachable;
        }
        return t;
    }

    pub fn find(self: *const Table, name: []const u8) ?Found {
        for (&list, 0..) |*a, i| {
            if (std.mem.eql(u8, a.name, name)) return .{ .asset = a, .etag = &self.etags[i] };
        }
        return null;
    }
};

test "every asset is non-empty and found by name only" {
    const t = Table.init();
    for (list) |a| {
        try std.testing.expect(a.body.len > 0);
        const f = t.find(a.name).?;
        try std.testing.expectEqualStrings(a.name, f.asset.name);
    }
    try std.testing.expect(t.find("") == null);
    try std.testing.expect(t.find("nope.css") == null);
    try std.testing.expect(t.find("../assets.zig") == null);
    try std.testing.expect(t.find("APP.CSS") == null);
}

test "etags are quoted, 34 bytes, and differ per file" {
    const t = Table.init();
    try std.testing.expectEqual(@as(usize, etag_len), t.find("app.css").?.etag.len);
    try std.testing.expect(t.find("app.css").?.etag[0] == '"' and t.find("app.css").?.etag[33] == '"');
    try std.testing.expect(!std.mem.eql(u8, t.find("app.css").?.etag, t.find("upload.js").?.etag));
    // 32 lower-case hex digits between the quotes
    for (t.find("upload.js").?.etag[1..33]) |ch| try std.testing.expect(std.ascii.isHex(ch) and !std.ascii.isUpper(ch));
}

test "the stylesheet and script are served as such, and the script never uses innerHTML" {
    const t = Table.init();
    try std.testing.expectEqualStrings("text/css; charset=utf-8", t.find("app.css").?.asset.content_type);
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", t.find("upload.js").?.asset.content_type);
    try std.testing.expect(std.mem.indexOf(u8, t.find("upload.js").?.asset.body, "innerHTML") == null);
    try std.testing.expect(std.mem.indexOf(u8, t.find("upload.js").?.asset.body, "eval(") == null);
}

test "the calendar's script is served as one, never uses innerHTML, and the stylesheet hides a picture without src" {
    const t = Table.init();
    const script = t.find("calendar.js").?.asset;
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", script.content_type);
    try std.testing.expect(std.mem.indexOf(u8, script.body, "innerHTML") == null);
    try std.testing.expect(std.mem.indexOf(u8, script.body, "eval(") == null);
    const css = t.find("app.css").?.asset.body;
    try std.testing.expect(std.mem.indexOf(u8, css, ".calendar .thumbs img:not([src]) { display: none; }") != null);
}

test "the honeypot is display:none, not moved off the screen (browsers fill what is only moved away)" {
    const css = Table.init().find("app.css").?.asset.body;
    try std.testing.expect(std.mem.indexOf(u8, css, ".hp { display: none; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, css, "-10000px") == null);
}

test "the table of account requests turns into stacked rows on a narrow screen" {
    const css = Table.init().find("app.css").?.asset.body;
    try std.testing.expect(std.mem.indexOf(u8, css, "@media (max-width: 640px)") != null);
    try std.testing.expect(std.mem.indexOf(u8, css, ".requests tr { display: block;") != null);
    try std.testing.expect(std.mem.indexOf(u8, css, ".requests thead { display: none; }") != null);
}
