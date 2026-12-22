//! Password reset (2d spec, section 8): asking for a link by mail. The functions take the `ui.Ui`
//! value as `self`, like account_ui.zig. `ui.Ui.handle` calls `handle` only while mail is on, and
//! hands over the queue.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const clock = @import("../clock.zig");
const message = @import("../mail/message.zig");
const outbox = @import("../mail/outbox.zig");
const texts = @import("../mail/texts.zig");
const forms = @import("forms.zig");
const pages = @import("password_pages.zig");
const throttle = @import("throttle.zig");
const fixture = @import("ui_fixture.zig");
const ui = @import("ui.zig");

const log = std.log.scoped(.ui);

const msg_email_required = "The email field is required.";
const msg_email_invalid = "The email must be a valid email address.";

/// The paths of the reset, below the prefix.
pub const Page = enum {
    /// `/password/email`
    request,
};

pub fn route(rel: []const u8) ?Page {
    if (std.mem.eql(u8, rel, "/password/email")) return .request;
    return null;
}

pub fn handle(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64, page: Page, mail: *outbox.Outbox) !ui.Response {
    switch (page) {
        .request => return switch (req.method) {
            .GET, .HEAD => requestForm(self, arena, req, now_ms),
            .POST => requestSubmit(self, arena, req, now_ms, mail),
            else => ui.methodNotAllowed("GET, HEAD, POST"),
        },
    }
}

/// A token of the link: 32 random bytes, in hex.
const Token = [64]u8;

