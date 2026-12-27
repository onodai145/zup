# zup: 断った接続とリクエストの記録 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 処理の手前で断った接続とリクエストを、`scope=access refused=…` の行として記録する(Issue #49)。

**Architecture:** 新しい `src/refused.zig` が理由、洪水対策、行の書き出しを持つ。`conn_guard.zig` が、接続のフラグから理由を判定して記録する。dusty の拒否応答は、`guard_io.zig` が「処理中の要求がないのに書かれたステータス行」として捉える。dusty は改造しない。

**Tech Stack:** Zig 0.17.1(`mise exec -- zig …`)、dusty 0.6.0、Python 3(`scripts/conn_test.py`)。

**Spec:** `docs/superpowers/specs/2026-12-27-zup-refused-log-design.md`(先に読むこと)

## Global Constraints

- 行の形: `time=… level=info scope=access refused=<理由> peer=<アドレス> [status=NNN]`、集計は `… refused=<理由> suppressed=N`(N が 1 以上のときだけ)。
- 理由は `invalid`、`incomplete`、`header_timeout`、`no_data_timeout`、`max_connections`、`max_connections_per_ip`、`evicted` の 7 つ。
- 理由ごとに、60 秒の窓で 10 行まで。
- `peer` は TCP の相手のアドレス(ポートなし)。URL、ヘッダ、受け取ったバイト列は出さない。
- `ACCESS_LOG=false` は、この行も止める。新しい環境変数は作らない。
- 1 つの接続につき、記録は多くても 1 件。
- 行の書き出しは、`Guard.mutex` を放してから行う。
- dusty は改造しない。dusty のログは `info` まで(`debug` は URL を `?key=` ごと含む)。
- dusty のミドルウェアと処理関数は、エラーを dusty に返さない。
- テストから `std.log.err` を呼ぶと、テストランナーは失敗にする。
- ブランチは `feat/log-refused`(作成済み)。コミットメッセージは件名 1 行と `Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>` だけ。`--no-verify` と `--no-gpg-sign` は使わない。`git commit` が失敗したら再試行せず報告する。`push` は指示があるまでしない。
- 各コミットの前に `mise exec -- zig fmt --check src build.zig build.zig.zon` と `mise exec -- zig build test --summary all` を通す。
- 着手前の基準: 単体 578 件、`scripts/conn_test.py` 72 件がすべて通る。

## Review Focus

- HTTP/1.0 や pipeline の正常なリクエストで、`refused` の行が出ないこと(Task 3)。
- アップロードの途中で相手が切れても、`incomplete` にならないこと(Task 2)。`access` の行がすでにある。
- サーバーが閉じ始めた後に届く読み残しが、次のリクエストの扱いにならないこと(Task 2、Task 3)。
- 正常なリクエストの後ろに続けて届いた壊れたリクエストが、`invalid` の 1 件になること(Task 3)。
- IPv6 の相手が、ポートや括弧なしで `access` の `ip` と同じ書き方になること(Task 1)。

---

### Task 1: `refused.zig`(理由、洪水対策、行)

**Files:**
- Create: `src/refused.zig`
- Modify: `src/all_tests.zig`

**Interfaces:**
- Consumes: `logging.Field`、`logging.emit`、`logging.writeRecord`、`proxy.format`、`proxy.fromIpAddress`、`proxy.unknown`。
- Produces:
  - `refused.Reason`、`refused.per_window = 10`、`refused.window_ms: i64 = 60_000`
  - `refused.Record{ reason: Reason, peer: ?Io.net.IpAddress = null, status: ?u16 = null, suppressed: ?u64 = null }`
  - `refused.Batch{}`(`len`、`items`、`slice()`)
  - `refused.Sink{ context: ?*anyopaque, recordFn }`
  - `refused.Log{ sink }`: `note(io, now_ms: i64, r: Record, out: *Batch)`、`flush(io, now_ms: i64, out: *Batch)`、`write(batch: *const Batch)`

- [ ] **Step 1: 失敗するテストを書く**

`src/refused.zig` を次の内容で作る(実装はまだ書かない)。

