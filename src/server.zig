//! HTTP glue: accept loop, routing, request -> handler -> response.
//! Generic over the DB type so it runs against fake_db in tests and the dev
//! server, and against db/mysql.zig in production.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const clock = @import("clock.zig");
const conn_guard = @import("conn_guard.zig");
const Config = @import("config.zig").Config;
const debounce_mod = @import("debounce.zig");
const download = @import("download.zig");
const forms = @import("web/forms.zig");
const json = @import("json.zig");
const multipart = @import("multipart.zig");
const names = @import("names.zig");
const proxy = @import("proxy.zig");
const throttle = @import("web/throttle.zig");
const ui = @import("web/ui.zig");
const upload = @import("upload.zig");
const upload_limit = @import("upload_limit.zig");

const log = std.log.scoped(.zup);

/// Slack on top of PER_UPLOAD_LIMIT for multipart framing and the other parts.
pub const body_overhead: u64 = 64 * 1024;
const read_buffer_len = 16 * 1024;
const write_buffer_len = 8 * 1024;
/// Pause after an accept error other than cancellation.
const accept_backoff: Io.Duration = .fromMilliseconds(100);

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
        /// Caps and deadlines of the connections.
        guard: *conn_guard.Guard,
        /// Per-source limits of the upload endpoint.
        uploads: *upload_limit.UploadLimits,
        /// Set once the warning about ignored forwarding headers is out.
        warned_untrusted_forwarding: std.atomic.Value(bool) = .init(false),

        /// Accepts connections until cancelled. Each connection runs in its
        /// own `Io.Group` task (a thread under the default Threaded backend).
        pub fn serve(self: *Self, listener: *Io.net.Server) void {
            var group: Io.Group = .init;
            defer group.cancel(self.io);
            group.concurrent(self.io, watch, .{self}) catch |err| {
                log.err("cannot start the connection watchdog: {s}", .{@errorName(err)});
                return;
            };
            while (true) {
                const stream = listener.accept(self.io) catch |err| switch (err) {
                    error.Canceled, error.SocketNotListening => return,
                    else => {
                        // EMFILE/ENFILE/ENOMEM persist until something is released:
                        // back off instead of spinning at 100% CPU.
                        log.warn("accept failed: {s}", .{@errorName(err)});
                        self.io.sleep(accept_backoff, .awake) catch return;
                        continue;
                    },
                };
                const now_ms = Io.Timestamp.now(self.io, .awake).toMilliseconds();
                const conn = self.guard.admit(self.io, now_ms, stream, self.sourceOf(stream.socket.address)) orelse {
                    stream.close(self.io);
                    continue;
                };
                group.concurrent(self.io, connection, .{ self, stream, conn }) catch {
                    self.guard.release(self.io, conn);
                    stream.close(self.io);
                };
            }
        }

        fn watch(self: *Self) Io.Cancelable!void {
            return self.guard.run(self.io);
        }

        /// The per-source key of a connection, null for a trusted proxy.
        fn sourceOf(self: *Self, peer: Io.net.IpAddress) ?throttle.Key {
            if (proxy.peerIsTrusted(self.cfg.trusted_proxies, peer)) return null;
            var buf: [256]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buf);
            const text = proxy.clientAddress(fba.allocator(), self.cfg.trusted_proxies, peer, self.cfg.client_ip_header, null) catch proxy.unknown;
            return throttle.sourceKey(text);
        }

        fn connection(self: *Self, stream: Io.net.Stream, conn: *conn_guard.Conn) Io.Cancelable!void {
            defer stream.close(self.io);
            // Before the close (deferred calls run last first): the watchdog must never shut down a reused number.
            defer self.guard.release(self.io, conn);
            var rbuf: [read_buffer_len]u8 = undefined;
            var wbuf: [write_buffer_len]u8 = undefined;
            const peer: ?Io.net.IpAddress = stream.socket.address;
            var sr: conn_guard.Reader = undefined;
            sr.init(stream, self.io, &rbuf, self.guard, conn);
            var sw: conn_guard.Writer = undefined;
            sw.init(stream, self.io, &wbuf, self.guard, conn);
            var server = http.Server.init(&sr.inner.interface, &sw.inner.interface);
            while (true) {
                var req = server.receiveHead() catch return;
                // Read before the body reader is created (it invalidates req.head).
                const client_keep_alive = req.head.keep_alive;
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const keep = self.handle(arena_state.allocator(), &req, peer, conn) catch |err| {
                    if (self.guard.wasCut(self.io, conn)) {
                        log.debug("request failed on a connection that was cut: {s}", .{@errorName(err)});
                    } else log.err("request failed: {s}", .{@errorName(err)});
                    return;
                };
                if (!keep or !client_keep_alive) return;
                self.guard.requestDone(self.io, conn);
            }
        }

        const Headers = struct {
            host: []const u8 = "",
            /// Only set when the peer is a trusted proxy.
            forwarded_proto: ?[]const u8 = null,
            /// The client address (view counter, logs), see proxy.clientAddress.
            client_ip: []const u8 = proxy.unknown,
            range: ?[]const u8 = null,
            cookie: ?[]const u8 = null,
            origin: ?[]const u8 = null,
            if_none_match: ?[]const u8 = null,
        };

        fn copyHeaders(self: *Self, arena: std.mem.Allocator, req: *http.Server.Request, peer: ?Io.net.IpAddress) !Headers {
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
            var it = req.iterateHeaders();
            while (it.next()) |hd| {
                if (std.ascii.eqlIgnoreCase(hd.name, "host")) h.host = try arena.dupe(u8, hd.value);
                if (!trusted and (std.ascii.eqlIgnoreCase(hd.name, "x-forwarded-proto") or
                    std.ascii.eqlIgnoreCase(hd.name, "x-forwarded-for") or
                    std.ascii.eqlIgnoreCase(hd.name, self.cfg.client_ip_header))) forwarding_ignored = true;
                if (trusted and std.ascii.eqlIgnoreCase(hd.name, "x-forwarded-proto")) h.forwarded_proto = try arena.dupe(u8, hd.value);
                if (trusted and std.ascii.eqlIgnoreCase(hd.name, self.cfg.client_ip_header)) {
                    if (ip_seen) try ip_lines.appendSlice(arena, ", ");
                    try ip_lines.appendSlice(arena, hd.value);
                    ip_seen = true;
                }
                if (std.ascii.eqlIgnoreCase(hd.name, "range")) h.range = try arena.dupe(u8, hd.value);
                if (std.ascii.eqlIgnoreCase(hd.name, "cookie")) {
                    if (cookie_seen) try cookie_lines.appendSlice(arena, "; ");
                    try cookie_lines.appendSlice(arena, hd.value);
                    cookie_seen = true;
                }
                if (std.ascii.eqlIgnoreCase(hd.name, "origin")) h.origin = try arena.dupe(u8, hd.value);
                if (std.ascii.eqlIgnoreCase(hd.name, "if-none-match")) h.if_none_match = try arena.dupe(u8, hd.value);
            }
            if (cookie_seen) h.cookie = cookie_lines.items;
            h.client_ip = try proxy.clientAddress(arena, self.cfg.trusted_proxies, peer, self.cfg.client_ip_header, if (ip_seen) ip_lines.items else null);
            // Nothing else shows the mistake: sign-in works, but everyone is one source to the login limit.
            // Once, because anyone who reaches zup directly can send these headers.
            if (forwarding_ignored and !self.warned_untrusted_forwarding.swap(true, .monotonic)) {
                log.warn("ignoring forwarding headers from {s}, which is not in TRUSTED_PROXIES: if that is your reverse proxy, every visitor counts as this one address (logged once)", .{h.client_ip});
            }
            return h;
        }

        /// Returns whether the connection may be reused.
        fn handle(self: *Self, arena: std.mem.Allocator, req: *http.Server.Request, peer: ?Io.net.IpAddress, conn: *conn_guard.Conn) !bool {
            // std fails every response to a request with an Expect it does not know, which would
            // drop the connection unanswered. Checked here, before any route responds.
            if (req.head.expect) |expect| {
                if (!std.ascii.eqlIgnoreCase(expect, "100-continue")) {
                    req.head.expect = null;
                    try req.respond("Expectation Failed\n", .{ .status = .expectation_failed, .keep_alive = false });
                    return false;
                }
                req.head.expect = "100-continue"; // std compares it case-sensitively
            }
            const headers = try self.copyHeaders(arena, req, peer);
            const target = try arena.dupe(u8, req.head.target);
            const q = std.mem.indexOfScalar(u8, target, '?');
            const path = if (q) |i| target[0..i] else target;
            const query = if (q) |i| target[i + 1 ..] else "";
            const host = hostOnly(headers.host);
            const on_ui = ui.matches(self.cfg, path) and std.ascii.eqlIgnoreCase(host, self.cfg.upload_host);

            // Only a form post to the web UI is read to its end and kept (an upload reads its own and always closes).
            // Before it keeps a connection std.http.Server discards what is left of a body, and panics when that body
            // ends early (issue #28). So any other request with a body is answered and closed: nothing of the body is
            // discarded, and none of it is read as the next request.
            const declares_body = req.head.transfer_encoding != .none or (req.head.content_length orelse 0) != 0;
            const unread_body = declares_body and !(on_ui and req.head.method == .POST);
            if (unread_body) req.head.keep_alive = false;

            if (req.head.method == .POST and std.mem.eql(u8, path, "/api/upload")) {
                return self.handleUpload(arena, req, headers, query, conn);
            }
            const keep = route: {
                if (on_ui) break :route try self.handleUi(arena, req, headers, path, query, conn);
                if ((req.head.method == .GET or req.head.method == .HEAD) and
                    path.len > 1 and path[0] == '/' and std.ascii.eqlIgnoreCase(host, self.cfg.upload_host))
                {
                    break :route try self.handleDownload(arena, req, headers, path[1..]);
                }
                try req.respond("Not Found\n", .{ .status = .not_found });
                break :route true;
            };
            return keep and !unread_body;
        }

        /// The web UI (spec 2a). The POST body is read here, bounded; the decisions are `ui.Ui.handle`'s.
        fn handleUi(self: *Self, arena: std.mem.Allocator, req: *http.Server.Request, headers: Headers, path: []const u8, query: []const u8, conn: *conn_guard.Conn) !bool {
            const method = req.head.method;
            // Read what is needed from `head` first: creating the body reader invalidates its strings.
            const content_length = req.head.content_length;
            const has_body = (content_length orelse 0) > 0 or req.head.transfer_encoding != .none;
            const expect_continue = req.head.expect != null;

            var body: []const u8 = "";
            if (method == .POST) {
                if (content_length) |len| if (len > forms.max_body) return uiRefuse(req, .payload_too_large, "Payload Too Large\n");
                var buf: [4096]u8 = undefined;
                self.guard.bodyStarts(self.io, conn, Io.Timestamp.now(self.io, .awake).toMilliseconds());
                const reader = if (expect_continue) try req.readerExpectContinue(&buf) else req.readerExpectNone(&buf);
                body = reader.allocRemaining(arena, .limited(forms.max_body)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.StreamTooLong => return uiRefuse(req, .payload_too_large, "Payload Too Large\n"),
                    error.ReadFailed => return uiRefuse(req, .bad_request, "Bad Request\n"),
                };
            }
            // An unread body (a GET that carries one) must not be taken for the next request.
            const body_consumed = method == .POST or !has_body;

            const handler: ui.Ui(Db) = .{ .cfg = self.cfg, .db = self.db, .io = self.io, .state = self.ui, .root = self.root };
            const now_ms: i64 = Io.Timestamp.now(self.io, .real).toMilliseconds();
            const resp = handler.handle(arena, .{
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
                    return uiRefuse(req, .service_unavailable, "Service Unavailable\n");
                }
                log.err("ui request failed: {s}", .{@errorName(err)});
                return uiRefuse(req, .internal_server_error, "Internal Server Error\n");
            };
            var hbuf: [ui.Response.max_headers]http.Header = undefined;
            try req.respond(resp.body, .{ .status = resp.status, .extra_headers = resp.headers(&hbuf), .keep_alive = body_consumed });
            return body_consumed;
        }

        fn handleUpload(self: *Self, arena: std.mem.Allocator, req: *http.Server.Request, headers: Headers, query: []const u8, conn: *conn_guard.Conn) !bool {
            const json_header = [_]http.Header{.{ .name = "content-type", .value = "application/json" }};
            const now_ms = Io.Timestamp.now(self.io, .awake).toMilliseconds();
            const source = switch (self.uploads.begin(self.io, now_ms, headers.client_ip)) {
                .ok => |key| key,
                .retry_after => |seconds| {
                    var buf: [16]u8 = undefined;
                    const hs = [_]http.Header{ json_header[0], .{ .name = "retry-after", .value = std.fmt.bufPrint(&buf, "{d}", .{seconds}) catch unreachable } };
                    // keep_alive = false: the body is not read.
                    try req.respond(try json.errorArray(arena, "Too Many Requests"), .{ .status = .too_many_requests, .extra_headers = &hs, .keep_alive = false });
                    return false;
                },
            };
            var status: u16 = 400;
            defer self.uploads.end(self.io, source, status);
            const boundary = if (req.head.content_type) |ct| multipart.boundaryFromContentType(ct) else null;
            if (boundary == null) {
                // keep_alive = false: respond() would otherwise drain an unbounded body.
                try req.respond(try json.errorArray(arena, "You didn't supply a file to upload."), .{ .status = .bad_request, .extra_headers = &json_header, .keep_alive = false });
                return false;
            }
            const boundary_copy = try arena.dupe(u8, boundary.?);

            const max_body = self.cfg.per_upload_limit +| body_overhead;
            if (req.head.content_length) |len| if (len > max_body) {
                try req.respond(try json.errorArray(arena, try upload.limitMessage(arena, "This file exceeds the max upload size of ", self.cfg.per_upload_limit, ".")), .{ .status = .payload_too_large, .extra_headers = &json_header, .keep_alive = false });
                return false;
            };

            const query_key = queryParam(query, "key");
            const scheme = if (headers.forwarded_proto) |p| (if (std.ascii.eqlIgnoreCase(p, "https")) "https" else "http") else "http";
            var now_buf: [19]u8 = undefined;
            const now = try arena.dupe(u8, clock.formatUtc(&now_buf, @intCast(Io.Timestamp.now(self.io, .real).toSeconds())));
            const request_host = try arena.dupe(u8, headers.host);

            self.guard.bodyStarts(self.io, conn, Io.Timestamp.now(self.io, .awake).toMilliseconds());
            var body_buf: [8 * 1024]u8 = undefined;
            const body_reader = if (req.head.expect != null)
                try req.readerExpectContinue(&body_buf)
            else
                req.readerExpectNone(&body_buf);
            var limit_buf: [8 * 1024]u8 = undefined;
            var limited = body_reader.limited(.limited64(max_body), &limit_buf);
            var parser = multipart.Parser.init(&limited.interface, boundary_copy, .{});

            const reply = upload.handle(arena, self.io, self.io, self.cfg, self.db, self.root, &parser, .{
                .query_key = query_key,
                .host = request_host,
                .scheme = scheme,
                .now = now,
            }) catch |err| blk: {
                if (isMalformedBody(err)) {
                    break :blk upload.Reply{ .status = 400, .body = try json.errorArray(arena, "The file you're trying to upload isn't a valid form upload.") };
                }
                if (isDbUnavailable(err)) {
                    log.err("upload failed, database unavailable: {s}", .{@errorName(err)});
                    break :blk upload.Reply{ .status = 503, .body = try json.errorArray(arena, "Service Unavailable") };
                }
                if (self.guard.wasCut(self.io, conn)) {
                    log.debug("upload on a connection that was cut: {s}", .{@errorName(err)});
                } else log.err("upload failed: {s}", .{@errorName(err)});
                break :blk upload.Reply{ .status = 500, .body = try json.errorArray(arena, "Internal Server Error") };
            };
            status = reply.status;
            // Never reuse the connection after an upload, success included: the
            // multipart parser stops at the closing boundary and any epilogue or
            // trailing bytes are still unread. std's discardBody does not drain
            // them, so the next receiveHead would parse them as a new request
            // (request smuggling behind a keep-alive proxy).
            try req.respond(reply.body, .{
                .status = @fromBackingInt(@intCast(reply.status)),
                .extra_headers = &json_header,
                .keep_alive = false,
            });
            return false;
        }

        fn handleDownload(self: *Self, arena: std.mem.Allocator, req: *http.Server.Request, headers: Headers, name: []const u8) !bool {
            const plan = download.resolve(arena, self.io, self.db, self.root, name) catch |err| {
                if (!isDbUnavailable(err)) return respondServerError(req, err);
                log.err("download failed, database unavailable: {s}", .{@errorName(err)});
                try req.respond("Service Unavailable\n", .{ .status = .service_unavailable, .keep_alive = false });
                return false;
            };
            const found = switch (plan) {
                .not_found => {
                    try req.respond("Not Found\n", .{ .status = .not_found });
                    return true;
                },
                .found => |f| f,
            };

            const ip = headers.client_ip;
            const now_ms: i64 = Io.Timestamp.now(self.io, .real).toMilliseconds();
            // Not the owner looking at their own file (spec 2a, section 11).
            const owner_viewing = self.ui.ownerIsViewing(self.io, now_ms, headers.cookie, found.user_id);
            if (!owner_viewing and self.debounce.shouldCount(self.io, now_ms, ip, found.name)) {
                self.db.incrementViews(found.upload_id) catch |err| log.warn("view counter failed: {s}", .{@errorName(err)});
            }

            const prepared = download.prepare(arena, self.cfg, found) catch |err| return respondServerError(req, err);
            const all = [_]http.Header{
                .{ .name = "content-disposition", .value = prepared.content_disposition },
                .{ .name = "x-content-type-options", .value = "nosniff" },
                .{ .name = "content-security-policy", .value = "sandbox" },
            };
            const common: []const http.Header = all[0..if (download.sandboxed(found.name)) all.len else all.len - 1];
            switch (prepared.body) {
                .x_accel => |p| {
                    var buf: [5]http.Header = undefined;
                    try req.respond("", .{ .extra_headers = proxyHeaders(&buf, common, "x-accel-redirect", p, found.name) });
                },
                .x_sendfile => |p| {
                    var buf: [5]http.Header = undefined;
                    try req.respond("", .{ .extra_headers = proxyHeaders(&buf, common, "x-sendfile", p, found.name) });
                },
                .direct => |content_type| return self.sendDirect(req, found.rel_path, content_type, common, headers.range),
            }
            return true;
        }

        /// Headers for the proxy-served modes. Content-Type is sent only when
        /// the file must be forced to text/plain; otherwise the proxy decides.
        fn proxyHeaders(buf: *[5]http.Header, common: []const http.Header, accel_name: []const u8, accel_value: []const u8, name: []const u8) []const http.Header {
            var n: usize = 0;
            for (common) |h| {
                buf[n] = h;
                n += 1;
            }
            buf[n] = .{ .name = accel_name, .value = accel_value };
            n += 1;
            if (forcedPlainType(name)) |ct| {
                buf[n] = .{ .name = "content-type", .value = ct };
                n += 1;
            }
            return buf[0..n];
        }

        /// Returns whether the connection may be reused. Failures before the
        /// response headers are committed become a 500; later ones propagate
        /// (the connection is closed).
        fn sendDirect(self: *Self, req: *http.Server.Request, rel_path: []const u8, content_type: []const u8, common: []const http.Header, range_header: ?[]const u8) !bool {
            var f = self.root.openFile(self.io, rel_path, .{}) catch |err| return respondServerError(req, err);
            defer f.close(self.io);
            const size = f.length(self.io) catch |err| return respondServerError(req, err);

            const range = download.parseRange(range_header, size) catch {
                var cr: [48]u8 = undefined;
                const cr_value = std.fmt.bufPrint(&cr, "bytes */{d}", .{size}) catch |err| return respondServerError(req, err);
                const hs = [_]http.Header{.{ .name = "content-range", .value = cr_value }};
                try req.respond("", .{ .status = .range_not_satisfiable, .extra_headers = &hs });
                return true;
            };

            var fbuf: [16 * 1024]u8 = undefined;
            var fr = f.reader(self.io, &fbuf);
            var status: http.Status = .ok;
            var start: u64 = 0;
            var len: u64 = size;
            var cr_buf: [64]u8 = undefined;
            var cr_header: ?http.Header = null;
            if (range) |r| {
                status = .partial_content;
                start = r.start;
                len = r.end_inclusive - r.start + 1;
                cr_header = .{ .name = "content-range", .value = std.fmt.bufPrint(&cr_buf, "bytes {d}-{d}/{d}", .{ r.start, r.end_inclusive, size }) catch |err| return respondServerError(req, err) };
                fr.seekTo(start) catch |err| return respondServerError(req, err);
            }

            var hs: [7]http.Header = undefined;
            var n: usize = 0;
            for (common) |h| {
                hs[n] = h;
                n += 1;
            }
            hs[n] = .{ .name = "content-type", .value = content_type };
            n += 1;
            hs[n] = .{ .name = "accept-ranges", .value = "bytes" };
            n += 1;
            if (cr_header) |h| {
                hs[n] = h;
                n += 1;
            }

            var wbuf: [8 * 1024]u8 = undefined;
            var bw = try req.respondStreaming(&wbuf, .{
                .content_length = len,
                .respond_options = .{ .status = status, .extra_headers = hs[0..n] },
            });
            if (req.head.method == .HEAD) {
                // The eliding writer only counts bytes; end() asserts the count
                // matches content-length, so "write" the body without reading it.
                try bw.writer.splatByteAll(0, len);
                try bw.end();
                return true;
            }
            var chunk: [16 * 1024]u8 = undefined;
            var remaining = len;
            while (remaining > 0) {
                const want: usize = @intCast(@min(chunk.len, remaining));
                const got = try fr.interface.readSliceShort(chunk[0..want]);
                // The file shrank after we promised content-length bytes. end()
                // would assert (a panic kills the process), so fail the connection.
                if (got == 0) return error.FileTruncated;
                try bw.writer.writeAll(chunk[0..got]);
                remaining -= got;
            }
            try bw.end();
            return true;
        }
    };
}

/// A plain-text refusal of a UI request whose body may be unread: the connection is closed.
fn uiRefuse(req: *http.Server.Request, status: http.Status, text: []const u8) !bool {
    const hs = [_]http.Header{
        .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
        .{ .name = "cache-control", .value = "no-store" },
    };
    try req.respond(text, .{ .status = status, .extra_headers = &hs, .keep_alive = false });
    return false;
}

/// Generic 500 for faults hit before any response header was sent. Only the
/// error name is logged (never the key, query or host). The connection is closed.
fn respondServerError(req: *http.Server.Request, err: anyerror) !bool {
    log.err("download failed: {s}", .{@errorName(err)});
    try req.respond("Internal Server Error\n", .{ .status = .internal_server_error, .keep_alive = false });
    return false;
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
