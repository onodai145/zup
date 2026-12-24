//! The captcha of the registration and of the password reset request (3b spec). Pure: the HTTPS call
//! is made by captcha/verify_curl.zig behind `Verify`, so this file and its tests need no libcurl.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Html = @import("web/html.zig").Html;

const log = std.log.scoped(.captcha);

pub const Provider = enum { recaptcha, turnstile, hcaptcha };

/// What the CSP of the two pages gets in addition (spec section 5.2). Each value is empty or starts with a space.
pub const Csp = struct { script: []const u8 = "", frame: []const u8 = "", connect: []const u8 = "", style: []const u8 = "" };

/// What differs between the providers (spec section 4). The rest of the code only reads this table.
pub const Info = struct {
    script: []const u8,
    div_class: []const u8,
    /// The form field the provider's script adds to the form: the token.
    field: []const u8,
    verify_url: []const u8,
    /// hCaptcha asks for `sitekey` in the verification, so that a token of one site key is not taken for another's.
    sends_site_key: bool,
    csp: Csp,
};

pub fn info(p: Provider) Info {
    return switch (p) {
        .recaptcha => .{
            .script = "https://www.google.com/recaptcha/api.js",
            .div_class = "g-recaptcha",
            .field = "g-recaptcha-response",
            .verify_url = "https://www.google.com/recaptcha/api/siteverify",
            .sends_site_key = false,
            .csp = .{
                .script = " https://www.google.com/recaptcha/ https://www.gstatic.com/recaptcha/",
                .frame = " https://www.google.com/recaptcha/ https://recaptcha.google.com/recaptcha/",
                .connect = " https://www.google.com/recaptcha/",
            },
        },
        .turnstile => .{
            .script = "https://challenges.cloudflare.com/turnstile/v0/api.js",
            .div_class = "cf-turnstile",
            .field = "cf-turnstile-response",
            .verify_url = "https://challenges.cloudflare.com/turnstile/v0/siteverify",
            .sends_site_key = false,
            .csp = .{ .script = " https://challenges.cloudflare.com", .frame = " https://challenges.cloudflare.com" },
        },
        .hcaptcha => .{
            .script = "https://js.hcaptcha.com/1/api.js",
            .div_class = "h-captcha",
            .field = "h-captcha-response",
            .verify_url = "https://api.hcaptcha.com/siteverify",
            .sends_site_key = true,
            .csp = .{
                .script = " https://hcaptcha.com https://*.hcaptcha.com",
                .frame = " https://hcaptcha.com https://*.hcaptcha.com",
                .connect = " https://hcaptcha.com https://*.hcaptcha.com",
                .style = " https://hcaptcha.com https://*.hcaptcha.com",
            },
        },
    };
}

/// The settings of a captcha that is on.
pub const Settings = struct {
    provider: Provider,
    /// The public key; it is on the page.
    site_key: []const u8,
    /// The secret key; it goes into the verification and nowhere else (not into a log, not onto a page).
    secret_key: []const u8,
    verify_url: []const u8,
};

/// The values of the variables, empty ones already taken for unset (config.zig's `setValue`).
pub const Raw = struct {
    provider: ?[]const u8 = null,
    site_key: ?[]const u8 = null,
    secret_key: ?[]const u8 = null,
    verify_url: ?[]const u8 = null,
    /// uPste's `RECAPTCHA_PUBLIC_KEY` and `RECAPTCHA_PRIVATE_KEY`.
    legacy_public: ?[]const u8 = null,
    legacy_private: ?[]const u8 = null,
};

pub const ParseError = error{ MissingSetting, InvalidSetting, OutOfMemory };

/// `CAPTCHA_SITE_KEY` or `CAPTCHA_SECRET_KEY` set while `CAPTCHA_PROVIDER` says nothing: the captcha stays off,
/// and whoever wrote the keys most likely thinks it is on.
pub fn keysWithoutProvider(raw: Raw) bool {
    return raw.provider == null and (raw.site_key != null or raw.secret_key != null);
}

const max_key_len = 200;
const max_url_len = 500;

