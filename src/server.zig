//! HTTP glue: the dusty server, routing, request -> handler -> response.
//! Generic over the DB type so it runs against fake_db in tests and the dev
//! server, and against db/mysql.zig in production.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const dusty = @import("dusty");
const access = @import("access.zig");
const audit = @import("audit.zig");
const clock = @import("clock.zig");
const conn_guard = @import("conn_guard.zig");
const Config = @import("config.zig").Config;
const debounce_mod = @import("debounce.zig");
const download = @import("download.zig");
const forms = @import("web/forms.zig");
const GuardIo = @import("guard_io.zig").GuardIo;
const json = @import("json.zig");
const multipart = @import("multipart.zig");
const names = @import("names.zig");
const proxy = @import("proxy.zig");
const ui = @import("web/ui.zig");
const upload = @import("upload.zig");
const upload_limit = @import("upload_limit.zig");

const log = std.log.scoped(.zup);

/// Slack on top of PER_UPLOAD_LIMIT for multipart framing and the other parts.
pub const body_overhead: u64 = 64 * 1024;
/// Header lines a request may have. dusty holds the response's in as many.
const max_header_count = 100;

pub fn App(comptime Db: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        io: Io,
        cfg: *const Config,
        db: *Db,
        root: Io.Dir,
        debounce: *debounce_mod.ViewDebounce,
        /// Sessions and login limits of the web UI.
        ui: *ui.State,
        /// The process's `Io`, which puts the connection guard under the server's sockets.
        guard_io: *GuardIo,
        /// Per-source limits of the upload endpoint.
        uploads: *upload_limit.UploadLimits,
        /// Set once the warning about ignored forwarding headers is out.
        warned_untrusted_forwarding: std.atomic.Value(bool) = .init(false),
        warned_unnamed_client: std.atomic.Value(bool) = .init(false),

        /// What dusty keeps for one request, for the `access` line.
        pub const RequestContext = access.Context;

        /// Serves `address` until cancelled. `announce` is logged once the socket listens.
        /// `guard_io.watch` comes first.
        pub fn serve(self: *Self, address: Io.net.IpAddress, announce: []const u8) !void {
            var watchdog = try self.io.concurrent(conn_guard.Guard.run, .{ self.guard_io.guard.?, self.io });
            defer watchdog.cancel(self.io) catch {};
            var writer = try self.io.concurrent(conn_guard.Guard.runWriter, .{ self.guard_io.guard.?, self.io });
            defer writer.cancel(self.io) catch {};

            var server = dusty.Server(Self).init(self.gpa, self.io, .{
                .listeners = &.{.{ .address = .{ .ip = address } }},
                // The connection guard has the deadlines and the caps.
                .timeout = .{ .request = null, .keepalive = null },
                .max_connections = null,
                // max_body_size 0: a body a handler did not read is never discarded to keep the
                // connection, it is closed (issue #28). The body readers are not limited by it.
                // keep_buffers_between_requests off: a connection waiting for its next request gives
                // its buffers back, so they grow with the requests being served, not with the
                // connections held open (dusty never shrinks the pool they come from).
                .request = .{ .decompress = false, .max_header_count = max_header_count, .max_body_size = 0, .keep_buffers_between_requests = false },
            }, self);
            defer server.deinit();
            // Before the routes: a route takes the router's middlewares when it is added.
            const middlewares = [_]dusty.Middleware(Self){
                try server.middleware(access.Middleware, .{ .io = self.io, .enabled = self.cfg.access_log, .guard_io = self.guard_io }),
            };
            server.router.middlewares = &middlewares;
            // Every method and every path: the routing is `route`.
            server.router.any("/", handler);
            server.router.any("/*path", handler);

            var announcer = try self.io.concurrent(announceWhenReady, .{ &server.ready, self.io, announce });
            defer announcer.cancel(self.io) catch {};
            try server.run();
        }

        fn announceWhenReady(ready: *Io.Event, io: Io, text: []const u8) Io.Cancelable!void {
            try ready.wait(io);
            log.info("{s}", .{text});
        }

        /// The one function dusty calls. It never returns an error: for one that reaches dusty it
        /// logs the URL, `?key=` and all.
        fn handler(self: *Self, req: *dusty.Request, res: *dusty.Response) !void {
            const socket = res.conn.stream.socket.handle;
            defer self.guard_io.requestDone(socket);
            self.route(req, res, socket) catch |err| self.fail(res, socket, err);
        }

        /// A request that failed with nothing sent yet: a 500, and the connection is closed.
        fn fail(self: *Self, res: *dusty.Response, socket: Io.net.Socket.Handle, err: anyerror) void {
            if (self.guard_io.wasCut(socket)) {
                log.debug("request failed on a connection that was cut: {s}", .{@errorName(err)});
            } else log.err("request failed: {s}", .{@errorName(err)});
            if (res.file) |f| f.handle.close(self.io);
            res.file = null;
            res.headers.len = 0;
            res.keepalive = false;
            res.status = statusOf(.internal_server_error);
            res.body = "Internal Server Error\n";
        }

        fn route(self: *Self, req: *dusty.Request, res: *dusty.Response, socket: Io.net.Socket.Handle) !void {
            const headers = try self.copyHeaders(res.arena, req, res.conn.stream.socket.address);
            req.ctx(Self).ip = headers.client_ip;
            const method = methodOf(req.method) orelse return refuse(res, .bad_request, "Bad Request\n");
            // The path as it was sent: `req.path` is decoded.
            const q = std.mem.indexOfScalar(u8, req.url, '?');
            const path = if (q) |i| req.url[0..i] else req.url;
            const query = if (q) |i| req.url[i + 1 ..] else "";
            const host = hostOnly(headers.host);
            const own_host = std.ascii.eqlIgnoreCase(host, self.cfg.upload_host);

            if (!self.guard_io.claim(socket, headers.client_ip)) {
                // The guard's warning cannot tell this apart from one busy client.
                if (headers.client_unnamed and !self.warned_unnamed_client.swap(true, .monotonic)) {
                    log.warn("refused by MAX_REQUESTS_PER_IP with no client address in {s} from the trusted proxy: every visitor counts as one (logged once)", .{self.cfg.client_ip_header});
                }
                return tooManyRequests(res, method == .POST and std.mem.eql(u8, path, "/api/upload"));
            }

            if (method == .POST and std.mem.eql(u8, path, "/api/upload")) {
                return self.handleUpload(req, res, headers, query, socket);
            }
            if (own_host and ui.matches(self.cfg, path)) return self.handleUi(req, res, headers, method, path, query, socket);
            if ((method == .GET or method == .HEAD) and path.len > 1 and path[0] == '/' and own_host) {
                return self.handleDownload(res, headers, path[1..]);
            }
            res.status = statusOf(.not_found);
            res.body = "Not Found\n";
        }

        const Headers = struct {
            host: []const u8 = "",
            /// Only set when the peer is a trusted proxy.
            forwarded_proto: ?[]const u8 = null,
            /// The client address (view counter, logs), see proxy.clientAddress.
            client_ip: []const u8 = proxy.unknown,
            /// A trusted proxy whose header named no client: `client_ip` is the proxy's own address.
            client_unnamed: bool = false,
            content_type: ?[]const u8 = null,
            range: ?[]const u8 = null,
            cookie: ?[]const u8 = null,
            origin: ?[]const u8 = null,
            if_none_match: ?[]const u8 = null,
        };

        /// The strings point into the request's buffer, which holds them until the next request.
        fn copyHeaders(self: *Self, arena: std.mem.Allocator, req: *dusty.Request, peer: Io.net.IpAddress) !Headers {
            var h: Headers = .{};
            const trusted = proxy.peerIsTrusted(self.cfg.trusted_proxies, peer);
            // The lines of the client address header, joined into one list (RFC 9110 5.3). Appending to one
            // buffer keeps the memory linear in the header size, however many lines the peer sends.
            var ip_lines: std.ArrayList(u8) = .empty;
            var ip_seen = false;
            // Cookie lines are one list too: the UI must see them all, or a second line could hide
            // a duplicate of the session cookie.
            var cookie_lines: std.ArrayList(u8) = .empty;
            var cookie_seen = false;
            // A forwarding header from a peer that is not trusted: often a proxy TRUSTED_PROXIES misses.
            var forwarding_ignored = false;
            var it = req.headers.iterator();
            while (it.next()) |hd| {
                if (std.ascii.eqlIgnoreCase(hd.key, "host")) h.host = hd.value;
                if (!trusted and (std.ascii.eqlIgnoreCase(hd.key, "x-forwarded-proto") or
                    std.ascii.eqlIgnoreCase(hd.key, "x-forwarded-for") or
                    std.ascii.eqlIgnoreCase(hd.key, self.cfg.client_ip_header))) forwarding_ignored = true;
                if (trusted and std.ascii.eqlIgnoreCase(hd.key, "x-forwarded-proto")) h.forwarded_proto = hd.value;
                if (trusted and std.ascii.eqlIgnoreCase(hd.key, self.cfg.client_ip_header)) {
                    if (ip_seen) try ip_lines.appendSlice(arena, ", ");
                    try ip_lines.appendSlice(arena, hd.value);
                    ip_seen = true;
                }
                if (std.ascii.eqlIgnoreCase(hd.key, "content-type")) h.content_type = hd.value;
                if (std.ascii.eqlIgnoreCase(hd.key, "range")) h.range = hd.value;
                if (std.ascii.eqlIgnoreCase(hd.key, "cookie")) {
                    if (cookie_seen) try cookie_lines.appendSlice(arena, "; ");
                    try cookie_lines.appendSlice(arena, hd.value);
                    cookie_seen = true;
                }
                if (std.ascii.eqlIgnoreCase(hd.key, "origin")) h.origin = hd.value;
                if (std.ascii.eqlIgnoreCase(hd.key, "if-none-match")) h.if_none_match = hd.value;
            }
            if (cookie_seen) h.cookie = cookie_lines.items;
            h.client_ip = try proxy.clientAddress(arena, self.cfg.trusted_proxies, peer, self.cfg.client_ip_header, if (ip_seen) ip_lines.items else null);
            if (trusted) {
                const own = try proxy.clientAddress(arena, self.cfg.trusted_proxies, peer, self.cfg.client_ip_header, null);
                h.client_unnamed = std.mem.eql(u8, h.client_ip, own);
            }
            // Nothing else shows the mistake: sign-in works, but everyone is one source to the login limit.
            // Once, because anyone who reaches zup directly can send these headers.
            if (forwarding_ignored and !self.warned_untrusted_forwarding.swap(true, .monotonic)) {
                log.warn("ignoring forwarding headers from {s}, which is not in TRUSTED_PROXIES: if that is your reverse proxy, every visitor counts as this one address (logged once)", .{h.client_ip});
            }
            return h;
        }

        /// The web UI (spec 2a). The POST body is read here, bounded; the decisions are `ui.Ui.handle`'s.
        fn handleUi(self: *Self, req: *dusty.Request, res: *dusty.Response, headers: Headers, method: http.Method, path: []const u8, query: []const u8, socket: Io.net.Socket.Handle) !void {
            const arena = res.arena;
            var body: []const u8 = "";
            if (method == .POST) {
                if (req.content_length) |len| if (len > forms.max_body) return refuse(res, .payload_too_large, "Payload Too Large\n");
                var buf: [4096]u8 = undefined;
                self.guard_io.bodyStarts(socket);
                var reader = try req.reader(&buf);
                body = reader.interface.allocRemaining(arena, .limited(forms.max_body)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.StreamTooLong => return refuse(res, .payload_too_large, "Payload Too Large\n"),
                    error.ReadFailed => return refuse(res, .bad_request, "Bad Request\n"),
                };
            }

            const handler_ui: ui.Ui(Db) = .{ .cfg = self.cfg, .db = self.db, .io = self.io, .state = self.ui, .root = self.root };
            const now_ms: i64 = Io.Timestamp.now(self.io, .real).toMilliseconds();
            const resp = handler_ui.handle(arena, .{
                .method = method,
                .path = path,
                .query = query,
                .host = headers.host,
                .origin = headers.origin,
                .cookie = headers.cookie,
                .if_none_match = headers.if_none_match,
                .body = body,
                .client_ip = headers.client_ip,
                .secure = if (headers.forwarded_proto) |p| std.ascii.eqlIgnoreCase(p, "https") else false,
            }, now_ms) catch |err| {
                if (isDbUnavailable(err)) {
                    log.err("ui request failed, database unavailable: {s}", .{@errorName(err)});
                    return refuse(res, .service_unavailable, "Service Unavailable\n");
                }
                log.err("ui request failed: {s}", .{@errorName(err)});
                return refuse(res, .internal_server_error, "Internal Server Error\n");
            };
            var hbuf: [ui.Response.max_headers]http.Header = undefined;
            for (resp.headers(&hbuf)) |hd| try addHeader(res, hd.name, hd.value);
            req.ctx(Self).user = resp.user;
            res.status = statusOf(resp.status);
            res.body = resp.body;
        }

        fn handleUpload(self: *Self, req: *dusty.Request, res: *dusty.Response, headers: Headers, query: []const u8, socket: Io.net.Socket.Handle) !void {
            const arena = res.arena;
            // Never reuse the connection after an upload, success included: the multipart parser
            // stops at the closing boundary, and whatever follows it must not be read as a request.
            res.keepalive = false;
            try addHeader(res, "content-type", "application/json");
            const now_ms = Io.Timestamp.now(self.io, .awake).toMilliseconds();
            const source = switch (self.uploads.begin(self.io, now_ms, headers.client_ip)) {
                .ok => |key| key,
                .retry_after => |seconds| {
                    self.ui.audit.record(.{ .event = .upload_refused, .reason = .rate_limited, .ip = headers.client_ip });
                    try addHeader(res, "retry-after", try std.fmt.allocPrint(arena, "{d}", .{seconds}));
                    return reply(res, .too_many_requests, try json.errorArray(arena, "Too Many Requests"));
                },
            };
            var status: u16 = 400;
            defer self.uploads.end(self.io, source, status);
            const content_type = headers.content_type orelse "";
            const boundary = multipart.boundaryFromContentType(content_type) orelse {
                return reply(res, .bad_request, try json.errorArray(arena, "You didn't supply a file to upload."));
            };

            const max_body = self.cfg.per_upload_limit +| body_overhead;
            if (req.content_length) |len| if (len > max_body) {
                return reply(res, .payload_too_large, try json.errorArray(arena, try upload.limitMessage(arena, "This file exceeds the max upload size of ", self.cfg.per_upload_limit, ".")));
            };

            const query_key = queryParam(query, "key");
            const scheme = if (headers.forwarded_proto) |p| (if (std.ascii.eqlIgnoreCase(p, "https")) "https" else "http") else "http";
            var now_buf: [19]u8 = undefined;
            const now = try arena.dupe(u8, clock.formatUtc(&now_buf, @intCast(Io.Timestamp.now(self.io, .real).toSeconds())));

            self.guard_io.bodyStarts(socket);
            var body_buf: [8 * 1024]u8 = undefined;
            var body = try req.reader(&body_buf);
            var limit_buf: [8 * 1024]u8 = undefined;
            var limited = body.interface.limited(.limited64(max_body), &limit_buf);
            var parser = multipart.Parser.init(&limited.interface, boundary, .{});

            const account = &req.ctx(Self).user;
            const result = upload.handle(arena, self.io, self.io, self.cfg, self.db, self.root, &parser, .{
                .query_key = query_key,
                .host = headers.host,
                .scheme = scheme,
                .now = now,
            }, account) catch |err| blk: {
                if (isMalformedBody(err)) {
                    break :blk upload.Reply{ .status = 400, .body = try json.errorArray(arena, "The file you're trying to upload isn't a valid form upload.") };
                }
                if (isDbUnavailable(err)) {
                    log.err("upload failed, database unavailable: {s}", .{@errorName(err)});
                    break :blk upload.Reply{ .status = 503, .body = try json.errorArray(arena, "Service Unavailable") };
                }
                if (self.guard_io.wasCut(socket)) {
                    log.debug("upload on a connection that was cut: {s}", .{@errorName(err)});
                } else log.err("upload failed: {s}", .{@errorName(err)});
                break :blk upload.Reply{ .status = 500, .body = try json.errorArray(arena, "Internal Server Error") };
            };
            status = result.status;
            if (audit.ofUpload(account.*, result.refused, result.file, headers.client_ip)) |r| self.ui.audit.record(r);
            reply(res, @fromBackingInt(@intCast(result.status)), result.body);
        }

        fn handleDownload(self: *Self, res: *dusty.Response, headers: Headers, name: []const u8) !void {
            const arena = res.arena;
            const plan = download.resolve(arena, self.io, self.db, self.root, name) catch |err| {
                if (!isDbUnavailable(err)) return respondServerError(res, err);
                log.err("download failed, database unavailable: {s}", .{@errorName(err)});
                res.keepalive = false;
                return reply(res, .service_unavailable, "Service Unavailable\n");
            };
            const found = switch (plan) {
                .not_found => return reply(res, .not_found, "Not Found\n"),
                .found => |f| f,
            };

            const ip = headers.client_ip;
            const now_ms: i64 = Io.Timestamp.now(self.io, .real).toMilliseconds();
            // Not the owner looking at their own file (spec 2a, section 11).
            const owner_viewing = self.ui.ownerIsViewing(self.io, now_ms, headers.cookie, found.user_id);
            if (!owner_viewing and self.debounce.shouldCount(self.io, now_ms, ip, found.name)) {
                self.db.incrementViews(found.upload_id) catch |err| log.warn("view counter failed: {s}", .{@errorName(err)});
            }

            const prepared = download.prepare(arena, self.cfg, found) catch |err| return respondServerError(res, err);
            const all = [_]http.Header{
                .{ .name = "content-disposition", .value = prepared.content_disposition },
                .{ .name = "x-content-type-options", .value = "nosniff" },
                .{ .name = "content-security-policy", .value = "sandbox" },
            };
            const common: []const http.Header = all[0..if (download.sandboxed(found.name)) all.len else all.len - 1];
            switch (prepared.body) {
                .x_accel => |p| try proxyResponse(res, common, "x-accel-redirect", p, found.name),
                .x_sendfile => |p| try proxyResponse(res, common, "x-sendfile", p, found.name),
                .direct => |content_type| try self.sendDirect(res, found.rel_path, content_type, common, headers.range),
            }
        }

        /// The headers for the proxy-served modes. Content-Type is sent only when
        /// the file must be forced to text/plain; otherwise the proxy decides.
        fn proxyResponse(res: *dusty.Response, common: []const http.Header, accel_name: []const u8, accel_value: []const u8, name: []const u8) !void {
            for (common) |h| try addHeader(res, h.name, h.value);
            try addHeader(res, accel_name, accel_value);
            if (forcedPlainType(name)) |ct| try addHeader(res, "content-type", ct);
        }

        /// The file itself. dusty sends it, and closes it, after the handler returns; one that has
        /// shrunk by then cannot fill the length promised, and the connection is closed.
        fn sendDirect(self: *Self, res: *dusty.Response, rel_path: []const u8, content_type: []const u8, common: []const http.Header, range_header: ?[]const u8) !void {
            const arena = res.arena;
            var f = self.root.openFile(self.io, rel_path, .{}) catch |err| return respondServerError(res, err);
            var handed_over = false;
            defer if (!handed_over) f.close(self.io);
            const size = f.length(self.io) catch |err| return respondServerError(res, err);

            const range = download.parseRange(range_header, size) catch {
                try addHeader(res, "content-range", try std.fmt.allocPrint(arena, "bytes */{d}", .{size}));
                res.status = statusOf(.range_not_satisfiable);
                return;
            };
            var start: u64 = 0;
            var len: u64 = size;
            if (range) |r| {
                start = r.start;
                len = r.end_inclusive - r.start + 1;
            }
            const length = std.math.cast(usize, len) orelse return respondServerError(res, error.FileTooBig);

            for (common) |h| try addHeader(res, h.name, h.value);
            try addHeader(res, "content-type", content_type);
            try addHeader(res, "accept-ranges", "bytes");
            if (range) |r| {
                res.status = statusOf(.partial_content);
                try addHeader(res, "content-range", try std.fmt.allocPrint(arena, "bytes {d}-{d}/{d}", .{ r.start, r.end_inclusive, size }));
            }
            // By hand: HEAD sends no body and has to say the same length.
            try addHeader(res, "content-length", try std.fmt.allocPrint(arena, "{d}", .{len}));
            res.file = .{ .handle = f, .offset = start, .size = length };
            handed_over = true;
        }
    };
}

