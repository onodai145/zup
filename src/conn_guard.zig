//! Connection guard (spec 2026-12-24-zup-connection-guard): a registry of the open connections, the
//! caps on their number, and one watchdog that shuts down those that wait too long on their socket.
//! Only `shutdown` is done here; `close` stays with the connection's task, after `release`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const throttle = @import("web/throttle.zig");

const log = std.log.scoped(.zup);

pub const Limits = struct {
    header_ms: i64,
    keepalive_ms: i64,
    io_ms: i64,
    body_ms: i64,
    /// 0: no limit.
    max_total: u32,
    max_per_source: u32,
};

const warn_every_ms: i64 = 60 * 1000;

/// `first`: the first header of a new connection. `idle`: waiting for the next request.
const Phase = enum { first, idle, header, body };
const Waiting = enum { none, read, write };

const Cap = enum { source, total };

pub const Conn = struct {
    node: std.DoublyLinkedList.Node = .{},
    stream: Io.net.Stream,
    /// Null: a trusted proxy, not counted per source.
    source: ?throttle.Key,
    phase: Phase = .first,
    waiting: Waiting = .none,
    /// Start of the header (first, header) or of the body.
    phase_start_ms: i64,
    /// Start of the current wait, moved on by progress in the send queue.
    since_ms: i64,
    outq: u32 = 0,
    /// Shut down by the watchdog; no further action.
    cut: bool = false,
    /// Already taken out of the counts (evicted).
    uncounted: bool = false,
};