fn newToken(io: Io) !Token {
    var raw: [32]u8 = undefined;
    try io.randomSecure(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

/// What `password_resets` holds: reading the database does not give a usable link.
fn tokenHash(token: []const u8) Token {
    var d: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(token, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// The source only: never the address that was asked for.
fn logLimited(client_ip: []const u8) void {
    log.warn("password reset: rate limited a request from {f}", .{std.zig.fmtString(client_ip)});
}

fn tooManyText(arena: Allocator, seconds: u32) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "Too many attempts. Please try again in {d} seconds.", .{seconds});
}

fn requestForm(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64) !ui.Response {
    const v = switch (try self.visitorPage(arena, req, now_ms)) {
        .answer => |r| return r,
        .visitor => |v| v,
    };
    return .{
        .body = try pages.request(arena, self.ctx(), .{ .csrf = &v.token }),
        .set_cookie = v.set_cookie,
        .set_login_cookie = v.set_login_cookie,
    };
}

fn requestSubmit(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64, mail: *outbox.Outbox) !ui.Response {
    const v = switch (try self.visitorPost(arena, req, now_ms)) {
        .answer => |r| return r,
        .visitor => |v| v,
    };
    const email = (try forms.field(arena, req.body, "email")) orelse "";
    const source = throttle.sourceKey(req.client_ip);
    if (self.state.reset_requests.tryAcquire(self.io, now_ms, source)) |seconds| {
        logLimited(req.client_ip);
        return .{
            .status = .too_many_requests,
            .body = try pages.request(arena, self.ctx(), .{ .csrf = &v.token, .email = email, .message = .{ .is_error = true, .text = try tooManyText(arena, seconds) } }),
            .retry_after = try std.fmt.allocPrint(arena, "{d}", .{seconds}),
        };
    }
    if (!message.validAddress(email)) return .{
        .status = .unprocessable_entity,
        .body = try pages.request(arena, self.ctx(), .{ .csrf = &v.token, .email = email, .message = .{ .is_error = true, .text = if (email.len == 0) msg_email_required else msg_email_invalid } }),
    };
    try sendLink(self, arena, req, now_ms, mail, email);
    return self.redirect(arena, .see_other, "/login?msg=reset_sent");
}

/// Mails a new link to the account of `email`, if there is one and the address has not had its
/// three of this hour. Nothing the visitor is shown depends on which of those it was.
fn sendLink(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64, mail: *outbox.Outbox, email: []const u8) !void {
    const key = throttle.emailKey(email);
    // Counted for every address, with an account or not, before the database is asked.
    if (self.state.reset_mails.tryAcquire(self.io, now_ms, key) != null) return logLimited(req.client_ip);
    const found = self.db.findUserByEmail(arena, email) catch |err| {
        self.state.reset_mails.release(self.io, key);
        return err;
    };
    const user = found orelse return;
    const token = try newToken(self.io);
    var ts_buf: [19]u8 = undefined;
    const now = clock.formatUtc(&ts_buf, @intCast(@divFloor(now_ms, 1000)));
    self.db.replaceResetToken(user.email, &tokenHash(&token), now) catch |err| {
        // Only an address with an account gets this far: an error page would tell which ones do.
        self.state.reset_mails.release(self.io, key);
        log.warn("password reset: the token for user {d} was not stored: {s}", .{ user.id, @errorName(err) });
        return;
    };
    const url = try std.fmt.allocPrint(arena, "{s}{s}/password/reset/{s}", .{ self.cfg.app_url, self.cfg.ui_base_path, token });
    mail.enqueue(.{
        .kind = .password_reset,
        .user_id = user.id,
        .to = user.email,
        .subject = texts.subject_password_reset,
        .body = try texts.passwordReset(arena, url),
    });
    log.info("password reset: link requested for user {d}", .{user.id});
}

const testing = std.testing;
const Fx = fixture.Fx;
const Mailbox = fixture.Mailbox;
const has = fixture.has;
const t0 = fixture.t0;

/// The request form, then its post for `email` (as a form encodes it) from `ip`.
fn ask(fx: *Fx, email: []const u8, ip: []const u8, now_ms: i64) !ui.Response {
    const path = try std.fmt.allocPrint(fx.arena(), "{s}/password/email", .{fx.cfg.ui_base_path});
    const page = try fx.loginPage(path, now_ms);
    const body = try std.fmt.allocPrint(fx.arena(), "csrf={s}&email={s}", .{ page.token, email });
    return fx.call(.{ .method = .POST, .path = path, .host = fixture.host, .cookie = page.cookie, .body = body, .client_ip = ip }, now_ms);
}

/// The token at the end of the link in a reset mail.
fn tokenOf(body: []const u8) []const u8 {
    const marker = "/password/reset/";
    const start = std.mem.indexOf(u8, body, marker).? + marker.len;
    return body[start .. body.len - 1];
}

fn sha256Hex(s: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    Sha256.hash(s, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

test "password reset pages are 404 until mail is on" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    const token: [64]u8 = @splat('a');
    const link = try std.fmt.allocPrint(fx.arena(), "/z/password/reset/{s}", .{token});
    for ([_][]const u8{ "/z/password/email", link }) |path| {
        try testing.expectEqual(http.Status.not_found, (try fx.get(path, null, t0)).status);
    }
    for ([_][]const u8{ "/z/password/email", "/z/password/reset" }) |path| {
        try testing.expectEqual(http.Status.not_found, (try fx.post(path, "email=me%40example.com", null, t0)).status);
    }
}

test "reset request form: posts below the prefix; a signed-in visitor goes to the account page" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const r = try fx.get("/z/password/email", null, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(has(r.body, "<h1>Reset Password</h1>"));
    try testing.expect(has(r.body, "<form method=\"post\" action=\"/z/password/email\">"));
    try testing.expect(has(r.body, "type=\"email\" name=\"email\""));
    try testing.expect(has(r.body, "Send Reset Link"));
    try testing.expect(has(r.body, "href=\"/z/login\""));
    try testing.expect(r.set_login_cookie != null);
    const stale = try fx.get("/z/password/email", "zup_session=nothing", t0);
    try testing.expect(std.mem.indexOf(u8, stale.set_cookie.?, "Max-Age=0") != null);
    const me = try fx.signIn(t0);
    const in = try fx.get("/z/password/email", me, t0);
    try testing.expectEqual(http.Status.see_other, in.status);
    try testing.expectEqualStrings("/z/", in.location.?);
    const put = try fx.call(.{ .method = .PUT, .path = "/z/password/email", .host = fixture.host, .client_ip = "203.0.113.5" }, t0);
    try testing.expectEqual(http.Status.method_not_allowed, put.status);
    try testing.expectEqualStrings("GET, HEAD, POST", put.allow.?);
}

test "reset request: a link by mail for an account, the same answer for an unknown address" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const known = try ask(&fx, "me%40example.com", "203.0.113.5", t0);
    const unknown = try ask(&fx, "nobody%40example.com", "203.0.113.5", t0);
    for ([_]ui.Response{ known, unknown }) |r| {
        try testing.expectEqual(http.Status.see_other, r.status);
        try testing.expectEqualStrings("/z/login?msg=reset_sent", r.location.?);
        try testing.expect(r.set_cookie == null);
    }
    try testing.expectEqual(@as(usize, 1), try box.sent());
    const m = box.mail(0);
    try testing.expectEqual(.password_reset, m.kind);
    try testing.expectEqual(@as(?u64, 7), m.user_id);
    try testing.expectEqualStrings("me@example.com", m.to);
    try testing.expectEqualStrings("Your Password Reset Link", m.subject);
    try testing.expect(std.mem.startsWith(u8, m.body, "Go here to reset your password: https://app.example.com/z/password/reset/"));
    const token = tokenOf(m.body);
    try testing.expectEqual(@as(usize, 64), token.len);
    for (token) |ch| try testing.expect(std.mem.indexOfScalar(u8, "0123456789abcdef", ch) != null);
    // the database holds the hash of the token, never the token
    try testing.expectEqual(@as(usize, 1), fx.db.resets.items.len);
    const row = fx.db.resets.items[0];
    try testing.expectEqualStrings("me@example.com", row.email);
    try testing.expectEqualStrings(&sha256Hex(token), row.token);
    try testing.expectEqual(@divFloor(t0, 1000), row.created);
}

test "reset request: the link comes from APP_URL, whatever the request names" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const page = try fx.loginPage("/password/email", t0);
    const body = try std.fmt.allocPrint(fx.arena(), "csrf={s}&email=me%40example.com", .{page.token});
    const r = try fx.call(.{ .method = .POST, .path = "/password/email", .host = "evil.example", .origin = "https://evil.example", .cookie = page.cookie, .body = body, .client_ip = "203.0.113.5" }, t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqual(@as(usize, 1), try box.sent());
    try testing.expect(std.mem.startsWith(u8, box.mail(0).body, "Go here to reset your password: https://app.example.com/password/reset/"));
    try testing.expect(!has(box.mail(0).body, "evil"));
}

test "reset request: unconfirmed, unapproved and banned accounts get a link too" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    try fx.db.addLogin(.{ .id = 8, .name = "c", .email = "c@example.com", .apikey = "c", .password = &fx.hash, .confirmed = false });
    try fx.db.addLogin(.{ .id = 9, .name = "p", .email = "p@example.com", .apikey = "p", .password = &fx.hash, .enabled = false });
    try fx.db.addLogin(.{ .id = 10, .name = "b", .email = "b@example.com", .apikey = "b", .password = &fx.hash, .banned = true });
    for ([_][]const u8{ "c%40example.com", "p%40example.com", "b%40example.com" }) |email| {
        try testing.expectEqual(http.Status.see_other, (try ask(&fx, email, "203.0.113.5", t0)).status);
    }
    try testing.expectEqual(@as(usize, 3), try box.sent());
    try testing.expectEqual(@as(usize, 3), fx.db.resets.items.len);
}

test "reset request: refused without the cookie, the token or the right Origin" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const page = try fx.loginPage("/password/email", t0);
    const good = try std.fmt.allocPrint(fx.arena(), "csrf={s}&email=me%40example.com", .{page.token});
    const bad = try std.fmt.allocPrint(fx.arena(), "csrf={s}&email=me%40example.com", .{try fixture.wrongToken(fx.arena(), page.token)});
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/password/email", good, null, t0)).status);
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/password/email", bad, page.cookie, t0)).status);
    const cross = try fx.call(.{ .method = .POST, .path = "/password/email", .host = fixture.host, .origin = "https://evil.example", .cookie = page.cookie, .body = good, .client_ip = "203.0.113.5" }, t0);
    try testing.expectEqual(http.Status.forbidden, cross.status);
    try testing.expectEqual(@as(usize, 0), try box.sent());
    try testing.expectEqual(@as(usize, 0), fx.db.resets.items.len);
}

