//! Registration and the confirmation of an address (2d spec, sections 6 and 7). The functions take
//! the `ui.Ui` value as `self`, like password_ui.zig. `ui.Ui.handle` calls `handle` only while mail
//! is on, and hands over the queue.
const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;
const account_ui = @import("account_ui.zig");
const audit = @import("../audit.zig");
const captcha = @import("../captcha.zig");
const clock = @import("../clock.zig");
const message = @import("../mail/message.zig");
const model = @import("../model.zig");
const outbox = @import("../mail/outbox.zig");
const texts = @import("../mail/texts.zig");
const csrf = @import("csrf.zig");
const forms = @import("forms.zig");
const layout = @import("pages.zig");
const pages = @import("register_pages.zig");
const password = @import("password.zig");
const throttle = @import("throttle.zig");
const fixture = @import("ui_fixture.zig");
const ui = @import("ui.zig");

const msg_try_again = "Something went wrong. Please try again.";
const msg_name_required = "The name field is required.";
const msg_name_chars = "The name may only contain letters and numbers.";
const msg_name_long = "The name may not be greater than 255 characters.";
const msg_name_taken = "The name has already been taken.";
const msg_email_required = "The email field is required.";
const msg_email_invalid = "The email must be a valid email address.";
const msg_email_taken = "The email has already been taken.";
const msg_captcha = "A valid captcha is required.";
const msg_captcha_unavailable = "The captcha could not be checked. Please try again in a moment.";
const code_len = 32;

/// The paths of the registration, below the prefix.
pub const Page = union(enum) {
    /// `/register`
    form,
    /// `/register/verify/{code}`, the code as it came. Only while confirmation is required.
    verify: []const u8,
};

pub fn handle(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64, page: Page, mail: *outbox.Outbox) !ui.Response {
    if (std.meta.activeTag(page) == .verify and !self.cfg.require_email_verification) return self.notFound(arena);
    switch (page) {
        .form => return switch (req.method) {
            .GET, .HEAD => formPage(self, arena, req, now_ms),
            .POST => submit(self, arena, req, now_ms, mail),
            else => ui.methodNotAllowed("GET, HEAD, POST"),
        },
        // GET only: a HEAD, which a program may send to look at a link, must not confirm anything.
        .verify => |code| return switch (req.method) {
            .GET => verify(self, arena, req.client_ip, now_ms, mail, code),
            else => ui.methodNotAllowed("GET"),
        },
    }
}

/// A form of this server, made now.
fn newTime(self: anytype, arena: Allocator, now_ms: i64) ![]const u8 {
    return csrf.timeToken(arena, &self.state.login_key, @divFloor(now_ms, 1000));
}

fn formPage(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64) !ui.Response {
    const v = switch (try self.visitorPage(arena, req, now_ms)) {
        .answer => |r| return r,
        .visitor => |v| v,
    };
    return .{
        .body = try pages.form(arena, self.ctx(), .{ .csrf = &v.token, .my_time = try newTime(self, arena, now_ms), .captcha = self.captchaWidget() }),
        .set_cookie = v.set_cookie,
        .set_login_cookie = v.set_login_cookie,
        .captcha = self.captchaProvider(),
    };
}

/// The page again, with `text` as the reason. `my_time` is kept when the form was good enough
/// to keep: whoever corrects a typo does not have to wait five seconds again.
fn again(self: anytype, arena: Allocator, token: []const u8, now_ms: i64, status: http.Status, name: []const u8, email: []const u8, keep_time: ?[]const u8, text: []const u8) !ui.Response {
    return .{
        .status = status,
        .body = try pages.form(arena, self.ctx(), .{
            .csrf = token,
            .my_time = keep_time orelse try newTime(self, arena, now_ms),
            .name = name,
            .email = email,
            .message = .{ .is_error = true, .text = text },
            .captcha = self.captchaWidget(),
        }),
        .captcha = self.captchaProvider(),
    };
}

fn nameProblem(name: []const u8) ?[]const u8 {
    if (name.len == 0) return msg_name_required;
    if (name.len > 255) return msg_name_long;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch)) return msg_name_chars;
    return null;
}

fn emailProblem(email: []const u8) ?[]const u8 {
    if (email.len == 0) return msg_email_required;
    if (!message.validAddress(email)) return msg_email_invalid;
    return null;
}

/// A code nobody holds (only looked for when codes are kept at all).
fn freshCode(self: anytype) ![code_len]u8 {
    while (true) {
        const code = try account_ui.randomText(self.io, code_len);
        if (!self.cfg.require_email_verification) return code;
        if (!try self.db.codeTaken(&code)) return code;
    }
}

fn refusedPost(self: anytype, req: ui.Request, reason: audit.Reason) void {
    self.state.audit.record(.{ .event = .register_refused, .reason = reason, .ip = req.client_ip });
}

