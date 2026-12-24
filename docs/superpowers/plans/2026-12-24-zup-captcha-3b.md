# zup 第3b段階(キャプチャ)実装計画

> **実行する人へ:** 必須のサブスキル: superpowers:subagent-driven-development(推奨)または superpowers:executing-plans で、タスクごとに実装する。手順は、チェックボックス(`- [ ]`)で追う。

**目的:** 登録と、パスワードリセットの依頼のフォームに、キャプチャ(reCAPTCHA v2、Cloudflare Turnstile、hCaptcha のどれか 1 つ)を足す。設定したときだけ有効で、設定しなければ、いまの動きと同じ。

**構成:** 純粋なモジュール `src/captcha.zig`(提供元の表、設定の解析、ウィジェットの HTML、検証の判定、`Checker`)に、検証の呼び出し(`Verify`)を差し込む形にする。本番は `src/captcha/verify_curl.zig`(libcurl の `curl_easy`。メールの `smtp_curl.zig` と同じ作り)、単体テストは偽の関数。画面は、`ui.Response` に任意の `captcha: ?Provider` を足し、そのときだけ CSP に提供元の許可先を足す。順序は、回数制限、honeypot、最短時間、形式の検査、**キャプチャ**、重複の検索、bcrypt。

**技術:** Zig 0.17.1、libcurl(2d から。新しい依存はない)、`std.json`(応答の解析)。偽の提供元は Python 3 の標準ライブラリだけ(`scripts/fake-siteverify.py`。テストと e2e だけが使う)。

**仕様:** `docs/superpowers/specs/2026-12-24-zup-captcha-3b-design.md`(承認済み。この計画で 3 か所だけ直した: `<noscript>` の案内(第 5.1 節)、`test-captcha` の偽の提供元をスクリプトにしたこと(第 10 節、9.1 節))。親の仕様: `2026-12-21-zup-web-ui-2d-design.md`(登録、リセット、honeypot、回数制限)、`2026-12-18-zup-web-ui-2a-design.md`(CSP)。

## 前提(今の `main` でできていること)

