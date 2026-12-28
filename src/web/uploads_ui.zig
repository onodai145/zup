//! The upload list and the deletions (2b spec, sections 4 and 5). ui.zig has checked the session
//! and, for a POST, the Origin and the token before anything here runs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const audit = @import("../audit.zig");
const upload_calendar = @import("calendar.zig");
const format = @import("../format.zig");
const forms = @import("forms.zig");
const model = @import("../model.zig");
const names = @import("../names.zig");
const pages = @import("pages.zig");
const storage_path = @import("../storage_path.zig");
const tz = @import("tz.zig");
const ui = @import("ui.zig");
const upload_filter = @import("upload_filter.zig");
const view = @import("uploads_pages.zig");

/// `?page=`: 1 when it is not a number or below 1, the last page when it is past it.
pub fn pageNumber(raw: ?[]const u8, last: u64) u64 {
    const s = raw orelse return 1;
    if (s.len == 0) return 1;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return 1;
    const n = std.fmt.parseInt(u64, s, 10) catch return last; // too many digits
    return std.math.clamp(n, 1, last);
}

pub fn perPage(prefs: model.Preferences) u64 {
    return @intCast(std.math.clamp(prefs.pagination_items, model.Preferences.min_items, model.Preferences.max_items));
}

pub fn lastPage(count: u64, per: u64) u64 {
    return @max(1, (count +| (per - 1)) / per);
}

/// The rows of a list page as text, dates in `timezone`.
pub fn viewRows(self: anytype, arena: Allocator, timezone: []const u8, rows: []const model.UploadRow) ![]const view.Row {
    // Read once for the page; the arena frees it.
    return rowsIn(arena, try tz.open(arena, self.io, self.state.zone_dir, timezone), rows);
}

/// `viewRows` with the zone already read.
fn rowsIn(arena: Allocator, zone: ?std.Tz, rows: []const model.UploadRow) ![]const view.Row {
    const out = try arena.alloc(view.Row, rows.len);
    for (rows, out) |r, *row| {
        var size: [48]u8 = undefined;
        var stamp: [tz.stamp_len]u8 = undefined;
        row.* = .{
            .id = r.id,
            .name = r.name,
            .original_name = r.original_name,
            .size = try arena.dupe(u8, try format.formatBytes(&size, r.size)),
            .views = r.views,
            .uploaded = if (r.created) |t| try arena.dupe(u8, tz.format(&stamp, zone, t)) else "-",
        };
    }
    return out;
}

pub fn list(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer) !ui.Response {
    const prefs = (try self.db.findPreferences(arena, v.user.id)) orelse model.Preferences{};
    const per = perPage(prefs);
    const signed = try self.signed(v);
    // One zone for the whole page: the dates of the search are days of the zone the list shows its dates in.
    const zone = try tz.open(arena, self.io, self.state.zone_dir, prefs.timezone);
    const search = try upload_filter.parse(arena, req.query, zone);
    const matches: ?u64 = if (search.active()) try self.db.countUploads(arena, v.user.id, search.filter) else null;
    const last = lastPage(matches orelse signed.upload_count, per);
    const page = pageNumber(try forms.field(arena, req.query, "page"), last);
    const rows = try self.db.listUploads(arena, v.user.id, search.filter, per, (page - 1) * per);
    return .{ .body = try view.list(arena, self.ctx(), .{
        .signed = signed,
        .message = pages.doneMessage(try forms.field(arena, req.query, "done")),
        .upload_url = self.cfg.upload_url,
        .rows = try rowsIn(arena, zone, rows),
        .page = page,
        .last_page = last,
        .search = .{ .fields = search.fields, .query = search.query, .matches = matches },
    }) };
}

/// The rows the list would put a picture on (uploads.zt, `Line`).
fn hasThumbnail(name: []const u8) bool {
    return names.isValidName(name) and view.isImage(name);
}

fn noThumbnail(_: []const u8) bool {
    return false;
}

/// The link `by` months away: a year back, a month back, a month on or a year on.
fn monthLink(arena: Allocator, from: upload_calendar.Month, by: i32) Allocator.Error!?view.MonthLink {
    const to = upload_calendar.shift(from, by) orelse return null;
    const short = upload_calendar.monthName(to)[0..3];
    const label, const aria_label = switch (by) {
        -12 => .{ try std.fmt.allocPrint(arena, "« {d}", .{to.year}), try std.fmt.allocPrint(arena, "Previous year ({d})", .{to.year}) },
        -1 => .{ try std.fmt.allocPrint(arena, "‹ {s}", .{short}), try std.fmt.allocPrint(arena, "Previous month ({s} {d})", .{ short, to.year }) },
        1 => .{ try std.fmt.allocPrint(arena, "{s} ›", .{short}), try std.fmt.allocPrint(arena, "Next month ({s} {d})", .{ short, to.year }) },
        else => .{ try std.fmt.allocPrint(arena, "{d} »", .{to.year}), try std.fmt.allocPrint(arena, "Next year ({d})", .{to.year}) },
    };
    return .{
        .month = try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}", .{ to.year, to.month }),
        .label = label,
        .aria_label = aria_label,
    };
}

