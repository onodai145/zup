# Client Request Limit Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 信頼したプロキシの後ろの利用者 1 人が、全接続を占有できないようにする。

**Architecture:** 接続の台帳(`conn_guard`)の接続に、いま運んでいるリクエストの利用者のキーを持たせる。ヘッダを読んだ直後に、同じキーの処理中の接続を数え、上限なら 429 で断る。件数は別に持たず、台帳を走査して数える。

**Tech Stack:** Zig 0.17.1、dusty v0.6.0(変えない)、Python 3(`scripts/conn_test.py`)

**Spec:** `docs/superpowers/specs/2026-12-26-zup-client-request-limit-design.md`

## Global Constraints

- 環境変数は `MAX_REQUESTS_PER_IP`。既定 64、範囲 0〜65535、0 は無効。
- 対象は信頼したプロキシからの接続だけ。直接の接続は変えない。
- キーは `throttle.sourceKey`(IPv4 はそのまま、IPv6 は /64)。
- 断るときは 429 と `Retry-After: 5`。`POST /api/upload` は `["Too Many Requests"]`(`application/json`)、ほかは平文 `Too Many Requests\n`。本文は読まず、接続を閉じる。DB に触れず、アップロードの回数にも数えない。
- `warn` は 1 分に 1 回まで。
- dusty は変えない。新しい依存を足さない。
- ビルドとテスト: `zig build test -Dmariadb-include=/usr/include/mysql`、整形は `zig fmt --check src build.zig build.zig.zon`。
- コミットは件名だけ(Co-Authored-By の行は付ける)。
- 修正がそろうまで push しない(公開リポジトリ)。

## Review Focus

- プロキシが利用者のアドレスを渡さない、ヘッダ名が違う: 全員が 1 つの上限を共有する。ログの `warn` で、何を確認すればよいか分かること(Task 1)。
- 断るリクエストの本文が、まだ届いていない: 本文を待たずに、すぐ 429 が返ること(Task 3)。
- 画像 50 枚のある一覧を HTTP/2 で開く: 429 が出ないこと(Task 4)。
- IPv6 の利用者が /64 の中でアドレスを変える: 1 人として数えること(Task 2)。
- プロキシが 1 本の接続を別の利用者に使い回す: 前の利用者に数えないこと(Task 1)。

---

### Task 1: 台帳で利用者ごとの処理中の接続を数える

**Files:**
- Modify: `src/conn_guard.zig`

**Interfaces:**
- Produces: `Limits.max_per_client: u32 = 0`、`Conn.client: ?throttle.Key = null`、`Guard.claim(self: *Guard, io: Io, now_ms: i64, conn: *Conn, client: throttle.Key) bool`

- [ ] **Step 1: Write the failing tests**(`src/conn_guard.zig` の末尾に足す)

```zig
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

const client_a = throttle.sourceKey("203.0.113.9");
const client_b = throttle.sourceKey("198.51.100.7");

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
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: コンパイルエラー(`Limits` に `max_per_client` がない)

- [ ] **Step 3: Implement**

`Limits` の `max_per_source` の下:

```zig
    /// Behind a trusted proxy, connections of one client with a request in flight; 0: no limit.
    max_per_client: u32 = 0,
```

```zig
const Cap = enum { source, total, client };
```

`Conn` の `uncounted` の下:

```zig
    /// Behind a trusted proxy: the client of the request this connection carries.
    client: ?throttle.Key = null,
```

`Guard` の `warned_source_ms` の下:

```zig
    warned_client_ms: ?i64 = null,
```

`release` の下:

```zig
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
```

`expired` の上:

```zig
    /// Whether the connection still serves its request: being received or answered, or the answer not yet taken.
    fn inFlight(self: *Guard, c: *Conn) bool {
        if (c.cut) return false;
        if (c.phase != .idle or c.waiting == .write) return true;
        return (self.outq_fn(c.stream.socket.handle) orelse 0) != 0;
    }