- 第 1〜2d 段階、3a-1、3a-2a、3a-2b が入っている(`main` は PR #16 のマージコミット `8207c1a`)。単体テストは 446 本、`zig build test-image` が 37 本、`test-db` が 35 本、スモークが 86 本、e2e が 277 本(メールのサーバーを起動した状態。`scripts/test-mail.sh start`)、`docker-smoke.sh` が 25 本。
- 登録(`src/web/register_ui.zig`、`register_pages.zig`)と、リセットの依頼(`password_ui.zig`、`password_pages.zig`)は、メールが有効なとき(`APP_URL` と `MAIL_HOST`)だけある。無効なら、404。
- 登録の順序(2d): 回数制限(429)、honeypot(422)、最短時間(422)、形式の検査(422)、名前とメールの重複(422)、bcrypt、登録。リセットの依頼: 回数制限(429)、メールの形式(422)、リンクのメール。
- CSP は `src/web/ui.zig` の `pub const csp`(1 つの固定の文字列)。`Response.headers` が、すべての応答に付ける。外部のスクリプト、iframe、スタイルは、いまは許していない。
- `src/mail/smtp_curl.zig` が `globalInit` / `globalCleanup` と、libcurl の `curl_easy` の使い方(`setup` の `inline for`)の手本。`build.zig` の `linkCurl` が、`@import("curl")` を与える。`src/all_tests.zig` は libcurl を使うファイルを含まない(`smtp_curl.zig` も入っていない)。
- `forms.max_body` は 8 KiB(`src/web/forms.zig`)。`forms.field(arena, body, name)` は、デコードした値(または null)を返す。
- 開発の環境: ブランチ `docs/captcha-3b-spec` に、仕様書とこの計画書がある。**実装は、ここから `feat/captcha-3b` を切って行う**(仕様書と計画書も、同じ PR に入る)。ビルドに libmariadb の場所が要る(下の「コマンド」)。ブラウザは Chromium と Firefox が入っている。libcurl のヘッダは `/usr/include/curl/` にある(ローカルでは `-Dcurl-include` は要らない。CI は `-Dcurl-include=/usr/include/x86_64-linux-gnu`)。

## コマンド(この計画の全体で使う)

```sh
S=/tmp/claude-1000/s/043035505950/scratchpad
M=$S/mariadbc
source $S/env.sh            # LD_LIBRARY_PATH、MARIADB_PLUGIN_DIR、OPT
C=$S/zc-3b                  # このキャッシュは、終わったら消す
# 単体テスト(件数は、キャッシュされていないときだけ出る)
zig build test --summary all --cache-dir $C -Dmariadb-include=$M/include -Dmariadb-libdir=$M/lib
# 整形
zig fmt --check src build.zig build.zig.zon
# 本番のビルド
zig build --release=safe --cache-dir $C -Dmariadb-include=$M/include -Dmariadb-libdir=$M/lib
```

## 全体の制約(すべてのタスクに含まれる。仕様書から、値をそのまま写した)

- 提供元は `recaptcha`、`turnstile`、`hcaptcha`。設定は `CAPTCHA_PROVIDER`(既定 `none`。大文字小文字は区別しない。それ以外の値は `InvalidSetting`)、`CAPTCHA_SITE_KEY`、`CAPTCHA_SECRET_KEY`、`CAPTCHA_VERIFY_URL`(任意)。`none` 以外でキーのどちらかがなければ `MissingSetting`、キーに空白や制御文字があれば(または 200 文字を超えれば)`InvalidSetting`。
- 旧の `RECAPTCHA_PUBLIC_KEY` と `RECAPTCHA_PRIVATE_KEY` は、`CAPTCHA_PROVIDER` が未設定で、**両方**設定されているとき、reCAPTCHA v2 のキーとして読む。片方だけなら無効。`CAPTCHA_PROVIDER` を設定したら、旧の名前は無視する。`null` と `(empty)` は未設定(`setValue`)。
- 検証: `POST`(`application/x-www-form-urlencoded`)で `secret`、`response`、`remoteip`(接続元があるとき)、hCaptcha だけ `sitekey`。接続のタイムアウト 3 秒、全体 5 秒。応答は 16 KiB まで。証明書とホスト名は常に検証。リダイレクトは追わない。使えるプロトコルは `https`(`CAPTCHA_VERIFY_URL` が `http://` のときだけ `http` も。起動時に警告)。プロキシの環境変数は使わない。
- 判定: 応答が HTTP 200 で、JSON のオブジェクトで、`success` が真偽値で、`true` のときだけ通す。`false` は 422。届かない、時間切れ、HTTP が 200 でない、JSON でない、`success` がない・真偽値でない、は 503。トークンがない、空、4096 バイトを超える: 提供元に問い合わせず、422。
- 文言(旧と同じ): 422 は `A valid captcha is required.`。503 は `The captcha could not be checked. Please try again in a moment.`。
- 順序: 登録は、回数制限、honeypot、最短時間、形式の検査、**キャプチャ**、重複の検索、bcrypt。リセットの依頼は、回数制限、メールの形式、**キャプチャ**、リンクのメール。キャプチャが無効なら、何もしない。
- CSP: 「キャプチャを出す 2 つのページ(登録の `/register` と、リセットの依頼の `/password/email`)の、画面とエラーの出し直し」だけ、提供元の許可先を足す。ほかのページの CSP は、1 バイトも変えない。`'unsafe-inline'` と `'unsafe-eval'` は足さない。インラインのスクリプトも `style` の属性も出さない。
- ログ: 秘密鍵、サイトキー、トークン、提供元の応答の本文は、書かない(ログにも、画面にも)。`error-codes` は、`[a-z-]` だけ、40 文字まで、最初の 3 つ。
- 提供元ごとの値の表は、仕様書の第 4 節と第 5.2 節のとおり(`src/captcha.zig` の `info`)。出典は、各提供元の公式ドキュメント。
- 新しい依存を足さない。`zig fmt --check src build.zig build.zig.zon` が通る。
- コミットは、**件名だけ**(本文なし。英語)。`Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>` は、2 つ目の `-m` で付ける。`git commit` が失敗したら、止めて報告する(再試行しない)。`--no-verify` と `--no-gpg-sign` は使わない。
- 公開のリポジトリなので、本当のドメイン、IP、メールアドレスを書かない(`example.com`、`192.0.2.0/24`、`198.51.100.0/24`、`203.0.113.0/24` を使う)。

## Review Focus(仕様が含意するが、どのタスクのテストも直接は確かめないこと。最後のレビューが、意識して見る)

1. **提供元が落ちている、遅いとき**: 登録とリセットの依頼が 503 になり、**何も作らない、メールも送らない**。提供元が戻ったら、同じフォームが、そのまま通る(`my_time` が保たれる)。→ タスク 4 と 5 のテスト。
2. **キャプチャを通る前に、DB の存在確認や bcrypt に届かない**。形式の誤りや罠(honeypot、最短時間、回数制限)で断る投稿は、**提供元を呼ばない**(トークンを使わせない)。→ タスク 4 と 5 のテスト(`calls`)。
3. **JavaScript が無効**、または拡張機能が提供元のスクリプトを止めたとき: ウィジェットが出ず、トークンが付かない。フォームは壊れず、`<noscript>` が理由を伝え、投稿は 422(旧と同じ文言)になる。→ タスク 1 と 4 のテスト。
4. **秘密鍵が、どの応答にも、ログにも出ない**(エラーの出し直しを含む)。→ タスク 4 と 5 のテスト(応答の本文)。ログは、タスク 1 の `verdictOf` が、本文と鍵を受け取らない作りで守る。
5. **キャプチャだけ有効で、メールが無効**のとき: 登録とリセットの依頼のページは 404 のまま(守る対象がない)。起動のときに、警告する。→ タスク 4 のテストと、タスク 7。**ほかのページの CSP が変わらない**ことは、タスク 3 と 4 のテスト。

---

### タスク 1: `src/captcha.zig`(提供元の表、設定の解析、ウィジェット、判定、`Checker`)

**ファイル:**
- 作る: `src/captcha.zig`
- 変える: `src/all_tests.zig`(`captcha.zig` を入れる)

**インターフェース:**
- 使う: `src/web/html.zig` の `Html`(`raw`、`attr`、`finish`)。
- 渡す(後のタスクが使う):
  - `pub const Provider = enum { recaptcha, turnstile, hcaptcha }`
  - `pub const Csp = struct { script, frame, connect, style: []const u8 = "" }`(値は、空か、先頭が空白)
  - `pub const Info`、`pub fn info(p: Provider) Info`(`script`、`div_class`、`field`、`verify_url`、`sends_site_key`、`csp: Csp`)
  - `pub const Settings = struct { provider: Provider, site_key, secret_key, verify_url: []const u8 }`
  - `pub const Raw`、`pub const ParseError`、`pub fn parse(arena, raw: Raw) ParseError!?Settings`、`pub fn plainHttp(url) bool`
  - `pub const Widget = struct { provider: Provider, site_key: []const u8 }`、`pub fn widgetHtml(h: *Html, w: Widget) Allocator.Error!void`
  - `pub const Verdict = enum { passed, rejected, unavailable }`
  - `pub const Reply = union(enum) { http: struct { status: u16, body: []const u8 }, failed: []const u8 }`
  - `pub const Verify = struct { ctx: *anyopaque, run: *const fn (ctx: *anyopaque, arena: Allocator, url: []const u8, body: []const u8) Reply }`
  - `pub const max_token_len = 4096`、`pub fn requestBody(arena, s: Settings, token, client_ip) Allocator.Error![]const u8`、`pub fn verdictOf(arena, reply: Reply, client_ip) Verdict`
  - `pub const Checker = struct { settings: Settings, verify: Verify }`(`widget()`、`check(arena, token: ?[]const u8, client_ip) Verdict`)

このタスクのコードは、作業用に試作して、`zig test` で通してある(提供元の表、設定、判定の 10 本のテスト)。そのまま写す。

- [ ] **手順 1: テストを書く(ファイルは、先頭の宣言とテストだけ)**

`src/captcha.zig` を、次の内容で作る。実装は、手順 3 で、`const log` の行と `const testing` の行のあいだに入れる。

```zig
//! The captcha of the registration and of the password reset request (3b spec). Pure: the HTTPS call
//! is made by captcha/verify_curl.zig behind `Verify`, so this file and its tests need no libcurl.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Html = @import("web/html.zig").Html;

const log = std.log.scoped(.captcha);

const testing = std.testing;

test "parse: off by default, the three providers, case does not matter" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    try testing.expect((try parse(a.allocator(), .{})) == null);
    try testing.expect((try parse(a.allocator(), .{ .provider = "none", .site_key = "s", .secret_key = "k" })) == null);
    inline for (.{ .{ "recaptcha", Provider.recaptcha }, .{ "TURNSTILE", Provider.turnstile }, .{ "HCaptcha", Provider.hcaptcha } }) |c| {
        const s = (try parse(a.allocator(), .{ .provider = c[0], .site_key = "site", .secret_key = "secret" })).?;
        try testing.expectEqual(c[1], s.provider);
        try testing.expectEqualStrings("site", s.site_key);
        try testing.expectEqualStrings("secret", s.secret_key);
        try testing.expectEqualStrings(info(c[1]).verify_url, s.verify_url);
    }
}

test "parse: a provider needs both keys, and a mistake stops the start" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    try testing.expectError(error.InvalidSetting, parse(ar, .{ .provider = "captcha", .site_key = "s", .secret_key = "k" }));
    try testing.expectError(error.MissingSetting, parse(ar, .{ .provider = "turnstile", .secret_key = "k" }));
    try testing.expectError(error.MissingSetting, parse(ar, .{ .provider = "turnstile", .site_key = "s" }));
    try testing.expectError(error.InvalidSetting, parse(ar, .{ .provider = "turnstile", .site_key = "a b", .secret_key = "k" }));
    try testing.expectError(error.InvalidSetting, parse(ar, .{ .provider = "turnstile", .site_key = "s", .secret_key = "k\n" }));
    const long: [201]u8 = @splat('a');
    try testing.expectError(error.InvalidSetting, parse(ar, .{ .provider = "turnstile", .site_key = &long, .secret_key = "k" }));
}

test "parse: uPste's key names mean reCAPTCHA, only when both are set and CAPTCHA_PROVIDER says nothing" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const s = (try parse(ar, .{ .legacy_public = "pub", .legacy_private = "priv" })).?;
    try testing.expectEqual(Provider.recaptcha, s.provider);
    try testing.expectEqualStrings("pub", s.site_key);
    try testing.expectEqualStrings("priv", s.secret_key);
    try testing.expect((try parse(ar, .{ .legacy_public = "pub" })) == null);
    try testing.expect((try parse(ar, .{ .legacy_private = "priv" })) == null);
    // CAPTCHA_PROVIDER wins, and its own keys are the ones that count
    const t = (try parse(ar, .{ .provider = "hcaptcha", .site_key = "hs", .secret_key = "hk", .legacy_public = "pub", .legacy_private = "priv" })).?;
    try testing.expectEqual(Provider.hcaptcha, t.provider);
    try testing.expectEqualStrings("hs", t.site_key);
    try testing.expectError(error.MissingSetting, parse(ar, .{ .provider = "hcaptcha", .legacy_public = "pub", .legacy_private = "priv" }));
    try testing.expect((try parse(ar, .{ .provider = "none", .legacy_public = "pub", .legacy_private = "priv" })) == null);
}

test "parse: the verification URL" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const base: Raw = .{ .provider = "turnstile", .site_key = "s", .secret_key = "k" };
    var r = base;
    r.verify_url = "https://challenges.cloudflare-cn.com/turnstile/v0/siteverify";
    try testing.expectEqualStrings(r.verify_url.?, (try parse(ar, r)).?.verify_url);
    r.verify_url = "http://127.0.0.1:9/siteverify";
    try testing.expect(plainHttp((try parse(ar, r)).?.verify_url));
    for ([_][]const u8{ "ftp://x/y", "https://", "https://a b", "//x", "x", "https://x/\r\n" }) |bad| {
        r.verify_url = bad;
        try testing.expectError(error.InvalidSetting, parse(ar, r));
    }
}

test "the table: the three providers differ in the places the spec says" {
    for (std.enums.values(Provider)) |p| {
        const i = info(p);
        try testing.expect(std.mem.startsWith(u8, i.script, "https://"));
        try testing.expect(std.mem.startsWith(u8, i.verify_url, "https://"));
        try testing.expect(i.csp.script.len > 0 and i.csp.frame.len > 0);
        for ([_][]const u8{ i.csp.script, i.csp.frame, i.csp.connect, i.csp.style }) |part| try testing.expect(part.len == 0 or part[0] == ' ');
    }
    try testing.expectEqualStrings("g-recaptcha-response", info(.recaptcha).field);
    try testing.expectEqualStrings("cf-turnstile-response", info(.turnstile).field);
    try testing.expectEqualStrings("h-captcha-response", info(.hcaptcha).field);
    try testing.expect(info(.hcaptcha).sends_site_key and !info(.recaptcha).sends_site_key and !info(.turnstile).sends_site_key);
    try testing.expect(info(.hcaptcha).csp.style.len > 0 and info(.recaptcha).csp.style.len == 0 and info(.turnstile).csp.style.len == 0);
}

test "widgetHtml: the class, the escaped site key, the provider's script, nothing inline" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var h = Html.init(a.allocator());
    try widgetHtml(&h, .{ .provider = .turnstile, .site_key = "k\"><script>" });
    const out = h.finish();
    try testing.expect(std.mem.indexOf(u8, out, "<div class=\"cf-turnstile\" data-sitekey=\"k&quot;&gt;&lt;script&gt;\"></div>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<script src=\"https://challenges.cloudflare.com/turnstile/v0/api.js\" async defer></script>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<noscript><p>Please turn on JavaScript to solve the captcha.</p></noscript>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "style=") == null);
}

test "requestBody: encoded, remoteip when known, sitekey only for hCaptcha" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const t: Settings = .{ .provider = .turnstile, .site_key = "site", .secret_key = "se&cret", .verify_url = "https://x/" };
    try testing.expectEqualStrings("secret=se%26cret&response=a%20b%2Bc&remoteip=203.0.113.5", try requestBody(ar, t, "a b+c", "203.0.113.5"));
    try testing.expectEqualStrings("secret=se%26cret&response=tok", try requestBody(ar, t, "tok", ""));
    var hc = t;
    hc.provider = .hcaptcha;
    try testing.expectEqualStrings("secret=se%26cret&response=tok&remoteip=2001%3Adb8%3A%3A1&sitekey=site", try requestBody(ar, hc, "tok", "2001:db8::1"));
}

const Fake = struct {
    reply: Reply,
    calls: usize = 0,
    seen_url: []const u8 = "",
    seen_body: []const u8 = "",
    fn run(ctx: *anyopaque, arena: Allocator, url: []const u8, body: []const u8) Reply {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.seen_url = arena.dupe(u8, url) catch "";
        self.seen_body = arena.dupe(u8, body) catch "";
        return self.reply;
    }
    fn checker(self: *Fake) Checker {
        return .{
            .settings = .{ .provider = .recaptcha, .site_key = "site", .secret_key = "secret", .verify_url = "https://verify.example.com/x" },
            .verify = .{ .ctx = self, .run = run },
        };
    }
};

fn answer(body: []const u8) Reply {
    return .{ .http = .{ .status = 200, .body = body } };
}

test "verdictOf: only success true passes" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    try testing.expectEqual(Verdict.passed, verdictOf(ar, answer("{\"success\":true,\"hostname\":\"x\"}"), "203.0.113.5"));
    try testing.expectEqual(Verdict.passed, verdictOf(ar, answer(" {\"challenge_ts\":\"t\",\"success\": true}\n"), "203.0.113.5"));
    try testing.expectEqual(Verdict.rejected, verdictOf(ar, answer("{\"success\":false,\"error-codes\":[\"invalid-input-response\"]}"), "203.0.113.5"));
    try testing.expectEqual(Verdict.rejected, verdictOf(ar, answer("{\"success\":false}"), "203.0.113.5"));
    for ([_][]const u8{ "{}", "{\"success\":\"true\"}", "{\"success\":1}", "{\"success\":null}", "[true]", "true", "", "<html>", "{\"success\":tr", "{\"success\":true" }) |body| {
        try testing.expectEqual(Verdict.unavailable, verdictOf(ar, answer(body), "203.0.113.5"));
    }
    for ([_]u16{ 201, 204, 302, 400, 403, 429, 500, 503 }) |status| {
        try testing.expectEqual(Verdict.unavailable, verdictOf(ar, .{ .http = .{ .status = status, .body = "{\"success\":true}" } }, "203.0.113.5"));
    }
    try testing.expectEqual(Verdict.unavailable, verdictOf(ar, .{ .failed = "Timeout was reached" }, "203.0.113.5"));
}

test "errorCodes: three at most, only [a-z-], forged lines dropped" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, ar, "{\"error-codes\":[\"one\",\"two-x\",\"bad\\nline\",\"UPPER\",\"three\",\"four\"]}", .{});
    try testing.expectEqualStrings("one,two-x,three", errorCodes(ar, doc.object));
    const none = try std.json.parseFromSliceLeaky(std.json.Value, ar, "{\"error-codes\":\"x\"}", .{});
    try testing.expectEqualStrings("", errorCodes(ar, none.object));
}

test "check: no usable token is refused without asking; a good one is asked about with the request of the spec" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    var fake: Fake = .{ .reply = answer("{\"success\":true}") };
    const c = fake.checker();
    try testing.expectEqual(Verdict.rejected, c.check(ar, null, "203.0.113.5"));
    try testing.expectEqual(Verdict.rejected, c.check(ar, "", "203.0.113.5"));
    const big: [max_token_len + 1]u8 = @splat('a');
    try testing.expectEqual(Verdict.rejected, c.check(ar, &big, "203.0.113.5"));
    try testing.expectEqual(@as(usize, 0), fake.calls);
    try testing.expectEqual(Verdict.passed, c.check(ar, "tok", "203.0.113.5"));
    try testing.expectEqual(@as(usize, 1), fake.calls);
    try testing.expectEqualStrings("https://verify.example.com/x", fake.seen_url);
    try testing.expectEqualStrings("secret=secret&response=tok&remoteip=203.0.113.5", fake.seen_body);
    const longest: [max_token_len]u8 = @splat('a');
    try testing.expectEqual(Verdict.passed, c.check(ar, &longest, "203.0.113.5"));
    fake.reply = .{ .failed = "Timeout was reached" };
    try testing.expectEqual(Verdict.unavailable, c.check(ar, "tok", "203.0.113.5"));
    fake.reply = answer("{\"success\":false}");
    try testing.expectEqual(Verdict.rejected, c.check(ar, "tok", "203.0.113.5"));
}
```

- [ ] **手順 2: `src/all_tests.zig` に入れて、失敗を見る**

`src/all_tests.zig` の `_ = @import("clock.zig");` の前に、`    _ = @import("captcha.zig");` を足す。

実行: 上の「コマンド」の単体テスト
期待: **コンパイルエラー**(`Provider`、`Settings`、`parse`、`info` などが、宣言されていない)。

- [ ] **手順 3: 実装を入れる**

`src/captcha.zig` の `const log = std.log.scoped(.captcha);` の行と、`const testing = std.testing;` の行のあいだに、次を入れる。

```zig
pub const Provider = enum { recaptcha, turnstile, hcaptcha };

/// What the CSP of the two pages gets in addition (spec section 5.2). Each value is empty or starts with a space.
pub const Csp = struct { script: []const u8 = "", frame: []const u8 = "", connect: []const u8 = "", style: []const u8 = "" };

/// What differs between the providers (spec section 4). The rest of the code only reads this table.
pub const Info = struct {
    script: []const u8,
    div_class: []const u8,
    /// The form field the provider's script adds to the form: the token.
    field: []const u8,
    verify_url: []const u8,
    /// hCaptcha asks for `sitekey` in the verification, so that a token of one site key is not taken for another's.
    sends_site_key: bool,
    csp: Csp,
};

pub fn info(p: Provider) Info {
    return switch (p) {
        .recaptcha => .{
            .script = "https://www.google.com/recaptcha/api.js",
            .div_class = "g-recaptcha",
            .field = "g-recaptcha-response",
            .verify_url = "https://www.google.com/recaptcha/api/siteverify",
            .sends_site_key = false,
            .csp = .{
                .script = " https://www.google.com/recaptcha/ https://www.gstatic.com/recaptcha/",
                .frame = " https://www.google.com/recaptcha/ https://recaptcha.google.com/recaptcha/",
                .connect = " https://www.google.com/recaptcha/",
            },
        },
        .turnstile => .{
            .script = "https://challenges.cloudflare.com/turnstile/v0/api.js",
            .div_class = "cf-turnstile",
            .field = "cf-turnstile-response",
            .verify_url = "https://challenges.cloudflare.com/turnstile/v0/siteverify",
            .sends_site_key = false,
            .csp = .{ .script = " https://challenges.cloudflare.com", .frame = " https://challenges.cloudflare.com" },
        },
        .hcaptcha => .{
            .script = "https://js.hcaptcha.com/1/api.js",
            .div_class = "h-captcha",
            .field = "h-captcha-response",
            .verify_url = "https://api.hcaptcha.com/siteverify",
            .sends_site_key = true,
            .csp = .{
                .script = " https://hcaptcha.com https://*.hcaptcha.com",
                .frame = " https://hcaptcha.com https://*.hcaptcha.com",
                .connect = " https://hcaptcha.com https://*.hcaptcha.com",
                .style = " https://hcaptcha.com https://*.hcaptcha.com",
            },
        },
    };
}

/// The settings of a captcha that is on.
pub const Settings = struct {
    provider: Provider,
    /// The public key; it is on the page.
    site_key: []const u8,
    /// The secret key; it goes into the verification and nowhere else (not into a log, not onto a page).
    secret_key: []const u8,
    verify_url: []const u8,
};

/// The values of the variables, empty ones already taken for unset (config.zig's `setValue`).
pub const Raw = struct {
    provider: ?[]const u8 = null,
    site_key: ?[]const u8 = null,
    secret_key: ?[]const u8 = null,
    verify_url: ?[]const u8 = null,
    /// uPste's `RECAPTCHA_PUBLIC_KEY` and `RECAPTCHA_PRIVATE_KEY`.
    legacy_public: ?[]const u8 = null,
    legacy_private: ?[]const u8 = null,
};

pub const ParseError = error{ MissingSetting, InvalidSetting, OutOfMemory };

const max_key_len = 200;
const max_url_len = 500;

fn validKey(k: []const u8) bool {
    if (k.len == 0 or k.len > max_key_len) return false;
    for (k) |ch| if (ch < 0x21 or ch > 0x7e) return false;
    return true;
}

/// An `https://` URL, or an `http://` one (for the tests of this program: main.zig warns about it); no blanks or control characters.
fn validUrl(u: []const u8) bool {
    if (u.len > max_url_len) return false;
    const rest = if (std.mem.startsWith(u8, u, "https://")) u["https://".len..] else if (std.mem.startsWith(u8, u, "http://")) u["http://".len..] else return false;
    if (rest.len == 0) return false;
    for (u) |ch| if (ch < 0x21 or ch > 0x7e) return false;
    return true;
}

pub fn plainHttp(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "http://");
}

/// Spec section 3. Null: the captcha is off.
pub fn parse(arena: Allocator, raw: Raw) ParseError!?Settings {
    const provider: Provider, const site_raw: ?[]const u8, const secret_raw: ?[]const u8 = blk: {
        if (raw.provider) |v| {
            if (std.ascii.eqlIgnoreCase(v, "none")) return null;
            const p = std.meta.stringToEnum(Provider, std.ascii.allocLowerString(arena, v) catch return error.OutOfMemory) orelse return error.InvalidSetting;
            break :blk .{ p, raw.site_key, raw.secret_key };
        }
        // uPste's names count only when both are set, and only while CAPTCHA_PROVIDER says nothing.
        const pub_key = raw.legacy_public orelse return null;
        const priv_key = raw.legacy_private orelse return null;
        break :blk .{ .recaptcha, pub_key, priv_key };
    };
    const site = site_raw orelse return error.MissingSetting;
    const secret = secret_raw orelse return error.MissingSetting;
    if (!validKey(site) or !validKey(secret)) return error.InvalidSetting;
    const url = raw.verify_url orelse info(provider).verify_url;
    if (!validUrl(url)) return error.InvalidSetting;
    return .{
        .provider = provider,
        .site_key = try arena.dupe(u8, site),
        .secret_key = try arena.dupe(u8, secret),
        .verify_url = try arena.dupe(u8, url),
    };
}

/// What a page needs to draw the widget: the secret key is not part of it.
pub const Widget = struct { provider: Provider, site_key: []const u8 };

