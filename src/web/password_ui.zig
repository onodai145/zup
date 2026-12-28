//! Password reset (2d spec, section 8): asking for a link by mail, and setting a new password with
//! it. The functions take the `ui.Ui`
//! value as `self`, like account_ui.zig. `ui.Ui.handle` calls `handle` only while mail is on, and
//! hands over the queue.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const audit = @import("../audit.zig");
const captcha = @import("../captcha.zig");
const clock = @import("../clock.zig");
const model = @import("../model.zig");
const message = @import("../mail/message.zig");
const outbox = @import("../mail/outbox.zig");
const texts = @import("../mail/texts.zig");
const forms = @import("forms.zig");
const layout = @import("pages.zig");
const pages = @import("password_pages.zig");
const password = @import("password.zig");
const throttle = @import("throttle.zig");
const fixture = @import("ui_fixture.zig");
const ui = @import("ui.zig");

const log = std.log.scoped(.ui);

const msg_email_required = "The email field is required.";
const msg_email_invalid = "The email must be a valid email address.";
const msg_captcha = "A valid captcha is required.";
const msg_captcha_unavailable = "The captcha could not be checked. Please try again in a moment.";
const msg_bad_token = "This password reset token is invalid.";
/// How long a link works.
const token_lifetime_s = 60 * 60;

/// The paths of the reset, below the prefix.
pub const Page = union(enum) {
    /// `/password/email`
    request,
    /// `/password/reset`
    set,
    /// `/password/reset/{token}`, the token as it came.
    link: []const u8,
};

pub fn handle(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64, page: Page, mail: *outbox.Outbox) !ui.Response {
    switch (page) {
        .request => return switch (req.method) {
            .GET, .HEAD => requestForm(self, arena, req, now_ms),
            .POST => requestSubmit(self, arena, req, now_ms, mail),
            else => ui.methodNotAllowed("GET, HEAD, POST"),
        },
        .set => return if (req.method == .POST) setSubmit(self, arena, req, now_ms) else ui.methodNotAllowed("POST"),
        .link => |token| return switch (req.method) {
            .GET, .HEAD => linkPage(self, arena, req, now_ms, token),
            else => ui.methodNotAllowed("GET, HEAD"),
        },
    }
}

/// 32 random bytes in hex: the token of a link, and a new `remember_token`.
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
fn recordRefusal(self: anytype, client_ip: []const u8, reason: audit.Reason) void {
    self.state.audit.record(.{ .event = .password_reset_refused, .reason = reason, .ip = client_ip });
}

fn tooManyText(arena: Allocator, seconds: u32) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "Too many attempts. Please try again in {d} seconds.", .{seconds});
}

fn wellFormed(token: []const u8) bool {
    if (token.len != @typeInfo(Token).array.len) return false;
    for (token) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return false;
    return true;
}

/// What a link's token names.
const Link = union(enum) {
    account: model.LoginUser,
    /// zup made it, and its hour is over.
    expired,
    /// Anything else.
    unknown,
};

fn accountFor(self: anytype, arena: Allocator, now_ms: i64, token: []const u8) !Link {
    if (!wellFormed(token)) return .unknown;
    const row = (try self.db.findResetToken(arena, &tokenHash(token))) orelse return .unknown;
    // zup wrote the time and only zup reads it: a row from the future is not a live one either.
    const age = @divFloor(now_ms, 1000) - row.created;
    if (row.created < 0 or age < 0) return .unknown;
    if (age >= token_lifetime_s) return .expired;
    const user = (try self.db.findUserByEmail(arena, row.email)) orelse return .unknown;
    return .{ .account = user };
}

fn badToken(self: anytype, arena: Allocator, client_ip: []const u8, reason: audit.Reason) !ui.Response {
    recordRefusal(self, client_ip, reason);
    return .{ .status = .not_found, .body = try layout.problem(arena, self.ctx(), "Reset Password", msg_bad_token) };
}

fn linkPage(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64, token: []const u8) !ui.Response {
    const v = switch (try self.visitorPage(arena, req, now_ms)) {
        .answer => |r| return r,
        .visitor => |v| v,
    };
    const why: ?audit.Reason = switch (try accountFor(self, arena, now_ms, token)) {
        .account => null,
        .expired => .token_expired,
        .unknown => .token_unknown,
    };
    if (why) |reason| {
        var r = try badToken(self, arena, req.client_ip, reason);
        r.set_cookie = v.set_cookie;
        return r;
    }
    return .{
        .body = try pages.set(arena, self.ctx(), .{ .csrf = &v.token, .token = token }),
        .set_cookie = v.set_cookie,
        .set_login_cookie = v.set_login_cookie,
    };
}