fn submit(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64, mail: *outbox.Outbox) !ui.Response {
    const v = switch (try self.visitorPost(arena, req, now_ms, .register_refused)) {
        .answer => |r| return r,
        .visitor => |v| v,
    };
    const name = (try forms.field(arena, req.body, "name")) orelse "";
    const email = (try forms.field(arena, req.body, "email")) orelse "";
    const pw = (try forms.field(arena, req.body, "password")) orelse "";
    const confirmation = (try forms.field(arena, req.body, "password_confirmation")) orelse "";
    const honey = (try forms.field(arena, req.body, "my_name")) orelse "";
    const my_time = try forms.field(arena, req.body, "my_time");

    // First what the source may send at all: before the bcrypt cost, and for every kind of post.
    const source = throttle.sourceKey(req.client_ip);
    if (self.state.register_posts.tryAcquire(self.io, now_ms, source)) |seconds| {
        refusedPost(self, req, .rate_limited);
        var r = try again(self, arena, &v.token, now_ms, .too_many_requests, name, email, null, try std.fmt.allocPrint(arena, "Too many attempts. Please try again in {d} seconds.", .{seconds}));
        r.retry_after = try std.fmt.allocPrint(arena, "{d}", .{seconds});
        return r;
    }
    // Then the two traps. What failed is not told.
    if (honey.len != 0) {
        refusedPost(self, req, .honeypot);
        return again(self, arena, &v.token, now_ms, .unprocessable_entity, name, email, null, msg_try_again);
    }
    const verdict = csrf.checkTime(&self.state.login_key, my_time, @divFloor(now_ms, 1000));
    if (verdict != .ok) {
        refusedPost(self, req, switch (verdict) {
            .ok => unreachable,
            .too_early => .form_too_early,
            .stale => .form_expired,
            .forged => .form,
        });
        return again(self, arena, &v.token, now_ms, .unprocessable_entity, name, email, null, msg_try_again);
    }
    const kept = my_time.?;

    if (nameProblem(name) orelse emailProblem(email) orelse password.newPasswordProblem(pw, confirmation)) |why|
        return again(self, arena, &v.token, now_ms, .unprocessable_entity, name, email, kept, why);
    // The captcha comes after what a mistake in the form would cost (a token is used up by one question), and before
    // anything that tells whether a name or an address is taken, and before bcrypt (3b spec, section 7.1).
    if (self.state.captcha) |checker| {
        const token = try forms.field(arena, req.body, captcha.info(checker.settings.provider).field);
        switch (checker.check(arena, token, req.client_ip)) {
            .passed => {},
            .rejected => {
                refusedPost(self, req, .captcha);
                return again(self, arena, &v.token, now_ms, .unprocessable_entity, name, email, kept, msg_captcha);
            },
            .unavailable => {
                refusedPost(self, req, .captcha_unavailable);
                return again(self, arena, &v.token, now_ms, .service_unavailable, name, email, kept, msg_captcha_unavailable);
            },
        }
    }
    // Registration tells that a name or an address is taken: it cannot do otherwise, and the limit
    // above keeps it from being a list of accounts.
    if (try self.db.nameTaken(name)) return again(self, arena, &v.token, now_ms, .unprocessable_entity, name, email, kept, msg_name_taken);
    if (try self.db.emailTaken(email)) return again(self, arena, &v.token, now_ms, .unprocessable_entity, name, email, kept, msg_email_taken);

    const hash = try password.hash(self.io, pw, self.cfg.password_hash_rounds);
    var ts_buf: [19]u8 = undefined;
    const now = clock.formatUtc(&ts_buf, @intCast(@divFloor(now_ms, 1000)));
    var code: [code_len]u8 = undefined;
    var attempts: u32 = 1;
    const registered = while (true) : (attempts += 1) {
        const key = try account_ui.randomText(self.io, account_ui.key_len);
        code = try freshCode(self);
        break self.db.register(.{
            .name = name,
            .email = email,
            .apikey = &key,
            .password = &hash,
            .confirmation_code = &code,
            .require_confirmation = self.cfg.require_email_verification,
            .require_approval = self.cfg.require_user_approval,
            .now = now,
        }) catch |err| {
            if (err != error.DuplicateName) return err;
            // A post that came in between made the name or the address: say so. Otherwise the key
            // or the code clashed, and a new one will do.
            if (try self.db.nameTaken(name)) return again(self, arena, &v.token, now_ms, .unprocessable_entity, name, email, kept, msg_name_taken);
            if (try self.db.emailTaken(email)) return again(self, arena, &v.token, now_ms, .unprocessable_entity, name, email, kept, msg_email_taken);
            if (attempts >= 3) return err;
            continue;
        };
    };
    self.state.audit.record(.{ .event = .register, .user = registered.id, .ip = req.client_ip });

    if (registered.first) return self.signIn(arena, req, now_ms, v.sid, registered.id, &hash, .register);
    if (!registered.confirmed) {
        try sendConfirmation(self, arena, mail, registered.id, name, email, &code);
        return self.redirect(arena, .see_other, "/login?msg=registered_confirm");
    }
    try notifyOwner(self, arena, mail, registered.id, name, email);
    if (!registered.enabled) return self.redirect(arena, .see_other, "/login?msg=registered_pending");
    return self.signIn(arena, req, now_ms, v.sid, registered.id, &hash, .register);
}

/// The link goes to the address that was given, and nowhere else. It carries the code: it is not logged.
fn sendConfirmation(self: anytype, arena: Allocator, mail: *outbox.Outbox, id: u64, name: []const u8, email: []const u8, code: []const u8) !void {
    const url = try std.fmt.allocPrint(arena, "{s}{s}/register/verify/{s}", .{ self.cfg.app_url, self.cfg.ui_base_path, code });
    mail.enqueue(.{
        .kind = .confirm,
        .user_id = id,
        .to = email,
        .subject = texts.subject_confirmation,
        .body = try texts.confirmation(arena, self.cfg.site_name, name, url),
    });
}

/// "New User Registration" to `OWNER_EMAIL`; the line about the requests only when an admin has to approve.
fn notifyOwner(self: anytype, arena: Allocator, mail: *outbox.Outbox, id: u64, name: []const u8, email: []const u8) !void {
    const requests_url: ?[]const u8 = if (self.cfg.require_user_approval)
        try std.fmt.allocPrint(arena, "{s}{s}/a/users/requests", .{ self.cfg.app_url, self.cfg.ui_base_path })
    else
        null;
    mail.enqueue(.{
        .kind = .new_user,
        .user_id = id,
        .to = self.cfg.owner_email,
        .subject = texts.subject_new_user,
        .body = try texts.newRegistration(arena, self.cfg.site_name, name, email, requests_url),
    });
}

fn wellFormedCode(code: []const u8) bool {
    if (code.len != code_len) return false;
    for (code) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
    return true;
}

fn noPending(self: anytype, arena: Allocator) !ui.Response {
    return .{ .status = .not_found, .body = try layout.problem(arena, self.ctx(), "Confirmation", "We couldn't find a pending registration with that confirmation code.") };
}

/// The link of the confirmation mail. The update names the code, so a second press finds nothing.
/// It signs nobody in and ends no session: a link can be sent to anyone, who would then be working
/// in the sender's account without noticing.
fn verify(self: anytype, arena: Allocator, ip: []const u8, now_ms: i64, mail: *outbox.Outbox, code: []const u8) !ui.Response {
    if (!wellFormedCode(code)) return self.notFound(arena);
    const user = (try self.db.findUserByCode(arena, code)) orelse return noPending(self, arena);
    var ts_buf: [19]u8 = undefined;
    const now = clock.formatUtc(&ts_buf, @intCast(@divFloor(now_ms, 1000)));
    if (!try self.db.confirmUser(user.id, code, now)) return noPending(self, arena);
    self.state.audit.record(.{ .event = .register_confirmed, .user = user.id, .ip = ip });
    try notifyOwner(self, arena, mail, user.id, user.name, user.email);
    // What to say next (2d spec, section 7). The row is read again: an admin may have banned or
    // approved the account since the code was looked up.
    const now_user = (try self.db.findUserById(arena, user.id)) orelse return self.redirect(arena, .see_other, "/login");
    if (now_user.banned) return self.redirect(arena, .see_other, "/login");
    if (self.cfg.require_user_approval and !now_user.enabled) return self.redirect(arena, .see_other, "/login?msg=confirmed_pending");
    return .{ .body = try layout.problem(arena, self.ctx(), "Confirmation", "Your email has been confirmed. Please sign in.") };
}