/// The widget and the provider's script (spec section 5.1): no inline script, no `style` attribute (the CSP forbids both).
/// Without JavaScript there is no widget, and so no token: the `noscript` says why.
pub fn widgetHtml(h: *Html, w: Widget) Allocator.Error!void {
    const i = info(w.provider);
    try h.raw("<div class=\"");
    try h.raw(i.div_class);
    try h.raw("\"");
    try h.attr("data-sitekey", w.site_key);
    try h.raw("></div>\n<script");
    try h.attr("src", i.script);
    try h.raw(" async defer></script>\n<noscript><p>Please turn on JavaScript to solve the captcha.</p></noscript>\n");
}

pub const Verdict = enum {
    /// The provider says the token is good.
    passed,
    /// No token, or the provider says it is not good: 422.
    rejected,
    /// The provider could not be asked, or its answer was not one: 503.
    unavailable,
};

/// What the call to the provider came back with.
pub const Reply = union(enum) {
    http: struct { status: u16, body: []const u8 },
    /// It did not come back: a short reason for the log (libcurl's own wording; never the request).
    failed: []const u8,
};

/// The call itself (a POST of `body` to `url`, form encoded), behind a pointer so that the tests need no network.
pub const Verify = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, arena: Allocator, url: []const u8, body: []const u8) Reply,
};

/// A token longer than this is not asked about (Turnstile's own limit is 2048).
pub const max_token_len = 4096;

fn appendEncoded(arena: Allocator, list: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_' or ch == '~') {
            try list.append(arena, ch);
        } else {
            var tmp: [3]u8 = undefined;
            try list.appendSlice(arena, std.fmt.bufPrint(&tmp, "%{X:0>2}", .{ch}) catch unreachable);
        }
    }
}

/// `secret`, `response`, `remoteip` (when there is a client address) and, for hCaptcha, `sitekey` (spec section 6.1).
pub fn requestBody(arena: Allocator, s: Settings, token: []const u8, client_ip: []const u8) Allocator.Error![]const u8 {
    var l: std.ArrayList(u8) = .empty;
    try l.appendSlice(arena, "secret=");
    try appendEncoded(arena, &l, s.secret_key);
    try l.appendSlice(arena, "&response=");
    try appendEncoded(arena, &l, token);
    if (client_ip.len > 0) {
        try l.appendSlice(arena, "&remoteip=");
        try appendEncoded(arena, &l, client_ip);
    }
    if (info(s.provider).sends_site_key) {
        try l.appendSlice(arena, "&sitekey=");
        try appendEncoded(arena, &l, s.site_key);
    }
    return l.items;
}

fn plainCode(code: []const u8) bool {
    if (code.len == 0 or code.len > 40) return false;
    for (code) |ch| if (!(std.ascii.isLower(ch) or ch == '-')) return false;
    return true;
}

/// Up to three of the provider's `error-codes`, for the log. Only `[a-z-]` and at most 40 characters of each
/// get through: what a provider (or whoever answers in its name) sends must not forge a line of the log.
fn errorCodes(arena: Allocator, obj: std.json.ObjectMap) []const u8 {
    const v = obj.get("error-codes") orelse return "";
    if (v != .array) return "";
    var l: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (v.array.items) |item| {
        if (n == 3) break;
        if (item != .string or !plainCode(item.string)) continue;
        if (n > 0) l.append(arena, ',') catch return "";
        l.appendSlice(arena, item.string) catch return "";
        n += 1;
    }
    return l.items;
}

/// Spec section 6.2: only `"success": true` passes. `client_ip` is for the log.
pub fn verdictOf(arena: Allocator, reply: Reply, client_ip: []const u8) Verdict {
    switch (reply) {
        .failed => |why| {
            log.warn("captcha: the provider could not be asked ({s}), for {f}", .{ why, std.zig.fmtString(client_ip) });
            return .unavailable;
        },
        .http => |h| {
            if (h.status != 200) {
                log.warn("captcha: the provider answered with status {d}, for {f}", .{ h.status, std.zig.fmtString(client_ip) });
                return .unavailable;
            }
            const doc = std.json.parseFromSliceLeaky(std.json.Value, arena, h.body, .{}) catch {
                log.warn("captcha: the answer of the provider is not JSON, for {f}", .{std.zig.fmtString(client_ip)});
                return .unavailable;
            };
            if (doc != .object) {
                log.warn("captcha: the answer of the provider is not an object, for {f}", .{std.zig.fmtString(client_ip)});
                return .unavailable;
            }
            const success = doc.object.get("success") orelse {
                log.warn("captcha: the answer of the provider has no success, for {f}", .{std.zig.fmtString(client_ip)});
                return .unavailable;
            };
            if (success != .bool) {
                log.warn("captcha: the success of the provider is not a boolean, for {f}", .{std.zig.fmtString(client_ip)});
                return .unavailable;
            }
            if (success.bool) return .passed;
            log.warn("captcha: a token was refused for {f}: {s}", .{ std.zig.fmtString(client_ip), errorCodes(arena, doc.object) });
            return .rejected;
        },
    }
}

/// The captcha that is on: its settings and the way to ask the provider.
pub const Checker = struct {
    settings: Settings,
    verify: Verify,

    pub fn widget(self: *const Checker) Widget {
        return .{ .provider = self.settings.provider, .site_key = self.settings.site_key };
    }

    /// `token`: what the form carried in the provider's field (null: nothing). A missing, empty or overlong token is
    /// refused without asking the provider.
    pub fn check(self: *const Checker, arena: Allocator, token: ?[]const u8, client_ip: []const u8) Verdict {
        const t = token orelse "";
        if (t.len == 0 or t.len > max_token_len) {
            log.warn("captcha: a post without a usable token from {f}", .{std.zig.fmtString(client_ip)});
            return .rejected;
        }
        const body = requestBody(arena, self.settings, t, client_ip) catch return .unavailable;
        const reply = self.verify.run(self.verify.ctx, arena, self.settings.verify_url, body);
        return verdictOf(arena, reply, client_ip);
    }
};
```

- [ ] **手順 4: テストが通ることを見る**

実行: 単体テスト(`--summary all`)
期待: すべて通る(446 本から、`captcha.zig` の 10 本が増えて、456 本。件数は、キャッシュされていないときだけ出る)。

- [ ] **手順 5: 整形を確かめて、コミットする**

```sh
zig fmt --check src build.zig build.zig.zon
git add src/captcha.zig src/all_tests.zig
git commit -m "feat: add the captcha module (providers, settings, verdict)" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### タスク 2: 設定(`config.zig`)

**ファイル:**
- 変える: `src/config.zig`

**インターフェース:**
- 使う: タスク 1 の `captcha.Raw`、`captcha.parse`、`captcha.Settings`。`config.zig` の `setValue`(空と `null` を未設定にする)。
- 渡す: `Config.captcha: ?captcha.Settings = null`。

- [ ] **手順 1: テストを書く**

`src/config.zig` の、`test "mail settings: off by default, ...` の**前**に、次を足す(`loadWith` は、すでにある)。

```zig
test "captcha settings: off by default, the three providers, uPste's key names, a mistake stops the start" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect((try loadWith(arena, "")).captcha == null);
    // empty and Laravel's spellings of nothing count as unset
    try std.testing.expect((try loadWith(arena, "CAPTCHA_PROVIDER=null\nCAPTCHA_SITE_KEY=\n")).captcha == null);
    try std.testing.expect((try loadWith(arena, "CAPTCHA_PROVIDER=none\nCAPTCHA_SITE_KEY=a\nCAPTCHA_SECRET_KEY=b\n")).captcha == null);

    const t = (try loadWith(arena, "CAPTCHA_PROVIDER=Turnstile\nCAPTCHA_SITE_KEY=site\nCAPTCHA_SECRET_KEY=secret\n")).captcha.?;
    try std.testing.expectEqual(captcha.Provider.turnstile, t.provider);
    try std.testing.expectEqualStrings("site", t.site_key);
    try std.testing.expectEqualStrings("secret", t.secret_key);
    try std.testing.expectEqualStrings("https://challenges.cloudflare.com/turnstile/v0/siteverify", t.verify_url);
    const u = (try loadWith(arena, "CAPTCHA_PROVIDER=hcaptcha\nCAPTCHA_SITE_KEY=a\nCAPTCHA_SECRET_KEY=b\nCAPTCHA_VERIFY_URL=http://127.0.0.1:11080/siteverify\n")).captcha.?;
    try std.testing.expectEqualStrings("http://127.0.0.1:11080/siteverify", u.verify_url);

    // uPste's names: both, and only while CAPTCHA_PROVIDER says nothing
    const old = (try loadWith(arena, "RECAPTCHA_PUBLIC_KEY=pub\nRECAPTCHA_PRIVATE_KEY=priv\n")).captcha.?;
    try std.testing.expectEqual(captcha.Provider.recaptcha, old.provider);
    try std.testing.expectEqualStrings("pub", old.site_key);
    try std.testing.expectEqualStrings("priv", old.secret_key);
    // "Set either to null to disable recaptcha" (uPste's .env.example)
    try std.testing.expect((try loadWith(arena, "RECAPTCHA_PUBLIC_KEY=pub\nRECAPTCHA_PRIVATE_KEY=null\n")).captcha == null);
    try std.testing.expect((try loadWith(arena, "RECAPTCHA_PUBLIC_KEY=pub\n")).captcha == null);

    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "CAPTCHA_PROVIDER=captcha\nCAPTCHA_SITE_KEY=a\nCAPTCHA_SECRET_KEY=b\n"));
    try std.testing.expectError(error.MissingSetting, loadWith(arena, "CAPTCHA_PROVIDER=hcaptcha\nCAPTCHA_SITE_KEY=a\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "CAPTCHA_PROVIDER=hcaptcha\nCAPTCHA_SITE_KEY=a\nCAPTCHA_SECRET_KEY=b\nCAPTCHA_VERIFY_URL=ftp://x\n"));
}
```

- [ ] **手順 2: 失敗を見る**

実行: 単体テスト
期待: コンパイルエラー(`captcha` が宣言されていない、`Config` に `captcha` がない)。

- [ ] **手順 3: 実装する**

`src/config.zig` で、4 か所を直す。

(a) 先頭の `const mail_settings = @import("mail/settings.zig");` の次の行に足す。

```zig
const captcha = @import("captcha.zig");
```

(b) `Config` の、`mail: ?mail_settings.Settings = null,` の次に足す。

```zig
    /// The captcha of the registration and of the reset request (3b spec, section 3); null: off.
    captcha: ?captcha.Settings = null,
```

(c) `load` の、`const irc_server = try parseOptionalText(arena, lookup.get("IRC_SERVER"), 255);` の次に足す。

```zig
    const captcha_settings = try captcha.parse(arena, .{
        .provider = setValue(lookup.get("CAPTCHA_PROVIDER")),
        .site_key = setValue(lookup.get("CAPTCHA_SITE_KEY")),
        .secret_key = setValue(lookup.get("CAPTCHA_SECRET_KEY")),
        .verify_url = setValue(lookup.get("CAPTCHA_VERIFY_URL")),
        .legacy_public = setValue(lookup.get("RECAPTCHA_PUBLIC_KEY")),
        .legacy_private = setValue(lookup.get("RECAPTCHA_PRIVATE_KEY")),
    });
```

(d) 戻り値の、`.mail = mail.settings,` の次に足す。

```zig
        .captcha = captcha_settings,
```

- [ ] **手順 4: 通ることを見る**

実行: 単体テスト
期待: すべて通る(457 本)。

- [ ] **手順 5: コミットする**

```sh
zig fmt --check src build.zig build.zig.zon
git add src/config.zig
git commit -m "feat: read the captcha settings from the environment" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### タスク 3: CSP、`Response.captcha`、`State.captcha`(`ui.zig`)

**ファイル:**
- 変える: `src/web/ui.zig`

**インターフェース:**
- 使う: タスク 1 の `captcha.Provider`、`captcha.Csp`、`captcha.info`、`captcha.Checker`。
- 渡す:
  - `pub fn cspFor(provider: ?captcha.Provider) []const u8`(`null` なら、いまの `csp` と同じバイト列)。`pub const csp` は、そのまま残る(中身は同じ文字列)。
  - `Response.captcha: ?captcha.Provider = null`(`headers()` が、これで CSP を決める)。
  - `State.captcha: ?*const captcha.Checker = null`(`main.zig` が、起動のときに 1 回設定する。単体テストは、`ui_fixture.zig` の `FakeCaptcha` を入れる)。

- [ ] **手順 1: テストを書く**

`src/web/ui.zig` の**末尾**に、次を足す。

```zig
test "cspFor: nothing extra is the old policy byte for byte; each provider adds only what the spec says" {
    try testing.expectEqualStrings(
        "default-src 'none'; style-src 'self'; script-src 'self'; img-src 'self' data:; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
        cspFor(null),
    );
    try testing.expectEqualStrings(csp, cspFor(null));
    try testing.expectEqualStrings(
        "default-src 'none'; style-src 'self'; script-src 'self' https://www.google.com/recaptcha/ https://www.gstatic.com/recaptcha/; img-src 'self' data:; connect-src 'self' https://www.google.com/recaptcha/; frame-src https://www.google.com/recaptcha/ https://recaptcha.google.com/recaptcha/; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
        cspFor(.recaptcha),
    );
    try testing.expectEqualStrings(
        "default-src 'none'; style-src 'self'; script-src 'self' https://challenges.cloudflare.com; img-src 'self' data:; connect-src 'self'; frame-src https://challenges.cloudflare.com; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
        cspFor(.turnstile),
    );
    try testing.expectEqualStrings(
        "default-src 'none'; style-src 'self' https://hcaptcha.com https://*.hcaptcha.com; script-src 'self' https://hcaptcha.com https://*.hcaptcha.com; img-src 'self' data:; connect-src 'self' https://hcaptcha.com https://*.hcaptcha.com; frame-src https://hcaptcha.com https://*.hcaptcha.com; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
        cspFor(.hcaptcha),
    );
    for ([_]captcha.Provider{ .recaptcha, .turnstile, .hcaptcha }) |p| {
        const c = cspFor(p);
        try testing.expect(has(c, "default-src 'none'") and has(c, "form-action 'self'") and has(c, "frame-ancestors 'none'"));
        try testing.expect(!has(c, "unsafe-inline") and !has(c, "unsafe-eval"));
    }
}

test "headers: a response with a captcha carries the policy of its provider, any other the usual one" {
    var buf: [Response.max_headers]http.Header = undefined;
    const plain: Response = .{};
    const with: Response = .{ .captcha = .hcaptcha };
    var seen: usize = 0;
    for (plain.headers(&buf)) |h| if (std.mem.eql(u8, h.name, "content-security-policy")) {
        try testing.expectEqualStrings(csp, h.value);
        seen += 1;
    };
    for (with.headers(&buf)) |h| if (std.mem.eql(u8, h.name, "content-security-policy")) {
        try testing.expectEqualStrings(cspFor(.hcaptcha), h.value);
        seen += 1;
    };
    try testing.expectEqual(@as(usize, 2), seen);
}

