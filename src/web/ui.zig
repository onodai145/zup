//! Request handling of the web UI (2a spec, sections 5, 6, 8, 9, 10): login, logout, the account
//! page and the embedded assets. `Ui(Db).handle` depends only on a `Request` value and the
//! database (and says who asked through `account`), so it is tested without sockets; `server.zig`
//! reads the request and writes the answer.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;
const account_ui = @import("account_ui.zig");
const admin_ui = @import("admin_ui.zig");
const assets = @import("assets.zig");
const audit = @import("../audit.zig");
const captcha = @import("../captcha.zig");
const clock = @import("../clock.zig");
const Config = @import("../config.zig").Config;
const csrf = @import("csrf.zig");
const forms = @import("forms.zig");
const model = @import("../model.zig");
const outbox = @import("../mail/outbox.zig");
const pages = @import("pages.zig");
const password = @import("password.zig");
const password_ui = @import("password_ui.zig");
const register_ui = @import("register_ui.zig");
const requests_ui = @import("requests_ui.zig");
const session = @import("session.zig");
const throttle = @import("throttle.zig");
const tz = @import("tz.zig");
const thumbnails = @import("../image/thumbnails.zig");
const dusty = @import("dusty");
const uploads_ui = @import("uploads_ui.zig");

const log = std.log.scoped(.ui);

pub const cookie_name = "zup_session";
/// The name over https. Browsers take a `__Host-` cookie only from this very host (Secure,
/// `Path=/`, no `Domain`), so a sibling host of the same domain cannot plant a second one.
pub const secure_cookie_name = "__Host-" ++ cookie_name;

fn cookieName(secure: bool) []const u8 {
    return if (secure) secure_cookie_name else cookie_name;
}

/// The login form's own cookie (spec section 8): a random value the form's token is derived from.
pub const login_cookie_name = "zup_login";
pub const secure_login_cookie_name = "__Host-" ++ login_cookie_name;

fn loginCookieName(secure: bool) []const u8 {
    return if (secure) secure_login_cookie_name else login_cookie_name;
}

/// The value of the request's login cookie, when there is exactly one and it has the right shape.
fn loginCookie(req: Request) ?session.Token {
    const value = forms.cookie(req.cookie, loginCookieName(req.secure)) orelse return null;
    if (!session.isWellFormed(value)) return null;
    return value[0..session.id_len].*;
}

/// Spec section 10. `img-src data:` is for the icons Pico CSS draws with data: URIs.
/// The two pages that carry a captcha get the hosts of its provider as well (3b spec, section 5.2): `cspFor`.
fn buildCsp(comptime x: captcha.Csp) []const u8 {
    return "default-src 'none'; style-src 'self'" ++ x.style ++ "; script-src 'self'" ++ x.script ++
        "; img-src 'self' data:; connect-src 'self'" ++ x.connect ++
        (if (x.frame.len > 0) "; frame-src" ++ x.frame else "") ++
        "; form-action 'self'; base-uri 'none'; frame-ancestors 'none'";
}

pub const csp = buildCsp(.{});

/// The policy of a page that carries the widget of `provider`; of every other page (null): `csp`.
pub fn cspFor(provider: ?captcha.Provider) []const u8 {
    const p = provider orelse return csp;
    return switch (p) {
        inline else => |q| comptime buildCsp(captcha.info(q).csp),
    };
}

const cookie_attrs = "; Path=/; HttpOnly; SameSite=Lax";
const clear_cookie_plain = cookie_name ++ "=" ++ cookie_attrs ++ "; Max-Age=0";
const clear_cookie_secure = secure_cookie_name ++ "=" ++ cookie_attrs ++ "; Max-Age=0; Secure";

const msg_bad_credentials = "These credentials do not match our records.";
const msg_not_confirmed = "Your account has not been confirmed. Please check your email for a confirmation code.";
const msg_not_activated = "Your account has not been approved yet. You will be notified via email when your account status changes.";
const msg_banned = "You have been banned. Contact an admin if you believe that this is an error.";
const msg_logged_out = "You have been logged out.";
const msg_reset_sent = "If that address belongs to an account, we have sent a link to reset the password.";
const msg_reset_done = "Your password has been reset. Please sign in.";
const msg_registered_confirm = "Please check your email for a confirmation code.";
const msg_registered_pending = "Your account request has been successfully registered. You will receive a notification email at the address you gave when an admin accepts or rejects your request.";
const msg_confirmed_pending = "Your email has been confirmed. Your account has not been approved yet. You will be notified via email when your account status changes.";
/// Password checks that may wait for a slot; past them a sign-in is turned away (spec section 6).
const max_verify_queue: u32 = 32;
const msg_busy = "The server is busy. Please try again in a few seconds.";
const msg_form_expired = "The form could not be verified. Your session may have expired: go back to the login page and try again.";

/// Why an account may not sign in.
pub const Refusal = enum {
    not_confirmed,
    not_approved,
    banned,

    fn message(r: Refusal) []const u8 {
        return switch (r) {
            .not_confirmed => msg_not_confirmed,
            .not_approved => msg_not_activated,
            .banned => msg_banned,
        };
    }

    fn reason(r: Refusal) audit.Reason {
        return switch (r) {
            .not_confirmed => .not_confirmed,
            .not_approved => .not_approved,
            .banned => .banned,
        };
    }
};

const max_email_len = 255;
const max_password_len = 1024;

pub const Request = struct {
    method: http.Method,
    /// The path without the query string.
    path: []const u8,
    query: []const u8 = "",
    /// The `Host` header, port included.
    host: []const u8,
    origin: ?[]const u8 = null,
    cookie: ?[]const u8 = null,
    if_none_match: ?[]const u8 = null,
    /// The POST body, read by the caller (at most `forms.max_body` bytes).
    body: []const u8 = "",
    client_ip: []const u8,
    /// The browser reached the proxy over https (a trusted `X-Forwarded-Proto`): the cookie gets `Secure`.
    secure: bool = false,
};

pub const Response = struct {
    status: http.Status = .ok,
    body: []const u8 = "",
    content_type: []const u8 = "text/html; charset=utf-8",
    location: ?[]const u8 = null,
    set_cookie: ?[]const u8 = null,
    /// A second `Set-Cookie`: a page can drop a stale session and set the form's cookie at once.
    set_login_cookie: ?[]const u8 = null,
    etag: ?[]const u8 = null,
    cache_control: []const u8 = "no-store",
    allow: ?[]const u8 = null,
    retry_after: ?[]const u8 = null,
    /// The page carries the widget of this provider: its CSP lets the provider in (3b spec, section 5.2).
    captcha: ?captcha.Provider = null,

    /// The six fixed headers of `headers` and its six optional ones.
    pub const max_headers = 12;

    /// Every header of the answer, security headers included (spec section 10).
    pub fn headers(self: Response, buf: *[max_headers]http.Header) []const http.Header {
        var n: usize = 0;
        const fixed = [_]http.Header{
            .{ .name = "content-type", .value = self.content_type },
            .{ .name = "content-security-policy", .value = cspFor(self.captcha) },
            .{ .name = "x-content-type-options", .value = "nosniff" },
            .{ .name = "referrer-policy", .value = "same-origin" },
            .{ .name = "x-frame-options", .value = "DENY" },
            .{ .name = "cache-control", .value = self.cache_control },
        };
        for (fixed) |h| {
            buf[n] = h;
            n += 1;
        }
        const optional = [_]struct { []const u8, ?[]const u8 }{
            .{ "location", self.location },
            .{ "set-cookie", self.set_cookie },
            .{ "set-cookie", self.set_login_cookie },
            .{ "etag", self.etag },
            .{ "allow", self.allow },
            .{ "retry-after", self.retry_after },
        };
        for (optional) |o| {
            if (o[1]) |v| {
                buf[n] = .{ .name = o[0], .value = v };
                n += 1;
            }
        }
        return buf[0..n];
    }
};

/// A signed-in request on its way to a page under `/u`.
pub const Viewer = struct { user: model.LoginUser, csrf: []const u8, ip: []const u8 = "" };

/// Who may see a page. `.admin` answers 404 to everyone else.
const Access = enum { public, login, admin };

/// The methods a page takes; `.get` includes HEAD. `.own`: the handler decides.
const Methods = enum { get, post, both, own };

/// What has to be switched on for the page to exist (2d spec, section 3).
const Needs = enum { nothing, mail, requests };

/// What answers a path: `Ui.answer` has one arm per value.
const Page = enum {
    calendar,
    home,
    login,
    logout,
    asset,
    register,
    register_verify,
    password_email,
    password_reset,
    password_link,
    home_alias,
    resources,
    script,
    faq,
    preferences,
    reset_key,
    uploads,
    delete_all,
    delete_one,
    thumbnail,
    admin_home,
    admin_users,
    admin_requests,
    admin_accept,
    admin_reject,
    admin_ban,
    admin_unban,
    admin_uploads,
    admin_user_delete,
    admin_upload_delete,
};

const Row = struct {
    /// Below `UI_BASE_PATH`, as dusty's router writes it. `:id` takes digits only.
    path: []const u8,
    page: Page,
    access: Access = .login,
    methods: Methods = .get,
    needs: Needs = .nothing,
    /// The path also matches with its last part left empty: a link cut off after the last `/` is
    /// answered as a bad link is.
    empty_value: bool = false,
};

/// Every path of the UI (2a to 3b specs).
const table = [_]Row{
    .{ .path = "/", .page = .home },
    .{ .path = "/login", .page = .login, .access = .public, .methods = .both },
    .{ .path = "/logout", .page = .logout, .access = .public, .methods = .post },
    .{ .path = "/assets/*path", .page = .asset, .access = .public },
    .{ .path = "/register", .page = .register, .access = .public, .methods = .own, .needs = .mail },
    .{ .path = "/register/verify/:code", .page = .register_verify, .access = .public, .methods = .own, .needs = .mail, .empty_value = true },
    .{ .path = "/password/email", .page = .password_email, .access = .public, .methods = .own, .needs = .mail },
    .{ .path = "/password/reset", .page = .password_reset, .access = .public, .methods = .own, .needs = .mail },
    .{ .path = "/password/reset/:token", .page = .password_link, .access = .public, .methods = .own, .needs = .mail, .empty_value = true },
    .{ .path = "/u", .page = .home_alias },
    .{ .path = "/u/resources", .page = .resources },
    .{ .path = "/u/resources/scripts/bash", .page = .script },
    .{ .path = "/u/faq", .page = .faq },
    .{ .path = "/u/preferences", .page = .preferences, .methods = .both },
    .{ .path = "/u/resetkey", .page = .reset_key, .methods = .post },
    .{ .path = "/u/uploads", .page = .uploads },
    .{ .path = "/u/uploads/delete", .page = .delete_all, .methods = .both },
    .{ .path = "/u/uploads/calendar", .page = .calendar },
    .{ .path = "/u/uploads/:id/thumbnail", .page = .thumbnail },
    .{ .path = "/u/uploads/:name/delete", .page = .delete_one, .methods = .both },
    .{ .path = "/a", .page = .admin_home, .access = .admin },
    .{ .path = "/a/users", .page = .admin_users, .access = .admin },
    .{ .path = "/a/users/requests", .page = .admin_requests, .access = .admin, .needs = .requests },
    .{ .path = "/a/users/:id/accept", .page = .admin_accept, .access = .admin, .methods = .post, .needs = .requests },
    .{ .path = "/a/users/:id/reject", .page = .admin_reject, .access = .admin, .methods = .both, .needs = .requests },
    .{ .path = "/a/users/:id/ban", .page = .admin_ban, .access = .admin, .methods = .post },
    .{ .path = "/a/users/:id/unban", .page = .admin_unban, .access = .admin, .methods = .post },
    .{ .path = "/a/users/:id/uploads", .page = .admin_uploads, .access = .admin },
    .{ .path = "/a/users/:id/delete", .page = .admin_user_delete, .access = .admin, .methods = .both },
    .{ .path = "/a/users/:id/uploads/:name/delete", .page = .admin_upload_delete, .access = .admin, .methods = .both },
};

/// `{id}`: digits only.
fn accountId(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u64, s, 10) catch null;
}

