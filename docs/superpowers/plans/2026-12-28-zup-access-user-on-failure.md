# zup: 失敗したリクエストの access 行の利用者 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 認証の後に処理が失敗して 500 や 503 を返したリクエストにも、`access` の行の `user` を付ける(#51)。

**Architecture:** 利用者 ID を応答に載せるのをやめ、呼び出し元が持つ `*?u64` に、認証できた時点で書き込む。`server.zig` は `access.Context` の `user` をそのまま渡す。

**Tech Stack:** Zig 0.17.1(`mise exec -- zig …`)、dusty 0.6.0。

**Spec:** `docs/superpowers/specs/2026-12-27-zup-access-log-design.md`(3.3)

## Global Constraints

- ブランチは `feat/access-user-on-failure`。コミットメッセージは件名 1 行と `Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>` だけ(下の `git commit` は件名だけを示すので、このトレーラーを足す)。`--no-verify` は使わない。コミットが失敗したら再試行せず報告する。`push` はしない。
- 応答と `audit` の行は変えない。変わるのは `access` の行の `user` の有無だけ。
- 認証の途中(`findUserById`、`findUserByApiKey`)で失敗した行には `user` を付けない。
- 着手前の基準: 単体 615 件。

## Review Focus

- keep-alive の接続で、サインイン中のリクエストの次に来た匿名のリクエストに、前の `user` が残らないこと。dusty は `req.ctx` をリクエストごとに作る(`zig-pkg/dusty-0.6.0-*/src/server.zig` が `Executor` を作り、`middleware.zig` の `Executor.ctx` は `.{}` で始まる)。Task 3 の e2e で確かめる。
- DB の障害中の 503(画面も API も)には `user` が付かないこと(Task 1、2 の単体テスト、Task 3 の e2e)。
- サインイン中の人が `/login` などを開いた転送(303)に、今までどおり `user` が付くこと(Task 2 の既存テスト)。
- 失効したセッションの Cookie、間違ったパスワードには、今までどおり `user` が付かないこと(Task 2 の既存テスト)。
- `audit` の `upload`、`upload_refused` の行の `user` が変わらないこと(e2e の既存チェック)。

---

### Task 1: `/api/upload`

**Files:**
- Modify: `src/upload.zig`(`Reply`、`handle`、`run`、テスト)
- Modify: `src/server.zig`(`handleUpload`)

**Interfaces:**
- Produces: `upload.handle(arena, io, rng, cfg, db, root, parser, req, account: *?u64) !Reply`。`upload.Reply` に `user` はない。`account` は呼び出し元が null にして渡す。

- [ ] **Step 1: テストを新しい形にし、失敗するテストを足す**(`src/upload.zig`)

`Harness` に `account` を足し、`Harness.run` で毎回 null に戻して渡す。

```zig
    rng: FakeRng = .{},
    /// What the last `run` said about its sender.
    account: ?u64 = null,
```

```zig
    fn run(h: *Harness, raw: []const u8, query_key: ?[]const u8) !Reply {
        var r: Io.Reader = .fixed(raw);
        var parser = multipart.Parser.init(&r, "XB", .{});
        h.account = null;
        return handle(h.arena_state.allocator(), testing.io, &h.rng, &h.cfg, &h.db, h.tmp.dir, &parser, .{
            .query_key = query_key,
            .host = "u.example.com",
            .scheme = "https",
            .now = "2026-12-18 00:00:00",
        }, &h.account);
    }
```

既存の `.user` の確認を置き換える(`grep -n "\.user)\|\.user ==" src/upload.zig`)。どれも直前の `run` の値を見ているので、順序はそのまま。

| 今 | 後 |
|---|---|
| `try testing.expectEqual(@as(?u64, N), r.user);` | `try testing.expectEqual(@as(?u64, N), h.account);` |
| `ok.user`、`empty.user` | `h.account` |
| `try testing.expect(none.user == null and none.file == null);` | `try testing.expect(h.account == null and none.file == null);` |
| `try testing.expect(wrong.user == null);` | `try testing.expect(h.account == null);` |

ファイルの末尾に足す。

