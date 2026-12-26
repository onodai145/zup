//! The registration page (2d spec, section 6). The markup is in views/register.zt.
const std = @import("std");
const pages = @import("pages.zig");
const captcha = @import("../captcha.zig");
const views = @import("views/register.zig");

pub const FormView = struct {
    csrf: []const u8,
    /// The signed time of this form (`csrf.timeToken`); it comes back with the post.
    my_time: []const u8,
    /// Shown again when the form is refused. The passwords never are.
    name: []const u8 = "",
    email: []const u8 = "",
    message: ?pages.Message = null,
    /// The captcha's widget, when it is on (3b spec, section 5.1).
    captcha: ?captcha.Widget = null,
};

pub fn form(arena: std.mem.Allocator, ctx: pages.Ctx, v: FormView) pages.Error![]const u8 {
    return pages.render(arena, views.Form, .{ try pages.shell(arena, ctx, "Register", null), v });
}

test "form: the values come back escaped, the passwords are not fields with a value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const html = try form(arena_state.allocator(), .{ .site_name = "My <Site>", .base = "/z" }, .{
        .csrf = "TOKEN",
        .my_time = "1.abc",
        .name = "\"><script>",
        .email = "a&b@example.com",
        .message = .{ .is_error = true, .text = "<b>no</b>" },
    });
    try std.testing.expect(std.mem.indexOf(u8, html, "<script>") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "&lt;b&gt;no&lt;/b&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "action=\"/z/register\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "name=\"my_time\" value=\"1.abc\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "type=\"password\" name=\"password\" autocomplete=\"new-password\" required minlength=\"8\">") != null);
}
