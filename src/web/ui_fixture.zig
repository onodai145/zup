//! Test-only: the UI handler with one user, shared by the tests of ui.zig, uploads_ui.zig and
//! account_ui.zig.
const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const audit = @import("../audit.zig");
const captcha = @import("../captcha.zig");
const Config = @import("../config.zig").Config;
const FakeDb = @import("../fake_db.zig").FakeDb;
const logging = @import("../logging.zig");
const outbox = @import("../mail/outbox.zig");
const Recorder = @import("../mail/recorder.zig").Recorder;
const password = @import("password.zig");
const session = @import("session.zig");
const storage_path = @import("../storage_path.zig");
const ui = @import("ui.zig");

pub const t0: i64 = 1_800_000_000_000;
pub const host = "files.example.com";

/// Keeps the audit records of a test as their logfmt lines.
pub const Trail = struct {
    out: std.Io.Writer.Allocating,

    pub fn sink(self: *Trail) audit.Sink {
        return .{ .context = self, .recordFn = take };
    }

    fn take(context: ?*anyopaque, r: audit.Record) void {
        const self: *Trail = @ptrCast(@alignCast(context.?));
        var buf: [audit.max_fields]logging.Field = undefined;
        logging.writeRecord(&self.out.writer, .logfmt, 0, r.event.level(), "audit", audit.fields(r, &buf)) catch unreachable;
    }
};