```zig
test "an upload that fails after its key was taken still says whose it was" {
    const h = try Harness.init();
    defer h.deinit();
    h.db.fail_insert_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, h.run(comptime body(key_part, filePart("a.txt", "x")), null));
    try testing.expectEqual(@as(?u64, 7), h.account);
    try testing.expect(try h.tmpIsEmpty());
}

test "an upload that fails while its key is looked up names nobody" {
    const h = try Harness.init();
    defer h.deinit();
    h.db.fail_find_api_key_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, h.run(comptime body(key_part, filePart("a.txt", "x")), null));
    try testing.expect(h.account == null);
    try testing.expect(try h.tmpIsEmpty());
}
```

`src/fake_db.zig` に失敗の指定を足す。

```zig
    /// When set, the next findUserByApiKey fails with this error.
    fail_find_api_key_once: ?anyerror = null,
```

```zig
    pub fn findUserByApiKey(self: *FakeDb, arena: std.mem.Allocator, key: []const u8) !?model.User {
        _ = arena;
        if (self.fail_find_api_key_once) |e| {
            self.fail_find_api_key_once = null;
            return e;
        }
        for (self.users.items) |e| if (std.mem.eql(u8, e.api_key, key)) return e.user;
        return null;
    }
```

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test`
Expected: コンパイルエラー(`handle` の引数の数が違う)

- [ ] **Step 3: `handle` と `run` を 1 つにする**(`src/upload.zig`)

`Reply` から次の 2 行を消す。

```zig
    /// The account of the key, when the key named one.
    user: ?u64 = null,