fn validKey(k: []const u8) bool {
    if (k.len == 0 or k.len > max_key_len) return false;
    for (k) |ch| if (ch < 0x21 or ch > 0x7e) return false;
    return true;
}

/// An `https://` URL, or an `http://` one (for the tests of this program: main.zig warns about it); no blanks or control characters.
fn validUrl(u: []const u8) bool {
    if (u.len > max_url_len) return false;
    const rest = if (std.mem.startsWith(u8, u, "https://")) u["https://".len..] else if (std.mem.startsWith(u8, u, "http://")) u["http://".len..] else return false;
    if (rest.len == 0) return false;
    for (u) |ch| if (ch < 0x21 or ch > 0x7e) return false;
    return true;
}

pub fn plainHttp(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "http://");
}

/// Spec section 3. Null: the captcha is off.
pub fn parse(arena: Allocator, raw: Raw) ParseError!?Settings {
    const provider: Provider, const site_raw: ?[]const u8, const secret_raw: ?[]const u8 = blk: {
        if (raw.provider) |v| {
            if (std.ascii.eqlIgnoreCase(v, "none")) return null;
            const p = std.meta.stringToEnum(Provider, std.ascii.allocLowerString(arena, v) catch return error.OutOfMemory) orelse return error.InvalidSetting;
            break :blk .{ p, raw.site_key, raw.secret_key };
        }
        // uPste's names count only when both are set, and only while CAPTCHA_PROVIDER says nothing.
        const both = raw.legacy_public != null and raw.legacy_private != null;
        if (!both) {
            if (keysWithoutProvider(raw)) log.warn("captcha: CAPTCHA_SITE_KEY or CAPTCHA_SECRET_KEY is set but CAPTCHA_PROVIDER is not: the captcha is OFF", .{});
            return null;
        }
        const pub_key = raw.legacy_public.?;
        const priv_key = raw.legacy_private.?;
        break :blk .{ .recaptcha, pub_key, priv_key };
    };
    const site = site_raw orelse return error.MissingSetting;
    const secret = secret_raw orelse return error.MissingSetting;
    if (!validKey(site) or !validKey(secret)) return error.InvalidSetting;
    const url = raw.verify_url orelse info(provider).verify_url;
    if (!validUrl(url)) return error.InvalidSetting;
    return .{
        .provider = provider,
        .site_key = try arena.dupe(u8, site),
        .secret_key = try arena.dupe(u8, secret),
        .verify_url = try arena.dupe(u8, url),
    };
}

/// What a page needs to draw the widget: the secret key is not part of it.
pub const Widget = struct { provider: Provider, site_key: []const u8 };

/// The widget and the provider's script (spec section 5.1): no inline script, no `style` attribute (the CSP forbids both).
/// Without JavaScript there is no widget, and so no token: the `noscript` says why.
pub fn widgetHtml(h: *Html, w: Widget) Allocator.Error!void {
    const i = info(w.provider);
    try h.raw("<div class=\"");
    try h.raw(i.div_class);
    try h.raw("\"");
    try h.attr("data-sitekey", w.site_key);
    try h.raw("></div>\n<script");
    try h.attr("src", i.script);
    try h.raw(" async defer></script>\n<noscript><p>Please turn on JavaScript to solve the captcha.</p></noscript>\n");
}

pub const Verdict = enum {
    /// The provider says the token is good.
    passed,
    /// No token, or the provider says it is not good: 422.
    rejected,
    /// The provider could not be asked, or its answer was not one: 503.
    unavailable,
};

/// What the call to the provider came back with.
pub const Reply = union(enum) {
    http: struct { status: u16, body: []const u8 },
    /// It did not come back: a short reason for the log (libcurl's own wording; never the request).
    failed: []const u8,
};

/// The call itself (a POST of `body` to `url`, form encoded), behind a pointer so that the tests need no network.
pub const Verify = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, arena: Allocator, url: []const u8, body: []const u8) Reply,
};

/// A token longer than this is not asked about (Turnstile's own limit is 2048).
pub const max_token_len = 4096;

