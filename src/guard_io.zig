//! Puts the connection guard (conn_guard.zig) under a server that only takes a `std.Io`, as dusty does: the
//! socket entries of the Io table are replaced and everything else goes to `Io.Threaded`. A socket accepted here
//! is registered with the guard, its waits are reported to it, and it is released just before it is closed.
const std = @import("std");
const Io = std.Io;
const access = @import("access.zig");
const refused = @import("refused.zig");
const conn_guard = @import("conn_guard.zig");
const proxy = @import("proxy.zig");
const throttle = @import("web/throttle.zig");

pub const GuardIo = struct {
    threaded: Io.Threaded,
    gpa: std.mem.Allocator,
    /// Null until `watch`: a socket accepted before that is not watched.
    guard: ?*conn_guard.Guard = null,
    trusted_proxies: []const proxy.Cidr = &.{},
    client_ip_header: []const u8 = "",
    base_vtable: *const Io.VTable = undefined,
    vtable: Io.VTable = undefined,
    mutex: Io.Mutex = .init,
    conns: std.AutoHashMapUnmanaged(Io.net.Socket.Handle, *conn_guard.Conn) = .empty,

    pub fn init(gpa: std.mem.Allocator, options: Io.Threaded.InitOptions) GuardIo {
        return .{ .threaded = .init(gpa, options), .gpa = gpa };
    }

    pub fn deinit(self: *GuardIo) void {
        self.conns.deinit(self.gpa);
        self.threaded.deinit();
    }

    /// Call before the server starts. The last two name a peer as the upload and sign-in limits do.
    pub fn watch(self: *GuardIo, guard: *conn_guard.Guard, trusted_proxies: []const proxy.Cidr, client_ip_header: []const u8) void {
        self.guard = guard;
        self.trusted_proxies = trusted_proxies;
        self.client_ip_header = client_ip_header;
    }

    /// The `Io` of the whole process. The value `self` points at must not move after this call.
    pub fn io(self: *GuardIo) Io {
        const under = self.threaded.io();
        self.base_vtable = under.vtable;
        self.vtable = under.vtable.*;
        self.vtable.netAccept = netAccept;
        self.vtable.netClose = netClose;
        self.vtable.netShutdown = netShutdown;
        self.vtable.netWriteFile = netWriteFile;
        self.vtable.operate = operate;
        return .{ .userdata = under.userdata, .vtable = &self.vtable };
    }

    /// The socket is about to receive a request body: it gets the body's deadlines.
    pub fn bodyStarts(self: *GuardIo, handle: Io.net.Socket.Handle) void {
        const conn = self.connOf(handle) orelse return;
        self.guard.?.bodyStarts(self.base(), conn, self.now());
    }

    /// The handler is done with this request: once its answer is out, the next request is what is awaited.
    pub fn requestDone(self: *GuardIo, handle: Io.net.Socket.Handle) void {
        const conn = self.connOf(handle) orelse return;
        self.guard.?.requestDone(self.base(), conn);
    }

    /// A request on this socket has reached the middleware.
    pub fn answerBegins(self: *GuardIo, handle: Io.net.Socket.Handle) void {
        const conn = self.connOf(handle) orelse return;
        self.guard.?.answerBegins(self.base(), conn);
    }

    /// Its answer is out, or has failed.
    pub fn answerDone(self: *GuardIo, handle: Io.net.Socket.Handle) void {
        const conn = self.connOf(handle) orelse return;
        self.guard.?.answerDone(self.base(), conn);
    }

    /// Names the client of the request on this socket, for the cap on one client behind a trusted proxy.
    /// True for a socket that is not watched, and for a direct peer, which MAX_CONNECTIONS_PER_IP covers.
    pub fn claim(self: *GuardIo, handle: Io.net.Socket.Handle, client_ip: []const u8) bool {
        const conn = self.connOf(handle) orelse return true;
        if (conn.source != null) return true;
        return self.guard.?.claim(self.base(), self.now(), conn, throttle.sourceKey(client_ip));
    }

    /// Whether the guard itself shut the connection down: its task's errors are then expected.
    pub fn wasCut(self: *GuardIo, handle: Io.net.Socket.Handle) bool {
        const conn = self.connOf(handle) orelse return false;
        return self.guard.?.wasCut(self.base(), conn);
    }

    /// The per-source key of a peer, null for a trusted proxy.
    fn sourceOf(self: *GuardIo, peer: Io.net.IpAddress) ?throttle.Key {
        if (proxy.peerIsTrusted(self.trusted_proxies, peer)) return null;
        var buf: [256]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const text = proxy.clientAddress(fba.allocator(), self.trusted_proxies, peer, self.client_ip_header, null) catch proxy.unknown;
        return throttle.sourceKey(text);
    }

    /// The connection of a socket accepted here. The pointer stays good until that socket is closed, which only
    /// the task that reads and writes it does.
    fn connOf(self: *GuardIo, handle: Io.net.Socket.Handle) ?*conn_guard.Conn {
        self.mutex.lockUncancelable(self.base());
        defer self.mutex.unlock(self.base());
        return self.conns.get(handle);
    }

    fn base(self: *GuardIo) Io {
        return self.threaded.io();
    }

    fn now(self: *GuardIo) i64 {
        return Io.Timestamp.now(self.base(), .awake).toMilliseconds();
    }

    /// The table's functions get `Io.Threaded`'s own userdata, a field of this struct.
    fn from(userdata: ?*anyopaque) *GuardIo {
        const threaded: *Io.Threaded = @ptrCast(@alignCast(userdata));
        return @alignCast(@fieldParentPtr("threaded", threaded));
    }

    fn netAccept(userdata: ?*anyopaque, server: Io.net.Socket.Handle, options: Io.net.Server.AcceptOptions) Io.net.Server.AcceptError!Io.net.Socket {
        const self = from(userdata);
        while (true) {
            const socket = try self.base_vtable.netAccept(userdata, server, options);
            const guard = self.guard orelse return socket;
            const conn = guard.admit(self.base(), self.now(), .{ .socket = socket }, self.sourceOf(socket.address)) orelse {
                self.base_vtable.netClose(userdata, &.{socket});
                continue;
            };
            self.mutex.lockUncancelable(self.base());
            defer self.mutex.unlock(self.base());
            self.conns.put(self.gpa, socket.handle, conn) catch {
                guard.release(self.base(), conn);
                self.base_vtable.netClose(userdata, &.{socket});
                return error.SystemResources;
            };
            return socket;
        }
    }

    /// Only `.send`, which is how dusty hangs up. The guard's own `.both` comes through here too when the watchdog
    /// runs on this Io, with the registry locked: it must not go back into the guard.
    fn netShutdown(userdata: ?*anyopaque, handle: Io.net.Socket.Handle, how: Io.net.ShutdownHow) Io.net.ShutdownError!void {
        const self = from(userdata);
        try self.base_vtable.netShutdown(userdata, handle, how);
        if (how != .send) return;
        const conn = self.connOf(handle) orelse return;
        // Past the quota of waiting closes, say the peer has left: dusty then closes at once.
        if (!self.guard.?.mayLinger(self.base(), conn)) return error.SocketUnconnected;
    }

    fn netClose(userdata: ?*anyopaque, sockets: []const Io.net.Socket) void {
        const self = from(userdata);
        for (sockets) |socket| {
            const removed = removed: {
                self.mutex.lockUncancelable(self.base());
                defer self.mutex.unlock(self.base());
                break :removed self.conns.fetchRemove(socket.handle);
            };
            // Released before the close: the watchdog must never shut down a reused descriptor.
            if (removed) |kv| {
                self.guard.?.closing(self.base(), self.now(), kv.value);
                self.guard.?.release(self.base(), kv.value);
            }
        }
        self.base_vtable.netClose(userdata, sockets);
    }

    fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const self = from(userdata);
        switch (operation) {
            .net_read => |read| if (self.connOf(read.socket_handle)) |conn| {
                const guard = self.guard.?;
                guard.readBegins(self.base(), conn, self.now());
                var got = false;
                defer guard.readEnds(self.base(), conn, self.now(), got);
                const result = self.base_vtable.operate(userdata, operation) catch |err| {
                    // Only a cancel comes this way, and today only a stopping server cancels: dusty has no
                    // deadlines here and no zio. With either, its cancel would come here too and hide a real
                    // `incomplete`.
                    guard.abandoned(self.base(), conn);
                    return err;
                };
                got = if (result.net_read) |r| r.data_len > 0 else |_| false;
                return result;
            },
            .net_write => |write| if (self.connOf(write.socket_handle)) |conn| {
                const guard = self.guard.?;
                if (statusLine(write)) |status| guard.responding(self.base(), self.now(), conn, status);
                guard.writeBegins(self.base(), conn, self.now());
                defer guard.writeEnds(self.base(), conn);
                const result = try self.base_vtable.operate(userdata, operation);
                if (result.net_write) |_| {} else |_| {
                    // dusty logs a failed write as an error unless the peer is gone, and a
                    // connection the guard itself cut is as good as gone.
                    if (guard.wasCut(self.base(), conn)) return .{ .net_write = error.ConnectionResetByPeer };
                }
                return result;
            },
            else => {},
        }
        return self.base_vtable.operate(userdata, operation);
    }

    fn netWriteFile(userdata: ?*anyopaque, handle: Io.net.Socket.Handle, header: []const u8, file_reader: *Io.File.Reader, limit: Io.Limit) Io.net.Stream.Writer.WriteFileError!usize {
        const self = from(userdata);
        const conn = self.connOf(handle) orelse return self.base_vtable.netWriteFile(userdata, handle, header, file_reader, limit);
        const guard = self.guard.?;
        guard.writeBegins(self.base(), conn, self.now());
        defer guard.writeEnds(self.base(), conn);
        return self.base_vtable.netWriteFile(userdata, handle, header, file_reader, limit);
    }
};