```zig
//! The refusals no other line records (spec 2026-12-27-zup-refused-log): connections and requests turned
//! away before they reached the handlers. Each reason has its own budget of lines per window.
const std = @import("std");
const Io = std.Io;
const logging = @import("logging.zig");
const proxy = @import("proxy.zig");

const testing = std.testing;

fn address(text: []const u8) Io.net.IpAddress {
    return Io.net.IpAddress.parse(text, 40000) catch unreachable;
}

fn expectLine(want: []const u8, r: Record) !void {
    var buf: [max_fields]logging.Field = undefined;
    var scratch: [256]u8 = undefined;
    var out: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try logging.writeRecord(&w, .logfmt, 0, .info, "access", fields(r, &buf, &scratch));
    try testing.expectEqualStrings(want, w.buffered()["time=1970-01-01T00:00:00.000Z level=info scope=access ".len..]);
}

test "the lines: the peer without its port, a status, a count" {
    try expectLine("refused=invalid peer=203.0.113.5 status=431\n", .{ .reason = .invalid, .peer = address("203.0.113.5"), .status = 431 });
    try expectLine("refused=evicted peer=2001:db8:0:0:0:0:0:1\n", .{ .reason = .evicted, .peer = address("2001:db8::1") });
    try expectLine("refused=header_timeout suppressed=990\n", .{ .reason = .header_timeout, .suppressed = 990 });
}

test "ten lines a window, then a count when it ends" {
    var l: Log = .{};
    var out: Batch = .{};
    for (0..15) |_| l.note(testing.io, 1000, .{ .reason = .header_timeout }, &out);
    try testing.expectEqual(@as(usize, 10), out.len);
    out.len = 0;
    l.flush(testing.io, 60_999, &out);
    try testing.expectEqual(@as(usize, 0), out.len);
    l.flush(testing.io, 61_000, &out);
    try testing.expectEqual(@as(usize, 1), out.len);
    try testing.expectEqual(@as(?u64, 5), out.items[0].suppressed);
    out.len = 0;
    l.flush(testing.io, 200_000, &out);
    try testing.expectEqual(@as(usize, 0), out.len);
}

test "the next refusal after a window writes its count first and has a new budget" {
    var l: Log = .{};
    var out: Batch = .{};
    for (0..12) |_| l.note(testing.io, 0, .{ .reason = .invalid }, &out);
    out.len = 0;
    l.note(testing.io, 60_000, .{ .reason = .invalid, .status = 400 }, &out);
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqual(@as(?u64, 2), out.items[0].suppressed);
    try testing.expectEqual(@as(?u16, 400), out.items[1].status);
    out.len = 0;
    for (0..10) |_| l.note(testing.io, 60_001, .{ .reason = .invalid }, &out);
    try testing.expectEqual(@as(usize, 9), out.len);
}

test "each reason has its own budget, and a window that left nothing out says nothing" {
    var l: Log = .{};
    var out: Batch = .{};
    for (0..11) |_| l.note(testing.io, 0, .{ .reason = .no_data_timeout }, &out);
    l.note(testing.io, 0, .{ .reason = .header_timeout }, &out);
    try testing.expectEqual(@as(usize, 11), out.len);
    out.len = 0;
    l.flush(testing.io, 60_000, &out);
    try testing.expectEqual(@as(usize, 1), out.len);
    try testing.expectEqual(Reason.no_data_timeout, out.items[0].reason);
}
```

`src/all_tests.zig` の `_ = @import("proxy.zig");` の次の行に足す。

```zig
    _ = @import("refused.zig");
```

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`use of undeclared identifier 'Record'` など)

- [ ] **Step 3: 実装を書く**

`src/refused.zig` の import と `const testing` の間に入れる。

