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
/// a token path or `key=`, on whatever route or host (spec, section 3.1), also when it is written so
/// that no route takes it. A path with nothing to hide is returned as it was sent.
pub fn redact(arena: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const path = url[0 .. std.mem.indexOfScalar(u8, url, '?') orelse url.len];
    const copy = try matchCopy(arena, path);
    const cut = try cutAfterToken(arena, copy);
    // A server that takes `;…` off before it decodes the separators does not split a segment at a `%2F`
    // in it, however the `;` is written. Where that reading cuts elsewhere,
    // nothing of the request can be trusted to be free of the token.
    const parted = try decode(arena, path, .keep_separators);
    if (std.mem.indexOfScalar(u8, parted, ';') != null) {
        if (try cutAfterToken(arena, try matchCopy(arena, try emptyParams(arena, parted)))) |early| {
            if (cut == null or !std.mem.eql(u8, cut.?.shown, early.shown)) {
                return std.mem.concat(arena, u8, &.{ early.token, "/-" });
            }
        }
    }
    // The cut that keeps the least. `key=` is looked for where nothing has been taken out, and what follows
    // it may be in a segment the token walk drops.
    if (std.ascii.findIgnoreCase(copy, "key=")) |k| {
        if (cut == null or k < cut.?.from) return std.mem.concat(arena, u8, &.{ copy[0 .. k + "key=".len], "-" });
    }
    return if (cut) |c| c.shown else path;
}

/// `path` with its escapes decoded until none is left, in one pass: an escape is taken as its last digit
/// arrives, and what it gives may complete the one before it. With `.keep_separators`, an escape that
/// would give `/` or `\` stays as it is.
fn decode(arena: Allocator, path: []const u8, separators: enum { decode_separators, keep_separators }) Allocator.Error![]u8 {
    const out = try arena.alloc(u8, path.len);
    var n: usize = 0;
    for (path) |c| {
        out[n] = c;
        n += 1;
        while (n >= 3 and out[n - 3] == '%') {
            const byte = hexByte(out[n - 2 ..][0..2]) orelse break;
            if (separators == .keep_separators and (byte == '/' or byte == '\\')) break;
            out[n - 3] = byte;
            n -= 2;
        }
    }
    return out[0..n];
}

/// The copy that is matched: decoded, `\` as `/`, repeated slashes as one.
fn matchCopy(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const out = try decode(arena, path, .decode_separators);
    var m: usize = 0;
    for (out) |c| {
        const d: u8 = if (c == '\\') '/' else c;
        if (d == '/' and m > 0 and out[m - 1] == '/') continue;
        out[m] = d;
        m += 1;
    }
    return out[0..m];
}

/// `path` with each `;…` emptied up to the next `/` that is written as one.
fn emptyParams(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, path.len);
    var n: usize = 0;
    var in_param = false;
    for (path) |c| {
        if (c == '/') in_param = false;
        if (in_param) continue;
        out[n] = c;
        n += 1;
        // The `;` stays: the token walk takes it off, and counts it as something after its segment.
        if (c == ';') in_param = true;
    }
    return out[0..n];
}

/// What the log shows for a token path, the token path that matched, and where in the copy the segment
/// that completed the match starts.
const TokenCut = struct { shown: []const u8, token: []const u8, from: usize };

/// `copy` cut after a token path, or null when it has none with something after it. `;…`, `.` and `..`
/// are taken out of the segments from the left, and the first match ends the walk, so that a later `..`
/// cannot take it away.
fn cutAfterToken(arena: Allocator, copy: []const u8) Allocator.Error!?TokenCut {
    // Every segment is written with a slash before it: at most one byte more than `copy`.
    const norm = try arena.alloc(u8, copy.len + 1);
    var n: usize = 0;
    var segments = std.mem.splitScalar(u8, copy, '/');
    while (segments.index) |raw_at| {
        const raw = segments.next().?;
        const seg = raw[0 .. std.mem.indexOfScalar(u8, raw, ';') orelse raw.len];
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            n = std.mem.lastIndexOfScalar(u8, norm[0..n], '/') orelse 0;
            continue;
        }
        const before = n;
        norm[n] = '/';
        @memcpy(norm[n + 1 ..][0..seg.len], seg);
        n += 1 + seg.len;
        for (token_paths) |prefix| {
            // A new match ends in what was just added.
            const from = before -| prefix.len;
            const at = from + (std.ascii.findIgnoreCase(norm[from..n], prefix) orelse continue) + prefix.len;
            // Something after it: more of the segment, its `;…`, or more of the path.
            if (at == n and seg.len == raw.len and segments.index == null) continue;
            const start: usize = if (copy[0] == '/') 0 else 1;
            return .{ .shown = try std.mem.concat(arena, u8, &.{ norm[start..at], "/-" }), .token = prefix, .from = raw_at };
        }
    }
    return null;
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