/// The table in dusty's router, used to match a path and nothing else: there is no server or socket behind it.
const Routes = struct {
    router: dusty.Router(void),

    const Found = struct {
        row: Row,
        /// The `:name`, `:code`, `:token` or `*path` part, as written; "" where there is none.
        value: []const u8 = "",
        /// The `:id` part; 0 where there is none.
        id: u64 = 0,
    };

    fn none(_: *dusty.Request, _: *dusty.Response) !void {}

    fn init(gpa: Allocator) Routes {
        var router = dusty.Router(void).init(gpa);
        inline for (table) |row| router.any(row.path, none);
        return .{ .router = router };
    }

    fn deinit(self: *Routes) void {
        self.router.deinit();
    }

    /// The row of a path below the prefix, or null. The path is taken as written: dusty alone would
    /// also give `//login`, `/login/` and `/%6Cogin` to `/login`.
    fn match(self: *const Routes, arena: Allocator, rel: []const u8) Allocator.Error!?Found {
        for (table) |row| {
            if (!row.empty_value) continue;
            const stem = row.path[0 .. std.mem.lastIndexOfScalar(u8, row.path, '/').? + 1];
            if (std.mem.eql(u8, rel, stem)) return .{ .row = row };
        }
        if (std.mem.indexOf(u8, rel, "//") != null or std.mem.indexOfScalar(u8, rel, '%') != null) return null;
        if (rel.len > 1 and rel[rel.len - 1] == '/') return null;

        // `splitTarget` and `findHandler` need no parser and no transport, so neither is made. An
        // upgrade of dusty that reads one of them crashes the UI's tests, which all route through here.
        var request: dusty.Request = .{ .method = .get, .url = rel, .arena = arena, .parser = undefined, .transport = undefined };
        request.splitTarget() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const hit = (self.router.findHandler(&request) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        }) orelse return null;
        for (table) |row| {
            if (!std.mem.eql(u8, row.path, hit.info.path)) continue;
            var found: Found = .{ .row = row };
            found.value = request.params.get("name") orelse request.params.get("code") orelse
                request.params.get("token") orelse request.params.get("path") orelse "";
            if (request.params.get("id")) |id| found.id = accountId(id) orelse return null;
            return found;
        }
        return null;
    }
};

/// What a matched request is answered from.
const Call = struct {
    arena: Allocator,
    req: Request,
    now_ms: i64,
    page: Page,
    value: []const u8,
    id: u64,
    /// Set for every page that is not public.
    viewer: ?Viewer = null,
};

/// What the UI keeps in memory. Created once at startup.
pub const State = struct {
    sessions: session.Store,
    /// Failed sign-ins per (email, source).
    throttle: throttle.Limiter,
    /// Sign-in posts per source, whatever they name.
    sources: throttle.Limiter,
    /// Password reset (2d spec, section 11): posts per source, and mails per address.
    reset_requests: throttle.Limiter,
    /// The same number again for the posts of a new password.
    reset_posts: throttle.Limiter,
    reset_mails: throttle.Limiter,
    /// Registration posts per source (2d spec, section 11).
    register_posts: throttle.Limiter,
    assets: assets.Table,
    /// Verified against when the email is unknown, so that the time does not tell whether it exists.
    dummy_hash: password.Hash,
    /// How often that happened (tests watch it; nothing else reads it).
    dummy_verifies: std.atomic.Value(usize) = .init(0),
    /// One permit per password check that may run at the same time. Anyone can ask for a check,
    /// and bcrypt is costly on purpose: without a bound they would starve the file serving.
    verify_slots: Io.Semaphore,
    /// Sign-ins being checked or waiting for a slot, and how many there may be.
    verify_places: std.atomic.Value(u32) = .init(0),
    max_places: u32,
    /// Makes the login forms' tokens (spec section 8). New at every start.
    login_key: csrf.LoginKey,
    /// The system's tzdata; null when there is none (dates are then shown in UTC).
    zone_dir: ?Io.Dir,
    /// The time zones the preferences page offers.
    zones: tz.Zones,
    /// Where the pages put the mails they send; null when mail is off (`APP_URL` and `MAIL_HOST` unset).
    /// main.zig sets it once the queue is running.
    mail: ?*outbox.Outbox = null,
    /// The thumbnails (3a spec, section 4); null when they are off. main.zig sets it once the image worker has passed
    /// its check. Without it, `/u/uploads/{id}/thumbnail` sends everyone to the file itself.
    thumbs: ?*thumbnails.Service = null,
    /// The captcha of the registration and of the reset request (3b spec); null when it is off. main.zig sets it.
    captcha: ?*const captcha.Checker = null,
    /// Where the audit records go (spec 2026-12-27-zup-access-log, section 4.1). Uploads use it too.
    audit: audit.Sink = .{},
    io: Io,
    routes: Routes,

    pub fn init(gpa: Allocator, io: Io, cfg: *const Config) !State {
        var login_key: csrf.LoginKey = undefined;
        try io.randomSecure(&login_key);
        const slots = @max(2, std.Thread.getCpuCount() catch 2);
        const dummy_hash = try password.hash(io, "zup dummy password", cfg.password_hash_rounds);
        const zone_dir: ?Io.Dir = Io.Dir.openDirAbsolute(io, tz.zoneinfo_dir, .{}) catch null;
        errdefer if (zone_dir) |d| d.close(io);
        const zones = try tz.Zones.load(gpa, io, zone_dir);
        if (zones.names.len <= 1) log.warn("no time zone list in {s}: only UTC can be chosen", .{tz.zoneinfo_dir});
        return .{
            .routes = .init(gpa),
            .login_key = login_key,
            .sessions = session.Store.init(gpa, @as(i64, cfg.session_lifetime_min) * 60 * 1000),
            .throttle = throttle.Limiter.init(gpa),
            .sources = .{ .gpa = gpa, .max = cfg.login_rate_limit },
            // Those of the reset pages make room when full: a table filled with other keys must not
            // let an address (or a source) go uncounted.
            .reset_requests = .{ .gpa = gpa, .evict_oldest = true },
            .reset_posts = .{ .gpa = gpa, .evict_oldest = true },
            .reset_mails = .{ .gpa = gpa, .max = 3, .window_ms = 60 * 60 * 1000, .evict_oldest = true },
            .register_posts = .{ .gpa = gpa, .evict_oldest = true },
            .assets = assets.Table.init(),
            .dummy_hash = dummy_hash,
            .verify_slots = .{ .permits = slots },
            .max_places = @as(u32, @intCast(slots)) + max_verify_queue,
            .zone_dir = zone_dir,
            .zones = zones,
            .io = io,
        };
    }

    pub fn deinit(self: *State) void {
        self.routes.deinit();
        self.sessions.deinit();
        self.throttle.deinit();
        self.sources.deinit();
        self.reset_requests.deinit();
        self.reset_posts.deinit();
        self.reset_mails.deinit();
        self.register_posts.deinit();
        self.zones.deinit();
        if (self.zone_dir) |d| d.close(self.io);
    }

    /// Takes a place in the line for a password check; false when it is full.
    fn takePlace(self: *State) bool {
        if (self.verify_places.fetchAdd(1, .monotonic) < self.max_places) return true;
        self.leavePlace();
        return false;
    }

    fn leavePlace(self: *State) void {
        _ = self.verify_places.fetchSub(1, .monotonic);
    }

    /// Is the visitor with this `Cookie` header the signed-in owner of an upload? Used to not count
    /// the owner's own views (spec section 11). Reads only: the idle timer is not renewed and the
    /// database is not asked.
    pub fn ownerIsViewing(self: *State, io: Io, now_ms: i64, cookie_header: ?[]const u8, owner_id: u64) bool {
        // A download does not say whether it came over https, so both names are looked at. Nothing
        // depends on this beyond a view count.
        const id = forms.cookie(cookie_header, secure_cookie_name) orelse
            forms.cookie(cookie_header, cookie_name) orelse return false;
        const s = self.sessions.lookup(io, now_ms, id, false) orelse return false;
        return s.user_id == owner_id;
    }
};

/// The path below the prefix: "" for the bare prefix, "/..." otherwise; null when outside it.
fn relative(base: []const u8, path: []const u8) ?[]const u8 {
    if (base.len == 0) return path;
    if (!std.mem.startsWith(u8, path, base)) return null;
    const rest = path[base.len..];
    if (rest.len == 0 or rest[0] == '/') return rest;
    return null;
}

/// Does this path belong to the UI? With a prefix, everything under it does; without one, only
/// the UI's own paths (the rest of the root is the files).
pub fn matches(cfg: *const Config, path: []const u8) bool {
    const rel = relative(cfg.ui_base_path, path) orelse return false;
    if (cfg.ui_base_path.len > 0) return true;
    return std.mem.eql(u8, rel, "/") or std.mem.eql(u8, rel, "/login") or std.mem.eql(u8, rel, "/logout") or
        std.mem.startsWith(u8, rel, "/assets/") or std.mem.eql(u8, rel, "/u") or std.mem.startsWith(u8, rel, "/u/") or
        std.mem.eql(u8, rel, "/a") or std.mem.startsWith(u8, rel, "/a/") or std.mem.startsWith(u8, rel, "/password/") or
        std.mem.eql(u8, rel, "/register") or std.mem.startsWith(u8, rel, "/register/");
}

fn newCookie(arena: Allocator, name: []const u8, value: []const u8, secure: bool) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}={s}{s}{s}", .{ name, value, cookie_attrs, if (secure) "; Secure" else "" });
}

fn clearCookie(secure: bool) []const u8 {
    return if (secure) clear_cookie_secure else clear_cookie_plain;
}

fn etagMatches(if_none_match: []const u8, etag: []const u8) bool {
    var it = std.mem.splitScalar(u8, if_none_match, ',');
    while (it.next()) |part| {
        var v = std.mem.trim(u8, part, " \t");
        if (std.mem.eql(u8, v, "*")) return true;
        if (std.mem.startsWith(u8, v, "W/")) v = v[2..];
        if (std.mem.eql(u8, v, etag)) return true;
    }
    return false;
}

pub fn methodNotAllowed(allow: []const u8) Response {
    return .{ .status = .method_not_allowed, .body = "Method Not Allowed\n", .content_type = "text/plain; charset=utf-8", .allow = allow };
}

/// A form for someone who is not signed in (the login page, the password reset): the token that
/// goes into it, and what the browser sent.
pub const Visitor = struct {
    token: session.Token,
    /// The session cookie the browser sent, if any: it names nobody, or `Entry` would be an answer.
    sid: ?[]const u8 = null,
    /// For a page only: the headers its response has to carry.
    set_cookie: ?[]const u8 = null,
    set_login_cookie: ?[]const u8 = null,
};

/// Either the visitor goes on, or `answer` is the whole response.
pub const Entry = union(enum) { visitor: Visitor, answer: Response };

