# zup Connection Guard Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** zup cuts slow clients, caps concurrent connections and rate-limits `POST /api/upload` by itself.

**Architecture:** `src/conn_guard.zig` keeps a registry of connections and one watchdog task that `shutdown`s expired ones; thin wrappers around the std stream Reader and Writer record when a connection is waiting on its socket. `src/upload_limit.zig` wraps two `throttle.Limiter`s for the upload endpoint. Integration tests run against `zup-dev` (no database).

**Tech Stack:** Zig 0.17.1, `std.Io.Threaded`, `std.http.Server`, Python 3 (standard library only) for the integration test.

**Spec:** `docs/superpowers/specs/2026-12-24-zup-connection-guard-design.md`

## Global Constraints

- Linux only; `zig build test` and `zig build dev-build` work on this machine, the production binary does not (no MariaDB headers).
- Defaults: `HEADER_TIMEOUT=10`, `KEEPALIVE_TIMEOUT=120`, `IO_TIMEOUT=30`, `BODY_TIMEOUT=600` (each 1..86400); `MAX_CONNECTIONS=256`, `MAX_CONNECTIONS_PER_IP=32` (0..65535, 0 off); `UPLOAD_RATE_LIMIT=60`, `UPLOAD_FAILURE_LIMIT=10` (0..10000, 0 off).
- Window of the upload limits: 60 s. Refusal: status 429, `Retry-After`, body `["Too Many Requests"]`, connection closed.
- Deadlines count only while the connection waits on its socket. Write and keep-alive deadlines restart whenever `SIOCOUTQ` changes.
- No `SO_RCVTIMEO` / `SO_SNDTIMEO`.
- Timeouts close without a response and log at `debug`. Cap hits log at `warn`, at most once a minute per kind.
- Commit messages: subject line only, plus `Co-Authored-By: Claude Code <noreply@anthropic.com>`.
- Docs in Japanese; code comments in English, in the style of the surrounding code.
- `zig fmt --check src build.zig build.zig.zon` must pass before every commit.

## Review Focus

1. A slow but legitimate download of a large file must finish, also while the response already sits in the kernel and the server waits for the next request (test: `slow download completes`).
2. A reverse proxy that is missing from `TRUSTED_PROXIES` is capped at 32: the warning must name `TRUSTED_PROXIES` (test in Task 3: `per-source cap logs TRUSTED_PROXIES`).
3. The server must survive a client that disconnects while being timed out or evicted: no panic, no leaked count (test: `server still answers and logged no panic`).
4. `scripts/e2e.sh` uploads more than 60 files from one address: it must switch the upload limits off (Task 4).
5. Many idle keep-alive connections must not lock new clients out (test: `idle keep-alive is evicted when full`).

---

## File Structure

| File | Responsibility |
|---|---|
| `src/config.zig` | the eight new settings |
| `src/conn_guard.zig` (new) | registry, caps, deadlines, watchdog, Reader/Writer wrappers |
| `src/upload_limit.zig` (new) | the two upload limits |
| `src/server.zig` | registers connections, marks phases, applies upload limits |
| `src/main.zig`, `src/dev_main.zig` | create the guard and limits; dev server takes `KEY=VALUE` arguments |
| `scripts/conn_test.py` (new) | integration test against `zup-dev` |
| `.github/workflows/ci.yml`, `scripts/e2e.sh` | run the test; switch upload limits off in e2e |

### Task 1: Settings

**Files:** Modify `src/config.zig` (struct `Config`, `load`, tests).

**Interfaces:**
- Produces: `Config.header_timeout`, `.keepalive_timeout`, `.io_timeout`, `.body_timeout`, `.max_connections`, `.max_connections_per_ip`, `.upload_rate_limit`, `.upload_failure_limit`, all `u32` with the defaults above.

- [ ] **Step 1: Write the failing test** (append to `src/config.zig`)