/// `GET /u/uploads/calendar?month=YYYY-MM` (Issue #38): the days of a month in the user's zone, with how many uploads
/// each has and the newest pictures. A day links to the search of that day, which finds as many.
pub fn calendar(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer, now_ms: i64) !ui.Response {
    const prefs = (try self.db.findPreferences(arena, v.user.id)) orelse model.Preferences{};
    const zone = try tz.open(arena, self.io, self.state.zone_dir, prefs.timezone);
    const asked = try forms.field(arena, req.query, "month");
    const month = (if (asked) |s| upload_calendar.parseMonth(s) else null) orelse
        upload_calendar.monthAt(zone, @divFloor(now_ms, 1000));

    var starts_buf: [upload_calendar.max_starts]i64 = undefined;
    const starts = upload_calendar.dayStarts(zone, month, &starts_buf);
    // All of the month's rows, by the search's own conditions: the counts are the ones the search finds.
    const filter: model.UploadFilter = .{ .from = starts[0], .until = starts[starts.len - 1] };
    const rows = try self.db.listUploads(arena, v.user.id, filter, std.math.maxInt(u64), 0);
    // Without thumbnails the pictures would be the files themselves, a month of them: none are shown.
    const picture: *const fn ([]const u8) bool = if (self.state.thumbs != null) &hasThumbnail else &noThumbnail;
    var days_buf: [upload_calendar.max_starts - 1]upload_calendar.Day = undefined;
    const days = upload_calendar.group(rows, starts, picture, &days_buf);

    const today = upload_calendar.dayAt(zone, @divFloor(now_ms, 1000));
    const lead: usize = upload_calendar.firstWeekday(month);
    const weeks = try arena.alloc([7]view.Cell, (lead + days.len + 6) / 7);
    for (weeks) |*week| week.* = @splat(.{});
    for (days, 0..) |d, i| {
        const cell = &weeks[(lead + i) / 7][(lead + i) % 7];
        cell.day = @intCast(i + 1);
        cell.today = tz.epochDay(month.year, month.month, cell.day) == today;
        if (d.count == 0) continue;
        cell.date = try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ month.year, month.month, cell.day });
        cell.label = try std.fmt.allocPrint(arena, "{d} {s}", .{ d.count, if (d.count == 1) "file" else "files" });
        cell.aria_label = try std.fmt.allocPrint(arena, "{s} {d}, {d}: {s}", .{ upload_calendar.monthName(month), cell.day, month.year, cell.label });
        cell.pictures = try arena.dupe(u64, d.pictures[0..d.shown]);
    }

    return .{ .body = try view.calendar(arena, self.ctx(), .{
        .signed = try self.signed(v),
        .title = try std.fmt.allocPrint(arena, "{s} {d}", .{ upload_calendar.monthName(month), month.year }),
        .previous_year = try monthLink(arena, month, -12),
        .previous_month = try monthLink(arena, month, -1),
        .next_month = try monthLink(arena, month, 1),
        .next_year = try monthLink(arena, month, 12),
        .weeks = weeks,
    }) };
}

/// `GET /u/uploads/{id}/thumbnail` (3a spec, section 4.1): the thumbnail of the user's own upload, made now if it does
/// not exist yet; and the file itself, whenever there is no thumbnail.
pub fn thumbnail(self: anytype, arena: Allocator, v: ui.Viewer, id: u64) !ui.Response {
    // Someone else's upload is not found either: the answer must not tell which numbers exist.
    const up = (try self.db.findUploadById(arena, v.user.id, id)) orelse return self.notFound(arena);
    if (!names.isValidName(up.name)) return self.notFound(arena);
    const original: ui.Response = .{ .status = .found, .location = try std.fmt.allocPrint(arena, "/{s}", .{up.name}) };
    const svc = self.state.thumbs orelse return original;
    // The arena is the request's: what the service allocates goes with it.
    return switch (svc.get(arena, v.user.id, up.id, up.name)) {
        .original => original,
        .thumbnail => |t| .{ .body = t.bytes, .content_type = t.kind.mime(), .cache_control = "private, max-age=3600" },
    };
}

/// Rows handled between two queries of "delete all".
const delete_batch = 100;

const log = std.log.scoped(.ui);

fn unlink(io: Io, root: Io.Dir, rel: []const u8) void {
    root.deleteFile(io, rel) catch |err| switch (err) {
        error.FileNotFound => {},
        // The row is gone, so the file is not served; it only takes up space.
        else => log.warn("could not delete {s}: {s}", .{ rel, @errorName(err) }),
    };
}

/// The upload's file and the thumbnail PHP may have made. Directories stay: removing an empty
/// one could make a concurrent upload into it fail (2b spec, section 5).
pub fn removeFiles(io: Io, root: Io.Dir, user_id: u64, name: []const u8) void {
    if (!names.isValidName(name)) {
        // The name comes from the database as it is: the log escapes it, so it stays on one line.
        log.warn("left the file of a deleted upload: user {d}, name \"{s}\"", .{ user_id, name });
        return;
    }
    var a: [160]u8 = undefined;
    var b: [160]u8 = undefined;
    if (storage_path.relativePath(&a, user_id, name)) |rel| unlink(io, root, rel) else |_| {}
    if (storage_path.thumbnailPath(&b, user_id, name)) |rel| unlink(io, root, rel) else |_| {}
}

/// GET asks; POST deletes the row first (which stops zup serving it), then the files.
pub fn deleteOne(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer, name: []const u8) !ui.Response {
    if (!names.isValidName(name)) return self.notFound(arena);
    const up = (try self.db.findUploadByName(arena, v.user.id, name)) orelse return self.notFound(arena);
    // A looser column collation may match another spelling: only the exact name may be deleted.
    if (!std.mem.eql(u8, up.name, name)) return self.notFound(arena);
    if (req.method != .POST) {
        return .{ .body = try view.confirmDelete(arena, self.ctx(), .{ .signed = try self.signed(v), .name = up.name, .original_name = up.original_name }) };
    }
    // A row that went since the look-up was deleted, and recorded, by whoever took it.
    if (try self.db.deleteUpload(up.id, v.user.id)) self.state.audit.record(.{ .event = .delete, .user = v.user.id, .ip = v.ip, .file = up.name });
    removeFiles(self.io, self.root, v.user.id, up.name);
    return self.redirect(arena, .see_other, "/u/uploads?done=deleted");
}

/// Deletes the uploads `user_id` had when this started, a batch at a time: the row with
/// `rows.delete(id, name)`, then, when that says a row went, the files.
pub fn deleteExisting(self: anytype, arena: Allocator, user_id: u64, rows: anytype) !void {
    const max_id = try self.db.maxUploadId(user_id);
    var batch_arena = std.heap.ArenaAllocator.init(arena);
    defer batch_arena.deinit();
    var after: u64 = 0;
    while (true) {
        _ = batch_arena.reset(.retain_capacity);
        const batch = try self.db.listUploadsBetween(batch_arena.allocator(), user_id, after, max_id, delete_batch);
        if (batch.len == 0) break;
        for (batch) |up| {
            if (try rows.delete(up.id, up.name)) removeFiles(self.io, self.root, user_id, up.name);
            after = up.id;
        }
    }
}

