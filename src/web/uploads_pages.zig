//! The upload list and the deletion confirmations (2b spec, sections 4 and 5). The markup is in views/uploads.zt.
const std = @import("std");
const names = @import("../names.zig");
const pages = @import("pages.zig");
const upload_filter = @import("upload_filter.zig");
const views = @import("views/uploads.zig");

pub const Row = struct {
    /// The number of the upload: the thumbnail is asked for by it.
    id: u64,
    name: []const u8,
    original_name: []const u8,
    size: []const u8,
    views: u64,
    uploaded: []const u8,
};

/// The search form above the list (Issue #37).
pub const Search = struct {
    fields: upload_filter.Fields = .{},
    /// The conditions for the pager's links (upload_filter.Parsed.query).
    query: []const u8 = "",
    /// How many uploads match; null without a condition.
    matches: ?u64 = null,
};

pub const ListView = struct {
    signed: pages.Signed,
    message: ?pages.Message = null,
    /// `UPLOAD_URL`, with its trailing slash.
    upload_url: []const u8,
    rows: []const Row,
    page: u64,
    last_page: u64,
    search: Search = .{},
};

/// Shown as a picture in the list. By the extension only; the browser decides what it can draw.
pub fn isImage(name: []const u8) bool {
    const ext = names.extensionOf(name);
    for ([_][]const u8{ "jpg", "jpeg", "png", "gif", "webp" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

pub const TableView = struct {
    csrf: []const u8,
    /// `UPLOAD_URL`, with its trailing slash.
    upload_url: []const u8,
    rows: []const Row,
    /// The delete form of a row posts to `{delete_under}/{name}/delete`.
    delete_under: []const u8 = "/u/uploads",
    /// False for a banned owner: the files are not served, so no link and no picture.
    served: bool = true,
    can_delete: bool = true,
    /// The pictures are the thumbnails of `/u/uploads/{id}/thumbnail`, which only the owner may ask for. Off, they
    /// are the files themselves (an admin looks at the list of somebody else).
    thumbnails: bool = false,
};

pub fn list(arena: std.mem.Allocator, ctx: pages.Ctx, v: ListView) pages.Error![]const u8 {
    return pages.render(arena, views.List, .{ try pages.shell(arena, ctx, "My Uploads", v.signed), v });
}

/// One square of the calendar (Issue #38).
pub const Cell = struct {
    /// 0: before the 1st or after the last day.
    day: u8 = 0,
    /// `YYYY-MM-DD`, for the link to that day's search; empty for a day without uploads.
    date: []const u8 = "",
    /// `1 file`, `3 files`; empty without uploads.
    label: []const u8 = "",
    /// The numbers of the uploads whose thumbnails are shown.
    pictures: []const u64 = &.{},
    /// Today on the clocks of the user's zone.
    today: bool = false,
    /// The name of the link: the date in words and the label. Empty without uploads.
    aria_label: []const u8 = "",
};

pub const MonthLink = struct {
    /// `YYYY-MM`, for `?month=`.
    month: []const u8,
    label: []const u8,
    /// The name of the link in words; it keeps what the label shows.
    aria_label: []const u8,
};

pub const CalendarView = struct {
    signed: pages.Signed,
    /// `December 2026`.
    title: []const u8,
    /// Each null past 1970-01 or 9999-12.
    previous_year: ?MonthLink,
    previous_month: ?MonthLink,
    next_month: ?MonthLink,
    next_year: ?MonthLink,
    /// Sunday first.
    weeks: []const [7]Cell,
};

pub fn calendar(arena: std.mem.Allocator, ctx: pages.Ctx, v: CalendarView) pages.Error![]const u8 {
    return pages.render(arena, views.Calendar, .{ try pages.shell(arena, ctx, "Upload Calendar", v.signed), v });
}

pub const ConfirmView = struct {
    signed: pages.Signed,
    name: []const u8,
    original_name: []const u8,
};

pub const Back = struct { path: []const u8, label: []const u8 };

pub const to_my_uploads: Back = .{ .path = "/u/uploads", .label = "Back to My Uploads" };

/// `name` satisfies names.isValidName (the handler checked).
pub fn confirmDelete(arena: std.mem.Allocator, ctx: pages.Ctx, v: ConfirmView) pages.Error![]const u8 {
    const action = try std.fmt.allocPrint(arena, "/u/uploads/{s}/delete", .{v.name});
    return pages.render(arena, views.ConfirmDelete, .{ try pages.shell(arena, ctx, "Delete upload", v.signed), v, action });
}

pub fn confirmDeleteAll(arena: std.mem.Allocator, ctx: pages.Ctx, signed: pages.Signed) pages.Error![]const u8 {
    return pages.render(arena, views.ConfirmDeleteAll, .{ try pages.shell(arena, ctx, "Delete all uploads", signed), signed });
}

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

const test_ctx: pages.Ctx = .{ .site_name = "uPste", .base = "/z" };

fn view(rows: []const Row, page: u64, last_page: u64) ListView {
    return .{ .signed = .{ .csrf = "TOKEN" }, .upload_url = "https://files.example.com/", .rows = rows, .page = page, .last_page = last_page };
}

test "list: one row with link, preview, delete form; names are escaped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const page = try list(a, test_ctx, view(&.{.{ .id = 5, .name = "aB3.PNG", .original_name = "<img src=x>\"'.png", .size = "1.5 KB", .views = 12, .uploaded = "2026-12-20 21:00:00 JST" }}, 1, 1));
    try testing.expect(has(page, "<img loading=\"lazy\" alt=\"\" src=\"/z/u/uploads/5/thumbnail\">"));
    try testing.expect(!has(page, "src=\"/aB3.PNG\""));
    try testing.expect(has(page, "href=\"https://files.example.com/aB3.PNG\""));
    try testing.expect(has(page, "&lt;img src=x&gt;&quot;&#x27;.png"));
    try testing.expect(!has(page, "<img src=x"));
    try testing.expect(has(page, "1.5 KB") and has(page, ">12<") and has(page, "2026-12-20 21:00:00 JST"));
    try testing.expect(has(page, "action=\"/z/u/uploads/aB3.PNG/delete\""));
    try testing.expect(has(page, "name=\"csrf\" value=\"TOKEN\""));
    try testing.expect(has(page, "href=\"/z/u/uploads/delete\""));
    try testing.expect(!has(page, "class=\"pagination\""));
    try testing.expect(!has(page, " style=") and !has(page, "<script"));
}