```zig
test "connection guard settings: defaults and bounds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const d = try loadWith(arena, "");
    try std.testing.expectEqual(@as(u32, 10), d.header_timeout);
    try std.testing.expectEqual(@as(u32, 120), d.keepalive_timeout);
    try std.testing.expectEqual(@as(u32, 30), d.io_timeout);
    try std.testing.expectEqual(@as(u32, 600), d.body_timeout);
    try std.testing.expectEqual(@as(u32, 256), d.max_connections);
    try std.testing.expectEqual(@as(u32, 32), d.max_connections_per_ip);
    try std.testing.expectEqual(@as(u32, 60), d.upload_rate_limit);
    try std.testing.expectEqual(@as(u32, 10), d.upload_failure_limit);

    const c = try loadWith(arena, "HEADER_TIMEOUT=1\nKEEPALIVE_TIMEOUT=86400\nMAX_CONNECTIONS=0\nUPLOAD_RATE_LIMIT=0\n");
    try std.testing.expectEqual(@as(u32, 1), c.header_timeout);
    try std.testing.expectEqual(@as(u32, 86400), c.keepalive_timeout);
    try std.testing.expectEqual(@as(u32, 0), c.max_connections);
    try std.testing.expectEqual(@as(u32, 0), c.upload_rate_limit);

    for ([_][]const u8{
        "HEADER_TIMEOUT=0\n",           "KEEPALIVE_TIMEOUT=0\n",          "IO_TIMEOUT=86401\n",
        "BODY_TIMEOUT=x\n",             "MAX_CONNECTIONS=65536\n",        "MAX_CONNECTIONS_PER_IP=-1\n",
        "UPLOAD_RATE_LIMIT=10001\n",    "UPLOAD_FAILURE_LIMIT=10001\n",
    }) |bad| {
        try std.testing.expectError(error.InvalidSetting, loadWith(arena, bad));
    }
}
```

- [ ] **Step 2: Run** `zig build test` — Expected: compile error `no field named 'header_timeout'`.

- [ ] **Step 3: Implement.** Add to `Config` after `login_rate_limit`:

```zig
    /// Connection guard (spec 2026-12-24-zup-connection-guard), seconds.
    header_timeout: u32 = 10,
    keepalive_timeout: u32 = 120,
    io_timeout: u32 = 30,
    body_timeout: u32 = 600,
    /// Concurrent connections, in all and per untrusted source; 0: no limit.
    max_connections: u32 = 256,
    max_connections_per_ip: u32 = 32,
    /// `POST /api/upload` per source and minute, all requests and refused keys; 0: no limit.
    upload_rate_limit: u32 = 60,
    upload_failure_limit: u32 = 10,
```

In `load`, after `login_rate_limit`:

```zig
    const header_timeout = try parseBounded(u32, lookup.get("HEADER_TIMEOUT"), 10, 1, 86400);
    const keepalive_timeout = try parseBounded(u32, lookup.get("KEEPALIVE_TIMEOUT"), 120, 1, 86400);
    const io_timeout = try parseBounded(u32, lookup.get("IO_TIMEOUT"), 30, 1, 86400);
    const body_timeout = try parseBounded(u32, lookup.get("BODY_TIMEOUT"), 600, 1, 86400);
    const max_connections = try parseBounded(u32, lookup.get("MAX_CONNECTIONS"), 256, 0, 65535);
    const max_connections_per_ip = try parseBounded(u32, lookup.get("MAX_CONNECTIONS_PER_IP"), 32, 0, 65535);
    const upload_rate_limit = try parseBounded(u32, lookup.get("UPLOAD_RATE_LIMIT"), 60, 0, 10000);
    const upload_failure_limit = try parseBounded(u32, lookup.get("UPLOAD_FAILURE_LIMIT"), 10, 0, 10000);
```

and in the returned struct:

```zig
        .header_timeout = header_timeout,
        .keepalive_timeout = keepalive_timeout,
        .io_timeout = io_timeout,
        .body_timeout = body_timeout,
        .max_connections = max_connections,
        .max_connections_per_ip = max_connections_per_ip,
        .upload_rate_limit = upload_rate_limit,
        .upload_failure_limit = upload_failure_limit,
```

- [ ] **Step 4: Run** `zig build test` — Expected: PASS.
- [ ] **Step 5: Commit** `git commit -am "feat: add the connection guard settings"`

### Task 2: Guard core

**Files:** Create `src/conn_guard.zig`; modify `src/all_tests.zig` (add `_ = @import("conn_guard.zig");`).

