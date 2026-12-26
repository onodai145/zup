//! Puts the connection guard (conn_guard.zig) under a server that only takes a `std.Io`, as dusty does: the
//! socket entries of the Io table are replaced and everything else goes to `Io.Threaded`. A socket accepted here
//! is registered with the guard, its waits are reported to it, and it is released just before it is closed.
const std = @import("std");
const Io = std.Io;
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
            if (removed) |kv| self.guard.?.release(self.base(), kv.value);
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
                const result = try self.base_vtable.operate(userdata, operation);
                got = if (result.net_read) |r| r.data_len > 0 else |_| false;
                return result;
            },
            .net_write => |write| if (self.connOf(write.socket_handle)) |conn| {
                const guard = self.guard.?;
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
