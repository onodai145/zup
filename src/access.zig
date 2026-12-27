//! The `access` lines (spec 2026-12-27-zup-access-log, section 3): what a request was, written when
//! its answer has been sent.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const dusty = @import("dusty");
const GuardIo = @import("guard_io.zig").GuardIo;
const logging = @import("logging.zig");
const proxy = @import("proxy.zig");

/// What a secret follows in a path (spec, section 3.1).
const token_paths = [_][]const u8{ "/password/reset", "/register/verify" };

/// The path of the request target `url` as it may be logged: never the query, and never what follows
/// a token path or `key=`, on whatever route or host. Matching is on the decoded, lower-case path with
/// repeated slashes as one; a path with nothing to hide is returned as it was sent.
pub fn redact(arena: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const path = url[0 .. std.mem.indexOfScalar(u8, url, '?') orelse url.len];
    const decoded = try arena.alloc(u8, path.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        var c = path[i];
        if (c == '%' and i + 2 < path.len) if (hexByte(path[i + 1 ..][0..2])) |b| {
            c = b;
            i += 2;
        };
        if (c == '/' and n > 0 and decoded[n - 1] == '/') continue;
        decoded[n] = c;
        n += 1;
    }
    // ASCII lower case keeps the length, so a place in one is the same place in the other.
    const lower = try std.ascii.allocLowerString(arena, decoded[0..n]);

    var hide: ?struct { at: usize, mark: []const u8 } = null;
    for (token_paths) |prefix| {
        const at = (std.mem.indexOf(u8, lower, prefix) orelse continue) + prefix.len;
        if (at < lower.len and (hide == null or at < hide.?.at)) hide = .{ .at = at, .mark = "/-" };
    }
    if (std.mem.indexOf(u8, lower, "key=")) |k| {
        const at = k + "key=".len;
        if (hide == null or at < hide.?.at) hide = .{ .at = at, .mark = "-" };
    }
    const h = hide orelse return path;
    return std.mem.concat(arena, u8, &.{ decoded[0..h.at], h.mark });
}

fn hexByte(two: *const [2]u8) ?u8 {
    const hi = std.fmt.charToDigit(two[0], 16) catch return null;
    const lo = std.fmt.charToDigit(two[1], 16) catch return null;
    return hi * 16 + lo;
}

pub const Record = struct {
    ip: []const u8,
    user: ?u64,
    method: []const u8,
    /// As `redact` gave it.
    path: []const u8,
    status: u64,
    bytes: u64,
    ms: u64,
    ua: ?[]const u8,
    err: ?[]const u8,
};

pub const max_fields = 9;

pub fn fields(r: Record, buf: *[max_fields]logging.Field) []const logging.Field {
    var list: std.ArrayList(logging.Field) = .initBuffer(buf);
    list.appendAssumeCapacity(.{ .key = "ip", .value = .{ .str = r.ip } });
    if (r.user) |u| list.appendAssumeCapacity(.{ .key = "user", .value = .{ .num = u } });
    list.appendAssumeCapacity(.{ .key = "method", .value = .{ .str = r.method } });
    list.appendAssumeCapacity(.{ .key = "path", .value = .{ .str = r.path }, .max = logging.max_path });
    list.appendAssumeCapacity(.{ .key = "status", .value = .{ .num = r.status } });
    list.appendAssumeCapacity(.{ .key = "bytes", .value = .{ .num = r.bytes } });
    list.appendAssumeCapacity(.{ .key = "ms", .value = .{ .num = r.ms } });
    if (r.ua) |ua| list.appendAssumeCapacity(.{ .key = "ua", .value = .{ .str = ua }, .max = logging.max_ua });
    if (r.err) |e| list.appendAssumeCapacity(.{ .key = "error", .value = .{ .str = e } });
    return list.items;
}

/// What the `access` line needs beyond the request and the response. dusty keeps one per request
/// (`req.ctx`): `server.zig` puts the client and the user in it.
pub const Context = struct {
    /// `.awake` milliseconds when the request reached the middleware.
    start_ms: ?i64 = null,
    ip: []const u8 = proxy.unknown,
    user: ?u64 = null,
    /// The size of the body to be sent. Taken before the send, which closes a file and forgets it.
    bytes: u64 = 0,
};