test "a token written so that no route takes it is still not logged" {
    try expectPath("/password/reset/-", "/password/./reset/TOKEN");
    try expectPath("/password/reset/-", "/password%252Freset%252FTOKEN");
    try expectPath("/password/reset/-", "/%2570assword/reset/TOKEN");
    try expectPath("/password/reset/-", "/password\\reset\\TOKEN");
    try expectPath("/password/reset/-", "/password%5Creset%5CTOKEN");
    try expectPath("/password/reset/-", "/password;x/reset/TOKEN");
    try expectPath("/password/reset/-", "/password/x/../reset/TOKEN");
    try expectPath("/password/reset/-", "/password/x/%2E%2E;y/reset/TOKEN");
    try expectPath("/register/verify/-", "/register/;x/./verify/CODE");
    // The token in the `;…` of the last segment.
    try expectPath("/password/reset/-", "/password/reset;TOKEN");
}

test "what comes after a token cannot take the match away" {
    try expectPath("/password/reset/-", "/password/reset/TOKEN/../..");
    try expectPath("/password/reset/-", "/password/reset/..");
    try expectPath("/password/reset/-", "/password/reset/.");
    try expectPath("/password/reset/-", "/password/x/../reset/TOKEN/..");
}

test "key= is found where `;` or `..` would take it out" {
    try expectPath("/key=-", "/key=SECRET/..");
    try expectPath("/a;key=-", "/a;key=SECRET");
    try expectPath("/a?key=-", "/a%253Fkey%253DSECRET");
    try expectPath("/a;key=-", "/a;key=SECRET/password/reset/TOKEN");
}

test "key= before a token cuts first, also where `;` or `..` would take it out" {
    try expectPath("/x;key=-", "/x;key=/SECRET/password/reset/TOKEN");
    try expectPath("/key=-", "/key=/../SECRET/password/reset/TOKEN");
    try expectPath("/password/key=-", "/password/key=/../reset/TOKEN");
}

test "an encoded slash in a `;…` does not take a token path apart" {
    try expectPath("/password/reset/-", "/password;%2Fx/reset/TOKEN");
    try expectPath("/password/reset/-", "/password;%5Cx/reset/TOKEN");
    try expectPath("/password/reset/-", "/password;\\x/reset/TOKEN");
    try expectPath("/register/verify/-", "/register;%2Fx/verify/CODE");
    try expectPath("/password/reset/-", "/password;%2Fx/reset;TOKEN");
    // The two readings cut at different places: nothing but the token path is shown.
    try expectPath("/password/reset/-", "/password;%2Fx/reset/TOKEN/password/reset/y");
    try expectPath("/password/reset/-", "/password;%2Fx/reset/TOKEN/key=1");
    // The `;` encoded too, once or twice.
    try expectPath("/password/reset/-", "/password%3B%2Fx/reset/TOKEN");
    try expectPath("/password/reset/-", "/password%253B%252Fx/reset/TOKEN");
    try expectPath("/password/reset/-", "/password%3Bx%2Fy/reset/TOKEN");
    try expectPath("/password/reset/-", "/password%3B%25%32%46x/reset/TOKEN");
    try expectPath("/a;%2Fb/c", "/a;%2Fb/c");
}

test "a target that does not start with a slash" {
    try expectPath("password/reset/-", "x/../password/reset/TOKEN");
    try expectPath("http:/h/password/reset/-", "http://h/password/reset/TOKEN");
}

test "dots, semicolons and backslashes with nothing to hide stay as sent" {
    try expectPath("/a%252Fb//c", "/a%252Fb//c");
    try expectPath("/a/../b;c\\d/.", "/a/../b;c\\d/.");
    try expectPath("/password/./reset", "/password/./reset");
}

test "an escape nested 100,000 times is decoded, in one pass" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const twos: [100_000][2]u8 = @splat("25".*);
    const nest: []const u8 = @ptrCast(&twos);
    const url = try std.mem.concat(arena, u8, &.{ "/password%", nest, "2Freset/TOKEN" });
    try testing.expectEqualStrings("/password/reset/-", try redact(arena, url));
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