// ---- tests ------------------------------------------------------------------------------------

const testing = std.testing;
const Fx = fixture.Fx;
const Mailbox = fixture.Mailbox;
const has = fixture.has;
const t0 = fixture.t0;
/// A form is posted this long after it was made (the minimum is five seconds).
const waited = t0 + 6_000;

/// The value of the hidden field `field` of a page.
fn hiddenValue(page: []const u8, field: []const u8) []const u8 {
    var buf: [64]u8 = undefined;
    const marker = std.fmt.bufPrint(&buf, "name=\"{s}\" value=\"", .{field}) catch unreachable;
    const start = std.mem.indexOf(u8, page, marker).? + marker.len;
    return page[start..][0..std.mem.indexOfScalar(u8, page[start..], '"').?];
}

const Form = struct { cookie: []const u8, csrf: []const u8, my_time: []const u8 };

fn openForm(fx: *Fx, now_ms: i64) !Form {
    const path = try std.fmt.allocPrint(fx.arena(), "{s}/register", .{fx.cfg.ui_base_path});
    const r = try fx.get(path, null, now_ms);
    try testing.expectEqual(http.Status.ok, r.status);
    return .{ .cookie = fixture.cookiePair(r.set_login_cookie.?), .csrf = fixture.tokenIn(r.body), .my_time = hiddenValue(r.body, "my_time") };
}

/// What a form post carries, as a form encodes it.
const Fields = struct {
    name: []const u8 = "alice",
    email: []const u8 = "alice%40example.com",
    pw: []const u8 = "long+enough+pw",
    confirmation: []const u8 = "long+enough+pw",
    honey: []const u8 = "",
    /// What the provider's script put in the form (null: nothing).
    token: ?[]const u8 = null,
};

fn sendWith(fx: *Fx, form: Form, my_time: []const u8, f: Fields, ip: []const u8, now_ms: i64) !ui.Response {
    const path = try std.fmt.allocPrint(fx.arena(), "{s}/register", .{fx.cfg.ui_base_path});
    const plain = try std.fmt.allocPrint(
        fx.arena(),
        "csrf={s}&my_time={s}&name={s}&email={s}&password={s}&password_confirmation={s}&my_name={s}",
        .{ form.csrf, my_time, f.name, f.email, f.pw, f.confirmation, f.honey },
    );
    const body = if (f.token) |t|
        try std.fmt.allocPrint(fx.arena(), "{s}&{s}={s}", .{ plain, captcha.info(fx.state.captcha.?.settings.provider).field, t })
    else
        plain;
    return fx.call(.{ .method = .POST, .path = path, .host = fixture.host, .cookie = form.cookie, .body = body, .client_ip = ip }, now_ms);
}

fn send(fx: *Fx, form: Form, f: Fields, ip: []const u8, now_ms: i64) !ui.Response {
    return sendWith(fx, form, form.my_time, f, ip, now_ms);
}

/// The 32 characters after `/register/verify/` in a confirmation mail.
fn codeOf(body: []const u8) []const u8 {
    const marker = "/register/verify/";
    const start = std.mem.indexOf(u8, body, marker).? + marker.len;
    var end = start;
    while (end < body.len and std.ascii.isAlphanumeric(body[end])) end += 1;
    return body[start..end];
}

test "register pages are 404 until mail is on" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    try testing.expectEqual(http.Status.not_found, (try fx.get("/z/register", null, t0)).status);
    try testing.expectEqual(http.Status.not_found, (try fx.post("/z/register", "name=a", null, t0)).status);
    try testing.expectEqual(http.Status.not_found, (try fx.get("/z/register/verify/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", null, t0)).status);
}

test "the register paths belong to the UI, with and without a prefix" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try testing.expect(ui.matches(&fx.cfg, "/register"));
    try testing.expect(ui.matches(&fx.cfg, "/register/verify/abc"));
    try testing.expect(!ui.matches(&fx.cfg, "/registered.png"));
    fx.cfg.ui_base_path = "/z";
    try testing.expect(ui.matches(&fx.cfg, "/z/register"));
}

test "the form: a signed time, a hidden honeypot, posts below the prefix; a signed-in visitor goes to the account page" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const r = try fx.get("/z/register", null, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(has(r.body, "<h1>Register</h1>"));
    try testing.expect(has(r.body, "<form method=\"post\" action=\"/z/register\">"));
    for ([_][]const u8{ "name=\"name\"", "type=\"email\" name=\"email\"", "name=\"password\"", "name=\"password_confirmation\"", "name=\"my_time\"" }) |needle| try testing.expect(has(r.body, needle));
    // the honeypot: a class (the CSP forbids a style attribute), out of the tab order, not filled in by browsers
    try testing.expect(has(r.body, "<div class=\"hp\" aria-hidden=\"true\">"));
    try testing.expect(has(r.body, "name=\"my_name\" tabindex=\"-1\" autocomplete=\"off\""));
    try testing.expect(!has(r.body, "style="));
    try testing.expect(r.set_login_cookie != null);
    const token = hiddenValue(r.body, "my_time");
    try testing.expectEqual(csrf.TimeVerdict.too_early, csrf.checkTime(&fx.state.login_key, token, @divFloor(t0, 1000)));
    try testing.expectEqual(csrf.TimeVerdict.ok, csrf.checkTime(&fx.state.login_key, token, @divFloor(waited, 1000)));
    const me = try fx.signIn(t0);
    const in = try fx.get("/z/register", me, t0);
    try testing.expectEqual(http.Status.see_other, in.status);
    try testing.expectEqualStrings("/z/", in.location.?);
    const put = try fx.call(.{ .method = .PUT, .path = "/z/register", .host = fixture.host, .client_ip = "203.0.113.5" }, t0);
    try testing.expectEqual(http.Status.method_not_allowed, put.status);
    try testing.expectEqualStrings("GET, HEAD, POST", put.allow.?);
}