fn setSubmit(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64) !ui.Response {
    const v = switch (try self.visitorPost(arena, req, now_ms, .password_reset_refused)) {
        .answer => |r| return r,
        .visitor => |v| v,
    };
    const token = (try forms.field(arena, req.body, "token")) orelse "";
    const source = throttle.sourceKey(req.client_ip);
    if (self.state.reset_posts.tryAcquire(self.io, now_ms, source)) |seconds| {
        recordRefusal(self, req.client_ip, .rate_limited);
        return .{
            .status = .too_many_requests,
            .body = try pages.set(arena, self.ctx(), .{ .csrf = &v.token, .token = token, .message = .{ .is_error = true, .text = try tooManyText(arena, seconds) } }),
            .retry_after = try std.fmt.allocPrint(arena, "{d}", .{seconds}),
        };
    }
    const user = switch (try accountFor(self, arena, now_ms, token)) {
        .account => |u| u,
        .expired => return badToken(self, arena, req.client_ip, .token_expired),
        .unknown => return badToken(self, arena, req.client_ip, .token_unknown),
    };
    const pw = (try forms.field(arena, req.body, "password")) orelse "";
    const confirmation = (try forms.field(arena, req.body, "password_confirmation")) orelse "";
    if (password.newPasswordProblem(pw, confirmation)) |why| return .{
        .status = .unprocessable_entity,
        .body = try pages.set(arena, self.ctx(), .{ .csrf = &v.token, .token = token, .message = .{ .is_error = true, .text = why } }),
    };
    const hash = try password.hash(self.io, pw, self.cfg.password_hash_rounds);
    var ts_buf: [19]u8 = undefined;
    // With it a new remember token: nobody stays signed in to the PHP application on a cookie.
    const remember = try newToken(self.io);
    // The write takes the token with it, in the same transaction: of two posts with one link,
    // one gets the password and the other finds the link gone.
    self.db.resetPassword(user.id, user.email, &tokenHash(token), &hash, &remember, clock.formatUtc(&ts_buf, @intCast(@divFloor(now_ms, 1000)))) catch |err| {
        if (err == error.TokenGone) return badToken(self, arena, req.client_ip, .token_unknown);
        return err;
    };
    _ = self.state.sessions.destroyAllForUser(self.io, now_ms, user.id, .password_hash_changed);
    self.state.audit.record(.{ .event = .password_reset, .user = user.id, .ip = req.client_ip });
    if (self.refusal(user) != null) return self.redirect(arena, .see_other, "/login?msg=reset_done");
    return self.signIn(arena, req, now_ms, v.sid, user.id, &hash, .password_reset);
}

fn requestForm(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64) !ui.Response {
    const v = switch (try self.visitorPage(arena, req, now_ms)) {
        .answer => |r| return r,
        .visitor => |v| v,
    };
    return .{
        .body = try pages.request(arena, self.ctx(), .{ .csrf = &v.token, .captcha = self.captchaWidget() }),
        .set_cookie = v.set_cookie,
        .set_login_cookie = v.set_login_cookie,
        .captcha = self.captchaProvider(),
    };
}

/// The request page again, with `text` as the reason (and the widget, if the captcha is on).
fn requestAgain(self: anytype, arena: Allocator, token: []const u8, email: []const u8, status: http.Status, text: []const u8) !ui.Response {
    return .{
        .status = status,
        .body = try pages.request(arena, self.ctx(), .{
            .csrf = token,
            .email = email,
            .message = .{ .is_error = true, .text = text },
            .captcha = self.captchaWidget(),
        }),
        .captcha = self.captchaProvider(),
    };
}