pub fn Ui(comptime Db: type) type {
    return struct {
        const Self = @This();

        cfg: *const Config,
        db: *Db,
        io: Io,
        state: *State,
        /// STORAGE_PATH: deletions remove files below it.
        root: Io.Dir,
        /// Set to the request's user as soon as one is known (spec 2026-12-27-zup-access-log,
        /// section 3.3), so the caller has it also when `handle` fails.
        account: *?u64,

        /// Errors are the database's (and out-of-memory): the caller turns them into a 503 / 500.
        pub fn handle(self: Self, arena: Allocator, req: Request, now_ms: i64) !Response {
            const rel = relative(self.cfg.ui_base_path, req.path) orelse return self.notFound(arena);
            if (rel.len == 0) return self.redirect(arena, .moved_permanently, "/");
            const found = (try self.state.routes.match(arena, rel)) orelse return self.notFound(arena);
            const row = found.row;
            const exists = switch (row.needs) {
                .nothing => true,
                // Off until `APP_URL` and `MAIL_HOST` are both set (2d spec, section 3).
                .mail => self.state.mail != null,
                .requests => self.requestsOn(),
            };
            if (!exists) return self.notFound(arena);
            const call: Call = .{ .arena = arena, .req = req, .now_ms = now_ms, .page = row.page, .value = found.value, .id = found.id };
            if (row.access != .public) return self.signedRoute(row, call);
            if (methodRefusal(row.methods, req.method)) |no| return no;
            return self.answer(call);
        }

        fn methodRefusal(methods: Methods, method: http.Method) ?Response {
            const get = method == .GET or method == .HEAD;
            const post = method == .POST;
            switch (methods) {
                .get => if (!get) return methodNotAllowed("GET, HEAD"),
                .post => if (!post) return methodNotAllowed("POST"),
                .both => if (!get and !post) return methodNotAllowed("GET, HEAD, POST"),
                .own => {},
            }
            return null;
        }

        /// The pages that need a session: every POST to one also needs the Origin and the token.
        fn signedRoute(self: Self, row: Row, call: Call) !Response {
            const arena = call.arena;
            const req = call.req;
            const admin = row.access == .admin;
            // The pages under /a answer 404 to anyone who is not an admin, whatever the method, so
            // for them the method is looked at after the session (2c spec, section 3).
            if (!admin) if (methodRefusal(row.methods, req.method)) |no| return no;
            const a = try self.authenticate(arena, req, call.now_ms);
            const user = a.user orelse return self.toLogin(arena, a, req.secure);
            return self.userRoute(row, call, user, a.session.?);
        }

        /// The rest of `signedRoute`, for the account its session named.
        fn userRoute(self: Self, row: Row, call: Call, user: model.LoginUser, s: session.Session) !Response {
            const arena = call.arena;
            const req = call.req;
            if (row.access == .admin) {
                if (!user.isPrivileged()) return self.notFound(arena);
                if (methodRefusal(row.methods, req.method)) |no| return no;
            }
            if (req.method == .POST) {
                if (!csrf.originOk(req.origin, req.host)) return self.forbidden(arena, .{}, req.secure);
                if (!csrf.tokenMatches(&s.csrf, try forms.field(arena, req.body, "csrf"))) return self.forbidden(arena, .{}, req.secure);
            }
            var signed_call = call;
            signed_call.viewer = .{ .user = user, .csrf = try arena.dupe(u8, &s.csrf), .ip = req.client_ip };
            return self.answer(signed_call);
        }

        fn answer(self: Self, c: Call) !Response {
            const arena = c.arena;
            const req = c.req;
            const now_ms = c.now_ms;
            return switch (c.page) {
                .login => if (req.method == .POST) self.loginSubmit(arena, req, now_ms) else self.loginForm(arena, req, now_ms),
                .logout => self.logout(arena, req, now_ms),
                .asset => self.asset(arena, req, c.value),
                // `.needs = .mail` on these five rows: the queue is there.
                .register => register_ui.handle(self, arena, req, now_ms, .form, self.state.mail.?),
                .register_verify => register_ui.handle(self, arena, req, now_ms, .{ .verify = c.value }, self.state.mail.?),
                .password_email => password_ui.handle(self, arena, req, now_ms, .request, self.state.mail.?),
                .password_reset => password_ui.handle(self, arena, req, now_ms, .set, self.state.mail.?),
                .password_link => password_ui.handle(self, arena, req, now_ms, .{ .link = c.value }, self.state.mail.?),
                .home => self.accountPage(arena, req, c.viewer.?),
                .home_alias => self.redirect(arena, .see_other, "/"),
                .reset_key => account_ui.resetKey(self, arena, c.viewer.?, now_ms),
                .preferences => account_ui.preferences(self, arena, req, c.viewer.?, now_ms),
                .resources => account_ui.resources(self, arena, c.viewer.?),
                .script => account_ui.script(self, arena),
                .faq => account_ui.faq(self, arena, c.viewer.?),
                .uploads => uploads_ui.list(self, arena, req, c.viewer.?),
                .calendar => uploads_ui.calendar(self, arena, req, c.viewer.?, now_ms),
                .delete_all => uploads_ui.deleteAll(self, arena, req, c.viewer.?),
                .delete_one => uploads_ui.deleteOne(self, arena, req, c.viewer.?, c.value),
                .thumbnail => uploads_ui.thumbnail(self, arena, c.viewer.?, c.id),
                .admin_home => self.redirect(arena, .see_other, if (self.requestsOn()) "/a/users/requests" else "/a/users"),
                .admin_requests => requests_ui.list(self, arena, req, c.viewer.?),
                .admin_accept => requests_ui.accept(self, arena, c.viewer.?, c.id, now_ms),
                .admin_reject => requests_ui.reject(self, arena, req, c.viewer.?, c.id),
                .admin_users => admin_ui.users(self, arena, req, c.viewer.?),
                .admin_ban => admin_ui.setBanned(self, arena, c.viewer.?, c.id, true, now_ms),
                .admin_unban => admin_ui.setBanned(self, arena, c.viewer.?, c.id, false, now_ms),
                .admin_uploads => admin_ui.uploads(self, arena, req, c.viewer.?, c.id),
                .admin_upload_delete => admin_ui.deleteUpload(self, arena, req, c.viewer.?, c.id, c.value),
                .admin_user_delete => admin_ui.deleteUser(self, arena, req, c.viewer.?, c.id, now_ms),
            };
        }

        /// The screens of the account requests exist while mail is on and approval is required.
        pub fn requestsOn(self: Self) bool {
            return self.state.mail != null and self.cfg.require_user_approval;
        }

        pub fn notFound(self: Self, arena: Allocator) !Response {
            return self.problem(arena, .not_found, "Not Found", "There is nothing here.");
        }

        /// An admin asked for what the rules do not allow (2c spec, section 4).
        pub fn refused(self: Self, arena: Allocator) !Response {
            return self.problem(arena, .forbidden, "Forbidden", "You do not have permission to do that.");
        }

        /// What the header of this user's pages shows.
        pub fn signed(self: Self, v: Viewer) !pages.Signed {
            const stats = try self.db.userUploadStats(v.user.id);
            const privileged = v.user.isPrivileged();
            return .{
                .csrf = v.csrf,
                .upload_count = stats.count,
                .upload_bytes = stats.bytes,
                .quota = if (self.cfg.user_storage_quota > 0 and !privileged) self.cfg.user_storage_quota else null,
                .admin = privileged,
                .pending = if (privileged and self.requestsOn()) try self.db.countRequests(self.cfg.require_email_verification) else null,
            };
        }

        /// The widget of the captcha for a page that carries it; null while the captcha is off (3b spec, section 5.1).
        pub fn captchaWidget(self: Self) ?captcha.Widget {
            const checker = self.state.captcha orelse return null;
            return checker.widget();
        }

        /// What the policy of such a page is made from (3b spec, section 5.2).
        pub fn captchaProvider(self: Self) ?captcha.Provider {
            const checker = self.state.captcha orelse return null;
            return checker.settings.provider;
        }

        pub fn ctx(self: Self) pages.Ctx {
            return .{ .site_name = self.cfg.site_name, .base = self.cfg.ui_base_path };
        }

        fn problem(self: Self, arena: Allocator, status: http.Status, title: []const u8, text: []const u8) !Response {
            return .{ .status = status, .body = try pages.problem(arena, self.ctx(), title, text) };
        }

        pub fn redirect(self: Self, arena: Allocator, status: http.Status, suffix: []const u8) !Response {
            return .{ .status = status, .location = try std.fmt.allocPrint(arena, "{s}{s}", .{ self.cfg.ui_base_path, suffix }) };
        }

        /// The signed-in user behind a request, checked against the database every time (a ban,
        /// an un-approval or a password change takes effect on the next request).
        const Auth = struct {
            /// The cookie value, when the request had one.
            sid: ?[]const u8 = null,
            /// The live session.
            session: ?session.Session = null,
            user: ?model.LoginUser = null,
            /// A cookie was sent that no longer names a usable session: the answer should drop it.
            stale_cookie: bool = false,
        };

        fn authenticate(self: Self, arena: Allocator, req: Request, now_ms: i64) !Auth {
            var a: Auth = .{};
            const sid = forms.cookie(req.cookie, cookieName(req.secure)) orelse return a;
            a.sid = sid;
            const s = self.state.sessions.lookup(self.io, now_ms, sid, true) orelse {
                self.reportRevoked(req, sid, now_ms);
                a.stale_cookie = true;
                return a;
            };
            const user = (try self.db.findUserById(arena, s.user_id)) orelse return self.drop(a, req, now_ms, s.user_id, .account_deleted);
            if (self.refusal(user)) |why| return self.drop(a, req, now_ms, s.user_id, why.reason());
            if (!std.mem.eql(u8, &password.fingerprint(user.password), &s.pw_fp)) return self.drop(a, req, now_ms, s.user_id, .password_hash_changed);
            self.account.* = user.id;
            a.session = s;
            a.user = user;
            return a;
        }

        /// The database no longer allows the session of this request's cookie.
        fn drop(self: Self, a: Auth, req: Request, now_ms: i64, user_id: u64, why: audit.Reason) Auth {
            const sid = a.sid.?;
            // Not there any more: another request recorded it, or the store ended it meanwhile.
            if (self.state.sessions.destroy(self.io, sid)) self.recordRevoked(req, user_id, why) else self.reportRevoked(req, sid, now_ms);
            var out = a;
            out.stale_cookie = true;
            return out;
        }

        /// Records it if this cookie is of a session that the store ended for its user (spec 4.2).
        fn reportRevoked(self: Self, req: Request, sid: []const u8, now_ms: i64) void {
            const r = self.state.sessions.takeRevoked(self.io, now_ms, sid) orelse return;
            self.recordRevoked(req, r.user_id, switch (r.why) {
                .banned => .banned,
                .account_deleted => .account_deleted,
                .password_hash_changed => .password_hash_changed,
            });
        }

        fn recordRevoked(self: Self, req: Request, user_id: u64, why: audit.Reason) void {
            self.state.audit.record(.{ .event = .session_revoked, .reason = why, .user = user_id, .ip = req.client_ip });
        }

        /// Why this account may not sign in (order as in the original: confirmation, approval, ban).
        pub fn refusal(self: Self, user: model.LoginUser) ?Refusal {
            if (self.cfg.require_email_verification and !user.confirmed) return .not_confirmed;
            if (self.cfg.require_user_approval and !user.enabled) return .not_approved;
            if (user.banned) return .banned;
            return null;
        }

        fn toLogin(self: Self, arena: Allocator, a: Auth, secure: bool) !Response {
            var r = try self.redirect(arena, .see_other, "/login");
            if (a.stale_cookie) r.set_cookie = clearCookie(secure);
            return r;
        }

        fn accountPage(self: Self, arena: Allocator, req: Request, viewer: Viewer) !Response {
            const user = viewer.user;
            return .{ .body = try pages.account(arena, self.ctx(), .{
                .signed = try self.signed(viewer),
                .user_name = user.name,
                .api_key = user.apikey,
                .max_upload_bytes = self.cfg.per_upload_limit,
                .owner_name = self.cfg.owner_name,
                .owner_email = self.cfg.owner_email,
                .api_url = try account_ui.apiUrl(arena, self.cfg.upload_url),
                .message = pages.doneMessage(try forms.field(arena, req.query, "done")),
            }) };
        }

        /// The page of a form for someone who is not signed in; a signed-in visitor goes to the
        /// account page instead.
        pub fn visitorPage(self: Self, arena: Allocator, req: Request, now_ms: i64) !Entry {
            const a = try self.authenticate(arena, req, now_ms);
            if (a.user != null) return .{ .answer = try self.redirect(arena, .see_other, "/") };

            // The form's token comes from a cookie of its own and the server keeps nothing, so
            // opening this page any number of times cannot get in anybody's way (spec section 17).
            // A cookie the browser already has is kept: the forms in its other tabs stay good.
            var set_login_cookie: ?[]const u8 = null;
            const value = loginCookie(req) orelse fresh: {
                const made = try session.randomToken(self.io);
                set_login_cookie = try newCookie(arena, loginCookieName(req.secure), &made, req.secure);
                break :fresh made;
            };
            return .{ .visitor = .{
                .token = csrf.loginToken(&self.state.login_key, &value),
                .sid = a.sid,
                .set_cookie = if (a.stale_cookie) clearCookie(req.secure) else null,
                .set_login_cookie = set_login_cookie,
            } };
        }

        /// The post of such a form: `Origin` and the token are checked before anything is read. A
        /// refusal is recorded as `event`, the one the page uses for what it turns away.
        pub fn visitorPost(self: Self, arena: Allocator, req: Request, now_ms: i64, event: audit.Event) !Entry {
            const a = try self.authenticate(arena, req, now_ms);
            if (a.user != null) return .{ .answer = try self.redirect(arena, .see_other, "/") };
            if (!csrf.originOk(req.origin, req.host)) return self.turnAway(arena, req, a, event, .origin);
            const value = loginCookie(req) orelse return self.turnAway(arena, req, a, event, .csrf);
            const token = csrf.loginToken(&self.state.login_key, &value);
            if (!csrf.tokenMatches(&token, try forms.field(arena, req.body, "csrf"))) return self.turnAway(arena, req, a, event, .csrf);
            return .{ .visitor = .{ .token = token, .sid = a.sid } };
        }

        fn turnAway(self: Self, arena: Allocator, req: Request, a: Auth, event: audit.Event, reason: audit.Reason) !Entry {
            self.state.audit.record(.{ .event = event, .reason = reason, .ip = req.client_ip });
            return .{ .answer = try self.forbidden(arena, a, req.secure) };
        }

        fn loginForm(self: Self, arena: Allocator, req: Request, now_ms: i64) !Response {
            const v = switch (try self.visitorPage(arena, req, now_ms)) {
                .answer => |r| return r,
                .visitor => |v| v,
            };
            var message: ?pages.Message = null;
            if (try forms.field(arena, req.query, "msg")) |m| {
                // A fixed list: nothing from the query string is ever printed.
                const texts = [_]struct { []const u8, []const u8 }{
                    .{ "loggedout", msg_logged_out },
                    .{ "reset_sent", msg_reset_sent },
                    .{ "reset_done", msg_reset_done },
                    .{ "registered_confirm", msg_registered_confirm },
                    .{ "registered_pending", msg_registered_pending },
                    .{ "confirmed_pending", msg_confirmed_pending },
                };
                for (texts) |t| if (std.mem.eql(u8, m, t[0])) {
                    message = .{ .is_error = false, .text = t[1] };
                };
            }
            return .{
                .body = try pages.login(arena, self.ctx(), .{ .csrf = &v.token, .message = message, .local_reset = self.state.mail != null, .local_register = self.state.mail != null }),
                .set_cookie = v.set_cookie,
                .set_login_cookie = v.set_login_cookie,
            };
        }

        fn forbidden(self: Self, arena: Allocator, a: Auth, secure: bool) !Response {
            var r = try self.problem(arena, .forbidden, "Forbidden", msg_form_expired);
            if (a.stale_cookie) r.set_cookie = clearCookie(secure);
            return r;
        }

        fn loginFailed(self: Self, req: Request, reason: audit.Reason, user: ?u64) void {
            self.state.audit.record(.{ .event = .login_failed, .reason = reason, .user = user, .ip = req.client_ip });
        }

        fn loginSubmit(self: Self, arena: Allocator, req: Request, now_ms: i64) !Response {
            const v = switch (try self.visitorPost(arena, req, now_ms, .login_failed)) {
                .answer => |r| return r,
                .visitor => |v| v,
            };
            const token = v.token;

            const email = (try forms.field(arena, req.body, "email")) orelse "";
            const pw = (try forms.field(arena, req.body, "password")) orelse "";
            // First what the source may send at all: it never reaches the database, the password
            // check or the table below (spec section 18).
            const source = throttle.sourceKey(req.client_ip);
            if (self.state.sources.tryAcquire(self.io, now_ms, source)) |seconds| {
                self.loginFailed(req, .rate_limited, null);
                return self.tooMany(arena, &token, email, seconds);
            }
            // Then a place in the line for the password check. Waiting has an end: a flood from
            // many sources is turned away instead of piling up.
            if (!self.state.takePlace()) {
                self.loginFailed(req, .busy, null);
                var r = try self.loginAgain(arena, &token, email, .service_unavailable, msg_busy);
                r.retry_after = "5";
                return r;
            }
            defer self.state.leavePlace();
            const key = throttle.keyFor(email, &source);
            // The attempt is counted here, before the password is checked: attempts still in flight
            // count against the limit too.
            if (self.state.throttle.tryAcquire(self.io, now_ms, key)) |seconds| {
                self.loginFailed(req, .address_rate_limited, null);
                return self.tooMany(arena, &token, email, seconds);
            }

            const found: ?model.LoginUser = if (email.len == 0 or email.len > max_email_len or pw.len > max_password_len)
                null
            else
                self.db.findUserByEmail(arena, email) catch |err| {
                    self.state.throttle.release(self.io, key);
                    return err;
                };
            // Without a hash to check (no such account, or a stored value that is not one) the dummy
            // is checked instead, so the time does not tell which it was.
            const usable = if (found) |u| password.isHash(u.password) else false;
            if (!usable) _ = self.state.dummy_verifies.fetchAdd(1, .monotonic);
            const stored_hash: []const u8 = if (usable) found.?.password else &self.state.dummy_hash;
            const matched = self.checkPassword(stored_hash, pw) and usable;
            if (!matched) {
                self.loginFailed(req, .bad_credentials, if (found) |u| u.id else null);
                return self.loginAgain(arena, &token, email, .unauthorized, msg_bad_credentials);
            }
            const user = found.?;
            // Only now, with the right password in hand, is the state of the account told.
            if (self.refusal(user)) |why| {
                self.state.throttle.release(self.io, key); // not a guess at the password
                self.loginFailed(req, why.reason(), user.id);
                return self.loginAgain(arena, &token, email, .forbidden, why.message());
            }

            var stored: []const u8 = user.password;
            if (password.needsRehash(user.password, self.cfg.password_hash_rounds)) rehash: {
                const fresh = password.hash(self.io, pw, self.cfg.password_hash_rounds) catch |err| {
                    log.warn("rehash failed: {s}", .{@errorName(err)});
                    break :rehash;
                };
                var ts_buf: [19]u8 = undefined;
                const ts = clock.formatUtc(&ts_buf, @intCast(@divFloor(now_ms, 1000)));
                self.db.updatePassword(user.id, &fresh, ts) catch |err| {
                    // The login itself succeeded: a failed upgrade is tried again at the next one.
                    log.warn("storing the rehashed password failed: {s}", .{@errorName(err)});
                    break :rehash;
                };
                stored = try arena.dupe(u8, &fresh);
            }

            self.state.throttle.succeed(self.io, key);
            return self.signIn(arena, req, now_ms, v.sid, user.id, stored, .password);
        }

        /// A new session for `user_id`, whose stored hash is `stored`, and the way to the account
        /// page. `old` is the id the browser held before: a new one at every sign-in (session
        /// fixation), and the old one is gone.
        pub fn signIn(self: Self, arena: Allocator, req: Request, now_ms: i64, old: ?[]const u8, user_id: u64, stored: []const u8, via: audit.Via) !Response {
            if (old) |sid| _ = self.state.sessions.destroy(self.io, sid);
            const created = try self.state.sessions.create(self.io, now_ms, user_id, password.fingerprint(stored));
            self.account.* = user_id;
            self.state.audit.record(.{ .event = .login, .via = via, .user = user_id, .ip = req.client_ip });
            var r = try self.redirect(arena, .see_other, "/");
            r.set_cookie = try newCookie(arena, cookieName(req.secure), &created.id, req.secure);
            return r;
        }

        /// `password.verify` in one of the few slots; the others wait their turn.
        fn checkPassword(self: Self, stored: []const u8, pw: []const u8) bool {
            self.state.verify_slots.waitUncancelable(self.io);
            defer self.state.verify_slots.post(self.io);
            return password.verify(stored, pw);
        }

        fn tooMany(self: Self, arena: Allocator, token: *const session.Token, email: []const u8, seconds: u32) !Response {
            var r = try self.loginAgain(arena, token, email, .too_many_requests, try std.fmt.allocPrint(arena, "Too many login attempts. Please try again in {d} seconds.", .{seconds}));
            r.retry_after = try std.fmt.allocPrint(arena, "{d}", .{seconds});
            return r;
        }

        fn loginAgain(self: Self, arena: Allocator, token: *const session.Token, email: []const u8, status: http.Status, text: []const u8) !Response {
            return .{ .status = status, .body = try pages.login(arena, self.ctx(), .{
                .csrf = token,
                .email = email,
                .message = .{ .is_error = true, .text = text },
                .local_reset = self.state.mail != null,
                .local_register = self.state.mail != null,
            }) };
        }

        fn logout(self: Self, arena: Allocator, req: Request, now_ms: i64) !Response {
            const sid = forms.cookie(req.cookie, cookieName(req.secure)) orelse return self.toLogin(arena, .{}, req.secure);
            const s = self.state.sessions.lookup(self.io, now_ms, sid, false) orelse {
                self.reportRevoked(req, sid, now_ms);
                return self.toLogin(arena, .{ .stale_cookie = true }, req.secure);
            };
            self.account.* = s.user_id;
            if (!csrf.originOk(req.origin, req.host) or !csrf.tokenMatches(&s.csrf, try forms.field(arena, req.body, "csrf"))) {
                return self.forbidden(arena, .{}, req.secure);
            }
            _ = self.state.sessions.destroy(self.io, sid);
            self.state.audit.record(.{ .event = .logout, .user = s.user_id, .ip = req.client_ip });
            var r = try self.redirect(arena, .see_other, "/login?msg=loggedout");
            r.set_cookie = clearCookie(req.secure);
            return r;
        }

        fn asset(self: Self, arena: Allocator, req: Request, name: []const u8) !Response {
            const f = self.state.assets.find(name) orelse return self.problem(arena, .not_found, "Not Found", "There is nothing here.");
            const cache = "public, max-age=3600";
            if (req.if_none_match) |inm| if (etagMatches(inm, f.etag)) {
                return .{ .status = .not_modified, .etag = f.etag, .cache_control = cache, .content_type = f.asset.content_type };
            };
            return .{ .body = f.asset.body, .content_type = f.asset.content_type, .etag = f.etag, .cache_control = cache };
        }
    };
}

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;
const fixture = @import("ui_fixture.zig");
const Fx = fixture.Fx;
const t0 = fixture.t0;
const host = fixture.host;
const cookiePair = fixture.cookiePair;
const tokenIn = fixture.tokenIn;
const wrongToken = fixture.wrongToken;
const has = fixture.has;