```zig
pub const Reason = enum {
    invalid,
    incomplete,
    header_timeout,
    no_data_timeout,
    max_connections,
    max_connections_per_ip,
    evicted,
};

pub const per_window: u32 = 10;
pub const window_ms: i64 = 60 * 1000;

/// One line: a refusal (`peer`), or the count of those a window left out (`suppressed`).
pub const Record = struct {
    reason: Reason,
    /// The TCP peer: behind a reverse proxy, the proxy.
    peer: ?Io.net.IpAddress = null,
    /// The status dusty answered with.
    status: ?u16 = null,
    suppressed: ?u64 = null,
};

/// Lines waiting to be written. It holds the most one moment can yield: each reason's count and its budget.
pub const Batch = struct {
    pub const capacity = std.enums.values(Reason).len * (per_window + 1);

    items: [capacity]Record = undefined,
    len: usize = 0,

    pub fn slice(b: *const Batch) []const Record {
        return b.items[0..b.len];
    }

    fn append(b: *Batch, r: Record) void {
        if (b.len == capacity) return;
        b.items[b.len] = r;
        b.len += 1;
    }
};

/// Where the lines go: the log, or a test that reads them.
pub const Sink = struct {
    context: ?*anyopaque = null,
    recordFn: *const fn (context: ?*anyopaque, r: Record) void = toLog,
};

/// Counting and writing are apart: `note` and `flush` only count, so they may be called with a lock held;
/// `write` is called once that lock is released.
pub const Log = struct {
    sink: Sink = .{},
    mutex: Io.Mutex = .init,
    windows: std.EnumArray(Reason, Window) = .initFill(.{}),

    /// Open while `lines` is not 0.
    const Window = struct { start_ms: i64 = 0, lines: u32 = 0, suppressed: u64 = 0 };

    pub fn note(self: *Log, io: Io, now_ms: i64, r: Record, out: *Batch) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const w = self.windows.getPtr(r.reason);
        if (w.lines != 0 and now_ms - w.start_ms >= window_ms) close(w, r.reason, out);
        if (w.lines == 0) w.start_ms = now_ms;
        if (w.lines < per_window) {
            w.lines += 1;
            out.append(r);
        } else w.suppressed += 1;
    }

    /// Ends the windows that are over.
    pub fn flush(self: *Log, io: Io, now_ms: i64, out: *Batch) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (std.enums.values(Reason)) |reason| {
            const w = self.windows.getPtr(reason);
            if (w.lines != 0 and now_ms - w.start_ms >= window_ms) close(w, reason, out);
        }
    }

    pub fn write(self: *const Log, batch: *const Batch) void {
        for (batch.slice()) |r| self.sink.recordFn(self.sink.context, r);
    }

    fn close(w: *Window, reason: Reason, out: *Batch) void {
        if (w.suppressed > 0) out.append(.{ .reason = reason, .suppressed = w.suppressed });
        w.* = .{};
    }
};

fn toLog(_: ?*anyopaque, r: Record) void {
    var buf: [max_fields]logging.Field = undefined;
    var scratch: [256]u8 = undefined;
    logging.emit(.info, "access", fields(r, &buf, &scratch));
}

pub const max_fields = 4;

/// `scratch` holds the text of the peer's address.
pub fn fields(r: Record, buf: *[max_fields]logging.Field, scratch: *[256]u8) []const logging.Field {
    var list: std.ArrayList(logging.Field) = .initBuffer(buf);
    list.appendAssumeCapacity(.{ .key = "refused", .value = .{ .str = @tagName(r.reason) } });
    if (r.peer) |peer| {
        var fba = std.heap.FixedBufferAllocator.init(scratch);
        const text = proxy.format(fba.allocator(), proxy.fromIpAddress(peer)) catch proxy.unknown;
        list.appendAssumeCapacity(.{ .key = "peer", .value = .{ .str = text } });
    }
    if (r.status) |v| list.appendAssumeCapacity(.{ .key = "status", .value = .{ .num = v } });
    if (r.suppressed) |v| list.appendAssumeCapacity(.{ .key = "suppressed", .value = .{ .num = v } });
    return list.items;
}
```

- [ ] **Step 4: テストを通す**

Run: `mise exec -- zig fmt --check src && mise exec -- zig build test --summary all`
Expected: PASS(582 件)

- [ ] **Step 5: コミット**