pub const Guard = struct {
    gpa: std.mem.Allocator,
    limits: Limits,
    mutex: Io.Mutex = .init,
    list: std.DoublyLinkedList = .{},
    count: u32 = 0,
    per_source: std.AutoHashMapUnmanaged(throttle.Key, u32) = .empty,
    warned_total_ms: ?i64 = null,
    warned_source_ms: ?i64 = null,
    shutdown_fn: *const fn (Io, Io.net.Stream) void = osShutdown,
    outq_fn: *const fn (Io.net.Socket.Handle) ?u32 = osOutq,
    warn_fn: *const fn (*Guard, Cap) void = logCap,

    pub fn init(gpa: std.mem.Allocator, limits: Limits) Guard {
        return .{ .gpa = gpa, .limits = limits };
    }

    pub fn deinit(self: *Guard) void {
        self.per_source.deinit(self.gpa);
    }

    /// Registers a new connection, or returns null when it must be closed at once.
    pub fn admit(self: *Guard, io: Io, now_ms: i64, stream: Io.net.Stream, source: ?throttle.Key) ?*Conn {
        var source_full = false;
        var total_full = false;
        // Declared before the unlock so that it runs after it: a blocked stderr must not stall
        // every read and write that needs the registry.
        defer {
            if (source_full) self.warn_fn(self, .source);
            if (total_full) self.warn_fn(self, .total);
        }
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (source) |k| {
            const n = self.per_source.get(k) orelse 0;
            if (self.limits.max_per_source != 0 and n >= self.limits.max_per_source) {
                source_full = due(&self.warned_source_ms, now_ms);
                if (!self.evictIdle(io, k)) return null;
            }
        }
        if (self.limits.max_total != 0 and self.count >= self.limits.max_total) {
            total_full = due(&self.warned_total_ms, now_ms);
            if (!self.evictIdle(io, null)) return null;
        }
        const conn = self.gpa.create(Conn) catch return null;
        conn.* = .{ .stream = stream, .source = source, .phase_start_ms = now_ms, .since_ms = now_ms };
        if (source) |k| {
            const gop = self.per_source.getOrPut(self.gpa, k) catch {
                self.gpa.destroy(conn);
                return null;
            };
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        }
        self.list.append(&conn.node);
        self.count += 1;
        return conn;
    }

    pub fn release(self: *Guard, io: Io, conn: *Conn) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.uncount(conn);
        self.list.remove(&conn.node);
        self.gpa.destroy(conn);
    }

    /// The response is out: what is awaited now is the next request.
    pub fn requestDone(self: *Guard, io: Io, conn: *Conn) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.phase = .idle;
    }

    pub fn bodyStarts(self: *Guard, io: Io, conn: *Conn, now_ms: i64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.phase = .body;
        conn.phase_start_ms = now_ms;
    }

    pub fn readBegins(self: *Guard, io: Io, conn: *Conn, now_ms: i64) void {
        self.begin(io, conn, .read, now_ms);
    }

    pub fn readEnds(self: *Guard, io: Io, conn: *Conn, now_ms: i64, got: bool) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.waiting = .none;
        if (got and conn.phase == .idle) {
            conn.phase = .header;
            conn.phase_start_ms = now_ms;
        }
    }

    pub fn writeBegins(self: *Guard, io: Io, conn: *Conn, now_ms: i64) void {
        self.begin(io, conn, .write, now_ms);
    }

    pub fn writeEnds(self: *Guard, io: Io, conn: *Conn) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.waiting = .none;
    }

    /// Whether the guard itself shut the connection down: its task's errors are then expected.
    pub fn wasCut(self: *Guard, io: Io, conn: *Conn) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return conn.cut;
    }

    /// Shuts down every connection that is past its deadline.
    pub fn sweep(self: *Guard, io: Io, now_ms: i64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var it = self.list.first;
        while (it) |node| : (it = node.next) {
            const c: *Conn = @fieldParentPtr("node", node);
            if (c.cut or c.waiting == .none) continue;
            if (!self.expired(c, now_ms)) continue;
            log.debug("closing a connection that timed out ({s}, {s})", .{ @tagName(c.phase), @tagName(c.waiting) });
            c.cut = true;
            self.shutdown_fn(io, c.stream);
        }
    }

    /// The watchdog: once a second until cancelled.
    pub fn run(self: *Guard, io: Io) Io.Cancelable!void {
        while (true) {
            try io.sleep(.fromSeconds(1), .awake);
            self.sweep(io, Io.Timestamp.now(io, .awake).toMilliseconds());
        }
    }

    fn expired(self: *Guard, c: *Conn, now_ms: i64) bool {
        const l = self.limits;
        // A response may still be on its way while we write more, or already wait for the next request.
        if (c.waiting == .write or c.phase == .idle) {
            if (self.outq_fn(c.stream.socket.handle)) |q| if (q != c.outq) {
                c.outq = q;
                c.since_ms = now_ms;
            };
            const limit = if (c.waiting == .write) l.io_ms else l.keepalive_ms;
            return now_ms - c.since_ms >= limit;
        }
        return switch (c.phase) {
            .first, .header => now_ms - c.phase_start_ms >= l.header_ms,
            .body => now_ms - c.since_ms >= l.io_ms or now_ms - c.phase_start_ms >= l.body_ms,
            .idle => unreachable,
        };
    }

    fn begin(self: *Guard, io: Io, conn: *Conn, what: Waiting, now_ms: i64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.waiting = what;
        conn.since_ms = now_ms;
    }

    /// Makes room: the longest waiting keep-alive connection with nothing left to send goes.
    /// With `source`, only one of that source's.
    fn evictIdle(self: *Guard, io: Io, source: ?throttle.Key) bool {
        var best: ?*Conn = null;
        var it = self.list.first;
        while (it) |node| : (it = node.next) {
            const c: *Conn = @fieldParentPtr("node", node);
            if (c.cut or c.phase != .idle or c.waiting != .read) continue;
            if (source) |k| {
                const own = c.source orelse continue;
                if (!std.mem.eql(u8, &own, &k)) continue;
            }
            if ((self.outq_fn(c.stream.socket.handle) orelse 0) != 0) continue;
            if (best == null or c.since_ms < best.?.since_ms) best = c;
        }
        const c = best orelse return false;
        c.cut = true;
        self.shutdown_fn(io, c.stream);
        self.uncount(c);
        return true;
    }

    fn uncount(self: *Guard, c: *Conn) void {
        if (c.uncounted) return;
        c.uncounted = true;
        self.count -= 1;
        const k = c.source orelse return;
        const n = self.per_source.getPtr(k) orelse return;
        n.* -= 1;
        if (n.* == 0) _ = self.per_source.remove(k);
    }
};

fn logCap(g: *Guard, cap: Cap) void {
    switch (cap) {
        .source => log.warn("a source reached MAX_CONNECTIONS_PER_IP ({d}); if it is your reverse proxy, add it to TRUSTED_PROXIES", .{g.limits.max_per_source}),
        .total => log.warn("MAX_CONNECTIONS ({d}) reached", .{g.limits.max_total}),
    }
}