test "the captcha is off in a new state" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try testing.expect(fx.state.captcha == null);
}
```

- [ ] **手順 2: 失敗を見る**

実行: 単体テスト
期待: コンパイルエラー(`cspFor`、`captcha`、`Response.captcha`、`State.captcha` がない)。

- [ ] **手順 3: 実装する**

`src/web/ui.zig` で、5 か所を直す。

(a) 先頭の import。`const assets = @import("assets.zig");` の次に足す。

```zig
const captcha = @import("../captcha.zig");
```

(b) `pub const csp = "...";` の 2 行(上の `/// Spec section 10.` のコメントを含む)を、次に置き換える。

```zig
/// Spec section 10. `img-src data:` is for the icons Pico CSS draws with data: URIs.
/// The two pages that carry a captcha get the hosts of its provider as well (3b spec, section 5.2): `cspFor`.
fn buildCsp(comptime x: captcha.Csp) []const u8 {
    return "default-src 'none'; style-src 'self'" ++ x.style ++ "; script-src 'self'" ++ x.script ++
        "; img-src 'self' data:; connect-src 'self'" ++ x.connect ++
        (if (x.frame.len > 0) "; frame-src" ++ x.frame else "") ++
        "; form-action 'self'; base-uri 'none'; frame-ancestors 'none'";
}

pub const csp = buildCsp(.{});

/// The policy of a page that carries the widget of `provider`; of every other page (null): `csp`.
pub fn cspFor(provider: ?captcha.Provider) []const u8 {
    const p = provider orelse return csp;
    return switch (p) {
        inline else => |q| comptime buildCsp(captcha.info(q).csp),
    };
}
```

(c) `Response` に、`retry_after: ?[]const u8 = null,` の次に足す。

```zig
    /// The page carries the widget of this provider: its CSP lets the provider in (3b spec, section 5.2).
    captcha: ?captcha.Provider = null,
```

(d) `Response.headers` の `.{ .name = "content-security-policy", .value = csp },` を、次に置き換える。

```zig
            .{ .name = "content-security-policy", .value = cspFor(self.captcha) },
```

(e) `State` の、`thumbs: ?*thumbnails.Service = null,` の次に足す。

```zig
    /// The captcha of the registration and of the reset request (3b spec); null when it is off. main.zig sets it.
    captcha: ?*const captcha.Checker = null,
```

- [ ] **手順 4: 通ることを見る**

実行: 単体テスト
期待: すべて通る(既存の CSP のテストも、そのまま通る。460 本)。

- [ ] **手順 5: コミットする**

```sh
zig fmt --check src build.zig build.zig.zon
git add src/web/ui.zig
git commit -m "feat: widen the CSP of the captcha pages only" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### タスク 4: 登録にキャプチャを入れる

**ファイル:**
- 変える: `src/web/ui_fixture.zig`(テストの道具)、`src/web/register_pages.zig`、`src/web/register_ui.zig`、`src/web/ui.zig`(`Ui` の 2 つの関数)

**インターフェース:**
- 使う: タスク 1 の `captcha.Checker`、`captcha.info`、`captcha.widgetHtml`、`captcha.max_token_len`。タスク 3 の `Response.captcha`、`State.captcha`、`cspFor`。
- 渡す(タスク 5 も使う):
  - `ui.Ui.captchaWidget(self) ?captcha.Widget`、`ui.Ui.captchaProvider(self) ?captcha.Provider`
  - `ui_fixture.FakeCaptcha`(`install(self, fx)`、`reply`、`provider`、`calls`、`last_body`)、`ui_fixture.cspOf(r: ui.Response) []const u8`
  - `register_pages.FormView.captcha: ?captcha.Widget = null`

- [ ] **手順 1: テストの道具を足す(`ui_fixture.zig`)**

`src/web/ui_fixture.zig` の import に、`const Config = @import("../config.zig").Config;` の前へ足す。

```zig
const captcha = @import("../captcha.zig");
```

ファイルの**末尾**に足す。

```zig
/// The policy a response carries.
pub fn cspOf(r: ui.Response) []const u8 {
    var buf: [ui.Response.max_headers]http.Header = undefined;
    for (r.headers(&buf)) |h| if (std.mem.eql(u8, h.name, "content-security-policy")) return h.value;
    unreachable;
}

/// A captcha whose provider is a function of the test: `reply` is what the call "came back with".
/// `install` puts it in the state; the value must stay where it is from then on (the checker points into it).
pub const FakeCaptcha = struct {
    reply: captcha.Reply = .{ .http = .{ .status = 200, .body = "{\"success\":true}" } },
    provider: captcha.Provider = .recaptcha,
    /// How many times the provider was asked, and the body of the last question.
    calls: usize = 0,
    last_body: []const u8 = "",
    checker: captcha.Checker = undefined,

    pub fn install(self: *FakeCaptcha, fx: *Fx) void {
        self.checker = .{
            .settings = .{ .provider = self.provider, .site_key = "SITEKEY", .secret_key = "SECRETKEY", .verify_url = "https://verify.example.com/siteverify" },
            .verify = .{ .ctx = self, .run = run },
        };
        fx.state.captcha = &self.checker;
    }

    fn run(ctx: *anyopaque, arena: Allocator, url: []const u8, body: []const u8) captcha.Reply {
        _ = url;
        const self: *FakeCaptcha = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last_body = arena.dupe(u8, body) catch "";
        return self.reply;
    }
};
```

- [ ] **手順 2: テストを書く(`register_ui.zig`)**

(a) `Fields` に、`token` を足す。`    honey: []const u8 = "",\n};` を、次に置き換える。

```zig
    honey: []const u8 = "",
    /// What the provider's script put in the form (null: nothing).
    token: ?[]const u8 = null,
};
```

(b) `sendWith` の `body` を、トークンが付けられるようにする。`    const body = try std.fmt.allocPrint(\n        fx.arena(),\n        "csrf={s}&my_time={s}&name={s}&email={s}&password={s}&password_confirmation={s}&my_name={s}",\n        .{ form.csrf, my_time, f.name, f.email, f.pw, f.confirmation, f.honey },\n    );` を、次に置き換える。

```zig
    const plain = try std.fmt.allocPrint(
        fx.arena(),
        "csrf={s}&my_time={s}&name={s}&email={s}&password={s}&password_confirmation={s}&my_name={s}",
        .{ form.csrf, my_time, f.name, f.email, f.pw, f.confirmation, f.honey },
    );
    const body = if (f.token) |t|
        try std.fmt.allocPrint(fx.arena(), "{s}&{s}={s}", .{ plain, captcha.info(fx.state.captcha.?.settings.provider).field, t })
    else
        plain;
```

(c) import に足す。`const account_ui = @import("account_ui.zig");` の次へ。

```zig
const captcha = @import("../captcha.zig");
```

(d) ファイルの `test "the first account is an admin ...` の**前**に、次のテストを足す。

```zig
const good_reply: captcha.Reply = .{ .http = .{ .status = 200, .body = "{\"success\":true}" } };
const refused_reply: captcha.Reply = .{ .http = .{ .status = 200, .body = "{\"success\":false,\"error-codes\":[\"invalid-input-response\"]}" } };
const msg_captcha_text = "A valid captcha is required.";
const msg_unavailable_text = "The captcha could not be checked. Please try again in a moment.";

test "captcha on: the form has the widget and the provider's script, and its CSP lets the provider in; the login page keeps the usual one" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .provider = .turnstile };
    fc.install(&fx);

    const r = try fx.get("/z/register", null, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(has(r.body, "<div class=\"cf-turnstile\" data-sitekey=\"SITEKEY\"></div>"));
    try testing.expect(has(r.body, "<script src=\"https://challenges.cloudflare.com/turnstile/v0/api.js\" async defer></script>"));
    try testing.expect(has(r.body, "<noscript><p>Please turn on JavaScript to solve the captcha.</p></noscript>"));
    try testing.expect(!has(r.body, "style=") and !has(r.body, "SECRETKEY"));
    // inside the form, before the button
    try testing.expect(std.mem.indexOf(u8, r.body, "cf-turnstile").? < std.mem.indexOf(u8, r.body, "<button type=\"submit\">Register</button>").?);
    try testing.expectEqualStrings(ui.cspFor(.turnstile), fixture.cspOf(r));
    // the other pages are as they were
    const login = try fx.get("/z/login", null, t0);
    try testing.expectEqualStrings(ui.csp, fixture.cspOf(login));
    try testing.expect(!has(login.body, "data-sitekey"));
}

test "captcha on: no token, an empty one or a refused one: 422 with the fixed text, nothing made, the form is back with its widget and its time" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .provider = .hcaptcha, .reply = refused_reply };
    fc.install(&fx);
    const form = try openForm(&fx, t0);
    const cases = [_]?[]const u8{ null, "", "bad" };
    for (cases, 0..) |token, n| {
        const ip = try std.fmt.allocPrint(fx.arena(), "198.51.100.{d}", .{n + 1});
        const r = try send(&fx, form, .{ .token = token }, ip, waited);
        try testing.expectEqual(http.Status.unprocessable_entity, r.status);
        try testing.expect(has(r.body, msg_captcha_text));
        try testing.expect(has(r.body, "data-sitekey=\"SITEKEY\"") and has(r.body, "class=\"h-captcha\""));
        try testing.expect(has(r.body, form.my_time));
        try testing.expect(has(r.body, "value=\"alice\""));
        try testing.expect(!has(r.body, "invalid-input-response") and !has(r.body, "SECRETKEY"));
        try testing.expectEqualStrings(ui.cspFor(.hcaptcha), fixture.cspOf(r));
        try testing.expect(r.set_cookie == null);
    }
    // the provider was asked about the one token that was there
    try testing.expectEqual(@as(usize, 1), fc.calls);
    try testing.expectEqual(@as(usize, 1), fx.db.logins.items.len);
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "captcha on: a provider that cannot be asked is a 503 and nothing is made; the same form goes through once it can" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .reply = .{ .failed = "Timeout was reached" } };
    fc.install(&fx);
    const form = try openForm(&fx, t0);
    const down = try send(&fx, form, .{ .token = "good" }, "198.51.100.1", waited);
    try testing.expectEqual(http.Status.service_unavailable, down.status);
    try testing.expect(has(down.body, msg_unavailable_text));
    try testing.expect(has(down.body, form.my_time) and has(down.body, "data-sitekey=\"SITEKEY\""));
    try testing.expect(!has(down.body, "Timeout") and !has(down.body, "SECRETKEY"));
    fc.reply = .{ .http = .{ .status = 500, .body = "oops" } };
    try testing.expectEqual(http.Status.service_unavailable, (try send(&fx, form, .{ .token = "good" }, "198.51.100.2", waited)).status);
    try testing.expectEqual(@as(usize, 1), fx.db.logins.items.len);
    try testing.expectEqual(@as(usize, 0), try box.sent());
    // it can now: the form that was refused is the one that goes through
    fc.reply = good_reply;
    const up = try send(&fx, form, .{ .token = "good" }, "198.51.100.3", waited);
    try testing.expectEqual(http.Status.see_other, up.status);
    try testing.expectEqualStrings("/z/login?msg=registered_confirm", up.location.?);
    try testing.expectEqual(@as(usize, 2), fx.db.logins.items.len);
}

test "captcha on: a good token goes through; the provider is asked once, with the secret, the token and the address" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{};
    fc.install(&fx);
    const form = try openForm(&fx, t0);
    const r = try send(&fx, form, .{ .token = "GOODTOKEN" }, "203.0.113.5", waited);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("/z/login?msg=registered_confirm", r.location.?);
    try testing.expectEqual(@as(usize, 1), fc.calls);
    try testing.expectEqualStrings("secret=SECRETKEY&response=GOODTOKEN&remoteip=203.0.113.5", fc.last_body);
    try testing.expectEqual(@as(usize, 2), fx.db.logins.items.len);
    // the longest token the checker takes fits a form the server reads (forms.max_body)
    try testing.expect(captcha.max_token_len + 1024 < forms.max_body);
    const long: [captcha.max_token_len]u8 = @splat('a');
    const again_form = try openForm(&fx, t0);
    const long_post = try send(&fx, again_form, .{ .name = "bob", .email = "bob%40example.com", .token = &long }, "203.0.113.6", waited);
    try testing.expectEqual(http.Status.see_other, long_post.status);
}

test "captcha on: the traps and the checks of the form come first, and a taken name is not told before the captcha" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{};
    fc.install(&fx);
    const form = try openForm(&fx, t0);
    // the honeypot, a form that is too new, a forged time, a mistake in the form: the provider is not asked
    _ = try sendWith(&fx, form, form.my_time, .{ .honey = "bot", .token = "good" }, "198.51.100.1", waited);
    _ = try sendWith(&fx, form, form.my_time, .{ .token = "good" }, "198.51.100.2", t0 + 2_000);
    _ = try sendWith(&fx, form, "forged", .{ .token = "good" }, "198.51.100.3", waited);
    const mistake = try send(&fx, form, .{ .name = "a+b", .token = "good" }, "198.51.100.4", waited);
    try testing.expect(has(mistake.body, "The name may only contain letters and numbers."));
    try testing.expectEqual(@as(usize, 0), fc.calls);
    // a source over its limit: not asked either
    for (0..5) |_| _ = try sendWith(&fx, form, form.my_time, .{ .honey = "bot", .token = "good" }, "198.51.100.50", waited);
    const limited = try send(&fx, form, .{ .token = "good" }, "198.51.100.50", waited);
    try testing.expectEqual(http.Status.too_many_requests, limited.status);
    try testing.expectEqual(@as(usize, 0), fc.calls);
    // a name that is taken, with a refused token: what is said is the captcha
    fc.reply = refused_reply;
    const refused = try send(&fx, form, .{ .name = "me", .token = "bad" }, "198.51.100.5", waited);
    try testing.expectEqual(http.Status.unprocessable_entity, refused.status);
    try testing.expect(has(refused.body, msg_captcha_text) and !has(refused.body, "already been taken"));
    try testing.expectEqual(@as(usize, 1), fc.calls);
    // with a good token, the name is told
    fc.reply = good_reply;
    const taken = try send(&fx, form, .{ .name = "me", .token = "good" }, "198.51.100.6", waited);
    try testing.expect(has(taken.body, "The name has already been taken."));
    try testing.expectEqual(@as(usize, 2), fc.calls);
    try testing.expectEqual(@as(usize, 1), fx.db.logins.items.len);
}

test "captcha on, mail off: the page is still not there" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var fc: fixture.FakeCaptcha = .{};
    fc.install(&fx);
    try testing.expectEqual(http.Status.not_found, (try fx.get("/z/register", null, t0)).status);
    try testing.expectEqual(http.Status.not_found, (try fx.post("/z/register", "name=a", null, t0)).status);
}

test "captcha off: no widget, the usual policy" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const r = try fx.get("/z/register", null, t0);
    try testing.expect(!has(r.body, "data-sitekey") and !has(r.body, "noscript"));
    try testing.expectEqualStrings(ui.csp, fixture.cspOf(r));
    const form = try openForm(&fx, t0);
    const posted = try send(&fx, form, .{}, "203.0.113.5", waited);
    try testing.expectEqual(http.Status.see_other, posted.status);
}
```