```bash
git add src/refused.zig src/all_tests.zig
git commit -m "feat(log): add the refused records and their per-reason limit

Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 2: `conn_guard.zig` で理由を判定して記録する

**Files:**
- Modify: `src/conn_guard.zig`

**Interfaces:**
- Consumes: Task 1 の `refused.Log`、`refused.Batch`、`refused.Record`、`refused.Reason`。
- Produces(`Guard`):
  - フィールド `refusals: ?*refused.Log = null`
  - `answerBegins(io, conn)`、`answerDone(io, conn)`
  - `responding(io, now_ms: i64, conn, status: u16)`
  - `closing(io, now_ms: i64, conn)`: `release` の前に呼ぶ
  - `mayLinger` は `conn.hung_up` を立てる
  - `release`、`admit`、`sweep` のシグネチャは変えない

- [ ] **Step 1: 失敗するテストを書く**

`src/conn_guard.zig` の末尾に足す。

```zig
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
fn expectSeen(reasons: []const refused.Reason) !void {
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
    try expectSeen(&.{ .no_data_timeout, .header_timeout });
    g.closing(t.io, 11, silent);
    g.closing(t.io, 11, slow);
    try expectSeen(&.{});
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
        try expectSeen(&.{.incomplete});
    }
    {
        const c = accept(&g, 1);
        defer g.release(t.io, c);
        g.readBegins(t.io, c, 0);
        g.readEnds(t.io, c, 0, false);
        g.closing(t.io, 1, c);
        try expectSeen(&.{});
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
        try expectSeen(&.{});
        receive(&g, c, 3);
        g.closing(t.io, 4, c);
        try expectSeen(&.{.incomplete});
    }
    { // gone in mid-upload: the request has its access line
        const c = accept(&g, 1);
        defer g.release(t.io, c);
        receive(&g, c, 0);
        g.answerBegins(t.io, c);
        g.bodyStarts(t.io, c, 0);
        g.closing(t.io, 1, c);
        try expectSeen(&.{});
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
    g.closing(t.io, 1001, c);
    try expectSeen(&.{});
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
    try t.expect(idle.cut and body.cut);
    try expectSeen(&.{});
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
    try t.expectEqual(@as(?u16, 431), seen[0].status);
    try expectSeen(&.{.invalid});
    g.writeBegins(t.io, bad, 1);
    g.sweep(t.io, 1000); // the refusal is not taken: cut, and not recorded again
    g.closing(t.io, 1001, bad);
    try expectSeen(&.{});

    const piped = accept(&g, 2);
    defer g.release(t.io, piped);
    g.answerBegins(t.io, piped);
    g.responding(t.io, 0, piped, 200);
    try expectSeen(&.{});
    g.answerDone(t.io, piped);
    g.responding(t.io, 0, piped, 400);
    try expectSeen(&.{.invalid});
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
    try expectSeen(&.{.max_connections_per_ip});
    const c = accept(&g, 3);
    defer g.release(t.io, c);
    try t.expect(g.admit(t.io, 0, fakeStream(4), null) == null);
    try expectSeen(&.{.max_connections});
    g.requestDone(t.io, c);
    g.readBegins(t.io, c, 1);
    const d = accept(&g, 4);
    defer g.release(t.io, d);
    try expectSeen(&.{.evicted});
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
    }
    try t.expectEqual(@as(usize, 10), seen_len);
    seen_len = 0;
    g.sweep(t.io, 60_010);
    try t.expectEqual(@as(?u64, 2), seen[0].suppressed);
    try expectSeen(&.{.no_data_timeout});
}
```

ファイル先頭の `const throttle = …` の前に足す。

```zig
const refused = @import("refused.zig");
```

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`no field named 'refusals'` など)

- [ ] **Step 3: 実装を書く**

`Conn` の `lingering` の後に足す。

```zig
    /// Bytes have come in for a request that has not been answered.
    received: bool = false,
    /// A request reached the middleware and its answer is not out yet: what is written is that answer.
    answering: bool = false,
    /// The server has shut its sending side: what still comes in is thrown away.
    hung_up: bool = false,
    /// The one refusal of this connection has been noted.
    reported: bool = false,
```

`Guard` のフィールド `warn_fn` の後に足す。

```zig
    /// Null: refusals are not logged.
    refusals: ?*refused.Log = null,
```

`admit` の先頭の `defer` ブロックと上限の判定を次にする。

```zig
        var source_full = false;
        var total_full = false;
        var lines: refused.Batch = .{};
        // Declared before the unlock so that it runs after it: a blocked stderr must not stall
        // every read and write that needs the registry.
        defer {
            if (source_full) self.warn_fn(self, .source);
            if (total_full) self.warn_fn(self, .total);
            self.writeRefused(&lines);
        }
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (source) |k| {
            const n = self.per_source.get(k) orelse 0;
            if (self.limits.max_per_source != 0 and n >= self.limits.max_per_source) {
                source_full = due(&self.warned_source_ms, now_ms);
                if (!self.evictIdle(io, k, now_ms, &lines)) {
                    self.note(io, now_ms, .{ .reason = .max_connections_per_ip, .peer = stream.socket.address }, &lines);
                    return null;
                }
            }
        }
        if (self.limits.max_total != 0 and self.count >= self.limits.max_total) {
            total_full = due(&self.warned_total_ms, now_ms);
            if (!self.evictIdle(io, null, now_ms, &lines)) {
                self.note(io, now_ms, .{ .reason = .max_connections, .peer = stream.socket.address }, &lines);
                return null;
            }
        }
```

`mayLinger` の `defer self.mutex.unlock(io);` の次に足す。

```zig
        conn.hung_up = true;