fn due(last: *?i64, now_ms: i64) bool {
    if (last.*) |at| if (now_ms - at < warn_every_ms) return false;
    last.* = now_ms;
    return true;
}

fn osShutdown(io: Io, stream: Io.net.Stream) void {
    stream.shutdown(io, .both) catch {};
}

/// Bytes the kernel has not yet got acknowledged for this socket; null where that cannot be asked.
fn osOutq(handle: Io.net.Socket.Handle) ?u32 {
    if (builtin.os.tag != .linux) return null;
    var v: c_int = 0;
    const rc = std.os.linux.ioctl(handle, std.os.linux.SIOCOUTQ, @intFromPtr(&v));
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    return @intCast(v);
}

/// A `Io.net.Stream.Reader` that records when it waits on its socket. The std reader is embedded, with
/// only its vtable replaced; it finds itself through `@fieldParentPtr` as before. Use `inner.interface`,
/// and do not move the value after `init`.
pub const Reader = struct {
    inner: Io.net.Stream.Reader,
    guard: *Guard,
    conn: *Conn,
    original: *const Io.Reader.VTable,
    vtable: Io.Reader.VTable,

    pub fn init(self: *Reader, stream: Io.net.Stream, io: Io, buffer: []u8, guard: *Guard, conn: *Conn) void {
        const inner = stream.reader(io, buffer);
        const original = inner.interface.vtable;
        self.* = .{ .inner = inner, .guard = guard, .conn = conn, .original = original, .vtable = original.* };
        self.vtable.stream = streamImpl;
        self.vtable.readVec = readVec;
        self.inner.interface.vtable = &self.vtable;
    }

    fn from(r: *Io.Reader) *Reader {
        const inner: *Io.net.Stream.Reader = @alignCast(@fieldParentPtr("interface", r));
        return @alignCast(@fieldParentPtr("inner", inner));
    }

    fn streamImpl(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self = from(r);
        const io = self.inner.io;
        self.guard.readBegins(io, self.conn, nowMs(io));
        var got = false;
        defer self.guard.readEnds(io, self.conn, nowMs(io), got);
        const n = try self.original.stream(r, w, limit);
        got = n > 0;
        return n;
    }

    fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const self = from(r);
        const io = self.inner.io;
        self.guard.readBegins(io, self.conn, nowMs(io));
        const before = r.end;
        var got = false;
        defer self.guard.readEnds(io, self.conn, nowMs(io), got);
        const n = try self.original.readVec(r, data);
        got = n > 0 or r.end > before;
        return n;
    }
};

/// The same for the writer.
pub const Writer = struct {
    inner: Io.net.Stream.Writer,
    guard: *Guard,
    conn: *Conn,
    original: *const Io.Writer.VTable,
    vtable: Io.Writer.VTable,

    pub fn init(self: *Writer, stream: Io.net.Stream, io: Io, buffer: []u8, guard: *Guard, conn: *Conn) void {
        const inner = stream.writer(io, buffer);
        const original = inner.interface.vtable;
        self.* = .{ .inner = inner, .guard = guard, .conn = conn, .original = original, .vtable = original.* };
        self.vtable.drain = drain;
        self.vtable.sendFile = sendFile;
        self.inner.interface.vtable = &self.vtable;
    }

    fn from(w: *Io.Writer) *Writer {
        const inner: *Io.net.Stream.Writer = @alignCast(@fieldParentPtr("interface", w));
        return @alignCast(@fieldParentPtr("inner", inner));
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self = from(w);
        const io = self.inner.io;
        self.guard.writeBegins(io, self.conn, nowMs(io));
        defer self.guard.writeEnds(io, self.conn);
        return self.original.drain(w, data, splat);
    }

    fn sendFile(w: *Io.Writer, file_reader: *Io.File.Reader, limit: Io.Limit) Io.Writer.FileError!usize {
        const self = from(w);
        const io = self.inner.io;
        self.guard.writeBegins(io, self.conn, nowMs(io));
        defer self.guard.writeEnds(io, self.conn);
        return self.original.sendFile(w, file_reader, limit);
    }
};

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

const t = std.testing;