**Interfaces:**
- Consumes: `throttle.Key`.
- Produces:
  - `Limits{ header_ms, keepalive_ms, io_ms, body_ms: i64, max_total, max_per_source: u32 }`
  - `Guard.init(gpa, limits) Guard`, `Guard.deinit()`
  - `admit(io, now_ms, stream: Io.net.Stream, source: ?throttle.Key) ?*Conn`
  - `release(io, *Conn)`, `requestDone(io, *Conn)`, `bodyStarts(io, *Conn, now_ms)`
  - `readBegins(io, *Conn, now_ms)`, `readEnds(io, *Conn, now_ms, got: bool)`, `writeBegins(io, *Conn, now_ms)`, `writeEnds(io, *Conn)`
  - `sweep(io, now_ms)`, `run(io) Io.Cancelable!void`
  - fields `shutdown_fn`, `outq_fn` (replaced by tests)

- [ ] **Step 1: Write the module with tests and stubbed logic.** Create the file with everything in Step 3 except that the bodies of `admit` and `sweep` are `return null;` and `return;`, then the tests below. 

```zig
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
```

- [ ] **Step 2: Run** `zig build test` — Expected: FAIL in the `conn_guard` tests (`admit` returns null).

- [ ] **Step 3: Implement.** The module (above the tests):

```zig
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

    pub fn init(gpa: std.mem.Allocator, limits: Limits) Guard {
        return .{ .gpa = gpa, .limits = limits };
    }

    pub fn deinit(self: *Guard) void {
        self.per_source.deinit(self.gpa);
    }

    /// Registers a new connection, or returns null when it must be closed at once.
    pub fn admit(self: *Guard, io: Io, now_ms: i64, stream: Io.net.Stream, source: ?throttle.Key) ?*Conn {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (source) |k| {
            const n = self.per_source.get(k) orelse 0;
            if (self.limits.max_per_source != 0 and n >= self.limits.max_per_source) {
                if (due(&self.warned_source_ms, now_ms)) log.warn("a source reached MAX_CONNECTIONS_PER_IP ({d}); if it is your reverse proxy, add it to TRUSTED_PROXIES", .{self.limits.max_per_source});
                return null;
            }
        }
        if (self.limits.max_total != 0 and self.count >= self.limits.max_total) {
            if (due(&self.warned_total_ms, now_ms)) log.warn("MAX_CONNECTIONS ({d}) reached", .{self.limits.max_total});
            if (!self.evictIdle(io)) return null;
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
    fn evictIdle(self: *Guard, io: Io) bool {
        var best: ?*Conn = null;
        var it = self.list.first;
        while (it) |node| : (it = node.next) {
            const c: *Conn = @fieldParentPtr("node", node);
            if (c.cut or c.phase != .idle or c.waiting != .read) continue;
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
```

- [ ] **Step 4: Run** `zig build test` — Expected: PASS.
- [ ] **Step 5: Commit** `git add src/conn_guard.zig src/all_tests.zig && git commit -m "feat: add the connection registry, caps and deadlines"`

### Task 3: Wire the guard into the server

**Files:** Create `scripts/conn_test.py`; modify `src/conn_guard.zig`, `src/server.zig`, `src/main.zig`, `src/dev_main.zig`, `.github/workflows/ci.yml`.

**Interfaces:**
- Consumes: Task 2.
- Produces: `conn_guard.Reader.init(self: *Reader, stream, io, buffer, guard, conn)` and the same for `conn_guard.Writer`; the std interface is `.inner.interface`; `server.App` field `guard: *conn_guard.Guard`; `zup-dev <dir> [KEY=VALUE...]`.

- [ ] **Step 1: Write the failing integration test** `scripts/conn_test.py` (mode 755):