```

`readEnds` の `if` の中、`conn.phase_start_ms = now_ms;` の下:

```zig
            conn.client = null; // the next request over a proxy's connection may be anyone's
```

`logCap` の `switch` に足す:

```zig
        .client => log.warn("a client behind the proxy reached MAX_REQUESTS_PER_IP ({d}); if every visitor shows as one address, check TRUSTED_PROXIES and CLIENT_IP_HEADER", .{g.limits.max_per_client}),
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: PASS(全件)

- [ ] **Step 5: Commit**

```bash
git add src/conn_guard.zig
git commit -m "feat: count the requests in flight of one client behind a proxy" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

### Task 2: ソケットから claim を呼べるようにする

**Files:**
- Modify: `src/guard_io.zig`

**Interfaces:**
- Consumes: `Guard.claim`(Task 1)
- Produces: `GuardIo.claim(self: *GuardIo, handle: Io.net.Socket.Handle, client_ip: []const u8) bool`

- [ ] **Step 1: Write the failing test**(`src/guard_io.zig` の `const Ping` の上に足す)

```zig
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
```

- [ ] **Step 2: Run test to verify it fails**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: コンパイルエラー(`claim` がない)

- [ ] **Step 3: Implement**(`requestDone` の下)

```zig
    /// Names the client of the request on this socket, for the cap on one client behind a trusted proxy.
    /// True for a socket that is not watched, and for a direct peer, which MAX_CONNECTIONS_PER_IP covers.
    pub fn claim(self: *GuardIo, handle: Io.net.Socket.Handle, client_ip: []const u8) bool {
        const conn = self.connOf(handle) orelse return true;
        if (conn.source != null) return true;
        return self.guard.?.claim(self.base(), self.now(), conn, throttle.sourceKey(client_ip));
    }
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add src/guard_io.zig
git commit -m "feat: name the client of a request to the connection guard" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

### Task 3: 設定と 429

**Files:**
- Modify: `src/config.zig`、`src/server.zig`、`src/main.zig`、`src/dev_main.zig`
- Test: `src/config.zig`、`scripts/conn_test.py`、`scripts/e2e.sh`

**Interfaces:**
- Consumes: `GuardIo.claim`(Task 2)、`Limits.max_per_client`(Task 1)
- Produces: `Config.max_requests_per_ip: u32 = 64`(環境変数 `MAX_REQUESTS_PER_IP`)

- [ ] **Step 1: Write the failing tests**

`src/config.zig` の、`max_connections_per_ip` の既定値を確かめている行の下:

```zig
    try std.testing.expectEqual(@as(u32, 64), d.max_requests_per_ip);
```

同じテストの、拒否する値の一覧に足す:

```zig
        "MAX_REQUESTS_PER_IP=65536\n",
```

`scripts/conn_test.py` の `unread_bodies()` の呼び出しより上に足し、末尾の呼び出しの列の `limits()` の下に `clients()` を足す:

```python
def as_client(ip, path="/login"):
    s = conn()
    get(s, path, "X-Forwarded-For: %s\r\n" % ip)
    r = read_response(s)
    s.close()
    return r


def slow_post(ip):
    """A form post whose body never ends."""
    s = conn()
    s.sendall(("POST /login HTTP/1.1\r\nHost: files.localhost\r\nX-Forwarded-For: %s\r\n"
               "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: 100\r\n\r\nemail=a" % ip).encode())
    return s


def unread_get(ip, name):
    """A download of which nothing is read."""
    s = conn(rcvbuf=4096)
    get(s, "/" + name, "X-Forwarded-For: %s\r\n" % ip)
    return s


def clients():
    """One client behind a trusted proxy (spec 2026-12-26-zup-client-request-limit)."""
    me, other = "203.0.113.9", "198.51.100.7"
    settings = ("TRUSTED_PROXIES=127.0.0.0/8", "MAX_REQUESTS_PER_IP=2", "PER_UPLOAD_LIMIT=20")
    with Server(*settings):
        held = [slow_post(me) for _ in range(2)]
        time.sleep(0.5)
        status, headers, body = as_client(me)
        check("behind the proxy, a third request of one client is refused",
              status == 429 and body == b"Too Many Requests\n" and headers.get("retry-after") == "5"
              and headers.get("connection") == "close", (status, headers, body))
        started = time.time()
        third = slow_post(me)
        status = read_response(third)[0]
        check("refused at once, not after its body", status == 429 and time.time() - started < 2,
              (status, time.time() - started))
        third.close()
        check("another client is served", as_client(other)[0] == 200)
        s = conn()
        head, body = upload_bytes(b"x")
        s.sendall(head.replace(b"\r\n\r\n", b"\r\nX-Forwarded-For: 203.0.113.9\r\n\r\n") + body)
        status, _, got = read_response(s)
        check("an upload is refused in the API's form", status == 429 and got == b'["Too Many Requests"]', (status, got))
        s.close()
        for s in held:
            s.close()
        time.sleep(0.5)
        check("and served again once its requests have ended", as_client(me)[0] == 200)
    with Server(*settings):
        idle, codes = [], []
        for _ in range(4):
            s = conn()
            get(s, "/login", "X-Forwarded-For: %s\r\n" % me)
            codes.append(read_response(s)[0])
            idle.append(s)
        check("connections left open after their answer are not counted", codes == [200] * 4, codes)
        for s in idle:
            s.close()
    for label, size in (("large", 8_000_000), ("small", 300_000)):
        with Server(*settings):
            name = upload(os.urandom(size))[2].decode().split('"url":"')[1].split('"')[0].rsplit("/", 1)[1]
            held = [unread_get(me, name) for _ in range(2)]
            time.sleep(1)
            mine, theirs = as_client(me)[0], as_client(other)[0]
            check("%s downloads nobody reads are counted" % label, mine == 429 and theirs == 200, (mine, theirs))
            for s in held:
                s.close()
```

`scripts/e2e.sh` の、`start_extra 18083 LISTEN=0.0.0.0:18083` を使うブロックの `stop_extra` の下:

```sh
# One client behind the proxy (client request limit spec): MAX_REQUESTS_PER_IP reaches the guard.
start_extra 18095 MAX_REQUESTS_PER_IP=1
python3 -c 'import socket, time
s = socket.create_connection(("127.0.0.1", 18095))
s.sendall(b"POST /login HTTP/1.1\r\nHost: files.localhost:18095\r\nX-Forwarded-For: 203.0.113.9\r\nContent-Length: 100\r\n\r\nx")
time.sleep(5)' &
SLOW_PID=$!
sleep 1
limited() { curl -s -m 5 -o /dev/null -w '%{http_code}' -H 'Host: files.localhost:18095' -H "X-Forwarded-For: $1" http://127.0.0.1:18095/login; }
check "one client behind the proxy: a second request in flight is refused" "429" "$(limited 203.0.113.9)"
check "one client behind the proxy: another client is served" "200" "$(limited 198.51.100.7)"
wait "$SLOW_PID"
sleep 1
check "one client behind the proxy: served again once its request has ended" "200" "$(limited 203.0.113.9)"
stop_extra
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: コンパイルエラー(`max_requests_per_ip` がない)

Run: `zig build dev-build -Dmariadb-include=/usr/include/mysql && scripts/conn_test.py`
Expected: `server did not start`(dev サーバーが `MAX_REQUESTS_PER_IP` を `BadSetting` で拒む)

- [ ] **Step 3: Implement**

`src/config.zig`: `max_connections_per_ip` の欄の下に欄を足す。

```zig
    /// Behind a trusted proxy, requests in flight per client; 0: no limit.
    max_requests_per_ip: u32 = 64,
```

`load` の `max_connections_per_ip` の行の下と、返す構造体に足す。

```zig
    const max_requests_per_ip = try parseBounded(u32, lookup.get("MAX_REQUESTS_PER_IP"), 64, 0, 65535);