fn appendEncoded(arena: Allocator, list: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_' or ch == '~') {
            try list.append(arena, ch);
        } else {
            var tmp: [3]u8 = undefined;
            try list.appendSlice(arena, std.fmt.bufPrint(&tmp, "%{X:0>2}", .{ch}) catch unreachable);
        }
    }
}

/// `secret`, `response`, `remoteip` (when there is a client address) and, for hCaptcha, `sitekey` (spec section 6.1).
pub fn requestBody(arena: Allocator, s: Settings, token: []const u8, client_ip: []const u8) Allocator.Error![]const u8 {
    var l: std.ArrayList(u8) = .empty;
    try l.appendSlice(arena, "secret=");
    try appendEncoded(arena, &l, s.secret_key);
    try l.appendSlice(arena, "&response=");
    try appendEncoded(arena, &l, token);
    if (client_ip.len > 0) {
        try l.appendSlice(arena, "&remoteip=");
        try appendEncoded(arena, &l, client_ip);
    }
    if (info(s.provider).sends_site_key) {
        try l.appendSlice(arena, "&sitekey=");
        try appendEncoded(arena, &l, s.site_key);
    }
    return l.items;
}

fn plainCode(code: []const u8) bool {
    if (code.len == 0 or code.len > 40) return false;
    for (code) |ch| if (!(std.ascii.isLower(ch) or ch == '-')) return false;
    return true;
}

/// Up to three of the provider's `error-codes`, for the log. Only `[a-z-]` and at most 40 characters of each
/// get through: what a provider (or whoever answers in its name) sends must not forge a line of the log.
fn errorCodes(arena: Allocator, obj: std.json.ObjectMap) []const u8 {
    const v = obj.get("error-codes") orelse return "";
    if (v != .array) return "";
    var l: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (v.array.items) |item| {
        if (n == 3) break;
        if (item != .string or !plainCode(item.string)) continue;
        if (n > 0) l.append(arena, ',') catch return "";
        l.appendSlice(arena, item.string) catch return "";
        n += 1;
    }
    return l.items;
}

/// Spec section 6.2: only `"success": true` passes. `client_ip` is for the log.
pub fn verdictOf(arena: Allocator, reply: Reply, client_ip: []const u8) Verdict {
    switch (reply) {
        .failed => |why| {
            log.warn("captcha: the provider could not be asked ({s}), for {f}", .{ why, std.zig.fmtString(client_ip) });
            return .unavailable;
        },
        .http => |h| {
            if (h.status != 200) {
                log.warn("captcha: the provider answered with status {d}, for {f}", .{ h.status, std.zig.fmtString(client_ip) });
                return .unavailable;
            }
            const doc = std.json.parseFromSliceLeaky(std.json.Value, arena, h.body, .{}) catch {
                log.warn("captcha: the answer of the provider is not JSON, for {f}", .{std.zig.fmtString(client_ip)});
                return .unavailable;
            };
            if (doc != .object) {
                log.warn("captcha: the answer of the provider is not an object, for {f}", .{std.zig.fmtString(client_ip)});
                return .unavailable;
            }
            const success = doc.object.get("success") orelse {
                log.warn("captcha: the answer of the provider has no success, for {f}", .{std.zig.fmtString(client_ip)});
                return .unavailable;
            };
            if (success != .bool) {
                log.warn("captcha: the success of the provider is not a boolean, for {f}", .{std.zig.fmtString(client_ip)});
                return .unavailable;
            }
            if (success.bool) return .passed;
            log.warn("captcha: a token was refused for {f}: {s}", .{ std.zig.fmtString(client_ip), errorCodes(arena, doc.object) });
            return .rejected;
        },
    }
}