fn requestSubmit(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64, mail: *outbox.Outbox) !ui.Response {
    const v = switch (try self.visitorPost(arena, req, now_ms, .password_reset_refused)) {
        .answer => |r| return r,
        .visitor => |v| v,
    };
    const email = (try forms.field(arena, req.body, "email")) orelse "";
    const source = throttle.sourceKey(req.client_ip);
    if (self.state.reset_requests.tryAcquire(self.io, now_ms, source)) |seconds| {
        recordRefusal(self, req.client_ip, .rate_limited);
        var r = try requestAgain(self, arena, &v.token, email, .too_many_requests, try tooManyText(arena, seconds));
        r.retry_after = try std.fmt.allocPrint(arena, "{d}", .{seconds});
        return r;
    }
    if (!message.validAddress(email))
        return requestAgain(self, arena, &v.token, email, .unprocessable_entity, if (email.len == 0) msg_email_required else msg_email_invalid);
    // After the form's own checks (a token is used up by one question), before anything is looked up or mailed (3b spec, section 7.2).
    if (self.state.captcha) |checker| {
        const token = try forms.field(arena, req.body, captcha.info(checker.settings.provider).field);
        switch (checker.check(arena, token, req.client_ip)) {
            .passed => {},
            .rejected => {
                recordRefusal(self, req.client_ip, .captcha);
                return requestAgain(self, arena, &v.token, email, .unprocessable_entity, msg_captcha);
            },
            .unavailable => {
                recordRefusal(self, req.client_ip, .captcha_unavailable);
                return requestAgain(self, arena, &v.token, email, .service_unavailable, msg_captcha_unavailable);
            },
        }
    }
    try sendLink(self, arena, req, now_ms, mail, email);
    return self.redirect(arena, .see_other, "/login?msg=reset_sent");
}

/// Mails a new link to the account of `email`, if there is one and the address has not had its
/// three of this hour. Nothing the visitor is shown depends on which of those it was.
fn sendLink(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64, mail: *outbox.Outbox, email: []const u8) !void {
    const key = throttle.emailKey(email);
    // Counted for every address, with an account or not, before the database is asked.
    if (self.state.reset_mails.tryAcquire(self.io, now_ms, key) != null) return recordRefusal(self, req.client_ip, .address_rate_limited);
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
    const queued = mail.tryEnqueue(.{
        .kind = .password_reset,
        .user_id = user.id,
        .to = user.email,
        .subject = texts.subject_password_reset,
        .body = try texts.passwordReset(arena, url),
    });
    if (!queued) {
        // No mail went, so the address has not had one of its three: it may ask again.
        self.state.reset_mails.release(self.io, key);
        return;
    }
    self.state.audit.record(.{ .event = .password_reset_requested, .user = user.id, .ip = req.client_ip });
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

/// `ask` with what the provider's script put in the form (null: nothing).
fn askWith(fx: *Fx, email: []const u8, token: ?[]const u8, ip: []const u8, now_ms: i64) !ui.Response {
    const path = try std.fmt.allocPrint(fx.arena(), "{s}/password/email", .{fx.cfg.ui_base_path});
    const page = try fx.loginPage(path, now_ms);
    const plain = try std.fmt.allocPrint(fx.arena(), "csrf={s}&email={s}", .{ page.token, email });
    const body = if (token) |t|
        try std.fmt.allocPrint(fx.arena(), "{s}&{s}={s}", .{ plain, captcha.info(fx.state.captcha.?.settings.provider).field, t })
    else
        plain;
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

test "reset request: a mail the full queue dropped costs the address nothing" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var gate: Io.Semaphore = .{};
    box.rec.gate = &gate;
    // Fill the queue while the worker is held at the gate. It must hold the first mail before the
    // rest go in: taking one later would leave room for one of the three below.
    try testing.expect(box.queue.tryEnqueue(.{ .kind = .new_user, .user_id = null, .to = "filler@example.com", .subject = "filler", .body = "" }));
    try box.rec.waitStarted(1);
    var filled: usize = 1;
    while (box.queue.tryEnqueue(.{ .kind = .new_user, .user_id = null, .to = "filler@example.com", .subject = "filler", .body = "" })) filled += 1;
    // Three requests, the answer as ever, and none of the mails went.
    for (0..3) |i| {
        const r = try ask(&fx, "me%40example.com", "203.0.113.5", t0 + @as(i64, @intCast(i)) * 1000);
        try testing.expectEqualStrings("/login?msg=reset_sent", r.location.?);
    }
    for (0..filled) |_| gate.post(testing.io);
    try box.rec.waitFor(filled);
    box.consumed += filled;
    box.markers += filled;
    // The queue has room again: the address still has its three, and the mail goes.
    _ = try ask(&fx, "me%40example.com", "203.0.113.5", t0 + 10_000);
    gate.post(testing.io);
    gate.post(testing.io);
    try testing.expectEqual(@as(usize, 1), try box.sent());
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

/// Asks for a link for `me` and returns its token.
fn mailedToken(fx: *Fx, box: *Mailbox, now_ms: i64) ![]const u8 {
    const before = try box.sent();
    _ = try ask(fx, "me%40example.com", "203.0.113.99", now_ms);
    try testing.expectEqual(before + 1, try box.sent());
    return tokenOf(box.mail(before).body);
}

fn linkPath(fx: *Fx, token: []const u8) ![]const u8 {
    return std.fmt.allocPrint(fx.arena(), "{s}/password/reset/{s}", .{ fx.cfg.ui_base_path, token });
}

/// The post of the new password, with the form token of the request page (every form of a visitor
/// takes the same one).
fn setPassword(fx: *Fx, token: []const u8, pw: []const u8, confirmation: []const u8, ip: []const u8, now_ms: i64) !ui.Response {
    const base = fx.cfg.ui_base_path;
    const page = try fx.loginPage(try std.fmt.allocPrint(fx.arena(), "{s}/password/email", .{base}), now_ms);
    const body = try std.fmt.allocPrint(fx.arena(), "csrf={s}&token={s}&password={s}&password_confirmation={s}", .{ page.token, token, pw, confirmation });
    const path = try std.fmt.allocPrint(fx.arena(), "{s}/password/reset", .{base});
    return fx.call(.{ .method = .POST, .path = path, .host = fixture.host, .cookie = page.cookie, .body = body, .client_ip = ip }, now_ms);
}

fn sessionId(cookie: []const u8) []const u8 {
    return cookie[std.mem.indexOfScalar(u8, cookie, '=').? + 1 ..];
}

test "reset link: the form for a live token carries the token and no address" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    const r = try fx.get(try linkPath(&fx, token), null, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(has(r.body, "<form method=\"post\" action=\"/z/password/reset\">"));
    try testing.expect(has(r.body, try std.fmt.allocPrint(fx.arena(), "name=\"token\" value=\"{s}\"", .{token})));
    try testing.expect(has(r.body, "name=\"password\""));
    try testing.expect(has(r.body, "name=\"password_confirmation\""));
    try testing.expect(!has(r.body, "me@example.com"));
    try testing.expect(r.set_login_cookie != null);
    const put = try fx.call(.{ .method = .POST, .path = try linkPath(&fx, token), .host = fixture.host, .client_ip = "203.0.113.5" }, t0);
    try testing.expectEqual(http.Status.method_not_allowed, put.status);
    const get = try fx.get("/z/password/reset", null, t0);
    try testing.expectEqual(http.Status.method_not_allowed, get.status);
    try testing.expectEqualStrings("POST", get.allow.?);
}

test "reset link: 404 for what is not a live token, and after an hour" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    var upper: [64]u8 = undefined;
    _ = std.ascii.upperString(&upper, token);
    const unknown: [64]u8 = @splat('0');
    for ([_][]const u8{ "", "abc", token[0..63], &upper, &unknown, "a/b" }) |bad| {
        const r = try fx.get(try linkPath(&fx, bad), null, t0);
        try testing.expectEqual(http.Status.not_found, r.status);
        if (std.mem.indexOfScalar(u8, bad, '/') == null) try testing.expect(has(r.body, "This password reset token is invalid."));
    }
    const path = try linkPath(&fx, token);
    try testing.expectEqual(http.Status.ok, (try fx.get(path, null, t0 + 3_599_000)).status);
    try testing.expectEqual(http.Status.not_found, (try fx.get(path, null, t0 + 3_600_000)).status);
    // a creation time in the future is not a live one either
    try testing.expectEqual(http.Status.not_found, (try fx.get(path, null, t0 - 1000)).status);
    // the post is held to the same hour
    const late = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0 + 3_600_000);
    try testing.expectEqual(http.Status.not_found, late.status);
    try testing.expectEqualStrings(&fx.hash, fx.db.passwordOf(7).?);
}

