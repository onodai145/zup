//! The pages of the UI (2a spec, section 9). English, like the original uPste. Every value goes
//! through `Html.text` / `Html.attr`; `Html.raw` only receives literals. No page has an inline
//! script or style: the Content-Security-Policy forbids both.
const std = @import("std");
const format = @import("../format.zig");
const Html = @import("html.zig").Html;
const views = @import("views/pages.zig");

pub const Ctx = struct {
    site_name: []const u8,
    /// `UI_BASE_PATH`: empty, or `/z`.
    base: []const u8,
};

pub const Message = struct {
    is_error: bool,
    text: []const u8,
};

/// What the header of a signed-in page shows.
pub const Signed = struct {
    csrf: []const u8,
    upload_count: u64 = 0,
    upload_bytes: u64 = 0,
    /// Null: no limit applies to this user.
    quota: ?u64 = null,
    /// The header then carries the link to the admin pages.
    admin: bool = false,
    /// How many account requests wait; set for an admin when approval is on in zup (2d spec, section 5).
    pending: ?u64 = null,
};

pub const LoginView = struct {
    csrf: []const u8,
    /// Shown again after a failed attempt.
    email: []const u8 = "",
    message: ?Message = null,
    /// zup has the password reset itself (mail is on); otherwise it is the PHP application's.
    local_reset: bool = false,
    /// Registration is zup's too (mail is on); otherwise it is the PHP application's.
    local_register: bool = false,
};

pub const AccountView = struct {
    signed: Signed,
    user_name: []const u8,
    api_key: []const u8,
    max_upload_bytes: u64,
    owner_name: []const u8,
    owner_email: []const u8,
    /// `POST /api/upload` in full, for the examples.
    api_url: []const u8 = "",
    message: ?Message = null,
};

pub const Error = std.mem.Allocator.Error || std.fmt.BufPrintError;

/// What the frame of a page (`views/layout.zt`) needs.
pub const Shell = struct {
    ctx: Ctx,
    title: []const u8,
    /// Non-null: the header carries the links, the usage and the logout form.
    signed: ?Signed = null,
    /// `3 (12 KB / 100 MB)`, for a signed-in page.
    usage: []const u8 = "",
};

pub fn shell(arena: std.mem.Allocator, ctx: Ctx, title: []const u8, signed: ?Signed) Error!Shell {
    const s = signed orelse return .{ .ctx = ctx, .title = title };
    var used: [48]u8 = undefined;
    const size = try format.formatBytes(&used, s.upload_bytes);
    var limit: [48]u8 = undefined;
    const usage = if (s.quota) |quota|
        try std.fmt.allocPrint(arena, "{d} ({s} / {s})", .{ s.upload_count, size, try format.formatBytes(&limit, quota) })
    else
        try std.fmt.allocPrint(arena, "{d} ({s})", .{ s.upload_count, size });
    return .{ .ctx = ctx, .title = title, .signed = s, .usage = usage };
}