test "list: no preview for other files, nothing clickable for a name outside the allowlist" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const page = try list(a, test_ctx, view(&.{
        .{ .id = 2, .name = "a.svg", .original_name = "drawing.svg", .size = "1 B", .views = 0, .uploaded = "-" },
        .{ .id = 3, .name = "../x.png", .original_name = "legacy.png", .size = "1 B", .views = 0, .uploaded = "-" },
    }, 1, 1));
    try testing.expect(!has(page, "<img"));
    try testing.expect(has(page, "legacy.png"));
    try testing.expect(!has(page, "../x.png"));
}

test "list: pagination links, and the empty list" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const row = [_]Row{.{ .id = 4, .name = "a.txt", .original_name = "a.txt", .size = "1 B", .views = 0, .uploaded = "-" }};
    const middle = try list(a, test_ctx, view(&row, 2, 3));
    try testing.expect(has(middle, "href=\"/z/u/uploads?page=1\""));
    try testing.expect(has(middle, "href=\"/z/u/uploads?page=3\""));
    try testing.expect(has(middle, "Page 2 of 3"));
    const empty = try list(a, test_ctx, view(&.{}, 1, 1));
    try testing.expect(has(empty, "No uploads found."));
    try testing.expect(!has(empty, "<table") and !has(empty, "/u/uploads/delete"));
}

test "list: the search form posts nothing, keeps the values and sits under the base path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var v = view(&.{}, 1, 1);
    v.search = .{ .fields = .{ .q = "cat", .ext = "png", .min = "1", .max = "2", .from = "2026-01-01", .to = "2026-02-01" }, .query = "&q=cat", .matches = 0 };
    const page = try list(a, test_ctx, v);
    try testing.expect(has(page, "<form method=\"get\" action=\"/z/u/uploads\">"));
    for ([_][]const u8{ "name=\"q\"", "value=\"cat\"", "value=\"png\"", "value=\"1\"", "value=\"2\"", "value=\"2026-01-01\"", "value=\"2026-02-01\"", "href=\"/z/u/uploads\">Clear the search" }) |part| {
        try testing.expect(has(page, part));
    }
    // The server reads six decimals of a size; the browser says so before it sends a seventh.
    try testing.expect(has(page, "name=\"min\" min=\"0\" step=\"0.000001\""));
    try testing.expect(has(page, "name=\"max\" min=\"0\" step=\"0.000001\""));
}

test "confirmations: the name is escaped, the form posts with the token" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const one = try confirmDelete(a, test_ctx, .{ .signed = .{ .csrf = "TOKEN" }, .name = "aB3.png", .original_name = "\"><script>x</script>" });
    try testing.expect(has(one, "action=\"/z/u/uploads/aB3.png/delete\""));
    try testing.expect(has(one, "name=\"csrf\" value=\"TOKEN\""));
    try testing.expect(!has(one, "<script>x"));
    const all = try confirmDeleteAll(a, test_ctx, .{ .csrf = "TOKEN", .upload_count = 250 });
    try testing.expect(has(all, "Delete all 250 uploads?"));
    try testing.expect(has(all, "action=\"/z/u/uploads/delete\""));
}

test "table: another base for the forms, unserved files without link or picture, no delete button" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = [_]Row{.{ .id = 5, .name = "aB3.png", .original_name = "one.png", .size = "1 B", .views = 0, .uploaded = "-" }};
    const base: TableView = .{ .csrf = "TOKEN", .upload_url = "https://files.example.com/", .rows = &rows, .delete_under = "/a/users/8/uploads" };

    const served = try pages.render(a, views.Table, .{ test_ctx, base });
    try testing.expect(has(served, "action=\"/z/a/users/8/uploads/aB3.png/delete\""));
    try testing.expect(has(served, "src=\"/aB3.png\""));
    try testing.expect(!has(served, "/thumbnail"));

    var hidden = base;
    hidden.served = false;
    const unserved = try pages.render(a, views.Table, .{ test_ctx, hidden });
    try testing.expect(!has(unserved, "<img") and !has(unserved, "https://files.example.com/aB3.png"));
    try testing.expect(has(unserved, "one.png") and has(unserved, "/a/users/8/uploads/aB3.png/delete"));

    var kept = base;
    kept.can_delete = false;
    try testing.expect(!has(try pages.render(a, views.Table, .{ test_ctx, kept }), "<form"));

    const pager = try pages.render(a, views.Pagination, .{ test_ctx, "/a/users", 2, 3, "" });
    try testing.expect(has(pager, "href=\"/z/a/users?page=1\"") and has(pager, "href=\"/z/a/users?page=3\""));
}