var fake_down: [8]u32 = @splat(0);
var fake_outq: [8]u32 = @splat(0);
fn fakeShutdown(_: Io, s: Io.net.Stream) void {
    fake_down[@intCast(s.socket.handle)] += 1;
}
fn fakeOutq(h: Io.net.Socket.Handle) ?u32 {
    return fake_outq[@intCast(h)];
}
fn fakeStream(h: i32) Io.net.Stream {
    return .{ .socket = .{ .handle = h, .address = .{ .ip4 = .loopback(1) } } };
}
const test_limits: Limits = .{ .header_ms = 10, .keepalive_ms = 100, .io_ms = 30, .body_ms = 200, .max_total = 3, .max_per_source = 2 };
fn testGuard() Guard {
    fake_down = @splat(0);
    fake_outq = @splat(0);
    var g = Guard.init(t.allocator, test_limits);
    g.shutdown_fn = fakeShutdown;
    g.outq_fn = fakeOutq;
    return g;
}

test "header deadline is a total from the accept" {
    var g = testGuard();
    defer g.deinit();
    const c = g.admit(t.io, 0, fakeStream(1), null).?;
    defer g.release(t.io, c);
    g.readBegins(t.io, c, 0);
    g.readEnds(t.io, c, 5, true);
    g.readBegins(t.io, c, 8);
    g.sweep(t.io, 9);
    try t.expectEqual(@as(u32, 0), fake_down[1]);
    g.sweep(t.io, 10);
    g.sweep(t.io, 11);
    try t.expectEqual(@as(u32, 1), fake_down[1]);
}

test "no deadline runs while the server is working" {
    var g = testGuard();
    defer g.deinit();
    const c = g.admit(t.io, 0, fakeStream(1), null).?;
    defer g.release(t.io, c);
    g.sweep(t.io, 100_000);
    try t.expectEqual(@as(u32, 0), fake_down[1]);
}

test "keep-alive waits, then the next header has its own total" {
    var g = testGuard();
    defer g.deinit();
    const c = g.admit(t.io, 0, fakeStream(1), null).?;
    defer g.release(t.io, c);
    g.requestDone(t.io, c);
    g.readBegins(t.io, c, 1000);
    g.sweep(t.io, 1099);
    try t.expectEqual(@as(u32, 0), fake_down[1]);
    g.readEnds(t.io, c, 1099, true); // first byte of the next request
    g.readBegins(t.io, c, 1100);
    g.sweep(t.io, 1108);
    try t.expectEqual(@as(u32, 0), fake_down[1]);
    g.sweep(t.io, 1109);
    try t.expectEqual(@as(u32, 1), fake_down[1]);
}

test "body: a stall and an endless trickle are both cut" {
    var g = testGuard();
    defer g.deinit();
    const c = g.admit(t.io, 0, fakeStream(1), null).?;
    defer g.release(t.io, c);
    g.bodyStarts(t.io, c, 0);
    var now: i64 = 0;
    while (now < 200) : (now += 20) {
        g.readBegins(t.io, c, now);
        g.sweep(t.io, now + 19);
        g.readEnds(t.io, c, now + 19, true);
    }
    try t.expectEqual(@as(u32, 0), fake_down[1]);
    g.readBegins(t.io, c, 200);
    g.sweep(t.io, 200);
    try t.expectEqual(@as(u32, 1), fake_down[1]);

    const s = g.admit(t.io, 0, fakeStream(2), null).?;
    defer g.release(t.io, s);
    g.bodyStarts(t.io, s, 0);
    g.readBegins(t.io, s, 0);
    g.sweep(t.io, 30);
    try t.expectEqual(@as(u32, 1), fake_down[2]);
}

test "a write lives as long as the send queue changes" {
    var g = testGuard();
    defer g.deinit();
    const c = g.admit(t.io, 0, fakeStream(1), null).?;
    defer g.release(t.io, c);
    fake_outq[1] = 1000;
    g.writeBegins(t.io, c, 0);
    var now: i64 = 0;
    while (now <= 100) : (now += 20) {
        fake_outq[1] -= 1;
        g.sweep(t.io, now);
    }
    try t.expectEqual(@as(u32, 0), fake_down[1]);
    g.sweep(t.io, 129);
    try t.expectEqual(@as(u32, 0), fake_down[1]);
    g.sweep(t.io, 130);
    try t.expectEqual(@as(u32, 1), fake_down[1]);
}

