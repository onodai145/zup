//! Connection guard (spec 2026-12-24-zup-connection-guard): a registry of the open connections, the
//! caps on their number, and one watchdog that shuts down those that wait too long on their socket.
//! Only `shutdown` is done here; `close` stays with the connection's task, after `release`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const refused = @import("refused.zig");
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
    /// Behind a trusted proxy, connections of one client with a request in flight; 0: no limit.
    max_per_client: u32 = 0,
};

const warn_every_ms: i64 = 60 * 1000;

/// `first`: the first header of a new connection. `idle`: waiting for the next request.
const Phase = enum { first, idle, header, body };
const Waiting = enum { none, read, write };

const Cap = enum { source, total, client };

/// Connections cut for waiting too long, counted by what they waited for.
const Cuts = std.EnumArray(Phase, std.EnumArray(Waiting, u32));
const no_cuts: Cuts = .initFill(.initFill(0));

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
    /// Behind a trusted proxy: the client of the request this connection carries.
    client: ?throttle.Key = null,
    /// The server has shut its side and the task waits before it closes (see `mayLinger`).
    lingering: bool = false,
    /// Bytes have come in for a request that has not been answered.
    received: bool = false,
    /// A request reached the middleware and its answer is not out yet: what is written is that answer.
    answering: bool = false,
    /// The server has given the connection up (its sending side shut, or its wait cancelled): nothing that
    /// becomes of it is a refusal.
    hung_up: bool = false,
    /// The one refusal of this connection has been noted.
    reported: bool = false,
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
    warned_client_ms: ?i64 = null,
    shutdown_fn: *const fn (Io, Io.net.Stream) void = osShutdown,
    outq_fn: *const fn (Io.net.Socket.Handle) ?u32 = osOutq,
    warn_fn: *const fn (*Guard, Cap) void = logCap,
    /// Null: refusals are not logged.
    refusals: ?*refused.Log = null,
    /// Lines counted and not yet written. Only `writeDeferred` writes them: they stay in the order they were
    /// counted in, and neither the watchdog nor a task that serves a connection waits on stderr for them.
    deferred: refused.Batch = .{},
    /// The watchdog's debug lines, for `writeDeferred` too.
    cuts: Cuts = no_cuts,
    cut_fn: *const fn (*Guard, Phase, Waiting, u32) void = logCut,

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
                if (!self.evictIdle(io, k, now_ms)) {
                    self.note(io, now_ms, .{ .reason = .max_connections_per_ip, .peer = stream.socket.address });
                    return null;
                }
            }
        }
        if (self.limits.max_total != 0 and self.count >= self.limits.max_total) {
            total_full = due(&self.warned_total_ms, now_ms);
            if (!self.evictIdle(io, null, now_ms)) {
                self.note(io, now_ms, .{ .reason = .max_connections, .peer = stream.socket.address });
                return null;
            }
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

    /// Names the client whose request `conn` now carries. False, and the connection is left unnamed, when that
    /// client already has `max_per_client` others in flight. Counting and naming are one step.
    pub fn claim(self: *Guard, io: Io, now_ms: i64, conn: *Conn, client: throttle.Key) bool {
        var full = false;
        defer if (full) self.warn_fn(self, .client);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.client = null;
        if (self.limits.max_per_client != 0) {
            var n: u32 = 0;
            var it = self.list.first;
            while (it) |node| : (it = node.next) {
                const c: *Conn = @fieldParentPtr("node", node);
                const own = c.client orelse continue;
                if (std.mem.eql(u8, &own, &client) and self.inFlight(c)) n += 1;
            }
            if (n >= self.limits.max_per_client) {
                full = due(&self.warned_client_ms, now_ms);
                return false;
            }
        }
        conn.client = client;
        if (conn.phase == .idle) { // a pipelined request: no read has said it began
            conn.phase = .header;
            conn.phase_start_ms = now_ms;
        }
        return true;
    }

    /// The server is shutting its side of `conn`. dusty then waits a second before the close when input is left
    /// unread, and the connection keeps its place and its task for that long: a client whose requests are refused
    /// could fill the server so. True, and noted, for at most an eighth of `max_total` at once; past that the
    /// close must not wait. Always true with no total cap.
    pub fn mayLinger(self: *Guard, io: Io, conn: *Conn) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.hung_up = true;
        if (self.limits.max_total == 0) return true;
        var n: u32 = 0;
        var it = self.list.first;
        while (it) |node| : (it = node.next) {
            const c: *Conn = @fieldParentPtr("node", node);
            if (c.lingering) n += 1;
        }
        if (n >= @max(1, self.limits.max_total / 8)) return false;
        conn.lingering = true;
        return true;
    }

    /// The response is out: what is awaited now is the next request.
    pub fn requestDone(self: *Guard, io: Io, conn: *Conn) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.phase = .idle;
    }

    /// A request on `conn` has reached the middleware: what is written from now is its answer.
    pub fn answerBegins(self: *Guard, io: Io, conn: *Conn) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.answering = true;
    }

    /// That answer is out, or has failed. A request the router sent to no handler has had no `requestDone`.
    pub fn answerDone(self: *Guard, io: Io, conn: *Conn) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.answering = false;
        conn.received = false;
        conn.phase = .idle;
    }

    /// The server's own wait on `conn` was cancelled: it is stopping.
    pub fn abandoned(self: *Guard, io: Io, conn: *Conn) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.hung_up = true;
    }

    /// The server writes a response of `status`. With no request being answered it is refusing one that never
    /// reached the handlers.
    pub fn responding(self: *Guard, io: Io, now_ms: i64, conn: *Conn, status: u16) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // dusty's one 503 of its own answers a request that came in while it was stopping: not a bad request.
        if (!conn.answering and status != 503) self.report(io, now_ms, conn, .invalid, status);
    }

    /// The task is about to close `conn`. A request that began, and that nothing answered or cut, was given up
    /// by the peer.
    pub fn closing(self: *Guard, io: Io, now_ms: i64, conn: *Conn) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (conn.answering or conn.hung_up or conn.cut or !conn.received) return;
        if (conn.phase != .first and conn.phase != .header) return;
        self.report(io, now_ms, conn, .incomplete, null);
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
        if (got) conn.received = true;
        if (got and conn.phase == .idle) {
            conn.phase = .header;
            conn.phase_start_ms = now_ms;
            conn.client = null; // the next request over a proxy's connection may be anyone's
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

    /// Shuts down every connection that is past its deadline, and counts the windows now over. It writes no
    /// line: see `writeDeferred`.
    pub fn sweep(self: *Guard, io: Io, now_ms: i64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var it = self.list.first;
        while (it) |node| : (it = node.next) {
            const c: *Conn = @fieldParentPtr("node", node);
            if (c.cut or c.waiting == .none) continue;
            if (!self.expired(c, now_ms)) continue;
            self.cuts.getPtr(c.phase).getPtr(c.waiting).* += 1;
            c.cut = true;
            // A header that did not arrive in time; anything later has its access line, or is a quiet keep-alive.
            if (c.waiting == .read and !c.answering and !c.hung_up and (c.phase == .first or c.phase == .header)) {
                const reason: refused.Reason = if (c.phase == .first and !c.received) .no_data_timeout else .header_timeout;
                self.report(io, now_ms, c, reason, null);
            }
            self.shutdown_fn(io, c.stream);
        }
        if (self.refusals) |l| l.flush(io, now_ms, &self.deferred);
    }

    /// The watchdog: once a second until cancelled.
    pub fn run(self: *Guard, io: Io) Io.Cancelable!void {
        while (true) {
            try io.sleep(.fromSeconds(1), .awake);
            self.sweep(io, Io.Timestamp.now(io, .awake).toMilliseconds());
        }
    }

    /// Writes what the watchdog has counted.
    pub fn writeDeferred(self: *Guard, io: Io) void {
        var lines: refused.Batch = .{};
        var cuts: Cuts = no_cuts;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            lines = self.deferred;
            self.deferred.len = 0;
            cuts = self.cuts;
            self.cuts = no_cuts;
        }
        for (std.enums.values(Phase)) |phase| for (std.enums.values(Waiting)) |waiting| {
            const n = cuts.get(phase).get(waiting);
            if (n != 0) self.cut_fn(self, phase, waiting, n);
        };
        if (self.refusals) |l| l.write(&lines);
    }

    /// `writeDeferred` once a second until cancelled, in a task of its own: a stalled stderr stops this one only.
    pub fn runWriter(self: *Guard, io: Io) Io.Cancelable!void {
        while (true) {
            try io.sleep(.fromSeconds(1), .awake);
            self.writeDeferred(io);
        }
    }

    /// Whether the connection still serves its request: being received or answered, or the answer not yet taken.
    /// It is over only when the next read has begun: the handler returns before the answer is written.
    fn inFlight(self: *Guard, c: *Conn) bool {
        if (c.cut) return false;
        if (c.phase != .idle or c.waiting != .read) return true;
        return (self.outq_fn(c.stream.socket.handle) orelse 0) != 0;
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
    fn evictIdle(self: *Guard, io: Io, source: ?throttle.Key, now_ms: i64) bool {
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
        self.report(io, now_ms, c, .evicted, null);
        self.shutdown_fn(io, c.stream);
        self.uncount(c);
        return true;
    }

    /// Counts `r` for the log and queues what is to be written for it. The registry is locked.
    fn note(self: *Guard, io: Io, now_ms: i64, r: refused.Record) void {
        if (self.refusals) |l| l.note(io, now_ms, r, &self.deferred);
    }

    /// `note` for a connection of the registry, at most once for each.
    fn report(self: *Guard, io: Io, now_ms: i64, c: *Conn, reason: refused.Reason, status: ?u16) void {
        if (c.reported) return;
        c.reported = true;
        self.note(io, now_ms, .{ .reason = reason, .peer = c.stream.socket.address, .status = status });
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
        .client => log.warn("a client behind the proxy reached MAX_REQUESTS_PER_IP ({d}); if every visitor shows as one address, check TRUSTED_PROXIES and CLIENT_IP_HEADER", .{g.limits.max_per_client}),
        .total => log.warn("MAX_CONNECTIONS ({d}) reached", .{g.limits.max_total}),
    }
}