fn statusOf(status: http.Status) dusty.Status {
    return @fromBackingInt(@intCast(@backingInt(status)));
}

/// The methods std knows, or null.
fn methodOf(method: dusty.Method) ?http.Method {
    return switch (method) {
        .get => .GET,
        .head => .HEAD,
        .post => .POST,
        .put => .PUT,
        .delete => .DELETE,
        .connect => .CONNECT,
        .options => .OPTIONS,
        .trace => .TRACE,
        .patch => .PATCH,
        .query => .QUERY,
        else => null,
    };
}

/// A line break or a NUL in a value would end the header and start another of the peer's choosing.
fn headerValueOk(value: []const u8) bool {
    return std.mem.indexOfAny(u8, value, "\r\n\x00") == null;
}

/// Appends a header line; dusty's `add` checks nothing. `value` must live until the response is out.
fn addHeader(res: *dusty.Response, name: []const u8, value: []const u8) !void {
    if (!headerValueOk(value)) return error.InvalidHeaderValue;
    try res.headers.add(name, value);
}

fn reply(res: *dusty.Response, status: http.Status, body: []const u8) void {
    res.status = statusOf(status);
    res.body = body;
}

/// A plain-text refusal of a request whose body may be unread: the connection is closed.
fn refuse(res: *dusty.Response, status: http.Status, text: []const u8) !void {
    res.keepalive = false;
    try addHeader(res, "content-type", "text/plain; charset=utf-8");
    try addHeader(res, "x-content-type-options", "nosniff");
    try addHeader(res, "cache-control", "no-store");
    reply(res, status, text);
}

