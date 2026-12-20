//! The upload list and the deletion confirmations (2b spec, sections 4 and 5).
const std = @import("std");
const names = @import("../names.zig");
const pages = @import("pages.zig");
const Html = @import("html.zig").Html;

pub const Row = struct {
    name: []const u8,
    original_name: []const u8,
    size: []const u8,
    views: u64,
    uploaded: []const u8,
};

pub const ListView = struct {
    signed: pages.Signed,
    message: ?pages.Message = null,
    /// `UPLOAD_URL`, with its trailing slash.
    upload_url: []const u8,
    rows: []const Row,
    page: u64,
    last_page: u64,
};

/// Shown as a picture in the list. By the extension only; the browser decides what it can draw.
fn isImage(name: []const u8) bool {
    const ext = names.extensionOf(name);
    for ([_][]const u8{ "jpg", "jpeg", "png", "gif", "webp" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

fn number(h: *Html, n: u64) pages.Error!void {
    try h.text(try std.fmt.allocPrint(h.arena, "{d}", .{n}));
}

fn pageLink(h: *Html, ctx: pages.Ctx, page: u64, label: []const u8) pages.Error!void {
    try h.raw("<a");
    try pages.path(h, ctx, "href", try std.fmt.allocPrint(h.arena, "/u/uploads?page={d}", .{page}));
    try h.raw(">");
    try h.text(label);
    try h.raw("</a>");
}

/// One line of the table. A name outside the allowlist (a row the server would not serve either)
/// gets no link, no picture and no button.
fn listRow(h: *Html, ctx: pages.Ctx, v: ListView, r: Row) pages.Error!void {
    const usable = names.isValidName(r.name);
    const url = try std.fmt.allocPrint(h.arena, "{s}{s}", .{ v.upload_url, r.name });
    try h.raw("<tr><td>");
    if (usable and isImage(r.name)) {
        try h.raw("<a");
        try h.attr("href", url);
        // From this origin, whatever UPLOAD_URL says: the CSP allows images from 'self' only.
        try h.raw("><img loading=\"lazy\" alt=\"\"");
        try h.attr("src", try std.fmt.allocPrint(h.arena, "/{s}", .{r.name}));
        try h.raw("></a>");
    }
    try h.raw("</td><td class=\"name\">");
    if (usable) {
        try h.raw("<a");
        try h.attr("href", url);
        try h.raw(">");
        try h.text(r.original_name);
        try h.raw("</a>");
    } else {
        try h.text(r.original_name);
    }
    try h.raw("</td><td>");
    try h.text(r.size);
    try h.raw("</td><td>");
    try number(h, r.views);
    try h.raw("</td><td>");
    try h.text(r.uploaded);
    try h.raw("</td><td>");
    if (usable) {
        try h.raw("<form method=\"post\"");
        try pages.path(h, ctx, "action", try std.fmt.allocPrint(h.arena, "/u/uploads/{s}/delete", .{r.name}));
        try h.raw("><input type=\"hidden\" name=\"csrf\"");
        try h.attr("value", v.signed.csrf);
        try h.raw("><button type=\"submit\" class=\"secondary\">Delete</button></form>");
    }
    try h.raw("</td></tr>\n");
}

pub fn list(arena: std.mem.Allocator, ctx: pages.Ctx, v: ListView) pages.Error![]const u8 {
    var h = Html.init(arena);
    try pages.begin(&h, ctx, "My Uploads", v.signed);
    try h.raw("<h1>My Uploads</h1>\n");
    if (v.message) |m| try pages.notice(&h, m);
    if (v.rows.len == 0) {
        try h.raw("<p>No uploads found.</p>\n");
    } else {
        try h.raw("<p><a role=\"button\" class=\"secondary outline\"");
        try pages.path(&h, ctx, "href", "/u/uploads/delete");
        try h.raw(">Delete all uploads</a></p>\n<div class=\"overflow-auto\"><table class=\"uploads\">\n");
        try h.raw("<thead><tr><th>Preview</th><th>Name</th><th>Size</th><th>Views</th><th>Uploaded</th><th></th></tr></thead>\n<tbody>\n");
        for (v.rows) |r| try listRow(&h, ctx, v, r);
        try h.raw("</tbody>\n</table></div>\n");
    }
    if (v.last_page > 1) {
        try h.raw("<p class=\"pagination\">");
        if (v.page > 1) try pageLink(&h, ctx, v.page - 1, "Previous");
        try h.raw("<span>Page ");
        try number(&h, v.page);
        try h.raw(" of ");
        try number(&h, v.last_page);
        try h.raw("</span>");
        if (v.page < v.last_page) try pageLink(&h, ctx, v.page + 1, "Next");
        try h.raw("</p>\n");
    }
    try pages.end(&h);
    return h.finish();
}

pub const ConfirmView = struct {
    signed: pages.Signed,
    name: []const u8,
    original_name: []const u8,
};

/// The form that does it, and the way back.
fn confirmForm(h: *Html, ctx: pages.Ctx, action: []const u8, csrf: []const u8) pages.Error!void {
    try h.raw("<form method=\"post\"");
    try pages.path(h, ctx, "action", action);
    try h.raw("><input type=\"hidden\" name=\"csrf\"");
    try h.attr("value", csrf);
    try h.raw("><button type=\"submit\" class=\"contrast\">Delete</button></form>\n<p><a");
    try pages.path(h, ctx, "href", "/u/uploads");
    try h.raw(">Back to My Uploads</a></p>\n");
}

/// `name` satisfies names.isValidName (the handler checked).
pub fn confirmDelete(arena: std.mem.Allocator, ctx: pages.Ctx, v: ConfirmView) pages.Error![]const u8 {
    var h = Html.init(arena);
    try pages.begin(&h, ctx, "Delete upload", v.signed);
    try h.raw("<article>\n<h1>Delete upload</h1>\n<p>Delete <strong>");
    try h.text(v.original_name);
    try h.raw("</strong> (");
    try h.text(v.name);
    try h.raw(")? This cannot be undone.</p>\n");
    try confirmForm(&h, ctx, try std.fmt.allocPrint(arena, "/u/uploads/{s}/delete", .{v.name}), v.signed.csrf);
    try h.raw("</article>\n");
    try pages.end(&h);
    return h.finish();
}

pub fn confirmDeleteAll(arena: std.mem.Allocator, ctx: pages.Ctx, signed: pages.Signed) pages.Error![]const u8 {
    var h = Html.init(arena);
    try pages.begin(&h, ctx, "Delete all uploads", signed);
    try h.raw("<article>\n<h1>Delete all uploads</h1>\n<p>Delete all ");
    try number(&h, signed.upload_count);
    try h.raw(" uploads? This cannot be undone.</p>\n");
    try confirmForm(&h, ctx, "/u/uploads/delete", signed.csrf);
    try h.raw("</article>\n");
    try pages.end(&h);
    return h.finish();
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
    const page = try list(a, test_ctx, view(&.{.{ .name = "aB3.PNG", .original_name = "<img src=x>\"'.png", .size = "1.5 KB", .views = 12, .uploaded = "2026-12-20 21:00:00 JST" }}, 1, 1));
    try testing.expect(has(page, "<img loading=\"lazy\" alt=\"\" src=\"/aB3.PNG\">"));
    try testing.expect(has(page, "href=\"https://files.example.com/aB3.PNG\""));
    try testing.expect(has(page, "&lt;img src=x&gt;&quot;&#39;.png"));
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
        .{ .name = "a.svg", .original_name = "drawing.svg", .size = "1 B", .views = 0, .uploaded = "-" },
        .{ .name = "../x.png", .original_name = "legacy.png", .size = "1 B", .views = 0, .uploaded = "-" },
    }, 1, 1));
    try testing.expect(!has(page, "<img"));
    try testing.expect(has(page, "legacy.png"));
    try testing.expect(!has(page, "../x.png"));
}

test "list: pagination links, and the empty list" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const row = [_]Row{.{ .name = "a.txt", .original_name = "a.txt", .size = "1 B", .views = 0, .uploaded = "-" }};
    const middle = try list(a, test_ctx, view(&row, 2, 3));
    try testing.expect(has(middle, "href=\"/z/u/uploads?page=1\""));
    try testing.expect(has(middle, "href=\"/z/u/uploads?page=3\""));
    try testing.expect(has(middle, "Page 2 of 3"));
    const empty = try list(a, test_ctx, view(&.{}, 1, 1));
    try testing.expect(has(empty, "No uploads found."));
    try testing.expect(!has(empty, "<table") and !has(empty, "/u/uploads/delete"));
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
