//! The pages of the account requests (2d spec, section 9). The markup is in views/requests.zt.
const std = @import("std");
const pages = @import("pages.zig");
const views = @import("views/requests.zig");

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

pub fn list(arena: std.mem.Allocator, ctx: pages.Ctx, v: ListView) pages.Error![]const u8 {
    return pages.render(arena, views.List, .{ try pages.shell(arena, ctx, "Account Requests", v.signed), v });
}

pub const ConfirmView = struct {
    signed: pages.Signed,
    id: u64,
    name: []const u8,
    email: []const u8,
};

pub fn confirmReject(arena: std.mem.Allocator, ctx: pages.Ctx, v: ConfirmView) pages.Error![]const u8 {
    return pages.render(arena, views.ConfirmReject, .{ try pages.shell(arena, ctx, "Reject request", v.signed), v });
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
    // the two buttons stand apart
    try std.testing.expect(std.mem.indexOf(u8, html, "</form> <a role=\"button\" class=\"contrast\"") != null);
    const ask = try confirmReject(a, ctx, .{ .signed = me, .id = 8, .name = "<i>n", .email = "u@example.com" });
    try std.testing.expect(std.mem.indexOf(u8, ask, "&lt;i&gt;n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ask, "action=\"/z/a/users/8/reject\"") != null);
}
