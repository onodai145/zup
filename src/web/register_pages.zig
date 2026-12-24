//! The registration page (2d spec, section 6). As in pages.zig, every value goes through
//! `Html.text` / `Html.attr`.
const std = @import("std");
const Html = @import("html.zig").Html;
const pages = @import("pages.zig");
const captcha = @import("../captcha.zig");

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
    var h = Html.init(arena);
    try pages.begin(&h, ctx, "Register", null);
    try h.raw("<article>\n<h1>Register</h1>\n");
    if (v.message) |m| try pages.notice(&h, m);
    try h.raw("<form method=\"post\"");
    try pages.path(&h, ctx, "action", "/register");
    try h.raw(">\n<input type=\"hidden\" name=\"csrf\"");
    try h.attr("value", v.csrf);
    try h.raw(">\n<input type=\"hidden\" name=\"my_time\"");
    try h.attr("value", v.my_time);
    try h.raw(">\n<label>Name\n<input type=\"text\" name=\"name\" autocomplete=\"username\" required maxlength=\"255\" pattern=\"[A-Za-z0-9]+\" autofocus");
    try h.attr("value", v.name);
    try h.raw("></label>\n<label>Email\n<input type=\"email\" name=\"email\" autocomplete=\"email\" required maxlength=\"255\"");
    try h.attr("value", v.email);
    try h.raw("></label>\n<label>Password\n<input type=\"password\" name=\"password\" autocomplete=\"new-password\" required minlength=\"8\"></label>\n");
    try h.raw("<label>Confirm Password\n<input type=\"password\" name=\"password_confirmation\" autocomplete=\"new-password\" required></label>\n");
    // The honeypot: people never see it, and a program that fills in every field does.
    try h.raw("<div class=\"hp\" aria-hidden=\"true\"><label>Leave this field empty\n");
    try h.raw("<input type=\"text\" name=\"my_name\" tabindex=\"-1\" autocomplete=\"off\"></label></div>\n");
    if (v.captcha) |w| try captcha.widgetHtml(&h, w);
    try h.raw("<button type=\"submit\">Register</button>\n</form>\n<p><a");
    try pages.path(&h, ctx, "href", "/login");
    try h.raw(">Back to the login page</a></p>\n</article>\n");
    try pages.end(&h);
    return h.finish();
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