test "reset: the new password works, every old session ends and a new one starts" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const old_a = try fx.signIn(t0);
    const old_b = try fx.signIn(t0);
    const token = try mailedToken(&fx, &box, t0);
    _ = try fx.takeAudit();
    const r = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/z/", r.location.?);
    try testing.expect(has(try fx.takeAudit(), "level=info scope=audit event=login via=password_reset user=7 ip=203.0.113.5\n"));
    const stored = fx.db.passwordOf(7).?;
    try testing.expect(std.mem.startsWith(u8, stored, "$2y$04$")); // what PHP can verify, at the configured cost
    try testing.expect(password.verify(stored, "battery staple"));
    try testing.expect(!password.verify(stored, "correct horse"));
    try testing.expectEqual(@as(usize, 0), fx.db.resets.items.len);
    // destroyed in the store, not only refused by the password fingerprint
    for ([_][]const u8{ old_a, old_b }) |c| try testing.expect(fx.state.sessions.lookup(testing.io, t0, sessionId(c), false) == null);
    const new = fixture.cookiePair(r.set_cookie.?);
    try testing.expectEqual(http.Status.ok, (try fx.get("/z/", new, t0)).status);
    _ = try fx.takeAudit();
    _ = try fx.get("/z/", old_a, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=session_revoked reason=password_hash_changed user=7 ip=203.0.113.5\n", try fx.takeAudit());
}