/// The status of a write that begins an HTTP/1.1 response, or null. dusty writes every status line so.
fn statusLine(write: Io.Operation.NetWrite) ?u16 {
    var head: ["HTTP/1.1 400".len]u8 = undefined;
    var n: usize = 0;
    const parts = [_][]const []const u8{ &.{write.header}, write.data };
    for (parts) |part| for (part) |bytes| {
        const take = @min(bytes.len, head.len - n);
        @memcpy(head[n..][0..take], bytes[0..take]);
        n += take;
    };
    if (n < head.len or !std.mem.startsWith(u8, &head, "HTTP/1.1 ")) return null;
    return std.fmt.parseInt(u16, head["HTTP/1.1 ".len..], 10) catch null;
}

const testing = std.testing;
const dusty = @import("dusty");

fn testGuard() conn_guard.Guard {
    return .init(testing.allocator, .{ .header_ms = 60_000, .keepalive_ms = 60_000, .io_ms = 60_000, .body_ms = 60_000, .max_total = 8, .max_per_source = 8 });
}

test "an accepted socket is registered, its reads are reported, and closing it releases it" {
    var guard = testGuard();
    defer guard.deinit();
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &.{}, "X-Forwarded-For");
    const io = guard_io.io();

    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var accepted = try listener.accept(io);
    const handle = accepted.socket.handle;
    try testing.expectEqual(@as(u32, 1), guard.count);
    const conn = guard_io.connOf(handle).?;

    guard_io.bodyStarts(handle);
    try testing.expect(conn.phase == .body);
    guard_io.requestDone(handle);
    try testing.expect(conn.phase == .idle);
    try testing.expect(!guard_io.wasCut(handle));

    var write_buffer: [4]u8 = undefined;
    var writer = client.writer(io, &write_buffer);
    try writer.interface.writeAll("x");
    try writer.interface.flush();
    var read_buffer: [4]u8 = undefined;
    var reader = accepted.reader(io, &read_buffer);
    try testing.expectEqual(@as(u8, 'x'), try reader.interface.takeByte());
    // Bytes on an idle connection are the next request's header: the read went through the guard.
    try testing.expect(conn.phase == .header);

    accepted.close(io);
    try testing.expectEqual(@as(u32, 0), guard.count);
    try testing.expect(guard_io.connOf(handle) == null);
}