/// A template (`views/*.zt`) as a string of the arena.
pub fn render(arena: std.mem.Allocator, comptime View: type, args: View.Args) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    // Writing into memory has one way to fail.
    View.render(args, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

pub fn path(h: *Html, ctx: Ctx, name: []const u8, suffix: []const u8) !void {
    try h.attr(name, try std.fmt.allocPrint(h.arena, "{s}{s}", .{ ctx.base, suffix }));
}

/// `signed` non-null: the header carries the links, the usage and the logout form.
pub fn begin(h: *Html, ctx: Ctx, title: []const u8, signed: ?Signed) Error!void {
    try h.raw("<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n");
    try h.raw("<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>");
    try h.text(title);
    try h.raw(" - ");
    try h.text(ctx.site_name);
    try h.raw("</title>\n<link rel=\"stylesheet\"");
    try path(h, ctx, "href", "/assets/pico.min.css");
    try h.raw(">\n<link rel=\"stylesheet\"");
    try path(h, ctx, "href", "/assets/app.css");
    try h.raw(">\n<link rel=\"icon\" type=\"image/svg+xml\"");
    try path(h, ctx, "href", "/assets/favicon.svg");
    try h.raw(">\n</head>\n<body>\n<header class=\"container site\"><strong>");
    const s = signed orelse {
        try h.text(ctx.site_name);
        try h.raw("</strong></header>\n<main class=\"container\">\n");
        return;
    };
    try h.raw("<a");
    try path(h, ctx, "href", "/");
    try h.raw(">");
    try h.text(ctx.site_name);
    try h.raw("</a></strong>\n<nav class=\"site-nav\">");
    const links = [_]struct { []const u8, []const u8 }{
        .{ "/u/uploads", "My Uploads" },
        .{ "/u/resources", "Resources" },
        .{ "/u/faq", "FAQ" },
        .{ "/u/preferences", "Preferences" },
    };
    for (links) |link| {
        try h.raw("<a");
        try path(h, ctx, "href", link[0]);
        try h.raw(">");
        try h.text(link[1]);
        try h.raw("</a>");
    }
    if (s.admin) {
        try h.raw("<a");
        try path(h, ctx, "href", "/a/users");
        try h.raw(">Admin</a>");
        if (s.pending) |n| {
            try h.raw("<a");
            try path(h, ctx, "href", "/a/users/requests");
            try h.raw(">");
            try h.text(try std.fmt.allocPrint(h.arena, "Requests ({d})", .{n}));
            try h.raw("</a>");
        }
    }
    var used: [48]u8 = undefined;
    try h.raw("</nav>\n<span class=\"usage\">Uploads: ");
    try h.text(try std.fmt.allocPrint(h.arena, "{d} ({s}", .{ s.upload_count, try format.formatBytes(&used, s.upload_bytes) }));
    if (s.quota) |quota| {
        var limit: [48]u8 = undefined;
        try h.raw(" / ");
        try h.text(try format.formatBytes(&limit, quota));
    }
    try h.raw(")</span>\n<form method=\"post\"");
    try path(h, ctx, "action", "/logout");
    try h.raw("><input type=\"hidden\" name=\"csrf\"");
    try h.attr("value", s.csrf);
    try h.raw("><button type=\"submit\" class=\"secondary\">Logout</button></form></header>\n<main class=\"container\">\n");
}

pub fn end(h: *Html) !void {
    try h.raw("</main>\n</body>\n</html>\n");
}

pub fn notice(h: *Html, m: Message) !void {
    try h.raw(if (m.is_error) "<p class=\"notice-error\" role=\"alert\">" else "<p class=\"notice-info\" role=\"status\">");
    try h.text(m.text);
    try h.raw("</p>\n");
}

/// The message a redirect asks for (`?done=`). A fixed list: nothing from the query is printed.
pub fn doneMessage(code: ?[]const u8) ?Message {
    const c = code orelse return null;
    const texts = [_]struct { []const u8, []const u8 }{
        .{ "deleted", "The upload has been deleted." },
        .{ "deleted_all", "All your uploads have been deleted." },
        .{ "apikey", "Your API key has been changed." },
        .{ "saved", "Your preferences have been saved." },
        .{ "banned", "The user has been banned." },
        .{ "unbanned", "The user has been unbanned." },
        .{ "user_deleted", "The user has been deleted." },
        .{ "accepted", "The account has been accepted." },
        .{ "rejected", "The account has been rejected." },
    };
    for (texts) |t| if (std.mem.eql(u8, c, t[0])) return .{ .is_error = false, .text = t[1] };
    return null;
}

pub fn login(arena: std.mem.Allocator, ctx: Ctx, v: LoginView) Error![]const u8 {
    return render(arena, views.Login, .{ try shell(arena, ctx, "Login", null), v });
}

pub fn account(arena: std.mem.Allocator, ctx: Ctx, v: AccountView) Error![]const u8 {
    var size_buf: [32]u8 = undefined;
    const max_size = try format.formatBytes(&size_buf, v.max_upload_bytes);
    return render(arena, views.Account, .{ try shell(arena, ctx, "My Account", v.signed), v, max_size });
}

/// A plain page for errors that have no better home (403, 404, 405, 413, 5xx).
pub fn problem(arena: std.mem.Allocator, ctx: Ctx, title: []const u8, text: []const u8) Error![]const u8 {
    return render(arena, views.Problem, .{ try shell(arena, ctx, title, null), text });
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

const test_ctx: Ctx = .{ .site_name = "uPste", .base = "" };

test "login page: form, token, no inline script or style" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const page = try login(arena_state.allocator(), test_ctx, .{ .csrf = "TOKEN123" });
    try std.testing.expect(contains(page, "<form method=\"post\" action=\"/login\">"));
    try std.testing.expect(contains(page, "name=\"csrf\" value=\"TOKEN123\""));
    try std.testing.expect(contains(page, "type=\"email\" name=\"email\""));
    try std.testing.expect(contains(page, "type=\"password\" name=\"password\""));
    try std.testing.expect(contains(page, "href=\"/assets/pico.min.css\""));
    try std.testing.expect(!contains(page, "<script"));
    try std.testing.expect(!contains(page, " style="));
    try std.testing.expect(!contains(page, "Logout")); // nobody is signed in
}

test "login page: the email, the message and the site name are escaped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ctx: Ctx = .{ .site_name = "A <b>site</b>", .base = "" };
    const page = try login(arena_state.allocator(), ctx, .{
        .csrf = "T",
        .email = "\"><script>alert(1)</script>",
        .message = .{ .is_error = true, .text = "<img src=x onerror=alert(1)>" },
    });
    try std.testing.expect(!contains(page, "<script>alert"));
    try std.testing.expect(!contains(page, "<img src=x"));
    try std.testing.expect(!contains(page, "<b>site"));
    try std.testing.expect(contains(page, "value=\"&quot;&gt;&lt;script&gt;alert(1)&lt;/script&gt;\""));
    try std.testing.expect(contains(page, "&lt;img src=x onerror=alert(1)&gt;"));
    try std.testing.expect(contains(page, "role=\"alert\""));
}

