# zup 第2a段階の修正(ログイン前のセッションをなくし、前段に頼る守りを zup に持たせる)実装計画

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `GET /login` を大量に送られても他の人のログインフォームが 403 にならないようにし、1アカウントのセッション、`POST /login` の大量送信、配信ファイルの sandbox を、前段の設定に頼らず zup が守る。

**Architecture:** ログイン前はサーバーに何も残さない。ログインフォームは専用の Cookie(乱数)を出し、フォームのトークンは `HMAC-SHA256(起動時の鍵, その Cookie の値)` にする。セッションはログインの成功でだけ作り、1ユーザー 16 件、全体で 4096 件に抑える。`POST /login` は、接続元ごとの回数と、検証の順番待ちの数で抑える。配信ファイルの `Content-Security-Policy: sandbox` は zup が付ける。

**Tech Stack:** Zig 0.17.1、`std.crypto.auth.hmac.sha2.HmacSha256`、`io.randomSecure`、POSIX sh + curl、Traefik v3.7(確認用)。

**Spec:** `docs/superpowers/specs/2026-12-18-zup-web-ui-2a-design.md`(以下「2a 仕様」)。今回の改訂は第3〜6、8、10、12、14、15、17、18節。

## この計画書の読み方

- 各タスクのコードは、**タスク1から順に積み上げた使い捨てのツリーで検証済み**。期待値は、この計画書のブロックを順に適用して実行した結果。実行者は、コードを書き換えず、そのまま書き、期待値と照らす。
- 変更は `diff -u` 形式(`a/` が現状、`b/` が変更後)。リポジトリの直下で `patch -p1` でも適用できる。行番号がずれていたら、文脈の行で位置を決める。
- ビルドには `mysql.h` と `libmariadb` が要る。システムの既定の場所にない環境では `-Dmariadb-include=<dir>` と `-Dmariadb-libdir=<dir>` を付ける。以下では `"${OPT[@]}"` と書く(bash の配列。このセッションの環境では `source <scratchpad>/env.sh`)。
- `scripts/e2e.sh` と `zig build test-db` は、先に `scripts/test-db.sh start`、終わったら `scripts/test-db.sh stop`(自分で起動した場合だけ止める)。
- 件数の目安(着手前: 単体 160、`smoke.sh` 77、`e2e.sh` 75): 単体はタスク1 の後 **162** → 2 **164** → 3 **169** → 4 **167**(匿名セッションのテスト2件を消すため)→ 5 **169** → 6 **172** → 7 **174** → 8 **175**。最後は `smoke.sh` **86**、`e2e.sh` **80**、`test-db` **19**、`docker-smoke.sh` **14**。

## Global Constraints

- Zig は 0.17.1。本番用バイナリは `zig build --release=safe`。
- 作業は、新しいブランチ `feat/web-ui-stateless-login` で行う。**`docs/web-ui-stateless-login` から切る**(2a の実装 `feat/web-ui-2a` の上に、仕様の改訂とこの計画書が載っている)。`main` と `master` への直接のコミットは hook が止める。
- コミットメッセージは**件名のみ**。`Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>` は別の段落(2つ目の `-m`)。`git commit` が失敗または時間切れしたら、**再試行せず、止めて報告する**。`--no-verify` などは使わない。push と PR は、ユーザーの指示があるときだけ。
- **公開リポジトリには、本物のドメイン、NFS のアドレス、ホストの IP、メールアドレスを書かない**。例には `example.com` を使う。
- Cookie: セッションは `__Host-zup_session`(HTTPS)/ `zup_session`(HTTP)。ログインフォーム用は `__Host-zup_login` / `zup_login`。どちらも `HttpOnly; SameSite=Lax; Path=/`(HTTPS では `Secure`)、`Max-Age` なし。値は 32 バイトの乱数の base64url(43 文字)。
- セッションは、**ログインに成功したときだけ**作る。アイドル `SESSION_LIFETIME` 分、絶対 24 時間。1ユーザー 16 件(超える分は、そのユーザーの最も長く使っていないもの)、全体で 4096 件(期限切れを掃いてから、最も古いもの)。
- ログイン前のトークン: `base64url(HMAC-SHA256(K, ログイン前の Cookie の値))`。`K` は起動時に `io.randomSecure` で作る 32 バイトで、メモリだけ。期限なし。比較は定数時間。
- `POST /login` は、ログイン前の Cookie が**ちょうど1つ**、正しい形で、`csrf` が一致しなければ 403。403 は試行の制限に数えない。`Origin` の確認、試行の制限、ダミーのハッシュ、同時検証数の上限は変えない。
- `POST /login` の判定の順は、(1) 本文と `Origin` と CSRF、(2) 接続元ごとに 60 秒で `LOGIN_RATE_LIMIT` 回(既定 20、1〜10000。成功も数え、戻さない)、(3) 順番待ち(同時に検証する数 + 32。満杯なら 503、`Retry-After: 5`、`The server is busy. Please try again in a few seconds.`)、(4) メールと接続元の組で 60 秒に 5 回。断るときは、入力されたメールを入れてフォームを再表示する。
- 接続元は、IPv4 ならそのアドレス(IPv6 形式の IPv4 を含む)、IPv6 なら /64。記録の表は、満杯なら記録せずに通す。
- 配信の応答には `Content-Security-Policy: sandbox` を常に付ける(206 と `HEAD` も)。zup が決める種類が `application/pdf`、`video/*`、`audio/*` のものは除く。設定は設けない。
- ログアウトは変えない(セッションの Cookie と、セッションごとのトークン)。
- 画面の応答ヘッダ、アップロードの挙動、DB の権限は変えない。CI のジョブ名も変えない。
- 検証していないことは、文書に「未検証」と書く。

## Review Focus

仕様が暗黙に求めていて、人が踏みやすいもの。各行のテストは、担当のタスクに入れてある。

1. **初回に、2つのタブで同時にログイン画面を開く**(どちらも Cookie なし): ブラウザに残るのは後の Cookie。先のタブの送信は 403 で、「ログイン画面に戻る」案内が出て、読み込み直せば通る。タスク3の `two first visits at once…`。
2. **IPv6 の形で届く IPv4(`::ffff:…`)と、アドレスでないクライアント IP**: /64 に切ると IPv4 全体が1つの接続元になる。切らずに扱う。タスク5の `sourceKey…`。
3. **大文字や二重の拡張子**(`clip.MP4`、`a.pdf.html`): 最後の拡張子を、大小を区別せずに見る。タスク8の `sandboxed…` と smoke。
4. **DB の障害などでログインが途中で終わる**: 順番待ちの枠を返す。返し忘れると、しばらくして全員が 503 になる。タスク7の `a place in the line is given back however the sign-in ends`。
5. **上限に数える中に、まだ掃かれていない期限切れがある**: 生きているセッションを押し出さない。タスク1の `an expired session does not count against the per-user cap`。

---

### Task 1: 1ユーザーあたり 16 件の上限

**Files:**
- Modify: `src/web/session.zig`

**Interfaces:**
- Consumes: なし。
- Produces: `session.max_per_user: usize = 16`。`Store.create` の署名は変えない。

- [ ] **Step 1: ブランチを切る**

```sh
git switch docs/web-ui-stateless-login
git switch -c feat/web-ui-stateless-login
```

- [ ] **Step 2: 失敗するテストを書く**

```diff
--- a/src/web/session.zig
+++ b/src/web/session.zig
@@ -311,6 +311,23 @@
     try std.testing.expectEqual(@as(usize, 2), st.n_authenticated);
 }
 
+test "a user holds at most 16 sessions: the 17th ends that user's least recently used one" {
+    const io = std.testing.io;
+    var st = Store.init(std.testing.allocator, idle);
+    defer st.deinit();
+    const other = try st.create(io, 0, 2, no_fp); // older than all of user 1's
+    var mine: [16]Id = undefined;
+    for (&mine, 0..) |*id, i| id.* = (try st.create(io, @intCast(10 + i), 1, no_fp)).id;
+    for (mine) |id| try std.testing.expect(st.lookup(io, 100, &id, false) != null);
+    try std.testing.expect(st.lookup(io, 101, &mine[0], true) != null); // the first is now the newest
+    const extra = try st.create(io, 200, 1, no_fp);
+    try std.testing.expect(st.lookup(io, 201, &mine[1], false) == null);
+    try std.testing.expect(st.lookup(io, 201, &mine[0], false) != null);
+    for (mine[2..]) |id| try std.testing.expect(st.lookup(io, 201, &id, false) != null);
+    try std.testing.expect(st.lookup(io, 201, &extra.id, false) != null);
+    try std.testing.expect(st.lookup(io, 201, &other.id, false) != null); // never another user's
+}
+
 test "expired sessions are swept before anything live is evicted" {
     const io = std.testing.io;
     var st = Store.init(std.testing.allocator, idle);
```

- [ ] **Step 3: 失敗を確認する**

Run: `zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `a user holds at most 16 sessions…` が failed。`160/161 tests passed (1 failed)`

- [ ] **Step 4: 上限を実装する**

```diff
--- a/src/web/session.zig
+++ b/src/web/session.zig
@@ -16,6 +16,8 @@
 pub const anonymous_ttl_ms: i64 = 30 * 60 * 1000;
 pub const absolute_ttl_ms: i64 = 24 * 60 * 60 * 1000;
 pub const sweep_interval_ms: i64 = 60 * 1000;