/// The captcha that is on: its settings and the way to ask the provider.
pub const Checker = struct {
    settings: Settings,
    verify: Verify,

    pub fn widget(self: *const Checker) Widget {
        return .{ .provider = self.settings.provider, .site_key = self.settings.site_key };
    }

    /// `token`: what the form carried in the provider's field (null: nothing). A missing, empty or overlong token is
    /// refused without asking the provider.
    pub fn check(self: *const Checker, arena: Allocator, token: ?[]const u8, client_ip: []const u8) Verdict {
        const t = token orelse "";
        if (t.len == 0 or t.len > max_token_len) {
            log.warn("captcha: a post without a usable token from {f}", .{std.zig.fmtString(client_ip)});
            return .rejected;
        }
        const body = requestBody(arena, self.settings, t, client_ip) catch return .unavailable;
        const reply = self.verify.run(self.verify.ctx, arena, self.settings.verify_url, body);
        return verdictOf(arena, reply, client_ip);
    }
};

const testing = std.testing;

test "parse: off by default, the three providers, case does not matter" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    try testing.expect((try parse(a.allocator(), .{})) == null);
    try testing.expect((try parse(a.allocator(), .{ .provider = "none", .site_key = "s", .secret_key = "k" })) == null);
    inline for (.{ .{ "recaptcha", Provider.recaptcha }, .{ "TURNSTILE", Provider.turnstile }, .{ "HCaptcha", Provider.hcaptcha } }) |c| {
        const s = (try parse(a.allocator(), .{ .provider = c[0], .site_key = "site", .secret_key = "secret" })).?;
        try testing.expectEqual(c[1], s.provider);
        try testing.expectEqualStrings("site", s.site_key);
        try testing.expectEqualStrings("secret", s.secret_key);
        try testing.expectEqualStrings(info(c[1]).verify_url, s.verify_url);
    }
}

test "parse: a provider needs both keys, and a mistake stops the start" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    try testing.expectError(error.InvalidSetting, parse(ar, .{ .provider = "captcha", .site_key = "s", .secret_key = "k" }));
    try testing.expectError(error.MissingSetting, parse(ar, .{ .provider = "turnstile", .secret_key = "k" }));
    try testing.expectError(error.MissingSetting, parse(ar, .{ .provider = "turnstile", .site_key = "s" }));
    try testing.expectError(error.InvalidSetting, parse(ar, .{ .provider = "turnstile", .site_key = "a b", .secret_key = "k" }));
    try testing.expectError(error.InvalidSetting, parse(ar, .{ .provider = "turnstile", .site_key = "s", .secret_key = "k\n" }));
    const long: [201]u8 = @splat('a');
    try testing.expectError(error.InvalidSetting, parse(ar, .{ .provider = "turnstile", .site_key = &long, .secret_key = "k" }));
}

test "parse: uPste's key names mean reCAPTCHA, only when both are set and CAPTCHA_PROVIDER says nothing" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const s = (try parse(ar, .{ .legacy_public = "pub", .legacy_private = "priv" })).?;
    try testing.expectEqual(Provider.recaptcha, s.provider);
    try testing.expectEqualStrings("pub", s.site_key);
    try testing.expectEqualStrings("priv", s.secret_key);
    try testing.expect((try parse(ar, .{ .legacy_public = "pub" })) == null);
    try testing.expect((try parse(ar, .{ .legacy_private = "priv" })) == null);
    // CAPTCHA_PROVIDER wins, and its own keys are the ones that count
    const t = (try parse(ar, .{ .provider = "hcaptcha", .site_key = "hs", .secret_key = "hk", .legacy_public = "pub", .legacy_private = "priv" })).?;
    try testing.expectEqual(Provider.hcaptcha, t.provider);
    try testing.expectEqualStrings("hs", t.site_key);
    try testing.expectError(error.MissingSetting, parse(ar, .{ .provider = "hcaptcha", .legacy_public = "pub", .legacy_private = "priv" }));
    try testing.expect((try parse(ar, .{ .provider = "none", .legacy_public = "pub", .legacy_private = "priv" })) == null);
}