```

```zig
        .max_requests_per_ip = max_requests_per_ip,
```

`src/server.zig` の `route`: `own_host` を求めた行の下(`/api/upload` の分岐の前)。

```zig
            if (!self.guard_io.claim(socket, headers.client_ip)) {
                return tooManyRequests(res, method == .POST and std.mem.eql(u8, path, "/api/upload"));
            }
```

`refuse` の下:

```zig
/// One client behind the proxy has MAX_REQUESTS_PER_IP requests in flight. The body, if any, is not read: the
/// connection is closed.
fn tooManyRequests(res: *dusty.Response, api: bool) !void {
    try addHeader(res, "retry-after", "5");
    if (!api) return refuse(res, .too_many_requests, "Too Many Requests\n");
    res.keepalive = false;
    try addHeader(res, "content-type", "application/json");
    reply(res, .too_many_requests, "[\"Too Many Requests\"]");
}
```

`src/main.zig` と `src/dev_main.zig` の `Guard.init` の `.max_per_source` の下:

```zig
        .max_per_client = cfg.max_requests_per_ip,
```

`src/dev_main.zig` の設定の読み取り、`MAX_CONNECTIONS_PER_IP` の行の下:

```zig
        else if (std.mem.eql(u8, key, "MAX_REQUESTS_PER_IP")) cfg.max_requests_per_ip = n //
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `zig build test -Dmariadb-include=/usr/include/mysql && zig build dev-build -Dmariadb-include=/usr/include/mysql && scripts/smoke.sh && scripts/conn_test.py`
Expected: すべて PASS、`0 failed`

Run: `scripts/test-db.sh start && scripts/test-mail.sh start && zig build --release=safe -Dmariadb-include=/usr/include/mysql && scripts/e2e.sh`
Expected: `0 failed`

- [ ] **Step 5: Commit**