```

`requestDone` の後に足す。

```zig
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

    /// The server writes a response of `status`. With no request being answered it is refusing one that never
    /// reached the handlers.
    pub fn responding(self: *Guard, io: Io, now_ms: i64, conn: *Conn, status: u16) void {
        var lines: refused.Batch = .{};
        defer self.writeRefused(&lines);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!conn.answering) self.report(io, now_ms, conn, .invalid, status, &lines);
    }

    /// The task is about to close `conn`. A request that began, and that nothing answered or cut, was given up
    /// by the peer.
    pub fn closing(self: *Guard, io: Io, now_ms: i64, conn: *Conn) void {
        var lines: refused.Batch = .{};
        defer self.writeRefused(&lines);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (conn.answering or conn.hung_up or conn.cut or !conn.received) return;
        if (conn.phase != .first and conn.phase != .header) return;
        self.report(io, now_ms, conn, .incomplete, null, &lines);
    }
```

`readEnds` の `conn.waiting = .none;` の次に足す。

```zig
        if (got) conn.received = true;
```

`sweep` を次にする。

```zig
    /// Shuts down every connection that is past its deadline, and writes the counts of the windows now over.
    pub fn sweep(self: *Guard, io: Io, now_ms: i64) void {
        var lines: refused.Batch = .{};
        defer self.writeRefused(&lines);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var it = self.list.first;
        while (it) |node| : (it = node.next) {
            const c: *Conn = @fieldParentPtr("node", node);
            if (c.cut or c.waiting == .none) continue;
            if (!self.expired(c, now_ms)) continue;
            log.debug("closing a connection that timed out ({s}, {s})", .{ @tagName(c.phase), @tagName(c.waiting) });
            c.cut = true;
            // A header that did not arrive in time; anything later has its access line, or is a quiet keep-alive.
            if (c.waiting == .read and !c.answering and !c.hung_up and (c.phase == .first or c.phase == .header)) {
                const reason: refused.Reason = if (c.phase == .first and !c.received) .no_data_timeout else .header_timeout;
                self.report(io, now_ms, c, reason, null, &lines);
            }
            self.shutdown_fn(io, c.stream);
        }
        if (self.refusals) |l| l.flush(io, now_ms, &lines);
    }
```

`evictIdle` のシグネチャと末尾を次にする。

```zig
    fn evictIdle(self: *Guard, io: Io, source: ?throttle.Key, now_ms: i64, out: *refused.Batch) bool {
```

```zig
        const c = best orelse return false;
        c.cut = true;
        self.report(io, now_ms, c, .evicted, null, out);
        self.shutdown_fn(io, c.stream);
        self.uncount(c);
        return true;
```

`uncount` の前に足す。

```zig
    /// Counts `r` for the log; the lines go into `out`, to be written once the registry is unlocked.
    fn note(self: *Guard, io: Io, now_ms: i64, r: refused.Record, out: *refused.Batch) void {
        if (self.refusals) |l| l.note(io, now_ms, r, out);
    }

    /// `note` for a connection of the registry, at most once for each.
    fn report(self: *Guard, io: Io, now_ms: i64, c: *Conn, reason: refused.Reason, status: ?u16, out: *refused.Batch) void {
        if (c.reported) return;
        c.reported = true;
        self.note(io, now_ms, .{ .reason = reason, .peer = c.stream.socket.address, .status = status }, out);
    }

    fn writeRefused(self: *Guard, batch: *const refused.Batch) void {
        if (self.refusals) |l| l.write(batch);
    }
```

- [ ] **Step 4: テストを通す**

Run: `mise exec -- zig fmt --check src && mise exec -- zig build test --summary all`
Expected: PASS(589 件)

- [ ] **Step 5: コミット**

```bash
git add src/conn_guard.zig
git commit -m "feat(guard): tell why a connection was turned away

Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 3: dusty の拒否を捉え、サーバーに組み込む

**Files:**
- Modify: `src/guard_io.zig`、`src/access.zig`、`src/server.zig:76`、`src/main.zig`、`src/dev_main.zig`

**Interfaces:**
- Consumes: Task 2 の `Guard.answerBegins`、`answerDone`、`responding`、`closing`、`refusals`。
- Produces:
  - `GuardIo.answerBegins(handle)`、`GuardIo.answerDone(handle)`
  - `access.Middleware.Config{ io: Io, enabled: bool, guard_io: *GuardIo }`

- [ ] **Step 1: 失敗するテストを書く**

`src/guard_io.zig` の末尾に足す。

```zig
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

/// Waits until the server has closed every connection.
fn settle(io: Io, guard: *conn_guard.Guard) !void {
    var waited: u32 = 0;
    while (guard.count != 0 and waited < 500) : (waited += 1) try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(@as(u32, 0), guard.count);
}

test "dusty's own refusals are recorded once; nothing a handler or the router answers is" {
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
    const Case = struct { request: []const u8, want: ?refused.Reason = null, status: ?u16 = null };
    for ([_]Case{
        .{ .request = get ++ "\r\n" },
        .{ .request = "GET /a HTTP/1.0\r\n\r\n" },
        .{ .request = get ++ "\r\n" ++ get ++ "\r\n" },
        .{ .request = "" },
        .{ .request = "NOT A REQUEST\r\n\r\n", .want = .invalid, .status = 400 },
        .{ .request = get ++ "X: 1\r\n" ** 9 ++ "\r\n", .want = .invalid, .status = 431 },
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

    // A body nobody reads: it comes in after the answer, while the server is hanging up.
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

    // A target no route takes: no handler, and the connection then waits as any keep-alive one does.
    {
        var client = try server.address.ip.connect(io, .{ .mode = .stream });
        var write_buffer: [256]u8 = undefined;
        var writer = client.writer(io, &write_buffer);
        try writer.interface.writeAll("OPTIONS * HTTP/1.1\r\nHost: a\r\n\r\n");
        try writer.interface.flush();
        var read_buffer: [1024]u8 = undefined;
        var reader = client.reader(io, &read_buffer);
        _ = try reader.interface.takeDelimiterExclusive('\r');
        try io.sleep(.fromMilliseconds(100), .awake);
        // Past `header_ms`, short of `keepalive_ms` (both 60 s here, so look at the phase instead).
        {
            guard.mutex.lockUncancelable(io);
            defer guard.mutex.unlock(io);
            const conn: *conn_guard.Conn = @fieldParentPtr("node", guard.list.first.?);
            try testing.expect(conn.phase == .idle);
        }
        client.close(io);
        try settle(io, &guard);
        try testing.expectEqual(@as(usize, 0), seen.len);
    }
}
```

`src/guard_io.zig` の import に足す(`const conn_guard` の前後)。

```zig
const access = @import("access.zig");
const refused = @import("refused.zig");
```

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`use of undeclared identifier 'statusLine'`、`no field named 'guard_io'`)