```python
#!/usr/bin/env python3
"""Connection guard against the in-memory dev server: zig build dev-build && scripts/conn_test.py"""
import os, shutil, socket, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
BIN = os.environ.get("ZUP_DEV_BIN", os.path.join(HERE, "..", "zig-out", "bin", "zup-dev"))
ADDR = ("127.0.0.1", 18080)
PASS = FAIL = 0
TIMES = ["HEADER_TIMEOUT=2", "KEEPALIVE_TIMEOUT=3", "IO_TIMEOUT=3", "BODY_TIMEOUT=6"]


def check(name, ok, detail=""):
    global PASS, FAIL
    if ok:
        PASS += 1
        print("ok   -", name)
    else:
        FAIL += 1
        print("FAIL -", name, detail)


class Server:
    def __init__(self, *settings):
        self.settings = list(settings)

    def __enter__(self):
        self.work = tempfile.mkdtemp()
        self.log = open(os.path.join(self.work, "log"), "w+")
        self.p = subprocess.Popen([BIN, self.work] + self.settings, stdout=self.log, stderr=self.log)
        for _ in range(100):
            try:
                socket.create_connection(ADDR, 1).close()
                time.sleep(0.2)
                return self
            except OSError:
                time.sleep(0.1)
        raise SystemExit("server did not start")

    def output(self):
        self.log.seek(0)
        return self.log.read()

    def __exit__(self, *exc):
        self.p.kill()
        self.p.wait()
        self.log.close()
        shutil.rmtree(self.work, ignore_errors=True)


def conn(rcvbuf=None):
    s = socket.socket()
    if rcvbuf:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
    s.settimeout(15)
    s.connect(ADDR)
    return s


def closed_within(s, seconds):
    """Seconds until the server closed the connection, or None."""
    t = time.time()
    s.settimeout(seconds)
    try:
        while s.recv(65536):
            pass
    except socket.timeout:
        return None
    except OSError:
        pass
    return time.time() - t


def trickle_until_closed(s, data, every, limit):
    """Sends one byte per `every` seconds; the seconds until the server closed, or None within `limit`."""
    t = time.time()
    i = 0
    s.settimeout(every)
    while time.time() - t < limit:
        try:
            if i < len(data):
                s.send(data[i:i + 1])
                i += 1
            if not s.recv(65536):
                return time.time() - t
        except socket.timeout:
            pass
        except OSError:
            return time.time() - t
    return None


def read_response(s):
    data = b""
    while b"\r\n\r\n" not in data:
        more = s.recv(65536)
        if not more:
            return 0, {}, b""
        data += more
    head, body = data.split(b"\r\n\r\n", 1)
    lines = head.decode().split("\r\n")
    headers = dict((k.lower(), v.strip()) for k, v in (l.split(":", 1) for l in lines[1:]))
    while len(body) < int(headers.get("content-length", 0)):
        more = s.recv(65536)
        if not more:
            break
        body += more
    return int(lines[0].split()[1]), headers, body


def get(s, path, extra=""):
    s.sendall(f"GET {path} HTTP/1.1\r\nHost: files.localhost\r\n{extra}\r\n".encode())


def upload_bytes(content, key="devkey", name="a.bin"):
    b = b"XbOuNdArY"
    body = (b"--" + b + b'\r\nContent-Disposition: form-data; name="key"\r\n\r\n' + key.encode() + b"\r\n"
            + b"--" + b + b'\r\nContent-Disposition: form-data; name="file"; filename="' + name.encode() + b'"\r\n\r\n'
            + content + b"\r\n--" + b + b"--\r\n")
    head = (f"POST /api/upload HTTP/1.1\r\nHost: files.localhost\r\nContent-Type: multipart/form-data; boundary={b.decode()}\r\n"
            f"Content-Length: {len(body)}\r\n\r\n").encode()
    return head, body


def upload(content, **kw):
    s = conn()
    head, body = upload_bytes(content, **kw)
    try:
        s.sendall(head + body)
    except OSError:
        pass
    r = read_response(s)
    s.close()
    return r


def alive():
    s = conn()
    get(s, "/nothing.txt")
    ok = read_response(s)[0] == 404
    s.close()
    return ok


def timeouts():
    with Server(*TIMES, "PER_UPLOAD_LIMIT=20") as srv:
        took = closed_within(conn(), 8)
        check("a silent connection is closed", took is not None and 1.0 <= took <= 5, took)

        took = trickle_until_closed(conn(), b"GET / HTTP/1.1\r\nHost: a\r\nX: " + b"y" * 60, 0.3, 10)
        check("a trickled header is cut", took is not None and 1.0 <= took <= 5, took)

        s = conn()
        statuses = []
        for _ in range(2):
            get(s, "/nothing.txt")
            statuses.append(read_response(s)[0])
            time.sleep(1.5)
        took = closed_within(s, 8)
        check("keep-alive serves a second request", statuses == [404, 404], statuses)
        check("then the idle connection is closed", took is not None and took <= 4, took)

        head, _ = upload_bytes(b"x" * 1000)
        s = conn()
        s.sendall(head)
        took = closed_within(s, 9)
        check("a stalled body is cut", took is not None and took <= 5, took)

        s = conn()
        s.sendall(head)
        took = trickle_until_closed(s, b"-" * 30, 1.0, 14)
        check("an endlessly trickled body is cut by the total", took is not None and 5 <= took <= 9, took)

        head, body = upload_bytes(b"s" * 5000, name="slow.bin")
        s = conn()
        s.sendall(head)
        step = len(body) // 8 + 1
        for i in range(0, len(body), step):
            time.sleep(0.5)
            s.sendall(body[i:i + step])
        status = read_response(s)[0]
        check("a slow but steady upload is kept", status == 201, status)

        big = os.urandom(16_000_000)
        status, _, reply = upload(big, name="big.bin")
        check("big upload", status == 201, status)
        name = reply.decode().split('"url":"')[1].split('"')[0].rsplit("/", 1)[1]

        s = conn(rcvbuf=64 * 1024)
        get(s, "/" + name)
        got = b""
        t = time.time()
        while time.time() - t < 10:
            got += s.recv(65536)
            time.sleep(0.25)
        while len(got.split(b"\r\n\r\n", 1)[-1]) < len(big):
            more = s.recv(1 << 20)
            if not more:
                break
            got += more
        check("slow download completes", got.split(b"\r\n\r\n", 1)[-1] == big, len(got))
        s.close()

        s = conn(rcvbuf=64 * 1024)
        get(s, "/" + name)
        time.sleep(8)
        n = 0
        try:
            while True:
                more = s.recv(1 << 20)
                if not more:
                    break
                n += len(more)
        except OSError:
            pass
        check("a client that does not read is cut", n < len(big), n)
        s.close()
        check("server still answers and logged no panic", alive() and "panic" not in srv.output(), srv.output()[-500:])


def caps():
    with Server("MAX_CONNECTIONS_PER_IP=3", "TRUSTED_PROXIES=") as srv:
        held = [conn() for _ in range(3)]
        time.sleep(0.2)
        took = closed_within(conn(), 3)
        check("the fourth connection of one source is closed", took is not None and took < 2, took)
        check("per-source cap logs TRUSTED_PROXIES", "TRUSTED_PROXIES" in srv.output(), srv.output())
        for s in held:
            s.close()
        time.sleep(0.3)
        check("closed connections free their places", alive())

    with Server("MAX_CONNECTIONS_PER_IP=3") as srv:
        held = [conn() for _ in range(10)]
        time.sleep(0.2)
        check("a trusted proxy has no per-source cap", alive())
        for s in held:
            s.close()

    with Server("MAX_CONNECTIONS=3") as srv:
        held = []
        for _ in range(3):
            s = conn()
            get(s, "/nothing.txt")
            read_response(s)
            held.append(s)
            time.sleep(0.1)
        check("idle keep-alive is evicted when full", alive())
        took = closed_within(held[0], 2)
        check("the longest idle one went", took is not None, took)
        for s in held:
            s.close()
        time.sleep(0.3)

        busy = [conn() for _ in range(3)]
        time.sleep(0.2)
        took = closed_within(conn(), 3)
        check("with nobody idle the new one is closed", took is not None and took < 2, took)
        for s in busy:
            s.close()


timeouts()
caps()
print(f"{PASS} passed, {FAIL} failed")
sys.exit(1 if FAIL else 0)
```