/// A user "me@example.com" (id 7, password "correct horse") behind the handler, at bcrypt cost 4.
pub const Fx = struct {
    arena_state: std.heap.ArenaAllocator,
    db: FakeDb,
    cfg: Config,
    state: ui.State,
    hash: password.Hash,
    /// STORAGE_PATH of this test.
    tmp: testing.TmpDir,
    /// The audit records `state` has made.
    trail: Trail,
    /// What the last request said about its sender.
    account: ?u64,

    pub fn setup(self: *Fx, base: []const u8) !void {
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        self.tmp = testing.tmpDir(.{});
        self.account = null;
        self.db = FakeDb.init(testing.allocator);
        self.cfg = .{
            .db_host = "",
            .db_port = 3306,
            .db_database = "",
            .db_username = "",
            .db_password = "",
            .upload_url = "https://files.example.com/",
            .upload_host = "files.example.com",
            .slug_length = 3,
            .per_upload_limit = 20_000_000,
            .user_storage_quota = 0,
            .require_user_approval = true,
            .require_email_verification = true,
            .sendfile = .none,
            .storage_path = "",
            .listen_host = "127.0.0.1",
            .listen_port = 8080,
            .ui_base_path = base,
            .password_hash_rounds = 4,
        };
        self.state = try ui.State.init(testing.allocator, testing.io, &self.cfg);
        self.trail = .{ .out = .init(testing.allocator) };
        self.state.audit = self.trail.sink();
        self.hash = try password.hash(testing.io, "correct horse", 4);
        try self.db.addLogin(.{ .id = 7, .name = "me", .email = "me@example.com", .apikey = "APIKEY7", .password = &self.hash });
    }

    pub fn deinit(self: *Fx) void {
        self.state.deinit();
        self.db.deinit();
        self.tmp.cleanup();
        self.trail.out.deinit();
        self.arena_state.deinit();
    }

    pub fn arena(self: *Fx) Allocator {
        return self.arena_state.allocator();
    }

    /// The audit records since the last call, each line without its time.
    pub fn takeAudit(self: *Fx) ![]const u8 {
        const out = try std.mem.replaceOwned(u8, self.arena(), self.trail.out.written(), "time=1970-01-01T00:00:00.000Z ", "");
        self.trail.out.clearRetainingCapacity();
        return out;
    }

    pub fn call(self: *Fx, req: ui.Request, now_ms: i64) !ui.Response {
        self.account = null;
        const handler: ui.Ui(FakeDb) = .{ .cfg = &self.cfg, .db = &self.db, .io = testing.io, .state = &self.state, .root = self.tmp.dir, .account = &self.account };
        return handler.handle(self.arena(), req, now_ms);
    }

    pub fn get(self: *Fx, path: []const u8, cookie: ?[]const u8, now_ms: i64) !ui.Response {
        return self.call(.{ .method = .GET, .path = path, .host = host, .cookie = cookie, .client_ip = "203.0.113.5" }, now_ms);
    }

    pub fn getQuery(self: *Fx, path: []const u8, query: []const u8, cookie: ?[]const u8, now_ms: i64) !ui.Response {
        return self.call(.{ .method = .GET, .path = path, .query = query, .host = host, .cookie = cookie, .client_ip = "203.0.113.5" }, now_ms);
    }

    pub fn post(self: *Fx, path: []const u8, body: []const u8, cookie: ?[]const u8, now_ms: i64) !ui.Response {
        return self.call(.{ .method = .POST, .path = path, .host = host, .cookie = cookie, .body = body, .client_ip = "203.0.113.5" }, now_ms);
    }

    /// A fresh login page: the cookie of its form (as the browser sends it back) and the token.
    pub fn loginPage(self: *Fx, path: []const u8, now_ms: i64) !struct { cookie: []const u8, token: []const u8 } {
        const r = try self.get(path, null, now_ms);
        try testing.expectEqual(http.Status.ok, r.status);
        return .{ .cookie = cookiePair(r.set_login_cookie.?), .token = tokenIn(r.body) };
    }

    pub fn form(self: *Fx, token: []const u8, email: []const u8, pw: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena(), "csrf={s}&email={s}&password={s}", .{ token, email, pw });
    }

    /// A complete sign-in; returns the cookie header of the new session.
    pub fn signIn(self: *Fx, now_ms: i64) ![]const u8 {
        return self.signInAs("me%40example.com", now_ms);
    }

    /// The same for another account of `addAccount` (`email` as a form encodes it).
    pub fn signInAs(self: *Fx, email: []const u8, now_ms: i64) ![]const u8 {
        const login = try std.fmt.allocPrint(self.arena(), "{s}/login", .{self.cfg.ui_base_path});
        const page = try self.loginPage(login, now_ms);
        const r = try self.post(login, try self.form(page.token, email, "correct+horse"), page.cookie, now_ms);
        try testing.expectEqual(http.Status.see_other, r.status);
        return cookiePair(r.set_cookie.?);
    }

    /// One more account with the same password; `name` is also its API key.
    pub fn addAccount(self: *Fx, id: u64, name: []const u8, email: []const u8, admin: bool) !void {
        try self.db.addLogin(.{ .id = id, .name = name, .email = email, .apikey = name, .password = &self.hash, .admin = admin });
    }

    /// The token of this session, as its account page carries it.
    pub fn csrfOf(self: *Fx, cookie: []const u8, now_ms: i64) ![]const u8 {
        const path = try std.fmt.allocPrint(self.arena(), "{s}/", .{self.cfg.ui_base_path});
        const r = try self.get(path, cookie, now_ms);
        try testing.expectEqual(http.Status.ok, r.status);
        return tokenIn(r.body);
    }

    /// A signed-in form post: the session's token, then `fields` (already encoded, may be empty).
    pub fn signedPost(self: *Fx, path: []const u8, cookie: []const u8, fields: []const u8, now_ms: i64) !ui.Response {
        const body = try std.fmt.allocPrint(self.arena(), "csrf={s}&{s}", .{ try self.csrfOf(cookie, now_ms), fields });
        return self.post(path, body, cookie, now_ms);
    }

    /// The file of an upload and the thumbnail PHP would have made, in this test's storage.
    pub fn putFile(self: *Fx, user_id: u64, name: []const u8) !void {
        var a: [160]u8 = undefined;
        var b: [160]u8 = undefined;
        for ([_][]const u8{ try storage_path.relativePath(&a, user_id, name), try storage_path.thumbnailPath(&b, user_id, name) }) |rel| {
            try self.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(rel).?);
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = "data" });
        }
    }

    pub fn hasFile(self: *Fx, rel: []const u8) bool {
        self.tmp.dir.access(testing.io, rel, .{}) catch return false;
        return true;
    }
};

const marker_address = "marker@example.com";