const good_reply: captcha.Reply = .{ .http = .{ .status = 200, .body = "{\"success\":true}" } };
const refused_reply: captcha.Reply = .{ .http = .{ .status = 200, .body = "{\"success\":false,\"error-codes\":[\"invalid-input-response\"]}" } };
const msg_captcha_text = "A valid captcha is required.";
const msg_unavailable_text = "The captcha could not be checked. Please try again in a moment.";

test "captcha on: the form has the widget and the provider's script, and its CSP lets the provider in; the login page keeps the usual one" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .provider = .turnstile };
    fc.install(&fx);

    const r = try fx.get("/z/register", null, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(has(r.body, "<div class=\"cf-turnstile\" data-sitekey=\"SITEKEY\"></div>"));
    try testing.expect(has(r.body, "<script src=\"https://challenges.cloudflare.com/turnstile/v0/api.js\" async defer></script>"));
    try testing.expect(has(r.body, "<noscript><p>Please turn on JavaScript to solve the captcha.</p></noscript>"));
    try testing.expect(!has(r.body, "style=") and !has(r.body, "SECRETKEY"));
    // inside the form, before the button
    try testing.expect(std.mem.indexOf(u8, r.body, "cf-turnstile").? < std.mem.indexOf(u8, r.body, "<button type=\"submit\">Register</button>").?);
    try testing.expectEqualStrings(ui.cspFor(.turnstile), fixture.cspOf(r));
    // the other pages are as they were
    const login = try fx.get("/z/login", null, t0);
    try testing.expectEqualStrings(ui.csp, fixture.cspOf(login));
    try testing.expect(!has(login.body, "data-sitekey"));
}

test "captcha on: no token, an empty one or a refused one: 422 with the fixed text, nothing made, the form is back with its widget and its time" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .provider = .hcaptcha, .reply = refused_reply };
    fc.install(&fx);
    const form = try openForm(&fx, t0);
    const cases = [_]?[]const u8{ null, "", "bad" };
    for (cases, 0..) |token, n| {
        const ip = try std.fmt.allocPrint(fx.arena(), "198.51.100.{d}", .{n + 1});
        const r = try send(&fx, form, .{ .token = token }, ip, waited);
        try testing.expectEqual(http.Status.unprocessable_entity, r.status);
        try testing.expect(has(r.body, msg_captcha_text));
        try testing.expect(has(r.body, "data-sitekey=\"SITEKEY\"") and has(r.body, "class=\"h-captcha\""));
        try testing.expect(has(r.body, form.my_time));
        try testing.expect(has(r.body, "value=\"alice\""));
        try testing.expect(!has(r.body, "invalid-input-response") and !has(r.body, "SECRETKEY"));
        try testing.expectEqualStrings(ui.cspFor(.hcaptcha), fixture.cspOf(r));
        try testing.expect(r.set_cookie == null);
    }
    // the provider was asked about the one token that was there
    try testing.expectEqual(@as(usize, 1), fc.calls);
    try testing.expectEqual(@as(usize, 1), fx.db.logins.items.len);
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "captcha on: a provider that cannot be asked is a 503 and nothing is made; the same form goes through once it can" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .reply = .{ .failed = "Timeout was reached" } };
    fc.install(&fx);
    const form = try openForm(&fx, t0);
    const down = try send(&fx, form, .{ .token = "good" }, "198.51.100.1", waited);
    try testing.expectEqual(http.Status.service_unavailable, down.status);
    try testing.expect(has(down.body, msg_unavailable_text));
    try testing.expect(has(down.body, form.my_time) and has(down.body, "data-sitekey=\"SITEKEY\""));
    try testing.expect(!has(down.body, "Timeout") and !has(down.body, "SECRETKEY"));
    fc.reply = .{ .http = .{ .status = 500, .body = "oops" } };
    try testing.expectEqual(http.Status.service_unavailable, (try send(&fx, form, .{ .token = "good" }, "198.51.100.2", waited)).status);
    try testing.expectEqual(@as(usize, 1), fx.db.logins.items.len);
    try testing.expectEqual(@as(usize, 0), try box.sent());
    // it can now: the form that was refused is the one that goes through
    fc.reply = good_reply;
    const up = try send(&fx, form, .{ .token = "good" }, "198.51.100.3", waited);
    try testing.expectEqual(http.Status.see_other, up.status);
    try testing.expectEqualStrings("/z/login?msg=registered_confirm", up.location.?);
    try testing.expectEqual(@as(usize, 2), fx.db.logins.items.len);
}

test "captcha on: a good token goes through; the provider is asked once, with the secret, the token and the address" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{};
    fc.install(&fx);
    const form = try openForm(&fx, t0);
    const r = try send(&fx, form, .{ .token = "GOODTOKEN" }, "203.0.113.5", waited);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/z/login?msg=registered_confirm", r.location.?);
    try testing.expectEqual(@as(usize, 1), fc.calls);
    try testing.expectEqualStrings("secret=SECRETKEY&response=GOODTOKEN&remoteip=203.0.113.5", fc.last_body);
    try testing.expectEqual(@as(usize, 2), fx.db.logins.items.len);
    // the longest token the checker takes fits a form the server reads (forms.max_body)
    try testing.expect(captcha.max_token_len + 1024 < forms.max_body);
    const long: [captcha.max_token_len]u8 = @splat('a');
    const again_form = try openForm(&fx, t0);
    const long_post = try send(&fx, again_form, .{ .name = "bob", .email = "bob%40example.com", .token = &long }, "203.0.113.6", waited);
    try testing.expectEqual(http.Status.see_other, long_post.status);
}