- [ ] **Step 2: Run** `zig build dev-build && scripts/conn_test.py` — Expected: FAIL, the first check being `a silent connection is closed` (the dev server ignores the settings). `big upload` also fails at this point; the script may stop there with a traceback. That counts as the red run.

- [ ] **Step 3: Add the wrappers** to `src/conn_guard.zig` (below `Guard`):

```zig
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
```

- [ ] **Step 4: Wire `src/server.zig`.**

Add `const conn_guard = @import("conn_guard.zig");` and `const throttle = @import("web/throttle.zig");`; add the field `guard: *conn_guard.Guard,` after `ui`.

In `serve`, after `defer group.cancel(self.io);`:

```zig
            group.concurrent(self.io, watch, .{self}) catch |err| {
                log.err("cannot start the connection watchdog: {s}", .{@errorName(err)});
                return;
            };
```

and replace the `group.concurrent(self.io, connection, ...)` line with:

```zig
                const now_ms = Io.Timestamp.now(self.io, .awake).toMilliseconds();
                const conn = self.guard.admit(self.io, now_ms, stream, self.sourceOf(stream.socket.address)) orelse {
                    stream.close(self.io);
                    continue;
                };
                group.concurrent(self.io, connection, .{ self, stream, conn }) catch {
                    self.guard.release(self.io, conn);
                    stream.close(self.io);
                };
```

