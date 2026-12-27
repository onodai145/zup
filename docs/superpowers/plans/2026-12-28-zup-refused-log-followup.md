# zup: 断った接続の記録 レビュー後の修正 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 最終レビューの軽微な指摘 2 件を直す。サーバー停止で手放した接続を `incomplete` にしない。見張りのタスクが stderr を待たない。

**Architecture:** 読み取りの待ちの取り消しを `guard_io.zig` が捉えて `Guard` に伝える。見張り(`sweep`)は行を `Guard.deferred` に置くだけにし、別のタスク `runWriter` が書く。

**Tech Stack:** Zig 0.17.1(`mise exec -- zig …`)、dusty 0.6.0。

**Spec:** `docs/superpowers/specs/2026-12-27-zup-refused-log-design.md`(改訂版)

## Global Constraints

- ブランチは `feat/log-refused`。コミットメッセージは件名 1 行と `Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>` だけ。`--no-verify` は使わない。`push` はしない。
- 行の形と理由は変えない。
- 着手前の基準: 単体 592 件、`conn_test.py` 85 件、`smoke.sh` 86 件、`e2e.sh` 329 件。

## Review Focus

- 相手がヘッダの途中で切った接続は、今までどおり `incomplete` になること(既存のテスト)。
- `header_timeout` と `no_data_timeout` の行が、実際のサーバーで出ること(`conn_test.py`。書くタスクの起動忘れを捕まえる)。

---

### Task 1: 停止で手放した接続を `incomplete` にしない

**Files:** Modify `src/conn_guard.zig`、`src/guard_io.zig`

**Interfaces:** Produces `Guard.abandoned(io, conn) void`

- [ ] **Step 1: 失敗するテストを書く**(`src/guard_io.zig` の末尾)

```zig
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
```

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: このテストが FAIL(`seen.len` が 1)

- [ ] **Step 3: 実装**

`src/conn_guard.zig`: `hung_up` の説明を次にし、`answerDone` の後にメソッドを足す。

```zig
    /// The server has given the connection up (its sending side shut, or its wait cancelled): nothing that
    /// becomes of it is a refusal.
    hung_up: bool = false,
```

```zig
    /// The server's own wait on `conn` was cancelled: it is stopping.
    pub fn abandoned(self: *Guard, io: Io, conn: *Conn) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.hung_up = true;
    }
```

`src/guard_io.zig`: `operate` の `.net_read` の `const result = try …;` を次にする。

```zig
                const result = self.base_vtable.operate(userdata, operation) catch |err| {
                    // Only a cancel comes this way: the server is stopping.
                    guard.abandoned(self.base(), conn);
                    return err;
                };
```

- [ ] **Step 4: テストを通す**

Run: `mise exec -- zig fmt --check src && mise exec -- zig build test --summary all`
Expected: PASS(593 件)

- [ ] **Step 5: コミット** `fix(log): do not call a connection dropped at shutdown incomplete`

---

### Task 2: 見張りのタスクは書かない

**Files:** Modify `src/conn_guard.zig`、`src/server.zig`

**Interfaces:** Produces `Guard.deferred: refused.Batch`、`Guard.writeDeferred(io) void`、`Guard.runWriter(io) Io.Cancelable!void`

- [ ] **Step 1: 失敗するテストを書く**(`src/conn_guard.zig` の末尾)

```zig
test "refusals: the watchdog counts, and leaves the writing to another task" {
    var g = testGuard();
    defer g.deinit();
    var l: refused.Log = .{};
    watchRefusals(&g, &l);
    const c = accept(&g, 1);
    defer g.release(t.io, c);
    g.readBegins(t.io, c, 0);
    g.sweep(t.io, 10);
    try expectSeen(&.{});
    g.writeDeferred(t.io);
    try expectSeen(&.{.no_data_timeout});
    g.writeDeferred(t.io);
    try expectSeen(&.{});
}
```

`refusals:` で始まる既存のテストの、すべての `g.sweep(t.io, …);` の次の行に `g.writeDeferred(t.io);` を足す。

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`no field or member function named 'writeDeferred'`)

- [ ] **Step 3: 実装**

`src/conn_guard.zig` のフィールド `refusals` の後:

```zig
    /// Lines the watchdog has counted, for `writeDeferred`: it must not itself wait on stderr.
    deferred: refused.Batch = .{},
```

`sweep`: 先頭の `var lines` と `defer self.writeRefused(&lines);` を消し、`report` と `flush` の出力先を `&self.deferred` にする。説明の「writes the counts」は「counts the windows now over」にする。

`run` の後:

```zig
    /// Writes what the watchdog has counted.
    pub fn writeDeferred(self: *Guard, io: Io) void {
        var lines: refused.Batch = .{};
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            lines = self.deferred;
            self.deferred.len = 0;
        }
        self.writeRefused(&lines);
    }

    /// `writeDeferred` once a second until cancelled, in a task of its own: a stalled stderr stops this one only.
    pub fn runWriter(self: *Guard, io: Io) Io.Cancelable!void {
        while (true) {
            try io.sleep(.fromSeconds(1), .awake);
            self.writeDeferred(io);
        }
    }
```

`src/server.zig` の `serve`、見張りの起動の次:

```zig
            var writer = try self.io.concurrent(conn_guard.Guard.runWriter, .{ self.guard_io.guard.?, self.io });
            defer writer.cancel(self.io) catch {};
```

- [ ] **Step 4: テストを通す**

Run: `mise exec -- zig fmt --check src && mise exec -- zig build test --summary all`
Expected: PASS(594 件)

Run: `mise exec -- zig build dev-build && python3 -I scripts/conn_test.py && scripts/smoke.sh`
Expected: 85 件と 86 件が通る

Run: `scripts/test-db.sh start && scripts/test-mail.sh start && mise exec -- zig build --release=safe -Dmariadb-include=/usr/include/mysql && scripts/e2e.sh`(終わったら両方 `stop`)
Expected: 329 件が通る

- [ ] **Step 5: コミット** `fix(log): keep the watchdog from waiting on stderr`