test "reset request: what is not an address is a 422 that keeps it in the form" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const r = try ask(&fx, "%22%3E%3Cscript%3E", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.unprocessable_entity, r.status);
    try testing.expect(has(r.body, "The email must be a valid email address."));
    try testing.expect(has(r.body, "value=\"&quot;&gt;&lt;script&gt;\""));
    try testing.expect(!has(r.body, "<script>"));
    const empty = try ask(&fx, "", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.unprocessable_entity, empty.status);
    try testing.expect(has(empty.body, "The email field is required."));
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "reset request: three mails an hour per address, the answer unchanged and the last link kept" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    for (0..3) |i| _ = try ask(&fx, "me%40example.com", "203.0.113.5", t0 + @as(i64, @intCast(i)) * 1000);
    try testing.expectEqual(@as(usize, 3), try box.sent());
    const fourth = try ask(&fx, "me%40example.com", "203.0.113.6", t0 + 120_000);
    try testing.expectEqual(http.Status.see_other, fourth.status);
    try testing.expectEqualStrings("/login?msg=reset_sent", fourth.location.?);
    try testing.expectEqual(@as(usize, 3), try box.sent());
    // the third link is still the one that works
    try testing.expectEqualStrings(&sha256Hex(tokenOf(box.mail(2).body)), fx.db.resets.items[0].token);
    // an hour after the first, the address may be asked for again
    _ = try ask(&fx, "me%40example.com", "203.0.113.5", t0 + 60 * 60 * 1000);
    try testing.expectEqual(@as(usize, 4), try box.sent());
}