test "reset: a link works once" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    const first = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.see_other, first.status);
    const after = fx.db.passwordOf(7).?;
    const again = try setPassword(&fx, token, "another+password", "another+password", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.not_found, again.status);
    try testing.expectEqualStrings(after, fx.db.passwordOf(7).?);
    try testing.expectEqual(http.Status.not_found, (try fx.get(try linkPath(&fx, token), null, t0)).status);
}

test "reset: a password against the rules is a 422 that keeps the token" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "battery+staple", "battery+stapler", "The password confirmation does not match." },
        .{ "short", "short", "The password must be at least 8 characters." },
        .{ "abcd%00efgh", "abcd%00efgh", "The password contains characters that cannot be used." },
        .{ "", "", "The password field is required." },
    };
    for (cases) |c| {
        const r = try setPassword(&fx, token, c[0], c[1], "203.0.113.5", t0);
        try testing.expectEqual(http.Status.unprocessable_entity, r.status);
        try testing.expect(has(r.body, c[2]));
        try testing.expect(has(r.body, token));
    }
    try testing.expectEqualStrings(&fx.hash, fx.db.passwordOf(7).?);
    try testing.expectEqual(http.Status.ok, (try fx.get(try linkPath(&fx, token), null, t0)).status);
}

test "reset: an account that may not sign in gets its new password and no session" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const states = [_]struct { banned: bool, enabled: bool, confirmed: bool }{
        .{ .banned = true, .enabled = true, .confirmed = true },
        .{ .banned = false, .enabled = false, .confirmed = true },
        .{ .banned = false, .enabled = true, .confirmed = false },
    };
    for (states, 0..) |st, i| {
        fx.db.logins.items[0].banned = st.banned;
        fx.db.logins.items[0].enabled = st.enabled;
        fx.db.logins.items[0].confirmed = st.confirmed;
        // an hour apart: the address may be asked for three times an hour
        const now = t0 + @as(i64, @intCast(i)) * 3_600_000;
        const token = try mailedToken(&fx, &box, now);
        const r = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", now);
        try testing.expectEqual(http.Status.see_other, r.status);
        try testing.expectEqualStrings("/z/login?msg=reset_done", r.location.?);
        try testing.expect(r.set_cookie == null);
    }
    try testing.expect(password.verify(fx.db.passwordOf(7).?, "battery staple"));
}

test "reset: refused without the cookie, the token or the right Origin, and nothing changes" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    const page = try fx.loginPage("/password/email", t0);
    const good = try std.fmt.allocPrint(fx.arena(), "csrf={s}&token={s}&password=battery+staple&password_confirmation=battery+staple", .{ page.token, token });
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/password/reset", good, null, t0)).status);
    const cross = try fx.call(.{ .method = .POST, .path = "/password/reset", .host = fixture.host, .origin = "https://evil.example", .cookie = page.cookie, .body = good, .client_ip = "203.0.113.5" }, t0);
    try testing.expectEqual(http.Status.forbidden, cross.status);
    try testing.expectEqualStrings(&fx.hash, fx.db.passwordOf(7).?);
}

test "reset: five posts a minute per source, then 429, whatever the token" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    for (0..5) |_| try testing.expectEqual(http.Status.not_found, (try setPassword(&fx, "nope", "x", "x", "203.0.113.5", t0)).status);
    const r = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.too_many_requests, r.status);
    try testing.expectEqualStrings("60", r.retry_after.?);
    try testing.expect(has(r.body, "Too many attempts. Please try again in 60 seconds."));
    try testing.expectEqualStrings(&fx.hash, fx.db.passwordOf(7).?);
    const escaped = try setPassword(&fx, "%22%3E%3Cscript%3E", "x", "x", "203.0.113.5", t0);
    try testing.expect(!has(escaped.body, "<script>"));
    const later = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0 + 60_000);
    try testing.expectEqual(http.Status.see_other, later.status);
}

test "reset: the link of an account that is gone is a 404" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    try testing.expectEqual(http.Status.ok, (try fx.get(try linkPath(&fx, token), null, t0)).status);
    _ = fx.db.logins.orderedRemove(0); // the fixture's row owns nothing of its own
    try testing.expectEqual(http.Status.not_found, (try fx.get(try linkPath(&fx, token), null, t0)).status);
    try testing.expectEqual(http.Status.not_found, (try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0)).status);
}