test "a write that fails on a cut connection is reported as the peer being gone" {
    var guard = testGuard();
    defer guard.deinit();
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &.{}, "X-Forwarded-For");
    const io = guard_io.io();

    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var accepted = try listener.accept(io);
    defer accepted.close(io);
    const conn = guard_io.connOf(accepted.socket.handle).?;
    // What the watchdog does to a connection past its deadline.
    conn.cut = true;
    try accepted.shutdown(io, .both);

    var write_buffer: [16]u8 = undefined;
    var writer = accepted.writer(io, &write_buffer);
    try writer.interface.writeAll("answer");
    try testing.expectError(error.WriteFailed, writer.interface.flush());
    try testing.expectEqual(error.ConnectionResetByPeer, writer.err.?);
}

test "the source key of a peer, and none for a trusted proxy" {
    var guard = testGuard();
    defer guard.deinit();
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &proxy.loopback_default, "X-Forwarded-For");
    try testing.expect(guard_io.sourceOf(try Io.net.IpAddress.parse("127.0.0.1", 1)) == null);
    const key = guard_io.sourceOf(try Io.net.IpAddress.parse("203.0.113.5", 1)).?;
    try testing.expectEqualSlices(u8, &throttle.sourceKey("203.0.113.5"), &key);
}

test "claim: a peer behind a trusted proxy is counted by its address, a direct peer is not" {
    for ([_]struct { trusted: []const proxy.Cidr, capped: bool }{
        .{ .trusted = &proxy.loopback_default, .capped = true },
        .{ .trusted = &.{}, .capped = false }, // direct: MAX_CONNECTIONS_PER_IP covers it
    }) |case| {
        var guard = testGuard();
        defer guard.deinit();
        guard.limits.max_per_client = 1;
        var guard_io: GuardIo = .init(testing.allocator, .{});
        defer guard_io.deinit();
        guard_io.watch(&guard, case.trusted, "X-Forwarded-For");
        const io = guard_io.io();

        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);
        var clients: [2]Io.net.Stream = undefined;
        var accepted: [2]Io.net.Stream = undefined;
        for (&clients, &accepted) |*client, *a| {
            client.* = try listener.socket.address.connect(io, .{ .mode = .stream });
            a.* = try listener.accept(io);
        }
        defer for (&clients, &accepted) |*client, *a| {
            a.close(io);
            client.close(io);
        };

        try testing.expect(guard_io.claim(accepted[0].socket.handle, "2001:db8:1:2::1"));
        // the same /64: one client
        try testing.expectEqual(!case.capped, guard_io.claim(accepted[1].socket.handle, "2001:db8:1:2::ffff"));
        try testing.expect(guard_io.claim(accepted[1].socket.handle, "2001:db8:9:9::1"));
    }
}