test "matches: with a prefix everything below it, without one only the UI's own paths" {
    var c: Config = undefined;
    c.ui_base_path = "/z";
    try testing.expect(matches(&c, "/z"));
    try testing.expect(matches(&c, "/z/"));
    try testing.expect(matches(&c, "/z/login"));
    try testing.expect(matches(&c, "/z/a/users"));
    try testing.expect(matches(&c, "/z/whatever/else"));
    try testing.expect(!matches(&c, "/zz"));
    try testing.expect(!matches(&c, "/login"));
    try testing.expect(!matches(&c, "/abc.png"));
    c.ui_base_path = "";
    try testing.expect(matches(&c, "/"));
    try testing.expect(matches(&c, "/login"));
    try testing.expect(matches(&c, "/logout"));
    try testing.expect(matches(&c, "/assets/app.css"));
    try testing.expect(matches(&c, "/u"));
    try testing.expect(matches(&c, "/u/uploads"));
    try testing.expect(matches(&c, "/u/uploads/abc.png/delete"));
    try testing.expect(matches(&c, "/password/email"));
    try testing.expect(matches(&c, "/password/reset"));
    try testing.expect(matches(&c, "/password/reset/abc"));
    // a file may be called `password`, and nothing without the slash is the UI's
    try testing.expect(!matches(&c, "/password"));
    try testing.expect(!matches(&c, "/password.png"));
    try testing.expect(!matches(&c, "/passwords/x"));
    try testing.expect(!matches(&c, "/ux"));
    try testing.expect(!matches(&c, "/u.png"));
    try testing.expect(matches(&c, "/a"));
    try testing.expect(matches(&c, "/a/users/8/ban"));
    try testing.expect(!matches(&c, "/a.png"));
    try testing.expect(!matches(&c, "/ab"));
    try testing.expect(!matches(&c, "/abc.png"));
    try testing.expect(!matches(&c, "/api/upload"));
    try testing.expect(!matches(&c, "/loginx"));
}

test "the login form sets a cookie of its own and keeps nothing; cookie flags; security headers" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const r = try fx.get("/login", null, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(has(r.body, "name=\"csrf\" value=\""));
    try testing.expect(r.set_cookie == null); // no session before sign-in
    try testing.expectEqual(@as(usize, 0), fx.state.sessions.map.count());
    const c = r.set_login_cookie.?;
    try testing.expect(std.mem.startsWith(u8, c, "zup_login="));
    try testing.expect(has(c, "; Path=/"));
    try testing.expect(has(c, "; HttpOnly"));
    try testing.expect(has(c, "; SameSite=Lax"));
    try testing.expect(!has(c, "Secure"));
    try testing.expect(!has(c, "Max-Age") and !has(c, "Expires")); // gone when the browser closes
    try testing.expectEqualStrings("no-store", r.cache_control);

    var buf: [Response.max_headers]http.Header = undefined;
    const hs = r.headers(&buf);
    var csp_seen = false;
    var nosniff = false;
    var cookie_sent = false;
    for (hs) |h| {
        if (std.mem.eql(u8, h.name, "content-security-policy")) csp_seen = std.mem.eql(u8, h.value, csp);
        if (std.mem.eql(u8, h.name, "x-content-type-options")) nosniff = std.mem.eql(u8, h.value, "nosniff");
        if (std.mem.eql(u8, h.name, "set-cookie")) cookie_sent = std.mem.eql(u8, h.value, c);
    }
    try testing.expect(csp_seen and nosniff and cookie_sent);
    try testing.expect(has(csp, "default-src 'none'") and has(csp, "script-src 'self'") and has(csp, "frame-ancestors 'none'"));

    const secure = try fx.call(.{ .method = .GET, .path = "/login", .host = host, .client_ip = "1.2.3.4", .secure = true }, t0);
    try testing.expect(has(secure.set_login_cookie.?, "; Secure"));
}