/// The dusty middleware that writes the line once the answer has been sent, or has failed. Neither
/// it nor its hooks fail: for an error that reaches dusty it logs the URL, `?key=` and all.
pub const Middleware = struct {
    pub const Config = struct { io: Io, enabled: bool, guard_io: *GuardIo };

    config: Config,

    pub fn init(config: Config) !Middleware {
        return .{ .config = config };
    }

    pub fn execute(self: *Middleware, _: *dusty.Request, res: *dusty.Response, executor: anytype) !void {
        // Also with the log off: the guard tells dusty's own refusals from answers by this.
        self.config.guard_io.answerBegins(res.conn.stream.socket.handle);
        executor.ctx.start_ms = self.now();
        return executor.next();
    }

    pub fn onHeaders(_: *Middleware, _: *dusty.Request, res: *dusty.Response, ctx: *Context) void {
        ctx.bytes = if (res.file) |f| f.size else res.body.len;
    }

    pub fn onComplete(self: *Middleware, req: *dusty.Request, res: *dusty.Response, ctx: *Context, err: ?anyerror) void {
        self.config.guard_io.answerDone(res.conn.stream.socket.handle);
        if (!self.config.enabled) return;
        const start = ctx.start_ms orelse return;
        var buf: [max_fields]logging.Field = undefined;
        logging.emit(.info, "access", fields(.{
            .ip = ctx.ip,
            .user = ctx.user,
            .method = req.method.name(),
            // Out of memory: no path rather than one that was not looked at.
            .path = redact(res.arena, req.url) catch "-",
            .status = @backingInt(res.status),
            .bytes = if (req.method == .head) 0 else ctx.bytes,
            .ms = @intCast(@max(self.now() - start, 0)),
            .ua = req.headers.get("user-agent"),
            .err = if (err) |e| @errorName(e) else null,
        }, &buf));
    }

    fn now(self: *const Middleware) i64 {
        return Io.Timestamp.now(self.config.io, .awake).toMilliseconds();
    }
};

const testing = std.testing;

fn expectPath(want: []const u8, url: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(want, try redact(arena_state.allocator(), url));
}

test "a path without a secret is logged as it was sent, without the query" {
    try expectPath("/abc.png", "/abc.png");
    try expectPath("/api/upload", "/api/upload?key=SECRET");
    try expectPath("/A%20b//c", "/A%20b//c?x=1");
    try expectPath("/password/reset", "/password/reset");
    try expectPath("/password/email", "/password/email");
    try expectPath("/", "/?msg=loggedout");
}

test "what follows a reset or a confirmation path is not logged" {
    try expectPath("/password/reset/-", "/password/reset/TOKEN");
    try expectPath("/password/reset/-", "/password/reset/TOKEN/extra?x=1");
    try expectPath("/register/verify/-", "/register/verify/CODE");
    // Under UI_BASE_PATH, and inside a longer path.
    try expectPath("/z/password/reset/-", "/z/password/reset/TOKEN");
    try expectPath("/x/register/verify/-", "/x/register/verify/CODE");
    // Written another way.
    try expectPath("/Password/Reset/-", "/Password/Reset/TOKEN");
    try expectPath("/password/reset/-", "/%70assword/re%73et/TOKEN");
    try expectPath("/password/reset/-", "/password%2Freset%2FTOKEN");
    try expectPath("/password/reset/-", "//password///reset//TOKEN");
    try expectPath("/password/reset/-", "/password/resetTOKEN");
    try expectPath("/\n/password/reset/-", "/%0A/password/reset/TOKEN");
}

test "what follows key= is not logged" {
    try expectPath("/api/upload&key=-", "/api/upload&key=SECRET");
    try expectPath("/api/upload?key=-", "/api/upload%3Fkey=SECRET");
    try expectPath("/a?KEY=-", "/a%3FKEY%3DSECRET");
    // Both: the cut that keeps the least.
    try expectPath("/key=-", "/key=SECRET/password/reset/TOKEN");
    try expectPath("/password/reset/-", "/password/reset/key=SECRET");
}

test "a percent sign that is not an escape stays" {
    try expectPath("/100%", "/100%");
    try expectPath("/%zz", "/%zz");
    try expectPath("/password/reset/-", "/password/reset/%");
}

test "a forged user agent stays one field" {
    var buf: [max_fields]logging.Field = undefined;
    var out: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try logging.writeRecord(&w, .logfmt, 0, .info, "access", fields(.{
        .ip = "203.0.113.5",
        .user = 3,
        .method = "POST",
        .path = "/api/upload",
        .status = 201,
        .bytes = 112,
        .ms = 48,
        .ua = "a\\\" user=1",
        .err = null,
    }, &buf));
    try testing.expectEqualStrings(
        "time=1970-01-01T00:00:00.000Z level=info scope=access ip=203.0.113.5 user=3 method=POST path=/api/upload status=201 bytes=112 ms=48 ua=\"a\\\\\\\" user=1\"\n",
        w.buffered(),
    );
}

test "user, ua and error are left out when there is none" {
    var buf: [max_fields]logging.Field = undefined;
    var out: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try logging.writeRecord(&w, .logfmt, 0, .info, "access", fields(.{ .ip = "unknown", .user = null, .method = "GET", .path = "/a", .status = 404, .bytes = 10, .ms = 0, .ua = null, .err = null }, &buf));
    try testing.expectEqualStrings("time=1970-01-01T00:00:00.000Z level=info scope=access ip=unknown method=GET path=/a status=404 bytes=10 ms=0\n", w.buffered());
    w = .fixed(&out);
    try logging.writeRecord(&w, .logfmt, 0, .info, "access", fields(.{ .ip = "unknown", .user = null, .method = "GET", .path = "/a", .status = 200, .bytes = 10, .ms = 0, .ua = null, .err = "BrokenPipe" }, &buf));
    try testing.expect(std.mem.endsWith(u8, w.buffered(), " ms=0 error=BrokenPipe\n"));
}