/// GET asks; POST deletes what existed when it started.
pub fn deleteAll(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer) !ui.Response {
    if (req.method != .POST) return .{ .body = try view.confirmDeleteAll(arena, self.ctx(), try self.signed(v)) };
    const Db = @TypeOf(self.db);
    // The owner's own rows: the files go even when the row was already gone (2b spec, section 5).
    const Own = struct {
        db: Db,
        user_id: u64,
        sink: audit.Sink,
        ip: []const u8,
        pub fn delete(own: @This(), id: u64, name: []const u8) !bool {
            if (try own.db.deleteUpload(id, own.user_id)) own.sink.record(.{ .event = .delete, .user = own.user_id, .ip = own.ip, .file = name });
            return true;
        }
    };
    try deleteExisting(self, arena, v.user.id, Own{ .db = self.db, .user_id = v.user.id, .sink = self.state.audit, .ip = v.ip });
    return self.redirect(arena, .see_other, "/u/uploads?done=deleted_all");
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
    // The picture is the thumbnail, asked for by the number of the upload (new.png is the second one).
    try testing.expect(has(r.body, "src=\"/u/uploads/2/thumbnail\""));
    try testing.expect(!has(r.body, "src=\"/new.png\"") and !has(r.body, "/u/uploads/1/thumbnail"));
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

test "search: name, extension, size and dates narrow the list, and only one's own" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "Holiday.png", 2_000_000, 1797768000); // 2026-12-20 12:00 UTC
    try fx.db.seedUploadAt(7, "bbb.txt", "notes.txt", 10, 1451606400); // 2016-01-01
    try fx.db.seedUploadAt(8, "ccc.png", "Holiday2.png", 2_000_000, 1797768000);
    const me = try fx.signIn(t0);
    const cases = [_]struct { query: []const u8, shown: []const u8 }{
        .{ .query = "q=holiday", .shown = "Holiday.png" },
        .{ .query = "ext=txt", .shown = "notes.txt" },
        .{ .query = "min=1", .shown = "Holiday.png" },
        .{ .query = "max=1", .shown = "notes.txt" },
        .{ .query = "from=2026-01-01", .shown = "Holiday.png" },
        .{ .query = "to=2016-01-01", .shown = "notes.txt" },
    };
    for (cases) |case| {
        const r = try fx.getQuery("/u/uploads", case.query, me, t0);
        try testing.expectEqual(std.http.Status.ok, r.status);
        try testing.expect(has(r.body, "Matching uploads: 1."));
        try testing.expect(has(r.body, case.shown));
        try testing.expect(!has(r.body, "Holiday2.png"));
        try testing.expect(has(r.body, "Holiday.png") != has(r.body, "notes.txt"));
    }
}

test "search: the dates are days of the user's zone" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "late.png", 1, 1797796800); // 2026-12-20 20:00 UTC, the 21st in Tokyo
    try fx.db.seedPreferences(7, "Asia/Tokyo", 6);
    const me = try fx.signIn(t0);
    try testing.expect(has((try fx.getQuery("/u/uploads", "from=2026-12-21", me, t0)).body, "late.png"));
    try testing.expect(!has((try fx.getQuery("/u/uploads", "to=2026-12-20", me, t0)).body, "late.png"));
}

test "search: the conditions follow the pages, and delete all is not offered" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    for (0..9) |i| {
        const name = try std.fmt.allocPrint(fx.arena(), "f{d}.txt", .{i});
        try fx.db.seedUploadAt(7, name, name, 1, @intCast(1000 + i));
    }
    const me = try fx.signIn(t0);
    const first = try fx.getQuery("/u/uploads", "q=txt", me, t0);
    try testing.expect(has(first.body, "Matching uploads: 9.") and has(first.body, "Page 1 of 2"));
    try testing.expect(has(first.body, "href=\"/u/uploads?page=2&amp;q=txt\""));
    try testing.expect(has(first.body, "value=\"txt\""));
    try testing.expect(!has(first.body, "href=\"/u/uploads/delete\""));
    const second = try fx.getQuery("/u/uploads", "page=2&q=txt", me, t0);
    try testing.expect(has(second.body, "Page 2 of 2") and has(second.body, "/f2.txt\""));
    // a page past the narrowed list
    const one = try fx.getQuery("/u/uploads", "page=5&q=f8", me, t0);
    try testing.expect(has(one.body, "/f8.txt\"") and !has(one.body, "class=\"pagination\""));
    const none = try fx.getQuery("/u/uploads", "page=5&q=zzz", me, t0);
    try testing.expectEqual(std.http.Status.ok, none.status);
    try testing.expect(has(none.body, "Matching uploads: 0.") and has(none.body, "No uploads match these conditions."));
    try testing.expect(!has(none.body, "No uploads found.") and !has(none.body, "<table"));
    try testing.expect(has(none.body, "href=\"/u/uploads\">Clear the search"));
}

test "search: an empty form is the plain list, and what was typed is escaped" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "one.png", 1, 1);
    const me = try fx.signIn(t0);
    const plain = try fx.getQuery("/u/uploads", "q=&ext=&min=&max=&from=&to=", me, t0);
    try testing.expect(has(plain.body, "href=\"/u/uploads/delete\"") and !has(plain.body, "Matching uploads"));
    try testing.expectEqual(@as(u32, 0), fx.db.upload_counts);
    const typed = try fx.getQuery("/u/uploads", "q=%22%3E%3Cscript%3E", me, t0);
    try testing.expect(!has(typed.body, "<script>") and has(typed.body, "value=\"&quot;&gt;&lt;script&gt;\""));
    try testing.expectEqual(@as(u32, 1), fx.db.upload_counts);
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