test "over https both cookies have the __Host- prefix, and planted plain ones are ignored" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const a = fx.arena_state.allocator();
    // Another host of the same domain can set "zup_session" or "zup_login" for the parent domain,
    // but no "__Host-" cookie: the browser then sends both.
    const id: [session.id_len]u8 = @splat('A');
    const planted = "zup_session=" ++ id ++ "; zup_login=" ++ id;
    const https = struct {
        fn get(cookie: ?[]const u8) Request {
            return .{ .method = .GET, .path = "/login", .host = host, .cookie = cookie, .client_ip = "1.2.3.4", .secure = true };
        }
    };

    const page = try fx.call(https.get(planted), t0);
    const set = page.set_login_cookie.?;
    try testing.expect(std.mem.startsWith(u8, set, "__Host-zup_login="));
    try testing.expect(has(set, "; Path=/;") and has(set, "; Secure") and !has(set, "Domain"));

    var post: Request = https.get(try std.fmt.allocPrint(a, "{s}; {s}", .{ planted, cookiePair(set) }));
    post.method = .POST;
    post.body = try fx.form(tokenIn(page.body), "me%40example.com", "correct+horse");
    const signed_in = try fx.call(post, t0);
    try testing.expectEqual(http.Status.see_other, signed_in.status);
    const mine = cookiePair(signed_in.set_cookie.?);
    try testing.expect(std.mem.startsWith(u8, mine, "__Host-zup_session="));

    const account: Request = .{ .method = .GET, .path = "/", .host = host, .cookie = try std.fmt.allocPrint(a, "{s}; {s}", .{ planted, mine }), .client_ip = "1.2.3.4", .secure = true };
    const acct = try fx.call(account, t0 + 1);
    try testing.expectEqual(http.Status.ok, acct.status);
    try testing.expect(fx.state.ownerIsViewing(testing.io, t0 + 1, account.cookie, 7));

    // The unprefixed name is not a session over https, even with a live id.
    var unprefixed = account;
    unprefixed.cookie = mine["__Host-".len..];
    try testing.expectEqual(http.Status.see_other, (try fx.call(unprefixed, t0 + 1)).status);

    const out = try fx.call(.{ .method = .POST, .path = "/logout", .host = host, .cookie = mine, .body = try std.fmt.allocPrint(a, "csrf={s}", .{tokenIn(acct.body)}), .client_ip = "1.2.3.4", .secure = true }, t0 + 2);
    try testing.expectEqual(http.Status.see_other, out.status);
    try testing.expect(std.mem.startsWith(u8, out.set_cookie.?, "__Host-zup_session=;"));
    try testing.expect(has(out.set_cookie.?, "; Max-Age=0") and has(out.set_cookie.?, "; Secure"));
}

test "the referrer policy lets the UI's own forms send their Origin" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const r = try fx.get("/login", null, t0);
    var buf: [Response.max_headers]http.Header = undefined;
    var policy: []const u8 = "";
    for (r.headers(&buf)) |h| {
        if (std.mem.eql(u8, h.name, "referrer-policy")) policy = h.value;
    }
    // With "no-referrer" a browser sends `Origin: null` on a same-origin form post (Fetch
    // standard), which `csrf.originOk` refuses: nobody could sign in.
    try testing.expectEqualStrings("same-origin", policy);
}

test "a second visit to the login form keeps the cookie and the token" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const first = try fx.loginPage("/login", t0);
    const again = try fx.get("/login", first.cookie, t0 + 1000);
    try testing.expect(again.set_login_cookie == null);
    try testing.expectEqualStrings(first.token, tokenIn(again.body));
}

test "opening the login form any number of times cancels nobody's form" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    var i: usize = 0;
    while (i < 5000) : (i += 1) _ = try fx.get("/login", null, t0 + 1);
    try testing.expectEqual(@as(usize, 0), fx.state.sessions.map.count());
    const r = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0 + 2);
    try testing.expectEqual(http.Status.see_other, r.status);
}

test "a form stays good while another tab visits, signs in and signs out" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const a = fx.arena_state.allocator();
    const tab_a = try fx.loginPage("/login", t0);
    const visit = try fx.get("/", tab_a.cookie, t0 + 1);
    try testing.expectEqual(http.Status.see_other, visit.status);
    try testing.expect(visit.set_cookie == null and visit.set_login_cookie == null);
    const signed = try fx.post("/login", try fx.form(tab_a.token, "me%40example.com", "correct+horse"), tab_a.cookie, t0 + 2);
    const both = try std.fmt.allocPrint(a, "{s}; {s}", .{ tab_a.cookie, cookiePair(signed.set_cookie.?) });
    const acct = try fx.get("/", both, t0 + 3);
    _ = try fx.post("/logout", try std.fmt.allocPrint(a, "csrf={s}", .{tokenIn(acct.body)}), both, t0 + 4);
    const again = try fx.post("/login", try fx.form(tab_a.token, "me%40example.com", "correct+horse"), tab_a.cookie, t0 + 5);
    try testing.expectEqual(http.Status.see_other, again.status);
}

test "a stale session cookie is dropped while the form cookie is set" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const id: [session.id_len]u8 = @splat('A');
    const r = try fx.get("/login", "zup_session=" ++ id, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    var buf: [Response.max_headers]http.Header = undefined;
    var cleared = false;
    var set = false;
    for (r.headers(&buf)) |h| {
        if (!std.mem.eql(u8, h.name, "set-cookie")) continue;
        if (std.mem.startsWith(u8, h.value, "zup_session=;") and has(h.value, "Max-Age=0")) cleared = true;
        if (std.mem.startsWith(u8, h.value, "zup_login=") and !has(h.value, "Max-Age")) set = true;
    }
    try testing.expect(cleared and set);
}

test "two first visits at once: the form whose cookie was replaced says so, and a reload works" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    // two tabs open before the browser holds a cookie: each gets one, the browser keeps the last
    const first = try fx.loginPage("/login", t0);
    const second = try fx.loginPage("/login", t0);
    const r = try fx.post("/login", try fx.form(first.token, "me%40example.com", "correct+horse"), second.cookie, t0 + 1);
    try testing.expectEqual(http.Status.forbidden, r.status);
    try testing.expect(has(r.body, "go back to the login page and try again"));
    const reloaded = try fx.get("/login", second.cookie, t0 + 2);
    const again = try fx.form(tokenIn(reloaded.body), "me%40example.com", "correct+horse");
    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", again, second.cookie, t0 + 3)).status);
}

test "HEAD on the login page stores nothing" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const r = try fx.call(.{ .method = .HEAD, .path = "/login", .host = host, .client_ip = "1.2.3.4" }, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expectEqual(@as(usize, 0), fx.state.sessions.map.count());
}

test "signing in: one session, a redirect to the account page; the form cookie is no session" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const r = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0 + 1000);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/", r.location.?);
    try testing.expectEqual(@as(usize, 1), fx.state.sessions.map.count());
    const new_cookie = cookiePair(r.set_cookie.?);
    // the form's value signs nobody in, under either name
    try testing.expectEqual(http.Status.see_other, (try fx.get("/", page.cookie, t0 + 2000)).status);
    const as_session = try std.fmt.allocPrint(fx.arena_state.allocator(), "zup_session={s}", .{page.cookie["zup_login=".len..]});
    try testing.expectEqual(http.Status.see_other, (try fx.get("/", as_session, t0 + 2000)).status);
    // the session cookie opens the account page
    const acct = try fx.get("/", new_cookie, t0 + 2000);
    try testing.expectEqual(http.Status.ok, acct.status);
    try testing.expect(has(acct.body, "Welcome to uPste, me."));
    try testing.expect(has(acct.body, "value=\"APIKEY7\""));
    try testing.expect(has(acct.body, "Logout"));
}

test "a wrong password is a 401 with the same message as an unknown email, and the email is kept" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const wrong = try fx.post("/login", try fx.form(page.token, "me%40example.com", "nope"), page.cookie, t0);
    try testing.expectEqual(http.Status.unauthorized, wrong.status);
    try testing.expect(wrong.set_cookie == null);
    try testing.expect(has(wrong.body, "These credentials do not match our records."));
    try testing.expect(has(wrong.body, "value=\"me@example.com\""));
    try testing.expectEqual(@as(usize, 0), fx.state.dummy_verifies.load(.monotonic));

    const unknown = try fx.post("/login", try fx.form(page.token, "nobody%40example.com", "whatever"), page.cookie, t0);
    try testing.expectEqual(http.Status.unauthorized, unknown.status);
    try testing.expect(has(unknown.body, "These credentials do not match our records."));
    // the time does not tell: the same bcrypt work was done against a dummy hash
    try testing.expectEqual(@as(usize, 1), fx.state.dummy_verifies.load(.monotonic));
}

test "five failures lock the key: 429 with Retry-After, even for the right password" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        const r = try fx.post("/login", try fx.form(page.token, "me%40example.com", "bad"), page.cookie, t0 + 1000);
        try testing.expectEqual(http.Status.unauthorized, r.status);
    }
    _ = try fx.takeAudit();
    const locked = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0 + 2000);
    try testing.expectEqual(http.Status.too_many_requests, locked.status);
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=address_rate_limited ip=203.0.113.5\n", try fx.takeAudit());
    try testing.expectEqualStrings("59", locked.retry_after.?);
    try testing.expect(has(locked.body, "Please try again in 59 seconds."));
    try testing.expect(locked.set_cookie == null);
    // another address is not affected, and the lock ends with the window
    const other = try fx.call(.{ .method = .POST, .path = "/login", .host = host, .cookie = page.cookie, .client_ip = "198.51.100.9", .body = try fx.form(page.token, "me%40example.com", "correct+horse") }, t0 + 2000);
    try testing.expectEqual(http.Status.see_other, other.status);
    const later = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0 + 61_000);
    try testing.expectEqual(http.Status.see_other, later.status); // the same form still works
}

test "one source may post only LOGIN_RATE_LIMIT times a window, successes included" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    fx.cfg.login_rate_limit = 3;
    fx.state.deinit();
    fx.state = try State.init(testing.allocator, testing.io, &fx.cfg);
    fx.state.audit = fx.trail.sink();
    const page = try fx.loginPage("/login", t0);
    const good = try fx.form(page.token, "me%40example.com", "correct+horse");
    const bad = try fx.form(page.token, "me%40example.com", "wrong");
    // refused before the password matters: not counted
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", "x=1", page.cookie, t0)).status);
    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", good, page.cookie, t0)).status);
    try testing.expectEqual(http.Status.unauthorized, (try fx.post("/login", bad, page.cookie, t0)).status);
    try testing.expectEqual(http.Status.unauthorized, (try fx.post("/login", bad, page.cookie, t0)).status);
    const r = try fx.post("/login", good, page.cookie, t0 + 1000);
    try testing.expectEqual(http.Status.too_many_requests, r.status);
    try testing.expectEqualStrings("59", r.retry_after.?);
    try testing.expect(has(r.body, "Too many login attempts. Please try again in 59 seconds."));
    try testing.expect(has(r.body, "value=\"me@example.com\""));
    try testing.expect(r.set_cookie == null);
    // another source is not affected, and the window ends
    const other = try fx.call(.{ .method = .POST, .path = "/login", .host = host, .cookie = page.cookie, .client_ip = "198.51.100.9", .body = good }, t0 + 1000);
    try testing.expectEqual(http.Status.see_other, other.status);
    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", good, page.cookie, t0 + 61_000)).status);
}

test "a refused source leaves nothing in the table of emails" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    fx.state.sources.max = 1;
    const page = try fx.loginPage("/login", t0);
    try testing.expectEqual(http.Status.unauthorized, (try fx.post("/login", try fx.form(page.token, "a%40example.com", "x"), page.cookie, t0)).status);
    try testing.expectEqual(http.Status.too_many_requests, (try fx.post("/login", try fx.form(page.token, "b%40example.com", "x"), page.cookie, t0)).status);
    try testing.expectEqual(@as(usize, 1), fx.state.throttle.map.count());
}

test "a sign-in post refused for its Origin or its token is recorded" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const body = try fx.form(page.token, "me%40example.com", "correct+horse");
    const foreign = try fx.call(.{ .method = .POST, .path = "/login", .host = host, .origin = "https://evil.example", .cookie = page.cookie, .body = body, .client_ip = "203.0.113.50" }, t0);
    try testing.expectEqual(http.Status.forbidden, foreign.status);
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=origin ip=203.0.113.50\n", try fx.takeAudit());
    const csrf_line = "level=warn scope=audit event=login_failed reason=csrf ip=203.0.113.5\n";
    const wrong = try fx.form(try wrongToken(fx.arena(), page.token), "me%40example.com", "correct+horse");
    // no cookie of the form, a token that is not the cookie's, no token at all
    const posts = [_]struct { []const u8, ?[]const u8 }{ .{ body, null }, .{ wrong, page.cookie }, .{ "x=1", page.cookie } };
    for (posts) |p| {
        try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", p[0], p[1], t0)).status);
        try testing.expectEqualStrings(csrf_line, try fx.takeAudit());
    }
}

/// The account page asked for with `cookie` from another source than the sign-in.
fn visitAway(fx: *Fx, cookie: []const u8, now_ms: i64) !Response {
    return fx.call(.{ .method = .GET, .path = "/", .host = host, .cookie = cookie, .client_ip = "198.51.100.7" }, now_ms);
}