- [ ] **手順 3: 失敗を見る**

実行: 単体テスト
期待: コンパイルエラー(`captchaWidget`、`FormView.captcha` などがない)か、`captcha on` のテストが失敗。

- [ ] **手順 4: 実装する**

(a) `src/web/ui.zig` の `Ui` に、`pub fn ctx(self: Self) pages.Ctx {` の**前**へ足す(インデントは、`ctx` と同じ)。

```zig
        /// The widget of the captcha for a page that carries it; null while the captcha is off (3b spec, section 5.1).
        pub fn captchaWidget(self: Self) ?captcha.Widget {
            const checker = self.state.captcha orelse return null;
            return checker.widget();
        }

        /// What the policy of such a page is made from (3b spec, section 5.2).
        pub fn captchaProvider(self: Self) ?captcha.Provider {
            const checker = self.state.captcha orelse return null;
            return checker.settings.provider;
        }
```

(2 つの関数の後ろと、`ctx` の前は、空行 1 つ。`zig fmt` が直す。)

(b) `src/web/register_pages.zig`:
- `const pages = @import("pages.zig");` の次に足す: `const captcha = @import("../captcha.zig");`
- `FormView` の `    message: ?pages.Message = null,\n};` を、次に置き換える。

```zig
    message: ?pages.Message = null,
    /// The captcha's widget, when it is on (3b spec, section 5.1).
    captcha: ?captcha.Widget = null,
};
```
- `form` の、次の 2 行(honeypot の入力と、ボタン)のあいだに、ウィジェットを入れる。

```zig
    try h.raw("<input type=\"text\" name=\"my_name\" tabindex=\"-1\" autocomplete=\"off\"></label></div>\n");
    if (v.captcha) |w| try captcha.widgetHtml(&h, w);
    try h.raw("<button type=\"submit\">Register</button>\n</form>\n<p><a");
```

(c) `src/web/register_ui.zig`:
- `const account_ui = @import("account_ui.zig");` の次に足す: `const captcha = @import("../captcha.zig");`
- `const msg_email_taken = "The email has already been taken.";` の次に足す。

```zig
const msg_captcha = "A valid captcha is required.";
const msg_captcha_unavailable = "The captcha could not be checked. Please try again in a moment.";
```
- `formPage` の戻り値を、次に置き換える。

```zig
    return .{
        .body = try pages.form(arena, self.ctx(), .{ .csrf = &v.token, .my_time = try newTime(self, arena, now_ms), .captcha = self.captchaWidget() }),
        .set_cookie = v.set_cookie,
        .set_login_cookie = v.set_login_cookie,
        .captcha = self.captchaProvider(),
    };
```
- `again` の、`            .message = .{ .is_error = true, .text = text },\n        }),\n    };` を、次に置き換える。

```zig
            .message = .{ .is_error = true, .text = text },
            .captcha = self.captchaWidget(),
        }),
        .captcha = self.captchaProvider(),
    };
```
- `submit` の、`    // Registration tells that a name or an address is taken: it cannot do otherwise, and the limit` の**前**に足す。

```zig
    // The captcha comes after what a mistake in the form would cost (a token is used up by one question), and before
    // anything that tells whether a name or an address is taken, and before bcrypt (3b spec, section 7.1).
    if (self.state.captcha) |checker| {
        const token = try forms.field(arena, req.body, captcha.info(checker.settings.provider).field);
        switch (checker.check(arena, token, req.client_ip)) {
            .passed => {},
            .rejected => return again(self, arena, &v.token, now_ms, .unprocessable_entity, name, email, kept, msg_captcha),
            .unavailable => return again(self, arena, &v.token, now_ms, .service_unavailable, name, email, kept, msg_captcha_unavailable),
        }
    }
```

- [ ] **手順 5: 通ることを見る**

実行: 単体テスト
期待: すべて通る(既存の登録のテストも、そのまま。467 本)。

- [ ] **手順 6: コミットする**

```sh
zig fmt --check src build.zig build.zig.zon
git add src/web/ui_fixture.zig src/web/register_pages.zig src/web/register_ui.zig src/web/ui.zig
git commit -m "feat: check the captcha when registering" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### タスク 5: パスワードリセットの依頼にキャプチャを入れる

**ファイル:**
- 変える: `src/web/password_pages.zig`、`src/web/password_ui.zig`

**インターフェース:**
- 使う: タスク 4 の `ui.Ui.captchaWidget`、`captchaProvider`、`ui_fixture.FakeCaptcha`、`ui_fixture.cspOf`。タスク 1 の `captcha.Checker`、`captcha.info`。
- 渡す: `password_pages.RequestView.captcha: ?captcha.Widget = null`。

- [ ] **手順 1: テストを書く(`password_ui.zig`)**

(a) import に足す。`const clock = @import("../clock.zig");` の前へ: `const captcha = @import("../captcha.zig");`

(b) テストの `fn ask(...)` の**次**に足す。

```zig
/// `ask` with what the provider's script put in the form (null: nothing).
fn askWith(fx: *Fx, email: []const u8, token: ?[]const u8, ip: []const u8, now_ms: i64) !ui.Response {
    const path = try std.fmt.allocPrint(fx.arena(), "{s}/password/email", .{fx.cfg.ui_base_path});
    const page = try fx.loginPage(path, now_ms);
    const plain = try std.fmt.allocPrint(fx.arena(), "csrf={s}&email={s}", .{ page.token, email });
    const body = if (token) |t|
        try std.fmt.allocPrint(fx.arena(), "{s}&{s}={s}", .{ plain, captcha.info(fx.state.captcha.?.settings.provider).field, t })
    else
        plain;
    return fx.call(.{ .method = .POST, .path = path, .host = fixture.host, .cookie = page.cookie, .body = body, .client_ip = ip }, now_ms);
}
```

(c) ファイルの `test` の並びの**末尾**に足す(`FakeCaptcha` の使い方は、タスク 4 と同じ)。

```zig
const good_reply: captcha.Reply = .{ .http = .{ .status = 200, .body = "{\"success\":true}" } };
const refused_reply: captcha.Reply = .{ .http = .{ .status = 200, .body = "{\"success\":false,\"error-codes\":[\"invalid-input-response\"]}" } };

test "captcha on: the request page has the widget and the policy of its provider; the login page keeps the usual one" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .provider = .recaptcha };
    fc.install(&fx);
    const r = try fx.get("/z/password/email", null, t0);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(has(r.body, "<div class=\"g-recaptcha\" data-sitekey=\"SITEKEY\"></div>"));
    try testing.expect(has(r.body, "<script src=\"https://www.google.com/recaptcha/api.js\" async defer></script>"));
    try testing.expect(std.mem.indexOf(u8, r.body, "g-recaptcha").? < std.mem.indexOf(u8, r.body, "Send Reset Link").?);
    try testing.expect(!has(r.body, "style=") and !has(r.body, "SECRETKEY"));
    try testing.expectEqualStrings(ui.cspFor(.recaptcha), fixture.cspOf(r));
    try testing.expectEqualStrings(ui.csp, fixture.cspOf(try fx.get("/z/login", null, t0)));
}

test "captcha on: no token, an empty one or a refused one: 422, no mail; the page is back with the widget and the address" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .reply = refused_reply };
    fc.install(&fx);
    const cases = [_]?[]const u8{ null, "", "bad" };
    for (cases, 0..) |token, n| {
        const ip = try std.fmt.allocPrint(fx.arena(), "198.51.100.{d}", .{n + 1});
        const r = try askWith(&fx, "me%40example.com", token, ip, t0);
        try testing.expectEqual(http.Status.unprocessable_entity, r.status);
        try testing.expect(has(r.body, "A valid captcha is required."));
        try testing.expect(has(r.body, "data-sitekey=\"SITEKEY\"") and has(r.body, "value=\"me@example.com\""));
        try testing.expect(!has(r.body, "invalid-input-response") and !has(r.body, "SECRETKEY"));
        try testing.expectEqualStrings(ui.cspFor(.recaptcha), fixture.cspOf(r));
    }
    try testing.expectEqual(@as(usize, 1), fc.calls);
    try testing.expectEqual(@as(usize, 0), try box.sent());
}

test "captcha on: a provider that cannot be asked is a 503 and no mail goes; once it can, the request goes through" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .reply = .{ .failed = "Timeout was reached" } };
    fc.install(&fx);
    const down = try askWith(&fx, "me%40example.com", "good", "198.51.100.1", t0);
    try testing.expectEqual(http.Status.service_unavailable, down.status);
    try testing.expect(has(down.body, "The captcha could not be checked. Please try again in a moment."));
    try testing.expect(!has(down.body, "Timeout") and !has(down.body, "SECRETKEY"));
    try testing.expectEqual(@as(usize, 0), try box.sent());
    fc.reply = good_reply;
    const up = try askWith(&fx, "me%40example.com", "good", "198.51.100.2", t0);
    try testing.expectEqual(http.Status.see_other, up.status);
    try testing.expectEqualStrings("/z/login?msg=reset_sent", up.location.?);
    try testing.expectEqual(@as(usize, 1), try box.sent());
    try testing.expectEqualStrings("me@example.com", box.mail(0).to);
}

test "captcha on: an unknown address gets the same answer, after the same question; a bad address or a source over its limit is not asked about" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{};
    fc.install(&fx);
    const unknown = try askWith(&fx, "nobody%40example.com", "good", "198.51.100.1", t0);
    try testing.expectEqual(http.Status.see_other, unknown.status);
    try testing.expectEqualStrings("/z/login?msg=reset_sent", unknown.location.?);
    try testing.expectEqual(@as(usize, 1), fc.calls);
    try testing.expectEqual(@as(usize, 0), try box.sent());
    // not an address: the form is refused before the provider is asked
    const bad = try askWith(&fx, "alice", "good", "198.51.100.2", t0);
    try testing.expectEqual(http.Status.unprocessable_entity, bad.status);
    try testing.expect(has(bad.body, "The email must be a valid email address."));
    try testing.expectEqual(@as(usize, 1), fc.calls);
    // a source over its limit is turned away first
    for (0..5) |_| _ = try askWith(&fx, "alice", "good", "198.51.100.50", t0);
    const limited = try askWith(&fx, "me%40example.com", "good", "198.51.100.50", t0);
    try testing.expectEqual(http.Status.too_many_requests, limited.status);
    try testing.expectEqual(@as(usize, 1), fc.calls);
}

test "captcha on, mail off: the page is still not there; captcha off: no widget, the usual policy" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var fc: fixture.FakeCaptcha = .{};
    fc.install(&fx);
    try testing.expectEqual(http.Status.not_found, (try fx.get("/z/password/email", null, t0)).status);
    fx.state.captcha = null;
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const r = try fx.get("/z/password/email", null, t0);
    try testing.expect(!has(r.body, "data-sitekey"));
    try testing.expectEqualStrings(ui.csp, fixture.cspOf(r));
    try testing.expectEqual(http.Status.see_other, (try ask(&fx, "me%40example.com", "198.51.100.1", t0)).status);
}
```

- [ ] **手順 2: 失敗を見る**

実行: 単体テスト
期待: コンパイルエラー(`RequestView.captcha` がない)か、`captcha on` のテストが失敗。

- [ ] **手順 3: 実装する**

(a) `src/web/password_pages.zig`:
- `const pages = @import("pages.zig");` の次に足す: `const captcha = @import("../captcha.zig");`
- `RequestView` の `    message: ?pages.Message = null,\n};\n\npub const SetView` を、次に置き換える(`RequestView` の `message` の次に足す)。

```zig
    message: ?pages.Message = null,
    /// The captcha's widget, when it is on (3b spec, section 5.1).
    captcha: ?captcha.Widget = null,
};

pub const SetView
```
- `request` の、`    try h.raw("></label>\n<button type=\"submit\">Send Reset Link</button>\n</form>\n<p><a");` を、次に置き換える。

```zig
    try h.raw("></label>\n");
    if (v.captcha) |w| try captcha.widgetHtml(&h, w);
    try h.raw("<button type=\"submit\">Send Reset Link</button>\n</form>\n<p><a");
```

(b) `src/web/password_ui.zig`:
- `const clock = @import("../clock.zig");` の前に足す: `const captcha = @import("../captcha.zig");`
- メッセージを足す。`const msg_email_invalid = "The email must be a valid email address.";` の次へ。

```zig
const msg_captcha = "A valid captcha is required.";
const msg_captcha_unavailable = "The captcha could not be checked. Please try again in a moment.";
```
- `requestForm` の戻り値を、次に置き換える。

```zig
    return .{
        .body = try pages.request(arena, self.ctx(), .{ .csrf = &v.token, .captcha = self.captchaWidget() }),
        .set_cookie = v.set_cookie,
        .set_login_cookie = v.set_login_cookie,
        .captcha = self.captchaProvider(),
    };
```
- `requestSubmit` の本体(`const email = ...` から `try sendLink(...)` の前まで)を、次に置き換える。

```zig
    const email = (try forms.field(arena, req.body, "email")) orelse "";
    const source = throttle.sourceKey(req.client_ip);
    if (self.state.reset_requests.tryAcquire(self.io, now_ms, source)) |seconds| {
        logLimited(req.client_ip);
        var r = try requestAgain(self, arena, &v.token, email, .too_many_requests, try tooManyText(arena, seconds));
        r.retry_after = try std.fmt.allocPrint(arena, "{d}", .{seconds});
        return r;
    }
    if (!message.validAddress(email))
        return requestAgain(self, arena, &v.token, email, .unprocessable_entity, if (email.len == 0) msg_email_required else msg_email_invalid);
    // After the form's own checks (a token is used up by one question), before anything is looked up or mailed (3b spec, section 7.2).
    if (self.state.captcha) |checker| {
        const token = try forms.field(arena, req.body, captcha.info(checker.settings.provider).field);
        switch (checker.check(arena, token, req.client_ip)) {
            .passed => {},
            .rejected => return requestAgain(self, arena, &v.token, email, .unprocessable_entity, msg_captcha),
            .unavailable => return requestAgain(self, arena, &v.token, email, .service_unavailable, msg_captcha_unavailable),
        }
    }