test "a send side shut past the quota is shut, and reported as the peer being gone" {
    var guard = testGuard(); // eight connections: one may wait to be closed
    defer guard.deinit();
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &.{}, "X-Forwarded-For");
    const io = guard_io.io();

    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var clients: [2]Io.net.Stream = undefined;
    var accepted: [2]Io.net.Stream = undefined;
    for (&clients, &accepted) |*client, *a| {
        client.* = try listener.socket.address.connect(io, .{ .mode = .stream });
        a.* = try listener.accept(io);
    }
    defer for (&clients, &accepted) |*client, *a| {
        a.close(io);
        client.close(io);
    };

    try accepted[1].shutdown(io, .recv); // not a hang-up: it takes no place
    try accepted[0].shutdown(io, .send);
    // dusty takes this error for a peer that has left, and closes without its wait of a second.
    try testing.expectError(error.SocketUnconnected, accepted[1].shutdown(io, .send));
    var read_buffer: [4]u8 = undefined;
    var reader = clients[1].reader(io, &read_buffer);
    try testing.expectError(error.EndOfStream, reader.interface.takeByte());
}

test "the watchdog cuts a connection through the server's Io without coming back into the guard" {
    var guard = testGuard();
    defer guard.deinit();
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &.{}, "X-Forwarded-For");
    const io = guard_io.io();

    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var accepted = try listener.accept(io);
    defer accepted.close(io);
    const conn = guard_io.connOf(accepted.socket.handle).?;
    guard.readBegins(io, conn, 0);
    // `server.serve` runs the watchdog on the wrapped Io; a shutdown that reached the registry again would hang.
    guard.sweep(io, std.math.maxInt(i64) / 2);
    try testing.expect(conn.cut);
}

const Ping = struct {
    fn handle(_: *Ping, _: *dusty.Request, res: *dusty.Response) !void {
        res.body = "pong\n";
    }
};