fn dayStart(year: i64, month: i64, day: i64) i64 {
    return tz.epochDay(year, month, day) * std.time.s_per_day;
}

test "calendar: a day shows its count and the four newest pictures, and links to that day's search" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var th: Thumbs = undefined;
    try th.start(&fx, worker_says_jpeg);
    defer th.deinit();
    const day = dayStart(2027, 1, 10);
    // The numbers of the uploads are 1, 2, 3... in this order.
    for ([_][]const u8{ "a1.png", "a2.png", "a3.png", "a4.png", "a5.png", "note.txt" }, 0..) |name, i| {
        try fx.db.seedUploadAt(7, name, name, 1, day + @as(i64, @intCast(i)));
    }
    try fx.db.seedUploadAt(8, "oth.png", "theirs.png", 1, day + 100);
    try fx.db.seedUploadAt(7, "nul.png", "undated.png", 1, null);
    const me = try fx.signIn(t0);
    const r = try fx.get("/u/uploads/calendar", me, t0); // t0 is 2027-01-15
    try testing.expectEqual(std.http.Status.ok, r.status);
    try testing.expect(has(r.body, ">January 2027<"));
    try testing.expect(has(r.body, "href=\"/u/uploads?from=2027-01-10&amp;to=2027-01-10\""));
    try testing.expect(has(r.body, ">6 files<"));
    try testing.expect(has(r.body, "aria-label=\"January 10, 2027: 6 files\""));
    // The link's name is its text: without the blank a screen reader says "106 files".
    try testing.expect(has(r.body, "<span>10</span> <span class=\"count\">6 files</span>"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.body, "/u/uploads?from="));
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, r.body, "data-src="));
    var at: usize = 0;
    for ([_]u64{ 5, 4, 3, 2 }) |id| {
        const src = try std.fmt.allocPrint(fx.arena(), "data-src=\"/u/uploads/{d}/thumbnail\"", .{id});
        at = std.mem.indexOfPos(u8, r.body, at, src).?;
    }
    // no src of their own: the script gives it
    try testing.expect(!has(r.body, " src=\"/u/uploads/"));
}

test "calendar: without thumbnails a day shows only its count" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "one.png", 1, dayStart(2027, 1, 10));
    const me = try fx.signIn(t0);
    const r = try fx.get("/u/uploads/calendar", me, t0);
    try testing.expect(has(r.body, ">1 file<"));
    try testing.expect(!has(r.body, "<img"));
}

test "calendar: a name the server would not serve gets no picture, and is counted" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var th: Thumbs = undefined;
    try th.start(&fx, worker_says_jpeg);
    defer th.deinit();
    try fx.db.seedUploadAt(7, "../x.png", "legacy.png", 1, dayStart(2027, 1, 10));
    const me = try fx.signIn(t0);
    const r = try fx.get("/u/uploads/calendar", me, t0);
    try testing.expect(has(r.body, ">1 file<"));
    try testing.expect(!has(r.body, "<img") and !has(r.body, "../x.png"));
}

test "calendar: every day's count is what the search of that day finds" {
    const cases = [_]struct { zone: []const u8, year: u16, month: u8, days: u32 }{
        .{ .zone = "UTC", .year = 2026, .month = 12, .days = 31 },
        .{ .zone = "Asia/Tokyo", .year = 2026, .month = 12, .days = 31 },
        .{ .zone = "America/New_York", .year = 2026, .month = 3, .days = 31 }, // the clocks jump on the 8th
        .{ .zone = "America/New_York", .year = 2026, .month = 11, .days = 30 }, // and go back on the 1st
    };
    for (cases) |case| {
        var fx: Fx = undefined;
        try fx.setup("");
        defer fx.deinit();
        try fx.db.seedPreferences(7, case.zone, 6);
        // An upload every 5 h 17 min, from two days before the month to two after: every day has some, and some
        // are close to midnight.
        const first = dayStart(case.year, case.month, 1);
        var t = first - 2 * std.time.s_per_day;
        var i: usize = 0;
        while (t < first + 33 * std.time.s_per_day) : (t += 19_020) {
            const name = try std.fmt.allocPrint(fx.arena(), "f{d}.txt", .{i});
            try fx.db.seedUploadAt(7, name, name, 1, t);
            i += 1;
        }
        const me = try fx.signIn(t0);
        const query = try std.fmt.allocPrint(fx.arena(), "month={d}-{d:0>2}", .{ case.year, case.month });
        const page = try fx.getQuery("/u/uploads/calendar", query, me, t0);
        var links = std.mem.splitSequence(u8, page.body, "href=\"/u/uploads?from=");
        _ = links.first();
        var days: u32 = 0;
        var total: u64 = 0;
        while (links.next()) |part| {
            const date = part[0..10];
            const mark = "class=\"count\">";
            const after = part[std.mem.indexOf(u8, part, mark).? + mark.len ..];
            const count = after[0..std.mem.indexOfScalar(u8, after, ' ').?];
            const found = try fx.getQuery("/u/uploads", try std.fmt.allocPrint(fx.arena(), "from={s}&to={s}", .{ date, date }), me, t0);
            try testing.expect(has(found.body, try std.fmt.allocPrint(fx.arena(), "Matching uploads: {s}.", .{count})));
            days += 1;
            total += try std.fmt.parseInt(u64, count, 10);
        }
        try testing.expectEqual(case.days, days);
        const whole = try fx.getQuery("/u/uploads", try std.fmt.allocPrint(fx.arena(), "from={d}-{d:0>2}-01&to={d}-{d:0>2}-{d}", .{ case.year, case.month, case.year, case.month, case.days }), me, t0);
        try testing.expect(has(whole.body, try std.fmt.allocPrint(fx.arena(), "Matching uploads: {d}.", .{total})));
    }
}

