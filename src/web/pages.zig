//! The pages of the UI (2a spec, section 9). English, like the original uPste. Every value goes
//! through `Html.text` / `Html.attr`; `Html.raw` only receives literals. No page has an inline
//! script or style: the Content-Security-Policy forbids both.
const std = @import("std");
const format = @import("../format.zig");
const Html = @import("html.zig").Html;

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
    var h = Html.init(arena);
    try begin(&h, ctx, "Login", null);
    try h.raw("<article>\n<h1>Login</h1>\n");
    if (v.message) |m| try notice(&h, m);
    try h.raw("<form method=\"post\"");
    try path(&h, ctx, "action", "/login");
    try h.raw(">\n<input type=\"hidden\" name=\"csrf\"");
    try h.attr("value", v.csrf);
    try h.raw(">\n<label>Email\n<input type=\"email\" name=\"email\" autocomplete=\"username\" required autofocus");
    try h.attr("value", v.email);
    try h.raw("></label>\n<label>Password\n<input type=\"password\" name=\"password\" autocomplete=\"current-password\" required></label>\n");
    try h.raw("<button type=\"submit\">Login</button>\n</form>\n");
    // Without a prefix these paths are the PHP application's. Both are ours while mail is on.
    try h.raw("<p><a");
    if (v.local_reset) try path(&h, ctx, "href", "/password/email") else try h.raw(" href=\"/password/email\"");
    try h.raw(">Forgot Password</a> &middot; <a");
    if (v.local_register) try path(&h, ctx, "href", "/register") else try h.raw(" href=\"/register\"");
    try h.raw(">Register</a></p>\n</article>\n");
    try end(&h);
    return h.finish();
}

pub fn account(arena: std.mem.Allocator, ctx: Ctx, v: AccountView) Error![]const u8 {
    var size_buf: [32]u8 = undefined;
    const max_size = try format.formatBytes(&size_buf, v.max_upload_bytes);
    var h = Html.init(arena);
    try begin(&h, ctx, "My Account", v.signed);
    if (v.message) |m| try notice(&h, m);
    try h.raw("<article>\n<h2>Welcome to ");
    try h.text(ctx.site_name);
    try h.raw(", ");
    try h.text(v.user_name);
    try h.raw(". Here's everything you need to know.</h2>\n<ul>\n<li>For support, email <a");
    try h.attr("href", try std.fmt.allocPrint(arena, "mailto:{s}", .{v.owner_email}));
    try h.attr("title", try std.fmt.allocPrint(arena, "Send an email to {s}", .{v.owner_name}));
    try h.raw(">");
    try h.text(v.owner_email);
    try h.raw("</a>.</li>\n<li>Max file size per upload is ");
    try h.text(max_size);
    try h.raw(".</li>\n<li>Do not upload child porn or malware, you'll be banned without mercy.</li>\n");
    try h.raw("<li>Scripts and third-party integrations are provided for members: <a");
    try path(&h, ctx, "href", "/u/resources");
    try h.raw(">Resources</a>.</li>\n</ul>\n");
    try h.raw("<article class=\"notice-error\">\n<h3>WARNING</h3>\n");
    try h.raw("<p>While only members can upload files, all uploads, as well as their original names, are visible to the public if they know (or accidentally find) the URL. ");
    try h.raw("Therefore, <strong>DO NOT</strong> upload anything you consider private as we will not accept any responsibility if it gets leaked. ");
    try h.raw("If you must upload private files, consider <a href=\"https://gnupg.org/\" rel=\"noopener noreferrer\">encrypting</a> them first.</p>\n");
    try h.raw("<p><strong>tl;dr All uploads should be considered public.</strong></p>\n</article>\n</article>\n");

    try h.raw("<section>\n<label>API key\n<input id=\"apikey\" class=\"apikey\" type=\"text\" readonly");
    try h.attr("value", v.api_key);
    try h.raw("></label>\n<form method=\"post\"");
    try path(&h, ctx, "action", "/u/resetkey");
    try h.raw("><input type=\"hidden\" name=\"csrf\"");
    try h.attr("value", v.signed.csrf);
    try h.raw("><button type=\"submit\" class=\"secondary\">Reset Key</button></form>\n");
    try h.raw("<p><small>This key allows anyone to upload as you. Do not let anyone else see it.</small></p>\n");
    try h.raw("<details>\n<summary>API</summary>\n<p><code>POST ");
    try h.text(v.api_url);
    try h.raw("</code></p>\n<table><thead><tr><th>Parameter</th><th>Description</th></tr></thead>\n");
    try h.raw("<tbody><tr><td>key</td><td>Your API key.</td></tr><tr><td>file</td><td>The file to upload.</td></tr></tbody></table>\n<pre>curl -F key=");
    try h.text(v.api_key);
    try h.raw(" -F file=@example.png ");
    try h.text(v.api_url);
    try h.raw("</pre>\n</details>\n<div id=\"uploader\" hidden data-upload-url=\"/api/upload\"");
    try h.attr("data-max-bytes", try std.fmt.allocPrint(arena, "{d}", .{v.max_upload_bytes}));
    try h.raw(">\n<div id=\"drop\" tabindex=\"0\" role=\"button\">Drag and drop or click to upload files</div>\n");
    try h.raw("<input id=\"files\" type=\"file\" multiple hidden>\n<ul id=\"results\"></ul>\n</div>\n");
    // Without JavaScript the form posts straight to the API and the browser shows its JSON answer.
    try h.raw("<noscript>\n<form method=\"post\" action=\"/api/upload\" enctype=\"multipart/form-data\">\n<input type=\"hidden\" name=\"key\"");
    try h.attr("value", v.api_key);
    try h.raw(">\n<input type=\"file\" name=\"file\" required>\n<button type=\"submit\">Upload</button>\n</form>\n</noscript>\n</section>\n");
    try h.raw("<script");
    try path(&h, ctx, "src", "/assets/upload.js");
    try h.raw("></script>\n");
    try end(&h);
    return h.finish();
}

/// A plain page for errors that have no better home (403, 404, 405, 413, 5xx).
pub fn problem(arena: std.mem.Allocator, ctx: Ctx, title: []const u8, text: []const u8) Error![]const u8 {
    var h = Html.init(arena);
    try begin(&h, ctx, title, null);
    try h.raw("<article>\n<h1>");
    try h.text(title);
    try h.raw("</h1>\n<p>");
    try h.text(text);
    try h.raw("</p>\n<p><a");
    try path(&h, ctx, "href", "/login");
    try h.raw(">Back to the login page</a></p>\n</article>\n");
    try end(&h);
    return h.finish();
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
    try std.testing.expect(contains(page, "href=\"mailto:o@example.com\" title=\"Send an email to O&#39;Neil\""));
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