fn revokedLine(comptime reason: []const u8) []const u8 {
    return "level=warn scope=audit event=session_revoked reason=" ++ reason ++ " user=7 ip=198.51.100.7\n";
}

test "a session found invalid against the database is recorded once, with why" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const other = try password.hash(testing.io, "something else", 4);
    const Change = enum { banned, not_approved, not_confirmed, password_hash, gone };
    const lines = [_][]const u8{ revokedLine("banned"), revokedLine("not_approved"), revokedLine("not_confirmed"), revokedLine("password_hash_changed"), revokedLine("account_deleted") };
    for ([_]Change{ .banned, .not_approved, .not_confirmed, .password_hash, .gone }, lines) |change, line| {
        const me = try fx.signIn(t0);
        _ = try fx.takeAudit();
        const before = fx.db.logins.items[0];
        switch (change) {
            .banned => fx.db.logins.items[0].banned = true,
            .not_approved => fx.db.logins.items[0].enabled = false,
            .not_confirmed => fx.db.logins.items[0].confirmed = false,
            .password_hash => fx.db.logins.items[0].password = &other,
            .gone => _ = fx.db.logins.orderedRemove(0), // the fixture's row owns nothing of its own
        }
        try testing.expectEqualStrings("/login", (try visitAway(&fx, me, t0)).location.?);
        try testing.expectEqualStrings(line, try fx.takeAudit());
        _ = try visitAway(&fx, me, t0);
        try testing.expectEqualStrings("", try fx.takeAudit());
        if (change == .gone) try fx.db.addLogin(before) else fx.db.logins.items[0] = before;
    }
}

test "a cookie of a session the store ended is recorded once, where it comes back" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const second = try fx.signIn(t0);
    const token = try fx.csrfOf(second, t0);
    _ = try fx.takeAudit();
    _ = fx.state.sessions.destroyAllForUser(testing.io, t0, 7, .banned);
    // a file request neither records nor uses up
    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, me, 7));
    try testing.expectEqualStrings("", try fx.takeAudit());
    const r = try visitAway(&fx, me, t0 + 1);
    try testing.expectEqualStrings("/login", r.location.?);
    try testing.expect(has(r.set_cookie.?, "Max-Age=0"));
    try testing.expect(fx.account == null);
    try testing.expectEqualStrings(revokedLine("banned"), try fx.takeAudit());
    _ = try visitAway(&fx, me, t0 + 1);
    try testing.expectEqualStrings("", try fx.takeAudit());
    // a logout with such a cookie
    const body = try std.fmt.allocPrint(fx.arena(), "csrf={s}", .{token});
    _ = try fx.call(.{ .method = .POST, .path = "/logout", .host = host, .cookie = second, .body = body, .client_ip = "198.51.100.7" }, t0 + 1);
    try testing.expectEqualStrings(revokedLine("banned"), try fx.takeAudit());
}

test "signing in again with a revoked cookie: the revocation, then the login" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const page = try fx.loginPage("/login", t0);
    _ = fx.state.sessions.destroyAllForUser(testing.io, t0, 7, .password_hash_changed);
    _ = try fx.takeAudit();
    const both = try std.fmt.allocPrint(fx.arena(), "{s}; {s}", .{ me, page.cookie });
    const r = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), both, t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("level=warn scope=audit event=session_revoked reason=password_hash_changed user=7 ip=203.0.113.5\n" ++
        "level=info scope=audit event=login via=password user=7 ip=203.0.113.5\n", try fx.takeAudit());
}

test "a change seen by a request before the store ends the sessions is recorded once" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    fx.db.logins.items[0].banned = true;
    _ = try visitAway(&fx, me, t0);
    try testing.expectEqualStrings(revokedLine("banned"), try fx.takeAudit());
    _ = fx.state.sessions.destroyAllForUser(testing.io, t0, 7, .banned);
    _ = try visitAway(&fx, me, t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
}

/// Ends #7's sessions while a request's database check is under way.
const Meanwhile = struct {
    fx: *Fx,
    fn run(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        _ = self.fx.state.sessions.destroyAllForUser(testing.io, t0, 7, .banned);
    }
};

test "the store ending the sessions during a request's database check still gives one line" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    // The database's own reason would be another one: the line has to be the store's.
    fx.db.logins.items[0].enabled = false;
    var meanwhile: Meanwhile = .{ .fx = &fx };
    fx.db.during_find_user = .{ .ctx = &meanwhile, .run = Meanwhile.run };
    _ = try visitAway(&fx, me, t0);
    try testing.expectEqualStrings(revokedLine("banned"), try fx.takeAudit());
}

test "an IPv6 source is its /64, for both limits" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const bad = try fx.form(page.token, "me%40example.com", "wrong");
    const From = struct {
        fn post(f: *Fx, body: []const u8, cookie: []const u8, ip: []const u8) !http.Status {
            return (try f.call(.{ .method = .POST, .path = "/login", .host = host, .cookie = cookie, .client_ip = ip, .body = body }, t0)).status;
        }
    };
    // five failures from five addresses of one /64: the sixth is refused
    for ([_][]const u8{ "2001:db8:1:2::1", "2001:db8:1:2::2", "2001:db8:1:2::3", "2001:db8:1:2::4", "2001:db8:1:2::5" }) |ip| {
        try testing.expectEqual(http.Status.unauthorized, try From.post(&fx, bad, page.cookie, ip));
    }
    try testing.expectEqual(http.Status.too_many_requests, try From.post(&fx, bad, page.cookie, "2001:db8:1:2:ffff::9"));
    try testing.expectEqual(http.Status.unauthorized, try From.post(&fx, bad, page.cookie, "2001:db8:1:3::1"));
    // and the /64 is one source
    fx.state.sources.max = 6;
    const other = try fx.form(page.token, "nobody%40example.com", "wrong");
    try testing.expectEqual(http.Status.too_many_requests, try From.post(&fx, other, page.cookie, "2001:db8:1:2::77"));
}

test "a right password for an account that may not sign in is told why (and a wrong one is not)" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const good = try fx.form(page.token, "me%40example.com", "correct+horse");
    const bad = try fx.form(page.token, "me%40example.com", "wrong");

    fx.db.logins.items[0].confirmed = false;
    var r = try fx.post("/login", good, page.cookie, t0);
    try testing.expectEqual(http.Status.forbidden, r.status);
    try testing.expect(has(r.body, "has not been confirmed"));
    try testing.expect(r.set_cookie == null);
    fx.db.logins.items[0].confirmed = true;

    fx.db.logins.items[0].enabled = false;
    r = try fx.post("/login", good, page.cookie, t0);
    try testing.expectEqual(http.Status.forbidden, r.status);
    try testing.expect(has(r.body, "has not been approved yet"));
    fx.db.logins.items[0].enabled = true;

    fx.db.logins.items[0].banned = true;
    r = try fx.post("/login", good, page.cookie, t0);
    try testing.expectEqual(http.Status.forbidden, r.status);
    try testing.expect(has(r.body, "You have been banned."));
    // without the password nothing is revealed about the account
    r = try fx.post("/login", bad, page.cookie, t0);
    try testing.expectEqual(http.Status.unauthorized, r.status);
    try testing.expect(has(r.body, "These credentials do not match"));
}

test "the approval and confirmation requirements follow the settings" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    fx.cfg.require_user_approval = false;
    fx.cfg.require_email_verification = false;
    fx.db.logins.items[0].confirmed = false;
    fx.db.logins.items[0].enabled = false;
    const cookie = try fx.signIn(t0);
    try testing.expectEqual(http.Status.ok, (try fx.get("/", cookie, t0 + 1)).status);
}

test "a form without the right token, cookie or origin is refused" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const a = fx.arena_state.allocator();
    const page = try fx.loginPage("/login", t0);
    const good = try fx.form(page.token, "me%40example.com", "correct+horse");
    const value = page.cookie["zup_login=".len..];

    // no cookie at all
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", good, null, t0)).status);
    // wrong, empty and missing tokens
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", try fx.form(try wrongToken(a, page.token), "me%40example.com", "correct+horse"), page.cookie, t0)).status);
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", "email=me%40example.com&password=correct+horse", page.cookie, t0)).status);
    // the token of another visitor's cookie
    const other = try fx.loginPage("/login", t0);
    try testing.expect(!std.mem.eql(u8, other.cookie, page.cookie));
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", try fx.form(other.token, "me%40example.com", "correct+horse"), page.cookie, t0)).status);
    // the cookie twice, or in a shape the server does not make: not used, and the next page replaces it
    for ([_][]const u8{
        try std.fmt.allocPrint(a, "{s}; {s}", .{ page.cookie, page.cookie }),
        try std.fmt.allocPrint(a, "zup_login={s}A", .{value}),
        try std.fmt.allocPrint(a, "zup_login={s}=", .{value[0 .. value.len - 1]}),
        "zup_login=short",
        "zup_login=",
    }) |bad| {
        try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", good, bad, t0)).status);
        try testing.expect((try fx.get("/login", bad, t0)).set_login_cookie != null);
    }
    // a foreign Origin, with everything else right
    var foreign: Request = .{ .method = .POST, .path = "/login", .host = host, .cookie = page.cookie, .body = good, .client_ip = "1.2.3.4", .origin = "https://evil.example" };
    try testing.expectEqual(http.Status.forbidden, (try fx.call(foreign, t0)).status);
    foreign.origin = "null";
    try testing.expectEqual(http.Status.forbidden, (try fx.call(foreign, t0)).status);
    // a refused form does not count against the login limiter
    try testing.expectEqual(@as(usize, 0), fx.state.throttle.map.count());
    // the same host passes (https or http: the scheme is not compared)
    foreign.origin = "https://files.example.com";
    try testing.expectEqual(http.Status.see_other, (try fx.call(foreign, t0)).status);
}

test "the login form has no expiry of its own, and ends with the process" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const good = try fx.form(page.token, "me%40example.com", "correct+horse");
    const day: i64 = 24 * 60 * 60 * 1000;
    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", good, page.cookie, t0 + 7 * day)).status);
    // a restart makes a new key: the open form is refused, a reload of the page works
    fx.state.deinit();
    fx.state = try State.init(testing.allocator, testing.io, &fx.cfg);
    fx.state.audit = fx.trail.sink();
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", good, page.cookie, t0 + 7 * day)).status);
    const reloaded = try fx.get("/login", page.cookie, t0 + 7 * day);
    const again = try fx.form(tokenIn(reloaded.body), "me%40example.com", "correct+horse");
    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", again, page.cookie, t0 + 7 * day)).status);
}

test "oversized or empty fields are a failed login, not a lookup" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const long_email = try testing.allocator.alloc(u8, 300);
    defer testing.allocator.free(long_email);
    @memset(long_email, 'a');
    var r = try fx.post("/login", try fx.form(page.token, long_email, "x"), page.cookie, t0);
    try testing.expectEqual(http.Status.unauthorized, r.status);
    r = try fx.post("/login", try fx.form(page.token, "", ""), page.cookie, t0);
    try testing.expectEqual(http.Status.unauthorized, r.status);
    const long_pw = try testing.allocator.alloc(u8, 1025);
    defer testing.allocator.free(long_pw);
    @memset(long_pw, 'p');
    r = try fx.post("/login", try fx.form(page.token, "me%40example.com", long_pw), page.cookie, t0);
    try testing.expectEqual(http.Status.unauthorized, r.status);
}

test "attempts still being checked count against the limit" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const Burst = struct {
        fx: *Fx,
        body: []const u8,
        cookie: []const u8,
        sent: usize = 0,
        checked: usize = 0,
        refused: usize = 0,

        // Each attempt, while it looks up its user, sends the next one: all are in flight at once.
        fn send(ctx: *anyopaque) void {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            if (b.sent == 9) return;
            b.sent += 1;
            const r = b.fx.post("/login", b.body, b.cookie, t0 + 1000) catch unreachable;
            if (r.status == .unauthorized) b.checked += 1;
            if (r.status == .too_many_requests) b.refused += 1;
        }
    };
    var burst: Burst = .{ .fx = &fx, .body = try fx.form(page.token, "me%40example.com", "bad"), .cookie = page.cookie };
    fx.db.during_find_login = .{ .ctx = &burst, .run = Burst.send };
    Burst.send(&burst);
    try testing.expectEqual(@as(usize, 5), burst.checked);
    try testing.expectEqual(@as(usize, 1), burst.refused);
}

test "a right password for an account that may not sign in is not counted as an attempt" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    fx.db.logins.items[0].banned = true;
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        const r = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0);
        try testing.expectEqual(http.Status.forbidden, r.status);
    }
    try testing.expectEqual(@as(usize, 0), fx.state.throttle.map.count());
}