test "reset: a signed-in visitor goes to the account page, from the link and from the post" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    const me = try fx.signIn(t0);
    const r = try fx.get(try linkPath(&fx, token), me, t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/", r.location.?);
    const p = try fx.post("/password/reset", "token=x", me, t0);
    try testing.expectEqual(http.Status.see_other, p.status);
    try testing.expectEqualStrings(&fx.hash, fx.db.passwordOf(7).?);
}

test "reset: a link another post has just used is a 404, and nothing changes" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const me = try fx.signIn(t0);
    const token = try mailedToken(&fx, &box, t0);
    const before = try testing.allocator.dupe(u8, fx.db.passwordOf(7).?);
    defer testing.allocator.free(before);
    // the token is taken between the check of the page and the write
    fx.db.take_reset_token_once = true;
    const r = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.not_found, r.status);
    try testing.expectEqualStrings(before, fx.db.passwordOf(7).?);
    try testing.expect(fx.state.sessions.lookup(testing.io, t0, sessionId(me), false) != null);
}

test "reset: a password that could not be stored is an error and the link keeps working" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const me = try fx.signIn(t0);
    const token = try mailedToken(&fx, &box, t0);
    fx.db.fail_update_password_once = error.QueryFailed;
    try testing.expectError(error.QueryFailed, setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0));
    try testing.expect(fx.state.sessions.lookup(testing.io, t0, sessionId(me), false) != null);
    const r = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.see_other, r.status);
}

test "login page: Forgot Password and Register are zup's while mail is on, the PHP application's otherwise" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    const off = try fx.get("/z/login", null, t0);
    try testing.expect(has(off.body, "<a href=\"/password/email\">Forgot Password</a>"));
    try testing.expect(has(off.body, "<a href=\"/register\">Register</a>"));
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const on = try fx.get("/z/login", null, t0);
    try testing.expect(has(on.body, "<a href=\"/z/password/email\">Forgot Password</a>"));
    try testing.expect(has(on.body, "<a href=\"/z/register\">Register</a>"));
    // the page shown again after a wrong password has the same links
    const page = try fx.loginPage("/z/login", t0);
    const wrong = try fx.post("/z/login", try fx.form(page.token, "me%40example.com", "nope"), page.cookie, t0);
    try testing.expectEqual(http.Status.unauthorized, wrong.status);
    try testing.expect(has(wrong.body, "<a href=\"/z/password/email\">Forgot Password</a>"));
    try testing.expect(has(wrong.body, "<a href=\"/z/register\">Register</a>"));
}

test "login page: what a reset redirects with" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const sent = try fx.getQuery("/login", "msg=reset_sent", null, t0);
    try testing.expect(has(sent.body, "<p class=\"notice-info\" role=\"status\">If that address belongs to an account, we have sent a link to reset the password.</p>"));
    const done = try fx.getQuery("/login", "msg=reset_done", null, t0);
    try testing.expect(has(done.body, "<p class=\"notice-info\" role=\"status\">Your password has been reset. Please sign in.</p>"));
    const other = try fx.getQuery("/login", "msg=reset_other", null, t0);
    try testing.expect(!has(other.body, "notice-"));
}

test "reset: the PHP application's Remember Me cookie ends with the old password" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const before = fx.db.logins.items[0].remember_token;
    const token = try mailedToken(&fx, &box, t0);
    fx.db.fail_update_password_once = error.QueryFailed;
    try testing.expectError(error.QueryFailed, setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0));
    try testing.expectEqualStrings(&before, &fx.db.logins.items[0].remember_token);
    _ = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0);
    const after = fx.db.logins.items[0].remember_token;
    try testing.expect(!std.mem.eql(u8, &before, &after));
    for (after) |ch| try testing.expect(std.ascii.isAlphanumeric(ch));
    // and it is not the token of the link, which was in a mail
    try testing.expect(!std.mem.eql(u8, token, &after));
}

const good_reply: captcha.Reply = .{ .http = .{ .status = 200, .body = "{\"success\":true}" } };
const refused_reply: captcha.Reply = .{ .http = .{ .status = 200, .body = "{\"success\":false,\"error-codes\":[\"invalid-input-response\"]}" } };