```bash
git add src/config.zig src/server.zig src/main.zig src/dev_main.zig scripts/conn_test.py scripts/e2e.sh
git commit -m "fix: limit the requests in flight of one client behind a trusted proxy" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

### Task 4: 文書と、Traefik 越しの確認

**Files:**
- Modify: `docs/ops.md`、`docs/docker.md`、`docs/superpowers/specs/2026-12-24-zup-connection-guard-design.md`、`deploy/zup.env.example`、`deploy/docker/zup.env.example`

- [ ] **Step 1: 文書を直す**

`docs/ops.md` の「接続の守り」の表、`MAX_CONNECTIONS_PER_IP` の行の下:

```markdown
| `MAX_REQUESTS_PER_IP` | 64 | 0〜65535(0 は無制限) | `TRUSTED_PROXIES` の後ろの利用者 1 人あたりの、同時に処理中の接続の上限(IPv6 は /64) |
```

同じ節の「リバースプロキシが `TRUSTED_PROXIES` にないと」の項の下:

```markdown
- プロキシの後ろでは、利用者(`CLIENT_IP_HEADER` のアドレス)ごとに、本文の受信中から応答を送り終えるまでの接続を `MAX_REQUESTS_PER_IP` 件までにする。超えると 429。送り終えて待っているだけの接続は数えない。**プロキシが利用者のアドレスを渡さないと、全員が 1 人として数えられる。** ログの `a client behind the proxy reached MAX_REQUESTS_PER_IP` を確認する。同じグローバルアドレスを使う人(NAT の内側)は、上限を共有する。
```

`docs/docker.md` の「Traefik の前段で足りるもの、足せるもの」の、「ただし、」の行から「エントリポイントのタイムアウトと `rateLimit` も足せる。」の行までを、次に置き換える:

```markdown
信頼したプロキシ(`TRUSTED_PROXIES`)の後ろでも、zup は利用者ごとの同時処理数を `MAX_REQUESTS_PER_IP`(既定 64)までにする(`docs/ops.md` の「接続の守り」)。**Traefik が利用者のアドレスを `CLIENT_IP_HEADER` で渡していること**が前提。
Traefik 側の `inFlightReq`、`buffering`、エントリポイントのタイムアウト、`rateLimit` も足せる(**設定は未検証**)。
```

接続保護の仕様の第 5 節、「- **限界:**」の行の末尾に足す:

```markdown
(2026-12-26 追記: この限界は `2026-12-26-zup-client-request-limit-design.md` の `MAX_REQUESTS_PER_IP` で置き換えた。)
```

`deploy/zup.env.example` と `deploy/docker/zup.env.example` の `MAX_CONNECTIONS_PER_IP` の行の下に、その行と同じ書き方(コメントの有無)で `MAX_REQUESTS_PER_IP=64` を足す。

- [ ] **Step 2: Traefik 越しの再現をやり直す**

手元の一時フォルダの `audit/t_h2.mjs`(遅い送信)と `audit/t_slowread.mjs`(読まない、毎秒 4 KB)を、直したバイナリに対して実行する。Traefik は `traefik:v3.7`(手元にある)、127.0.0.1 だけで待ち受ける。攻撃役は 127.0.0.2、「別の利用者」は 127.0.0.3 から Traefik に接続する(`http2.connect` と `https.get` の `localAddress`)。zup は `TRUSTED_PROXIES=127.0.0.1/32` で起動する(既定の `127.0.0.0/8` だと、127.0.0.2 と 127.0.0.3 もプロキシとみなされ、区別できない)。
Expected: どの形でも、別の利用者は 200。zup への確立済みの接続は、64 前後を超えない。

- [ ] **Step 3: サムネイル 50 枚の一覧を確かめる**

画像 50 件を上げた利用者で、Traefik 越しに HTTP/2 の 1 本の接続で、50 件の `/u/uploads/{id}/thumbnail` と一覧のページを同時に取りに行く。
Expected: すべて 200、429 は 0 件。

- [ ] **Step 4: 後片付けと Commit**

起動した zup、Traefik、テスト用の MySQL とメールサーバーを、起動した ID で止める。

```bash
git add docs/ops.md docs/docker.md docs/superpowers/specs/2026-12-24-zup-connection-guard-design.md deploy/zup.env.example deploy/docker/zup.env.example
git commit -m "docs: describe MAX_REQUESTS_PER_IP" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

### Task 5: 閉じる途中の接続の数を抑える(レビューの指摘、仕様書 第 4 節)

レビューで、本文が残ったまま閉じる接続が 1 秒ずつ枠を占めることが分かった。追い出す修正(`c9620e3`)はタスクが残るので、追い出しをやめて、待てる数を抑える。

**Files:**
- Modify: `src/conn_guard.zig`、`src/guard_io.zig`、`scripts/conn_test.py`、`docs/ops.md`

**Interfaces:**
- Produces: `Guard.mayLinger(self: *Guard, io: Io, conn: *Conn) bool`
- Removes: `Guard.hangsUp` と、`evictIdle` の閉じる途中の接続の扱い

- [ ] **Step 1: 失敗するテストを書く**
  - `conn_guard`: `max_total` 16 なら 2 件まで true で、3 件目は false。1 件外れると true。`max_total` 3 でも 1 件は true。`max_total` 0 はすべて true。
  - `guard_io`: 待てる数を超えた `shutdown(.send)` は `error.SocketUnconnected` を返し、相手には終端が届く。
  - `conn_test.py`: 断るリクエストを 300 件送っても、サーバーのスレッドが 60 未満。
- [ ] **Step 2: 失敗を確かめる**: `zig build test -Dmariadb-include=/usr/include/mysql`、`zig build dev-build -Dmariadb-include=/usr/include/mysql && scripts/conn_test.py`
- [ ] **Step 3: 実装する**
- [ ] **Step 4: 全テストと、Traefik 越しの再現(洪水、遅い送信、読まない応答、毎秒 4 KB、サムネイル 50 枚)**
- [ ] **Step 5: ローカルにコミットする**