test "calendar: the month asked for, this month of the user's zone otherwise, and none past the ends" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const asked = try fx.getQuery("/u/uploads/calendar", "month=2026-12", me, t0);
    try testing.expect(has(asked.body, ">December 2026<"));
    for ([_][]const u8{
        "2025-12\" aria-label=\"Previous year (2025)\">« 2025<",
        "2026-11\" aria-label=\"Previous month (Nov 2026)\">‹ Nov<",
        "2027-01\" aria-label=\"Next month (Jan 2027)\">Jan ›<",
        "2027-12\" aria-label=\"Next year (2027)\">2027 »<",
    }) |link| {
        try testing.expect(has(asked.body, try std.fmt.allocPrint(fx.arena(), "href=\"/u/uploads/calendar?month={s}", .{link})));
    }
    const oldest = try fx.getQuery("/u/uploads/calendar", "month=1970-01", me, t0);
    try testing.expect(has(oldest.body, ">January 1970<") and !has(oldest.body, "month=1969"));
    try testing.expect(has(oldest.body, "month=1970-02") and has(oldest.body, "month=1971-01"));
    const newest = try fx.getQuery("/u/uploads/calendar", "month=9999-12", me, t0);
    try testing.expect(has(newest.body, "month=9999-11") and !has(newest.body, "month=10000"));
    for ([_][]const u8{ "month=2026-13", "month=abc", "month=" }) |query| {
        try testing.expect(has((try fx.getQuery("/u/uploads/calendar", query, me, t0)).body, ">January 2027<"));
    }

    // 2026-12-31 20:00 UTC is already January in Tokyo.
    var tokyo: Fx = undefined;
    try tokyo.setup("");
    defer tokyo.deinit();
    const now_ms = (dayStart(2026, 12, 31) + 20 * 3600) * 1000;
    const utc_user = try tokyo.signIn(now_ms);
    try testing.expect(has((try tokyo.get("/u/uploads/calendar", utc_user, now_ms)).body, ">December 2026<"));
    try tokyo.db.seedPreferences(7, "Asia/Tokyo", 6);
    try testing.expect(has((try tokyo.get("/u/uploads/calendar", utc_user, now_ms)).body, ">January 2027<"));
}

test "calendar: today is marked, on the clocks of the user's zone and only in its month" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0); // t0 is 2027-01-15
    const mark = "<td class=\"today\" aria-current=\"date\">";
    const january = try fx.get("/u/uploads/calendar", me, t0);
    try testing.expect(has(january.body, mark ++ "<span class=\"day\">15</span>"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, january.body, "aria-current"));
    // With uploads the day is a link, and that is what a screen reader lands on: it says so too.
    try fx.db.seedUploadAt(7, "t.txt", "today.txt", 1, dayStart(2027, 1, 15));
    const uploaded = try fx.get("/u/uploads/calendar", me, t0);
    try testing.expect(has(uploaded.body, mark ++ "<a href=\"/u/uploads?from=2027-01-15&amp;to=2027-01-15\" aria-label=\"January 15, 2027: 1 file\" aria-current=\"date\">"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, uploaded.body, "aria-current"));
    const december = try fx.getQuery("/u/uploads/calendar", "month=2026-12", me, t0);
    try testing.expect(!has(december.body, "aria-current") and !has(december.body, "class=\"today\""));

    // 2026-12-31 20:00 UTC is already 1 January in Tokyo.
    var late: Fx = undefined;
    try late.setup("");
    defer late.deinit();
    const now_ms = (dayStart(2026, 12, 31) + 20 * 3600) * 1000;
    const user = try late.signIn(now_ms);
    try testing.expect(has((try late.get("/u/uploads/calendar", user, now_ms)).body, mark ++ "<span class=\"day\">31</span>"));
    try late.db.seedPreferences(7, "Asia/Tokyo", 6);
    try testing.expect(has((try late.get("/u/uploads/calendar", user, now_ms)).body, mark ++ "<span class=\"day\">1</span>"));
}

test "calendar: needs a session, takes only GET, and keeps the base path" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var th: Thumbs = undefined;
    try th.start(&fx, worker_says_jpeg);
    defer th.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "one.png", 1, dayStart(2027, 1, 10));
    try testing.expectEqualStrings("/z/login", (try fx.get("/z/u/uploads/calendar", null, t0)).location.?);
    const me = try fx.signIn(t0);
    const r = try fx.get("/z/u/uploads/calendar", me, t0);
    for ([_][]const u8{
        "href=\"/z/u/uploads?from=2027-01-10&amp;to=2027-01-10\"",
        "data-src=\"/z/u/uploads/1/thumbnail\"",
        "href=\"/z/u/uploads/calendar?month=2026-12\"",
        "href=\"/z/u/uploads\">Back to My Uploads",
        "<script src=\"/z/assets/calendar.js\"></script>",
    }) |part| {
        try testing.expect(has(r.body, part));
    }
    try testing.expect(has((try fx.get("/z/u/uploads", me, t0)).body, "href=\"/z/u/uploads/calendar\">Calendar<"));
    try testing.expectEqual(std.http.Status.method_not_allowed, (try fx.post("/z/u/uploads/calendar", "", me, t0)).status);
    // `calendar` as the name of an upload to delete is still that route.
    try testing.expectEqual(std.http.Status.not_found, (try fx.get("/z/u/uploads/calendar/delete", me, t0)).status);
}

const FakeDb = @import("../fake_db.zig").FakeDb;

fn exists(fx: *Fx, name: []const u8) !bool {
    return (try fx.db.findUploadByName(fx.arena(), 7, name)) != null;
}