Add:

```zig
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
```

Replace the start of `connection`:

```zig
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
```

In the loop: pass `conn` to `handle`, and after the `if (!keep or !client_keep_alive) return;` line add `self.guard.requestDone(self.io, conn);`.

`handle` takes `conn: *conn_guard.Conn` and passes it to `handleUpload` and `handleUi`. In both, immediately before the body reader is created (`req.readerExpectContinue` / `req.readerExpectNone`):

```zig
                self.guard.bodyStarts(self.io, conn, Io.Timestamp.now(self.io, .awake).toMilliseconds());
```

- [ ] **Step 5: Create the guard** in `src/main.zig` and `src/dev_main.zig`, before `var app`:

```zig
    var guard = conn_guard.Guard.init(init.gpa, .{
        .header_ms = @as(i64, cfg.header_timeout) * 1000,
        .keepalive_ms = @as(i64, cfg.keepalive_timeout) * 1000,
        .io_ms = @as(i64, cfg.io_timeout) * 1000,
        .body_ms = @as(i64, cfg.body_timeout) * 1000,
        .max_total = cfg.max_connections,
        .max_per_source = cfg.max_connections_per_ip,
    });
    defer guard.deinit();
```

with `const conn_guard = @import("conn_guard.zig");` and `.guard = &guard,` in the `app` literal. In `src/dev_main.zig`, after `var cfg` (import `proxy.zig`):

```zig
    // Settings for tests: KEY=VALUE after the storage directory.
    while (args.next()) |arg| {
        const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return error.BadSetting;
        const key = arg[0..eq];
        const value = arg[eq + 1 ..];
        if (std.mem.eql(u8, key, "TRUSTED_PROXIES")) {
            cfg.trusted_proxies = try proxy.parseCidrList(init.arena.allocator(), value);
            continue;
        }
        const n = try std.fmt.parseInt(u32, value, 10);
        if (std.mem.eql(u8, key, "PER_UPLOAD_LIMIT")) cfg.per_upload_limit = @as(u64, n) * 1_000_000 //
        else if (std.mem.eql(u8, key, "HEADER_TIMEOUT")) cfg.header_timeout = n //
        else if (std.mem.eql(u8, key, "KEEPALIVE_TIMEOUT")) cfg.keepalive_timeout = n //
        else if (std.mem.eql(u8, key, "IO_TIMEOUT")) cfg.io_timeout = n //
        else if (std.mem.eql(u8, key, "BODY_TIMEOUT")) cfg.body_timeout = n //
        else if (std.mem.eql(u8, key, "MAX_CONNECTIONS")) cfg.max_connections = n //
        else if (std.mem.eql(u8, key, "MAX_CONNECTIONS_PER_IP")) cfg.max_connections_per_ip = n //
        else if (std.mem.eql(u8, key, "UPLOAD_RATE_LIMIT")) cfg.upload_rate_limit = n //
        else if (std.mem.eql(u8, key, "UPLOAD_FAILURE_LIMIT")) cfg.upload_failure_limit = n //
        else return error.BadSetting;
    }
```

- [ ] **Step 6: Run** `zig build test && zig build dev-build && scripts/conn_test.py && scripts/smoke.sh` — Expected: all pass, `conn_test.py` ending in `0 failed`.
- [ ] **Step 7: Run once in the production mode** `zig build dev-build --release=safe && scripts/conn_test.py` — Expected: `0 failed`.
- [ ] **Step 8: CI.** In `.github/workflows/ci.yml`, in the step `Dev server and HTTP smoke test`, add `scripts/conn_test.py` after `scripts/smoke.sh`.
- [ ] **Step 9: Commit** `git add -A src scripts .github && git commit -m "feat: cut slow clients and cap concurrent connections"`

### Task 4: Upload limits

**Files:** Create `src/upload_limit.zig`; modify `src/all_tests.zig`, `src/server.zig`, `src/main.zig`, `src/dev_main.zig`, `scripts/conn_test.py`, `scripts/e2e.sh`.

**Interfaces:**
- Consumes: `throttle.Limiter.tryAcquire/release`, `throttle.sourceKey`, Task 1 settings.
- Produces: `UploadLimits.init(gpa, rate: u32, failures: u32)`, `.deinit()`, `.begin(io, now_ms, client_ip) Verdict` (`union(enum){ ok: throttle.Key, retry_after: u32 }`), `.end(io, key, status: u16)`; `server.App` field `uploads: *upload_limit.UploadLimits`.