/// Mail on, as with `APP_URL` and `MAIL_HOST` set: what the pages send lands in a recorder.
pub const Mailbox = struct {
    rec: Recorder,
    queue: outbox.Outbox,
    /// Deliveries waited for so far, and how many of them were `sent`'s own markers.
    consumed: usize,
    markers: usize,

    /// The value must stay where it is from here on: the queue points into it.
    pub fn start(self: *Mailbox, fx: *Fx) !void {
        self.rec = .{ .gpa = testing.allocator, .io = testing.io };
        self.consumed = 0;
        self.markers = 0;
        self.queue = try outbox.Outbox.init(testing.allocator, testing.io, self.rec.deliverer(), 16);
        errdefer self.queue.deinit();
        try self.queue.start();
        fx.cfg.app_url = "https://app.example.com";
        fx.state.mail = &self.queue;
    }

    pub fn deinit(self: *Mailbox) void {
        self.queue.deinit();
        self.rec.deinit();
    }

    /// How many mails the pages have sent so far. The queue is first in, first out: once a marker
    /// queued now has arrived, so has everything queued before it.
    pub fn sent(self: *Mailbox) !usize {
        self.queue.enqueue(.{ .kind = .new_user, .user_id = null, .to = marker_address, .subject = "marker", .body = "" });
        while (true) {
            try self.rec.waitFor(1);
            self.consumed += 1;
            if (std.mem.eql(u8, self.rec.get(self.consumed - 1).to, marker_address)) break;
        }
        self.markers += 1;
        return self.consumed - self.markers;
    }

    /// The i-th mail the pages sent, among those `sent` has counted.
    pub fn mail(self: *Mailbox, i: usize) @TypeOf(self.rec.get(0)) {
        var n: usize = 0;
        for (0..self.consumed) |k| {
            const m = self.rec.get(k);
            if (std.mem.eql(u8, m.to, marker_address)) continue;
            if (n == i) return m;
            n += 1;
        }
        unreachable;
    }
};

/// `zup_session=ID; Path=...` -> `zup_session=ID`
pub fn cookiePair(set_cookie: []const u8) []const u8 {
    return set_cookie[0..std.mem.indexOfScalar(u8, set_cookie, ';').?];
}

pub fn tokenIn(page: []const u8) []const u8 {
    const marker = "name=\"csrf\" value=\"";
    const start = std.mem.indexOf(u8, page, marker).? + marker.len;
    return page[start .. start + session.id_len];
}

/// The token with its first character changed: same length, certainly not the same.
pub fn wrongToken(a: Allocator, token: []const u8) ![]const u8 {
    const out = try a.dupe(u8, token);
    out[0] = if (out[0] == 'A') 'B' else 'A';
    return out;
}

pub fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// The policy a response carries.
pub fn cspOf(r: ui.Response) []const u8 {
    var buf: [ui.Response.max_headers]http.Header = undefined;
    for (r.headers(&buf)) |h| if (std.mem.eql(u8, h.name, "content-security-policy")) return h.value;
    unreachable;
}

/// A captcha whose provider is a function of the test: `reply` is what the call "came back with".
/// `install` puts it in the state; the value must stay where it is from then on (the checker points into it).
pub const FakeCaptcha = struct {
    reply: captcha.Reply = .{ .http = .{ .status = 200, .body = "{\"success\":true}" } },
    provider: captcha.Provider = .recaptcha,
    /// How many times the provider was asked, and the body of the last question.
    calls: usize = 0,
    last_body: []const u8 = "",
    checker: captcha.Checker = undefined,

    pub fn install(self: *FakeCaptcha, fx: *Fx) void {
        self.checker = .{
            .settings = .{ .provider = self.provider, .site_key = "SITEKEY", .secret_key = "SECRETKEY", .verify_url = "https://verify.example.com/siteverify" },
            .verify = .{ .ctx = self, .run = run },
        };
        fx.state.captcha = &self.checker;
    }

    fn run(ctx: *anyopaque, arena: Allocator, url: []const u8, body: []const u8) captcha.Reply {
        _ = url;
        const self: *FakeCaptcha = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last_body = arena.dupe(u8, body) catch "";
        return self.reply;
    }
};