test "GET asks and changes nothing; POST deletes the row, the file and PHP's thumbnail" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "one.png", 4, 1);
    try fx.putFile(7, "aaa.png");
    var a: [160]u8 = undefined;
    var b: [160]u8 = undefined;
    const file = try storage_path.relativePath(&a, 7, "aaa.png");
    const thumb = try storage_path.thumbnailPath(&b, 7, "aaa.png");
    const me = try fx.signIn(t0);
    const asked = try fx.get("/u/uploads/aaa.png/delete", me, t0);
    try testing.expectEqual(std.http.Status.ok, asked.status);
    try testing.expect(has(asked.body, "one.png"));
    try testing.expect(try exists(&fx, "aaa.png") and fx.hasFile(file) and fx.hasFile(thumb));
    const done = try fx.signedPost("/u/uploads/aaa.png/delete", me, "", t0);
    try testing.expectEqual(std.http.Status.see_other, done.status);
    try testing.expectEqualStrings("/u/uploads?done=deleted", done.location.?);
    try testing.expect(!try exists(&fx, "aaa.png") and !fx.hasFile(file) and !fx.hasFile(thumb));
    try testing.expect(fx.hasFile(std.fs.path.dirname(file).?)); // the directory stays
    try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost("/u/uploads/aaa.png/delete", me, "", t0)).status);
}

test "someone else's upload, an unknown one and a name outside the allowlist are all 404" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(8, "oth.png", "theirs.png", 4, 1);
    try fx.putFile(8, "oth.png");
    var a: [160]u8 = undefined;
    const theirs = try storage_path.relativePath(&a, 8, "oth.png");
    const me = try fx.signIn(t0);
    for ([_][]const u8{ "/u/uploads/oth.png/delete", "/u/uploads/nope.png/delete", "/u/uploads/..png/delete", "/u/uploads/a%2Fb/delete", "/u/uploads//delete", "/u/uploads/a/b/delete" }) |path| {
        try testing.expectEqual(std.http.Status.not_found, (try fx.get(path, me, t0)).status);
        try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost(path, me, "", t0)).status);
    }
    try testing.expect(fx.hasFile(theirs));
    try testing.expectEqual(@as(usize, 1), fx.db.uploads.items.len);
}

test "a deletion needs the session, the token and the Origin" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "one.png", 4, 1);
    const me = try fx.signIn(t0);
    const token = try fx.csrfOf(me, t0);
    const good = try std.fmt.allocPrint(fx.arena(), "csrf={s}", .{token});
    for ([_][]const u8{ "/u/uploads/aaa.png/delete", "/u/uploads/delete" }) |path| {
        const bad = try std.fmt.allocPrint(fx.arena(), "csrf={s}", .{try fixture.wrongToken(fx.arena(), token)});
        try testing.expectEqual(std.http.Status.forbidden, (try fx.post(path, bad, me, t0)).status);
        try testing.expectEqual(std.http.Status.forbidden, (try fx.post(path, "", me, t0)).status);
        try testing.expectEqual(std.http.Status.forbidden, (try fx.call(.{ .method = .POST, .path = path, .host = fixture.host, .origin = "https://evil.example", .cookie = me, .body = good, .client_ip = "198.51.100.1" }, t0)).status);
        try testing.expectEqualStrings("/login", (try fx.post(path, good, null, t0)).location.?);
    }
    // The session ends while the confirmation page is open.
    _ = try fx.post("/logout", good, me, t0);
    const late = try fx.post("/u/uploads/aaa.png/delete", good, me, t0);
    try testing.expectEqualStrings("/login", late.location.?);
    try testing.expect(try exists(&fx, "aaa.png"));
}

test "a row whose file is already gone can still be deleted" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "orphan.png", 4, 1);
    const me = try fx.signIn(t0);
    try testing.expect(has((try fx.get("/u/uploads", me, t0)).body, "orphan.png"));
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/u/uploads/aaa.png/delete", me, "", t0)).status);
    try testing.expectEqual(@as(usize, 0), fx.db.uploads.items.len);
}

test "delete all: this user's rows in batches, nothing of others, nothing added meanwhile" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    for (0..250) |i| {
        const name = try std.fmt.allocPrint(fx.arena(), "n{d}.txt", .{i});
        try fx.db.seedUploadAt(7, name, name, 1, 1);
    }
    try fx.db.seedUploadAt(8, "oth.png", "theirs.png", 4, 1);
    try fx.putFile(7, "n0.txt");
    try fx.putFile(7, "n249.txt");
    try fx.putFile(8, "oth.png");
    var c: [160]u8 = undefined;
    const theirs = try storage_path.relativePath(&c, 8, "oth.png");
    var a: [160]u8 = undefined;
    var b: [160]u8 = undefined;
    const first = try storage_path.relativePath(&a, 7, "n0.txt");
    const last = try storage_path.thumbnailPath(&b, 7, "n249.txt");
    const Late = struct {
        db: *FakeDb,
        added: bool = false,
        fn run(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.added) return;
            self.added = true;
            self.db.seedUploadAt(7, "late.txt", "late.txt", 1, 2) catch unreachable;
        }
    };
    var late: Late = .{ .db = &fx.db };
    fx.db.during_delete = .{ .ctx = &late, .run = Late.run };
    const me = try fx.signIn(t0);
    try testing.expect(has((try fx.get("/u/uploads/delete", me, t0)).body, "Delete all 250 uploads?"));
    const done = try fx.signedPost("/u/uploads/delete", me, "", t0);
    try testing.expectEqualStrings("/u/uploads?done=deleted_all", done.location.?);
    try testing.expectEqual(@as(usize, 2), fx.db.uploads.items.len); // theirs and the late one
    try testing.expect(try exists(&fx, "late.txt"));
    try testing.expect(fx.db.list_batches >= 3);
    try testing.expect(!fx.hasFile(first) and !fx.hasFile(last));
    try testing.expect(fx.hasFile(theirs));
}

test "HEAD on the delete pages deletes nothing" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "abc.png", "one.png", 4, 1);
    try fx.putFile(7, "abc.png");
    const me = try fx.signIn(t0);
    for ([_][]const u8{ "/u/uploads/abc.png/delete", "/u/uploads/delete" }) |path| {
        const r = try fx.call(.{ .method = .HEAD, .path = path, .host = fixture.host, .cookie = me, .client_ip = "203.0.113.5" }, t0);
        try testing.expectEqual(std.http.Status.ok, r.status);
    }
    try testing.expectEqual(@as(usize, 1), fx.db.uploads.items.len);
    try testing.expect(try exists(&fx, "abc.png"));
}