test "parse: the verification URL" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const base: Raw = .{ .provider = "turnstile", .site_key = "s", .secret_key = "k" };
    var r = base;
    r.verify_url = "https://challenges.cloudflare-cn.com/turnstile/v0/siteverify";
    try testing.expectEqualStrings(r.verify_url.?, (try parse(ar, r)).?.verify_url);
    r.verify_url = "http://127.0.0.1:9/siteverify";
    try testing.expect(plainHttp((try parse(ar, r)).?.verify_url));
    for ([_][]const u8{ "ftp://x/y", "https://", "https://a b", "//x", "x", "https://x/\r\n" }) |bad| {
        r.verify_url = bad;
        try testing.expectError(error.InvalidSetting, parse(ar, r));
    }
}

test "the table: the three providers differ in the places the spec says" {
    for (std.enums.values(Provider)) |p| {
        const i = info(p);
        try testing.expect(std.mem.startsWith(u8, i.script, "https://"));
        try testing.expect(std.mem.startsWith(u8, i.verify_url, "https://"));
        try testing.expect(i.csp.script.len > 0 and i.csp.frame.len > 0);
        for ([_][]const u8{ i.csp.script, i.csp.frame, i.csp.connect, i.csp.style }) |part| try testing.expect(part.len == 0 or part[0] == ' ');
    }
    try testing.expectEqualStrings("g-recaptcha-response", info(.recaptcha).field);
    try testing.expectEqualStrings("cf-turnstile-response", info(.turnstile).field);
    try testing.expectEqualStrings("h-captcha-response", info(.hcaptcha).field);
    try testing.expect(info(.hcaptcha).sends_site_key and !info(.recaptcha).sends_site_key and !info(.turnstile).sends_site_key);
    try testing.expect(info(.hcaptcha).csp.style.len > 0 and info(.recaptcha).csp.style.len == 0 and info(.turnstile).csp.style.len == 0);
}

test "widgetHtml: the class, the escaped site key, the provider's script, nothing inline" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var h = Html.init(a.allocator());
    try widgetHtml(&h, .{ .provider = .turnstile, .site_key = "k\"><script>" });
    const out = h.finish();
    try testing.expect(std.mem.indexOf(u8, out, "<div class=\"cf-turnstile\" data-sitekey=\"k&quot;&gt;&lt;script&gt;\"></div>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<script src=\"https://challenges.cloudflare.com/turnstile/v0/api.js\" async defer></script>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<noscript><p>Please turn on JavaScript to solve the captcha.</p></noscript>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "style=") == null);
}

test "requestBody: encoded, remoteip when known, sitekey only for hCaptcha" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const t: Settings = .{ .provider = .turnstile, .site_key = "site", .secret_key = "se&cret", .verify_url = "https://x/" };
    try testing.expectEqualStrings("secret=se%26cret&response=a%20b%2Bc&remoteip=203.0.113.5", try requestBody(ar, t, "a b+c", "203.0.113.5"));
    try testing.expectEqualStrings("secret=se%26cret&response=tok", try requestBody(ar, t, "tok", ""));
    var hc = t;
    hc.provider = .hcaptcha;
    try testing.expectEqualStrings("secret=se%26cret&response=tok&remoteip=2001%3Adb8%3A%3A1&sitekey=site", try requestBody(ar, hc, "tok", "2001:db8::1"));
}

const Fake = struct {
    reply: Reply,
    calls: usize = 0,
    seen_url: []const u8 = "",
    seen_body: []const u8 = "",
    fn run(ctx: *anyopaque, arena: Allocator, url: []const u8, body: []const u8) Reply {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.seen_url = arena.dupe(u8, url) catch "";
        self.seen_body = arena.dupe(u8, body) catch "";
        return self.reply;
    }
    fn checker(self: *Fake) Checker {
        return .{
            .settings = .{ .provider = .recaptcha, .site_key = "site", .secret_key = "secret", .verify_url = "https://verify.example.com/x" },
            .verify = .{ .ctx = self, .run = run },
        };
    }
};

fn answer(body: []const u8) Reply {
    return .{ .http = .{ .status = 200, .body = body } };
}