test "dusty serves a request over the guard, which sees the connection come and go" {
    var guard = testGuard();
    defer guard.deinit();
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &.{}, "X-Forwarded-For");
    const io = guard_io.io();

    var ping: Ping = .{};
    var server = dusty.Server(Ping).init(testing.allocator, io, .{
        .listeners = &.{.{ .address = .{ .ip = try Io.net.IpAddress.parse("127.0.0.1", 0) } }},
        .timeout = .{ .request = null, .keepalive = null },
        .max_connections = null,
    }, &ping);
    defer server.deinit();
    server.router.any("/ping", Ping.handle);
    var running = try io.concurrent(dusty.Server(Ping).run, .{&server});
    defer running.cancel(io) catch {};
    try server.ready.wait(io);

    var client = try server.address.ip.connect(io, .{ .mode = .stream });
    var write_buffer: [256]u8 = undefined;
    var writer = client.writer(io, &write_buffer);
    try writer.interface.writeAll("GET /ping HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
    try writer.interface.flush();
    var read_buffer: [1024]u8 = undefined;
    var reader = client.reader(io, &read_buffer);
    const status = try reader.interface.takeDelimiterExclusive('\r');
    try testing.expectEqualStrings("HTTP/1.1 200 OK", status);
    _ = try reader.interface.discardRemaining();
    client.close(io);

    var waited: u32 = 0;
    while (guard.count != 0 and waited < 500) : (waited += 1) try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(@as(u32, 0), guard.count);
}

test "the status of a write that begins a response" {
    const Case = struct { header: []const u8 = "", data: []const []const u8, want: ?u16 };
    for ([_]Case{
        .{ .data = &.{"HTTP/1.1 400 Bad Request\r\n"}, .want = 400 },
        .{ .header = "HTTP/1.1 ", .data = &.{"431 x\r\n"}, .want = 431 },
        .{ .data = &.{"HTTP/1.1"}, .want = null },
        .{ .data = &.{"a body with HTTP/1.1 400"}, .want = null },
        .{ .data = &.{"HTTP/1.1 abc\r\n"}, .want = null },
    }) |case| {
        try testing.expectEqual(case.want, statusLine(.{ .socket_handle = 0, .header = case.header, .data = case.data }));
    }
}

const Seen = struct {
    records: [4]refused.Record = undefined,
    len: usize = 0,

    fn add(context: ?*anyopaque, r: refused.Record) void {
        const self: *Seen = @ptrCast(@alignCast(context.?));
        if (self.len < self.records.len) self.records[self.len] = r;
        self.len += 1;
    }
};

const Probe = struct {
    guard_io: *GuardIo,

    pub const RequestContext = access.Context;

    fn handle(self: *Probe, _: *dusty.Request, res: *dusty.Response) !void {
        defer self.guard_io.requestDone(res.conn.stream.socket.handle);
        res.body = "pong\n";
    }
};

/// Waits until the server has closed every connection, then writes what the guard has queued.
fn settle(io: Io, guard: *conn_guard.Guard) !void {
    var waited: u32 = 0;
    while (guard.count != 0 and waited < 500) : (waited += 1) try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(@as(u32, 0), guard.count);
    guard.writeDeferred(io);
}