+/// Sessions one user may hold (spec section 5).
+pub const max_per_user: usize = 16;
 
 pub const Session = struct {
     /// 0 for an anonymous session (the login form's CSRF token only).
@@ -63,6 +65,7 @@
         defer self.mutex.unlock(io);
         if (now_ms - self.last_sweep_ms >= sweep_interval_ms) self.sweep(now_ms);
         const authenticated = s.isAuthenticated();
+        if (authenticated) self.makeRoomForUser(user_id);
         const cap = if (authenticated) self.max_authenticated else self.max_anonymous;
         if (self.count(authenticated) >= cap) {
             self.sweep(now_ms);
@@ -111,6 +114,24 @@
         return n;
     }
 
+    /// At the per-user cap, that user's least recently used session goes (spec section 17): one
+    /// account can hold only a small part of the shared table.
+    fn makeRoomForUser(self: *Store, user_id: u64) void {
+        var n: usize = 0;
+        var oldest: ?[32]u8 = null;
+        var oldest_ms: i64 = std.math.maxInt(i64);
+        var it = self.map.iterator();
+        while (it.next()) |e| {
+            if (e.value_ptr.user_id != user_id) continue;
+            n += 1;
+            if (e.value_ptr.last_ms < oldest_ms) {
+                oldest_ms = e.value_ptr.last_ms;
+                oldest = e.key_ptr.*;
+            }
+        }
+        if (n >= max_per_user) self.remove(oldest.?);
+    }
+
     fn count(self: *const Store, authenticated: bool) usize {
         return if (authenticated) self.n_authenticated else self.n_anonymous;
     }
```

- [ ] **Step 5: 通ることを確認する**

Run: `zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `161/161 tests passed`

- [ ] **Step 6: 期限切れを数えないテストを書く**

絶対期限が切れても、掃除(60 秒おき)の前は表に残る。直前まで使っていたものは「最も新しい」ので、そのまま数えると、生きているセッションが代わりに消える。

```diff
--- a/src/web/session.zig
+++ b/src/web/session.zig
@@ -349,6 +349,22 @@
     try std.testing.expect(st.lookup(io, 201, &other.id, false) != null); // never another user's
 }
 
+test "an expired session does not count against the per-user cap" {
+    const io = std.testing.io;
+    var st = Store.init(std.testing.allocator, idle);
+    defer st.deinit();
+    const old = try st.create(io, 0, 1, no_fp);
+    var t: i64 = 0;
+    while (t < absolute_ttl_ms - 1) : (t += idle - 1) _ = st.lookup(io, t, &old.id, true);
+    var live: [15]Id = undefined;
+    for (&live) |*id| id.* = (try st.create(io, absolute_ttl_ms - 10, 1, no_fp)).id;
+    // busy to the end, so it is the most recently used of the 16 when its lifetime runs out
+    try std.testing.expect(st.lookup(io, absolute_ttl_ms - 5, &old.id, true) != null);
+    const extra = try st.create(io, absolute_ttl_ms + 1, 1, no_fp); // before the next sweep
+    for (live) |id| try std.testing.expect(st.lookup(io, absolute_ttl_ms + 2, &id, false) != null);
+    try std.testing.expect(st.lookup(io, absolute_ttl_ms + 2, &extra.id, false) != null);
+}
+
 test "expired sessions are swept before anything live is evicted" {
     const io = std.testing.io;
     var st = Store.init(std.testing.allocator, idle);
```

Run: `zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `an expired session does not count against the per-user cap` が failed。`161/162 tests passed (1 failed)`

- [ ] **Step 7: 直す**

```diff
--- a/src/web/session.zig
+++ b/src/web/session.zig
@@ -65,7 +65,7 @@
         defer self.mutex.unlock(io);
         if (now_ms - self.last_sweep_ms >= sweep_interval_ms) self.sweep(now_ms);
         const authenticated = s.isAuthenticated();
-        if (authenticated) self.makeRoomForUser(user_id);
+        if (authenticated) self.makeRoomForUser(user_id, now_ms);
         const cap = if (authenticated) self.max_authenticated else self.max_anonymous;
         if (self.count(authenticated) >= cap) {
             self.sweep(now_ms);
@@ -116,13 +116,19 @@
 
     /// At the per-user cap, that user's least recently used session goes (spec section 17): one
     /// account can hold only a small part of the shared table.
-    fn makeRoomForUser(self: *Store, user_id: u64) void {
+    fn makeRoomForUser(self: *Store, user_id: u64, now_ms: i64) void {
         var n: usize = 0;
         var oldest: ?[32]u8 = null;
         var oldest_ms: i64 = std.math.maxInt(i64);
         var it = self.map.iterator();
         while (it.next()) |e| {
             if (e.value_ptr.user_id != user_id) continue;
+            if (self.expired(e.value_ptr.*, now_ms)) {
+                // Not yet swept: it must not push a live one out.
+                self.n_authenticated -= 1;
+                self.map.removeByPtr(e.key_ptr);
+                continue;
+            }
             n += 1;
             if (e.value_ptr.last_ms < oldest_ms) {
                 oldest_ms = e.value_ptr.last_ms;
```

Run: `zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `162/162 tests passed`

- [ ] **Step 8: コミットする**

```sh
git add src/web/session.zig
git commit -m "fix: cap the sessions of one user at 16" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 2: ログイン前のトークン(部品)

**Files:**
- Modify: `src/web/csrf.zig`, `src/web/session.zig`

**Interfaces:**
- Consumes: `session.Token`(`[43]u8`)。
- Produces: `csrf.LoginKey = [32]u8`、`csrf.loginToken(key: *const LoginKey, cookie_value: []const u8) session.Token`、`session.randomToken(io: Io) !Token`(公開にする)、`session.isWellFormed(value: []const u8) bool`。

- [ ] **Step 1: 失敗するテストを書く**

期待値の文字列は、独立に計算した値(`python3 -c 'import hmac,hashlib,base64; print(base64.urlsafe_b64encode(hmac.new(bytes([0x0b])*32, b"cookie-value", hashlib.sha256).digest()).rstrip(b"=").decode())'`)。

```diff
--- a/src/web/csrf.zig
+++ b/src/web/csrf.zig
@@ -39,6 +39,15 @@
     try std.testing.expect(!tokenMatches(&t, &longer));
 }
 
+test "loginToken is the HMAC-SHA256 of the cookie value, in base64url" {
+    const key: LoginKey = @splat(0x0b);
+    // computed independently (Python: hmac.new(bytes([0x0b])*32, b"cookie-value", sha256))
+    try std.testing.expectEqualStrings("iQMopaYAkdFWXg1yBlP7Ufjwb9gBV8dQhDnYxhkNqt8", &loginToken(&key, "cookie-value"));
+    const other: LoginKey = @splat(0x0c);
+    try std.testing.expect(!std.mem.eql(u8, &loginToken(&key, "cookie-value"), &loginToken(&other, "cookie-value")));
+    try std.testing.expect(!std.mem.eql(u8, &loginToken(&key, "cookie-value"), &loginToken(&key, "cookie-valuf")));
+}
+
 test "originOk" {
     try std.testing.expect(originOk(null, "a.example.com"));
     try std.testing.expect(originOk("https://a.example.com", "a.example.com"));
```

```diff
--- a/src/web/session.zig
+++ b/src/web/session.zig
@@ -207,6 +207,18 @@
 const no_fp = std.mem.zeroes([32]u8);
 const idle: i64 = 120 * 60 * 1000;
 
+test "isWellFormed accepts exactly the shape randomToken makes" {
+    const t = try randomToken(std.testing.io);
+    try std.testing.expect(isWellFormed(&t));
+    try std.testing.expect(!std.mem.eql(u8, &t, &(try randomToken(std.testing.io))));
+    try std.testing.expect(!isWellFormed(""));
+    try std.testing.expect(!isWellFormed(t[0..42]));
+    try std.testing.expect(!isWellFormed(t ++ "A"));
+    var bad = t;
+    bad[7] = '=';
+    try std.testing.expect(!isWellFormed(&bad));
+}
+
 test "create then lookup returns the session; ids and tokens are random and distinct" {
     const io = std.testing.io;
     var st = Store.init(std.testing.allocator, idle);
```

- [ ] **Step 2: 失敗を確認する**

Run: `zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^src/.*error|Build Summary"`
Expected: コンパイルエラー(`use of undeclared identifier 'LoginKey'` と `'isWellFormed'`)

- [ ] **Step 3: 実装する**

```diff
--- a/src/web/csrf.zig
+++ b/src/web/csrf.zig
@@ -1,8 +1,22 @@
-//! CSRF token comparison and the `Origin` check (2a spec, section 8). The per-session token is
-//! the protection; `Origin` is a second line, and compares the host only, not the scheme: TLS
+//! CSRF tokens and the `Origin` check (2a spec, section 8). The token (the session's, or before
+//! sign-in the one derived from a cookie) is the protection; `Origin` is a second line, and compares the host only, not the scheme: TLS
 //! is usually ended at a proxy, so the scheme seen here may differ from the one the browser used.
 const std = @import("std");
 const session = @import("session.zig");
+const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
+
+/// Key of the tokens for visitors without a session. Made at startup and kept in memory only.
+pub const LoginKey = [32]u8;
+
+/// The login form's token for the visitor whose login cookie has this value. The server keeps
+/// nothing per visitor: opening the form cannot use anything up.
+pub fn loginToken(key: *const LoginKey, cookie_value: []const u8) session.Token {
+    var mac: [Hmac.mac_length]u8 = undefined;
+    Hmac.create(&mac, cookie_value, key);
+    var out: session.Token = undefined;
+    _ = std.base64.url_safe_no_pad.Encoder.encode(&out, &mac);
+    return out;
+}
 
 /// Constant-time comparison of the submitted token with the session's.
 pub fn tokenMatches(expected: *const session.Token, submitted: ?[]const u8) bool {
```

```diff
--- a/src/web/session.zig
+++ b/src/web/session.zig
@@ -181,7 +181,8 @@
     }
 };
 
-fn randomToken(io: Io) !Token {
+/// 32 random bytes in the shape of ids and tokens.
+pub fn randomToken(io: Io) !Token {
     var raw: [32]u8 = undefined;
     try io.randomSecure(&raw);
     var out: Token = undefined;
@@ -195,12 +196,18 @@
     return k;
 }
 
-/// The store key for a cookie value; null unless it has the exact shape `create` produces.
-fn keyFromCookie(id: []const u8) ?[32]u8 {
-    if (id.len != id_len) return null;
-    for (id) |ch| {
-        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return null;
+/// Has `value` the exact shape `randomToken` makes?
+pub fn isWellFormed(value: []const u8) bool {
+    if (value.len != id_len) return false;
+    for (value) |ch| {
+        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
     }
+    return true;
+}
+
+/// The store key for a cookie value; null unless it has the shape of an id.
+fn keyFromCookie(id: []const u8) ?[32]u8 {
+    if (!isWellFormed(id)) return null;
     return keyOf(id[0..id_len]);
 }
 
```

- [ ] **Step 4: 通ることを確認する**

Run: `zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `164/164 tests passed`

- [ ] **Step 5: コミットする**

```sh
git add src/web/csrf.zig src/web/session.zig
git commit -m "feat: derive a login form token from a cookie value" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 3: ログインフォームを、サーバーに何も残さない形にする

**Files:**
- Modify: `src/web/ui.zig`, `scripts/smoke.sh`, `scripts/e2e.sh`

**Interfaces:**
- Consumes: タスク2の `csrf.LoginKey`、`csrf.loginToken`、`session.randomToken`、`session.isWellFormed`。
- Produces: `ui.login_cookie_name = "zup_login"`、`ui.secure_login_cookie_name`、`Response.set_login_cookie: ?[]const u8`、`State.login_key: csrf.LoginKey`。`server.zig` は変えない(ヘッダの配列は `Response.max_headers` の大きさで、固定の 6 件と任意の 6 件でちょうど)。

- [ ] **Step 1: 実サーバーで洪水を再現するテストを書く**

```diff
--- a/scripts/smoke.sh
+++ b/scripts/smoke.sh
@@ -104,8 +104,8 @@
 check_contains "login page: not cached" "cache-control: no-store" "$LH"
 # "no-referrer" would make browsers send "Origin: null" with the form, which is refused.
 check_contains "login page: the form may send its Origin" "referrer-policy: same-origin" "$LH"
-check_contains "session cookie flags" "set-cookie: zup_session=" "$LH"
-check_contains "session cookie is HttpOnly and SameSite" "; HttpOnly; SameSite=Lax" "$LH"
+check_contains "the login page sets a cookie for its form" "set-cookie: zup_login=" "$LH"
+check_contains "the form cookie is HttpOnly and SameSite" "; HttpOnly; SameSite=Lax" "$LH"
 check "no cookie, no account page" "303 /login" "$(curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" "$U/" | sed 's|http://[^/]*||')"
 
 WRONG=$(curl -s -m 5 -b "$JAR" -c "$JAR" -o /dev/null -w '%{http_code}' -H "$H" --data-urlencode "csrf=$TOKEN" --data-urlencode "email=dev@example.com" --data-urlencode "password=nope" "$U/login")
@@ -160,6 +160,13 @@
 check "a session on the second Cookie line is seen" "200" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" -H 'Cookie: a=1' -H "Cookie: zup_session=$SESSION2" "$U/")"
 check "the same cookie on two lines is no session" "303" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" -H "Cookie: zup_session=$SESSION2" -H "Cookie: zup_session=$SESSION2" "$U/")"
 
+# A flood of login pages from elsewhere cancels nobody's open form (spec section 17).
+curl -s -m 5 -c "$WORK/jar3" -o "$WORK/login3.html" -H "$H" "$U/login"
+check "4200 more login pages are served" "4200" "$(curl -s -m 60 -o /dev/null -w '\n%{http_code}\n' -H "$H" "$U/login?n=[1-4200]" | grep -c '^200$')"
+check "the form opened before them still signs in" "303" "$(curl -s -m 5 -b "$WORK/jar3" -o /dev/null -w '%{http_code}' -H "$H" --data-urlencode "csrf=$(token_of < "$WORK/login3.html")" --data-urlencode "email=dev@example.com" --data-urlencode "password=devpass" "$U/login")"
+STALE=$(printf 'A%.0s' $(seq 43))
+check "a stale session cookie is dropped and the form cookie set, in one answer" "2" "$(hdrs -H "Cookie: zup_session=$STALE" "$U/login" | grep -c '^set-cookie: ')"
+
 check "server survived everything" "alive" "$(kill -0 "$PID" 2>/dev/null && echo alive || echo dead)"
 check "no error lines in the server log" "0" "$(grep -c -E '\(err\)|panic' "$WORK/server.log")"
 summary
```

- [ ] **Step 2: 失敗を確認する**

Run: `zig build dev-build "${OPT[@]}" && scripts/smoke.sh 2>&1 | grep -E "^FAIL|expected|actual|passed"`
Expected: `77 passed, 3 failed`。失敗は `the login page sets a cookie for its form`、`the form opened before them still signs in`(expected 303 / actual **403**: これが直す不具合)、`a stale session cookie is dropped and the form cookie set, in one answer`

- [ ] **Step 3: 単体テストを、新しい挙動に書き換える**

匿名セッションを前提にしたテストは、置き換える。

```diff
--- a/src/web/ui.zig
+++ b/src/web/ui.zig
@@ -492,11 +492,11 @@
         return self.call(.{ .method = .POST, .path = path, .host = host, .cookie = cookie, .body = body, .client_ip = "203.0.113.5" }, now_ms);
     }
 
-    /// The anonymous session of a fresh login page: its cookie header and CSRF token.
+    /// A fresh login page: the cookie of its form (as the browser sends it back) and the token.
     fn loginPage(self: *Fx, path: []const u8, now_ms: i64) !struct { cookie: []const u8, token: []const u8 } {
         const r = try self.get(path, null, now_ms);
         try testing.expectEqual(http.Status.ok, r.status);
-        return .{ .cookie = cookiePair(r.set_cookie.?), .token = tokenIn(r.body) };
+        return .{ .cookie = cookiePair(r.set_login_cookie.?), .token = tokenIn(r.body) };
     }
 
     fn form(self: *Fx, token: []const u8, email: []const u8, pw: []const u8) ![]const u8 {
@@ -554,15 +554,17 @@
     try testing.expect(!matches(&c, "/loginx"));
 }
 
-test "the login form makes an anonymous session; cookie flags; security headers" {
+test "the login form sets a cookie of its own and keeps nothing; cookie flags; security headers" {
     var fx: Fx = undefined;
     try fx.setup("");
     defer fx.deinit();
     const r = try fx.get("/login", null, t0);
     try testing.expectEqual(http.Status.ok, r.status);
     try testing.expect(has(r.body, "name=\"csrf\" value=\""));
-    const c = r.set_cookie.?;
-    try testing.expect(std.mem.startsWith(u8, c, "zup_session="));
+    try testing.expect(r.set_cookie == null); // no session before sign-in
+    try testing.expectEqual(@as(usize, 0), fx.state.sessions.map.count());
+    const c = r.set_login_cookie.?;
+    try testing.expect(std.mem.startsWith(u8, c, "zup_login="));
     try testing.expect(has(c, "; Path=/"));
     try testing.expect(has(c, "; HttpOnly"));
     try testing.expect(has(c, "; SameSite=Lax"));
@@ -574,26 +576,28 @@
     const hs = r.headers(&buf);
     var csp_seen = false;
     var nosniff = false;
+    var cookie_sent = false;
     for (hs) |h| {
         if (std.mem.eql(u8, h.name, "content-security-policy")) csp_seen = std.mem.eql(u8, h.value, csp);
         if (std.mem.eql(u8, h.name, "x-content-type-options")) nosniff = std.mem.eql(u8, h.value, "nosniff");
+        if (std.mem.eql(u8, h.name, "set-cookie")) cookie_sent = std.mem.eql(u8, h.value, c);
     }
-    try testing.expect(csp_seen and nosniff);
+    try testing.expect(csp_seen and nosniff and cookie_sent);
     try testing.expect(has(csp, "default-src 'none'") and has(csp, "script-src 'self'") and has(csp, "frame-ancestors 'none'"));
 
     const secure = try fx.call(.{ .method = .GET, .path = "/login", .host = host, .client_ip = "1.2.3.4", .secure = true }, t0);
-    try testing.expect(has(secure.set_cookie.?, "; Secure"));
+    try testing.expect(has(secure.set_login_cookie.?, "; Secure"));
 }
 
-test "over https the session cookie has the __Host- prefix, and a planted plain one is ignored" {
+test "over https both cookies have the __Host- prefix, and planted plain ones are ignored" {
     var fx: Fx = undefined;
     try fx.setup("");
     defer fx.deinit();
     const a = fx.arena_state.allocator();
-    // Another host of the same domain can set "zup_session" for the parent domain, but no
-    // "__Host-" cookie: the browser then sends both.
+    // Another host of the same domain can set "zup_session" or "zup_login" for the parent domain,
+    // but no "__Host-" cookie: the browser then sends both.
     const id: [session.id_len]u8 = @splat('A');
-    const planted = "zup_session=" ++ id;
+    const planted = "zup_session=" ++ id ++ "; zup_login=" ++ id;
     const https = struct {
         fn get(cookie: ?[]const u8) Request {
             return .{ .method = .GET, .path = "/login", .host = host, .cookie = cookie, .client_ip = "1.2.3.4", .secure = true };
@@ -601,12 +605,11 @@
     };
 
     const page = try fx.call(https.get(planted), t0);
-    const set = page.set_cookie.?;
-    try testing.expect(std.mem.startsWith(u8, set, "__Host-zup_session="));
+    const set = page.set_login_cookie.?;
+    try testing.expect(std.mem.startsWith(u8, set, "__Host-zup_login="));
     try testing.expect(has(set, "; Path=/;") and has(set, "; Secure") and !has(set, "Domain"));
 
-    const both = try std.fmt.allocPrint(a, "{s}; {s}", .{ planted, cookiePair(set) });
-    var post: Request = https.get(both);
+    var post: Request = https.get(try std.fmt.allocPrint(a, "{s}; {s}", .{ planted, cookiePair(set) }));
     post.method = .POST;
     post.body = try fx.form(tokenIn(page.body), "me%40example.com", "correct+horse");
     const signed_in = try fx.call(post, t0);
@@ -645,17 +648,88 @@
     try testing.expectEqualStrings("same-origin", policy);
 }
 
-test "a second visit to the login form reuses the anonymous session" {
+test "a second visit to the login form keeps the cookie and the token" {
     var fx: Fx = undefined;
     try fx.setup("");
     defer fx.deinit();
     const first = try fx.loginPage("/login", t0);
     const again = try fx.get("/login", first.cookie, t0 + 1000);
-    try testing.expect(again.set_cookie == null);
+    try testing.expect(again.set_login_cookie == null);
     try testing.expectEqualStrings(first.token, tokenIn(again.body));
 }
 
-test "signing in: a new id, a redirect to the account page, the anonymous session gone" {
+test "opening the login form any number of times cancels nobody's form" {
+    var fx: Fx = undefined;
+    try fx.setup("");
+    defer fx.deinit();
+    const page = try fx.loginPage("/login", t0);
+    var i: usize = 0;
+    while (i < 5000) : (i += 1) _ = try fx.get("/login", null, t0 + 1);
+    try testing.expectEqual(@as(usize, 0), fx.state.sessions.map.count());
+    const r = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0 + 2);
+    try testing.expectEqual(http.Status.see_other, r.status);
+}
+
+test "a form stays good while another tab visits, signs in and signs out" {
+    var fx: Fx = undefined;
+    try fx.setup("");
+    defer fx.deinit();
+    const a = fx.arena_state.allocator();
+    const tab_a = try fx.loginPage("/login", t0);
+    const visit = try fx.get("/", tab_a.cookie, t0 + 1);
+    try testing.expectEqual(http.Status.see_other, visit.status);
+    try testing.expect(visit.set_cookie == null and visit.set_login_cookie == null);
+    const signed = try fx.post("/login", try fx.form(tab_a.token, "me%40example.com", "correct+horse"), tab_a.cookie, t0 + 2);
+    const both = try std.fmt.allocPrint(a, "{s}; {s}", .{ tab_a.cookie, cookiePair(signed.set_cookie.?) });
+    const acct = try fx.get("/", both, t0 + 3);
+    _ = try fx.post("/logout", try std.fmt.allocPrint(a, "csrf={s}", .{tokenIn(acct.body)}), both, t0 + 4);
+    const again = try fx.post("/login", try fx.form(tab_a.token, "me%40example.com", "correct+horse"), tab_a.cookie, t0 + 5);
+    try testing.expectEqual(http.Status.see_other, again.status);
+}
+
+test "a stale session cookie is dropped while the form cookie is set" {
+    var fx: Fx = undefined;
+    try fx.setup("");
+    defer fx.deinit();
+    const id: [session.id_len]u8 = @splat('A');
+    const r = try fx.get("/login", "zup_session=" ++ id, t0);
+    try testing.expectEqual(http.Status.ok, r.status);
+    var buf: [Response.max_headers]http.Header = undefined;
+    var cleared = false;
+    var set = false;
+    for (r.headers(&buf)) |h| {
+        if (!std.mem.eql(u8, h.name, "set-cookie")) continue;
+        if (std.mem.startsWith(u8, h.value, "zup_session=;") and has(h.value, "Max-Age=0")) cleared = true;
+        if (std.mem.startsWith(u8, h.value, "zup_login=") and !has(h.value, "Max-Age")) set = true;
+    }
+    try testing.expect(cleared and set);
+}
+
+test "two first visits at once: the form whose cookie was replaced says so, and a reload works" {
+    var fx: Fx = undefined;
+    try fx.setup("");
+    defer fx.deinit();
+    // two tabs open before the browser holds a cookie: each gets one, the browser keeps the last
+    const first = try fx.loginPage("/login", t0);
+    const second = try fx.loginPage("/login", t0);
+    const r = try fx.post("/login", try fx.form(first.token, "me%40example.com", "correct+horse"), second.cookie, t0 + 1);
+    try testing.expectEqual(http.Status.forbidden, r.status);
+    try testing.expect(has(r.body, "go back to the login page and try again"));
+    const reloaded = try fx.get("/login", second.cookie, t0 + 2);
+    const again = try fx.form(tokenIn(reloaded.body), "me%40example.com", "correct+horse");
+    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", again, second.cookie, t0 + 3)).status);
+}
+
+test "HEAD on the login page stores nothing" {
+    var fx: Fx = undefined;
+    try fx.setup("");
+    defer fx.deinit();
+    const r = try fx.call(.{ .method = .HEAD, .path = "/login", .host = host, .client_ip = "1.2.3.4" }, t0);
+    try testing.expectEqual(http.Status.ok, r.status);
+    try testing.expectEqual(@as(usize, 0), fx.state.sessions.map.count());
+}
+
+test "signing in: one session, a redirect to the account page; the form cookie is no session" {
     var fx: Fx = undefined;
     try fx.setup("");
     defer fx.deinit();
@@ -663,12 +737,13 @@
     const r = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0 + 1000);
     try testing.expectEqual(http.Status.see_other, r.status);
     try testing.expectEqualStrings("/", r.location.?);
+    try testing.expectEqual(@as(usize, 1), fx.state.sessions.map.count());
     const new_cookie = cookiePair(r.set_cookie.?);
-    try testing.expect(!std.mem.eql(u8, new_cookie, page.cookie)); // session fixation: not the old id
-    // the old (anonymous) id is dead: not just "not signed in", the session itself is gone
-    try testing.expect(fx.state.sessions.lookup(testing.io, t0 + 2000, page.cookie["zup_session=".len..], false) == null);
+    // the form's value signs nobody in, under either name
     try testing.expectEqual(http.Status.see_other, (try fx.get("/", page.cookie, t0 + 2000)).status);
-    // the new one opens the account page
+    const as_session = try std.fmt.allocPrint(fx.arena_state.allocator(), "zup_session={s}", .{page.cookie["zup_login=".len..]});
+    try testing.expectEqual(http.Status.see_other, (try fx.get("/", as_session, t0 + 2000)).status);
+    // the session cookie opens the account page
     const acct = try fx.get("/", new_cookie, t0 + 2000);
     try testing.expectEqual(http.Status.ok, acct.status);
     try testing.expect(has(acct.body, "Welcome to uPste, me."));
@@ -714,7 +789,7 @@
     const other = try fx.call(.{ .method = .POST, .path = "/login", .host = host, .cookie = page.cookie, .client_ip = "198.51.100.9", .body = try fx.form(page.token, "me%40example.com", "correct+horse") }, t0 + 2000);
     try testing.expectEqual(http.Status.see_other, other.status);
     const later = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0 + 61_000);
-    try testing.expectEqual(http.Status.forbidden, later.status); // anonymous session was consumed by the other login
+    try testing.expectEqual(http.Status.see_other, later.status); // the same form still works
 }
 
 test "a right password for an account that may not sign in is told why (and a wrong one is not)" {
@@ -760,39 +835,62 @@
     try testing.expectEqual(http.Status.ok, (try fx.get("/", cookie, t0 + 1)).status);
 }
 
-test "a form without the right token, session or origin is refused" {
+test "a form without the right token, cookie or origin is refused" {
     var fx: Fx = undefined;
     try fx.setup("");
     defer fx.deinit();
+    const a = fx.arena_state.allocator();
     const page = try fx.loginPage("/login", t0);
     const good = try fx.form(page.token, "me%40example.com", "correct+horse");
+    const value = page.cookie["zup_login=".len..];
 
     // no cookie at all
     try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", good, null, t0)).status);
     // wrong, empty and missing tokens
-    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", try fx.form(try wrongToken(fx.arena_state.allocator(), page.token), "me%40example.com", "correct+horse"), page.cookie, t0)).status);
+    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", try fx.form(try wrongToken(a, page.token), "me%40example.com", "correct+horse"), page.cookie, t0)).status);
     try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", "email=me%40example.com&password=correct+horse", page.cookie, t0)).status);
+    // the token of another visitor's cookie
+    const other = try fx.loginPage("/login", t0);
+    try testing.expect(!std.mem.eql(u8, other.cookie, page.cookie));
+    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", try fx.form(other.token, "me%40example.com", "correct+horse"), page.cookie, t0)).status);
+    // the cookie twice, or in a shape the server does not make: not used, and the next page replaces it
+    for ([_][]const u8{
+        try std.fmt.allocPrint(a, "{s}; {s}", .{ page.cookie, page.cookie }),
+        try std.fmt.allocPrint(a, "zup_login={s}A", .{value}),
+        try std.fmt.allocPrint(a, "zup_login={s}=", .{value[0 .. value.len - 1]}),
+        "zup_login=short",
+        "zup_login=",
+    }) |bad| {
+        try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", good, bad, t0)).status);
+        try testing.expect((try fx.get("/login", bad, t0)).set_login_cookie != null);
+    }
     // a foreign Origin, with everything else right
     var foreign: Request = .{ .method = .POST, .path = "/login", .host = host, .cookie = page.cookie, .body = good, .client_ip = "1.2.3.4", .origin = "https://evil.example" };
     try testing.expectEqual(http.Status.forbidden, (try fx.call(foreign, t0)).status);
     foreign.origin = "null";
     try testing.expectEqual(http.Status.forbidden, (try fx.call(foreign, t0)).status);
+    // a refused form does not count against the login limiter
+    try testing.expectEqual(@as(usize, 0), fx.state.throttle.map.count());
     // the same host passes (https or http: the scheme is not compared)
     foreign.origin = "https://files.example.com";
     try testing.expectEqual(http.Status.see_other, (try fx.call(foreign, t0)).status);
-    // a refused form does not count against the login limiter
-    try testing.expectEqual(@as(usize, 0), fx.state.throttle.map.count());
 }
 
-test "the right password with an expired anonymous session asks to start over" {
+test "the login form has no expiry of its own, and ends with the process" {
     var fx: Fx = undefined;
     try fx.setup("");
     defer fx.deinit();
     const page = try fx.loginPage("/login", t0);
-    const r = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0 + session.anonymous_ttl_ms + 1);
-    try testing.expectEqual(http.Status.forbidden, r.status);
-    try testing.expect(std.mem.startsWith(u8, r.set_cookie.?, "zup_session=;")); // the stale cookie is dropped
-    try testing.expect(has(r.set_cookie.?, "Max-Age=0"));
+    const good = try fx.form(page.token, "me%40example.com", "correct+horse");
+    const day: i64 = 24 * 60 * 60 * 1000;
+    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", good, page.cookie, t0 + 7 * day)).status);
+    // a restart makes a new key: the open form is refused, a reload of the page works
+    fx.state.deinit();
+    fx.state = try State.init(testing.allocator, testing.io, &fx.cfg);
+    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", good, page.cookie, t0 + 7 * day)).status);
+    const reloaded = try fx.get("/login", page.cookie, t0 + 7 * day);
+    const again = try fx.form(tokenIn(reloaded.body), "me%40example.com", "correct+horse");
+    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", again, page.cookie, t0 + 7 * day)).status);
 }
 
 test "oversized or empty fields are a failed login, not a lookup" {
@@ -1056,7 +1154,8 @@
     try testing.expectEqualStrings("/z/login", (try fx.get("/z/", null, t0)).location.?);
     try testing.expectEqual(http.Status.not_found, (try fx.get("/z/nothing", null, t0)).status);
     // the cookie is for the whole site, not only the prefix: the files are under /
-    try testing.expect(has(page.cookie, "zup_session=") and has((try fx.get("/z/login", null, t0)).set_cookie.?, "; Path=/;"));
+    try testing.expect(has(r.set_cookie.?, "; Path=/;"));
+    try testing.expect(has((try fx.get("/z/login", null, t0)).set_login_cookie.?, "; Path=/;"));
 }
 
 test "assets: content, ETag, conditional requests, unknown names, methods" {
@@ -1108,10 +1207,11 @@
     try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, null, 7));
     try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, "zup_session=garbage", 7));
     try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, "other=1", 7));
-    // a mere anonymous session (the login page) is not an owner
-    const anon = try fx.loginPage("/login", t0);
-    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, anon.cookie, 0));
-    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, anon.cookie, 7));
+    // the cookie of a login form is nobody's session, under either name
+    const page = try fx.loginPage("/login", t0);
+    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, page.cookie, 7));
+    const as_session = try std.fmt.allocPrint(fx.arena_state.allocator(), "zup_session={s}", .{page.cookie["zup_login=".len..]});
+    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, as_session, 7));
     // the same cookie twice is no cookie
     const twice = try std.fmt.allocPrint(fx.arena_state.allocator(), "{s}; {s}", .{ cookie, cookie });
     try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, twice, 7));
```

- [ ] **Step 4: 失敗を確認する**

Run: `zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^src/.*error|Build Summary"`
Expected: コンパイルエラー(`no field named 'set_login_cookie'`)

- [ ] **Step 5: 実装する**

```diff
--- a/src/web/ui.zig
+++ b/src/web/ui.zig
@@ -27,6 +27,21 @@
     return if (secure) secure_cookie_name else cookie_name;
 }
 
+/// The login form's own cookie (spec section 8): a random value the form's token is derived from.
+pub const login_cookie_name = "zup_login";
+pub const secure_login_cookie_name = "__Host-" ++ login_cookie_name;
+
+fn loginCookieName(secure: bool) []const u8 {
+    return if (secure) secure_login_cookie_name else login_cookie_name;
+}
+
+/// The value of the request's login cookie, when there is exactly one and it has the right shape.
+fn loginCookie(req: Request) ?session.Token {
+    const value = forms.cookie(req.cookie, loginCookieName(req.secure)) orelse return null;
+    if (!session.isWellFormed(value)) return null;
+    return value[0..session.id_len].*;
+}
+
 /// Spec section 10. `img-src data:` is for the icons Pico CSS draws with data: URIs.
 pub const csp = "default-src 'none'; style-src 'self'; script-src 'self'; img-src 'self' data:; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'";
 
@@ -67,11 +82,14 @@
     content_type: []const u8 = "text/html; charset=utf-8",
     location: ?[]const u8 = null,
     set_cookie: ?[]const u8 = null,
+    /// A second `Set-Cookie`: a page can drop a stale session and set the form's cookie at once.
+    set_login_cookie: ?[]const u8 = null,
     etag: ?[]const u8 = null,
     cache_control: []const u8 = "no-store",
     allow: ?[]const u8 = null,
     retry_after: ?[]const u8 = null,
 
+    /// The six fixed headers of `headers` and its six optional ones.
     pub const max_headers = 12;
 
     /// Every header of the answer, security headers included (spec section 10).
@@ -92,6 +110,7 @@
         const optional = [_]struct { []const u8, ?[]const u8 }{
             .{ "location", self.location },
             .{ "set-cookie", self.set_cookie },
+            .{ "set-cookie", self.set_login_cookie },
             .{ "etag", self.etag },
             .{ "allow", self.allow },
             .{ "retry-after", self.retry_after },
@@ -118,9 +137,14 @@
     /// One permit per password check that may run at the same time. Anyone can ask for a check,
     /// and bcrypt is costly on purpose: without a bound they would starve the file serving.
     verify_slots: Io.Semaphore,
+    /// Makes the login forms' tokens (spec section 8). New at every start.
+    login_key: csrf.LoginKey,
 
     pub fn init(gpa: Allocator, io: Io, cfg: *const Config) !State {
+        var login_key: csrf.LoginKey = undefined;
+        try io.randomSecure(&login_key);
         return .{
+            .login_key = login_key,
             .sessions = session.Store.init(gpa, @as(i64, cfg.session_lifetime_min) * 60 * 1000),
             .throttle = throttle.Limiter.init(gpa),
             .assets = assets.Table.init(),
@@ -165,8 +189,8 @@
         std.mem.startsWith(u8, rel, "/assets/");
 }
 
-fn sessionCookie(arena: Allocator, id: []const u8, secure: bool) Allocator.Error![]const u8 {
-    return std.fmt.allocPrint(arena, "{s}={s}{s}{s}", .{ cookieName(secure), id, cookie_attrs, if (secure) "; Secure" else "" });
+fn newCookie(arena: Allocator, name: []const u8, value: []const u8, secure: bool) Allocator.Error![]const u8 {
+    return std.fmt.allocPrint(arena, "{s}={s}{s}{s}", .{ name, value, cookie_attrs, if (secure) "; Secure" else "" });
 }
 
 fn clearCookie(secure: bool) []const u8 {
@@ -238,7 +262,7 @@
         const Auth = struct {
             /// The cookie value, when the request had one.
             sid: ?[]const u8 = null,
-            /// The live session (anonymous or not).
+            /// The live session.
             session: ?session.Session = null,
             user: ?model.LoginUser = null,
             /// A cookie was sent that no longer names a usable session: the answer should drop it.
@@ -253,10 +277,6 @@
                 a.stale_cookie = true;
                 return a;
             };
-            if (!s.isAuthenticated()) {
-                a.session = s;
-                return a;
-            }
             const user = (try self.db.findUserById(arena, s.user_id)) orelse return self.drop(a, sid);
             if (self.refusal(user) != null) return self.drop(a, sid);
             if (!std.mem.eql(u8, &password.fingerprint(user.password), &s.pw_fp)) return self.drop(a, sid);
@@ -304,22 +324,24 @@
             const a = try self.authenticate(arena, req, now_ms);
             if (a.user != null) return self.redirect(arena, .see_other, "/");
 
-            var token: session.Token = undefined;
-            var set_cookie: ?[]const u8 = if (a.stale_cookie) clearCookie(req.secure) else null;
-            if (a.session) |s| {
-                token = s.csrf;
-            } else {
-                // The anonymous session exists only to carry the CSRF token of this form.
-                const created = try self.state.sessions.create(self.io, now_ms, 0, std.mem.zeroes([32]u8));
-                token = created.session.csrf;
-                set_cookie = try sessionCookie(arena, &created.id, req.secure);
-            }
+            var r: Response = .{};
+            if (a.stale_cookie) r.set_cookie = clearCookie(req.secure);
+            // The form's token comes from a cookie of its own and the server keeps nothing, so
+            // opening this page any number of times cannot get in anybody's way (spec section 17).
+            // A cookie the browser already has is kept: the forms in its other tabs stay good.
+            const value = loginCookie(req) orelse fresh: {
+                const made = try session.randomToken(self.io);
+                r.set_login_cookie = try newCookie(arena, loginCookieName(req.secure), &made, req.secure);
+                break :fresh made;
+            };
+            const token = csrf.loginToken(&self.state.login_key, &value);
             var message: ?pages.Message = null;
             if (try forms.field(arena, req.query, "msg")) |m| {
                 // A fixed list: nothing from the query string is ever printed.
                 if (std.mem.eql(u8, m, "loggedout")) message = .{ .is_error = false, .text = msg_logged_out };
             }
-            return .{ .set_cookie = set_cookie, .body = try pages.login(arena, self.ctx(), .{ .csrf = &token, .message = message }) };
+            r.body = try pages.login(arena, self.ctx(), .{ .csrf = &token, .message = message });
+            return r;
         }
 
         fn forbidden(self: Self, arena: Allocator, a: Auth, secure: bool) !Response {
@@ -331,9 +353,10 @@
         fn loginSubmit(self: Self, arena: Allocator, req: Request, now_ms: i64) !Response {
             const a = try self.authenticate(arena, req, now_ms);
             if (a.user != null) return self.redirect(arena, .see_other, "/");
-            const anon = a.session orelse return self.forbidden(arena, a, req.secure);
             if (!csrf.originOk(req.origin, req.host)) return self.forbidden(arena, a, req.secure);
-            if (!csrf.tokenMatches(&anon.csrf, try forms.field(arena, req.body, "csrf"))) return self.forbidden(arena, a, req.secure);
+            const value = loginCookie(req) orelse return self.forbidden(arena, a, req.secure);
+            const token = csrf.loginToken(&self.state.login_key, &value);
+            if (!csrf.tokenMatches(&token, try forms.field(arena, req.body, "csrf"))) return self.forbidden(arena, a, req.secure);
 
             const email = (try forms.field(arena, req.body, "email")) orelse "";
             const pw = (try forms.field(arena, req.body, "password")) orelse "";
@@ -341,7 +364,7 @@
             // The attempt is counted here, before the password is checked: attempts still in flight
             // count against the limit too.
             if (self.state.throttle.tryAcquire(self.io, now_ms, key)) |seconds| {
-                var r = try self.loginAgain(arena, &anon.csrf, email, .too_many_requests, try std.fmt.allocPrint(arena, "Too many login attempts. Please try again in {d} seconds.", .{seconds}));
+                var r = try self.loginAgain(arena, &token, email, .too_many_requests, try std.fmt.allocPrint(arena, "Too many login attempts. Please try again in {d} seconds.", .{seconds}));
                 r.retry_after = try std.fmt.allocPrint(arena, "{d}", .{seconds});
                 return r;
             }
@@ -359,12 +382,12 @@
             if (!usable) _ = self.state.dummy_verifies.fetchAdd(1, .monotonic);
             const stored_hash: []const u8 = if (usable) found.?.password else &self.state.dummy_hash;
             const matched = self.checkPassword(stored_hash, pw) and usable;
-            if (!matched) return self.loginAgain(arena, &anon.csrf, email, .unauthorized, msg_bad_credentials);
+            if (!matched) return self.loginAgain(arena, &token, email, .unauthorized, msg_bad_credentials);
             const user = found.?;
             // Only now, with the right password in hand, is the state of the account told.
             if (self.refusal(user)) |why| {
                 self.state.throttle.release(self.io, key); // not a guess at the password
-                return self.loginAgain(arena, &anon.csrf, email, .forbidden, why);
+                return self.loginAgain(arena, &token, email, .forbidden, why);
             }
 
             var stored: []const u8 = user.password;
@@ -384,11 +407,11 @@
             }
 
             self.state.throttle.succeed(self.io, key);
-            // A new id at every login (session fixation), and the anonymous one is gone.
+            // A new id at every login (session fixation), and what the browser held before is gone.
             if (a.sid) |sid| self.state.sessions.destroy(self.io, sid);
             const created = try self.state.sessions.create(self.io, now_ms, user.id, password.fingerprint(stored));
             var r = try self.redirect(arena, .see_other, "/");
-            r.set_cookie = try sessionCookie(arena, &created.id, req.secure);
+            r.set_cookie = try newCookie(arena, cookieName(req.secure), &created.id, req.secure);
             return r;
         }
 
```

- [ ] **Step 6: 単体テストと smoke が通ることを確認する**

Run: `zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `169/169 tests passed`

Run: `zig build dev-build "${OPT[@]}" && scripts/smoke.sh 2>&1 | grep -E "^FAIL|passed"`
Expected: `80 passed, 0 failed`

- [ ] **Step 7: e2e を合わせ、通ることを確認する**

HTTPS の確認は、Cookie の名前が `__Host-zup_login` になる。洪水の再現は、本番用のバイナリと MySQL でも実行する。

```diff
--- a/scripts/e2e.sh
+++ b/scripts/e2e.sh
@@ -201,10 +201,14 @@
 https() { curl -s -m 5 -D - -o "$WORK/https.body" -H "$H" -H 'X-Forwarded-Proto: https' "$@" | tr -d '\r'; }
 cookie_of() { sed -n 's/^set-cookie: \([^;]*\).*/\1/Ip' | head -1; }
 SC=$(https "$U/login" | cookie_of)
-check_contains "https: the cookie name has the __Host- prefix" "__Host-zup_session=" "$SC"
-SC2=$(https -H "Cookie: zup_session=planted; $SC" --data-urlencode "csrf=$(token_of < "$WORK/https.body")" --data-urlencode "email=web@example.com" --data-urlencode "password=correct horse" "$U/login" | cookie_of)
+check_contains "https: the form cookie has the __Host- prefix" "__Host-zup_login=" "$SC"
+SC2=$(https -H "Cookie: zup_session=planted; zup_login=planted; $SC" --data-urlencode "csrf=$(token_of < "$WORK/https.body")" --data-urlencode "email=web@example.com" --data-urlencode "password=correct horse" "$U/login" | cookie_of)
 check_contains "https: signing in gives a __Host- cookie" "__Host-zup_session=" "$SC2"
 check_contains "https: a planted plain cookie does not lock the user out" "HTTP/1.1 200" "$(https -H "Cookie: zup_session=planted; $SC2" "$U/")"
+# A flood of login pages from elsewhere cancels nobody's open form (spec section 17).
+curl -s -m 5 -c "$WORK/ui-jar-f" -o "$WORK/flood.html" -H "$H" "$U/login"
+check "4200 more login pages are served" "4200" "$(curl -s -m 60 -o /dev/null -w '\n%{http_code}\n' -H "$H" "$U/login?n=[1-4200]" | grep -c '^200$')"
+check "the form opened before them still signs in" "303" "$(curl -s -m 5 -b "$WORK/ui-jar-f" -o /dev/null -w '%{http_code}' -H "$H" --data-urlencode "csrf=$(token_of < "$WORK/flood.html")" --data-urlencode "email=web@example.com" --data-urlencode "password=correct horse" "$U/login")"
 check "plain http: no Secure" "0" "$(hdrs "$U/login" | grep -c '; Secure')"
 start_extra 18081 TRUSTED_PROXIES=10.255.255.255/32
 check "untrusted peer: a forged X-Forwarded-Proto does not make the cookie Secure" "0" "$(hdrs -H 'X-Forwarded-Proto: https' "http://127.0.0.1:18081/login" | grep -c '; Secure')"
```

Run: `scripts/test-db.sh start && zig build --release=safe "${OPT[@]}" && scripts/e2e.sh 2>&1 | grep -E "^FAIL|passed"`
Expected: `77 passed, 0 failed`

- [ ] **Step 8: 変異で、テストが落ちることを確認する**

次の4つを、1つずつ `src/web/ui.zig`(2つ目は `src/web/csrf.zig`)に入れて単体テストを実行し、**失敗することを確認して、手で戻す**。

| 変異 | 落ちるテスト |
|---|---|
| `loginCookie` の `if (!session.isWellFormed(value)) return null;` を `if (value.len < session.id_len) return null;` にする | `a form without the right token, cookie or origin is refused` |
| `csrf.loginToken` の鍵を `&@as(LoginKey, @splat(0))` にする(`_ = key;` を足す) | `loginToken is the HMAC-SHA256…`、`the login form has no expiry of its own…` |
| `loginForm` の `const value = loginCookie(req) orelse fresh: {` を `const value = fresh: {` にする | `a second visit to the login form keeps the cookie and the token`、`two first visits at once…`、`the login form has no expiry of its own…` |
| `loginForm` の `if (a.stale_cookie) r.set_cookie = clearCookie(req.secure);` を消す | `a stale session cookie is dropped while the form cookie is set` |

戻した後の Run: `git diff --stat src/web/csrf.zig`
Expected: 出力なし

`ui.zig` はまだコミット前なので、差分では戻し忘れが分からない。どの変異もテストが検出するので、もう一度通して確かめる。

Run: `zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `169/169 tests passed`

- [ ] **Step 9: コミットする**

```sh
git add src/web/ui.zig scripts/smoke.sh scripts/e2e.sh
git commit -m "fix: keep no session before sign-in, so a flood of login pages cancels nobody's form" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 4: 匿名セッションを保管庫から取り除く

タスク3で、匿名セッションを作る呼び出しはなくなった。使われないコードを消す(挙動は変えない)。

**Files:**
- Modify: `src/web/session.zig`, `src/web/ui.zig`

**Interfaces:**
- Consumes: タスク1の `makeRoomForUser`。
- Produces: `Store.max_sessions: usize = 4096`。消えるもの: `anonymous_ttl_ms`、`Session.isAuthenticated`、`Store.max_authenticated`、`Store.max_anonymous`、`Store.n_authenticated`、`Store.n_anonymous`。`Store.create` は `user_id != 0` を前提にする。

- [ ] **Step 1: 変える**

匿名セッションを試していたテスト2件は消し、ほかのテストは全体の上限(`max_sessions`)を使う。

```diff
--- a/src/web/session.zig
+++ b/src/web/session.zig
@@ -1,7 +1,7 @@
 //! In-memory session store (2a spec, section 5). The cookie carries a random id; the store is
 //! keyed by the SHA-256 of that id, so a dump of the process memory is no use as a cookie.
-//! Bounded: authenticated and anonymous sessions have separate caps, so a flood of anonymous
-//! login pages cannot push signed-in users out. All state is lost on restart (accepted).
+//! Only a successful sign-in makes a session: a visitor without the password cannot use up
+//! anything here. Bounded in all and per user. All state is lost on restart (accepted).
 //! The five operations below are the whole interface; a Redis or database store would offer the same.
 const std = @import("std");
 const Io = std.Io;
@@ -13,38 +13,31 @@
 pub const Id = [id_len]u8;
 pub const Token = [id_len]u8;
 
-pub const anonymous_ttl_ms: i64 = 30 * 60 * 1000;
 pub const absolute_ttl_ms: i64 = 24 * 60 * 60 * 1000;
 pub const sweep_interval_ms: i64 = 60 * 1000;
 /// Sessions one user may hold (spec section 5).
 pub const max_per_user: usize = 16;
 
 pub const Session = struct {
-    /// 0 for an anonymous session (the login form's CSRF token only).
+    /// Never 0.
     user_id: u64,
     csrf: Token,
     created_ms: i64,
     last_ms: i64,
     /// `password.fingerprint` of the user's hash when the session was made.
     pw_fp: [32]u8,
-
-    pub fn isAuthenticated(self: Session) bool {
-        return self.user_id != 0;
-    }
 };
 
 pub const Created = struct { id: Id, session: Session };
 
 pub const Store = struct {
     gpa: std.mem.Allocator,
-    /// Idle lifetime of an authenticated session (`SESSION_LIFETIME`).
+    /// Idle lifetime of a session (`SESSION_LIFETIME`).
     idle_ms: i64,
-    max_authenticated: usize = 4096,
-    max_anonymous: usize = 4096,
+    /// Sessions of all users together.
+    max_sessions: usize = 4096,
     mutex: Io.Mutex = .init,
     map: std.AutoHashMapUnmanaged([32]u8, Session) = .empty,
-    n_authenticated: usize = 0,
-    n_anonymous: usize = 0,
     last_sweep_ms: i64 = 0,
 
     pub fn init(gpa: std.mem.Allocator, idle_ms: i64) Store {
@@ -57,6 +50,7 @@
 
     /// Makes a session and returns the id for the cookie. Fails only without memory or randomness.
     pub fn create(self: *Store, io: Io, now_ms: i64, user_id: u64, pw_fp: [32]u8) !Created {
+        std.debug.assert(user_id != 0);
         const id = try randomToken(io);
         const csrf = try randomToken(io);
         const s: Session = .{ .user_id = user_id, .csrf = csrf, .created_ms = now_ms, .last_ms = now_ms, .pw_fp = pw_fp };
@@ -64,15 +58,12 @@
         self.mutex.lockUncancelable(io);
         defer self.mutex.unlock(io);
         if (now_ms - self.last_sweep_ms >= sweep_interval_ms) self.sweep(now_ms);
-        const authenticated = s.isAuthenticated();
-        if (authenticated) self.makeRoomForUser(user_id, now_ms);
-        const cap = if (authenticated) self.max_authenticated else self.max_anonymous;
-        if (self.count(authenticated) >= cap) {
+        self.makeRoomForUser(user_id, now_ms);
+        if (self.map.count() >= self.max_sessions) {
             self.sweep(now_ms);
-            if (self.count(authenticated) >= cap) self.evictOldest(authenticated);
+            if (self.map.count() >= self.max_sessions) self.evictOldest();
         }
         try self.map.put(self.gpa, keyOf(&id), s);
-        if (authenticated) self.n_authenticated += 1 else self.n_anonymous += 1;
         return .{ .id = id, .session = s };
     }
 
@@ -84,7 +75,7 @@
         defer self.mutex.unlock(io);
         const p = self.map.getPtr(key) orelse return null;
         if (self.expired(p.*, now_ms)) {
-            self.remove(key);
+            _ = self.map.remove(key);
             return null;
         }
         if (touch) p.last_ms = now_ms;
@@ -95,12 +86,11 @@
         const key = keyFromCookie(id) orelse return;
         self.mutex.lockUncancelable(io);
         defer self.mutex.unlock(io);
-        self.remove(key);
+        _ = self.map.remove(key);
     }
 
     /// Ends every session of a user (a ban, a deletion or a password reset); returns how many.
     pub fn destroyAllForUser(self: *Store, io: Io, user_id: u64) usize {
-        if (user_id == 0) return 0;
         self.mutex.lockUncancelable(io);
         defer self.mutex.unlock(io);
         var n: usize = 0;
@@ -108,7 +98,6 @@
         while (it.next()) |e| {
             if (e.value_ptr.user_id != user_id) continue;
             self.map.removeByPtr(e.key_ptr);
-            self.n_authenticated -= 1;
             n += 1;
         }
         return n;
@@ -125,7 +114,6 @@
             if (e.value_ptr.user_id != user_id) continue;
             if (self.expired(e.value_ptr.*, now_ms)) {
                 // Not yet swept: it must not push a live one out.
-                self.n_authenticated -= 1;
                 self.map.removeByPtr(e.key_ptr);
                 continue;
             }
@@ -135,23 +123,12 @@
                 oldest = e.key_ptr.*;
             }
         }
-        if (n >= max_per_user) self.remove(oldest.?);
-    }
-
-    fn count(self: *const Store, authenticated: bool) usize {
-        return if (authenticated) self.n_authenticated else self.n_anonymous;
+        if (n >= max_per_user) _ = self.map.remove(oldest.?);
     }
 
     fn expired(self: *const Store, s: Session, now_ms: i64) bool {
         if (now_ms - s.created_ms >= absolute_ttl_ms) return true;
-        const limit = if (s.isAuthenticated()) self.idle_ms else anonymous_ttl_ms;
-        return now_ms - s.last_ms >= limit;
-    }
-
-    fn remove(self: *Store, key: [32]u8) void {
-        const s = self.map.get(key) orelse return;
-        _ = self.map.remove(key);
-        if (s.isAuthenticated()) self.n_authenticated -= 1 else self.n_anonymous -= 1;
+        return now_ms - s.last_ms >= self.idle_ms;
     }
 
     /// One pass; removing the entry just visited is safe (the std hash map only marks its slot).
@@ -159,25 +136,22 @@
         self.last_sweep_ms = now_ms;
         var it = self.map.iterator();
         while (it.next()) |e| {
-            if (!self.expired(e.value_ptr.*, now_ms)) continue;
-            if (e.value_ptr.isAuthenticated()) self.n_authenticated -= 1 else self.n_anonymous -= 1;
-            self.map.removeByPtr(e.key_ptr);
+            if (self.expired(e.value_ptr.*, now_ms)) self.map.removeByPtr(e.key_ptr);
         }
     }
 
-    /// Drops the least recently used session of one kind (only reached with the cap full of live ones).
-    fn evictOldest(self: *Store, authenticated: bool) void {
+    /// Drops the least recently used session (only reached with the cap full of live ones).
+    fn evictOldest(self: *Store) void {
         var oldest: ?[32]u8 = null;
         var oldest_ms: i64 = std.math.maxInt(i64);
         var it = self.map.iterator();
         while (it.next()) |e| {
-            if (e.value_ptr.isAuthenticated() != authenticated) continue;
             if (e.value_ptr.last_ms < oldest_ms) {
                 oldest_ms = e.value_ptr.last_ms;
                 oldest = e.key_ptr.*;
             }
         }
-        if (oldest) |k| self.remove(k);
+        if (oldest) |k| _ = self.map.remove(k);
     }
 };
 
@@ -294,18 +268,7 @@
         try std.testing.expect(st.lookup(io, t, &a.id, true) != null);
     }
     try std.testing.expect(st.lookup(io, absolute_ttl_ms, &a.id, true) == null);
-    try std.testing.expectEqual(@as(usize, 0), st.n_authenticated);
-}
-
-test "an anonymous session lives 30 minutes" {
-    const io = std.testing.io;
-    var st = Store.init(std.testing.allocator, idle);
-    defer st.deinit();
-    const a = try st.create(io, 0, 0, no_fp);
-    try std.testing.expect(!a.session.isAuthenticated());
-    try std.testing.expect(st.lookup(io, anonymous_ttl_ms - 1, &a.id, false) != null);
-    try std.testing.expect(st.lookup(io, anonymous_ttl_ms, &a.id, false) == null);
-    try std.testing.expectEqual(@as(usize, 0), st.n_anonymous);
+    try std.testing.expectEqual(@as(usize, 0), st.map.count());
 }
 
 test "destroy and destroyAllForUser" {
@@ -315,38 +278,21 @@
     const a = try st.create(io, 0, 1, no_fp);
     const b = try st.create(io, 0, 1, no_fp);
     const c = try st.create(io, 0, 2, no_fp);
-    const anon = try st.create(io, 0, 0, no_fp);
     st.destroy(io, &a.id);
     try std.testing.expect(st.lookup(io, 1, &a.id, true) == null);
     st.destroy(io, "not an id"); // harmless
     try std.testing.expectEqual(@as(usize, 1), st.destroyAllForUser(io, 1));
     try std.testing.expect(st.lookup(io, 1, &b.id, true) == null);
     try std.testing.expect(st.lookup(io, 1, &c.id, true) != null);
-    try std.testing.expect(st.lookup(io, 1, &anon.id, true) != null);
-    try std.testing.expectEqual(@as(usize, 0), st.destroyAllForUser(io, 0)); // user 0 is not "all anonymous"
-    try std.testing.expect(st.lookup(io, 1, &anon.id, true) != null);
-    try std.testing.expectEqual(@as(usize, 1), st.n_authenticated);
-    try std.testing.expectEqual(@as(usize, 1), st.n_anonymous);
-}
-
-test "a flood of anonymous sessions never evicts a signed-in one" {
-    const io = std.testing.io;
-    var st = Store.init(std.testing.allocator, idle);
-    defer st.deinit();
-    st.max_anonymous = 3;
-    st.max_authenticated = 2;
-    const user = try st.create(io, 0, 9, no_fp);
-    var i: usize = 0;
-    while (i < 50) : (i += 1) _ = try st.create(io, @intCast(i), 0, no_fp);
-    try std.testing.expectEqual(@as(usize, 3), st.n_anonymous);
-    try std.testing.expect(st.lookup(io, 60, &user.id, false) != null);
+    try std.testing.expectEqual(@as(usize, 0), st.destroyAllForUser(io, 0));
+    try std.testing.expectEqual(@as(usize, 1), st.map.count());
 }
 
-test "at the cap the least recently used session of that kind goes" {
+test "at the cap of all users the least recently used session goes" {
     const io = std.testing.io;
     var st = Store.init(std.testing.allocator, idle);
     defer st.deinit();
-    st.max_authenticated = 2;
+    st.max_sessions = 2;
     const a = try st.create(io, 0, 1, no_fp);
     const b = try st.create(io, 10, 2, no_fp);
     try std.testing.expect(st.lookup(io, 20, &a.id, true) != null); // a is now newer than b
@@ -354,7 +300,7 @@
     try std.testing.expect(st.lookup(io, 31, &b.id, false) == null);
     try std.testing.expect(st.lookup(io, 31, &a.id, false) != null);
     try std.testing.expect(st.lookup(io, 31, &c.id, false) != null);
-    try std.testing.expectEqual(@as(usize, 2), st.n_authenticated);
+    try std.testing.expectEqual(@as(usize, 2), st.map.count());
 }
 
 test "a user holds at most 16 sessions: the 17th ends that user's least recently used one" {
@@ -394,12 +340,12 @@
     const io = std.testing.io;
     var st = Store.init(std.testing.allocator, idle);
     defer st.deinit();
-    st.max_authenticated = 2;
+    st.max_sessions = 2;
     const old1 = try st.create(io, 0, 1, no_fp);
     const live = try st.create(io, idle - 5, 2, no_fp);
     _ = old1;
     const fresh = try st.create(io, idle + 1, 3, no_fp); // old1 is idle-expired: it is swept, live stays
     try std.testing.expect(st.lookup(io, idle + 2, &live.id, false) != null);
     try std.testing.expect(st.lookup(io, idle + 2, &fresh.id, false) != null);
-    try std.testing.expectEqual(@as(usize, 2), st.n_authenticated);
+    try std.testing.expectEqual(@as(usize, 2), st.map.count());
 }
```

```diff
--- a/src/web/ui.zig
+++ b/src/web/ui.zig
@@ -167,7 +167,7 @@
         const id = forms.cookie(cookie_header, secure_cookie_name) orelse
             forms.cookie(cookie_header, cookie_name) orelse return false;
         const s = self.sessions.lookup(io, now_ms, id, false) orelse return false;
-        return s.isAuthenticated() and s.user_id == owner_id;
+        return s.user_id == owner_id;
     }
 };
 
```

- [ ] **Step 2: 通ることを確認する**

Run: `zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `167/167 tests passed`

Run: `grep -rn "anonymous\|isAuthenticated\|n_authenticated" src/`
Expected: 出力なし

Run: `zig build dev-build "${OPT[@]}" && scripts/smoke.sh 2>&1 | tail -1`
Expected: `80 passed, 0 failed`

- [ ] **Step 3: コミットする**

```sh
git add src/web/session.zig src/web/ui.zig
git commit -m "refactor: drop the anonymous sessions from the store" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 5: 接続元のキー

**Files:**
- Modify: `src/web/throttle.zig`

**Interfaces:**
- Consumes: `proxy.parseAddr(text) !proxy.Addr`(`[16]u8`。IPv4 は `::ffff:a.b.c.d`)。
- Produces: `throttle.sourceKey(client_ip: []const u8) throttle.Key`、`throttle.Limiter.max: u32`(既定 `max_attempts`)。

- [ ] **Step 1: 失敗するテストを書く**

```diff
--- a/src/web/throttle.zig
+++ b/src/web/throttle.zig
@@ -92,6 +92,36 @@
     }
 };
 
+test "sourceKey: an IPv4 address is itself, IPv6 is grouped by /64" {
+    const eq = struct {
+        fn f(a: []const u8, b: []const u8) bool {
+            return std.mem.eql(u8, &sourceKey(a), &sourceKey(b));
+        }
+    }.f;
+    try std.testing.expect(eq("203.0.113.7", "203.0.113.7"));
+    try std.testing.expect(!eq("203.0.113.7", "203.0.113.8"));
+    // eight hex groups is how `proxy.format` writes an IPv6 address
+    try std.testing.expect(eq("2001:db8:1:2:3:4:5:6", "2001:db8:1:2:ffff:ffff:ffff:ffff"));
+    try std.testing.expect(eq("2001:db8:1:2:3:4:5:6", "2001:db8:1:2::1"));
+    try std.testing.expect(!eq("2001:db8:1:2:3:4:5:6", "2001:db8:1:3:3:4:5:6"));
+    // IPv4 written as IPv6 is that IPv4 address: cut to 64 bits, all of IPv4 would be one source
+    try std.testing.expect(eq("::ffff:203.0.113.7", "203.0.113.7"));
+    try std.testing.expect(!eq("::ffff:203.0.113.8", "::ffff:203.0.113.7"));
+    // what is not an address stands for itself
+    try std.testing.expect(eq("unknown", "unknown"));
+    try std.testing.expect(!eq("unknown", "unknowm"));
+}
+
+test "a limiter can allow another number of attempts" {
+    var l = Limiter.init(std.testing.allocator);
+    defer l.deinit();
+    l.max = 2;
+    const key = sourceKey("203.0.113.7");
+    try std.testing.expect(l.tryAcquire(std.testing.io, 0, key) == null);
+    try std.testing.expect(l.tryAcquire(std.testing.io, 0, key) == null);
+    try std.testing.expectEqual(@as(?u32, 60), l.tryAcquire(std.testing.io, 0, key));
+}
+
 fn failTimes(l: *Limiter, n: u32, now_ms: i64, key: Key) void {
     var i: u32 = 0;
     while (i < n) : (i += 1) _ = l.tryAcquire(std.testing.io, now_ms, key);
```

- [ ] **Step 2: 失敗を確認する**

Run: `zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^src/.*error|Build Summary"`
Expected: コンパイルエラー(`use of undeclared identifier 'sourceKey'`)

- [ ] **Step 3: 実装する**

```diff
--- a/src/web/throttle.zig
+++ b/src/web/throttle.zig
@@ -5,6 +5,7 @@
 const std = @import("std");
 const Io = std.Io;
 const Sha256 = std.crypto.hash.sha2.Sha256;
+const proxy = @import("../proxy.zig");
 
 pub const max_attempts: u32 = 5;
 pub const window_ms: i64 = 60 * 1000;
@@ -25,8 +26,27 @@
     return out;
 }
 
+/// Where a request comes from, as a limiter key: an IPv4 address as it is, an IPv6 address cut to
+/// its /64 (one user may use any address inside it), and text that is not an address as it is.
+pub fn sourceKey(client_ip: []const u8) Key {
+    var h = Sha256.init(.{});
+    if (proxy.parseAddr(client_ip)) |a| {
+        const v4 = std.mem.allEqual(u8, a[0..10], 0) and a[10] == 0xff and a[11] == 0xff;
+        h.update("address");
+        h.update(a[0..if (v4) a.len else 8]);
+    } else |_| {
+        h.update("text");
+        h.update(client_ip);
+    }
+    var out: Key = undefined;
+    h.final(&out);
+    return out;
+}
+
 pub const Limiter = struct {
     gpa: std.mem.Allocator,
+    /// Attempts one key may make in a window.
+    max: u32 = max_attempts,
     mutex: Io.Mutex = .init,
     map: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
 
@@ -52,7 +72,7 @@
                 e.* = .{ .count = 1, .start_ms = now_ms };
                 return null;
             }
-            if (e.count < max_attempts) {
+            if (e.count < self.max) {
                 e.count += 1;
                 return null;
             }
```

- [ ] **Step 4: 通ることを確認する**

Run: `zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `169/169 tests passed`

- [ ] **Step 5: コミットする**

```sh
git add src/web/throttle.zig
git commit -m "feat: key a sign-in source by its IPv4 address or IPv6 /64" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 6: 接続元ごとの `POST /login` の制限

**Files:**
- Modify: `src/config.zig`, `src/web/ui.zig`, `scripts/e2e.sh`, `deploy/zup.env.example`, `deploy/docker/zup.env.example`

**Interfaces:**
- Consumes: タスク5の `throttle.sourceKey`、`Limiter.max`。
- Produces: `Config.login_rate_limit: u32`(`LOGIN_RATE_LIMIT`)、`State.sources: throttle.Limiter`、`Ui(Db).tooMany(arena, token, email, seconds)`。`throttle.keyFor` の第2引数には、クライアント IP の文字列ではなく `&sourceKey(...)` を渡す。

- [ ] **Step 1: 実サーバーのテストを書く**

`e2e.sh` の本体のサーバーは、同じ接続元から 60 秒に 20 回前後の `POST /login` を送るので、上限を大きくする。上限の確認は、小さい値で起動した別のサーバーで行う。

```diff
--- a/scripts/e2e.sh
+++ b/scripts/e2e.sh
@@ -39,6 +39,7 @@
 
 env DB_CONNECTION=mysql DB_HOST=127.0.0.1 DB_PORT=13306 DB_DATABASE=upste DB_USERNAME=zup DB_PASSWORD=zup-test-pw \
     UPLOAD_URL="http://files.localhost:$PORT" STORAGE_PATH="$ST" LISTEN="127.0.0.1:$PORT" PER_UPLOAD_LIMIT=1 \
+    LOGIN_RATE_LIMIT=1000 \
     "$BIN" > "$WORK/server.log" 2>&1 &
 PID=$!
 wait_for_port "$PORT" || { cat "$WORK/server.log"; exit 1; }
@@ -195,6 +196,13 @@
 curl -s -m 5 -o /dev/null -b "$JAR" -H "$H" -H "X-Forwarded-For: 9.7.4.1" -H "Cookie: zup_session=$SES" "$U/$OWN"
 check "after logout the owner counts again" "1" "$(($(own_views) - b))"
 
+# One source may post the sign-in form only so often (spec 2a, section 6, step 4).
+start_extra 18086 LOGIN_RATE_LIMIT=2
+check "source limit: the first post is answered" "401 " "$(ui_login "$WORK/ui-jar-l" l1@example.com bad 18086)"
+check "source limit: so is the second" "401 " "$(ui_login "$WORK/ui-jar-l" l2@example.com bad 18086)"
+check "source limit: the third is refused, right password or not" "429 " "$(ui_login "$WORK/ui-jar-l" web@example.com 'correct horse' 18086)"
+stop_extra
+
 # Cookie flags follow the trust in the proxy; the prefix moves the UI.
 check_contains "trusted proxy, https: the cookie is Secure" "; Secure" "$(hdrs -H 'X-Forwarded-Proto: https' "$U/login")"
 # Over https the cookie is "__Host-"; curl's jar is not used (the test connection itself is http).
```

- [ ] **Step 2: 失敗を確認する**

Run: `scripts/test-db.sh start && zig build --release=safe "${OPT[@]}" && scripts/e2e.sh 2>&1 | grep -E "^FAIL|expected|actual|passed"`
Expected: `79 passed, 1 failed`。`source limit: the third is refused…`(expected `429 ` / actual `303 /`)

- [ ] **Step 3: 単体テストを書く**

```diff
--- a/src/config.zig
+++ b/src/config.zig
@@ -267,6 +267,12 @@
     try std.testing.expectEqualStrings("", d.ui_base_path);
     try std.testing.expectEqual(@as(u6, 10), d.password_hash_rounds);
     try std.testing.expectEqual(@as(u32, 120), d.session_lifetime_min);
+    try std.testing.expectEqual(@as(u32, 20), d.login_rate_limit);
+    try std.testing.expectEqual(@as(u32, 5), (try loadWith(arena, "LOGIN_RATE_LIMIT=5\n")).login_rate_limit);
+    try std.testing.expectEqual(@as(u32, 10000), (try loadWith(arena, "LOGIN_RATE_LIMIT=10000\n")).login_rate_limit);
+    for ([_][]const u8{ "LOGIN_RATE_LIMIT=0\n", "LOGIN_RATE_LIMIT=10001\n", "LOGIN_RATE_LIMIT=many\n" }) |bad| {
+        try std.testing.expectError(error.InvalidSetting, loadWith(arena, bad));
+    }
     try std.testing.expectEqualStrings("uPste", d.site_name);
     try std.testing.expectEqualStrings("Me", d.owner_name);
     try std.testing.expectEqualStrings("me@example.com", d.owner_email);
```

```diff
--- a/src/web/ui.zig
+++ b/src/web/ui.zig
@@ -815,6 +815,67 @@
     try testing.expectEqual(http.Status.see_other, later.status); // the same form still works
 }
 
+test "one source may post only LOGIN_RATE_LIMIT times a window, successes included" {
+    var fx: Fx = undefined;
+    try fx.setup("");
+    defer fx.deinit();
+    fx.cfg.login_rate_limit = 3;
+    fx.state.deinit();
+    fx.state = try State.init(testing.allocator, testing.io, &fx.cfg);
+    const page = try fx.loginPage("/login", t0);
+    const good = try fx.form(page.token, "me%40example.com", "correct+horse");
+    const bad = try fx.form(page.token, "me%40example.com", "wrong");
+    // refused before the password matters: not counted
+    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", "x=1", page.cookie, t0)).status);
+    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", good, page.cookie, t0)).status);
+    try testing.expectEqual(http.Status.unauthorized, (try fx.post("/login", bad, page.cookie, t0)).status);
+    try testing.expectEqual(http.Status.unauthorized, (try fx.post("/login", bad, page.cookie, t0)).status);
+    const r = try fx.post("/login", good, page.cookie, t0 + 1000);
+    try testing.expectEqual(http.Status.too_many_requests, r.status);
+    try testing.expectEqualStrings("59", r.retry_after.?);
+    try testing.expect(has(r.body, "Too many login attempts. Please try again in 59 seconds."));
+    try testing.expect(has(r.body, "value=\"me@example.com\""));
+    try testing.expect(r.set_cookie == null);
+    // another source is not affected, and the window ends
+    const other = try fx.call(.{ .method = .POST, .path = "/login", .host = host, .cookie = page.cookie, .client_ip = "198.51.100.9", .body = good }, t0 + 1000);
+    try testing.expectEqual(http.Status.see_other, other.status);
+    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", good, page.cookie, t0 + 61_000)).status);
+}
+
+test "a refused source leaves nothing in the table of emails" {
+    var fx: Fx = undefined;
+    try fx.setup("");
+    defer fx.deinit();
+    fx.state.sources.max = 1;
+    const page = try fx.loginPage("/login", t0);
+    try testing.expectEqual(http.Status.unauthorized, (try fx.post("/login", try fx.form(page.token, "a%40example.com", "x"), page.cookie, t0)).status);
+    try testing.expectEqual(http.Status.too_many_requests, (try fx.post("/login", try fx.form(page.token, "b%40example.com", "x"), page.cookie, t0)).status);
+    try testing.expectEqual(@as(usize, 1), fx.state.throttle.map.count());
+}
+
+test "an IPv6 source is its /64, for both limits" {
+    var fx: Fx = undefined;
+    try fx.setup("");
+    defer fx.deinit();
+    const page = try fx.loginPage("/login", t0);
+    const bad = try fx.form(page.token, "me%40example.com", "wrong");
+    const From = struct {
+        fn post(f: *Fx, body: []const u8, cookie: []const u8, ip: []const u8) !http.Status {
+            return (try f.call(.{ .method = .POST, .path = "/login", .host = host, .cookie = cookie, .client_ip = ip, .body = body }, t0)).status;
+        }
+    };
+    // five failures from five addresses of one /64: the sixth is refused
+    for ([_][]const u8{ "2001:db8:1:2::1", "2001:db8:1:2::2", "2001:db8:1:2::3", "2001:db8:1:2::4", "2001:db8:1:2::5" }) |ip| {
+        try testing.expectEqual(http.Status.unauthorized, try From.post(&fx, bad, page.cookie, ip));
+    }
+    try testing.expectEqual(http.Status.too_many_requests, try From.post(&fx, bad, page.cookie, "2001:db8:1:2:ffff::9"));
+    try testing.expectEqual(http.Status.unauthorized, try From.post(&fx, bad, page.cookie, "2001:db8:1:3::1"));
+    // and the /64 is one source
+    fx.state.sources.max = 6;
+    const other = try fx.form(page.token, "nobody%40example.com", "wrong");
+    try testing.expectEqual(http.Status.too_many_requests, try From.post(&fx, other, page.cookie, "2001:db8:1:2::77"));
+}
+
 test "a right password for an account that may not sign in is told why (and a wrong one is not)" {
     var fx: Fx = undefined;
     try fx.setup("");
```

- [ ] **Step 4: 失敗を確認する**

Run: `zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^src/.*error|Build Summary"`
Expected: コンパイルエラー(`no field named 'login_rate_limit'` と `'sources'`)

- [ ] **Step 5: 実装し、設定の例に足す**

```diff
--- a/src/config.zig
+++ b/src/config.zig
@@ -36,6 +36,8 @@
     password_hash_rounds: u6 = 10,
     /// Idle lifetime of a UI session in minutes (`SESSION_LIFETIME`).
     session_lifetime_min: u32 = 120,
+    /// Sign-in posts one source may send in a minute (`LOGIN_RATE_LIMIT`, spec 2a, section 6).
+    login_rate_limit: u32 = 20,
     site_name: []const u8 = "uPste",
     owner_name: []const u8 = "Me",
     owner_email: []const u8 = "me@example.com",
@@ -96,6 +98,7 @@
     const ui_base_path = try parseUiBasePath(arena, lookup.get("UI_BASE_PATH"));
     const password_hash_rounds = try parseBounded(u6, lookup.get("PASSWORD_HASH_ROUNDS"), 10, 4, 31);
     const session_lifetime_min = try parseBounded(u32, lookup.get("SESSION_LIFETIME"), 120, 1, 1440);
+    const login_rate_limit = try parseBounded(u32, lookup.get("LOGIN_RATE_LIMIT"), 20, 1, 10000);
     const site_name = try parseText(arena, lookup.get("SITE_NAME"), "uPste", 1, 100);
     const owner_name = try parseText(arena, lookup.get("OWNER_NAME"), "Me", 1, 255);
     const owner_email = try parseText(arena, lookup.get("OWNER_EMAIL"), "me@example.com", 1, 255);
@@ -122,6 +125,7 @@
         .ui_base_path = ui_base_path,
         .password_hash_rounds = password_hash_rounds,
         .session_lifetime_min = session_lifetime_min,
+        .login_rate_limit = login_rate_limit,
         .site_name = site_name,
         .owner_name = owner_name,
         .owner_email = owner_email,
```

```diff
--- a/src/web/ui.zig
+++ b/src/web/ui.zig
@@ -128,7 +128,10 @@
 /// What the UI keeps in memory. Created once at startup.
 pub const State = struct {
     sessions: session.Store,
+    /// Failed sign-ins per (email, source).
     throttle: throttle.Limiter,
+    /// Sign-in posts per source, whatever they name.
+    sources: throttle.Limiter,
     assets: assets.Table,
     /// Verified against when the email is unknown, so that the time does not tell whether it exists.
     dummy_hash: password.Hash,
@@ -147,6 +150,7 @@
             .login_key = login_key,
             .sessions = session.Store.init(gpa, @as(i64, cfg.session_lifetime_min) * 60 * 1000),
             .throttle = throttle.Limiter.init(gpa),
+            .sources = .{ .gpa = gpa, .max = cfg.login_rate_limit },
             .assets = assets.Table.init(),
             .dummy_hash = try password.hash(io, "zup dummy password", cfg.password_hash_rounds),
             .verify_slots = .{ .permits = @max(2, std.Thread.getCpuCount() catch 2) },
@@ -156,6 +160,7 @@
     pub fn deinit(self: *State) void {
         self.sessions.deinit();
         self.throttle.deinit();
+        self.sources.deinit();
     }
 
     /// Is the visitor with this `Cookie` header the signed-in owner of an upload? Used to not count
@@ -360,14 +365,14 @@
 
             const email = (try forms.field(arena, req.body, "email")) orelse "";
             const pw = (try forms.field(arena, req.body, "password")) orelse "";
-            const key = throttle.keyFor(email, req.client_ip);
+            // First what the source may send at all: it never reaches the database, the password
+            // check or the table below (spec section 18).
+            const source = throttle.sourceKey(req.client_ip);
+            if (self.state.sources.tryAcquire(self.io, now_ms, source)) |seconds| return self.tooMany(arena, &token, email, seconds);
+            const key = throttle.keyFor(email, &source);
             // The attempt is counted here, before the password is checked: attempts still in flight
             // count against the limit too.
-            if (self.state.throttle.tryAcquire(self.io, now_ms, key)) |seconds| {
-                var r = try self.loginAgain(arena, &token, email, .too_many_requests, try std.fmt.allocPrint(arena, "Too many login attempts. Please try again in {d} seconds.", .{seconds}));
-                r.retry_after = try std.fmt.allocPrint(arena, "{d}", .{seconds});
-                return r;
-            }
+            if (self.state.throttle.tryAcquire(self.io, now_ms, key)) |seconds| return self.tooMany(arena, &token, email, seconds);
 
             const found: ?model.LoginUser = if (email.len == 0 or email.len > max_email_len or pw.len > max_password_len)
                 null
@@ -422,6 +427,12 @@
             return password.verify(stored, pw);
         }
 
+        fn tooMany(self: Self, arena: Allocator, token: *const session.Token, email: []const u8, seconds: u32) !Response {
+            var r = try self.loginAgain(arena, token, email, .too_many_requests, try std.fmt.allocPrint(arena, "Too many login attempts. Please try again in {d} seconds.", .{seconds}));
+            r.retry_after = try std.fmt.allocPrint(arena, "{d}", .{seconds});
+            return r;
+        }
+
         fn loginAgain(self: Self, arena: Allocator, token: *const session.Token, email: []const u8, status: http.Status, text: []const u8) !Response {
             return .{ .status = status, .body = try pages.login(arena, self.ctx(), .{
                 .csrf = token,
```

```diff
--- a/deploy/zup.env.example
+++ b/deploy/zup.env.example
@@ -29,6 +29,9 @@
 #PASSWORD_HASH_ROUNDS=10
 # Idle lifetime of a UI session, minutes (1-1440). Sessions live in memory: a restart signs everybody out.
 #SESSION_LIFETIME=120
+# Sign-in posts one source (IPv4 address or IPv6 /64) may send per minute. Behind a proxy TRUSTED_PROXIES
+# must be right, or every visitor counts as the same source.
+#LOGIN_RATE_LIMIT=20
 #SITE_NAME=uPste
 #OWNER_NAME=Me
 #OWNER_EMAIL=me@example.com
```

```diff
--- a/deploy/docker/zup.env.example
+++ b/deploy/docker/zup.env.example
@@ -25,6 +25,9 @@
 UI_BASE_PATH=/z
 #PASSWORD_HASH_ROUNDS=10
 #SESSION_LIFETIME=120
+# Sign-in posts one source (IPv4 address or IPv6 /64) may send per minute. Behind a proxy TRUSTED_PROXIES
+# must be right, or every visitor counts as the same source.
+#LOGIN_RATE_LIMIT=20
 #SITE_NAME=uPste
 #OWNER_NAME=Me
 #OWNER_EMAIL=me@example.com
```

- [ ] **Step 6: 通ることを確認する**

Run: `zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `172/172 tests passed`

Run: `zig build --release=safe "${OPT[@]}" && scripts/e2e.sh 2>&1 | grep -E "^FAIL|passed"`
Expected: `80 passed, 0 failed`

Run: `zig build dev-build "${OPT[@]}" && scripts/smoke.sh 2>&1 | grep -E "^FAIL|passed"`
Expected: `80 passed, 0 failed`

- [ ] **Step 7: コミットする**

```sh
git add src/config.zig src/web/ui.zig scripts/e2e.sh deploy/zup.env.example deploy/docker/zup.env.example
git commit -m "fix: limit how often one source may post the sign-in form" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 7: パスワード検証の順番待ちの上限

**Files:**
- Modify: `src/web/ui.zig`

**Interfaces:**
- Consumes: タスク6の `loginSubmit`、既存の `State.verify_slots`。
- Produces: `State.max_places: u32`(同時に検証する数 + 32)、`State.verify_places: std.atomic.Value(u32)`。

枠は、接続元の制限の後、メールの表の前に取り、リクエストが終わるまで持つ(成功時の再ハッシュも bcrypt なので、その分も数える)。

- [ ] **Step 1: 失敗するテストを書く**

```diff
--- a/src/web/ui.zig
+++ b/src/web/ui.zig
@@ -1097,6 +1097,59 @@
     try testing.expectEqual(@as(usize, 1), fx.state.verify_slots.permits);
 }
 
+test "the line for a password check has an end: 503, and the email is not counted" {
+    var fx: Fx = undefined;
+    try fx.setup("");
+    defer fx.deinit();
+    // one place for each check that may run, and 32 to wait in
+    try testing.expectEqual(@as(u32, @intCast(fx.state.verify_slots.permits)) + 32, fx.state.max_places);
+    fx.state.max_places = 1;
+    const page = try fx.loginPage("/login", t0);
+    const Second = struct {
+        fx: *Fx,
+        body: []const u8,
+        cookie: []const u8,
+        answer: ?Response = null,
+
+        // Runs while the first request looks up its user, so that one holds the only place.
+        fn send(ctx: *anyopaque) void {
+            const s: *@This() = @ptrCast(@alignCast(ctx));
+            s.answer = s.fx.post("/login", s.body, s.cookie, t0) catch unreachable;
+        }
+    };
+    var second: Second = .{ .fx = &fx, .body = try fx.form(page.token, "other%40example.com", "x"), .cookie = page.cookie };
+    fx.db.during_find_login = .{ .ctx = &second, .run = Second.send };
+    const first = try fx.post("/login", try fx.form(page.token, "me%40example.com", "bad"), page.cookie, t0);
+    try testing.expectEqual(http.Status.unauthorized, first.status);
+    const r = second.answer.?;
+    try testing.expectEqual(http.Status.service_unavailable, r.status);
+    try testing.expectEqualStrings("5", r.retry_after.?);
+    try testing.expect(has(r.body, "The server is busy. Please try again in a few seconds."));
+    try testing.expect(has(r.body, "value=\"other@example.com\""));
+    try testing.expectEqual(@as(usize, 1), fx.state.throttle.map.count()); // the first one only
+}
+
+test "a place in the line is given back however the sign-in ends" {
+    var fx: Fx = undefined;
+    try fx.setup("");
+    defer fx.deinit();
+    fx.state.max_places = 1;
+    const page = try fx.loginPage("/login", t0);
+    const good = try fx.form(page.token, "me%40example.com", "correct+horse");
+    const bad = try fx.form(page.token, "me%40example.com", "bad");
+
+    fx.db.fail_find_login_once = error.ConnectionLost;
+    try testing.expectError(error.ConnectionLost, fx.post("/login", good, page.cookie, t0));
+    fx.db.logins.items[0].banned = true;
+    try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", good, page.cookie, t0)).status);
+    fx.db.logins.items[0].banned = false;
+    try testing.expectEqual(http.Status.see_other, (try fx.post("/login", good, page.cookie, t0)).status);
+    // five wrong passwords, then the refusal by the table of emails
+    for (0..5) |_| try testing.expectEqual(http.Status.unauthorized, (try fx.post("/login", bad, page.cookie, t0)).status);
+    try testing.expectEqual(http.Status.too_many_requests, (try fx.post("/login", bad, page.cookie, t0)).status);
+    try testing.expectEqual(@as(u32, 0), fx.state.verify_places.load(.monotonic));
+}
+
 test "a database failure while signing in is the caller's error, and nothing is recorded" {
     var fx: Fx = undefined;
     try fx.setup("");
```

- [ ] **Step 2: 失敗を確認する**

Run: `zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^src/.*error|Build Summary"`
Expected: コンパイルエラー(`no field named 'max_places'`)

- [ ] **Step 3: 実装する**

```diff
--- a/src/web/ui.zig
+++ b/src/web/ui.zig
@@ -54,6 +54,9 @@
 const msg_not_activated = "Your account has not been approved yet. You will be notified via email when your account status changes.";
 const msg_banned = "You have been banned. Contact an admin if you believe that this is an error.";
 const msg_logged_out = "You have been logged out.";
+/// Password checks that may wait for a slot; past them a sign-in is turned away (spec section 6).
+const max_verify_queue: u32 = 32;
+const msg_busy = "The server is busy. Please try again in a few seconds.";
 const msg_form_expired = "The form could not be verified. Your session may have expired: go back to the login page and try again.";
 
 const max_email_len = 255;
@@ -140,12 +143,16 @@
     /// One permit per password check that may run at the same time. Anyone can ask for a check,
     /// and bcrypt is costly on purpose: without a bound they would starve the file serving.
     verify_slots: Io.Semaphore,
+    /// Sign-ins being checked or waiting for a slot, and how many there may be.
+    verify_places: std.atomic.Value(u32) = .init(0),
+    max_places: u32,
     /// Makes the login forms' tokens (spec section 8). New at every start.
     login_key: csrf.LoginKey,
 
     pub fn init(gpa: Allocator, io: Io, cfg: *const Config) !State {
         var login_key: csrf.LoginKey = undefined;
         try io.randomSecure(&login_key);
+        const slots = @max(2, std.Thread.getCpuCount() catch 2);
         return .{
             .login_key = login_key,
             .sessions = session.Store.init(gpa, @as(i64, cfg.session_lifetime_min) * 60 * 1000),
@@ -153,7 +160,8 @@
             .sources = .{ .gpa = gpa, .max = cfg.login_rate_limit },
             .assets = assets.Table.init(),
             .dummy_hash = try password.hash(io, "zup dummy password", cfg.password_hash_rounds),
-            .verify_slots = .{ .permits = @max(2, std.Thread.getCpuCount() catch 2) },
+            .verify_slots = .{ .permits = slots },
+            .max_places = @as(u32, @intCast(slots)) + max_verify_queue,
         };
     }
 
@@ -163,6 +171,17 @@
         self.sources.deinit();
     }
 
+    /// Takes a place in the line for a password check; false when it is full.
+    fn takePlace(self: *State) bool {
+        if (self.verify_places.fetchAdd(1, .monotonic) < self.max_places) return true;
+        self.leavePlace();
+        return false;
+    }
+
+    fn leavePlace(self: *State) void {
+        _ = self.verify_places.fetchSub(1, .monotonic);
+    }
+
     /// Is the visitor with this `Cookie` header the signed-in owner of an upload? Used to not count
     /// the owner's own views (spec section 11). Reads only: the idle timer is not renewed and the
     /// database is not asked.
@@ -369,6 +388,14 @@
             // check or the table below (spec section 18).
             const source = throttle.sourceKey(req.client_ip);
             if (self.state.sources.tryAcquire(self.io, now_ms, source)) |seconds| return self.tooMany(arena, &token, email, seconds);
+            // Then a place in the line for the password check. Waiting has an end: a flood from
+            // many sources is turned away instead of piling up.
+            if (!self.state.takePlace()) {
+                var r = try self.loginAgain(arena, &token, email, .service_unavailable, msg_busy);
+                r.retry_after = "5";
+                return r;
+            }
+            defer self.state.leavePlace();
             const key = throttle.keyFor(email, &source);
             // The attempt is counted here, before the password is checked: attempts still in flight
             // count against the limit too.
```

- [ ] **Step 4: 通ることを確認する**

Run: `zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `174/174 tests passed`

- [ ] **Step 5: 変異で、テストが落ちることを確認する**

次を1つずつ入れて単体テストを実行し、**失敗することを確認して、手で戻す**。

| 変異 | 落ちるテスト |
|---|---|
| `ui.zig`: `defer self.state.leavePlace();` を消す | `a place in the line is given back however the sign-in ends` |
| `ui.zig`: `takePlace` の `< self.max_places` を `< 1000` にする | `the line for a password check has an end…` |
| `ui.zig`: `self.state.sources.tryAcquire(...)` の行を消す | `one source may post only…`、`a refused source…`、`an IPv6 source is its /64…` |
| `throttle.zig`: `if (v4) a.len else 8` を `if (v4) a.len else a.len` にする | `sourceKey…`、`an IPv6 source is its /64…` |

戻した後の Run: `zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `174/174 tests passed`

- [ ] **Step 6: コミットする**

```sh
git add src/web/ui.zig
git commit -m "fix: turn a sign-in away when too many password checks are waiting" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 8: 配信ファイルの sandbox を zup が付ける

**Files:**
- Modify: `src/download.zig`, `src/server.zig`, `scripts/smoke.sh`, `deploy/docker/compose.example.yml`

**Interfaces:**
- Consumes: `download.contentTypeFor(ext)`、`names.extensionOf(name)`。
- Produces: `download.sandboxed(name: []const u8) bool`。

- [ ] **Step 1: 実サーバーのテストを書く**

```diff
--- a/scripts/smoke.sh
+++ b/scripts/smoke.sh
@@ -167,6 +167,17 @@
 STALE=$(printf 'A%.0s' $(seq 43))
 check "a stale session cookie is dropped and the form cookie set, in one answer" "2" "$(hdrs -H "Cookie: zup_session=$STALE" "$U/login" | grep -c '^set-cookie: ')"
 
+# Served files are sandboxed by zup itself (spec 2a, section 18), except PDF, video and audio.
+up() { printf '%s\n' "$1" > "$WORK/up"; curl -s -m 5 -F key=devkey -F "file=@$WORK/up;filename=$1" "$U/api/upload" | sed 's/.*"url":"[^"]*\/\([^"\/]*\)".*/\1/'; }
+sandboxed() { hdrs "$@" | grep -c -x 'content-security-policy: sandbox'; }
+PAGE=$(up page.html)
+check "an uploaded page is sandboxed" "1" "$(sandboxed "$U/$PAGE")"
+check "on a range request too" "1" "$(sandboxed -H 'Range: bytes=0-1' "$U/$PAGE")"
+check "and on HEAD" "1" "$(sandboxed -I "$U/$PAGE")"
+check "so is an image" "1" "$(sandboxed "$U/$(up pic.png)")"
+check "a PDF is not sandboxed" "0" "$(sandboxed "$U/$(up doc.pdf)")"
+check "nor is a video, whatever the case of its extension" "0" "$(sandboxed "$U/$(up clip.MP4)")"
+
 check "server survived everything" "alive" "$(kill -0 "$PID" 2>/dev/null && echo alive || echo dead)"
 check "no error lines in the server log" "0" "$(grep -c -E '\(err\)|panic' "$WORK/server.log")"
 summary
```

- [ ] **Step 2: 失敗を確認する**

Run: `zig build dev-build "${OPT[@]}" && scripts/smoke.sh 2>&1 | grep -E "^FAIL|passed"`
Expected: `82 passed, 4 failed`。失敗は `an uploaded page is sandboxed`、`on a range request too`、`and on HEAD`、`so is an image`

- [ ] **Step 3: 単体テストを書き、失敗を確認する**

```diff
--- a/src/download.zig
+++ b/src/download.zig
@@ -242,6 +242,15 @@
     try testing.expectEqualStrings("application/octet-stream", contentTypeFor(""));
 }
 
+test "sandboxed: everything but PDF, video and audio" {
+    for ([_][]const u8{ "a.txt", "a.html", "a.SVG", "a.png", "a.zip", "a.exe", "a", "a.pdf.html" }) |name| {
+        try testing.expect(sandboxed(name));
+    }
+    for ([_][]const u8{ "a.pdf", "a.PDF", "a.mp4", "a.webm", "a.mp3", "a.ogg", "a.wav", "a.flac", "a.b.Mp4" }) |name| {
+        try testing.expect(!sandboxed(name));
+    }
+}
+
 test "parseRange" {
     try testing.expect((try parseRange(null, 100)) == null);
     try testing.expect((try parseRange("items=0-5", 100)) == null);
```

Run: `zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^src/.*error|Build Summary"`
Expected: コンパイルエラー(`use of undeclared identifier 'sandboxed'`)

- [ ] **Step 4: 実装し、compose の例から Traefik のミドルウェアを消す**

`zup-sandbox` ミドルウェアと `zup-media` ルーターは要らなくなる(この例は `SENDFILE_METHOD=null` なので、zup のヘッダがそのまま届く)。

```diff
--- a/src/download.zig
+++ b/src/download.zig
@@ -91,6 +91,15 @@
     return "application/octet-stream";
 }
 
+/// Whether a served file gets `Content-Security-Policy: sandbox`: all of them but PDF, video and
+/// audio, which some browsers cannot show sandboxed (spec 2a, section 18). The web UI shares the
+/// origin of the files, so this does not depend on what stands in front of zup.
+pub fn sandboxed(name: []const u8) bool {
+    const ct = contentTypeFor(names.extensionOf(name));
+    if (std.mem.eql(u8, ct, "application/pdf")) return false;
+    return !std.mem.startsWith(u8, ct, "video/") and !std.mem.startsWith(u8, ct, "audio/");
+}
+
 pub const Range = struct { start: u64, end_inclusive: u64 };
 
 /// Single `bytes=a-b` / `bytes=a-` / `bytes=-n` range. Null means "serve the
```

```diff
--- a/src/server.zig
+++ b/src/server.zig
@@ -292,27 +292,29 @@
             }
 
             const prepared = download.prepare(arena, self.cfg, found) catch |err| return respondServerError(req, err);
-            const common = [_]http.Header{
+            const all = [_]http.Header{
                 .{ .name = "content-disposition", .value = prepared.content_disposition },
                 .{ .name = "x-content-type-options", .value = "nosniff" },
+                .{ .name = "content-security-policy", .value = "sandbox" },
             };
+            const common: []const http.Header = all[0..if (download.sandboxed(found.name)) all.len else all.len - 1];
             switch (prepared.body) {
                 .x_accel => |p| {
-                    var buf: [4]http.Header = undefined;
-                    try req.respond("", .{ .extra_headers = proxyHeaders(&buf, &common, "x-accel-redirect", p, found.name) });
+                    var buf: [5]http.Header = undefined;
+                    try req.respond("", .{ .extra_headers = proxyHeaders(&buf, common, "x-accel-redirect", p, found.name) });
                 },
                 .x_sendfile => |p| {
-                    var buf: [4]http.Header = undefined;
-                    try req.respond("", .{ .extra_headers = proxyHeaders(&buf, &common, "x-sendfile", p, found.name) });
+                    var buf: [5]http.Header = undefined;
+                    try req.respond("", .{ .extra_headers = proxyHeaders(&buf, common, "x-sendfile", p, found.name) });
                 },
-                .direct => |content_type| return self.sendDirect(req, found.rel_path, content_type, &common, headers.range),
+                .direct => |content_type| return self.sendDirect(req, found.rel_path, content_type, common, headers.range),
             }
             return true;
         }
 
         /// Headers for the proxy-served modes. Content-Type is sent only when
         /// the file must be forced to text/plain; otherwise the proxy decides.
-        fn proxyHeaders(buf: *[4]http.Header, common: []const http.Header, accel_name: []const u8, accel_value: []const u8, name: []const u8) []const http.Header {
+        fn proxyHeaders(buf: *[5]http.Header, common: []const http.Header, accel_name: []const u8, accel_value: []const u8, name: []const u8) []const http.Header {
             var n: usize = 0;
             for (common) |h| {
                 buf[n] = h;
@@ -358,7 +360,7 @@
                 fr.seekTo(start) catch |err| return respondServerError(req, err);
             }
 
-            var hs: [6]http.Header = undefined;
+            var hs: [7]http.Header = undefined;
             var n: usize = 0;
             for (common) |h| {
                 hs[n] = h;
```

```diff
--- a/deploy/docker/compose.example.yml
+++ b/deploy/docker/compose.example.yml
@@ -32,17 +32,6 @@
       - traefik.http.routers.zup.tls=true
       - traefik.http.routers.zup.service=zup
       - traefik.http.services.zup.loadbalancer.server.port=8080
-      # Required where the web UI is exposed: uploads share its origin, so served files are sandboxed.
-      # Only the file router gets this; on the UI it would block its scripts and forms.
-      - traefik.http.middlewares.zup-sandbox.headers.customresponseheaders.Content-Security-Policy=sandbox
-      - traefik.http.routers.zup.middlewares=zup-sandbox
-      # PDF, video and audio go without it (some browsers cannot show them sandboxed): the same files,
-      # matched first. The list is zup's application/pdf, video/* and audio/* extensions.
-      - traefik.http.routers.zup-media.rule=Host(`files.example.com`) && PathRegexp(`^/[A-Za-z0-9]+\.([A-Za-z0-9.]*\.)?(?i:pdf|mp4|webm|mp3|ogg|wav|flac)$$`)
-      - traefik.http.routers.zup-media.priority=110
-      - traefik.http.routers.zup-media.entrypoints=websecure
-      - traefik.http.routers.zup-media.tls=true
-      - traefik.http.routers.zup-media.service=zup
       # Web UI (2a), while UI_BASE_PATH=/z: /z/... and /z go to zup, everything else of the UI stays with PHP.
       - traefik.http.routers.zup-ui.rule=Host(`files.example.com`) && (PathPrefix(`/z/`) || Path(`/z`))
       - traefik.http.routers.zup-ui.priority=100
```

- [ ] **Step 5: 通ることを確認する**

Run: `zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}" 2>&1 | grep -E "^error: '|Build Summary"`
Expected: `175/175 tests passed`

Run: `zig build dev-build "${OPT[@]}" && scripts/smoke.sh 2>&1 | grep -E "^FAIL|passed"`
Expected: `86 passed, 0 failed`

- [ ] **Step 6: コミットする**

```sh
git add src/download.zig src/server.zig scripts/smoke.sh deploy/docker/compose.example.yml
git commit -m "fix: sandbox the served files in zup itself" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### Task 9: 文書と、全体の確認

**Files:**
- Modify: `docs/ops.md`, `docs/docker.md`, `README.md`, `deploy/nginx.conf.example`

**Interfaces:**
- Consumes: タスク1〜8の挙動。
- Produces: なし。

- [ ] **Step 1: 文書を変える**

```diff
--- a/docs/ops.md
+++ b/docs/ops.md
@@ -36,7 +36,7 @@
 - `TRUSTED_PROXIES`(CIDR のカンマ区切り。既定 `127.0.0.0/8,::1`)は、`X-Forwarded-Proto` と `CLIENT_IP_HEADER` を信じる接続元。ここにない接続元のヘッダは無視する。
   `CLIENT_IP_HEADER` の既定は `X-Forwarded-For`(右から見て、信頼リストにない最初の要素を使う)。Docker と Cloudflare の構成は `docs/docker.md`。
 - Web UI(第2段階の 2a。`docs/ops.md` の「Web UI」の節)の設定: `UI_BASE_PATH`(既定は空。共存の間は `/z`)、`PASSWORD_HASH_ROUNDS`(bcrypt のコスト。既定 10、4〜31)、
-  `SESSION_LIFETIME`(セッションのアイドル期限、分。既定 120、1〜1440)、`SITE_NAME`(既定 `uPste`)、`OWNER_NAME` / `OWNER_EMAIL`(アカウントのトップのサポート連絡先)。
+  `SESSION_LIFETIME`(セッションのアイドル期限、分。既定 120、1〜1440)、`LOGIN_RATE_LIMIT`(1つの接続元が 60 秒に送れる `POST /login` の回数。既定 20、1〜10000)、`SITE_NAME`(既定 `uPste`)、`OWNER_NAME` / `OWNER_EMAIL`(アカウントのトップのサポート連絡先)。
 - zup は**作業ディレクトリの `.env`** も読む(実環境の変数が優先)。`deploy/zup.service` は `WorkingDirectory=/` を指定するので、
   systemd で動かすときに効くのは `EnvironmentFile`(`/etc/zup/zup.env`)だけ。手元で動かすときは、起動するディレクトリに `.env` を置ける。
 - 次の 2 組は手で揃える(自動では検査されない)。
@@ -71,16 +71,21 @@
 - **共存の間は `UI_BASE_PATH=/z`** にする。画面は `/z/`、`/z/login`、`/z/assets/...` に出る。ルートの `/`、`/login`、`/u/...`、`/a/...` は PHP のまま。
   ログインの入口を zup に切り替えると、PHP のままの画面(アップロードの一覧、管理画面)に、PHP のセッションなしで入れなくなるため。
   Traefik は `PathPrefix(`/z/`)` と `Path(`/z`)` を zup に振る(`docs/docker.md`)。最終の切り替え(2d の後)で `UI_BASE_PATH` を空にする。
-- **セッションはプロセスのメモリにある。再起動すると、全員がログインし直す。** 件数には上限がある(ログイン済み 4096、未ログイン 4096。未ログインの洪水が、ログイン済みを押し出さない)。
+- **セッションはプロセスのメモリにある。再起動すると、全員がログインし直す。** 同時に持てるセッションは、1ユーザーあたり 16 件(超えると、そのユーザーの最も長く使っていないものが消える)、全体で 4096 件(満杯なら期限切れを消し、それでも満杯なら、誰のものでも最も長く使っていないものが消える)。
+  ログインしていない訪問者の状態は持たない。ログインフォームは、専用の Cookie(HTTPS では `__Host-zup_login`)から作ったトークンを使う。
   期限はアイドル `SESSION_LIFETIME` 分と、絶対 24 時間。旧 PHP のセッション(`upste_session`)とは共有しない(Cookie 名は、HTTPS では `__Host-zup_session`、HTTP では `zup_session`)。
 - ログインは、メールと接続元の組ごとに、60 秒に 5 回まで失敗できる(超えると 429 と `Retry-After`)。接続元は `TRUSTED_PROXIES` の規則で決まる(`docs/docker.md`)。
-  これはプロセスのメモリ上の制限なので、前段のレート制限(Traefik、Cloudflare)も併用する。
+- **`POST /login` は、接続元ごとに 60 秒に `LOGIN_RATE_LIMIT` 回(既定 20)まで**(成功も数える。超えると 429)。接続元は IPv4 アドレスか IPv6 の /64。
+  パスワードの検証の順番待ちが 32 を超えると、503 で断る。
+- **前段にプロキシを置くときは、`TRUSTED_PROXIES` を必ず正しく設定する。** 漏れると全員が同じ接続元になり、誰か1人の大量送信で全員がログインできなくなる。
+- これらはメモリ上の制限で、数百以上の接続元に分散した総当たりは止めきれない。前段のレート制限(Traefik、Cloudflare など)は、あれば併用する(必須ではない)。
 - パスワードは bcrypt。旧 PHP の `$2y$` をそのまま検証し、`PASSWORD_HASH_ROUNDS` と違うコストのハッシュは、ログイン時に `$2y$` で書き直す(PHP に戻しても検証できる)。
 - **PHP と zup の `PASSWORD_HASH_ROUNDS` は、同じ値にする**(どちらも既定は 10)。違うと、片方でログインするたびに、もう片方がハッシュを書き直す。zup のセッションは保存されたハッシュに結び付くので、そのたびに、そのユーザーの zup の他のセッションが失効する。
   両方の値を変えたときも、次のログインで1回失効する。コストが設定と違うアカウントは、応答時間の差で、存在を推測されうる(ログインすると解消する)。
-- パスワードの検証を同時に実行するのは、CPU の数(最低2)まで。超える分は順番を待つ。
+- パスワードの検証を同時に実行するのは、CPU の数(最低2)まで。超える分は順番を待つ(待てるのは 32 まで)。
 - 画面は、配信するファイルと**同じホスト**にある(`UPLOAD_URL` のホスト)。同じオリジンのため、配信するファイルが画面の Cookie を読めないことが前提になる:
-  配信ファイルを `text/plain` に固定する、`nosniff`、プロキシで `Content-Security-Policy: sandbox` を付ける(`deploy/nginx.conf.example`、`docs/docker.md`)を、**画面を出す環境では必須**とする。
+  配信ファイルを `text/plain` に固定する、`nosniff`、`Content-Security-Policy: sandbox`(PDF・動画・音声を除く)の3つが、**画面を出す環境では必須**。zup が付けるので、前段の設定は要らない。
+  ただし **`SENDFILE_METHOD=x-accel` では、nginx が応答を作り直して zup のヘッダを落とす**ので、`deploy/nginx.conf.example` の `add_header` が必要(`x-sendfile` は未検証)。
   セッション Cookie は `HttpOnly; SameSite=Lax`。信頼する接続元が `X-Forwarded-Proto: https` を付けるときは `Secure` も付く。
 - 画面の応答には、`Content-Security-Policy: default-src 'none'; style-src 'self'; script-src 'self'; ...` などを付ける。画面は外部のスクリプトや CDN を使わない。
 - **前段のプロキシで、画面の応答の `Referrer-Policy` を `no-referrer` に書き換えない。** ブラウザがフォーム送信に `Origin: null` を付け、zup が 403 で断るので、ログインもログアウトもできなくなる。
@@ -116,5 +121,5 @@
 
 - `Content-Type` が `text/plain` に固定される拡張子は、zup(`src/download.zig` の `contentTypeFor`)と nginx の `types`(`deploy/nginx.conf.example`)の**両方**に同じ一覧がある。片方に足したら、もう片方にも足す。
 - nginx は、`X-Accel-Redirect` への応答の `Content-Type` を、バックエンド(zup)の値のまま採用する(zup が付けた場合)。zup が付けない拡張子は、nginx の `types` で決まる。`mime.types` と `types` の重複は、nginx の警告(`duplicate extension`)が出るだけで、後の定義が優先される。
-- `Content-Security-Policy: sandbox` は、PDF・動画・音声以外に付く(`map $zup_csp`)。Chrome 159 では、`.html` `.xhtml` `.svg` のスクリプトは実行されず、`.png` `.pdf` `.mp4` `.mp3` は表示・再生できた(PDF と動画に付けても同様。除外は他のブラウザへの保険)。Firefox と Safari は未検証。確認:
+- `Content-Security-Policy: sandbox` は、PDF・動画・音声以外に付く(zup の `src/download.zig` の `sandboxed` と、nginx の `map $zup_csp`)。`X-Accel-Redirect` を使わない構成で nginx を前段に置くと、同じヘッダが2つ付くが、害はない。Chrome 159 では、`.html` `.xhtml` `.svg` のスクリプトは実行されず、`.png` `.pdf` `.mp4` `.mp3` は表示・再生できた(PDF と動画に付けても同様。除外は他のブラウザへの保険)。Firefox と Safari は未検証。確認:
   `curl -k -sD - -o /dev/null --resolve a.example.com:443:127.0.0.1 https://a.example.com/<name>.xhtml | grep -i -E 'content-type|content-security'`
```

```diff
--- a/docs/docker.md
+++ b/docs/docker.md
@@ -58,26 +58,28 @@
 - 切り替え前に、既存の名前に拡張子のないものがないか確認する(`docs/cutover.md` の事前確認)。
 
 **Traefik の版は、手元では未確認。** `PathRegexp`、`priority`、ラベルの書式は、使っている版の公式ドキュメントで確認する。
-compose の例は `docker compose config` で構文だけを確認した。Traefik での振り分けは、実機で確認していない。
+compose の例は `docker compose config` で構文を確認した。Traefik で確認した範囲は、次の節の末尾に書く。
 
 ## Traefik 側で補うもの(nginx が担っていた守り)
 
-zup は、タイムアウト、同時接続数、レート制限を持たない(コア仕様 第10節)。nginx がなくなるので、Traefik 側で補う。
+zup は、タイムアウトと同時接続数の上限を持たない(コア仕様 第10節)。nginx がなくなるので、Traefik 側で補う。
 
 - エントリポイントの読み取り・書き込みのタイムアウト(スロークライアント対策)。
 - リクエスト本文のバッファリング(`buffering` ミドルウェア)と、本文の上限(`PER_UPLOAD_LIMIT` に合わせる)。
-- 同時接続数の制限(`inFlightReq`)とレート制限(`rateLimit`)。
-- 配信レスポンスの `Content-Security-Policy: sandbox`(nginx の例では PDF・動画・音声を除いて付けていた)。
-  zup は、HTML、SVG、JS などを `text/plain` に固定し、`X-Content-Type-Options: nosniff` を付ける。CSP はその上の多層防御。
-  Traefik の `headers` ミドルウェアは、Content-Type で出し分けられないので、`compose.example.yml` は、PDF・動画・音声の拡張子を別のルーター(`zup-media`)に分けて、CSP なしにしている。
-  **Web UI を出す環境では、このヘッダは必須**(2a 仕様 第10節)。画面のルーター(`zup-ui`)には付けない(画面のスクリプトとフォームが動かなくなる)。
+- 同時接続数の制限(`inFlightReq`)。
+- `/api/upload` のレート制限(`rateLimit`)。
+
+次の2つは **zup が行うので、Traefik の設定は要らない**。
+
+- 配信レスポンスの `Content-Security-Policy: sandbox`(PDF・動画・音声を除く)。zup は、あわせて HTML、SVG、JS などを `text/plain` に固定し、`X-Content-Type-Options: nosniff` を付ける。
+- ログインのレート制限(接続元ごと。`docs/ops.md` の「Web UI」)。**`TRUSTED_PROXIES` に Traefik のネットワークを正しく指定する**こと。漏れると全員が同じ接続元になる。
 
 **ミドルウェアの名前、オプション、既定値は、Traefik の版で異なる。** 版を確認して、公式ドキュメントから設定する。
-確認済みなのは、`compose.example.yml` のルーターと `zup-sandbox` ミドルウェアだけ(Traefik v3.7。ラベルと同じ内容をファイルプロバイダで読ませ、ヘッダの有無と `__Host-` の Cookie を確認した。Docker プロバイダでのラベルの読み込み、他の版、上の他のミドルウェアは未検証)。
+確認済みなのは、`compose.example.yml` のルーターだけ(Traefik v3.7。ラベルと同じ内容をファイルプロバイダで読ませ、振り分けと、zup が付けるヘッダ、`__Host-` の Cookie を確認した。Docker プロバイダでのラベルの読み込み、他の版、上のミドルウェアは未検証)。
 
 ## Cloudflare とクライアント IP
 
-クライアント IP は、ビューカウンタの重複排除(同じ IP から同じファイルを60分に1回だけ数える)、Web UI のログイン試行の制限(メールと IP の組ごと)、ログに使う。
+クライアント IP は、ビューカウンタの重複排除(同じ IP から同じファイルを60分に1回だけ数える)、Web UI のログインの制限(接続元ごとと、メールと接続元の組ごと)、ログに使う。
 偽装されると、閲覧数が増減するだけでなく、**ログイン試行の制限を回避して、パスワードを何度も試せる**。Web UI を出すときは、下の条件を守る。
 
 Cloudflare のドキュメント(https://developers.cloudflare.com/fundamentals/reference/http-headers/ )で確認した点:
@@ -126,7 +128,7 @@
 - 画面の `/z/...` は、2階層以上のパス(と、拡張子を持たない `/z`)なので、ファイルの URL(拡張子を含む1階層)とは衝突しない。
 - セッションの Cookie は `Path=/` で、ファイルの URL にも付く(所有者の閲覧を数えないため)。
 - 画面は、ファイルと同じホストにある。配信ファイルを画面と同じオリジンで実行されないように、`docs/ops.md` の「Web UI」の守りを必ず入れる。
-- ログイン試行の制限は、zup のメモリ上のもの(メールと接続元の組ごと)。Cloudflare の前段のレート制限(ルール)も、`/z/login` に掛けることを勧める(**未検証**)。
+- ログインの制限は、zup が持つ(接続元ごとと、メールと接続元の組ごと。`docs/ops.md`)。Cloudflare の背後では、`CLIENT_IP_HEADER` の設定がないと接続元がエッジの IP になる(下の「Cloudflare とクライアント IP」)。Cloudflare のレート制限(ルール)の併用は任意(**未検証**)。
 
 ## Redis(旧 PHP のキャッシュ)
 
```

```diff
--- a/README.md
+++ b/README.md
@@ -52,7 +52,7 @@
 ## セキュリティ
 
 - **zup を、nginx なしで、インターネットに直接公開しないでください。** タイムアウトや接続数の上限は、nginx に任せています。
-- 配信ホストは、アプリ本体と別のドメインにすることを推奨します。配信レスポンスには、`X-Content-Type-Options: nosniff` を付けます。`deploy/nginx.conf.example` では、`Content-Security-Policy: sandbox` も付けます(PDF・動画・音声を除く)。
+- 配信ホストは、アプリ本体と別のドメインにすることを推奨します。配信レスポンスには、zup が `X-Content-Type-Options: nosniff` と `Content-Security-Policy: sandbox` を付けます(sandbox は PDF・動画・音声を除く)。
 
 ## 未検証の点
 
```

```diff
--- a/deploy/nginx.conf.example
+++ b/deploy/nginx.conf.example
@@ -9,6 +9,7 @@
 # PDFs, video and audio are left out (Chrome's PDF viewer does not work in a sandbox);
 # $sent_http_content_type is the type of the final response, also after X-Accel-Redirect.
 # An empty value makes add_header skip the header.
+# zup sends the same header itself, but nginx drops it after X-Accel-Redirect: keep this.
 map $sent_http_content_type $zup_csp {
     default                "sandbox";
     ~^application/pdf      "";
```

- [ ] **Step 2: Traefik で、振り分けと配信のヘッダを確認する**

ミドルウェアなしで、zup のヘッダがそのまま届くことを確かめる。接頭辞 `/z` の開発用サーバーは、使い捨ての場所で作る(`$T` は空の一時ディレクトリ。リポジトリは変えない)。

```sh
mkdir -p $T/src $T/dyn $T/store
git archive HEAD | tar -x -C $T/src
sed -i 's|^\(\s*\)\.require_user_approval|\1.ui_base_path = "/z",\n&|' $T/src/src/dev_main.zig
(cd $T/src && zig build dev-build "${OPT[@]}")
```

`$T/labels2traefik.py`(ラベルを、ファイルプロバイダの設定に変える):

```python
import json, sys
tree = {}
for line in open(sys.argv[1]):
    line = line.strip()
    if not line.startswith("- traefik.http."):
        continue
    key, value = line[2:].split("=", 1)
    value = value.replace("$$", "$").replace("files.example.com", "files.localhost")
    parts = key.split(".")[1:]
    node = tree
    for p in parts[:-1]:
        node = node.setdefault(p, {})
    node[parts[-1]] = value
http = tree["http"]
assert "middlewares" not in http, "the example is expected to need no middleware"
for r in http["routers"].values():
    r["priority"] = int(r["priority"])
    r["entryPoints"] = [r.pop("entrypoints")]
    if r.pop("tls", None) == "true":
        r["tls"] = {}
for name in list(http["services"]):
    http["services"][name] = {"loadBalancer": {"servers": [{"url": "http://127.0.0.1:18080"}]}}
json.dump({"http": http}, open(sys.argv[2], "w"), indent=1)
```

起動して確認する(ポート 18080 と 18443 が空いていることを先に確認する。止めるのは、ここで起動したものだけ):

```sh
python3 -I $T/labels2traefik.py deploy/docker/compose.example.yml $T/dyn/dyn.yml
$T/src/zig-out/bin/zup-dev $T/store > $T/dev.log 2>&1 & DEV=$!
docker run -d --rm --name zup-traefik-check --network host -v $T/dyn:/dyn:ro traefik:v3.7 \
  --providers.file.filename=/dyn/dyn.yml --entrypoints.websecure.address=127.0.0.1:18443 \
  --global.checknewversion=false --global.sendanonymoususage=false
sleep 3
cd $T
for n in a.txt b.pdf d.html f.svg; do
  printf '%s\n' "$n" > up.bin   # 内容が同じだと、重複排除で同じ名前が返る
  F=$(curl -sk -m 5 --resolve files.localhost:18443:127.0.0.1 -F key=devkey -F "file=@up.bin;filename=$n" https://files.localhost:18443/api/upload | sed 's/.*"url":"[^"]*\/\([^"\/]*\)".*/\1/')
  printf '%s: ' "$n"; curl -sk -m 5 --resolve files.localhost:18443:127.0.0.1 -D - -o /dev/null "https://files.localhost:18443/$F" | tr -d '\r' | grep -ci '^content-security-policy: sandbox'
done
printf 'ui: '; curl -sk -m 5 --resolve files.localhost:18443:127.0.0.1 -D - -o /dev/null https://files.localhost:18443/z/login | tr -d '\r' | grep -i '^content-security-policy' | cut -c1-44
cd - >/dev/null
```

Expected: `a.txt: 1`、`b.pdf: 0`、`d.html: 1`、`f.svg: 1`、`ui: content-security-policy: default-src 'none'`

- [ ] **Step 3: 実ブラウザで確認する(HTTP と、Traefik 経由の HTTPS)**

応答ヘッダとブラウザの扱いは curl では分からない(第2a段階で、`Referrer-Policy` の誤りを実ブラウザだけが見つけた)。ヘッドレスの Chromium で、ログイン(誤り → 正しい)、アップロード、ログアウトを通す。このセッションの操作用スクリプトは `<scratchpad>/ui-check.mjs`(HTTP)と `ui-check-https.mjs`(HTTPS)。なければ、同じ操作をブラウザで行う。

- HTTPS: Step 2 のサーバーと Traefik を使う。`node <scratchpad>/ui-check-https.mjs <出力先> https://files.localhost:18443/z`。
- HTTP: Step 2 のサーバーと Traefik を止めてから(`kill $DEV; docker stop zup-traefik-check`)、接頭辞なしの `./zig-out/bin/zup-dev <保管先>` を 18080 で起動し、`node <scratchpad>/ui-check.mjs <出力先>`。終わったら、そのサーバーも止める。

Expected: どちらもログインからログアウトまで通り、`problems:` に CSP の違反がない(誤ったパスワードの 401 の読み込みエラーは出る)。HTTPS の `cookies` は `__Host-zup_session` と `__Host-zup_login`(どちらも `secure`、`httpOnly`)。

- [ ] **Step 4: 全体を実行する**

```sh
rm -rf zig-out .zig-cache
zig fmt --check src build.zig && zig build test --summary all "${OPT[@]}"
zig build dev-build "${OPT[@]}" && scripts/smoke.sh
scripts/test-db.sh start
zig build test-db --summary all "${OPT[@]}"
zig build --release=safe "${OPT[@]}" && scripts/e2e.sh
scripts/docker-smoke.sh
scripts/test-db.sh stop
```

Expected: 単体 `175/175`、`smoke.sh` `86 passed, 0 failed`、`test-db` `19/19`、`e2e.sh` `80 passed, 0 failed`、`docker-smoke.sh` `14 passed, 0 failed`

- [ ] **Step 5: コミットする**

```sh
git add docs/ops.md docs/docker.md README.md deploy/nginx.conf.example
git commit -m "docs: describe the limits and headers zup now applies itself" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```