test "captcha on: the traps and the checks of the form come first, and a taken name is not told before the captcha" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{};
    fc.install(&fx);
    const form = try openForm(&fx, t0);
    // the honeypot, a form that is too new, a forged time, a mistake in the form: the provider is not asked
    _ = try sendWith(&fx, form, form.my_time, .{ .honey = "bot", .token = "good" }, "198.51.100.1", waited);
    _ = try sendWith(&fx, form, form.my_time, .{ .token = "good" }, "198.51.100.2", t0 + 2_000);
    _ = try sendWith(&fx, form, "forged", .{ .token = "good" }, "198.51.100.3", waited);
    const mistake = try send(&fx, form, .{ .name = "a+b", .token = "good" }, "198.51.100.4", waited);
    try testing.expect(has(mistake.body, "The name may only contain letters and numbers."));
    try testing.expectEqual(@as(usize, 0), fc.calls);
    // a source over its limit: not asked either
    for (0..5) |_| _ = try sendWith(&fx, form, form.my_time, .{ .honey = "bot", .token = "good" }, "198.51.100.50", waited);
    const limited = try send(&fx, form, .{ .token = "good" }, "198.51.100.50", waited);
    try testing.expectEqual(http.Status.too_many_requests, limited.status);
    try testing.expectEqual(@as(usize, 0), fc.calls);
    // a name that is taken, with a refused token: what is said is the captcha
    fc.reply = refused_reply;
    const refused = try send(&fx, form, .{ .name = "me", .token = "bad" }, "198.51.100.5", waited);
    try testing.expectEqual(http.Status.unprocessable_entity, refused.status);
    try testing.expect(has(refused.body, msg_captcha_text) and !has(refused.body, "already been taken"));
    try testing.expectEqual(@as(usize, 1), fc.calls);
    // with a good token, the name is told
    fc.reply = good_reply;
    const taken = try send(&fx, form, .{ .name = "me", .token = "good" }, "198.51.100.6", waited);
    try testing.expect(has(taken.body, "The name has already been taken."));
    try testing.expectEqual(@as(usize, 2), fc.calls);
    try testing.expectEqual(@as(usize, 1), fx.db.logins.items.len);
}

test "captcha on, mail off: the page is still not there" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var fc: fixture.FakeCaptcha = .{};
    fc.install(&fx);
    try testing.expectEqual(http.Status.not_found, (try fx.get("/z/register", null, t0)).status);
    try testing.expectEqual(http.Status.not_found, (try fx.post("/z/register", "name=a", null, t0)).status);
}

test "captcha off: no widget, the usual policy" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const r = try fx.get("/z/register", null, t0);
    try testing.expect(!has(r.body, "data-sitekey") and !has(r.body, "noscript"));
    try testing.expectEqualStrings(ui.csp, fixture.cspOf(r));
    const form = try openForm(&fx, t0);
    const posted = try send(&fx, form, .{}, "203.0.113.5", waited);
    try testing.expectEqual(http.Status.see_other, posted.status);
}

test "the first account is an admin and signs in at once; no mail" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.db.logins.clearRetainingCapacity();
    const form = try openForm(&fx, t0);
    const r = try send(&fx, form, .{}, "203.0.113.5", waited);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/z/", r.location.?);
    const row = fx.db.logins.items[0];
    try testing.expect(row.admin and row.enabled and row.confirmed);
    try testing.expectEqualStrings("alice", row.name);
    try testing.expectEqualStrings("alice@example.com", row.email);
    try testing.expectEqual(@as(usize, 64), row.apikey.len);
    try testing.expectEqual(@as(usize, 0), try box.sent());
    // the session is real
    const cookie = fixture.cookiePair(r.set_cookie.?);
    try testing.expectEqual(http.Status.ok, (try fx.get("/z/", cookie, waited + 1000)).status);
}

test "confirmation and approval wanted: a mail to the applicant, no session, the account waits" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.cfg.owner_email = "owner@example.com";
    const form = try openForm(&fx, t0);
    const r = try send(&fx, form, .{}, "203.0.113.5", waited);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/z/login?msg=registered_confirm", r.location.?);
    try testing.expect(r.set_cookie == null);
    const row = fx.db.logins.items[1];
    try testing.expect(!row.admin and !row.enabled and !row.confirmed);
    try testing.expectEqual(@as(usize, 32), row.confirmation_code.len);
    try testing.expect(std.mem.startsWith(u8, row.password, "$2"));
    try testing.expect(password.verify(row.password, "long enough pw"));
    try testing.expectEqual(@as(usize, 1), try box.sent());
    const m = box.mail(0);
    try testing.expectEqual(.confirm, m.kind);
    try testing.expectEqualStrings("alice@example.com", m.to);
    try testing.expectEqualStrings("Account Confirmation", m.subject);
    try testing.expect(has(m.body, "Hi alice,"));
    try testing.expect(has(m.body, "https://app.example.com/z/register/verify/"));
    try testing.expectEqualStrings(row.confirmation_code, codeOf(m.body));
}

test "approval alone: the owner is told, there is no session; nothing wanted: the owner is told and the account signs in" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.cfg.owner_email = "owner@example.com";
    fx.cfg.require_email_verification = false;
    const form = try openForm(&fx, t0);

    const pending = try send(&fx, form, .{ .name = "bob", .email = "bob%40example.com" }, "203.0.113.5", waited);
    try testing.expectEqualStrings("/z/login?msg=registered_pending", pending.location.?);
    try testing.expect(pending.set_cookie == null);
    try testing.expect(fx.db.logins.items[1].confirmed and !fx.db.logins.items[1].enabled);
    try testing.expectEqual(@as(usize, 1), try box.sent());
    try testing.expectEqual(.new_user, box.mail(0).kind);
    try testing.expectEqualStrings("owner@example.com", box.mail(0).to);
    try testing.expectEqualStrings("New User Registration", box.mail(0).subject);
    try testing.expect(has(box.mail(0).body, "bob (bob@example.com) has just registered at uPste."));
    try testing.expect(has(box.mail(0).body, "Check pending requests at https://app.example.com/z/a/users/requests"));

    fx.cfg.require_user_approval = false;
    _ = try fx.takeAudit();
    const open = try send(&fx, form, .{ .name = "carol", .email = "carol%40example.com" }, "203.0.113.5", waited);
    try testing.expectEqualStrings("/z/", open.location.?);
    const carol = fx.db.logins.items[2].id;
    const trail = try std.fmt.allocPrint(fx.arena(), "level=info scope=audit event=register user={d} ip=203.0.113.5\nlevel=info scope=audit event=login via=register user={d} ip=203.0.113.5\n", .{ carol, carol });
    try testing.expectEqualStrings(trail, try fx.takeAudit());
    try testing.expect(open.set_cookie != null);
    try testing.expect(fx.db.logins.items[2].confirmed and fx.db.logins.items[2].enabled);
    try testing.expectEqual(@as(usize, 2), try box.sent());
    try testing.expect(has(box.mail(1).body, "carol (carol@example.com) has just registered at uPste."));
    try testing.expect(!has(box.mail(1).body, "Check pending requests"));
}

