//! The upload list and the deletions (2b spec, sections 4 and 5). ui.zig has checked the session
//! and, for a POST, the Origin and the token before anything here runs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const format = @import("../format.zig");
const forms = @import("forms.zig");
const model = @import("../model.zig");
const pages = @import("pages.zig");
const tz = @import("tz.zig");
const ui = @import("ui.zig");
const view = @import("uploads_pages.zig");

/// `?page=`: 1 when it is not a number or below 1, the last page when it is past it.
fn pageNumber(raw: ?[]const u8, last: u64) u64 {
    const s = raw orelse return 1;
    if (s.len == 0) return 1;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return 1;
    const n = std.fmt.parseInt(u64, s, 10) catch return last; // too many digits
    return std.math.clamp(n, 1, last);
}

pub fn list(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer) !ui.Response {
    const prefs = (try self.db.findPreferences(arena, v.user.id)) orelse model.Preferences{};
    const per: u64 = @intCast(std.math.clamp(prefs.pagination_items, model.Preferences.min_items, model.Preferences.max_items));
    const signed = try self.signed(v);
    const last: u64 = @max(1, (signed.upload_count +| (per - 1)) / per);
    const page = pageNumber(try forms.field(arena, req.query, "page"), last);
    const rows = try self.db.listUploads(arena, v.user.id, per, (page - 1) * per);

    // Read once for the page; the arena frees it.
    const zone = try tz.open(arena, self.io, self.state.zone_dir, prefs.timezone);
    const out = try arena.alloc(view.Row, rows.len);
    for (rows, out) |r, *row| {
        var size: [48]u8 = undefined;
        var stamp: [tz.stamp_len]u8 = undefined;
        row.* = .{
            .name = r.name,
            .original_name = r.original_name,
            .size = try arena.dupe(u8, try format.formatBytes(&size, r.size)),
            .views = r.views,
            .uploaded = if (r.created) |t| try arena.dupe(u8, tz.format(&stamp, zone, t)) else "-",
        };
    }
    return .{ .body = try view.list(arena, self.ctx(), .{
        .signed = signed,
        .message = pages.doneMessage(try forms.field(arena, req.query, "done")),
        .upload_url = self.cfg.upload_url,
        .rows = out,
        .page = page,
        .last_page = last,
    }) };
}

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;
const fixture = @import("ui_fixture.zig");
const Fx = fixture.Fx;
const t0 = fixture.t0;
const has = fixture.has;

test "the list shows only the user's uploads, newest first, dates in the chosen zone" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "old.txt", "first.txt", 10, 1451606400); // 2016-01-01 00:00:00 UTC
    try fx.db.seedUploadAt(7, "new.png", "second.png", 20, 1797768000); // 2026-12-20 12:00:00 UTC
    try fx.db.seedUploadAt(8, "oth.png", "secret.png", 30, 1797768000);
    try fx.db.seedPreferences(7, "Asia/Tokyo", 6);
    const me = try fx.signIn(t0);
    const r = try fx.get("/u/uploads", me, t0);
    try testing.expectEqual(std.http.Status.ok, r.status);
    try testing.expect(has(r.body, "2026-12-20 21:00:00 JST"));
    try testing.expect(has(r.body, "2016-01-01 09:00:00 JST"));
    try testing.expect(std.mem.indexOf(u8, r.body, "second.png").? < std.mem.indexOf(u8, r.body, "first.txt").?);
    try testing.expect(!has(r.body, "secret.png"));
    try testing.expect(has(r.body, "src=\"/new.png\""));
    try testing.expect(!has(r.body, "src=\"/old.txt\""));
    try testing.expectEqual(std.http.Status.method_not_allowed, (try fx.post("/u/uploads", "", me, t0)).status);
}

test "paging: six a page by default, and ?page= is clamped" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    for (0..9) |i| {
        const name = try std.fmt.allocPrint(fx.arena(), "f{d}.txt", .{i});
        try fx.db.seedUploadAt(7, name, name, 1, @intCast(1000 + i));
    }
    const me = try fx.signIn(t0);
    const first = try fx.get("/u/uploads", me, t0);
    try testing.expect(has(first.body, "Page 1 of 2") and has(first.body, "/f8.txt\"") and !has(first.body, "/f2.txt\""));
    const second = try fx.getQuery("/u/uploads", "page=2", me, t0);
    try testing.expect(has(second.body, "Page 2 of 2") and has(second.body, "/f2.txt\"") and !has(second.body, "/f8.txt\""));
    for ([_][]const u8{ "page=0", "page=abc", "page=-1", "page=", "page=1x" }) |q| {
        try testing.expect(has((try fx.getQuery("/u/uploads", q, me, t0)).body, "Page 1 of 2"));
    }
    for ([_][]const u8{ "page=3", "page=999999999999999999999999" }) |q| {
        try testing.expect(has((try fx.getQuery("/u/uploads", q, me, t0)).body, "Page 2 of 2"));
    }
}

test "preferences from the PHP era: page size clamped, unknown zone in UTC, duplicate rows" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    for (0..60) |i| {
        const name = try std.fmt.allocPrint(fx.arena(), "f{d}.txt", .{i});
        try fx.db.seedUploadAt(7, name, name, 1, 1797768000);
    }
    const me = try fx.signIn(t0);
    try fx.db.seedPreferences(7, "Mars/Olympus_Mons", 0);
    try fx.db.seedPreferences(7, "Asia/Tokyo", 9);
    const small = try fx.get("/u/uploads", me, t0);
    try testing.expect(has(small.body, "Page 1 of 15")); // 60 at 4 a page
    try testing.expect(has(small.body, "2026-12-20 12:00:00 UTC"));
    fx.db.prefs.items[0].pagination_items = 1000;
    try testing.expect(has((try fx.get("/u/uploads", me, t0)).body, "Page 1 of 2")); // 50 a page
}

test "the list needs a session and shows only the known messages" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const anonymous = try fx.get("/u/uploads", null, t0);
    try testing.expectEqualStrings("/login", anonymous.location.?);
    const me = try fx.signIn(t0);
    try testing.expect(has((try fx.getQuery("/u/uploads", "done=deleted", me, t0)).body, "The upload has been deleted."));
    try testing.expect(has((try fx.getQuery("/u/uploads", "done=deleted_all", me, t0)).body, "All your uploads have been deleted."));
    const unknown = try fx.getQuery("/u/uploads", "done=%3Cscript%3E", me, t0);
    try testing.expect(!has(unknown.body, "<script>") and !has(unknown.body, "role=\"status\""));
}