/// One client behind the proxy has MAX_REQUESTS_PER_IP requests in flight. The body, if any, is not read: the
/// connection is closed.
fn tooManyRequests(res: *dusty.Response, api: bool) !void {
    try addHeader(res, "retry-after", "5");
    if (!api) return refuse(res, .too_many_requests, "Too Many Requests\n");
    res.keepalive = false;
    try addHeader(res, "content-type", "application/json");
    reply(res, .too_many_requests, "[\"Too Many Requests\"]");
}

/// Generic 500 for faults hit while preparing a download. Only the error name
/// is logged (never the key, query or host). The connection is closed.
fn respondServerError(res: *dusty.Response, err: anyerror) void {
    log.err("download failed: {s}", .{@errorName(err)});
    res.keepalive = false;
    reply(res, .internal_server_error, "Internal Server Error\n");
}

/// Markup, SVG and JavaScript must never be served as active content. For
/// those (anything direct mode forces to text/plain) returns the Content-Type
/// to send in the proxy modes; null leaves the decision to the proxy.
fn forcedPlainType(name: []const u8) ?[]const u8 {
    const ct = download.contentTypeFor(names.extensionOf(name));
    return if (std.mem.startsWith(u8, ct, "text/plain")) ct else null;
}

test "forcedPlainType forces text/plain only for texty extensions" {
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", forcedPlainType("abc.html").?);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", forcedPlainType("abc.svg").?);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", forcedPlainType("abc.js").?);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", forcedPlainType("abc.HTML").?);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", forcedPlainType("abc.SvG").?);
    try std.testing.expect(forcedPlainType("abc.png") == null);
    try std.testing.expect(forcedPlainType("abc") == null);
}