test "an original name with markup comes out as text on the list and the confirm page" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "abc.png", "<script>\"x\"</script>.png", 4, 1);
    const me = try fx.signIn(t0);
    for ([_][]const u8{ "/u/uploads", "/u/uploads/abc.png/delete" }) |path| {
        const body = (try fx.get(path, me, t0)).body;
        try testing.expect(has(body, "&lt;script&gt;"));
        try testing.expect(!has(body, "<script>\""));
    }
}

test "delete all stopped by a database failure can be run again" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    for (0..5) |i| {
        const name = try std.fmt.allocPrint(fx.arena(), "n{d}.txt", .{i});
        try fx.db.seedUploadAt(7, name, name, 1, 1);
    }
    const me = try fx.signIn(t0);
    fx.db.fail_delete_after = 2;
    try testing.expectError(error.ConnectionLost, fx.signedPost("/u/uploads/delete", me, "", t0));
    try testing.expectEqual(@as(usize, 3), fx.db.uploads.items.len);
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/u/uploads/delete", me, "", t0)).status);
    try testing.expectEqual(@as(usize, 0), fx.db.uploads.items.len);
}

/// Takes the row called `name` away while a deletion is under way, as another request would.
const Rival = struct {
    db: *FakeDb,
    name: []const u8,
    fn run(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.db.during_delete = null;
        self.db.deleteUploadByName(self.name) catch unreachable;
    }
};

test "a row another request removed first is not recorded as deleted here" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const names_of = [_][]const u8{ "abc.png", "def.png", "ghi.png" };
    for (names_of) |name| {
        try fx.db.seedUploadAt(7, name, name, 4, 1);
        try fx.putFile(7, name);
    }
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();

    var rival: Rival = .{ .db = &fx.db, .name = "abc.png" };
    fx.db.during_delete = .{ .ctx = &rival, .run = Rival.run };
    const one = try fx.signedPost("/u/uploads/abc.png/delete", me, "", t0);
    try testing.expectEqualStrings("/u/uploads?done=deleted", one.location.?);
    try testing.expectEqualStrings("", try fx.takeAudit());

    rival.name = "def.png";
    fx.db.during_delete = .{ .ctx = &rival, .run = Rival.run };
    _ = try fx.signedPost("/u/uploads/delete", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=delete user=7 ip=203.0.113.5 file=ghi.png\n", try fx.takeAudit());

    // The files go all the same.
    for (names_of) |name| {
        var a: [160]u8 = undefined;
        try testing.expect(!fx.hasFile(try storage_path.relativePath(&a, 7, name)));
    }
}

test "a looser collation must not let another spelling delete the upload" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "abc.png", "one.png", 4, 1);
    try fx.putFile(7, "abc.png");
    fx.db.loose_name_match = true;
    const me = try fx.signIn(t0);
    var a: [160]u8 = undefined;
    const file = try storage_path.relativePath(&a, 7, "abc.png");
    try testing.expectEqual(std.http.Status.not_found, (try fx.get("/u/uploads/ABC.PNG/delete", me, t0)).status);
    try testing.expectEqual(std.http.Status.not_found, (try fx.signedPost("/u/uploads/ABC.PNG/delete", me, "", t0)).status);
    try testing.expect(try exists(&fx, "abc.png") and fx.hasFile(file));
    try testing.expectEqual(std.http.Status.see_other, (try fx.signedPost("/u/uploads/abc.png/delete", me, "", t0)).status);
    try testing.expect(!fx.hasFile(file));
}

test "deleteExisting removes the files only of the rows the given delete removed" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    for ([_][]const u8{ "yes.txt", "no.txt" }) |name| {
        try fx.db.seedUploadAt(8, name, name, 1, 1);
        try fx.putFile(8, name);
    }
    const kept = (try fx.db.findUploadByName(fx.arena(), 8, "no.txt")).?;
    const Rows = struct {
        db: *FakeDb,
        keep: u64,
        pub fn delete(rows: @This(), id: u64, _: []const u8) !bool {
            if (id == rows.keep) return false; // a guard refused: the row stays
            return rows.db.deleteUpload(id, 8);
        }
    };
    fx.account = null;
    const handler: ui.Ui(FakeDb) = .{ .cfg = &fx.cfg, .db = &fx.db, .io = testing.io, .state = &fx.state, .root = fx.tmp.dir, .account = &fx.account };
    try deleteExisting(handler, fx.arena(), 8, Rows{ .db = &fx.db, .keep = kept.id });
    var a: [160]u8 = undefined;
    var b: [160]u8 = undefined;
    try testing.expect(!fx.hasFile(try storage_path.relativePath(&a, 8, "yes.txt")));
    try testing.expect(fx.hasFile(try storage_path.relativePath(&b, 8, "no.txt")));
    try testing.expectEqual(@as(u64, 1), (try fx.db.userUploadStats(8)).count);
}

// ---- the thumbnail route ---------------------------------------------------------------------------------------------

const thumbnails = @import("../image/thumbnails.zig");
const image_runner = @import("../image/runner.zig");

/// The thumbnail service of a test, over a shell script that plays the worker.
const Thumbs = struct {
    argv: [3][]const u8,
    runner: image_runner.Runner,
    svc: thumbnails.Service,

    /// The value must stay where it is from here on: the service points into it.
    fn start(self: *Thumbs, fx: *Fx, script: []const u8) !void {
        self.argv = .{ "/bin/sh", "-c", script };
        self.runner = image_runner.Runner.init(testing.io, .{ .argv = &self.argv, .workers = 1, .deadline_ms = 5000, .wait_ms = 200 });
        self.svc = try thumbnails.Service.init(testing.allocator, testing.io, fx.tmp.dir, &self.runner, 16);
        fx.state.thumbs = &self.svc;
    }

    fn deinit(self: *Thumbs) void {
        self.svc.deinit();
    }
};