- [ ] **Step 1: Write the failing tests** — create `src/upload_limit.zig` with the code of Step 3, `begin` stubbed as `return .{ .ok = throttle.sourceKey(client_ip) };`, plus:

```zig
const t = std.testing;

test "every request counts toward the total" {
    var l = UploadLimits.init(t.allocator, 2, 0);
    defer l.deinit();
    for (0..2) |_| l.end(t.io, l.begin(t.io, 0, "192.0.2.1").ok, 201);
    try t.expectEqual(@as(u32, 60), l.begin(t.io, 0, "192.0.2.1").retry_after);
    _ = l.begin(t.io, 0, "192.0.2.2").ok; // another source
    _ = l.begin(t.io, 60_000, "192.0.2.1").ok; // a new window
}

test "only refused keys count toward the failures" {
    var l = UploadLimits.init(t.allocator, 0, 2);
    defer l.deinit();
    for (0..5) |_| l.end(t.io, l.begin(t.io, 0, "192.0.2.1").ok, 201);
    for (0..2) |_| l.end(t.io, l.begin(t.io, 0, "192.0.2.1").ok, 401);
    try t.expectEqual(@as(u32, 60), l.begin(t.io, 0, "192.0.2.1").retry_after);
}

test "zero switches a limit off" {
    var l = UploadLimits.init(t.allocator, 0, 0);
    defer l.deinit();
    for (0..100) |_| l.end(t.io, l.begin(t.io, 0, "192.0.2.1").ok, 401);
}
```

Add `_ = @import("upload_limit.zig");` to `src/all_tests.zig`, and to `scripts/conn_test.py` before `timeouts()`:

```python
def limits():
    with Server("UPLOAD_RATE_LIMIT=3", "UPLOAD_FAILURE_LIMIT=0"):
        codes = [upload(b"x%d" % i)[0] for i in range(3)]
        status, headers, body = upload(b"x")
        check("uploads within the rate are accepted", codes == [201] * 3, codes)
        check("the next one is refused", status == 429 and body == b'["Too Many Requests"]', (status, body))
        check("with Retry-After", 1 <= int(headers.get("retry-after", 0)) <= 60, headers)
    with Server("UPLOAD_FAILURE_LIMIT=2"):
        codes = [upload(b"y%d" % i)[0] for i in range(5)]
        check("good uploads do not count as failures", codes == [201] * 5, codes)
        codes = [upload(b"y", key="wrong")[0] for _ in range(2)]
        status = upload(b"y")[0]
        check("after two bad keys even a good one waits", codes == [401, 401] and status == 429, (codes, status))
```

and call `limits()` with the others.

- [ ] **Step 2: Run** `zig build test` — Expected: FAIL (`retry_after` never returned). `zig build dev-build && scripts/conn_test.py` — Expected: `the next one is refused` fails.

- [ ] **Step 3: Implement** `src/upload_limit.zig`:

```zig
//! The limits of `POST /api/upload` per source (spec 2026-12-24-zup-connection-guard, section 6):
//! all requests, and requests whose key was refused. A minute's window, in memory.
const std = @import("std");
const Io = std.Io;
const throttle = @import("web/throttle.zig");

pub const Verdict = union(enum) {
    /// Go on, and give the key back to `end`.
    ok: throttle.Key,
    /// Seconds until the source may try again.
    retry_after: u32,
};

pub const UploadLimits = struct {
    all: throttle.Limiter,
    failures: throttle.Limiter,

    pub fn init(gpa: std.mem.Allocator, rate: u32, failures: u32) UploadLimits {
        return .{
            .all = .{ .gpa = gpa, .max = rate, .evict_oldest = true },
            .failures = .{ .gpa = gpa, .max = failures, .evict_oldest = true },
        };
    }

    pub fn deinit(self: *UploadLimits) void {
        self.all.deinit();
        self.failures.deinit();
    }

    /// A failure is counted when the request starts, so that parallel attempts cannot pass together;
    /// `end` takes it back unless the key was refused.
    pub fn begin(self: *UploadLimits, io: Io, now_ms: i64, client_ip: []const u8) Verdict {
        const key = throttle.sourceKey(client_ip);
        if (self.all.max != 0) if (self.all.tryAcquire(io, now_ms, key)) |s| return .{ .retry_after = s };
        if (self.failures.max != 0) if (self.failures.tryAcquire(io, now_ms, key)) |s| return .{ .retry_after = s };
        return .{ .ok = key };
    }

    pub fn end(self: *UploadLimits, io: Io, key: throttle.Key, status: u16) void {
        if (self.failures.max != 0 and status != 401) self.failures.release(io, key);
    }
};
```