/// Errors that mean "the client sent a broken body" (as opposed to a server fault).
fn isMalformedBody(err: anyerror) bool {
    return err == error.MalformedMultipart or err == error.HeaderTooLarge or
        err == error.TooManyParts or err == error.EndOfStream or err == error.ReadFailed;
}

/// The database could not be reached even after the one reconnect attempt:
/// the client should retry later (503), it is not an application bug (500).
fn isDbUnavailable(err: anyerror) bool {
    return err == error.ConnectionLost or err == error.ConnectFailed;
}

test "database outages are 503, everything else is not" {
    try std.testing.expect(isDbUnavailable(error.ConnectionLost));
    try std.testing.expect(isDbUnavailable(error.ConnectFailed));
    try std.testing.expect(!isDbUnavailable(error.QueryFailed));
    try std.testing.expect(!isDbUnavailable(error.OutOfMemory));
    try std.testing.expect(!isMalformedBody(error.ConnectionLost));
}

fn hostOnly(host_header: []const u8) []const u8 {
    if (host_header.len > 0 and host_header[0] == '[') {
        const end = std.mem.indexOfScalar(u8, host_header, ']') orelse return host_header;
        return host_header[0 .. end + 1];
    }
    const colon = std.mem.lastIndexOfScalar(u8, host_header, ':') orelse return host_header;
    return host_header[0..colon];
}