/// What a worker says for a 4-byte thumbnail that starts like a JPEG.
const worker_says_jpeg = "printf '\\000\\000\\000\\000\\004\\377\\330\\377\\340'";

/// An upload of user 7 whose file is `content`, and the path of its thumbnail.
fn seedPicture(fx: *Fx, name: []const u8, content: []const u8) !u64 {
    try fx.db.seedUploadAt(7, name, name, content.len, 1);
    var a: [160]u8 = undefined;
    const rel = try storage_path.relativePath(&a, 7, name);
    try fx.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(rel).?);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = content });
    return (try fx.db.findUploadByName(fx.arena(), 7, name)).?.id;
}

fn thumbPath(fx: *Fx, id: u64) ![]const u8 {
    return std.fmt.allocPrint(fx.arena(), "/u/uploads/{d}/thumbnail", .{id});
}

test "thumbnail: the first request makes it, and the answer carries its type and the cache headers" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var th: Thumbs = undefined;
    try th.start(&fx, worker_says_jpeg);
    defer th.deinit();
    const id = try seedPicture(&fx, "aaa.png", "GIF89a....");
    const me = try fx.signIn(t0);
    const r = try fx.get(try thumbPath(&fx, id), me, t0);
    try testing.expectEqual(std.http.Status.ok, r.status);
    try testing.expectEqualStrings("image/jpeg", r.content_type);
    try testing.expectEqualStrings("private, max-age=3600", r.cache_control);
    try testing.expectEqualStrings("\xff\xd8\xff\xe0", r.body);
    var buf: [160]u8 = undefined;
    try testing.expect(fx.hasFile(try storage_path.thumbnailPath(&buf, 7, "aaa.png")));
    // HEAD is the same answer (the server leaves the body out).
    const head = try fx.call(.{ .method = .HEAD, .path = try thumbPath(&fx, id), .host = fixture.host, .cookie = me, .client_ip = "203.0.113.5" }, t0);
    try testing.expectEqual(std.http.Status.ok, head.status);
}

test "thumbnail: someone else's upload, an unknown number and a name outside the allowlist are 404, a post is 405" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var th: Thumbs = undefined;
    try th.start(&fx, worker_says_jpeg);
    defer th.deinit();
    try fx.db.seedUploadAt(8, "oth.png", "theirs.png", 4, 1);
    const theirs = (try fx.db.findUploadByName(fx.arena(), 8, "oth.png")).?.id;
    try fx.db.seedUploadAt(7, "..x.png", "legacy.png", 4, 1);
    const odd = (try fx.db.findUploadByName(fx.arena(), 7, "..x.png")).?.id;
    const me = try fx.signIn(t0);
    for ([_]u64{ theirs, 999, odd }) |id| {
        try testing.expectEqual(std.http.Status.not_found, (try fx.get(try thumbPath(&fx, id), me, t0)).status);
    }
    for ([_][]const u8{ "/u/uploads/x/thumbnail", "/u/uploads//thumbnail", "/u/uploads/-1/thumbnail", "/u/uploads/99999999999999999999999/thumbnail" }) |path| {
        try testing.expectEqual(std.http.Status.not_found, (try fx.get(path, me, t0)).status);
    }
    const mine = try seedPicture(&fx, "mine.png", "GIF89a....");
    const posted = try fx.post(try thumbPath(&fx, mine), "", me, t0);
    try testing.expectEqual(std.http.Status.method_not_allowed, posted.status);
    try testing.expectEqualStrings("GET, HEAD", posted.allow.?);
    // Nobody who is not signed in is told anything.
    try testing.expectEqualStrings("/login", (try fx.get(try thumbPath(&fx, mine), null, t0)).location.?);
}

test "thumbnail: with no service, or when none can be made, the answer is the file itself" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const png = try seedPicture(&fx, "aaa.png", "GIF89a....");
    const webp = try seedPicture(&fx, "bbb.webp", "RIFF....WEBP");
    const me = try fx.signIn(t0);
    // Off: even a thumbnail PHP made is not served.
    var a: [160]u8 = undefined;
    const rel = try storage_path.thumbnailPath(&a, 7, "aaa.png");
    try fx.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(rel).?);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = "\xff\xd8\xff\xe0" });
    const off = try fx.get(try thumbPath(&fx, png), me, t0);
    try testing.expectEqual(std.http.Status.found, off.status);
    try testing.expectEqualStrings("/aaa.png", off.location.?);

    var th: Thumbs = undefined;
    try th.start(&fx, "exit 1");
    defer th.deinit();
    // Not a picture the worker takes.
    const w = try fx.get(try thumbPath(&fx, webp), me, t0);
    try testing.expectEqual(std.http.Status.found, w.status);
    try testing.expectEqualStrings("/bbb.webp", w.location.?);
    // A worker that fails, and then the memory of it.
    try fx.tmp.dir.deleteFile(testing.io, rel);
    for (0..2) |_| {
        const failed = try fx.get(try thumbPath(&fx, png), me, t0);
        try testing.expectEqual(std.http.Status.found, failed.status);
        try testing.expectEqualStrings("/aaa.png", failed.location.?);
    }
    try testing.expect(!fx.hasFile(rel));
}

test "a deletion is recorded, and delete all records every file" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    for ([_][]const u8{ "aaa.png", "bbb.png", "ccc.png" }) |name| try fx.db.seedUploadAt(7, name, name, 4, 1);
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    _ = try fx.signedPost("/u/uploads/aaa.png/delete", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=delete user=7 ip=203.0.113.5 file=aaa.png\n", try fx.takeAudit());
    _ = try fx.signedPost("/u/uploads/delete", me, "", t0);
    const all = try fx.takeAudit();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, all, "level=info scope=audit event=delete user=7 ip=203.0.113.5 file="));
    for ([_][]const u8{ "file=bbb.png\n", "file=ccc.png\n" }) |line| try testing.expect(std.mem.indexOf(u8, all, line) != null);
}