- [ ] **Step 4: Wire it.** `server.App` gets `uploads: *upload_limit.UploadLimits,`. At the top of `handleUpload`, after `json_header`:

```zig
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
```

and set `status = reply.status;` right before the final `req.respond(reply.body, ...)`. In `main.zig` and `dev_main.zig`, next to the guard:

```zig
    var uploads = upload_limit.UploadLimits.init(init.gpa, cfg.upload_rate_limit, cfg.upload_failure_limit);
    defer uploads.deinit();
```

with the import and `.uploads = &uploads,`.

In `scripts/e2e.sh`, both `env` commands that start a server (the main one and `start_extra`) get `UPLOAD_RATE_LIMIT=0 UPLOAD_FAILURE_LIMIT=0` next to `PER_UPLOAD_LIMIT=1`; then add, after the `stop_extra` of the `TRUSTED_PROXIES=10.255.255.255/32` block:

```sh
start_extra 18093 UPLOAD_RATE_LIMIT=1
curl -s -m 5 -o /dev/null -F key=E2EKEY -F "file=@$WORK/proto.txt" "http://127.0.0.1:18093/api/upload"
check "production binary: the upload limit answers 429" "429" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -F key=E2EKEY -F "file=@$WORK/proto.txt" "http://127.0.0.1:18093/api/upload")"
stop_extra
```

(`start_extra` appends `"$@"` after the fixed variables, so the later `UPLOAD_RATE_LIMIT=1` wins.)

- [ ] **Step 5: Run** `zig build test && zig build dev-build && scripts/conn_test.py && scripts/smoke.sh && sh -n scripts/e2e.sh` — Expected: all pass.
- [ ] **Step 6: Commit** `git add -A src scripts && git commit -m "feat: rate-limit uploads per source"`

### Task 5: Documentation

**Files:** `docs/ops.md`, `docs/docker.md`, `deploy/zup.env.example`, `deploy/docker/zup.env.example`, `README.md`.

- [ ] **Step 1: `docs/ops.md`.** After the bullet list of settings, add a section `## 接続の守り` with: the eight variables with defaults and ranges; that deadlines only count while waiting on the socket; that downloads have no total limit and need roughly 2 KB/s; that a proxy missing from `TRUSTED_PROXIES` is capped at 32 connections (the `warn` line); that upload limits count per client address, in memory, and that without `CLIENT_IP_HEADER` behind Cloudflare one edge counts as one source; that the reverse proxy is still required for TLS. Remove any sentence saying zup has no timeouts or connection cap (`grep -rn "タイムアウト\|同時接続" docs/*.md deploy README.md`).
- [ ] **Step 2: `docs/docker.md`,** section `Traefik 側で補うもの`: replace the list and its first sentence: zup now has timeouts, a connection cap and upload limits; Traefik-side limits are optional extra defence; request body buffering remains worthwhile (unverified).
- [ ] **Step 3: Env examples.** Add to both files:

```sh
# Connection guard (docs/ops.md): seconds; then connection caps and uploads per source and minute (0: off).
#HEADER_TIMEOUT=10
#KEEPALIVE_TIMEOUT=120
#IO_TIMEOUT=30
#BODY_TIMEOUT=600
#MAX_CONNECTIONS=256
#MAX_CONNECTIONS_PER_IP=32
#UPLOAD_RATE_LIMIT=60
#UPLOAD_FAILURE_LIMIT=10
```

Also change the comment `# zup has no connection cap of its own` in `deploy/nginx.conf.example` to `# zup caps connections too (MAX_CONNECTIONS)`.

- [ ] **Step 4: `README.md`,** in the security section: replace the statement that the proxy handles slow clients with: the proxy handles TLS; zup has its own timeouts, connection caps and upload limits.
- [ ] **Step 5: Run** `grep -rn "タイムアウト\|同時接続\|connection cap\|timeout" docs/*.md deploy README.md` and read each hit — Expected: none contradicts the new behaviour.
- [ ] **Step 6: Commit** `git commit -am "docs: describe the connection guard"`