test "a refused form: 422, name and address kept, passwords never shown, nothing made" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    const long_name: [256]u8 = @splat('a');
    const cases = [_]struct { f: Fields, text: []const u8 }{
        .{ .f = .{ .name = "" }, .text = "The name field is required." },
        .{ .f = .{ .name = "a+b" }, .text = "The name may only contain letters and numbers." },
        .{ .f = .{ .name = "a_b" }, .text = "The name may only contain letters and numbers." },
        .{ .f = .{ .name = "%E5%90%8D%E5%89%8D" }, .text = "The name may only contain letters and numbers." },
        .{ .f = .{ .name = &long_name }, .text = "The name may not be greater than 255 characters." },
        .{ .f = .{ .email = "" }, .text = "The email field is required." },
        .{ .f = .{ .email = "alice" }, .text = "The email must be a valid email address." },
        .{ .f = .{ .email = "a%40example.com%0D%0ABcc:%20x%40example.com" }, .text = "The email must be a valid email address." },
        .{ .f = .{ .pw = "short", .confirmation = "short" }, .text = "The password must be at least 8 characters." },
        .{ .f = .{ .confirmation = "another+one+x" }, .text = "The password confirmation does not match." },
        .{ .f = .{ .name = "me" }, .text = "The name has already been taken." },
        .{ .f = .{ .email = "me%40example.com" }, .text = "The email has already been taken." },
    };
    for (cases, 0..) |c, n| {
        const ip = try std.fmt.allocPrint(fx.arena(), "198.51.100.{d}", .{n + 1});
        const r = try send(&fx, form, c.f, ip, waited);
        try testing.expectEqual(http.Status.unprocessable_entity, r.status);
        try testing.expect(has(r.body, c.text));
        try testing.expect(!has(r.body, "long+enough") and !has(r.body, "long enough") and !has(r.body, "short"));
        try testing.expect(r.set_cookie == null);
    }
    // the name and the address come back
    const kept = try send(&fx, form, .{ .name = "bob", .email = "bob%40example.com", .pw = "x", .confirmation = "x" }, "198.51.100.200", waited);
    try testing.expect(has(kept.body, "name=\"name\"") and has(kept.body, "value=\"bob\""));
    try testing.expect(has(kept.body, "value=\"bob@example.com\""));
    // a form that could be sent again at once: its time is the one it came with
    try testing.expect(has(kept.body, form.my_time));
    try testing.expectEqual(@as(usize, 1), fx.db.logins.items.len);
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "the honeypot, a form that is too new, forged or stale: 422 without a reason, nothing made" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    const stale = t0 + (24 * 60 * 60 + 10) * 1000;
    const cases = [_]struct { f: Fields, my_time: []const u8, at: i64 }{
        .{ .f = .{ .honey = "bot" }, .my_time = form.my_time, .at = waited },
        .{ .f = .{}, .my_time = form.my_time, .at = t0 + 2_000 }, // two seconds
        .{ .f = .{}, .my_time = "forged", .at = waited },
        .{ .f = .{}, .my_time = "", .at = waited },
        .{ .f = .{}, .my_time = form.my_time, .at = stale },
    };
    for (cases, 0..) |c, n| {
        const ip = try std.fmt.allocPrint(fx.arena(), "198.51.100.{d}", .{n + 1});
        const r = try sendWith(&fx, form, c.my_time, c.f, ip, c.at);
        try testing.expectEqual(http.Status.unprocessable_entity, r.status);
        try testing.expect(has(r.body, "Something went wrong. Please try again."));
        try testing.expect(!has(r.body, "honeypot") and !has(r.body, "seconds"));
        // a form of the server's own, made now, is on the page again
        try testing.expect(has(r.body, "name=\"my_time\" value=\""));
    }
    try testing.expectEqual(@as(usize, 1), fx.db.logins.items.len);
    try testing.expectEqual(@as(usize, 0), try box.sent());
    // the form with the same time, at the right age, goes through
    const ok = try send(&fx, form, .{}, "198.51.100.99", waited);
    try testing.expectEqual(http.Status.see_other, ok.status);
}

test "the login form's token is no my_time: it is forged" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    const r = try sendWith(&fx, form, form.csrf, .{}, "203.0.113.5", waited);
    try testing.expectEqual(http.Status.unprocessable_entity, r.status);
    try testing.expectEqual(@as(usize, 1), fx.db.logins.items.len);
}

test "five posts a minute from one source, then 429 with Retry-After; another source is not held" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    for (0..5) |_| {
        // every kind of post counts, a refused one too: the limit comes before the bcrypt cost
        const r = try send(&fx, form, .{ .honey = "x" }, "203.0.113.5", waited);
        try testing.expectEqual(http.Status.unprocessable_entity, r.status);
    }
    const limited = try send(&fx, form, .{}, "203.0.113.5", waited);
    try testing.expectEqual(http.Status.too_many_requests, limited.status);
    try testing.expect(limited.retry_after != null);
    try testing.expect(has(limited.body, "Too many attempts. Please try again in "));
    try testing.expectEqual(@as(usize, 1), fx.db.logins.items.len);
    const other = try send(&fx, form, .{}, "203.0.113.77", waited);
    try testing.expectEqual(http.Status.see_other, other.status);
    // and a minute later the first source may post again
    const later = try send(&fx, form, .{ .name = "bob", .email = "bob%40example.com" }, "203.0.113.5", waited + 61_000);
    try testing.expectEqual(http.Status.see_other, later.status);
}

test "a post without the token or from another origin is refused before anything is read" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    const path = "/z/register";
    const no_token = try fx.call(.{ .method = .POST, .path = path, .host = fixture.host, .cookie = form.cookie, .body = "name=alice", .client_ip = "203.0.113.5" }, waited);
    try testing.expectEqual(http.Status.forbidden, no_token.status);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=csrf ip=203.0.113.5\n", try fx.takeAudit());
    const body = try std.fmt.allocPrint(fx.arena(), "csrf={s}&my_time={s}&name=alice", .{ form.csrf, form.my_time });
    const foreign = try fx.call(.{ .method = .POST, .path = path, .host = fixture.host, .origin = "https://evil.example", .cookie = form.cookie, .body = body, .client_ip = "203.0.113.5" }, waited);
    try testing.expectEqual(http.Status.forbidden, foreign.status);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=origin ip=203.0.113.5\n", try fx.takeAudit());
    try testing.expectEqual(@as(usize, 1), fx.db.logins.items.len);
}

