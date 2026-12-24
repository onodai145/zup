//! The pages of the password reset (2d spec, section 8). As in pages.zig, every value goes through
//! `Html.text` / `Html.attr`.
const std = @import("std");
const Html = @import("html.zig").Html;
const pages = @import("pages.zig");
const captcha = @import("../captcha.zig");

pub const RequestView = struct {
    csrf: []const u8,
    /// Shown again when the form is refused.
    email: []const u8 = "",
    message: ?pages.Message = null,
    /// The captcha's widget, when it is on (3b spec, section 5.1).
    captcha: ?captcha.Widget = null,
};

pub const SetView = struct {
    csrf: []const u8,
    /// From the link; it goes back in a hidden field.
    token: []const u8,
    message: ?pages.Message = null,
};

pub fn set(arena: std.mem.Allocator, ctx: pages.Ctx, v: SetView) pages.Error![]const u8 {
    var h = Html.init(arena);
    try pages.begin(&h, ctx, "Reset Password", null);
    try h.raw("<article>\n<h1>Reset Password</h1>\n");
    if (v.message) |m| try pages.notice(&h, m);
    try h.raw("<form method=\"post\"");
    try pages.path(&h, ctx, "action", "/password/reset");
    try h.raw(">\n<input type=\"hidden\" name=\"csrf\"");
    try h.attr("value", v.csrf);
    try h.raw(">\n<input type=\"hidden\" name=\"token\"");
    try h.attr("value", v.token);
    try h.raw(">\n<label>Password\n<input type=\"password\" name=\"password\" autocomplete=\"new-password\" required minlength=\"8\" autofocus></label>\n");
    try h.raw("<label>Confirm Password\n<input type=\"password\" name=\"password_confirmation\" autocomplete=\"new-password\" required></label>\n");
    try h.raw("<button type=\"submit\">Reset</button>\n</form>\n</article>\n");
    try pages.end(&h);
    return h.finish();
}

pub fn request(arena: std.mem.Allocator, ctx: pages.Ctx, v: RequestView) pages.Error![]const u8 {
    var h = Html.init(arena);
    try pages.begin(&h, ctx, "Reset Password", null);
    try h.raw("<article>\n<h1>Reset Password</h1>\n");
    if (v.message) |m| try pages.notice(&h, m);
    try h.raw("<form method=\"post\"");
    try pages.path(&h, ctx, "action", "/password/email");
    try h.raw(">\n<input type=\"hidden\" name=\"csrf\"");
    try h.attr("value", v.csrf);
    try h.raw(">\n<label>Email\n<input type=\"email\" name=\"email\" autocomplete=\"username\" required autofocus");
    try h.attr("value", v.email);
    try h.raw("></label>\n");
    if (v.captcha) |w| try captcha.widgetHtml(&h, w);
    try h.raw("<button type=\"submit\">Send Reset Link</button>\n</form>\n<p><a");
    try pages.path(&h, ctx, "href", "/login");
    try h.raw(">Back to the login page</a></p>\n</article>\n");
    try pages.end(&h);
    return h.finish();
}