```
- `requestSubmit` の**前**に、新しい関数を足す。

```zig
/// The request page again, with `text` as the reason (and the widget, if the captcha is on).
fn requestAgain(self: anytype, arena: Allocator, token: []const u8, email: []const u8, status: http.Status, text: []const u8) !ui.Response {
    return .{
        .status = status,
        .body = try pages.request(arena, self.ctx(), .{
            .csrf = token,
            .email = email,
            .message = .{ .is_error = true, .text = text },
            .captcha = self.captchaWidget(),
        }),
        .captcha = self.captchaProvider(),
    };
}
```

(`requestSubmit` の前と後ろは、空行 1 つ。)

- [ ] **手順 4: 通ることを見る**

実行: 単体テスト
期待: すべて通る(既存のリセットのテストも、そのまま。429 の `Retry-After` と、422 の文言は、同じ。472 本)。

- [ ] **手順 5: コミットする**

```sh
zig fmt --check src build.zig build.zig.zon
git add src/web/password_pages.zig src/web/password_ui.zig
git commit -m "feat: check the captcha when asking for a password reset" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### タスク 6: libcurl での呼び出し(`verify_curl.zig`)と、偽の提供元での結合テスト

**ファイル:**
- 作る: `src/captcha/verify_curl.zig`、`src/captcha_tests.zig`、`scripts/fake-siteverify.py`、`scripts/test-captcha.sh`
- 変える: `build.zig`(`test-captcha` のステップ)、`.github/workflows/ci.yml`

**インターフェース:**
- 使う: タスク 1 の `captcha.Verify`、`captcha.Reply`、`captcha.Checker`、`captcha.requestBody`、`captcha.plainHttp`。`src/mail/smtp_curl.zig` の `globalInit` / `globalCleanup`(変えない)。
- 渡す: `verify_curl.Http`(`verifier(self: *Http) captcha.Verify`)、`verify_curl.post(arena, url, body) captcha.Reply`、`verify_curl.max_reply`。偽の提供元(`127.0.0.1:<ポート>`。トークンで答えを決める)。

- [ ] **手順 1: 偽の提供元とスクリプトを作る**

`scripts/fake-siteverify.py`(作業用に作って、`curl` で動きを確かめてある):

```python
#!/usr/bin/env python3
"""A stand-in for the siteverify endpoint of a captcha provider. For tests only: it listens on
127.0.0.1 and answers by the `response` (the token) of the POST.

    fake-siteverify.py PORT

  good       {"success": true}
  bad        {"success": false, "error-codes": ["invalid-input-response"]}
  echo       a refusal that carries the raw request body, to see what was sent
  slow       the good answer after 8 seconds (longer than the client waits)
  huge       a good answer of 100 KB
  redirect   302 to this very address
  html       200 with a page that is not JSON
  error500   500
  other      as bad

A `secret` other than `test-secret` is refused with invalid-input-secret.
"""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

SECRET = "test-secret"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body, content_type="application/json", headers=()):
        data = body.encode() if isinstance(body, str) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode("ascii", "replace")
        form = {k: v[0] for k, v in parse_qs(raw, keep_blank_values=True).items()}
        token = form.get("response", "")
        if form.get("secret") != SECRET:
            return self.reply(200, {"success": False, "error-codes": ["invalid-input-secret"]})
        if token == "good":
            return self.reply(200, {"success": True, "hostname": "files.example.com"})
        if token == "echo":
            return self.reply(200, {"success": False, "error-codes": ["echo"], "raw": raw})
        if token == "slow":
            time.sleep(8)
            return self.reply(200, {"success": True})
        if token == "huge":
            return self.reply(200, {"success": True, "pad": "A" * 100000})
        if token == "redirect":
            return self.reply(302, "", headers=[("Location", self.path)])
        if token == "html":
            return self.reply(200, "<html>not json</html>", "text/html")
        if token == "error500":
            return self.reply(500, "oops", "text/plain")
        return self.reply(200, {"success": False, "error-codes": ["invalid-input-response"]})


ThreadingHTTPServer.daemon_threads = True
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
```

`scripts/test-captcha.sh`:

```sh
#!/bin/sh
# The fake captcha provider (scripts/fake-siteverify.py) for the tests of the call to a provider.
#   scripts/test-captcha.sh start     - listen on 127.0.0.1:11080
#   scripts/test-captcha.sh stop      - stop it
#   scripts/test-captcha.sh running   - exit 0 when it is up
set -eu
HERE="$(cd "$(dirname "$0")/.." && pwd)"
DIR="$HERE/.zig-cache/test-captcha"
PIDFILE="$DIR/pid"
PORT=11080

up() { curl -s -m 1 -o /dev/null -d 'secret=x&response=x' "http://127.0.0.1:$PORT/siteverify"; }

case "${1:-}" in
  start)
    if up; then echo "the fake captcha provider is already up"; exit 0; fi
    mkdir -p "$DIR"
    python3 -I "$HERE/scripts/fake-siteverify.py" "$PORT" >"$DIR/log" 2>&1 &
    echo $! > "$PIDFILE"
    i=0
    until up; do
      i=$((i + 1)); [ "$i" -gt 50 ] && { echo "the fake captcha provider did not start" >&2; exit 1; }
      sleep 0.1
    done
    ;;
  stop)
    # Only the process this script started.
    [ -f "$PIDFILE" ] && kill "$(cat "$PIDFILE")" 2>/dev/null || true
    rm -rf "$DIR"
    ;;
  running) up ;;
  *) echo "usage: $0 start|stop|running" >&2; exit 2 ;;
esac
```

`chmod +x scripts/test-captcha.sh`(`fake-siteverify.py` は、`python3` に渡すので、実行の権限は要らない)。

- [ ] **手順 2: 結合テストと、ビルドのステップを書く**

`src/captcha_tests.zig`(作業用に、偽の提供元に対して通してある):

```zig
//! Integration tests of the call to a captcha provider, against scripts/fake-siteverify.py:
//!   scripts/test-captcha.sh start
//!   zig build test-captcha
//!   scripts/test-captcha.sh stop
//! The fake answers by the token; its table is at the top of the script.
const std = @import("std");
const Allocator = std.mem.Allocator;
const captcha = @import("captcha.zig");
const smtp_curl = @import("mail/smtp_curl.zig");
const verify_curl = @import("captcha/verify_curl.zig");

const testing = std.testing;

const base = "http://127.0.0.1:11080/siteverify";
const secret = "test-secret";

fn settings(secret_key: []const u8, url: []const u8) captcha.Settings {
    return .{ .provider = .hcaptcha, .site_key = "site", .secret_key = secret_key, .verify_url = url };
}

/// What `Checker.check` says about `token`, asked of the fake at `url`.
fn verdict(arena: Allocator, secret_key: []const u8, url: []const u8, token: []const u8) captcha.Verdict {
    var http: verify_curl.Http = .{};
    const checker: captcha.Checker = .{ .settings = settings(secret_key, url), .verify = http.verifier() };
    return checker.check(arena, token, "203.0.113.9");
}

test "a good token passes, a refused one is rejected, and so is a good one with the wrong secret" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(captcha.Verdict.passed, verdict(arena, secret, base, "good"));
    try testing.expectEqual(captcha.Verdict.rejected, verdict(arena, secret, base, "bad"));
    try testing.expectEqual(captcha.Verdict.rejected, verdict(arena, "wrong", base, "good"));
}

test "the request carries the secret, the token, the address and, for hCaptcha, the site key" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try captcha.requestBody(arena, settings(secret, base), "echo", "203.0.113.9");
    const reply = verify_curl.post(arena, base, body);
    try testing.expectEqual(@as(u16, 200), reply.http.status);
    try testing.expect(std.mem.indexOf(u8, reply.http.body, "secret=test-secret&response=echo&remoteip=203.0.113.9&sitekey=site") != null);
}

test "an answer that is not JSON, and a 500, are no answer" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, base, "html"));
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, base, "error500"));
}

test "a redirect is not followed" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reply = verify_curl.post(arena, base, "secret=test-secret&response=redirect");
    try testing.expectEqual(@as(u16, 302), reply.http.status);
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, base, "redirect"));
}

test "an answer of more than 16 KiB is a failure" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reply = verify_curl.post(arena, base, "secret=test-secret&response=huge");
    try testing.expectEqualStrings("the answer is too long", reply.failed);
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, base, "huge"));
}

test "nobody listening, and TLS spoken to a server that has none, are failures" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, "http://127.0.0.1:1/siteverify", "good"));
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, "https://127.0.0.1:11080/siteverify", "good"));
}

test "a provider that takes more than five seconds is given up on" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, base, "slow"));
}
```

`build.zig` の `const worker_tests = b.addTest(.{` の**前**に足す。

```zig
    const captcha_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/captcha_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    linkCurl(b, captcha_tests.root_module, curl, target, optimize);
    const run_captcha_tests = b.addRunArtifact(captcha_tests);
    // The fake provider is outside the build graph: without this the run is cached and never repeated.
    run_captcha_tests.has_side_effects = true;
    b.step("test-captcha", "Run the captcha provider call tests (needs scripts/test-captcha.sh start)").dependOn(&run_captcha_tests.step);
```

- [ ] **手順 3: 失敗を見る**

```sh
scripts/test-captcha.sh start
zig build test-captcha --summary all --cache-dir $C
```

期待: **コンパイルエラー**(`captcha/verify_curl.zig` がない)。

- [ ] **手順 4: `verify_curl.zig` を作る**

`src/captcha/verify_curl.zig`(作業用に、libcurl に対してコンパイルして、通してある):

```zig
//! The call to the provider (3b spec, section 6.1): libcurl's easy API, one handle per call, on the
//! thread that handles the request. Certificate and host name are always verified, redirects are never
//! followed, and the answer is read up to `max_reply` bytes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("curl");
const captcha = @import("../captcha.zig");

/// A longer answer is a failure: the real ones are a few hundred bytes.
pub const max_reply = 16 * 1024;

const Sink = struct {
    arena: Allocator,
    list: std.ArrayList(u8) = .empty,
    over: bool = false,
};

fn writeCallback(ptr: [*c]u8, size: usize, nmemb: usize, userp: ?*anyopaque) callconv(.c) usize {
    const sink: *Sink = @ptrCast(@alignCast(userp.?));
    const n = size * nmemb;
    if (sink.list.items.len + n > max_reply) {
        sink.over = true;
        return 0;
    }
    sink.list.appendSlice(sink.arena, ptr[0..n]) catch return 0;
    return n;
}

/// `captcha.Verify` over libcurl. `smtp_curl.globalInit` must have run once before (main.zig does it).
pub const Http = struct {
    pub fn verifier(self: *Http) captcha.Verify {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: *anyopaque, arena: Allocator, url: []const u8, body: []const u8) captcha.Reply {
        _ = ctx;
        return post(arena, url, body);
    }
};

/// A form-encoded POST of `body` to `url`.
pub fn post(arena: Allocator, url: []const u8, body: []const u8) captcha.Reply {
    const url_z = arena.dupeSentinel(u8, url, 0) catch return .{ .failed = "out of memory" };
    const body_z = arena.dupeSentinel(u8, body, 0) catch return .{ .failed = "out of memory" };
    const h = c.curl_easy_init() orelse return .{ .failed = "curl_easy_init failed" };
    defer c.curl_easy_cleanup(h);
    var sink: Sink = .{ .arena = arena };
    // Nothing but https; plain http only for the URL the tests (and nobody else) set.
    const protocols: [*:0]const u8 = if (captcha.plainHttp(url)) "https,http" else "https";
    var rc = setup(h, url_z.ptr, body_z.ptr, body.len, protocols, &sink);
    if (rc == c.CURLE_OK) rc = c.curl_easy_perform(h);
    if (rc != c.CURLE_OK) {
        if (sink.over) return .{ .failed = "the answer is too long" };
        return .{ .failed = std.mem.span(c.curl_easy_strerror(rc)) };
    }
    var status: c_long = 0;
    if (c.curl_easy_getinfo(h, c.CURLINFO_RESPONSE_CODE, &status) != c.CURLE_OK) return .{ .failed = "no status" };
    return .{ .http = .{ .status = std.math.cast(u16, status) orelse 0, .body = sink.list.items } };
}

/// Every option, in one place; the first one libcurl refuses is the result.
fn setup(h: *c.CURL, url: [*:0]const u8, body: [*:0]const u8, body_len: usize, protocols: [*:0]const u8, sink: *Sink) c.CURLcode {
    const long = struct {
        fn of(v: anytype) c_long {
            return @as(c_long, @intCast(v));
        }
    }.of;
    inline for (.{
        .{ c.CURLOPT_URL, url },
        .{ c.CURLOPT_PROTOCOLS_STR, protocols },
        // An empty proxy string also switches off the proxy variables of the environment (all_proxy and the like).
        .{ c.CURLOPT_PROXY, @as([*:0]const u8, "") },
        .{ c.CURLOPT_POST, long(1) },
        .{ c.CURLOPT_POSTFIELDS, body },
        .{ c.CURLOPT_POSTFIELDSIZE, long(body_len) },
        .{ c.CURLOPT_WRITEFUNCTION, &writeCallback },
        .{ c.CURLOPT_WRITEDATA, @as(?*anyopaque, sink) },
        .{ c.CURLOPT_FOLLOWLOCATION, long(0) },
        .{ c.CURLOPT_CONNECTTIMEOUT, long(3) },
        .{ c.CURLOPT_TIMEOUT, long(5) },
        .{ c.CURLOPT_NOSIGNAL, long(1) },
        .{ c.CURLOPT_USERAGENT, @as([*:0]const u8, "zup") },
        // Always on: there is no setting that turns them off.
        .{ c.CURLOPT_SSL_VERIFYPEER, long(1) },
        .{ c.CURLOPT_SSL_VERIFYHOST, long(2) },
    }) |o| {
        const rc = c.curl_easy_setopt(h, o[0], o[1]);
        if (rc != c.CURLE_OK) return rc;
    }
    return c.CURLE_OK;
}
```

- [ ] **手順 5: 通ることを見る**

```sh
zig build test-captcha --summary all --cache-dir $C
```

期待: `captcha_tests.zig` の 7 本(と、同じモジュールにある、`captcha.zig` と `html.zig` の単体テストで、あわせて 21 本)が通る。時間切れのテストは、5 秒かかる。