test "a name or address made by a post that came in between is told as taken; a key that clashes is made again" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    fx.db.lose_race_once = true;
    const lost = try send(&fx, form, .{}, "203.0.113.5", waited);
    try testing.expectEqual(http.Status.unprocessable_entity, lost.status);
    try testing.expect(has(lost.body, "The name has already been taken."));
    try testing.expectEqual(@as(usize, 0), try box.sent());

    fx.db.duplicate_api_keys = 2;
    const retried = try send(&fx, form, .{ .name = "bob", .email = "bob%40example.com" }, "203.0.113.6", waited);
    try testing.expectEqual(http.Status.see_other, retried.status);
    try testing.expectEqualStrings("bob", fx.db.logins.items[fx.db.logins.items.len - 1].name);

    // three clashes in a row are an error, not a loop
    fx.db.duplicate_api_keys = 3;
    try testing.expectError(error.DuplicateName, send(&fx, form, .{ .name = "dave", .email = "dave%40example.com" }, "203.0.113.7", waited));
}

test "a database error is an error, not a page that says the account was made" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    fx.db.fail_register_once = error.QueryFailed;
    try testing.expectError(error.QueryFailed, send(&fx, form, .{}, "203.0.113.5", waited));
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

/// An account that registered and waits for its address to be confirmed.
fn addWaiting(fx: *Fx, id: u64, name: []const u8, code: []const u8, enabled: bool, banned: bool) !void {
    const email = try std.fmt.allocPrint(fx.arena(), "{s}@example.com", .{name});
    try fx.db.addLogin(.{ .id = id, .name = name, .email = email, .apikey = name, .password = &fx.hash, .enabled = enabled, .banned = banned, .confirmed = false, .confirmation_code = code });
}

const code_a = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";

fn verifyPath(fx: *Fx, code: []const u8) ![]const u8 {
    return std.fmt.allocPrint(fx.arena(), "{s}/register/verify/{s}", .{ fx.cfg.ui_base_path, code });
}

test "verify: 404 unless confirmation is required; HEAD and POST do not confirm" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    try addWaiting(&fx, 20, "waiting", code_a, true, false);
    fx.cfg.require_email_verification = false;
    try testing.expectEqual(http.Status.not_found, (try fx.get(try verifyPath(&fx, code_a), null, t0)).status);
    try testing.expect(!fx.db.logins.items[1].confirmed);
    fx.cfg.require_email_verification = true;
    const head = try fx.call(.{ .method = .HEAD, .path = try verifyPath(&fx, code_a), .host = fixture.host, .client_ip = "203.0.113.5" }, t0);
    try testing.expectEqual(http.Status.method_not_allowed, head.status);
    try testing.expectEqualStrings("GET", head.allow.?);
    try testing.expectEqual(http.Status.method_not_allowed, (try fx.post(try verifyPath(&fx, code_a), "", null, t0)).status);
    try testing.expect(!fx.db.logins.items[1].confirmed);
}

test "verify: a code that is not 32 letters and digits, or unknown, is 404" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    try addWaiting(&fx, 20, "waiting", code_a, true, false);
    for ([_][]const u8{ "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA%2F", "", "%00AAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }) |code| {
        const r = try fx.get(try verifyPath(&fx, code), null, t0);
        try testing.expectEqual(http.Status.not_found, r.status);
    }
    const unknown = try fx.get(try verifyPath(&fx, "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"), null, t0);
    try testing.expectEqual(http.Status.not_found, unknown.status);
    try testing.expect(has(unknown.body, "find a pending registration with that confirmation code."));
    // a code that differs in case is another code
    try testing.expectEqual(http.Status.not_found, (try fx.get(try verifyPath(&fx, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), null, t0)).status);
    try testing.expect(!fx.db.logins.items[1].confirmed);
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "verify: the account is confirmed, the code is spent, the owner is told, and the link signs nobody in" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.cfg.owner_email = "owner@example.com";
    fx.cfg.require_user_approval = false;
    try addWaiting(&fx, 20, "waiting", code_a, true, false);
    const r = try fx.get(try verifyPath(&fx, code_a), null, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(has(r.body, "Your email has been confirmed. Please sign in."));
    try testing.expect(has(r.body, "href=\"/z/login\""));
    try testing.expect(r.set_cookie == null); // whoever opens a link does not become that account
    try testing.expect(fx.db.logins.items[1].confirmed);
    try testing.expectEqualStrings("", fx.db.logins.items[1].confirmation_code);
    try testing.expectEqual(@as(usize, 1), try box.sent());
    try testing.expectEqualStrings("owner@example.com", box.mail(0).to);
    try testing.expectEqualStrings("New User Registration", box.mail(0).subject);
    try testing.expect(has(box.mail(0).body, "waiting (waiting@example.com) has just registered at uPste."));
    try testing.expect(!has(box.mail(0).body, "Check pending requests"));
    // the second press
    const again_ = try fx.get(try verifyPath(&fx, code_a), null, t0 + 2000);
    try testing.expectEqual(http.Status.not_found, again_.status);
    try testing.expectEqual(@as(usize, 1), try box.sent());
}

test "verify: two presses at once: the one that loses finds nothing, makes no session and tells nobody" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.cfg.require_user_approval = false;
    try addWaiting(&fx, 20, "waiting", code_a, true, false);
    // the other press confirms between this one's lookup and its update
    fx.db.lose_confirm_once = true;
    const r = try fx.get(try verifyPath(&fx, code_a), null, t0);
    try testing.expectEqual(http.Status.not_found, r.status);
    try testing.expect(r.set_cookie == null);
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "verify: an account that waits for approval gets no session, and the owner is sent to the requests" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.cfg.owner_email = "owner@example.com";
    try addWaiting(&fx, 20, "waiting", code_a, false, false);
    const r = try fx.get(try verifyPath(&fx, code_a), null, t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/z/login?msg=confirmed_pending", r.location.?);
    try testing.expect(r.set_cookie == null);
    try testing.expect(fx.db.logins.items[1].confirmed and !fx.db.logins.items[1].enabled);
    try testing.expectEqual(@as(usize, 1), try box.sent());
    try testing.expect(has(box.mail(0).body, "Check pending requests at https://app.example.com/z/a/users/requests"));
    const login = try fx.getQuery("/z/login", "msg=confirmed_pending", null, t0);
    try testing.expect(has(login.body, "Your email has been confirmed. Your account has not been approved yet."));
}

test "verify: a banned account is confirmed but gets no session" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.cfg.require_user_approval = false;
    try addWaiting(&fx, 20, "waiting", code_a, true, true);
    const r = try fx.get(try verifyPath(&fx, code_a), null, t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/z/login", r.location.?);
    try testing.expect(r.set_cookie == null);
    try testing.expect(fx.db.logins.items[1].confirmed);
}

test "verify: an account banned while its link is being followed gets no session" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.cfg.require_user_approval = false;
    try addWaiting(&fx, 20, "waiting", code_a, true, false);
    fx.db.ban_after_confirm_once = true; // between reading the account and signing it in
    const r = try fx.get(try verifyPath(&fx, code_a), null, t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/z/login", r.location.?);
    try testing.expect(r.set_cookie == null);
}

test "verify: someone signed in who follows another person's link stays who they were" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.cfg.require_user_approval = false;
    try addWaiting(&fx, 20, "waiting", code_a, true, false);
    const me = try fx.signIn(t0);
    const r = try fx.get(try verifyPath(&fx, code_a), me, t0 + 1000);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(r.set_cookie == null);
    try testing.expect(fx.db.logins.items[1].confirmed);
    try testing.expectEqual(http.Status.ok, (try fx.get("/z/", me, t0 + 2000)).status);
}