test "caps: per source, then in all; trusted peers skip the per-source one" {
    var g = testGuard();
    defer g.deinit();
    const key: throttle.Key = @splat(7);
    const a = g.admit(t.io, 0, fakeStream(1), key).?;
    const b = g.admit(t.io, 0, fakeStream(2), key).?;
    try t.expect(g.admit(t.io, 0, fakeStream(3), key) == null);
    const c = g.admit(t.io, 0, fakeStream(3), null).?;
    try t.expect(g.admit(t.io, 0, fakeStream(4), null) == null); // full, nobody is idle
    g.release(t.io, a);
    const d = g.admit(t.io, 0, fakeStream(4), key).?;
    g.release(t.io, b);
    g.release(t.io, c);
    g.release(t.io, d);
    try t.expectEqual(@as(u32, 0), g.count);
    try t.expectEqual(@as(u32, 0), g.per_source.count());
}

test "a full house evicts the longest idle keep-alive connection" {
    var g = testGuard();
    defer g.deinit();
    const a = g.admit(t.io, 0, fakeStream(1), null).?;
    const b = g.admit(t.io, 0, fakeStream(2), null).?;
    const c = g.admit(t.io, 0, fakeStream(3), null).?;
    g.requestDone(t.io, a);
    g.readBegins(t.io, a, 50);
    g.requestDone(t.io, b);
    g.readBegins(t.io, b, 40);
    fake_outq[2] = 9; // b still has a response on the way: not a candidate
    const d = g.admit(t.io, 60, fakeStream(4), null).?;
    try t.expectEqual(@as(u32, 1), fake_down[1]);
    try t.expectEqual(@as(u32, 0), fake_down[2]);
    g.release(t.io, a); // the evicted task ends later: counted once only
    try t.expectEqual(@as(u32, 3), g.count);
    g.release(t.io, b);
    g.release(t.io, c);
    g.release(t.io, d);
    try t.expectEqual(@as(u32, 0), g.count);
}

test "a full source evicts its own idle keep-alive connection, not another's" {
    var g = testGuard();
    defer g.deinit();
    const key: throttle.Key = @splat(7);
    const other = g.admit(t.io, 0, fakeStream(1), null).?;
    const a = g.admit(t.io, 0, fakeStream(2), key).?;
    const b = g.admit(t.io, 0, fakeStream(3), key).?;
    g.requestDone(t.io, other);
    g.readBegins(t.io, other, 10); // waits longest of all, but is not of this source
    g.requestDone(t.io, b);
    g.readBegins(t.io, b, 20);
    const c = g.admit(t.io, 60, fakeStream(4), key).?;
    try t.expectEqual(@as(u32, 0), fake_down[1]);
    try t.expectEqual(@as(u32, 0), fake_down[2]);
    try t.expectEqual(@as(u32, 1), fake_down[3]);
    g.release(t.io, b);
    g.release(t.io, a);
    g.release(t.io, c);
    g.release(t.io, other);
    try t.expectEqual(@as(u32, 0), g.count);
    try t.expectEqual(@as(u32, 0), g.per_source.count());
}

var warned: u32 = 0;
var warned_unlocked: u32 = 0;
fn fakeWarn(g: *Guard, _: Cap) void {
    warned += 1;
    if (g.mutex.tryLock()) {
        warned_unlocked += 1;
        g.mutex.unlock(t.io);
    }
}

test "the cap warnings are written outside the registry lock" {
    warned = 0;
    warned_unlocked = 0;
    var g = testGuard();
    defer g.deinit();
    g.warn_fn = fakeWarn;
    const key: throttle.Key = @splat(7);
    const a = g.admit(t.io, 0, fakeStream(1), key).?;
    const b = g.admit(t.io, 0, fakeStream(2), key).?;
    try t.expect(g.admit(t.io, 0, fakeStream(3), key) == null); // the source is full
    const c = g.admit(t.io, 0, fakeStream(3), null).?;
    try t.expect(g.admit(t.io, 0, fakeStream(4), null) == null); // all of it is full
    try t.expectEqual(@as(u32, 2), warned);
    try t.expectEqual(@as(u32, 2), warned_unlocked);
    g.release(t.io, a);
    g.release(t.io, b);
    g.release(t.io, c);
}