- [ ] **手順 6: CI に足す**

`.github/workflows/ci.yml` の `integration` ジョブで、次の 2 か所を直す。

(a) `        run: scripts/test-mail.sh verify` の次に足す。

```yaml
      - name: Captcha provider call tests (against a fake provider)
        run: |
          scripts/test-captcha.sh start
          mise exec -- zig build test-captcha --summary all -Dcurl-include=/usr/include/x86_64-linux-gnu
```

(b) 最後の `Remove the test MySQL and the test mail servers` の `run` に、`          scripts/test-mail.sh stop` の次の行として足す。

```yaml
          scripts/test-captcha.sh stop
```

そして、ステップの名前を `Remove the test MySQL, the test mail servers and the fake captcha provider` に直す。

- [ ] **手順 7: 止めて、コミットする**

```sh
scripts/test-captcha.sh stop
zig fmt --check src build.zig build.zig.zon
git add src/captcha/verify_curl.zig src/captcha_tests.zig scripts/fake-siteverify.py scripts/test-captcha.sh build.zig .github/workflows/ci.yml
git commit -m "feat: call the captcha provider through libcurl and test it against a fake" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### タスク 7: 起動への組み込み、e2e、文書

**ファイル:**
- 変える: `src/main.zig`、`scripts/e2e.sh`、`scripts/docker-smoke.sh`(書くだけ。走らせるのはタスク 8)、`docs/ops.md`、`docs/docker.md`、`deploy/docker/zup.env.example`、`README.md`

**インターフェース:**
- 使う: タスク 2 の `cfg.captcha`、タスク 3 の `State.captcha`、タスク 1 の `captcha.Checker`、タスク 6 の `verify_curl.Http`。`smtp_curl.globalInit`。

- [ ] **手順 1: e2e を先に書く(赤を見るため)**

`scripts/e2e.sh` で、3 か所を直す。

(a) `EXTRA_PID=""` の次の行に足す: `CAPTCHA_PID=""`。そして `cleanup()` の行を、次に置き換える。

```sh
cleanup() { [ -n "$PID" ] && kill "$PID" 2>/dev/null; [ -n "$EXTRA_PID" ] && kill "$EXTRA_PID" 2>/dev/null; [ -n "$CAPTCHA_PID" ] && kill "$CAPTCHA_PID" 2>/dev/null; rm -rf "$WORK"; }
```

(b) メールのブロックのなかの、`  # One of the two settings alone stops the start.` の行の**前**に、次を足す(`GPAGE` は、直前の登録のブロックの、キャプチャなしのページ)。

```sh
  # ---- captcha (3b spec, section 10), against the fake provider ----------------------------------------------
  if command -v python3 >/dev/null 2>&1; then
    check "captcha: off by default, the registration page has no widget" "0" "$(printf '%s' "$GPAGE" | grep -c 'data-sitekey')"
    python3 -I "$HERE/fake-siteverify.py" 18091 >/dev/null 2>&1 &
    CAPTCHA_PID=$!
    i=0
    until curl -s -m 1 -o /dev/null -d 'secret=x&response=x' http://127.0.0.1:18091/siteverify; do
      i=$((i + 1)); [ "$i" -gt 50 ] && break; sleep 0.1
    done
    "$HERE/test-mail.sh" reset
    start_extra 18090 UI_BASE_PATH=/c APP_URL=https://app.example.com MAIL_HOST=127.0.0.1 MAIL_PORT=11025 MAIL_ENCRYPTION=null MAIL_FROM=noreply@example.com OWNER_EMAIL=owner@example.com REQUIRE_USER_APPROVAL=true REQUIRE_EMAIL_VERIFICATION=true CAPTCHA_PROVIDER=turnstile CAPTCHA_SITE_KEY=e2e-site CAPTCHA_SECRET_KEY=test-secret CAPTCHA_VERIFY_URL=http://127.0.0.1:18091/siteverify
    K="http://127.0.0.1:18090/c"
    KV="$WORK/cap-visitor"
    KPAGE=$(curl -s -m 5 -c "$KV" -D "$WORK/cap-head" -H "$H" "$K/register")
    KTK=$(printf '%s' "$KPAGE" | token_of)
    KTIME=$(printf '%s' "$KPAGE" | sed -n 's/.*name="my_time" value="\([^"]*\)".*/\1/p' | head -1)
    check_contains "captcha: the log says it is on" "captcha: on (turnstile)" "$(cat "$WORK/server-18090.log")"
    check_contains "captcha: and warns about the plain http URL" "CAPTCHA_VERIFY_URL is plain http" "$(cat "$WORK/server-18090.log")"
    check_contains "captcha: the registration page has the widget" 'class="cf-turnstile" data-sitekey="e2e-site"' "$KPAGE"
    check_contains "captcha: and the script of the provider" 'src="https://challenges.cloudflare.com/turnstile/v0/api.js"' "$KPAGE"
    check_contains "captcha: and the policy of the page lets the provider in" "frame-src https://challenges.cloudflare.com" "$(tr -d '\r' < "$WORK/cap-head")"
    check "captcha: the login page keeps the usual policy" "0" "$(curl -s -m 5 -D - -o /dev/null -H "$H" "$K/login" | grep -ci 'challenges.cloudflare.com')"
    sleep 6
    cap_reg() { # name email token ('-': none)
      if [ "$3" = "-" ]; then KT=""; else KT="--data-urlencode cf-turnstile-response=$3"; fi
      # shellcheck disable=SC2086
      curl -s -m 20 -b "$KV" -o "$WORK/cap-body" -w '%{http_code} %{redirect_url}' -H "$H" \
        --data-urlencode "csrf=$KTK" --data-urlencode "my_time=$KTIME" --data-urlencode "name=$1" --data-urlencode "email=$2" \
        --data-urlencode 'password=battery staple' --data-urlencode 'password_confirmation=battery staple' --data-urlencode 'my_name=' $KT \
        "$K/register" | sed 's|http://[^/]*||'
    }
    check "captcha: a post without a token is refused" "422 " "$(cap_reg capnew capnew@example.com -)"
    check_contains "captcha: with the fixed text" "A valid captcha is required." "$(cat "$WORK/cap-body")"
    check "captcha: a refused token is refused" "422 " "$(cap_reg capnew capnew@example.com bad)"
    check "captcha: a provider that fails is a 503" "503 " "$(cap_reg capnew capnew@example.com error500)"
    check_contains "captcha: and the page says so" "The captcha could not be checked" "$(cat "$WORK/cap-body")"
    check "captcha: nothing was made" "0" "$(sql "SELECT COUNT(*) FROM users WHERE name = 'capnew'" | tail -1)"
    check "captcha: a good token goes through" "303 /c/login?msg=registered_confirm" "$(cap_reg capnew capnew@example.com good)"
    check "captcha: and the account waits, as without a captcha" "0 0" "$(sql "SELECT CONCAT(confirmed, ' ', enabled) FROM users WHERE name = 'capnew'" | tail -1)"
    sql "DELETE FROM users WHERE name = 'capnew'" >/dev/null
    KRV="$WORK/cap-reset"
    KRPAGE=$(curl -s -m 5 -c "$KRV" -H "$H" "$K/password/email")
    KRTK=$(printf '%s' "$KRPAGE" | token_of)
    check_contains "captcha: the reset request page has the widget" 'class="cf-turnstile" data-sitekey="e2e-site"' "$KRPAGE"
    cap_reset() { # email token ('-': none)
      if [ "$2" = "-" ]; then KT=""; else KT="--data-urlencode cf-turnstile-response=$2"; fi
      # shellcheck disable=SC2086
      curl -s -m 20 -b "$KRV" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" --data-urlencode "csrf=$KRTK" --data-urlencode "email=$1" $KT "$K/password/email" | sed 's|http://[^/]*||'
    }
    check "captcha: a reset request without a token is refused" "422 " "$(cap_reset mailer@example.com -)"
    check "captcha: and with a refused token" "422 " "$(cap_reset mailer@example.com bad)"
    check "captcha: a good token goes through" "303 /c/login?msg=reset_sent" "$(cap_reset mailer@example.com good)"
    stop_extra
    kill "$CAPTCHA_PID" 2>/dev/null; CAPTCHA_PID=""
    "$HERE/test-mail.sh" reset
    check "captcha: a provider without keys stops the start" "1" "$(env DB_CONNECTION=mysql DB_DATABASE=upste DB_USERNAME=zup STORAGE_PATH="$ST" CAPTCHA_PROVIDER=turnstile "$BIN" 2>&1 | grep -c 'invalid configuration: MissingSetting')"
    check "captcha: an unknown provider stops the start" "1" "$(env DB_CONNECTION=mysql DB_DATABASE=upste DB_USERNAME=zup STORAGE_PATH="$ST" CAPTCHA_PROVIDER=nope CAPTCHA_SITE_KEY=a CAPTCHA_SECRET_KEY=b "$BIN" 2>&1 | grep -c 'invalid configuration: InvalidSetting')"
  else
    echo "skip - captcha: python3 is not installed"
  fi
```

注: 登録の 5 回の制限(接続元ごとに 1 分)に、このブロックは 5 回までしか使わない(トークンなし、`bad`、`error500`、`good` の 4 回)。増やすときは、制限(429)に当たらないか数える。

- [ ] **手順 2: 赤を見る(`main.zig` を直す前)**

```sh
zig build --release=safe --cache-dir $C -Dmariadb-include=$M/include -Dmariadb-libdir=$M/lib
scripts/test-db.sh start
scripts/test-mail.sh start
source $S/env.sh && scripts/e2e.sh 2>&1 | tail -40
```

期待: `captcha:` の確認の多くが **FAIL**(ウィジェットが出ない。ログに `captcha: on` がない)。それ以外は、通る。

- [ ] **手順 3: `main.zig` に組み込む**

(a) import に足す。`const config = @import("config.zig");` の次へ。

```zig
const captcha = @import("captcha.zig");
```

`const smtp_curl = @import("mail/smtp_curl.zig");` の次へ。

```zig
const verify_curl = @import("captcha/verify_curl.zig");
```

(b) libcurl の初期化を、メールだけの条件から外す。次の 3 行を、

```zig
    if (cfg.mail != null) {
        try smtp_curl.globalInit();
        curl_ready = true;
        smtp = .{ .gpa = init.gpa, .io = io, .settings = &cfg.mail.?, .site_name = cfg.site_name };
```

次に置き換える。

```zig
    // libcurl is shared by the mail and by the captcha (3b spec, section 6.1).
    if (cfg.mail != null or cfg.captcha != null) {
        try smtp_curl.globalInit();
        curl_ready = true;
    }
    if (cfg.mail != null) {
        smtp = .{ .gpa = init.gpa, .io = io, .settings = &cfg.mail.?, .site_name = cfg.site_name };
```

(c) メールのブロックの終わり(`        ui_state.mail = &mail_queue;\n    }`)の次、`    // The image worker (3a spec, sections 5.1 and 5.4)` の**前**に足す。

```zig
    // The captcha of the registration and of the reset request (3b spec, section 6).
    var captcha_http: verify_curl.Http = .{};
    var captcha_checker: captcha.Checker = undefined;
    if (cfg.captcha) |s| {
        captcha_checker = .{ .settings = s, .verify = captcha_http.verifier() };
        ui_state.captcha = &captcha_checker;
        log.info("captcha: on ({s})", .{@tagName(s.provider)});
        if (captcha.plainHttp(s.verify_url)) log.warn("captcha: CAPTCHA_VERIFY_URL is plain http: for tests only", .{});
        if (cfg.mail == null) log.warn("captcha: the registration and the reset request pages exist only while mail is on (APP_URL and MAIL_HOST): there is nothing for the captcha to protect", .{});
    }
```

- [ ] **手順 4: 緑を見る**

```sh
zig build --release=safe --cache-dir $C -Dmariadb-include=$M/include -Dmariadb-libdir=$M/lib
source $S/env.sh && scripts/e2e.sh 2>&1 | tail -15
```

期待: 失敗 0(`captcha:` の確認が 21 本増えて、298 本)。サーバーのログに `panic` がない(スクリプトの最後の確認)。

あわせて、単体テストと、`zig build dev-build`(`zup-dev` は、libcurl をリンクしない。`main.zig` は入らない)が通ることを確かめる。

- [ ] **手順 5: 文書を直す**

(a) `docs/ops.md`:
- 「設定」の節の、メールの箇条(`- メール(第2段階の 2d)の設定。` から、`{APP_URL}{UI_BASE_PATH}/...` の行まで)の**後**、`- zup は**作業ディレクトリの `.env`** も読む` の行の**前**に、次の箇条を足す。

```
- キャプチャ(第 3 段階の 3b)の設定。`CAPTCHA_PROVIDER`(`none`(既定)、`recaptcha`(Google reCAPTCHA v2 のチェックボックス)、`turnstile`(Cloudflare Turnstile)、`hcaptcha`。大文字小文字は区別しない。それ以外は `InvalidSetting` で起動しない)、
  `CAPTCHA_SITE_KEY`(画面に出す公開キー)、`CAPTCHA_SECRET_KEY`(検証に使う秘密キー。ログにも画面にも出さない)。`none` 以外でどちらかがなければ、`MissingSetting` で起動しない。
  `CAPTCHA_VERIFY_URL`(任意。検証の URL の差し替え。テスト用の偽の提供元と、Turnstile の中国向けのエンドポイントのため。`https://` が普通。`http://` は起動時に警告する)。
  旧 uPste の `RECAPTCHA_PUBLIC_KEY` と `RECAPTCHA_PRIVATE_KEY` は、**`CAPTCHA_PROVIDER` が未設定で、両方が設定されているときだけ**、reCAPTCHA v2 のキーとして読む(旧 PHP と `.env` を共有する間、書き換えずに済む。片方が `null` なら無効。旧と同じ)。
  キャプチャが出るのは、登録(`/register`)と、パスワードリセットの依頼(`/password/email`)の 2 つのフォームだけ。この 2 つのページは、メールが有効なときだけあるので、**メールなしでキャプチャだけを設定しても、守る対象がない**(起動時に警告する)。ログインには付けない。
  検証は libcurl で、`https` だけ(証明書とホスト名は常に検証。リダイレクトは追わない。`all_proxy` などのプロキシの環境変数は使わない)。接続 3 秒、全体 5 秒、応答は 16 KiB まで。