test "captcha on: the request page has the widget and the policy of its provider; the login page keeps the usual one" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .provider = .recaptcha };
    fc.install(&fx);
    const r = try fx.get("/z/password/email", null, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(has(r.body, "<div class=\"g-recaptcha\" data-sitekey=\"SITEKEY\"></div>"));
    try testing.expect(has(r.body, "<script src=\"https://www.google.com/recaptcha/api.js\" async defer></script>"));
    try testing.expect(std.mem.indexOf(u8, r.body, "g-recaptcha").? < std.mem.indexOf(u8, r.body, "Send Reset Link").?);
    try testing.expect(!has(r.body, "style=") and !has(r.body, "SECRETKEY"));
    try testing.expectEqualStrings(ui.cspFor(.recaptcha), fixture.cspOf(r));
    try testing.expectEqualStrings(ui.csp, fixture.cspOf(try fx.get("/z/login", null, t0)));
}

test "captcha on: no token, an empty one or a refused one: 422, no mail; the page is back with the widget and the address" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .reply = refused_reply };
    fc.install(&fx);
    const cases = [_]?[]const u8{ null, "", "bad" };
    for (cases, 0..) |token, n| {
        const ip = try std.fmt.allocPrint(fx.arena(), "198.51.100.{d}", .{n + 1});
        const r = try askWith(&fx, "me%40example.com", token, ip, t0);
        try testing.expectEqual(http.Status.unprocessable_entity, r.status);
        try testing.expect(has(r.body, "A valid captcha is required."));
        try testing.expect(has(r.body, "data-sitekey=\"SITEKEY\"") and has(r.body, "value=\"me@example.com\""));
        try testing.expect(!has(r.body, "invalid-input-response") and !has(r.body, "SECRETKEY"));
        try testing.expectEqualStrings(ui.cspFor(.recaptcha), fixture.cspOf(r));
    }
    try testing.expectEqual(@as(usize, 1), fc.calls);
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "captcha on: a provider that cannot be asked is a 503 and no mail goes; once it can, the request goes through" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .reply = .{ .failed = "Timeout was reached" } };
    fc.install(&fx);
    const down = try askWith(&fx, "me%40example.com", "good", "198.51.100.1", t0);
    try testing.expectEqual(http.Status.service_unavailable, down.status);
    try testing.expect(has(down.body, "The captcha could not be checked. Please try again in a moment."));
    try testing.expect(!has(down.body, "Timeout") and !has(down.body, "SECRETKEY"));
    try testing.expectEqual(@as(usize, 0), try box.sent());
    fc.reply = good_reply;
    const up = try askWith(&fx, "me%40example.com", "good", "198.51.100.2", t0);
    try testing.expectEqual(http.Status.see_other, up.status);
    try testing.expectEqualStrings("/z/login?msg=reset_sent", up.location.?);
    try testing.expectEqual(@as(usize, 1), try box.sent());
    try testing.expectEqualStrings("me@example.com", box.mail(0).to);
}

test "captcha on: an unknown address gets the same answer, after the same question; a bad address or a source over its limit is not asked about" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{};
    fc.install(&fx);
    const unknown = try askWith(&fx, "nobody%40example.com", "good", "198.51.100.1", t0);
    try testing.expectEqual(http.Status.see_other, unknown.status);
    try testing.expectEqualStrings("/z/login?msg=reset_sent", unknown.location.?);
    try testing.expectEqual(@as(usize, 1), fc.calls);
    try testing.expectEqual(@as(usize, 0), try box.sent());
    // not an address: the form is refused before the provider is asked
    const bad = try askWith(&fx, "alice", "good", "198.51.100.2", t0);
    try testing.expectEqual(http.Status.unprocessable_entity, bad.status);
    try testing.expect(has(bad.body, "The email must be a valid email address."));
    try testing.expectEqual(@as(usize, 1), fc.calls);
    // a source over its limit is turned away first
    for (0..5) |_| _ = try askWith(&fx, "alice", "good", "198.51.100.50", t0);
    const limited = try askWith(&fx, "me%40example.com", "good", "198.51.100.50", t0);
    try testing.expectEqual(http.Status.too_many_requests, limited.status);
    try testing.expectEqual(@as(usize, 1), fc.calls);
}

test "captcha on, mail off: the page is still not there; captcha off: no widget, the usual policy" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var fc: fixture.FakeCaptcha = .{};
    fc.install(&fx);
    try testing.expectEqual(http.Status.not_found, (try fx.get("/z/password/email", null, t0)).status);
    fx.state.captcha = null;
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const r = try fx.get("/z/password/email", null, t0);
    try testing.expect(!has(r.body, "data-sitekey"));
    try testing.expectEqualStrings(ui.csp, fixture.cspOf(r));
    try testing.expectEqual(http.Status.see_other, (try ask(&fx, "me%40example.com", "198.51.100.1", t0)).status);
}