```

今の `handle`(`run` を呼ぶだけの関数)を消し、`run` を `handle` にする。引数名は `account` のまま(関数内の `user` は利用者のレコード)。

```zig
/// Handles one upload. `account` is set to the key's account as soon as the key has named one, so
/// the caller has it also when this fails. Unexpected failures (DB, filesystem) are returned as
/// errors for the caller to turn into a generic 500.
pub fn handle(
    arena: std.mem.Allocator,
    io: Io,
    rng: anytype,
    cfg: *const Config,
    db: anytype,
    root: Io.Dir,
    parser: *multipart.Parser,
    req: Request,
    account: *?u64,
) !Reply {
```

- [ ] **Step 4: `server.zig` をつなぐ**(`handleUpload`)

```zig
            const account = &req.ctx(Self).user;
            const result = upload.handle(arena, self.io, self.io, self.cfg, self.db, self.root, &parser, .{
                .query_key = query_key,
                .host = headers.host,
                .scheme = scheme,
                .now = now,
            }, account) catch |err| blk: {
```

`catch` の中身は変えない。後ろの 2 行を次にする(`req.ctx(Self).user = result.user;` は消す)。

```zig
            status = result.status;
            if (audit.ofUpload(account.*, result.refused, result.file, headers.client_ip)) |r| self.ui.audit.record(r);
```

- [ ] **Step 5: テストを通す**

Run: `mise exec -- zig build test --summary all 2>&1 | grep "Build Summary"`
Expected: 617 件すべて成功

- [ ] **Step 6: コミット**

```bash
git add src/upload.zig src/server.zig src/fake_db.zig
git commit -m "feat(access): name the user of an upload that failed after its key (#51)"
```

---

### Task 2: Web UI

**Files:**
- Modify: `src/web/ui.zig`(`Response`、`Ui`、`signedRoute`、`authenticate`、`visitorPage`、`visitorPost`、`signIn`、`logout`、テスト)
- Modify: `src/web/ui_fixture.zig`、`src/web/uploads_ui.zig`(テストの `ui.Ui` の生成)
- Modify: `src/server.zig`(`handleUi`)
- Modify: `src/fake_db.zig`

**Interfaces:**
- Produces: `ui.Ui(Db)` の必須フィールド `account: *?u64`(呼び出し元が null にして渡す)。`ui.Response` に `user` はない。`Fx.account: ?u64` は直前の `Fx.call` の値。

- [ ] **Step 1: テストを新しい形にし、失敗するテストを足す**

`src/web/ui_fixture.zig` の `Fx` にフィールドを足し、`call` で渡す。`get`、`post` などはすべて `call` を通る。

```zig
    /// What the last request said about its sender.
    account: ?u64,
```

`setup` の `self.tmp = testing.tmpDir(.{});` の次に `self.account = null;`。

```zig
    pub fn call(self: *Fx, req: ui.Request, now_ms: i64) !ui.Response {
        self.account = null;
        const handler: ui.Ui(FakeDb) = .{ .cfg = &self.cfg, .db = &self.db, .io = testing.io, .state = &self.state, .root = self.tmp.dir, .account = &self.account };
        return handler.handle(self.arena(), req, now_ms);
    }
```

`src/web/uploads_ui.zig` のテストの生成(`ui.Ui(FakeDb)`)にも `.account = &fx.account` を足し、その直前で `fx.account = null;` にする。

`src/web/ui.zig` の既存の確認を置き換える。`fx.account` は直前のリクエストの値なので、リクエストと確認の順を崩さない。

```zig
test "a response names the signed-in user, for the access line" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    _ = try fx.get("/login", null, t0);
    try testing.expect(fx.account == null);
    const page = try fx.loginPage("/login", t0);
    _ = try fx.post("/login", try fx.form(page.token, "me%40example.com", "wrong"), page.cookie, t0);
    try testing.expect(fx.account == null);
    const good = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0);
    try testing.expectEqual(@as(?u64, 7), fx.account);
    const me = cookiePair(good.set_cookie.?);
    _ = try fx.get("/", me, t0);
    try testing.expectEqual(@as(?u64, 7), fx.account);
    _ = try fx.get("/login", me, t0);
    try testing.expectEqual(@as(?u64, 7), fx.account);
    _ = try fx.signedPost("/logout", me, "", t0);
    try testing.expectEqual(@as(?u64, 7), fx.account);
}
```

`signedPost` は中で CSRF のページを取ってから投稿するが、最後の `call` が投稿なので値は投稿のもの。

`"a refused request of a signed-in user names them too"` では、`hidden.user`、`method.user`、`bad.user`、`foreign.user` の 4 か所を `fx.account` にする。`"a cookie of a session the store ended is recorded once, where it comes back"` の `try testing.expect(r.user == null);` は `try testing.expect(fx.account == null);` にする(`visitAway` が `call` を通ることを確かめる)。ほかに残った `.user` の確認はコンパイラが示す。

`"a response names the signed-in user, for the access line"` の後ろに足す。

```zig
test "a request that fails after the session was taken still says whose it was" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    fx.db.fail_user_stats_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, fx.get("/", me, t0 + 1));
    try testing.expectEqual(@as(?u64, 7), fx.account);
}

test "a request that fails while the session is checked names nobody" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    fx.db.fail_find_login_once = error.ConnectionLost;
    try testing.expectError(error.ConnectionLost, fx.get("/", me, t0 + 1));
    try testing.expect(fx.account == null);
}
```

`src/fake_db.zig` に足す。

```zig
    /// When set, the next userUploadStats (the header of every signed-in page) fails with this error.
    fail_user_stats_once: ?anyerror = null,