```
- 「Web UI」の節の、`画面の応答には、`Content-Security-Policy: ...`` の行(`画面は外部のスクリプトや CDN を使わない。` で終わる)の、最後の文を、次に置き換える。

```
画面は外部のスクリプトや CDN を使わない。**例外は、キャプチャを有効にしたときの、登録とリセットの依頼の 2 つのページだけ**(エラーの出し直しを含む)。そのページの CSP にだけ、設定した提供元のホストを足す(`script-src`、`frame-src`、`connect-src`。hCaptcha は `style-src` も。`'unsafe-inline'` は足さない)。ほかのページは変わらない。
```
- 「登録、メール確認、承認と却下」の節の、最後の箇条(`確認リンクの URL にコードが入る。` の行)の**後**に、新しい節を足す。

```
### キャプチャ(`/register` と `/password/email`。3b)

- 設定は上の「設定」。有効にすると、**訪問者のブラウザが、提供元に接続する**(スクリプトと iframe。reCAPTCHA は Google、Turnstile は Cloudflare、hCaptcha は hCaptcha)。**zup のサーバーも、投稿のたびに、訪問者のアドレス(`remoteip`)を提供元に送って、検証する。** プライバシーの方針と、訪問者への説明に反映する。
- 順序: 登録は、回数制限、honeypot、最短時間、形式の検査、**キャプチャ**、名前とメールの重複、bcrypt。リセットの依頼は、回数制限、メールの形式、**キャプチャ**、リンクのメール。キャプチャを通らない投稿は、名前やメールの存在を教えず、bcrypt も動かさない。形式の誤りで断る投稿は、提供元に問い合わせない(トークンは 1 回しか使えない。有効期間は、reCAPTCHA が 2 分、Turnstile が 300 秒、hCaptcha が 120 秒)。
- 失敗: トークンがない、空、4096 バイトを超える、または提供元が「通さない」と言った: 422 `A valid captcha is required.`(旧と同じ文言)。提供元に届かない、5 秒で終わらない、HTTP が 200 でない、JSON でない: **503 `The captcha could not be checked. Please try again in a moment.` で、通さない**(ボットが検証を邪魔できても、キャプチャが外れないように)。どちらも、入力のしなおしは、新しいウィジェットで。
- **提供元が止まると、登録とリセットの依頼ができなくなる**(既存のユーザーのログインとアップロードには、影響しない)。すぐに外すには、`CAPTCHA_PROVIDER=none` にして、再起動する。
- ログ(`warn`): `captcha: a token was refused for <接続元>: <error-codes>`、`captcha: the provider could not be asked (<理由>), for <接続元>`、`captcha: the provider answered with status <N>, ...`、`captcha: a post without a usable token from <接続元>`。`error-codes` に `invalid-input-secret` や `missing-input-secret` が出たら、運用の設定の誤り(秘密鍵)。**秘密鍵、トークン、提供元の応答の本文は、ログに書かない。**
- 提供元のスクリプトに SRI(`integrity`)は付けない(提供元が更新し続けるため)。代わりに、CSP で、この 2 つのページにだけ、提供元のホストだけを許す。スクリプトが乗っ取られると、この 2 つのページが影響を受ける(ログイン後の画面は、CSP が許さないので、受けない)。
- JavaScript が無効なとき: ウィジェットが出ず、`<noscript>` が理由を伝える。投稿は 422 になる。
```

(b) `docs/docker.md` の「設定の要点」の表の、`| `DB_HOST` | ...` の行の次に足す。

```
| `CAPTCHA_PROVIDER`、`CAPTCHA_SITE_KEY`、`CAPTCHA_SECRET_KEY` | 使うときだけ | 登録とリセットの依頼にキャプチャを付ける(`docs/ops.md` の「キャプチャ」)。コンテナから、提供元へ HTTPS(443)で出られること。イメージは変えない(libcurl は、メールで入っている) |
```
(「検証済みと未検証」の表は、タスク 8 で直す。)

(c) `deploy/docker/zup.env.example` の `#MAIL_CA_FILE=` の次の行に足す。

```
# Captcha on the registration and the password reset request (stage 3b). recaptcha (Google reCAPTCHA v2 checkbox),
# turnstile (Cloudflare Turnstile) or hcaptcha; none (the default) is off. Both pages exist only while mail is on.
# With it on, a visitor's browser talks to the provider, and zup sends the visitor's address to it for every check.
# uPste's RECAPTCHA_PUBLIC_KEY and RECAPTCHA_PRIVATE_KEY, both set, mean recaptcha while CAPTCHA_PROVIDER is unset.
#CAPTCHA_PROVIDER=none
#CAPTCHA_SITE_KEY=
#CAPTCHA_SECRET_KEY=
```

(d) `README.md` の表の、`| 3b | reCAPTCHA | 未実装 |` を、次に置き換える。

```
| 3b | キャプチャ(reCAPTCHA v2、Cloudflare Turnstile、hCaptcha から選ぶ。登録とパスワードリセットの依頼。`CAPTCHA_PROVIDER` など) | 実装済み |
```

- [ ] **手順 6: `docker-smoke.sh` に確認を足す(走らせるのは、タスク 8)**

`scripts/docker-smoke.sh` の、`t0=$(date +%s)\ndocker stop "$APP" >/dev/null` の**前**に足す。

```sh
# The captcha (3b): the image starts with one, and its pages carry the widget and the policy. Nothing is sent to a provider.
run_app -e APP_URL=https://app.example.com -e MAIL_HOST=smtp.invalid -e MAIL_FROM=noreply@example.com -e CAPTCHA_PROVIDER=turnstile -e CAPTCHA_SITE_KEY=1x00000000000000000000AA -e CAPTCHA_SECRET_KEY=1x0000000000000000000000000000000AA || exit 1
check_contains "captcha: the image starts with a captcha, and says so" "captcha: on (turnstile)" "$(docker logs "$APP" 2>&1)"
CAPPAGE=$(curl -s -m 5 -D "$WORK/cap.head" -H "$H" "$U/register")
check_contains "captcha: the registration page has the widget" 'class="cf-turnstile" data-sitekey="1x00000000000000000000AA"' "$CAPPAGE"
check_contains "captcha: and its policy lets the provider in" "frame-src https://challenges.cloudflare.com" "$(tr -d '\r' < "$WORK/cap.head")"

```

- [ ] **手順 7: 確かめて、コミットする**

```sh
zig build test --summary all --cache-dir $C -Dmariadb-include=$M/include -Dmariadb-libdir=$M/lib
zig fmt --check src build.zig build.zig.zon
sh -n scripts/e2e.sh && sh -n scripts/docker-smoke.sh
git add src/main.zig scripts/e2e.sh scripts/docker-smoke.sh docs/ops.md docs/docker.md deploy/docker/zup.env.example README.md
git commit -m "feat: turn the captcha on at start-up and document it" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

### タスク 8: 実機の確認(提供元への通信と、イメージのビルドがある。**先に、ユーザーの許可を取る**)

**ファイル:**
- 変える(確認の結果しだい): `src/captcha.zig`(`info` の `csp`)と、そのテスト、`docs/ops.md`、`docs/docker.md`、仕様書の第 11 節

**インターフェース:**
- 使う: ここまでのすべて。

このタスクは、**外への通信と、ダウンロードを伴う**。実行する前に、ユーザーに、次の 2 つを、別々に聞く(許可は、1 回ごと)。

1. **ブラウザの確認**: ブラウザが、Google、Cloudflare、hCaptcha のスクリプトを読み、zup のサーバーが、各提供元の**公式のテスト用キー**(公開されている、常に通るキー)で、検証の API を呼ぶ。送られるのは、テスト用の秘密鍵、ブラウザが作ったトークン、この機械の公開 IP。
2. **`docker-smoke.sh` の実行**: イメージのビルドで、Zig と Debian のパッケージをダウンロードする(いまのキャッシュで足りるかもしれない)。

- [ ] **手順 1: 許可を取る(2 つ)。許可がなければ、この手順で止めて、残りを報告する**

- [ ] **手順 2: ブラウザの確認(許可があれば)**

3 つの提供元で、同じ手順を行う。公式のテスト用キー(出典: 各提供元のドキュメント):

| 提供元 | サイトキー | 秘密キー |
|---|---|---|
| `recaptcha` | `6LeIxAcTAAAAAJcZVRqyHh71UMIEGNQ_MXjiZKhI` | `6LeIxAcTAAAAAGG-vFI1TnRWxMZNFuojJ4WifJWe` |
| `turnstile` | `1x00000000000000000000AA` | `1x0000000000000000000000000000000AA` |
| `hcaptcha` | `10000000-ffff-ffff-ffff-000000000001` | `0x0000000000000000000000000000000000000000` |

各提供元で:
1. 本番のビルド(`--release=safe`)を、テスト DB(`scripts/test-db.sh start`)と、メールの設定(`APP_URL`、`MAIL_HOST`、`MAIL_FROM`。送信先は、`scripts/test-mail.sh start` の Mailpit でよい)と、`CAPTCHA_PROVIDER` とそのキーで起動する。`UPLOAD_URL` の名前は `files.localhost` にして、`http://files.localhost:<ポート>/register` を開く(hCaptcha は `localhost` と `127.0.0.1` を受け付けないため。`*.localhost` が受け付けられなければ、そのことを記録して、止まる。`/etc/hosts` は書き換えない)。
2. Chromium と Firefox(400 px の幅を含む)で、ウィジェットが出る、解ける、フォームが送れて、登録の完了の画面になる(`registered_confirm`)ことを見る。リセットの依頼のページも、同じに。
3. **CSP の違反と、コンソールのエラーがない**ことを見る。`style-src` の違反が出たら、どの提供元のどの URL かを記録する。
4. トークンの長さを測る(`g-recaptcha-response`、`cf-turnstile-response`、`h-captcha-response` の隠し欄の値の長さ)。**4096 を超えるか、フォームの全体が 8 KiB(`forms.max_body`)に近いか**を記録する。
5. 400 px の幅で、ウィジェットがはみ出さないことを見る。

違反か、長さの超過が出たら、`src/captcha.zig` の `info` の `csp`(または `max_token_len`)を直す。**まず、失敗するテストを足す**(`ui.zig` の `cspFor` のテスト、または `captcha.zig` の `check` のテスト)。`'unsafe-inline'` は足さない。足りないのが提供元の CSS の読み込みなら、その提供元のホストを足す。直したら、コミットする(`fix: allow the style hosts of <provider> on the captcha pages`)。

- [ ] **手順 3: `docker-smoke.sh`(許可があれば)**

```sh
scripts/docker-smoke.sh
```

期待: 失敗 0(25 本から、`captcha:` の 3 本が増えて、28 本)。

- [ ] **手順 4: 全体の確認**

```sh
zig build test --summary all --cache-dir $C -Dmariadb-include=$M/include -Dmariadb-libdir=$M/lib
zig build test-image --summary all --cache-dir $C -Dmariadb-include=$M/include -Dmariadb-libdir=$M/lib
zig build test-db --summary all --cache-dir $C -Dmariadb-include=$M/include -Dmariadb-libdir=$M/lib
scripts/test-captcha.sh start && zig build test-captcha --summary all --cache-dir $C; scripts/test-captcha.sh stop
zig build dev-build --cache-dir $C && scripts/smoke.sh
zig fmt --check src build.zig build.zig.zon
zig build --release=safe --cache-dir $C -Dmariadb-include=$M/include -Dmariadb-libdir=$M/lib && source $S/env.sh && scripts/e2e.sh | tail -3
```

期待: すべて失敗 0。単体テストは、446 本から、`captcha.zig` の 10 本と、タスク 2〜5 のテストが増えた数。終わったら、`scripts/test-db.sh stop`、`scripts/test-mail.sh stop` で止め、`$C` を消す。

- [ ] **手順 5: 結果を文書に書いて、コミットする**

確かめたことと、確かめなかったことを、`docs/docker.md` の「検証済みと未検証」の表に足す。例(結果に合わせて直す)。

```
| キャプチャ(reCAPTCHA v2、Turnstile、hCaptcha)の、実際のウィジェットと検証 | 各提供元の公式のテスト用キーで、Chromium と Firefox で確認済み(ウィジェット、解く、登録、CSP の違反なし)。**本番のキーでの確認は未** |
| キャプチャの `style-src` | (確かめた結果を書く。reCAPTCHA と Turnstile のドキュメントは書いていない) |
| トークンの長さ | (測った長さを書く) |
```

仕様書(`docs/superpowers/specs/2026-12-24-zup-captcha-3b-design.md`)の第 11 節の 1 と 2 に、結果を書き足す(「→ 未確認」を、確かめた結果にする)。

```sh
git add docs src
git commit -m "docs: record what the captcha was checked against" -m "Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>"
```

---

## 自己レビュー(この計画の)

- **仕様の網羅**: 第 1 節(範囲)→ 全体。第 2 節(決定)→ タスク 1〜7。第 3 節(設定)→ タスク 1(`parse`)、2。第 4 節(表)→ タスク 1。第 5 節(画面と CSP)→ タスク 1(`widgetHtml`)、3(CSP)、4、5。第 6 節(検証)→ タスク 1(判定)、6(libcurl)、7(libcurl の初期化の共有)。第 7 節(順序)→ タスク 4、5。第 8 節(ログ)→ タスク 1(`verdictOf`)、7(起動のログ)。第 9 節(構成と導入)→ 全タスク、7(文書)。第 10 節(テスト)→ 単体はタスク 1〜5、`test-captcha` はタスク 6、e2e はタスク 7、ブラウザと Docker はタスク 8。第 11 節(リスク)→ タスク 8(1、2)、タスク 7 の文書(3〜8)。
- **仕様からの変更**: 仕様書の 3 か所(`<noscript>`、`test-captcha` の偽の提供元をスクリプトにしたこと、ファイルの表)を、この計画と同じコミットで直した。`zup-dev` は、キャプチャを使わない(仕様書のとおり。`State.captcha` は、いつも null)。
- **型の整合**: `Provider`、`Settings`、`Widget`、`Checker`、`Verify`、`Reply`、`Verdict`、`info`、`cspFor`、`captchaWidget`、`captchaProvider`、`FakeCaptcha` は、定義(タスク 1、3、4)と、使う側(タスク 4〜7)で、同じ名前と型。`max_token_len`(タスク 1)を、タスク 4 のテストが使う。
- **プレースホルダー**: なし。**タスク 1〜7 のコードと編集は、すべて、リポジトリの作業用のコピーに、この計画のとおり適用して確かめた**: 整形(`zig fmt --check`)、単体テスト 472 本、`test-captcha` 21 本、本番のビルド、e2e 298 本(メールのサーバーを起動した状態。`captcha:` の 21 本を含む)が、すべて通った。確かめていないのは、`docker-smoke.sh` の追加(構文だけ)、CI の YAML、文書の編集、タスク 8(提供元への通信が要る)。