test "captcha on: setting the new password from a mailed link asks for no captcha (spec 7.2)" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0); // asked before the captcha is on
    var fc: fixture.FakeCaptcha = .{ .reply = refused_reply };
    fc.install(&fx);
    const r = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expect(password.verify(fx.db.passwordOf(7).?, "battery staple"));
    try testing.expectEqual(@as(usize, 0), fc.calls);
}

test "reset requests are recorded for accounts, and refusals for anybody" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    _ = try ask(&fx, "nobody%40example.com", "203.0.113.5", t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
    _ = try ask(&fx, "me%40example.com", "203.0.113.5", t0);
    try testing.expectEqualStrings("level=info scope=audit event=password_reset_requested user=7 ip=203.0.113.5\n", try fx.takeAudit());
    // Two posts so far: the sixth of the minute is over the source's limit.
    for (0..3) |i| _ = try ask(&fx, try std.fmt.allocPrint(fx.arena(), "u{d}%40example.com", .{i}), "203.0.113.5", t0);
    _ = try ask(&fx, "me%40example.com", "203.0.113.5", t0);
    try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=rate_limited ip=203.0.113.5\n", try fx.takeAudit());
    // The address has had one mail of its three.
    _ = try ask(&fx, "me%40example.com", "203.0.113.6", t0);
    _ = try ask(&fx, "me%40example.com", "203.0.113.6", t0);
    _ = try fx.takeAudit();
    _ = try ask(&fx, "me%40example.com", "203.0.113.6", t0);
    try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=address_rate_limited ip=203.0.113.6\n", try fx.takeAudit());
}

test "a request the captcha stops is recorded" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .reply = refused_reply };
    fc.install(&fx);
    _ = try askWith(&fx, "me%40example.com", "bad", "203.0.113.5", t0);
    try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=captcha ip=203.0.113.5\n", try fx.takeAudit());
    fc.reply = .{ .failed = "timeout" };
    _ = try askWith(&fx, "me%40example.com", "good", "203.0.113.5", t0);
    try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=captcha_unavailable ip=203.0.113.5\n", try fx.takeAudit());
}

test "a new password is recorded, then the sign-in it starts" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    _ = try fx.takeAudit();
    _ = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0);
    try testing.expectEqualStrings("level=info scope=audit event=password_reset user=7 ip=203.0.113.5\nlevel=info scope=audit event=login via=password_reset user=7 ip=203.0.113.5\n", try fx.takeAudit());
}

test "reset posts refused for their Origin or their token are recorded" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    for ([_][]const u8{ "/password/email", "/password/reset" }) |path| {
        const page = try fx.loginPage("/password/email", t0);
        const body = try std.fmt.allocPrint(fx.arena(), "csrf={s}&email=me%40example.com", .{page.token});
        const foreign = try fx.call(.{ .method = .POST, .path = path, .host = fixture.host, .origin = "https://evil.example", .cookie = page.cookie, .body = body, .client_ip = "203.0.113.5" }, t0);
        try testing.expectEqual(http.Status.forbidden, foreign.status);
        try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=origin ip=203.0.113.5\n", try fx.takeAudit());
        try testing.expectEqual(http.Status.forbidden, (try fx.post(path, "x=1", page.cookie, t0)).status);
        try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=csrf ip=203.0.113.5\n", try fx.takeAudit());
    }
}

test "reset: a token that does not work is recorded as expired or unknown, with no user" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    _ = try fx.takeAudit();
    const expired = "level=warn scope=audit event=password_reset_refused reason=token_expired ip=203.0.113.5\n";
    const unknown = "level=warn scope=audit event=password_reset_refused reason=token_unknown ip=203.0.113.5\n";
    const late = t0 + 3_600_000;

    _ = try fx.get(try linkPath(&fx, token), null, t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
    _ = try fx.get(try linkPath(&fx, token), null, late);
    try testing.expectEqualStrings(expired, try fx.takeAudit());
    _ = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", late);
    try testing.expectEqualStrings(expired, try fx.takeAudit());

    const zeros: [64]u8 = @splat('0');
    for ([_][]const u8{ "", "abc", &zeros }) |bad| {
        _ = try fx.get(try linkPath(&fx, bad), null, t0);
        try testing.expectEqualStrings(unknown, try fx.takeAudit());
        _ = try setPassword(&fx, bad, "battery+staple", "battery+staple", "203.0.113.5", t0);
        try testing.expectEqualStrings(unknown, try fx.takeAudit());
    }

    // an account that is gone
    _ = fx.db.logins.orderedRemove(0); // the fixture's row owns nothing of its own
    _ = try fx.get(try linkPath(&fx, token), null, t0);
    try testing.expectEqualStrings(unknown, try fx.takeAudit());
}