```

```zig
    pub fn userUploadStats(self: *FakeDb, user_id: u64) !model.UploadStats {
        if (self.fail_user_stats_once) |e| {
            self.fail_user_stats_once = null;
            return e;
        }
        var out: model.UploadStats = .{ .count = 0, .bytes = 0 };
```

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test`
Expected: コンパイルエラー(`ui.Ui` に `account` がない)

- [ ] **Step 3: `src/web/ui.zig` を直す**

`Response` から次の 2 行を消す。

```zig
    /// Who the request was from, when a session said so: the `access` line's `user`.
    user: ?u64 = null,
```

`Ui` の `root: Io.Dir,` の後ろに足す。

```zig
        /// Set to the request's user as soon as one is known (spec 2026-12-27-zup-access-log,
        /// section 3.3), so the caller has it also when `handle` fails.
        account: *?u64,
```

`signedRoute` の末尾。

```zig
            const a = try self.authenticate(arena, req, call.now_ms);
            const user = a.user orelse return self.toLogin(arena, a, req.secure);
            return self.userRoute(row, call, user, a.session.?);
        }
```

`authenticate` の末尾。

```zig
            if (!std.mem.eql(u8, &password.fingerprint(user.password), &s.pw_fp)) return self.drop(a, req, now_ms, s.user_id, .password_hash_changed);
            self.account.* = user.id;
            a.session = s;
```

`visitorPage` と `visitorPost` の、サインイン中の人の分岐(2 か所とも同じ)。

```zig
            const a = try self.authenticate(arena, req, now_ms);
            if (a.user != null) return .{ .answer = try self.redirect(arena, .see_other, "/") };
```

`signIn`。`sessions.create` の次の行に足し、`r.user = user_id;` を消す。

```zig
            const created = try self.state.sessions.create(self.io, now_ms, user_id, password.fingerprint(stored));
            self.account.* = user_id;
```

`logout`。セッションを引いた後に足し、`no.user = s.user_id;` と `r.user = s.user_id;` を消す。`var no` は不要になる。

```zig
            const s = self.state.sessions.lookup(self.io, now_ms, sid, false) orelse {
                self.reportRevoked(req, sid, now_ms);
                return self.toLogin(arena, .{ .stale_cookie = true }, req.secure);
            };
            self.account.* = s.user_id;
            if (!csrf.originOk(req.origin, req.host) or !csrf.tokenMatches(&s.csrf, try forms.field(arena, req.body, "csrf"))) {
                return self.forbidden(arena, .{}, req.secure);
            }
```

`src/web/ui.zig` の冒頭のコメントの「`Ui(Db).handle` is a pure function of a `Request` value and the database」を、次に直す。

```zig
//! page and the embedded assets. `Ui(Db).handle` depends only on a `Request` value and the
//! database (and says who asked through `account`), so it is tested without sockets; `server.zig`
//! reads the request and writes the answer.
```

- [ ] **Step 4: `server.zig` をつなぐ**(`handleUi`)

```zig
            const handler_ui: ui.Ui(Db) = .{ .cfg = self.cfg, .db = self.db, .io = self.io, .state = self.ui, .root = self.root, .account = &req.ctx(Self).user };
```

`req.ctx(Self).user = resp.user;` の行を消す。

- [ ] **Step 5: テストを通す**

Run: `mise exec -- zig build test --summary all 2>&1 | grep "Build Summary"`
Expected: 619 件すべて成功

- [ ] **Step 6: コミット**

```bash
git add src/web/ui.zig src/web/ui_fixture.zig src/web/uploads_ui.zig src/server.zig src/fake_db.zig
git commit -m "feat(access): name the user of a page that failed after the session (#51)"
```

---

### Task 3: e2e と運用の文書

**Files:**
- Modify: `scripts/e2e.sh`(`# Outage:` の節の前後)
- Modify: `docs/ops.md`(「ログ」の `access` の表の `user` の行)

**Interfaces:**
- Consumes: Task 1、2 の動作。`start_extra <port>`、`stop_extra`、`sql`、`md5`、`wait_log`、`in_log`、`check`(`scripts/e2e.sh`、`scripts/lib.sh`)。

- [ ] **Step 1: e2e にチェックを足す**

`# Outage: the database goes away` の行の直前に足す。

```sh
# A failure after the key was taken (spec 3.3): user 95's directory cannot be made, so the file cannot be
# placed. On an instance of its own: its error line must not count against the last check.
sql "INSERT INTO users (id,name,email,apikey,password,admin,enabled,banned,confirmed) VALUES
 (95,'fail','fail@example.com','FAILKEY','$PWHASH',0,1,0,1);" >/dev/null
: > "$ST/uploads/$(md5 95)"
start_extra 18098
printf 'f' > "$WORK/fails"
check "log: an upload that fails after its key is a 500" "500" "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -F key=FAILKEY -F "file=@$WORK/fails;filename=fails.txt" "http://127.0.0.1:18098/api/upload")"
i=0
while [ "$(grep -c ' scope=access ' "$WORK/server-18098.log")" -lt 1 ] && [ "$i" -lt 300 ]; do i=$((i + 1)); sleep 0.1; done
stop_extra
check "log: and its access line names the user" "1" "$(grep -c -E ' scope=access ip=127\.0\.0\.1 user=95 method=POST path=/api/upload status=500 ' "$WORK/server-18098.log")"
check "log: and no line of it has the key" "0" "$(grep -c 'FAILKEY' "$WORK/server-18098.log")"
rm "$ST/uploads/$(md5 95)"
sql "DELETE FROM users WHERE id = 95" >/dev/null

# A signed-in page names the user; an anonymous request on the same connection does not inherit it.
check "log: two pages on one connection" "0" "$(curl -s -m 10 -A zup-e2e-ui-user -H "$H" -b "$WORK/ui-jar2" -o /dev/null "$U/" --next -s -m 10 -A zup-e2e-ui-anon -H "$H" -o /dev/null -w '%{num_connects}' "$U/login")"
wait_log " method=GET path=/login .* ua=zup-e2e-ui-anon\$" 1
check "log: the access line of a signed-in page names the user" "1" "$(in_log ' user=[0-9]+ method=GET path=/ status=200 .* ua=zup-e2e-ui-user$')"
check "log: the next request on the connection names nobody" "1" "$(in_log ' scope=access ip=127\.0\.0\.1 method=GET path=/login status=200 .* ua=zup-e2e-ui-anon$')"

```

障害の節で、2 つの 503 のリクエストに `-A` を足し、`"$HERE/test-db.sh" up` の後ろにチェックを足す。

```sh
check "database outage is a 503" '["Service Unavailable"] 503' "$(curl -s -m 20 -w ' %{http_code}' -A zup-e2e-outage-api -F key=E2EKEY -F "file=@$WORK/three" "$U/api/upload")"
```

```sh
check "the account page during an outage is a 503" "503" "$(curl -s -m 20 -o /dev/null -w '%{http_code}' -A zup-e2e-outage-ui -H "$H" -b "$WORK/ui-jar2" "$U/")"
"$HERE/test-db.sh" up
# The user was never confirmed during the outage (spec 3.3).
wait_log " status=503 .* ua=zup-e2e-outage-ui\$" 1
check "log: an outage during authentication names nobody" "2" "$(in_log ' scope=access ip=127\.0\.0\.1 method=[A-Z]+ path=[^ ]+ status=503 .* ua=zup-e2e-outage-(api|ui)$')"
```

- [ ] **Step 2: e2e を流す**

```bash
scripts/test-db.sh start
mise exec -- zig build --release=safe -Dmariadb-include=/usr/include/mysql
scripts/e2e.sh
```

Expected: すべて `ok`。失敗したチェックがあれば、`$WORK/server.log` ではなくスクリプトの出力の期待値と実際の値を見て直す。メールのテストサーバーがなければ、その節は `skip` になる。

- [ ] **Step 3: 新しいチェックが効くことを確かめる**

`src/server.zig` の `handleUpload` の `const account = &req.ctx(Self).user;` を一時的に次の 2 行に変えて、ビルドと e2e を流し直す。

```zig
            var unused: ?u64 = null;
            const account = &unused;
```

あわせて `handleUi` の `.account = &req.ctx(Self).user` を一時的に `.account = &unused_ui` にし、直前に `var unused_ui: ?u64 = null;` を置く。

Expected: `log: and its access line names the user`、API のアップロードの `user` のチェック、`log: the access line of a signed-in page names the user` が FAIL。確かめたら `git checkout src/server.zig` で戻し、ビルドし直す。

- [ ] **Step 4: `docs/ops.md` を直す**

`access` の表の `user` の行を次にする。

```markdown
| `user` | 利用者が分かったときだけ(画面はセッション、`/api/upload` は API キー)。認証の後で失敗した 500、503 にも付く。認証の途中で失敗した行(DB の障害など)には付かない。ファイルの配信には付かない |
```

- [ ] **Step 5: コミット**

```bash
git add scripts/e2e.sh docs/ops.md
git commit -m "test(access): check the user of a failed request end to end (#51)"
```