fn logCut(_: *Guard, phase: Phase, waiting: Waiting, n: u32) void {
    log.debug("closed {d} connections that timed out ({s}, {s})", .{ n, @tagName(phase), @tagName(waiting) });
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

/// `max` requests of one client behind a trusted proxy; the connections here have no source of their own.
fn clientGuard(max: u32) Guard {
    var g = testGuard();
    g.limits.max_total = 8;
    g.limits.max_per_client = max;
    return g;
}

fn accept(g: *Guard, handle: i32) *Conn {
    return g.admit(t.io, 0, fakeStream(handle), null).?;
}

const client_a = testKey("203.0.113.9");
const client_b = testKey("198.51.100.7");
fn testKey(ip: []const u8) throttle.Key {
    @setEvalBranchQuota(10_000);
    return throttle.sourceKey(ip);
}

test "claim: one client's requests in flight are capped, other clients are not affected" {
    var g = clientGuard(2);
    defer g.deinit();
    const c = [_]*Conn{ accept(&g, 1), accept(&g, 2), accept(&g, 3), accept(&g, 4) };
    defer for (c) |conn| g.release(t.io, conn);
    try t.expect(g.claim(t.io, 0, c[0], client_a));
    try t.expect(g.claim(t.io, 0, c[1], client_a));
    g.bodyStarts(t.io, c[1], 0);
    try t.expect(!g.claim(t.io, 0, c[2], client_a));
    try t.expect(c[2].client == null);
    try t.expect(g.claim(t.io, 0, c[3], client_b));
}

test "claim: an answer being written or not yet taken counts, a connection only kept open does not" {
    var g = clientGuard(1);
    defer g.deinit();
    const a = accept(&g, 1);
    defer g.release(t.io, a);
    const b = accept(&g, 2);
    defer g.release(t.io, b);
    try t.expect(g.claim(t.io, 0, a, client_a));
    g.requestDone(t.io, a);
    g.writeBegins(t.io, a, 0);
    try t.expect(!g.claim(t.io, 0, b, client_a)); // being written
    g.writeEnds(t.io, a);
    fake_outq[1] = 10;
    try t.expect(!g.claim(t.io, 0, b, client_a)); // written, not yet taken
    fake_outq[1] = 0;
    g.readBegins(t.io, a, 0);
    try t.expect(g.claim(t.io, 0, b, client_a)); // only kept open
    fake_outq[1] = 10;
    try t.expect(!g.claim(t.io, 0, b, client_a)); // the next read has begun, the answer is not yet taken
}

test "claim: a reused connection drops the last request's client, and claiming again does not count itself" {
    var g = clientGuard(1);
    defer g.deinit();
    const a = accept(&g, 1);
    defer g.release(t.io, a);
    const b = accept(&g, 2);
    defer g.release(t.io, b);
    try t.expect(g.claim(t.io, 0, a, client_a));
    try t.expect(g.claim(t.io, 0, a, client_a)); // a pipelined request
    g.requestDone(t.io, a);
    g.readBegins(t.io, a, 0);
    g.readEnds(t.io, a, 1, true); // the first byte of the next request, maybe another client's
    try t.expect(a.client == null);
    try t.expect(g.claim(t.io, 2, b, client_a));
}

test "claim: a cut connection does not count, and 0 means no limit" {
    var g = clientGuard(1);
    defer g.deinit();
    const a = accept(&g, 1);
    defer g.release(t.io, a);
    const b = accept(&g, 2);
    defer g.release(t.io, b);
    try t.expect(g.claim(t.io, 0, a, client_a));
    a.cut = true;
    try t.expect(g.claim(t.io, 0, b, client_a));
    g.limits.max_per_client = 0;
    a.cut = false;
    try t.expect(g.claim(t.io, 0, a, client_a));
}

test "claim: a request already buffered behind the last one counts while it is handled" {
    var g = clientGuard(1);
    defer g.deinit();
    const a = accept(&g, 1);
    defer g.release(t.io, a);
    const b = accept(&g, 2);
    defer g.release(t.io, b);
    g.requestDone(t.io, a); // pipelined: the next request comes out of the buffer, with no read of the socket
    try t.expect(g.claim(t.io, 0, a, client_a));
    try t.expect(!g.claim(t.io, 0, b, client_a));
}

test "claim: the handler has returned and the answer is not written yet: still counted" {
    var g = clientGuard(1);
    defer g.deinit();
    const a = accept(&g, 1);
    defer g.release(t.io, a);
    const b = accept(&g, 2);
    defer g.release(t.io, b);
    try t.expect(g.claim(t.io, 0, a, client_a));
    g.requestDone(t.io, a); // the answer goes out only after the handler returns
    try t.expect(!g.claim(t.io, 0, b, client_a));
}

var warned_clients: u32 = 0;
fn countClientWarn(_: *Guard, cap: Cap) void {
    if (cap == .client) warned_clients += 1;
}

test "claim: a refusal is warned about at most once a minute" {
    var g = clientGuard(1);
    defer g.deinit();
    g.warn_fn = countClientWarn;
    warned_clients = 0;
    const a = accept(&g, 1);
    defer g.release(t.io, a);
    const b = accept(&g, 2);
    defer g.release(t.io, b);
    try t.expect(g.claim(t.io, 0, a, client_a));
    try t.expect(!g.claim(t.io, 0, b, client_a));
    try t.expect(!g.claim(t.io, 59_999, b, client_a));
    try t.expectEqual(@as(u32, 1), warned_clients);
    try t.expect(!g.claim(t.io, 60_000, b, client_a));
    try t.expectEqual(@as(u32, 2), warned_clients);
}

/// How many of `n` new connections were told they may wait for the close, with `max_total` as the cap.
fn lingerers(max_total: u32, n: u32) !u32 {
    var g = testGuard();
    defer g.deinit();
    g.limits.max_total = max_total;
    var conns: [4]*Conn = undefined;
    var admitted: u32 = 0;
    defer for (conns[0..admitted]) |c| g.release(t.io, c);
    var may: u32 = 0;
    while (admitted < n) {
        conns[admitted] = g.admit(t.io, 0, fakeStream(@intCast(admitted + 1)), null) orelse return error.TestUnexpectedResult;
        admitted += 1;
        if (g.mayLinger(t.io, conns[admitted - 1])) may += 1;
    }
    return may;
}

test "mayLinger: an eighth of the connections may wait to be closed, at least one, and all with no cap" {
    try t.expectEqual(@as(u32, 1), try lingerers(3, 3));
    try t.expectEqual(@as(u32, 4), try lingerers(0, 4));
}

test "mayLinger: a place is free again when a waiting connection is released" {
    var g = testGuard();
    defer g.deinit();
    g.limits.max_total = 16; // two may wait
    const a = g.admit(t.io, 0, fakeStream(1), null).?;
    const b = g.admit(t.io, 0, fakeStream(2), null).?;
    defer g.release(t.io, b);
    const c = g.admit(t.io, 0, fakeStream(3), null).?;
    defer g.release(t.io, c);
    try t.expect(g.mayLinger(t.io, a));
    try t.expect(g.mayLinger(t.io, b));
    try t.expect(!g.mayLinger(t.io, c));
    g.release(t.io, a);
    try t.expect(g.mayLinger(t.io, c));
}

var seen: [32]refused.Record = undefined;
var seen_len: usize = 0;
var seen_locked: bool = false;
fn fakeRecord(context: ?*anyopaque, r: refused.Record) void {
    const g: *Guard = @ptrCast(@alignCast(context.?));
    if (g.mutex.tryLock()) g.mutex.unlock(t.io) else seen_locked = true;
    seen[seen_len] = r;
    seen_len += 1;
}

fn watchRefusals(g: *Guard, l: *refused.Log) void {
    seen_len = 0;
    seen_locked = false;
    l.sink = .{ .context = g, .recordFn = fakeRecord };
    g.refusals = l;
}

/// The reasons written since the last call, each written with the registry unlocked.
fn expectSeen(g: *Guard, reasons: []const refused.Reason) !void {
    g.writeDeferred(t.io);
    try t.expectEqual(reasons.len, seen_len);
    for (reasons, seen[0..seen_len]) |want, got| try t.expectEqual(want, got.reason);
    try t.expect(!seen_locked);
    seen_len = 0;
}

/// A read that brings bytes in.
fn receive(g: *Guard, c: *Conn, now_ms: i64) void {
    g.readBegins(t.io, c, now_ms);
    g.readEnds(t.io, c, now_ms, true);
}

test "refusals: a silent connection and a slow header are told apart" {
    var g = testGuard();
    defer g.deinit();
    var l: refused.Log = .{};
    watchRefusals(&g, &l);
    const silent = accept(&g, 1);
    defer g.release(t.io, silent);
    const slow = accept(&g, 2);
    defer g.release(t.io, slow);
    g.readBegins(t.io, silent, 0);
    receive(&g, slow, 1);
    g.readBegins(t.io, slow, 2);
    g.sweep(t.io, 10);
    g.writeDeferred(t.io);
    try expectSeen(&g, &.{ .no_data_timeout, .header_timeout });
    g.closing(t.io, 11, silent);
    g.closing(t.io, 11, slow);
    try expectSeen(&g, &.{});
}

test "refusals: a header the peer gave up, but not a connection that sent nothing" {
    var g = testGuard();
    defer g.deinit();
    var l: refused.Log = .{};
    watchRefusals(&g, &l);
    {
        const c = accept(&g, 1);
        defer g.release(t.io, c);
        receive(&g, c, 0);
        g.closing(t.io, 1, c);
        try expectSeen(&g, &.{.incomplete});
    }
    {
        const c = accept(&g, 1);
        defer g.release(t.io, c);
        g.readBegins(t.io, c, 0);
        g.readEnds(t.io, c, 0, false);
        g.closing(t.io, 1, c);
        try expectSeen(&g, &.{});
    }
    { // a keep-alive connection closed between requests, then one closed in the middle of the next
        const c = accept(&g, 1);
        defer g.release(t.io, c);
        receive(&g, c, 0);
        g.answerBegins(t.io, c);
        g.requestDone(t.io, c);
        g.answerDone(t.io, c);
        g.readBegins(t.io, c, 1);
        g.readEnds(t.io, c, 1, false);
        g.closing(t.io, 2, c);
        try expectSeen(&g, &.{});
        receive(&g, c, 3);
        g.closing(t.io, 4, c);
        try expectSeen(&g, &.{.incomplete});
    }
    { // gone in mid-upload: the request has its access line
        const c = accept(&g, 1);
        defer g.release(t.io, c);
        receive(&g, c, 0);
        g.answerBegins(t.io, c);
        g.bodyStarts(t.io, c, 0);
        g.closing(t.io, 1, c);
        try expectSeen(&g, &.{});
    }
}

test "refusals: what comes in after the server hung up is not a request" {
    var g = testGuard();
    defer g.deinit();
    var l: refused.Log = .{};
    watchRefusals(&g, &l);
    const c = accept(&g, 1);
    defer g.release(t.io, c);
    receive(&g, c, 0);
    g.answerBegins(t.io, c);
    g.requestDone(t.io, c);
    g.answerDone(t.io, c);
    try t.expect(g.mayLinger(t.io, c));
    receive(&g, c, 1);
    g.readBegins(t.io, c, 2);
    g.sweep(t.io, 1000);
    g.writeDeferred(t.io);
    g.closing(t.io, 1001, c);
    try expectSeen(&g, &.{});
}

test "refusals: keep-alive timeouts and timeouts while answering are not refusals" {
    var g = testGuard();
    defer g.deinit();
    var l: refused.Log = .{};
    watchRefusals(&g, &l);
    const idle = accept(&g, 1);
    defer g.release(t.io, idle);
    receive(&g, idle, 0);
    g.answerBegins(t.io, idle);
    g.answerDone(t.io, idle);
    g.readBegins(t.io, idle, 0);
    const body = accept(&g, 2);
    defer g.release(t.io, body);
    receive(&g, body, 0);
    g.answerBegins(t.io, body);
    g.bodyStarts(t.io, body, 0);
    g.readBegins(t.io, body, 0);
    g.sweep(t.io, 1000);
    g.writeDeferred(t.io);
    try t.expect(idle.cut and body.cut);
    try expectSeen(&g, &.{});
}

test "refusals: a status written with no request being answered is a refusal, once per connection" {
    var g = testGuard();
    defer g.deinit();
    var l: refused.Log = .{};
    watchRefusals(&g, &l);
    const bad = accept(&g, 1);
    defer g.release(t.io, bad);
    receive(&g, bad, 0);
    g.responding(t.io, 1, bad, 431);
    g.responding(t.io, 1, bad, 431);
    g.writeDeferred(t.io);
    try t.expectEqual(@as(?u16, 431), seen[0].status);
    try expectSeen(&g, &.{.invalid});
    g.writeBegins(t.io, bad, 1);
    g.sweep(t.io, 1000); // the refusal is not taken: cut, and not recorded again
    g.writeDeferred(t.io);
    g.closing(t.io, 1001, bad);
    try expectSeen(&g, &.{});

    const piped = accept(&g, 2);
    defer g.release(t.io, piped);
    g.answerBegins(t.io, piped);
    g.responding(t.io, 0, piped, 200);
    try expectSeen(&g, &.{});
    g.answerDone(t.io, piped);
    g.responding(t.io, 0, piped, 400);
    try expectSeen(&g, &.{.invalid});
}

test "refusals: the caps say who was turned away and who made room" {
    var g = testGuard();
    defer g.deinit();
    var l: refused.Log = .{};
    watchRefusals(&g, &l);
    g.warn_fn = fakeWarn;
    const key: throttle.Key = @splat(7);
    const a = g.admit(t.io, 0, fakeStream(1), key).?;
    defer g.release(t.io, a);
    const b = g.admit(t.io, 0, fakeStream(2), key).?;
    defer g.release(t.io, b);
    try t.expect(g.admit(t.io, 0, fakeStream(3), key) == null);
    try expectSeen(&g, &.{.max_connections_per_ip});
    const c = accept(&g, 3);
    defer g.release(t.io, c);
    try t.expect(g.admit(t.io, 0, fakeStream(4), null) == null);
    try expectSeen(&g, &.{.max_connections});
    g.requestDone(t.io, c);
    g.readBegins(t.io, c, 1);
    const d = accept(&g, 4);
    defer g.release(t.io, d);
    try expectSeen(&g, &.{.evicted});
}

test "refusals: the watchdog writes the count a window left out" {
    var g = testGuard();
    defer g.deinit();
    var l: refused.Log = .{};
    watchRefusals(&g, &l);
    for (0..12) |_| {
        const c = accept(&g, 1);
        defer g.release(t.io, c);
        g.readBegins(t.io, c, 0);
        g.sweep(t.io, 10);
        g.writeDeferred(t.io);
    }
    try t.expectEqual(@as(usize, 10), seen_len);
    seen_len = 0;
    g.sweep(t.io, 60_010);
    g.writeDeferred(t.io);
    try t.expectEqual(@as(?u64, 2), seen[0].suppressed);
    try expectSeen(&g, &.{.no_data_timeout});
}

test "refusals: the 503 of a server that is stopping is not a refusal" {
    var g = testGuard();
    defer g.deinit();
    var l: refused.Log = .{};
    watchRefusals(&g, &l);
    const c = accept(&g, 1);
    defer g.release(t.io, c);
    receive(&g, c, 0);
    g.responding(t.io, 1, c, 503);
    try expectSeen(&g, &.{});
}

test "refusals: the watchdog counts, and leaves the writing to another task" {
    var g = testGuard();
    defer g.deinit();
    var l: refused.Log = .{};
    watchRefusals(&g, &l);
    const c = accept(&g, 1);
    defer g.release(t.io, c);
    g.readBegins(t.io, c, 0);
    g.sweep(t.io, 10);
    try t.expectEqual(@as(usize, 0), seen_len);
    try expectSeen(&g, &.{.no_data_timeout});
    g.writeDeferred(t.io);
    try expectSeen(&g, &.{});
}

var cut_count: u32 = 0;
var cut_unlocked: bool = false;
fn fakeCut(g: *Guard, phase: Phase, waiting: Waiting, n: u32) void {
    if (phase == .first and waiting == .read) cut_count += n;
    if (g.mutex.tryLock()) {
        cut_unlocked = true;
        g.mutex.unlock(t.io);
    }
}

test "a connection that timed out is logged by the writer, not by the watchdog" {
    cut_count = 0;
    cut_unlocked = false;
    var g = testGuard();
    defer g.deinit();
    g.cut_fn = fakeCut;
    const a = accept(&g, 1);
    defer g.release(t.io, a);
    const b = accept(&g, 2);
    defer g.release(t.io, b);
    g.readBegins(t.io, a, 0);
    g.readBegins(t.io, b, 0);
    g.sweep(t.io, 10);
    try t.expectEqual(@as(u32, 0), cut_count);
    g.writeDeferred(t.io);
    try t.expectEqual(@as(u32, 2), cut_count);
    try t.expect(cut_unlocked);
    g.writeDeferred(t.io);
    try t.expectEqual(@as(u32, 2), cut_count);
}

test "refusals: every line waits for the writer, so a count stays ahead of the next window's lines" {
    var g = testGuard();
    defer g.deinit();
    var l: refused.Log = .{};
    watchRefusals(&g, &l);
    for (0..12) |_| {
        const c = accept(&g, 1);
        defer g.release(t.io, c);
        receive(&g, c, 0);
        g.closing(t.io, 1, c);
    }
    try t.expectEqual(@as(usize, 0), seen_len);
    g.writeDeferred(t.io);
    try t.expectEqual(@as(usize, 10), seen_len);
    seen_len = 0;
    const c = accept(&g, 1);
    defer g.release(t.io, c);
    receive(&g, c, 60_001);
    g.closing(t.io, 60_001, c);
    try t.expectEqual(@as(usize, 0), seen_len);
    g.writeDeferred(t.io);
    try t.expectEqual(@as(?u64, 2), seen[0].suppressed);
    try t.expect(seen[1].suppressed == null);
    try expectSeen(&g, &.{ .incomplete, .incomplete });
}