test "reset request: addresses without an account are counted too, whatever their case" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    for (0..3) |_| _ = try ask(&fx, "Me%40Example.com", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.see_other, (try ask(&fx, "me%40example.com", "203.0.113.6", t0)).status);
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "reset request: five posts a minute per source, then 429" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    for (0..5) |i| {
        const email = try std.fmt.allocPrint(fx.arena(), "u{d}%40example.com", .{i});
        try testing.expectEqual(http.Status.see_other, (try ask(&fx, email, "203.0.113.5", t0)).status);
    }
    const r = try ask(&fx, "me%40example.com", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.too_many_requests, r.status);
    try testing.expectEqualStrings("60", r.retry_after.?);
    try testing.expect(has(r.body, "Too many attempts. Please try again in 60 seconds."));
    try testing.expectEqual(@as(usize, 0), try box.sent());
    try testing.expectEqual(http.Status.see_other, (try ask(&fx, "me%40example.com", "203.0.113.6", t0)).status);
    try testing.expectEqual(http.Status.see_other, (try ask(&fx, "me%40example.com", "203.0.113.5", t0 + 60_000)).status);
}

test "reset request: a token the database refuses gives the same answer as an unknown address" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.db.fail_replace_reset_once = error.QueryFailed; // e.g. the grant on password_resets is missing
    const r = try ask(&fx, "me%40example.com", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/login?msg=reset_sent", r.location.?);
    try testing.expectEqual(@as(usize, 0), try box.sent());
    // and it did not use one of the three
    for (0..3) |_| _ = try ask(&fx, "me%40example.com", "203.0.113.5", t0);
    try testing.expectEqual(@as(usize, 3), try box.sent());
}

test "reset request: a database that is away is an error, and costs the address nothing" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.db.fail_find_login_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, ask(&fx, "me%40example.com", "203.0.113.5", t0));
    for (0..3) |_| _ = try ask(&fx, "me%40example.com", "203.0.113.5", t0);
    try testing.expectEqual(@as(usize, 3), try box.sent());
}