test "an account whose stored password is not a bcrypt hash takes the dummy check as well" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    fx.db.logins.items[0].password = "x";
    const r = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0);
    try testing.expectEqual(http.Status.unauthorized, r.status);
    // answering at once would tell that the account exists
    try testing.expectEqual(@as(usize, 1), fx.state.dummy_verifies.load(.monotonic));
}

test "the dummy hash's own password signs nobody in" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const r = try fx.post("/login", try fx.form(page.token, "nobody%40example.com", "zup+dummy+password"), page.cookie, t0);
    try testing.expectEqual(http.Status.unauthorized, r.status);
}

test "a password check waits for a free slot and gives it back" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try testing.expect(fx.state.verify_slots.permits >= 2);
    const page = try fx.loginPage("/login", t0);
    const body = try fx.form(page.token, "me%40example.com", "bad");
    const Attempt = struct {
        fn run(f: *Fx, b: []const u8, cookie: []const u8, done: *std.atomic.Value(bool)) !Response {
            defer done.store(true, .release);
            return f.post("/login", b, cookie, t0);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    fx.state.verify_slots.permits = 0; // every slot is taken
    var attempt = try testing.io.concurrent(Attempt.run, .{ &fx, body, page.cookie, &done });
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    const finished_early = done.load(.acquire);
    fx.state.verify_slots.post(testing.io);
    const r = try attempt.await(testing.io);
    try testing.expect(!finished_early);
    try testing.expectEqual(http.Status.unauthorized, r.status);
    try testing.expectEqual(@as(usize, 1), fx.state.verify_slots.permits);
}

test "the line for a password check has an end: 503, and the email is not counted" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    // one place for each check that may run, and 32 to wait in
    try testing.expectEqual(@as(u32, @intCast(fx.state.verify_slots.permits)) + 32, fx.state.max_places);
    fx.state.max_places = 1;
    const page = try fx.loginPage("/login", t0);
    const Second = struct {
        fx: *Fx,
        body: []const u8,
        cookie: []const u8,
        answer: ?Response = null,

        // Runs while the first request looks up its user, so that one holds the only place.
        fn send(ctx: *anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.answer = s.fx.post("/login", s.body, s.cookie, t0) catch unreachable;
        }
    };
    var second: Second = .{ .fx = &fx, .body = try fx.form(page.token, "other%40example.com", "x"), .cookie = page.cookie };
    fx.db.during_find_login = .{ .ctx = &second, .run = Second.send };
    const first = try fx.post("/login", try fx.form(page.token, "me%40example.com", "bad"), page.cookie, t0);
    try testing.expectEqual(http.Status.unauthorized, first.status);
    const r = second.answer.?;
    try testing.expectEqual(http.Status.service_unavailable, r.status);
    try testing.expectEqualStrings("5", r.retry_after.?);
    try testing.expect(has(r.body, "The server is busy. Please try again in a few seconds."));
    try testing.expect(has(r.body, "value=\"other@example.com\""));
    try testing.expectEqual(@as(usize, 1), fx.state.throttle.map.count()); // the first one only
}

test "a place in the line is given back however the sign-in ends" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    fx.state.max_places = 1;
    const page = try fx.loginPage("/login", t0);
    const good = try fx.form(page.token, "me%40example.com", "correct+horse");
    const bad = try fx.form(page.token, "me%40example.com", "bad");

    fx.db.fail_find_login_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, fx.post("/login", good, page.cookie, t0));
    fx.db.logins.items[0].banned = true;
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", good, page.cookie, t0)).status);
    fx.db.logins.items[0].banned = false;
    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", good, page.cookie, t0)).status);
    // five wrong passwords, then the refusal by the table of emails
    for (0..5) |_| try testing.expectEqual(http.Status.unauthorized, (try fx.post("/login", bad, page.cookie, t0)).status);
    try testing.expectEqual(http.Status.too_many_requests, (try fx.post("/login", bad, page.cookie, t0)).status);
    try testing.expectEqual(@as(u32, 0), fx.state.verify_places.load(.monotonic));
}

test "a database failure while signing in is the caller's error, and nothing is recorded" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    fx.db.fail_find_login_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0));
    try testing.expectEqual(@as(usize, 0), fx.state.throttle.map.count());
}

test "an old hash is upgraded at sign-in, still verifies, and PHP's prefix is kept" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    fx.cfg.password_hash_rounds = 5;
    const cookie = try fx.signIn(t0);
    const stored = fx.db.passwordOf(7).?;
    try testing.expect(std.mem.startsWith(u8, stored, "$2y$05$"));
    try testing.expect(password.verify(stored, "correct horse"));
    // the session was made for the new hash, so it stays valid
    try testing.expectEqual(http.Status.ok, (try fx.get("/", cookie, t0 + 1)).status);
    // and there is nothing to upgrade the second time
    _ = try fx.signIn(t0 + 2);
    try testing.expectEqualStrings(stored, fx.db.passwordOf(7).?);
}

test "a failed upgrade does not stop the sign-in" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    fx.cfg.password_hash_rounds = 5;
    fx.db.fail_update_password_once = error.QueryFailed;
    const cookie = try fx.signIn(t0);
    try testing.expectEqual(http.Status.ok, (try fx.get("/", cookie, t0 + 1)).status);
    try testing.expect(std.mem.startsWith(u8, fx.db.passwordOf(7).?, "$2y$04$")); // unchanged
}

test "the account page needs a session, which ends at once for a ban, an un-approval or a new password" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const to_login = try fx.get("/", null, t0);
    try testing.expectEqual(http.Status.see_other, to_login.status);
    try testing.expectEqualStrings("/login", to_login.location.?);
    try testing.expect(to_login.set_cookie == null);

    // banned after signing in
    var cookie = try fx.signIn(t0);
    fx.db.logins.items[0].banned = true;
    var r = try fx.get("/", cookie, t0 + 1);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expect(has(r.set_cookie.?, "Max-Age=0"));
    fx.db.logins.items[0].banned = false;
    try testing.expectEqual(http.Status.see_other, (try fx.get("/", cookie, t0 + 2)).status); // the session is gone for good

    // approval taken back
    cookie = try fx.signIn(t0 + 3);
    fx.db.logins.items[0].enabled = false;
    try testing.expectEqual(http.Status.see_other, (try fx.get("/", cookie, t0 + 4)).status);
    fx.db.logins.items[0].enabled = true;

    // the password changed (for instance reset on the PHP side)
    cookie = try fx.signIn(t0 + 5);
    try fx.db.updatePassword(7, "$2y$04$aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "now");
    r = try fx.get("/", cookie, t0 + 6);
    try testing.expectEqual(http.Status.see_other, r.status);

    // the user was deleted
    try fx.db.updatePassword(7, &fx.hash, "now");
    cookie = try fx.signIn(t0 + 7);
    fx.db.logins.items[0].id = 99;
    try testing.expectEqual(http.Status.see_other, (try fx.get("/", cookie, t0 + 8)).status);
}

test "a session ends after the idle time, and the owner check does not renew it" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const cookie = try fx.signIn(t0);
    const idle_ms = @as(i64, fx.cfg.session_lifetime_min) * 60_000;
    try testing.expectEqual(http.Status.ok, (try fx.get("/", cookie, t0 + idle_ms - 1)).status); // renews
    try testing.expectEqual(http.Status.ok, (try fx.get("/", cookie, t0 + 2 * idle_ms - 2)).status);
    try testing.expect(fx.state.ownerIsViewing(testing.io, t0 + 2 * idle_ms - 3, cookie, 7));
    try testing.expectEqual(http.Status.see_other, (try fx.get("/", cookie, t0 + 3 * idle_ms)).status);
}

test "signing in while signed in goes to the account page, the login form too" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const cookie = try fx.signIn(t0);
    const r = try fx.get("/login", cookie, t0 + 1);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/", r.location.?);
    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", "x=1", cookie, t0 + 1)).status);
}

test "logout needs POST and the token; it ends the session and clears the cookie" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const cookie = try fx.signIn(t0);
    const acct = try fx.get("/", cookie, t0 + 1);
    const token = tokenIn(acct.body);

    const get = try fx.get("/logout", cookie, t0 + 2);
    try testing.expectEqual(http.Status.method_not_allowed, get.status);
    try testing.expectEqualStrings("POST", get.allow.?);

    // without the token (what a forged cross-site POST would look like): refused, session intact
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/logout", "", cookie, t0 + 3)).status);
    try testing.expectEqual(http.Status.forbidden, (try fx.post("/logout", "csrf=nope", cookie, t0 + 3)).status);
    try testing.expectEqual(http.Status.ok, (try fx.get("/", cookie, t0 + 4)).status);
    const foreign: Request = .{ .method = .POST, .path = "/logout", .host = host, .cookie = cookie, .body = try std.fmt.allocPrint(fx.arena_state.allocator(), "csrf={s}", .{token}), .client_ip = "1.2.3.4", .origin = "https://evil.example" };
    try testing.expectEqual(http.Status.forbidden, (try fx.call(foreign, t0 + 5)).status);

    const out = try fx.post("/logout", try std.fmt.allocPrint(fx.arena_state.allocator(), "csrf={s}", .{token}), cookie, t0 + 6);
    try testing.expectEqual(http.Status.see_other, out.status);
    try testing.expectEqualStrings("/login?msg=loggedout", out.location.?);
    try testing.expect(has(out.set_cookie.?, "Max-Age=0"));
    try testing.expectEqual(http.Status.see_other, (try fx.get("/", cookie, t0 + 7)).status);
    // without a session it only goes to the login page
    try testing.expectEqual(http.Status.see_other, (try fx.post("/logout", "", null, t0 + 8)).status);
}

test "the logged-out notice comes from a fixed list; nothing from the query is printed" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var r = try fx.call(.{ .method = .GET, .path = "/login", .query = "msg=loggedout", .host = host, .client_ip = "1.2.3.4" }, t0);
    try testing.expect(has(r.body, "You have been logged out."));
    r = try fx.call(.{ .method = .GET, .path = "/login", .query = "msg=%3Cscript%3Ealert(1)%3C%2Fscript%3E", .host = host, .client_ip = "1.2.3.4" }, t0);
    try testing.expect(!has(r.body, "alert(1)"));
    try testing.expect(!has(r.body, "logged out"));
}

test "with a prefix: the bare prefix redirects, links carry it, other paths are not the UI" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    const bare = try fx.get("/z", null, t0);
    try testing.expectEqual(http.Status.moved_permanently, bare.status);
    try testing.expectEqualStrings("/z/", bare.location.?);
    const page = try fx.loginPage("/z/login", t0);
    const r = try fx.post("/z/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0);
    try testing.expectEqualStrings("/z/", r.location.?);
    const acct = try fx.get("/z/", cookiePair(r.set_cookie.?), t0 + 1);
    try testing.expect(has(acct.body, "action=\"/z/logout\""));
    try testing.expect(has(acct.body, "src=\"/z/assets/upload.js\""));
    try testing.expectEqualStrings("/z/login", (try fx.get("/z/", null, t0)).location.?);
    try testing.expectEqual(http.Status.not_found, (try fx.get("/z/nothing", null, t0)).status);
    // the cookie is for the whole site, not only the prefix: the files are under /
    try testing.expect(has(r.set_cookie.?, "; Path=/;"));
    try testing.expect(has((try fx.get("/z/login", null, t0)).set_login_cookie.?, "; Path=/;"));
}

test "assets: content, ETag, conditional requests, unknown names, methods" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const r = try fx.get("/assets/app.css", null, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expectEqualStrings("text/css; charset=utf-8", r.content_type);
    try testing.expectEqualStrings("public, max-age=3600", r.cache_control);
    try testing.expect(r.body.len > 0);
    const etag = r.etag.?;

    const cond = try fx.call(.{ .method = .GET, .path = "/assets/app.css", .host = host, .client_ip = "1.2.3.4", .if_none_match = etag }, t0);
    try testing.expectEqual(http.Status.not_modified, cond.status);
    try testing.expectEqual(@as(usize, 0), cond.body.len);
    const weak = try fx.call(.{ .method = .GET, .path = "/assets/app.css", .host = host, .client_ip = "1.2.3.4", .if_none_match = try std.fmt.allocPrint(fx.arena_state.allocator(), "\"x\", W/{s}", .{etag}) }, t0);
    try testing.expectEqual(http.Status.not_modified, weak.status);
    const any = try fx.call(.{ .method = .GET, .path = "/assets/app.css", .host = host, .client_ip = "1.2.3.4", .if_none_match = "*" }, t0);
    try testing.expectEqual(http.Status.not_modified, any.status);
    const stale = try fx.call(.{ .method = .GET, .path = "/assets/app.css", .host = host, .client_ip = "1.2.3.4", .if_none_match = "\"old\"" }, t0);
    try testing.expectEqual(http.Status.ok, stale.status);

    try testing.expectEqual(http.Status.not_found, (try fx.get("/assets/nope.css", null, t0)).status);
    try testing.expectEqual(http.Status.not_found, (try fx.get("/assets/", null, t0)).status);
    try testing.expectEqual(http.Status.not_found, (try fx.get("/assets/../ui.zig", null, t0)).status);
    try testing.expectEqual(http.Status.method_not_allowed, (try fx.post("/assets/app.css", "", null, t0)).status);
}