test "verdictOf: only success true passes" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    try testing.expectEqual(Verdict.passed, verdictOf(ar, answer("{\"success\":true,\"hostname\":\"x\"}"), "203.0.113.5"));
    try testing.expectEqual(Verdict.passed, verdictOf(ar, answer(" {\"challenge_ts\":\"t\",\"success\": true}\n"), "203.0.113.5"));
    try testing.expectEqual(Verdict.rejected, verdictOf(ar, answer("{\"success\":false,\"error-codes\":[\"invalid-input-response\"]}"), "203.0.113.5"));
    try testing.expectEqual(Verdict.rejected, verdictOf(ar, answer("{\"success\":false}"), "203.0.113.5"));
    for ([_][]const u8{ "{}", "{\"success\":\"true\"}", "{\"success\":1}", "{\"success\":null}", "[true]", "true", "", "<html>", "{\"success\":tr", "{\"success\":true" }) |body| {
        try testing.expectEqual(Verdict.unavailable, verdictOf(ar, answer(body), "203.0.113.5"));
    }
    for ([_]u16{ 201, 204, 302, 400, 403, 429, 500, 503 }) |status| {
        try testing.expectEqual(Verdict.unavailable, verdictOf(ar, .{ .http = .{ .status = status, .body = "{\"success\":true}" } }, "203.0.113.5"));
    }
    try testing.expectEqual(Verdict.unavailable, verdictOf(ar, .{ .failed = "Timeout was reached" }, "203.0.113.5"));
}

test "errorCodes: three at most, only [a-z-], forged lines dropped" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, ar, "{\"error-codes\":[\"one\",\"two-x\",\"bad\\nline\",\"UPPER\",\"three\",\"four\"]}", .{});
    try testing.expectEqualStrings("one,two-x,three", errorCodes(ar, doc.object));
    const none = try std.json.parseFromSliceLeaky(std.json.Value, ar, "{\"error-codes\":\"x\"}", .{});
    try testing.expectEqualStrings("", errorCodes(ar, none.object));
}

test "check: no usable token is refused without asking; a good one is asked about with the request of the spec" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    var fake: Fake = .{ .reply = answer("{\"success\":true}") };
    const c = fake.checker();
    try testing.expectEqual(Verdict.rejected, c.check(ar, null, "203.0.113.5"));
    try testing.expectEqual(Verdict.rejected, c.check(ar, "", "203.0.113.5"));
    const big: [max_token_len + 1]u8 = @splat('a');
    try testing.expectEqual(Verdict.rejected, c.check(ar, &big, "203.0.113.5"));
    try testing.expectEqual(@as(usize, 0), fake.calls);
    try testing.expectEqual(Verdict.passed, c.check(ar, "tok", "203.0.113.5"));
    try testing.expectEqual(@as(usize, 1), fake.calls);
    try testing.expectEqualStrings("https://verify.example.com/x", fake.seen_url);
    try testing.expectEqualStrings("secret=secret&response=tok&remoteip=203.0.113.5", fake.seen_body);
    const longest: [max_token_len]u8 = @splat('a');
    try testing.expectEqual(Verdict.passed, c.check(ar, &longest, "203.0.113.5"));
    fake.reply = .{ .failed = "Timeout was reached" };
    try testing.expectEqual(Verdict.unavailable, c.check(ar, "tok", "203.0.113.5"));
    fake.reply = answer("{\"success\":false}");
    try testing.expectEqual(Verdict.rejected, c.check(ar, "tok", "203.0.113.5"));
}

test "keys without a provider are told apart from nothing at all (the captcha would stay off without a word)" {
    try testing.expect(!keysWithoutProvider(.{}));
    try testing.expect(keysWithoutProvider(.{ .site_key = "a", .secret_key = "b" }));
    try testing.expect(keysWithoutProvider(.{ .secret_key = "b" }));
    // a provider (even "none"), or uPste's names, are a choice
    try testing.expect(!keysWithoutProvider(.{ .provider = "none", .site_key = "a", .secret_key = "b" }));
    try testing.expect(!keysWithoutProvider(.{ .provider = "turnstile", .site_key = "a", .secret_key = "b" }));
    try testing.expect(!keysWithoutProvider(.{ .legacy_public = "a", .legacy_private = "b" }));
}
