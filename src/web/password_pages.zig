//! The pages of the password reset (2d spec, section 8). The markup is in views/password.zt.
const std = @import("std");
const pages = @import("pages.zig");
const captcha = @import("../captcha.zig");
const views = @import("views/password.zig");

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
    return pages.render(arena, views.Set, .{ try pages.shell(arena, ctx, "Reset Password", null), v });
}

pub fn request(arena: std.mem.Allocator, ctx: pages.Ctx, v: RequestView) pages.Error![]const u8 {
    return pages.render(arena, views.Request, .{ try pages.shell(arena, ctx, "Reset Password", null), v });
}

test "the captcha widget: the class, the escaped site key, the provider's script, nothing inline" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const out = try pages.render(arena_state.allocator(), @import("views/captcha.zig").Widget, .{.{ .provider = .turnstile, .site_key = "k\"><script>" }});
    try std.testing.expect(std.mem.indexOf(u8, out, "<div class=\"cf-turnstile\" data-sitekey=\"k&quot;&gt;&lt;script&gt;\"></div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<script src=\"https://challenges.cloudflare.com/turnstile/v0/api.js\" async defer></script>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<noscript><p>Please turn on JavaScript to solve the captcha.</p></noscript>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "style=") == null);
}