- [ ] **Step 3: 実装を書く**

`src/guard_io.zig` の `requestDone` の後に足す。

```zig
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
```

`netClose` の `if (removed) |kv| …` を次にする。

```zig
            if (removed) |kv| {
                self.guard.?.closing(self.base(), self.now(), kv.value);
                self.guard.?.release(self.base(), kv.value);
            }
```

`operate` の `.net_write` の `const guard = self.guard.?;` の次に足す。

```zig
                if (statusLine(write)) |status| guard.responding(self.base(), self.now(), conn, status);
```

`GuardIo` の構造体の後(`const testing` の前)に足す。

```zig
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
```

`src/access.zig`: import に足し、`Middleware` の `Config`、`execute`、`onComplete` の先頭を変える。

```zig
const GuardIo = @import("guard_io.zig").GuardIo;
```

```zig
    pub const Config = struct { io: Io, enabled: bool, guard_io: *GuardIo };
```

```zig
    pub fn execute(self: *Middleware, _: *dusty.Request, res: *dusty.Response, executor: anytype) !void {
        // Also with the log off: the guard tells dusty's own refusals from answers by this.
        self.config.guard_io.answerBegins(res.conn.stream.socket.handle);
        executor.ctx.start_ms = self.now();
        return executor.next();
    }
```

```zig
    pub fn onComplete(self: *Middleware, req: *dusty.Request, res: *dusty.Response, ctx: *Context, err: ?anyerror) void {
        self.config.guard_io.answerDone(res.conn.stream.socket.handle);
        if (!self.config.enabled) return;
```

`src/server.zig` の middleware の行を次にする。

```zig
                try server.middleware(access.Middleware, .{ .io = self.io, .enabled = self.cfg.access_log, .guard_io = self.guard_io }),
```

`src/main.zig`: import に `const refused = @import("refused.zig");` を足し、`defer guard.deinit();` の次に足す。

```zig
    var refusals: refused.Log = .{};
    if (cfg.access_log) guard.refusals = &refusals;
```

`src/dev_main.zig`: 同じ import と同じ 2 行を足す。設定の読み取りの `TRUSTED_PROXIES` の分岐の後に足す。