test "paths carry the base prefix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ctx: Ctx = .{ .site_name = "uPste", .base = "/z" };
    const page = try login(arena_state.allocator(), ctx, .{ .csrf = "T" });
    try std.testing.expect(contains(page, "action=\"/z/login\""));
    try std.testing.expect(contains(page, "href=\"/z/assets/app.css\""));
    try std.testing.expect(contains(page, "href=\"/z/assets/favicon.svg\""));
    const acct = try account(arena_state.allocator(), ctx, .{ .signed = .{ .csrf = "T" }, .user_name = "me", .api_key = "K", .max_upload_bytes = 20_000_000, .owner_name = "O", .owner_email = "o@example.com" });
    try std.testing.expect(contains(acct, "action=\"/z/logout\""));
    try std.testing.expect(contains(acct, "src=\"/z/assets/upload.js\""));
    // the API and the PHP pages are not under the prefix
    try std.testing.expect(contains(acct, "action=\"/api/upload\""));
    try std.testing.expect(contains(acct, "data-upload-url=\"/api/upload\""));
}

test "login page: the PHP application's links carry no prefix, zup's do" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: Ctx = .{ .site_name = "uPste", .base = "/z" };
    const php = try login(a, ctx, .{ .csrf = "T" });
    try std.testing.expect(contains(php, "href=\"/password/email\"") and contains(php, "href=\"/register\""));
    const own = try login(a, ctx, .{ .csrf = "T", .local_reset = true, .local_register = true });
    try std.testing.expect(contains(own, "href=\"/z/password/email\"") and contains(own, "href=\"/z/register\""));
}

test "header: the usage with and without a quota" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var v: AccountView = .{ .signed = .{ .csrf = "T", .upload_count = 3, .upload_bytes = 1500, .quota = 100_000_000 }, .user_name = "me", .api_key = "K", .max_upload_bytes = 20_000_000, .owner_name = "O", .owner_email = "o@example.com" };
    try std.testing.expect(contains(try account(a, test_ctx, v), "<span class=\"usage\">Uploads: 3 (1.5 KB / 100 MB)</span>"));
    v.signed.quota = null;
    try std.testing.expect(contains(try account(a, test_ctx, v), "<span class=\"usage\">Uploads: 3 (1.5 KB)</span>"));
}

test "account page: key, limit, support contact, logout form; values escaped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const page = try account(arena_state.allocator(), test_ctx, .{
        .signed = .{ .csrf = "CSRFTOKEN" },
        .user_name = "<i>me</i>",
        .api_key = "KEY\"123",
        .max_upload_bytes = 20_000_000,
        .owner_name = "O'Neil",
        .owner_email = "o@example.com",
    });
    try std.testing.expect(contains(page, "Welcome to uPste, &lt;i&gt;me&lt;/i&gt;."));
    try std.testing.expect(contains(page, "id=\"apikey\" class=\"apikey\" type=\"text\" readonly value=\"KEY&quot;123\""));
    try std.testing.expect(contains(page, "Max file size per upload is 20 MB."));
    try std.testing.expect(contains(page, "data-max-bytes=\"20000000\""));
    try std.testing.expect(contains(page, "href=\"mailto:o@example.com\" title=\"Send an email to O&#x27;Neil\""));
    try std.testing.expect(contains(page, "name=\"csrf\" value=\"CSRFTOKEN\""));
    try std.testing.expect(contains(page, "Logout"));
    try std.testing.expect(contains(page, "tl;dr All uploads should be considered public."));
    try std.testing.expect(contains(page, "<noscript>"));
    try std.testing.expect(!contains(page, "<i>me"));
    // the only script is the external file
    try std.testing.expect(contains(page, "<script src=\"/assets/upload.js\"></script>"));
    try std.testing.expect(!contains(page, " style="));
    try std.testing.expect(!contains(page, "javascript:"));
}

test "problem page escapes its text and links back to the login page" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const page = try problem(arena_state.allocator(), test_ctx, "Forbidden", "bad <form> here");
    try std.testing.expect(contains(page, "<h1>Forbidden</h1>"));
    try std.testing.expect(contains(page, "bad &lt;form&gt; here"));
    try std.testing.expect(contains(page, "href=\"/login\""));
}
