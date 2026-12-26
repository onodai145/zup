//! The pages of the UI (2a spec, section 9). English, like the original uPste. The markup is in
//! `views/*.zt` (web framework spec, section 7), which escapes every value it shows. No page has an
//! inline script or style: the Content-Security-Policy forbids both.
const std = @import("std");
const format = @import("../format.zig");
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

// The templates write `{expr}` escaped. The ways around that are not used; a page that needs one says so here.
// And inside markup `//` is not a comment, zt would show it on the page: comments there are `<!-- -->`.

/// What in a template's source goes around the rules; null when nothing does.
fn templateViolation(text: []const u8) ?[]const u8 {
    for ([_][]const u8{ "{!", "zt." ++ "Url", "format" ++ "Html" }) |banned| {
        if (contains(text, banned)) return banned;
    }
    for ([_][]const u8{ "<style", "style=" }) |banned| {
        if (std.ascii.findIgnoreCasePos(text, 0, banned) != null) return banned;
    }
    // A script comes from a file: the CSP refuses one written into the page.
    var at: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, at, "<script")) |start| : (at = start + 1) {
        const end = std.mem.findScalarPos(u8, text, start, '>') orelse text.len;
        if (!hasSrc(text[start..end])) return "a <script> without src";
    }
    if (hasHandler(text)) return "an on…= attribute";
    return null;
}

fn hasSrc(tag: []const u8) bool {
    var at: usize = 0;
    while (std.mem.findPos(u8, tag, at, "src=")) |i| : (at = i + 1) {
        if (i > 0 and std.ascii.isWhitespace(tag[i - 1])) return true;
    }
    return false;
}

/// An attribute such as `onclick="…"` or `onerror={…}`.
fn hasHandler(text: []const u8) bool {
    const space = " \t\r\n";
    var at: usize = 1;
    while (std.ascii.findIgnoreCasePos(text, at, "on")) |i| : (at = i + 1) {
        if (!std.ascii.isWhitespace(text[i - 1])) continue;
        var end = i + 2;
        while (end < text.len and std.ascii.isAlphabetic(text[end])) end += 1;
        if (end == i + 2) continue;
        const rest = std.mem.trimStart(u8, text[end..], space);
        if (rest.len == 0 or rest[0] != '=') continue;
        const value = std.mem.trimStart(u8, rest[1..], space);
        if (value.len > 0 and std.mem.findScalar(u8, "\"'{", value[0]) != null) return true;
    }
    return false;
}

const write_call = "zt.writeAll(_writer, \"";

/// A `//` in what the page shows. The generated file writes the markup and the text as `writeAll` strings; `://` is
/// the one `//` that belongs there.
fn shownComment(generated: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, generated, '\n');
    while (lines.next()) |line| {
        const from = (std.mem.find(u8, line, write_call) orelse continue) + write_call.len;
        const to = std.mem.findLast(u8, line, "\");") orelse continue;
        const string = line[from..@max(from, to)];
        var at: usize = 0;
        while (std.mem.findPos(u8, string, at, "//")) |i| : (at = i + 2) {
            if (i == 0 or string[i - 1] != ':') return string;
        }
    }
    return null;
}

/// A Zig type that zt would write without escaping it, or a URL it would not check.
fn zigViolation(text: []const u8) ?[]const u8 {
    for ([_][]const u8{ "zt." ++ "Url", "format" ++ "Html" }) |banned| {
        if (contains(text, banned)) return banned;
    }
    return null;
}