test "other methods and unknown paths" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    const del = try fx.call(.{ .method = .DELETE, .path = "/z/login", .host = host, .client_ip = "1.2.3.4" }, t0);
    try testing.expectEqual(http.Status.method_not_allowed, del.status);
    try testing.expectEqualStrings("GET, HEAD, POST", del.allow.?);
    const put = try fx.call(.{ .method = .PUT, .path = "/z/", .host = host, .client_ip = "1.2.3.4" }, t0);
    try testing.expectEqual(http.Status.method_not_allowed, put.status);
    try testing.expectEqual(http.Status.not_found, (try fx.get("/elsewhere", null, t0)).status); // outside the prefix
}

test "ownerIsViewing: only a live signed-in session of that very user" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const cookie = try fx.signIn(t0);
    try testing.expect(fx.state.ownerIsViewing(testing.io, t0 + 1, cookie, 7));
    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, cookie, 8));
    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, null, 7));
    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, "zup_session=garbage", 7));
    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, "other=1", 7));
    // the cookie of a login form is nobody's session, under either name
    const page = try fx.loginPage("/login", t0);
    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, page.cookie, 7));
    const as_session = try std.fmt.allocPrint(fx.arena_state.allocator(), "zup_session={s}", .{page.cookie["zup_login=".len..]});
    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, as_session, 7));
    // the same cookie twice is no cookie
    const twice = try std.fmt.allocPrint(fx.arena_state.allocator(), "{s}; {s}", .{ cookie, cookie });
    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, twice, 7));
    // after the idle time it ends
    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 200 * 60_000, cookie, 7));
}

test "the /u pages need a session, and /u itself leads to the account page" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const anonymous = try fx.get("/u", null, t0);
    try testing.expectEqual(http.Status.see_other, anonymous.status);
    try testing.expectEqualStrings("/login", anonymous.location.?);
    const me = try fx.signIn(t0);
    const r = try fx.get("/u", me, t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/", r.location.?);
    try testing.expectEqual(http.Status.method_not_allowed, (try fx.post("/u", "", me, t0)).status);
}

test "the signed-in header: links, count and usage; the quota only for ordinary users" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    fx.cfg.user_storage_quota = 100_000_000;
    try fx.db.seedUploadAt(7, "aaa.png", "a.png", 1000, 1);
    try fx.db.seedUploadAt(7, "bbb.png", "b.png", 2500, 2);
    try fx.db.seedUploadAt(8, "ccc.png", "c.png", 9000, 3);
    const page = try fx.loginPage("/z/login", t0);
    const signed_in = try fx.post("/z/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0);
    const me = cookiePair(signed_in.set_cookie.?);
    const r = try fx.get("/z/", me, t0);
    try testing.expect(has(r.body, "Uploads: 2 (3.5 KB / 100 MB)"));
    try testing.expect(has(r.body, "href=\"/z/u/uploads\""));
    try testing.expect(has(r.body, "href=\"/z/u/resources\""));
    try testing.expect(has(r.body, "href=\"/z/u/faq\""));
    try testing.expect(has(r.body, "href=\"/z/u/preferences\""));
    fx.db.logins.items[0].admin = true;
    const admin = try fx.get("/z/", me, t0);
    try testing.expect(has(admin.body, "Uploads: 2 (3.5 KB)"));
}

test "cspFor: nothing extra is the old policy byte for byte; each provider adds only what the spec says" {
    try testing.expectEqualStrings(
        "default-src 'none'; style-src 'self'; script-src 'self'; img-src 'self' data:; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
        cspFor(null),
    );
    try testing.expectEqualStrings(csp, cspFor(null));
    try testing.expectEqualStrings(
        "default-src 'none'; style-src 'self'; script-src 'self' https://www.google.com/recaptcha/ https://www.gstatic.com/recaptcha/; img-src 'self' data:; connect-src 'self' https://www.google.com/recaptcha/; frame-src https://www.google.com/recaptcha/ https://recaptcha.google.com/recaptcha/; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
        cspFor(.recaptcha),
    );
    try testing.expectEqualStrings(
        "default-src 'none'; style-src 'self'; script-src 'self' https://challenges.cloudflare.com; img-src 'self' data:; connect-src 'self'; frame-src https://challenges.cloudflare.com; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
        cspFor(.turnstile),
    );
    try testing.expectEqualStrings(
        "default-src 'none'; style-src 'self' https://hcaptcha.com https://*.hcaptcha.com; script-src 'self' https://hcaptcha.com https://*.hcaptcha.com; img-src 'self' data:; connect-src 'self' https://hcaptcha.com https://*.hcaptcha.com; frame-src https://hcaptcha.com https://*.hcaptcha.com; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
        cspFor(.hcaptcha),
    );
    for ([_]captcha.Provider{ .recaptcha, .turnstile, .hcaptcha }) |p| {
        const c = cspFor(p);
        try testing.expect(has(c, "default-src 'none'") and has(c, "form-action 'self'") and has(c, "frame-ancestors 'none'"));
        try testing.expect(!has(c, "unsafe-inline") and !has(c, "unsafe-eval"));
    }
}

test "headers: a response with a captcha carries the policy of its provider, any other the usual one" {
    var buf: [Response.max_headers]http.Header = undefined;
    const plain: Response = .{};
    const with: Response = .{ .captcha = .hcaptcha };
    var seen: usize = 0;
    for (plain.headers(&buf)) |h| if (std.mem.eql(u8, h.name, "content-security-policy")) {
        try testing.expectEqualStrings(csp, h.value);
        seen += 1;
    };
    for (with.headers(&buf)) |h| if (std.mem.eql(u8, h.name, "content-security-policy")) {
        try testing.expectEqualStrings(cspFor(.hcaptcha), h.value);
        seen += 1;
    };
    try testing.expectEqual(@as(usize, 2), seen);
}

test "the captcha is off in a new state" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try testing.expect(fx.state.captcha == null);
}

test "every row of the table is what dusty's router finds for its path" {
    var routes = Routes.init(testing.allocator);
    defer routes.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (table) |row| {
        var sample: []const u8 = row.path;
        inline for (.{ ":id", ":name", ":code", ":token", "*path" }) |part| {
            sample = try std.mem.replaceOwned(u8, arena, sample, part, "7");
        }
        const found = (try routes.match(arena, sample)).?;
        try testing.expectEqual(row.page, found.row.page);
        if (std.mem.indexOf(u8, row.path, ":id") != null) try testing.expectEqual(@as(u64, 7), found.id);
    }
    for ([_][]const u8{ "/password/reset/", "/register/verify/" }) |path| {
        const found = (try routes.match(arena, path)).?;
        try testing.expect(found.row.empty_value);
        try testing.expectEqualStrings("", found.value);
    }
    try testing.expectEqualStrings("a.png", (try routes.match(arena, "/u/uploads/a.png/delete")).?.value);
    try testing.expect(try routes.match(arena, "/u/uploads/x/thumbnail") == null);
    try testing.expect(try routes.match(arena, "/a/users/requests/ban") == null);
}

test "paths are taken as written: a doubled or trailing slash, or a percent sign, is not found" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    for ([_][]const u8{ "//login", "/login/", "/%6Cogin", "/u/uploads/", "/u//uploads", "/u/uploads/a%2Fb/delete", "/assets//pico.min.css" }) |path| {
        try testing.expectEqual(http.Status.not_found, (try fx.get(path, null, t0)).status);
    }
}

test "a response names the signed-in user, for the access line" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    _ = try fx.get("/login", null, t0);
    try testing.expect(fx.account == null);
    const page = try fx.loginPage("/login", t0);
    _ = try fx.post("/login", try fx.form(page.token, "me%40example.com", "wrong"), page.cookie, t0);
    try testing.expect(fx.account == null);
    const good = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0);
    try testing.expectEqual(@as(?u64, 7), fx.account);
    const me = cookiePair(good.set_cookie.?);
    _ = try fx.get("/", me, t0);
    try testing.expectEqual(@as(?u64, 7), fx.account);
    _ = try fx.get("/login", me, t0);
    try testing.expectEqual(@as(?u64, 7), fx.account);
    _ = try fx.signedPost("/logout", me, "", t0);
    try testing.expectEqual(@as(?u64, 7), fx.account);
}

test "a request that fails after the session was taken still says whose it was" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    fx.db.fail_user_stats_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, fx.get("/", me, t0 + 1));
    try testing.expectEqual(@as(?u64, 7), fx.account);
}

test "a request that fails while the session is checked names nobody" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    fx.db.fail_find_login_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, fx.get("/", me, t0 + 1));
    try testing.expect(fx.account == null);
}

test "a refused request of a signed-in user names them too" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.addAccount(2, "boss", "boss@example.com", true);
    const me = try fx.signIn(t0);
    const token = try fx.csrfOf(me, t0);
    const good = try std.fmt.allocPrint(fx.arena(), "csrf={s}", .{token});

    // Not an admin: the pages under /a are not there.
    const hidden = try fx.get("/a/users", me, t0);
    try testing.expectEqual(http.Status.not_found, hidden.status);
    try testing.expectEqual(@as(?u64, 7), fx.account);
    // An admin, with a method the page does not take.
    const boss = try fx.signInAs("boss%40example.com", t0);
    const method = try fx.get("/a/users/7/ban", boss, t0);
    try testing.expectEqual(http.Status.method_not_allowed, method.status);
    try testing.expectEqual(@as(?u64, 2), fx.account);

    // A wrong token, then another origin with the right one. Logout looks up the session itself.
    for ([_][]const u8{ "/u/resetkey", "/logout" }) |path| {
        const bad = try fx.post(path, "csrf=nope", me, t0 + 1);
        try testing.expectEqual(http.Status.forbidden, bad.status);
        try testing.expectEqual(@as(?u64, 7), fx.account);
        const foreign = try fx.call(.{ .method = .POST, .path = path, .host = host, .cookie = me, .body = good, .client_ip = "1.2.3.4", .origin = "https://evil.example" }, t0 + 2);
        try testing.expectEqual(http.Status.forbidden, foreign.status);
        try testing.expectEqual(@as(?u64, 7), fx.account);
    }
}

test "sign-in, sign-out and refused sign-ins are recorded, without what was typed" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    _ = try fx.post("/login", try fx.form(page.token, "me%40example.com", "wrong"), page.cookie, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=bad_credentials user=7 ip=203.0.113.5\n", try fx.takeAudit());
    _ = try fx.post("/login", try fx.form(page.token, "nobody%40example.com", "wrong"), page.cookie, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=bad_credentials ip=203.0.113.5\n", try fx.takeAudit());
    const me = try fx.signIn(t0);
    try testing.expectEqualStrings("level=info scope=audit event=login via=password user=7 ip=203.0.113.5\n", try fx.takeAudit());
    _ = try fx.signedPost("/logout", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=logout user=7 ip=203.0.113.5\n", try fx.takeAudit());
}

test "a refused account and a full limit say why" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const good = try fx.form(page.token, "me%40example.com", "correct+horse");
    const states = [_]struct { confirmed: bool, enabled: bool, banned: bool, reason: []const u8 }{
        .{ .confirmed = false, .enabled = true, .banned = false, .reason = "not_confirmed" },
        .{ .confirmed = true, .enabled = false, .banned = false, .reason = "not_approved" },
        .{ .confirmed = true, .enabled = true, .banned = true, .reason = "banned" },
    };
    for (states) |s| {
        fx.db.logins.items[0].confirmed = s.confirmed;
        fx.db.logins.items[0].enabled = s.enabled;
        fx.db.logins.items[0].banned = s.banned;
        _ = try fx.post("/login", good, page.cookie, t0);
        const want = try std.fmt.allocPrint(fx.arena(), "level=warn scope=audit event=login_failed reason={s} user=7 ip=203.0.113.5\n", .{s.reason});
        try testing.expectEqualStrings(want, try fx.takeAudit());
    }
    // The limit is reached before anybody is looked up: no user. (This source has its entry already,
    // so a limit of 0 refuses it.)
    fx.state.sources.max = 0;
    _ = try fx.post("/login", good, page.cookie, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=rate_limited ip=203.0.113.5\n", try fx.takeAudit());
    fx.state.sources.max = 100;
    fx.state.max_places = 0;
    _ = try fx.post("/login", good, page.cookie, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=busy ip=203.0.113.5\n", try fx.takeAudit());
}