test "verify: a code that PHP made works the same" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.cfg.require_user_approval = false;
    try addWaiting(&fx, 20, "waiting", "x9Yz0123456789abcdefghijklmnopQR", true, false);
    const r = try fx.get("/register/verify/x9Yz0123456789abcdefghijklmnopQR", null, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(fx.db.logins.items[1].confirmed);
}

test "the whole way: register, follow the link from the mail, the account waits for approval" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    _ = try send(&fx, form, .{}, "203.0.113.5", waited);
    try testing.expectEqual(@as(usize, 1), try box.sent());
    const code = codeOf(box.mail(0).body);
    const r = try fx.get(try verifyPath(&fx, code), null, waited + 1000);
    try testing.expectEqualStrings("/z/login?msg=confirmed_pending", r.location.?);
    try testing.expectEqual(@as(usize, 2), try box.sent());
    try testing.expectEqual(.new_user, box.mail(1).kind);
}

test "registrations and refused posts are recorded" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    _ = try send(&fx, form, .{ .honey = "bot" }, "203.0.113.5", waited);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=honeypot ip=203.0.113.5\n", try fx.takeAudit());
    _ = try send(&fx, form, .{}, "203.0.113.5", t0 + 2_000);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=form_too_early ip=203.0.113.5\n", try fx.takeAudit());
    // A mistake in the form is not recorded.
    _ = try send(&fx, form, .{ .name = "me" }, "203.0.113.5", waited);
    try testing.expectEqualStrings("", try fx.takeAudit());

    _ = try send(&fx, form, .{}, "203.0.113.5", waited);
    const id = fx.db.logins.items[1].id;
    const made = try std.fmt.allocPrint(fx.arena(), "level=info scope=audit event=register user={d} ip=203.0.113.5\n", .{id});
    try testing.expectEqualStrings(made, try fx.takeAudit());
    _ = try box.sent();
    const link = try std.fmt.allocPrint(fx.arena(), "/z/register/verify/{s}", .{codeOf(box.mail(0).body)});
    _ = try fx.get(link, null, waited);
    const confirmed = try std.fmt.allocPrint(fx.arena(), "level=info scope=audit event=register_confirmed user={d} ip=203.0.113.5\n", .{id});
    try testing.expectEqualStrings(confirmed, try fx.takeAudit());

    // Four posts so far: the sixth of the minute is over the limit.
    _ = try send(&fx, form, .{ .honey = "bot" }, "203.0.113.5", waited);
    _ = try fx.takeAudit();
    _ = try send(&fx, form, .{}, "203.0.113.5", waited);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=rate_limited ip=203.0.113.5\n", try fx.takeAudit());
}

test "a refused time says whether the form was too new, too old or not this server's" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    const stale = t0 + (24 * 60 * 60 + 10) * 1000;
    const cases = [_]struct { my_time: []const u8, at: i64, reason: []const u8 }{
        .{ .my_time = form.my_time, .at = t0 + 2_000, .reason = "form_too_early" },
        .{ .my_time = form.my_time, .at = t0 - 100_000, .reason = "form_too_early" }, // the clock went back
        .{ .my_time = form.my_time, .at = stale, .reason = "form_expired" },
        .{ .my_time = "forged", .at = waited, .reason = "form" },
        .{ .my_time = "", .at = waited, .reason = "form" },
    };
    for (cases, 0..) |c, n| {
        const ip = try std.fmt.allocPrint(fx.arena(), "198.51.100.{d}", .{n + 1});
        _ = try sendWith(&fx, form, c.my_time, .{}, ip, c.at);
        const want = try std.fmt.allocPrint(fx.arena(), "level=warn scope=audit event=register_refused reason={s} ip={s}\n", .{ c.reason, ip });
        try testing.expectEqualStrings(want, try fx.takeAudit());
    }
}

test "a post the captcha stops is recorded" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .reply = refused_reply };
    fc.install(&fx);
    const form = try openForm(&fx, t0);
    _ = try send(&fx, form, .{ .token = "bad" }, "203.0.113.5", waited);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=captcha ip=203.0.113.5\n", try fx.takeAudit());
    fc.reply = .{ .failed = "timeout" };
    _ = try send(&fx, form, .{ .token = "good" }, "203.0.113.5", waited);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=captcha_unavailable ip=203.0.113.5\n", try fx.takeAudit());
}

test "the first account: the registration, then the sign-in it starts" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.db.logins.clearRetainingCapacity();
    const form = try openForm(&fx, t0);
    _ = try send(&fx, form, .{}, "203.0.113.5", waited);
    const id = fx.db.logins.items[0].id;
    const want = try std.fmt.allocPrint(fx.arena(), "level=info scope=audit event=register user={d} ip=203.0.113.5\nlevel=info scope=audit event=login via=register user={d} ip=203.0.113.5\n", .{ id, id });
    try testing.expectEqualStrings(want, try fx.takeAudit());
}