test "dusty's own refusals are recorded once; nothing a handler answers is" {
    var guard = testGuard();
    defer guard.deinit();
    var seen: Seen = .{};
    var refusals: refused.Log = .{ .sink = .{ .context = &seen, .recordFn = Seen.add } };
    guard.refusals = &refusals;
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &.{}, "X-Forwarded-For");
    const io = guard_io.io();

    var probe: Probe = .{ .guard_io = &guard_io };
    var server = dusty.Server(Probe).init(testing.allocator, io, .{
        .listeners = &.{.{ .address = .{ .ip = try Io.net.IpAddress.parse("127.0.0.1", 0) } }},
        .timeout = .{ .request = null, .keepalive = null },
        .max_connections = null,
        // As `server.serve` has them, with fewer headers.
        .request = .{ .max_header_count = 8, .max_body_size = 0, .keep_buffers_between_requests = false },
    }, &probe);
    defer server.deinit();
    const middlewares = [_]dusty.Middleware(Probe){
        try server.middleware(access.Middleware, .{ .io = io, .enabled = false, .guard_io = &guard_io }),
    };
    server.router.middlewares = &middlewares;
    server.router.any("/", Probe.handle);
    server.router.any("/*path", Probe.handle);
    var running = try io.concurrent(dusty.Server(Probe).run, .{&server});
    defer running.cancel(io) catch {};
    try server.ready.wait(io);

    const get = "GET /a HTTP/1.1\r\nHost: a\r\n";
    const three = "X: 1\r\nX: 1\r\nX: 1\r\n";
    const Case = struct { request: []const u8, want: ?refused.Reason = null, status: ?u16 = null };
    for ([_]Case{
        .{ .request = get ++ "\r\n" },
        .{ .request = "GET /a HTTP/1.0\r\n\r\n" },
        .{ .request = get ++ "\r\n" ++ get ++ "\r\n" },
        .{ .request = "" },
        .{ .request = "OPTIONS * HTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ .request = "NOT A REQUEST\r\n\r\n", .want = .invalid, .status = 400 },
        .{ .request = get ++ three ++ three ++ three ++ "\r\n", .want = .invalid, .status = 431 },
        .{ .request = get ++ "Expect: nothing\r\n\r\n", .want = .invalid, .status = 417 },
        .{ .request = get ++ "\r\nNOT A REQUEST\r\n\r\n", .want = .invalid, .status = 400 },
        .{ .request = "GET /a HTTP/1.1\r\nHos", .want = .incomplete },
    }) |case| {
        var client = try server.address.ip.connect(io, .{ .mode = .stream });
        var write_buffer: [256]u8 = undefined;
        var writer = client.writer(io, &write_buffer);
        try writer.interface.writeAll(case.request);
        try writer.interface.flush();
        try client.shutdown(io, .send);
        var read_buffer: [1024]u8 = undefined;
        var reader = client.reader(io, &read_buffer);
        _ = try reader.interface.discardRemaining();
        client.close(io);
        try settle(io, &guard);
        errdefer std.debug.print("request: {s}\n", .{case.request});
        try testing.expectEqual(@as(usize, if (case.want == null) 0 else 1), seen.len);
        if (case.want) |want| {
            try testing.expectEqual(want, seen.records[0].reason);
            try testing.expectEqual(case.status, seen.records[0].status);
        }
        seen.len = 0;
    }

    // A body nobody reads, still being sent after the answer, while the server is hanging up.
    {
        var client = try server.address.ip.connect(io, .{ .mode = .stream });
        var write_buffer: [256]u8 = undefined;
        var writer = client.writer(io, &write_buffer);
        try writer.interface.writeAll("POST /a HTTP/1.1\r\nHost: a\r\nContent-Length: 100\r\n\r\n");
        try writer.interface.flush();
        var read_buffer: [1024]u8 = undefined;
        var reader = client.reader(io, &read_buffer);
        _ = try reader.interface.discardRemaining();
        try writer.interface.writeAll("more");
        try writer.interface.flush();
        client.close(io);
        try settle(io, &guard);
        try testing.expectEqual(@as(usize, 0), seen.len);
    }
}

test "a header still coming when the server stops is not one the peer gave up" {
    var guard = testGuard();
    defer guard.deinit();
    var seen: Seen = .{};
    var refusals: refused.Log = .{ .sink = .{ .context = &seen, .recordFn = Seen.add } };
    guard.refusals = &refusals;
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &.{}, "X-Forwarded-For");
    const io = guard_io.io();

    var probe: Probe = .{ .guard_io = &guard_io };
    var server = dusty.Server(Probe).init(testing.allocator, io, .{
        .listeners = &.{.{ .address = .{ .ip = try Io.net.IpAddress.parse("127.0.0.1", 0) } }},
        .timeout = .{ .request = null, .keepalive = null },
        .max_connections = null,
    }, &probe);
    defer server.deinit();
    server.router.any("/*path", Probe.handle);
    var running = try io.concurrent(dusty.Server(Probe).run, .{&server});
    defer running.cancel(io) catch {};
    try server.ready.wait(io);

    var client = try server.address.ip.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var write_buffer: [64]u8 = undefined;
    var writer = client.writer(io, &write_buffer);
    try writer.interface.writeAll("GET /a HTTP/1.1\r\nHos");
    try writer.interface.flush();
    // Until the server has the bytes and waits for the rest.
    var waiting = false;
    var waited: u32 = 0;
    while (!waiting and waited < 500) : (waited += 1) {
        try io.sleep(.fromMilliseconds(10), .awake);
        guard.mutex.lockUncancelable(io);
        defer guard.mutex.unlock(io);
        const node = guard.list.first orelse continue;
        const conn: *conn_guard.Conn = @fieldParentPtr("node", node);
        waiting = conn.received and conn.waiting == .read;
    }
    try testing.expect(waiting);
    running.cancel(io) catch {};
    try settle(io, &guard);
    try testing.expectEqual(@as(usize, 0), seen.len);
}