```zig
        if (std.mem.eql(u8, key, "ACCESS_LOG")) {
            cfg.access_log = !std.mem.eql(u8, value, "false");
            continue;
        }
```

- [ ] **Step 4: テストを通す**

Run: `mise exec -- zig fmt --check src && mise exec -- zig build test --summary all`
Expected: PASS(591 件)

Run: `mise exec -- zig build dev-build && python3 -I scripts/conn_test.py`
Expected: `72 passed, 0 failed`

- [ ] **Step 5: コミット**

```bash
git add src/guard_io.zig src/access.zig src/server.zig src/main.zig src/dev_main.zig
git commit -m "feat(log): log what is refused before it is handled

Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 4: e2e テストと文書

**Files:**
- Modify: `scripts/conn_test.py`、`docs/ops.md`

**Interfaces:**
- Consumes: Task 3 の行の形、`zup-dev` の `ACCESS_LOG=false`。

- [ ] **Step 1: e2e テストを書く**

`scripts/conn_test.py` の `import` に `re` を足し、`unread_bodies()` の呼び出しの並びの前に関数を足して、並びの末尾(`unnamed_clients()` の後)で `refusals()` を呼ぶ。

```python
def refused_lines(srv, pattern=""):
    return [l for l in srv.output().splitlines() if re.search(r" scope=access refused=" + pattern, l)]


def refusals():
    """The lines for what is turned away before the handlers (spec 2026-12-27-zup-refused-log)."""
    host = b"Host: files.localhost\r\n"
    peer = r" peer=127\.0\.0\.1"
    with Server(*TIMES) as srv:
        ask(b"NOT A REQUEST\r\n\r\n")
        ask(b"GET /login?key=s3cr3tK3y HTTP/1.1\r\n" + host + b"Bad Header\r\n\r\n")
        ask(b"GET /nothing.txt HTTP/1.1\r\n" + host + b"Expect: nothing\r\n\r\n")
        s = conn()
        s.sendall(b"GET / HTTP/1.1\r\nHos")
        s.close()
        s = conn()
        s.sendall(b"GET / HTTP/1.1\r\nHos")
        closed_within(s, 8)
        closed_within(conn(), 8)
        s = conn()
        get(s, "/nothing.txt")
        read_response(s)
        s.close()
        time.sleep(0.5)
        for label, pattern, want in (
                ("two malformed heads", "invalid" + peer + " status=400$", 2),
                ("an unknown Expect", "invalid" + peer + " status=417$", 1),
                ("a head the client gave up", "incomplete" + peer + "$", 1),
                ("a head that never ended", "header_timeout" + peer + "$", 1),
                ("a silent connection", "no_data_timeout" + peer + "$", 1),
                ("and nothing else", "", 6)):
            got = refused_lines(srv, pattern)
            check("refused: " + label, len(got) == want, (got, srv.output()[-800:]))
        check("refused: no key in any line", "s3cr3tK3y" not in srv.output(), srv.output()[-800:])

    with Server("MAX_CONNECTIONS_PER_IP=3", "TRUSTED_PROXIES=") as srv:
        time.sleep(0.2)
        held = [conn() for _ in range(3)]
        time.sleep(0.2)
        closed_within(conn(), 3)
        time.sleep(0.2)
        got = refused_lines(srv, "max_connections_per_ip" + peer + "$")
        check("refused: over the cap of a source", len(got) == 1, refused_lines(srv))
        for s in held:
            s.close()

    with Server("MAX_CONNECTIONS=3") as srv:
        time.sleep(0.2)
        held = []
        for _ in range(3):
            s = conn()
            get(s, "/nothing.txt")
            read_response(s)
            held.append(s)
            time.sleep(0.1)
        alive()
        time.sleep(0.2)
        check("refused: an idle connection evicted", len(refused_lines(srv, "evicted" + peer + "$")) == 1, refused_lines(srv))
        for s in held:
            s.close()
        time.sleep(0.3)
        busy = [conn() for _ in range(3)]
        time.sleep(0.2)
        closed_within(conn(), 3)
        time.sleep(0.2)
        got = refused_lines(srv, "max_connections" + peer + "$")
        check("refused: over the total cap", len(got) == 1, refused_lines(srv))
        for s in busy:
            s.close()

    with Server(*TIMES) as srv:
        held = [conn() for _ in range(40)]
        time.sleep(4)
        got = refused_lines(srv, "no_data_timeout")
        check("refused: ten lines for forty timeouts", len(got) == 10, len(got))
        time.sleep(60)
        got = refused_lines(srv, "no_data_timeout suppressed=30$")
        check("refused: then the count of the rest", len(got) == 1, refused_lines(srv)[-3:])
        for s in held:
            s.close()

    with Server("ACCESS_LOG=false") as srv:
        ask(b"NOT A REQUEST\r\n\r\n")
        time.sleep(0.3)
        check("refused: ACCESS_LOG=false writes none", " scope=access " not in srv.output(), srv.output()[-500:])