test "templates: the rules catch what they are for" {
    // In a template's source.
    for ([_][]const u8{
        "<p>{!v.text}</p>",
        "<a href={zt." ++ "Url{ .value = v.url }}>",
        "<STYLE>p {}</STYLE>",
        "<p style=\"color: red\">",
        "<script>alert(1)</script>",
        "<script type=\"module\">",
        "<script data-src=\"/a.js\">",
        "<b onclick=\"go()\">",
        "<img src=\"/a\" onError = {v.code}>",
    }) |bad| {
        std.testing.expect(templateViolation(bad) != null) catch |err| {
            std.debug.print("not caught: {s}\n", .{bad});
            return err;
        };
    }
    for ([_][]const u8{
        "<script src=\"{shell.ctx.base}/assets/upload.js\"></script>",
        "<script src={captcha.info(w.provider).script} async defer></script>",
        "<noscript><p>Please turn on JavaScript, only once.</p></noscript>",
        "<input autocomplete=\"on\" data-on=\"1\">",
    }) |good| try std.testing.expect(templateViolation(good) == null);

    // In what the page shows: the strings the generated file writes. `://` is a URL.
    for ([_][]const u8{
        "        try zt.writeAll(_writer, \"</td> // bytes\");\n",
        "        try zt.writeAll(_writer, \"// note<p>\");\n",
        "        try zt.writeAll(_writer, \"\\t// note\");\n",
    }) |bad| try std.testing.expect(shownComment(bad) != null);
    for ([_][]const u8{
        "        try zt.writeAll(_writer, \"<a href=\\\"https://example.com\\\">https://example.com</a>\"); // a.zt:1:1\n",
        "        // A comment of the Zig source is not shown.\n        if (x) { // a.zt:2:3\n",
    }) |good| try std.testing.expect(shownComment(good) == null);

    // In the Zig sources.
    try std.testing.expect(zigViolation("pub fn format" ++ "Html(self: @This(), w: *std.Io.Writer) !void {}") != null);
    try std.testing.expect(zigViolation("const u: zt." ++ "Url = undefined;") != null);
    try std.testing.expect(zigViolation("pub fn format(self: @This(), w: *std.Io.Writer) !void {}") == null);
}

test "templates: no raw output, no unchecked URL, no inline script or style" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const build_zig = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig", gpa, .limited(1 << 20));
    defer gpa.free(build_zig);
    var src = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer src.close(io);
    var walker = try src.walk(gpa);
    defer walker.deinit();
    var templates: usize = 0;
    while (try walker.next(io)) |entry| {
        const template = std.mem.endsWith(u8, entry.basename, ".zt");
        // The `.zig` files in web/views are the generated ones, read along with their templates.
        const source = std.mem.endsWith(u8, entry.basename, ".zig") and !std.mem.startsWith(u8, entry.path, "web/views/");
        if (!template and !source) continue;
        const text = try entry.dir.readFileAlloc(io, entry.basename, gpa, .limited(1 << 20));
        defer gpa.free(text);
        if (if (template) templateViolation(text) else zigViolation(text)) |found| {
            std.debug.print("src/{s} contains {s}\n", .{ entry.path, found });
            return error.TemplateRule;
        }
        if (!template) continue;
        templates += 1;

        // A template that build.zig does not list is not compiled, and a `.zig` left over from before would be used.
        const listed = try std.fmt.allocPrint(gpa, "b.path(\"src/{s}\")", .{entry.path});
        defer gpa.free(listed);
        if (!contains(build_zig, listed)) {
            std.debug.print("src/{s} is not in build.zig's list of templates\n", .{entry.path});
            return error.TemplateNotListed;
        }

        const name = try std.fmt.allocPrint(gpa, "{s}.zig", .{entry.basename[0 .. entry.basename.len - ".zt".len]});
        defer gpa.free(name);
        const generated = try entry.dir.readFileAlloc(io, name, gpa, .limited(1 << 20));
        defer gpa.free(generated);
        // Without this a change of zt's output would leave the next check with nothing to read.
        try std.testing.expect(contains(generated, write_call));
        if (shownComment(generated)) |string| {
            std.debug.print("src/{s} shows `//` on the page: {s}\n", .{ entry.path, string });
            return error.TemplateRule;
        }
    }
    try std.testing.expect(templates > 0);
}