fn queryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
    }
    return null;
}

test "hostOnly strips ports" {
    try std.testing.expectEqualStrings("a.example.com", hostOnly("a.example.com:8443"));
    try std.testing.expectEqualStrings("a.example.com", hostOnly("a.example.com"));
    try std.testing.expectEqualStrings("[::1]", hostOnly("[::1]:80"));
}

test "queryParam" {
    try std.testing.expectEqualStrings("K1", queryParam("a=1&key=K1", "key").?);
    try std.testing.expect(queryParam("a=1", "key") == null);
}

test "a header value cannot end its line" {
    try std.testing.expect(headerValueOk("attachment; filename=\"a b.png\""));
    try std.testing.expect(!headerValueOk("a\r\nset-cookie: x=1"));
    try std.testing.expect(!headerValueOk("a\nb"));
    try std.testing.expect(!headerValueOk("a\rb"));
    try std.testing.expect(!headerValueOk("a\x00b"));
}

test "statuses and methods cross over to dusty's" {
    for ([_]http.Status{ .ok, .partial_content, .moved_permanently, .see_other, .not_modified, .bad_request, .forbidden, .not_found, .method_not_allowed, .payload_too_large, .range_not_satisfiable, .too_many_requests, .internal_server_error, .service_unavailable }) |status| {
        try std.testing.expectEqual(@as(u32, @backingInt(status)), @as(u32, @backingInt(statusOf(status))));
    }
    try std.testing.expectEqual(http.Method.HEAD, methodOf(.head).?);
    try std.testing.expect(methodOf(.propfind) == null);
}
