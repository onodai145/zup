//! The pages of the account requests (2d spec, section 9). As in pages.zig, every value goes
//! through `Html.text` / `Html.attr`.
const std = @import("std");
const Html = @import("html.zig").Html;
const pages = @import("pages.zig");
const uploads_pages = @import("uploads_pages.zig");

pub const Row = struct {
    id: u64,
    name: []const u8,
    email: []const u8,
    registered: []const u8,
};

pub const ListView = struct {
    signed: pages.Signed,
    message: ?pages.Message = null,
    rows: []const Row,
    page: u64,
    last_page: u64,
};

fn userPath(h: *Html, id: u64, rest: []const u8) pages.Error![]const u8 {
    return std.fmt.allocPrint(h.arena, "/a/users/{d}{s}", .{ id, rest });
}

pub fn list(arena: std.mem.Allocator, ctx: pages.Ctx, v: ListView) pages.Error![]const u8 {
    var h = Html.init(arena);
    try pages.begin(&h, ctx, "Account Requests", v.signed);
    try h.raw("<h1>Account Requests</h1>\n");
    if (v.message) |m| try pages.notice(&h, m);
    if (v.rows.len == 0) {
        try h.raw("<p>No pending requests.</p>\n");
    } else {
        try h.raw("<div class=\"overflow-auto\"><table class=\"users requests\">\n");
        try h.raw("<thead><tr><th>Name</th><th>Email</th><th>Registered</th><th></th></tr></thead>\n<tbody>\n");
        for (v.rows) |r| {
            try h.raw("<tr><td class=\"name\">");
            try h.text(r.name);
            try h.raw("</td><td>");
            try h.text(r.email);
            try h.raw("</td><td>");
            try h.text(r.registered);
            try h.raw("</td><td><form method=\"post\"");
            try pages.path(&h, ctx, "action", try userPath(&h, r.id, "/accept"));
            try h.raw("><input type=\"hidden\" name=\"csrf\"");
            try h.attr("value", v.signed.csrf);
            try h.raw("><button type=\"submit\" class=\"secondary\">Accept</button></form> <a role=\"button\" class=\"contrast\"");
            try pages.path(&h, ctx, "href", try userPath(&h, r.id, "/reject"));
            try h.raw(">Reject</a></td></tr>\n");
        }
        try h.raw("</tbody>\n</table></div>\n");
    }
    try uploads_pages.pagination(&h, ctx, "/a/users/requests", v.page, v.last_page);
    try pages.end(&h);
    return h.finish();
}

pub const ConfirmView = struct {
    signed: pages.Signed,
    id: u64,
    name: []const u8,
    email: []const u8,
};

pub fn confirmReject(arena: std.mem.Allocator, ctx: pages.Ctx, v: ConfirmView) pages.Error![]const u8 {
    var h = Html.init(arena);
    try pages.begin(&h, ctx, "Reject request", v.signed);
    try h.raw("<article>\n<h1>Reject request</h1>\n<p>Reject the request of <strong>");
    try h.text(v.name);
    try h.raw("</strong> (");
    try h.text(v.email);
    try h.raw(")? The account is deleted, and the person is told by mail. This cannot be undone.</p>\n<form method=\"post\"");
    try pages.path(&h, ctx, "action", try userPath(&h, v.id, "/reject"));
    try h.raw("><input type=\"hidden\" name=\"csrf\"");
    try h.attr("value", v.signed.csrf);
    try h.raw("><button type=\"submit\" class=\"contrast\">Reject</button></form>\n<p><a");
    try pages.path(&h, ctx, "href", "/a/users/requests");
    try h.raw(">Back to Requests</a></p>\n</article>\n");
    try pages.end(&h);
    return h.finish();
}

test "the pages escape what they show, and the forms post below the prefix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: pages.Ctx = .{ .site_name = "Site", .base = "/z" };
    const me: pages.Signed = .{ .csrf = "TOKEN", .admin = true };
    const html = try list(a, ctx, .{ .signed = me, .rows = &.{.{ .id = 8, .name = "<b>n", .email = "u&v@example.com", .registered = "2026-12-23 01:02" }}, .page = 1, .last_page = 1 });
    try std.testing.expect(std.mem.indexOf(u8, html, "<b>n") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "&lt;b&gt;n") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "u&amp;v@example.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<table class=\"users requests\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "action=\"/z/a/users/8/accept\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "name=\"csrf\" value=\"TOKEN\"") != null);
    const ask = try confirmReject(a, ctx, .{ .signed = me, .id = 8, .name = "<i>n", .email = "u@example.com" });
    try std.testing.expect(std.mem.indexOf(u8, ask, "&lt;i&gt;n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ask, "action=\"/z/a/users/8/reject\"") != null);
}