```

- [ ] **Step 2: テストが効くことを確かめる**

`src/dev_main.zig` の `if (cfg.access_log) guard.refusals = &refusals;` を、一時的に `guard.refusals = null;` と `_ = &refusals;` の 2 行にして:

Run: `mise exec -- zig build dev-build && python3 -I scripts/conn_test.py`
Expected: 行が出ることを見る `refused:` の項目が FAIL

- [ ] **Step 3: 戻して通す**

元の 1 行に戻す。

Run: `mise exec -- zig build dev-build && python3 -I scripts/conn_test.py`
Expected: `85 passed, 0 failed`

- [ ] **Step 4: 文書を直す**

`docs/ops.md` の `- `ACCESS_LOG`:` の行を次にする。

```markdown
- `ACCESS_LOG`: `true`(既定)か `false`。`false` は `access` の行(下の「断った接続とリクエスト」を含む)だけを止める。`audit` とほかの行は止まらない。
```

「**`access` の行がないリクエスト**(Issue #49)」の段落から「`MAX_REQUESTS_PER_IP` の 429 と…行が出る。」の行までを、次に置き換える。

````markdown
#### 断った接続とリクエスト

処理に渡す前に断ったものは、`refused=` の付いた `access` の行になる。

```
time=2026-12-27T04:03:28.120Z level=info scope=access refused=invalid peer=203.0.113.5 status=431
time=2026-12-27T04:04:28.200Z level=info scope=access refused=header_timeout suppressed=990
```

| `refused` | どんなとき |
|---|---|
| `invalid` | HTTP のライブラリ(dusty)が、エラー応答(`status`)で断った。壊れた行やヘッダと知らないメソッド(400)、大きすぎるヘッダや URL(431、414)、対応していない版や符号化(505、501)、`100-continue` でない `Expect`(417)、32 個を超えるクエリのパラメータ(400) |
| `incomplete` | ヘッダの途中で、相手が接続を切った |
| `header_timeout` | ヘッダが `HEADER_TIMEOUT` までに届き終わらず、zup が切った |
| `no_data_timeout` | 新しい接続が何も送らないまま `HEADER_TIMEOUT` に達し、zup が切った。ブラウザの先行接続やヘルスチェックでも出る |
| `max_connections` | `MAX_CONNECTIONS` で、新しい接続を閉じた |
| `max_connections_per_ip` | `MAX_CONNECTIONS_PER_IP` で、新しい接続を閉じた |
| `evicted` | 上限で場所を空けるため、次のリクエストを待っていた接続を閉じた |

- `peer` は TCP の相手。ヘッダを読み切っていないので、`TRUSTED_PROXIES` と `CLIENT_IP_HEADER` は通らず、リバースプロキシの後ろではプロキシのアドレスになる。
- URL とヘッダは出さない。
- 理由ごとに、60 秒につき 10 行まで出し、超えた分は `suppressed=N` の 1 行にまとめる(超えた分の相手は残らない)。件数はメモリ上にあり、止める前にまだ出していない分は失われる。
- 行が出ないもの: 何も送らずに相手が閉じた接続と、keep-alive の待ちで閉じた接続。本文の受信や応答の送信の時間切れは、普通の `access` の行に残る。前のリクエストに続けて届いた途中のヘッダは、記録されないことがある。

`MAX_REQUESTS_PER_IP` の 429 と、`PROPFIND` のような zup が使わないメソッドの 400 は、zup が答えるので、普通の行が出る。
````

- [ ] **Step 5: 全体を確かめる**

Run:

```bash
scripts/test-db.sh start && scripts/test-mail.sh start
mise exec -- zig build --release=safe -Dmariadb-include=/usr/include/mysql
scripts/e2e.sh
scripts/test-db.sh stop; scripts/test-mail.sh stop
```

Expected: `e2e.sh` が失敗 0 件。起動できない道具があれば、その旨を報告して CI に任せる。

- [ ] **Step 6: コミット**

```bash
git add scripts/conn_test.py docs/ops.md
git commit -m "docs: describe the refused lines and test them end to end

Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```
