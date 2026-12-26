# zup Web Framework (PR 2: zt) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 画面の HTML を、`Html` の組み立てから zt のテンプレートに移す。画面の内容と見た目、URL、エスケープの守りは変えない。

**Architecture:** テンプレートは `src/web/views/*.zt` に置き、`build.zig` が隣に `.zig` を生成する。`web/*_pages.zig` の公開関数は型を変えず、値を整えてテンプレートを描画する(アリーナの文字列への書き出し)。`*_ui.zig` は変えない。

**Tech Stack:** Zig 0.17.1、zt v0.2.1(ビルド時のテンプレートコンパイラと、その小さな実行時)、Python 3 の標準ライブラリ(出力の比較にだけ使う)。

**Spec:** `docs/superpowers/specs/2026-12-26-zup-web-framework-design.md`(7〜10 章が PR 2)

**Issue:** #30。この PR で、残りがなくなる。PR の本文は `Closes #30`。

**この計画のコードは、実行して確かめた。** 使い捨ての複製で、各タスクの後の状態を作り、単体テストを通した。最後の状態では、書き換えの前後で全画面の出力を比べ(332 通り、差は 0)、仕様 8 章の確認を通した(smoke 86/0、`conn_test.py` は Debug と ReleaseSafe で 57/0、`e2e.sh`(MariaDB 10.11)196/0、`docker-smoke.sh` 29/0、`test-db`、`test-mail`、`test-captcha`、`test-image`、`--release=safe` のビルド。この後に足したのはテストと文書だけで、単体テストと出力の比較はやり直した)。差分は、直前のタスクの木に `git apply` できる。ブラウザでの見た目の確認(Task 6)は、まだしていない。

## Global Constraints

- Zig 0.17.1。この機械では、プロジェクト全体の `zig build` に、必ず `-Dmariadb-include=/usr/include/mysql` を付ける。
- 依存: `zt` v0.2.1、コミット `061e59dfec493d1c43e4417e8394daf6d70ddcc3`、ハッシュ `zt-0.2.1-oSxxLPnUAgDnCeXbjek_Rjh94dDPN3VdHkD-J_HjVmOH`。`zig fetch` は `#v0.2.1` の形を使う(`?ref=` は `main` の先端を取る)。
- `*_pages.zig` の、`*_ui.zig` が呼ぶ関数の型は変えない。`*_ui.zig` は、テストの期待値の 1 行(`account_ui.zig`)を除いて変えない。
- 生の出力 `{!...}` は使わない(今の画面に必要な箇所がない)。`zt.Url` と `formatHtml` も使わない。テストで固定する。
- インラインの `script` と `style` は書かない(CSP が禁じる)。
- テンプレート内で、`std` と `zt` を宣言しない(生成コードの末尾に入る)。
- 生成される `src/web/views/*.zig` は、コミットしない(`.gitignore` と `.dockerignore`)。
- HTML を文字列で比べるテストは、新しい出力に合わせて直す。比べる意味は変えない。
- 各コミットの前に `zig fmt --check src build.zig build.zig.zon` が通る。
- コミットメッセージは件名の 1 行だけ。末尾の行は、2 つ目の `-m` で `Co-Authored-By: Claude Code <noreply@anthropic.com>`。`--no-verify` と `--no-gpg-sign` は使わない。コミットが失敗したら、やり直さずに止まって報告する。
- 文書は日本語、コードのコメントは英語。実在のドメイン、アドレス、メールアドレスをリポジトリに書かない。

## zt の書き方の注意(試作で分かったこと)

テンプレートを直すときは、これを先に読む。どれも zt v0.2.1 で確かめた。

- **マークアップの中の `//` は、コメントではなく本文として画面に出る。** コメントは `<!-- -->`(出力から消える)。
- `for `、`if `、`switch `、`@` は、行頭かブロックの先頭でだけ文になる。本文は、タグと同じ行に書く。
- タグか `{` の直前の空白は、ノードの区切りなら落ちる。本文の中の空白は残る。必要な空白は `{" "}`。
- `@部品(...)` の引数に、型名のない構造体リテラル(`.{ ... }`)を渡すと、コンパイルできない。型を書く(`uploads_pages.Back{ ... }`)。
- 要素は、必ず閉じる。`<input />` のような空要素は `/>` で閉じる(出力では `<input>`)。
- `'` は `&#x27;` になる(今は `&#39;`)。
- `href`、`src`、`action` などの属性は、値の先頭の動的な部分のスキームを検査する(許すのは http、https、mailto、tel、ftp、ftps と相対パス)。外れると `about:invalid#ZtFailedSanitizationURL`。

## Review Focus

それぞれ、書いたタスクで確かめる。

1. 生成物のない複製(クローン直後)で、本体、`zup-dev`、テスト、Docker のビルドが通る(Task 1、Task 6)。
2. 並んだボタン(Accept と Reject、Ban と Delete)の間の空白が落ちず、くっつかない(Task 3)。
3. テンプレートに、生の出力や、画面に出てしまう `//` が書き足されたら、テストが落ちる(Task 4)。
4. メールが無効のとき、ログイン画面の「Forgot Password」と「Register」は、`UI_BASE_PATH` を付けない旧アプリの URL のまま(Task 1)。
5. 容量の上限がある利用者とない利用者の、ヘッダーの使用量の表示(Task 1)。

## File Structure

| ファイル | 役割 |
|---|---|
| `src/web/views/layout.zt`(新) | 全画面の枠(head、ヘッダー)と、通知の行 |
| `src/web/views/pages.zt`(新) | ログイン、アカウント、エラーの画面 |
| `src/web/views/account.zt`(新) | 設定、リソース、FAQ |
| `src/web/views/password.zt`、`register.zt`(新) | パスワードの再設定、登録 |
| `src/web/views/captcha.zt`(新) | captcha のウィジェット(`captcha.zig` の `widgetHtml` の代わり) |
| `src/web/views/uploads.zt`(新) | 一覧、削除の確認。表、ページ送り、確認フォームは、管理と申請の画面も使う |
| `src/web/views/admin.zt`、`requests.zt`(新) | 管理の画面、登録申請の画面 |
| `src/web/*_pages.zig` | 画面に渡す値の型と、値を整えて描画する公開関数 |
| `src/web/html.zig` | 消す |
| `build.zig`、`build.zig.zon`、`.gitignore`、`.dockerignore` | zt の依存と、生成の手順 |
| `THIRD_PARTY_LICENSES`、`README.md`、`docs/ops.md`、`docs/docker.md` | 通知と文書 |

`pages.begin` / `end` / `path` / `notice` と `uploads_pages.table` / `pagination` / `confirmForm` は、`Html` を受け取る画面内部の部品で、呼ぶのは `*_pages.zig` だけ。テンプレートの部品に置き換えて消す。途中のタスクでは、まだ移していない画面のために残る。

---

### Task 1: zt の依存と、枠と `pages.zig` の 3 画面

**Files:**
- Modify: `build.zig`、`build.zig.zon`、`.gitignore`、`.dockerignore`、`src/web/pages.zig`
- Create: `src/web/views/layout.zt`、`src/web/views/pages.zt`

**Interfaces:**
- Produces(`src/web/pages.zig`):
  - `pub const Shell = struct { ctx: Ctx, title: []const u8, signed: ?Signed = null, usage: []const u8 = "" };`
  - `pub fn shell(arena: std.mem.Allocator, ctx: Ctx, title: []const u8, signed: ?Signed) Error!Shell`
  - `pub fn render(arena: std.mem.Allocator, comptime View: type, args: View.Args) Error![]const u8`
- Produces(`views/layout.zt`): `pub templ Layout(shell: pages.Shell)`(`@children` を持つ)、`pub templ Notice(m: pages.Message)`

- [ ] **Step 1: テストを足し、期待値を直す**

足す 2 つのテストは、今の出力を固定する(今も通る)。`O&#39;Neil` の 1 行だけが、新しい出力の期待値。

```diff
--- a/src/web/pages.zig
+++ b/src/web/pages.zig
@@ -298,6 +298,27 @@
     try std.testing.expect(contains(acct, "data-upload-url=\"/api/upload\""));
 }
 
+test "login page: the PHP application's links carry no prefix, zup's do" {
+    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena_state.deinit();
+    const a = arena_state.allocator();
+    const ctx: Ctx = .{ .site_name = "uPste", .base = "/z" };
+    const php = try login(a, ctx, .{ .csrf = "T" });
+    try std.testing.expect(contains(php, "href=\"/password/email\"") and contains(php, "href=\"/register\""));
+    const own = try login(a, ctx, .{ .csrf = "T", .local_reset = true, .local_register = true });
+    try std.testing.expect(contains(own, "href=\"/z/password/email\"") and contains(own, "href=\"/z/register\""));
+}
+
+test "header: the usage with and without a quota" {
+    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena_state.deinit();
+    const a = arena_state.allocator();
+    var v: AccountView = .{ .signed = .{ .csrf = "T", .upload_count = 3, .upload_bytes = 1500, .quota = 100_000_000 }, .user_name = "me", .api_key = "K", .max_upload_bytes = 20_000_000, .owner_name = "O", .owner_email = "o@example.com" };
+    try std.testing.expect(contains(try account(a, test_ctx, v), "<span class=\"usage\">Uploads: 3 (1.5 KB / 100 MB)</span>"));
+    v.signed.quota = null;
+    try std.testing.expect(contains(try account(a, test_ctx, v), "<span class=\"usage\">Uploads: 3 (1.5 KB)</span>"));
+}
+
 test "account page: key, limit, support contact, logout form; values escaped" {
     var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
     defer arena_state.deinit();
@@ -313,7 +334,7 @@
     try std.testing.expect(contains(page, "id=\"apikey\" class=\"apikey\" type=\"text\" readonly value=\"KEY&quot;123\""));
     try std.testing.expect(contains(page, "Max file size per upload is 20 MB."));
     try std.testing.expect(contains(page, "data-max-bytes=\"20000000\""));
-    try std.testing.expect(contains(page, "href=\"mailto:o@example.com\" title=\"Send an email to O&#39;Neil\""));
+    try std.testing.expect(contains(page, "href=\"mailto:o@example.com\" title=\"Send an email to O&#x27;Neil\""));
     try std.testing.expect(contains(page, "name=\"csrf\" value=\"CSRFTOKEN\""));
     try std.testing.expect(contains(page, "Logout"));
     try std.testing.expect(contains(page, "tl;dr All uploads should be considered public."));
```

- [ ] **Step 2: 走らせて、落ちることを見る**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: FAIL(498/499、1 件失敗)。落ちるのは「account page: key, limit, support contact, logout form; values escaped」だけ。

- [ ] **Step 3: 依存を取る**

Run: `zig fetch --save "git+https://github.com/lalinsky/zt#v0.2.1"`
Expected: `build.zig.zon` に次が足される。

```diff
--- a/build.zig.zon
+++ b/build.zig.zon
@@ -8,6 +8,10 @@
             .url = "git+https://github.com/lalinsky/dusty?ref=v0.6.0#102b0c76eee2ed9c0ea3fff199473a7d731eb258",
             .hash = "dusty-0.6.0-Qdw7RhVxJgA6uMKSP4-Ll-7uj8fkY7BJQ9VcRFMAFVk0",
         },
+        .zt = .{
+            .url = "git+https://github.com/lalinsky/zt?ref=v0.2.1#061e59dfec493d1c43e4417e8394daf6d70ddcc3",
+            .hash = "zt-0.2.1-oSxxLPnUAgDnCeXbjek_Rjh94dDPN3VdHkD-J_HjVmOH",
+        },
     },
     .fingerprint = 0xa46ac81bf2e3ad2f,
 }
```

- [ ] **Step 4: ビルドに生成の手順を足し、生成物を無視する**

```diff
--- a/build.zig
+++ b/build.zig
@@ -1,4 +1,5 @@
 const std = @import("std");
+const zt = @import("zt");
 const zon = @import("build.zig.zon");
 
 const Mariadb = struct {
@@ -76,6 +77,15 @@
     // The HTTP server and the matching of the UI's paths (spec 2026-12-26-zup-web-framework, section 3).
     const dusty = b.dependency("dusty", .{ .target = target, .optimize = optimize }).module("dusty");
 
+    // The UI's templates (web framework spec, section 7). Each `.zt` is compiled into a `.zig` file next to it, so
+    // what imports them is compiled after `templates`.
+    const zt_dep = b.dependency("zt", .{ .target = target, .optimize = optimize });
+    const zt_module = zt_dep.module("zt");
+    const templates = zt.addTemplates(b, zt_dep, &.{
+        b.path("src/web/views/layout.zt"),
+        b.path("src/web/views/pages.zt"),
+    });
+
     const worker = b.addExecutable(.{
         .name = "zup-image-worker",
         .root_module = b.createModule(.{
@@ -108,6 +118,8 @@
     linkImage(b, exe.root_module, image, target, optimize);
     exe.root_module.addImport("dusty", dusty);
     exe.root_module.addOptions("build_options", build_options);
+    exe.root_module.addImport("zt", zt_module);
+    exe.step.dependOn(templates);
     b.installArtifact(exe);
 
     const dev = b.addExecutable(.{
@@ -119,6 +131,8 @@
         }),
     });
     dev.root_module.addImport("dusty", dusty);
+    dev.root_module.addImport("zt", zt_module);
+    dev.step.dependOn(templates);
     const install_dev = b.addInstallArtifact(dev, .{});
     b.step("dev-build", "Build zig-out/bin/zup-dev (in-memory DB dev server)").dependOn(&install_dev.step);
 
@@ -187,6 +201,8 @@
 
     tests.root_module.addImport("dusty", dusty);
     tests.root_module.addOptions("build_options", build_options);
+    tests.root_module.addImport("zt", zt_module);
+    tests.step.dependOn(templates);
     const run_tests = b.addRunArtifact(tests);
     // version.zig reads build.zig.zon by a path under the project.
     run_tests.setCwd(b.path("."));
--- a/.gitignore
+++ b/.gitignore
@@ -5,3 +5,5 @@
 
 # compose env file with secrets (deploy/docker/zup.env.example is the template)
 deploy/docker/zup.env
+# Generated from src/web/views/*.zt by `zig build`.
+src/web/views/*.zig
--- a/.dockerignore
+++ b/.dockerignore
@@ -8,3 +8,5 @@
 scripts
 tests
 .superpowers
+# Generated from src/web/views/*.zt by `zig build`.
+src/web/views/*.zig
```

- [ ] **Step 5: テンプレートを書く**

`src/web/views/layout.zt`:

```zig
//! The frame of every page (2a spec, section 9) and its message line.
const pages = @import("../pages.zig");

pub templ Layout(shell: pages.Shell) {
    <!DOCTYPE html>
    <html lang="en">
    <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>{shell.title} - {shell.ctx.site_name}</title>
        <link rel="stylesheet" href="{shell.ctx.base}/assets/pico.min.css" />
        <link rel="stylesheet" href="{shell.ctx.base}/assets/app.css" />
        <link rel="icon" type="image/svg+xml" href="{shell.ctx.base}/assets/favicon.svg" />
    </head>
    <body>
        <header class="container site">
            if (shell.signed) |s| {
                <strong><a href="{shell.ctx.base}/">{shell.ctx.site_name}</a></strong>
                <nav class="site-nav">
                    <a href="{shell.ctx.base}/u/uploads">My Uploads</a>
                    <a href="{shell.ctx.base}/u/resources">Resources</a>
                    <a href="{shell.ctx.base}/u/faq">FAQ</a>
                    <a href="{shell.ctx.base}/u/preferences">Preferences</a>
                    if (s.admin) {
                        <a href="{shell.ctx.base}/a/users">Admin</a>
                        if (s.pending) |n| {
                            <a href="{shell.ctx.base}/a/users/requests">Requests ({n})</a>
                        }
                    }
                </nav>
                <span class="usage">Uploads: {shell.usage}</span>
                <form method="post" action="{shell.ctx.base}/logout"><input type="hidden" name="csrf" value={s.csrf} /><button type="submit" class="secondary">Logout</button></form>
            } else {
                <strong>{shell.ctx.site_name}</strong>
            }
        </header>
        <main class="container">
            @children
        </main>
    </body>
    </html>
}

pub templ Notice(m: pages.Message) {
    if (m.is_error) {
        <p class="notice-error" role="alert">{m.text}</p>
    } else {
        <p class="notice-info" role="status">{m.text}</p>
    }
}
```

`src/web/views/pages.zt`:

```zig
//! The login page, the account page and the plain error page. The Zig side is web/pages.zig.
const pages = @import("../pages.zig");
const layout = @import("layout.zig");

/// The base of a path that is zup's while `local` is on, and the PHP application's (no prefix) while it is off.
fn baseIf(local: bool, base: []const u8) []const u8 {
    return if (local) base else "";
}

pub templ Login(shell: pages.Shell, v: pages.LoginView) {
    @layout.Layout(shell) {
        <article>
            <h1>Login</h1>
            if (v.message) |m| {
                @layout.Notice(m)
            }
            <form method="post" action="{shell.ctx.base}/login">
                <input type="hidden" name="csrf" value={v.csrf} />
                <label>Email{" "}<input type="email" name="email" autocomplete="username" required autofocus value={v.email} /></label>
                <label>Password{" "}<input type="password" name="password" autocomplete="current-password" required /></label>
                <button type="submit">Login</button>
            </form>
            <p><a href="{baseIf(v.local_reset, shell.ctx.base)}/password/email">Forgot Password</a> &middot; <a href="{baseIf(v.local_register, shell.ctx.base)}/register">Register</a></p>
        </article>
    }
}

pub templ Account(shell: pages.Shell, v: pages.AccountView, max_size: []const u8) {
    @layout.Layout(shell) {
        if (v.message) |m| {
            @layout.Notice(m)
        }
        <article>
            <h2>Welcome to {shell.ctx.site_name}, {v.user_name}. Here's everything you need to know.</h2>
            <ul>
                <li>For support, email <a href="mailto:{v.owner_email}" title="Send an email to {v.owner_name}">{v.owner_email}</a>.</li>
                <li>Max file size per upload is {max_size}.</li>
                <li>Do not upload child porn or malware, you'll be banned without mercy.</li>
                <li>Scripts and third-party integrations are provided for members: <a href="{shell.ctx.base}/u/resources">Resources</a>.</li>
            </ul>
            <article class="notice-error">
                <h3>WARNING</h3>
                <p>While only members can upload files, all uploads, as well as their original names, are visible to the public if they know (or accidentally find) the URL. Therefore, <strong>DO NOT</strong> upload anything you consider private as we will not accept any responsibility if it gets leaked. If you must upload private files, consider <a href="https://gnupg.org/" rel="noopener noreferrer">encrypting</a> them first.</p>
                <p><strong>tl;dr All uploads should be considered public.</strong></p>
            </article>
        </article>
        <section>
            <label>API key{" "}<input id="apikey" class="apikey" type="text" readonly value={v.api_key} /></label>
            <form method="post" action="{shell.ctx.base}/u/resetkey"><input type="hidden" name="csrf" value={v.signed.csrf} /><button type="submit" class="secondary">Reset Key</button></form>
            <p><small>This key allows anyone to upload as you. Do not let anyone else see it.</small></p>
            <details>
                <summary>API</summary>
                <p><code>POST {v.api_url}</code></p>
                <table>
                    <thead><tr><th>Parameter</th><th>Description</th></tr></thead>
                    <tbody><tr><td>key</td><td>Your API key.</td></tr><tr><td>file</td><td>The file to upload.</td></tr></tbody>
                </table>
                <pre>curl -F key={v.api_key} -F file=@example.png {v.api_url}</pre>
            </details>
            <div id="uploader" hidden data-upload-url="/api/upload" data-max-bytes={v.max_upload_bytes}>
                <div id="drop" tabindex="0" role="button">Drag and drop or click to upload files</div>
                <input id="files" type="file" multiple hidden />
                <ul id="results"></ul>
            </div>
            <noscript>
                <form method="post" action="/api/upload" enctype="multipart/form-data">
                    <input type="hidden" name="key" value={v.api_key} />
                    <input type="file" name="file" required />{" "}
                    <button type="submit">Upload</button>
                </form>
            </noscript>
        </section>
        <script src="{shell.ctx.base}/assets/upload.js"></script>
    }
}

pub templ Problem(shell: pages.Shell, text: []const u8) {
    @layout.Layout(shell) {
        <article>
            <h1>{shell.title}</h1>
            <p>{text}</p>
            <p><a href="{shell.ctx.base}/login">Back to the login page</a></p>
        </article>
    }
}
```

- [ ] **Step 6: `pages.zig` を、テンプレートの描画にする**

`path` / `begin` / `end` / `notice` は、ほかの画面がまだ使うので残す。

```diff
--- a/src/web/pages.zig
+++ b/src/web/pages.zig
@@ -4,6 +4,7 @@
 const std = @import("std");
 const format = @import("../format.zig");
 const Html = @import("html.zig").Html;
+const views = @import("views/pages.zig");
 
 pub const Ctx = struct {
     site_name: []const u8,
@@ -54,6 +55,36 @@
 
 pub const Error = std.mem.Allocator.Error || std.fmt.BufPrintError;
 
+/// What the frame of a page (`views/layout.zt`) needs.
+pub const Shell = struct {
+    ctx: Ctx,
+    title: []const u8,
+    /// Non-null: the header carries the links, the usage and the logout form.
+    signed: ?Signed = null,
+    /// `3 (12 KB / 100 MB)`, for a signed-in page.
+    usage: []const u8 = "",
+};
+
+pub fn shell(arena: std.mem.Allocator, ctx: Ctx, title: []const u8, signed: ?Signed) Error!Shell {
+    const s = signed orelse return .{ .ctx = ctx, .title = title };
+    var used: [48]u8 = undefined;
+    const size = try format.formatBytes(&used, s.upload_bytes);
+    var limit: [48]u8 = undefined;
+    const usage = if (s.quota) |quota|
+        try std.fmt.allocPrint(arena, "{d} ({s} / {s})", .{ s.upload_count, size, try format.formatBytes(&limit, quota) })
+    else
+        try std.fmt.allocPrint(arena, "{d} ({s})", .{ s.upload_count, size });
+    return .{ .ctx = ctx, .title = title, .signed = s, .usage = usage };
+}
+
+/// A template (`views/*.zt`) as a string of the arena.
+pub fn render(arena: std.mem.Allocator, comptime View: type, args: View.Args) Error![]const u8 {
+    var out: std.Io.Writer.Allocating = .init(arena);
+    // Writing into memory has one way to fail.
+    View.render(args, &out.writer) catch return error.OutOfMemory;
+    return out.written();
+}
+
 pub fn path(h: *Html, ctx: Ctx, name: []const u8, suffix: []const u8) !void {
     try h.attr(name, try std.fmt.allocPrint(h.arena, "{s}{s}", .{ ctx.base, suffix }));
 }
@@ -151,98 +182,18 @@
 }
 
 pub fn login(arena: std.mem.Allocator, ctx: Ctx, v: LoginView) Error![]const u8 {
-    var h = Html.init(arena);
-    try begin(&h, ctx, "Login", null);
-    try h.raw("<article>\n<h1>Login</h1>\n");
-    if (v.message) |m| try notice(&h, m);
-    try h.raw("<form method=\"post\"");
-    try path(&h, ctx, "action", "/login");
-    try h.raw(">\n<input type=\"hidden\" name=\"csrf\"");
-    try h.attr("value", v.csrf);
-    try h.raw(">\n<label>Email\n<input type=\"email\" name=\"email\" autocomplete=\"username\" required autofocus");
-    try h.attr("value", v.email);
-    try h.raw("></label>\n<label>Password\n<input type=\"password\" name=\"password\" autocomplete=\"current-password\" required></label>\n");
-    try h.raw("<button type=\"submit\">Login</button>\n</form>\n");
-    // Without a prefix these paths are the PHP application's. Both are ours while mail is on.
-    try h.raw("<p><a");
-    if (v.local_reset) try path(&h, ctx, "href", "/password/email") else try h.raw(" href=\"/password/email\"");
-    try h.raw(">Forgot Password</a> &middot; <a");
-    if (v.local_register) try path(&h, ctx, "href", "/register") else try h.raw(" href=\"/register\"");
-    try h.raw(">Register</a></p>\n</article>\n");
-    try end(&h);
-    return h.finish();
+    return render(arena, views.Login, .{ try shell(arena, ctx, "Login", null), v });
 }
 
 pub fn account(arena: std.mem.Allocator, ctx: Ctx, v: AccountView) Error![]const u8 {
     var size_buf: [32]u8 = undefined;
     const max_size = try format.formatBytes(&size_buf, v.max_upload_bytes);
-    var h = Html.init(arena);
-    try begin(&h, ctx, "My Account", v.signed);
-    if (v.message) |m| try notice(&h, m);
-    try h.raw("<article>\n<h2>Welcome to ");
-    try h.text(ctx.site_name);
-    try h.raw(", ");
-    try h.text(v.user_name);
-    try h.raw(". Here's everything you need to know.</h2>\n<ul>\n<li>For support, email <a");
-    try h.attr("href", try std.fmt.allocPrint(arena, "mailto:{s}", .{v.owner_email}));
-    try h.attr("title", try std.fmt.allocPrint(arena, "Send an email to {s}", .{v.owner_name}));
-    try h.raw(">");
-    try h.text(v.owner_email);
-    try h.raw("</a>.</li>\n<li>Max file size per upload is ");
-    try h.text(max_size);
-    try h.raw(".</li>\n<li>Do not upload child porn or malware, you'll be banned without mercy.</li>\n");
-    try h.raw("<li>Scripts and third-party integrations are provided for members: <a");
-    try path(&h, ctx, "href", "/u/resources");
-    try h.raw(">Resources</a>.</li>\n</ul>\n");
-    try h.raw("<article class=\"notice-error\">\n<h3>WARNING</h3>\n");
-    try h.raw("<p>While only members can upload files, all uploads, as well as their original names, are visible to the public if they know (or accidentally find) the URL. ");
-    try h.raw("Therefore, <strong>DO NOT</strong> upload anything you consider private as we will not accept any responsibility if it gets leaked. ");
-    try h.raw("If you must upload private files, consider <a href=\"https://gnupg.org/\" rel=\"noopener noreferrer\">encrypting</a> them first.</p>\n");
-    try h.raw("<p><strong>tl;dr All uploads should be considered public.</strong></p>\n</article>\n</article>\n");
-
-    try h.raw("<section>\n<label>API key\n<input id=\"apikey\" class=\"apikey\" type=\"text\" readonly");
-    try h.attr("value", v.api_key);
-    try h.raw("></label>\n<form method=\"post\"");
-    try path(&h, ctx, "action", "/u/resetkey");
-    try h.raw("><input type=\"hidden\" name=\"csrf\"");
-    try h.attr("value", v.signed.csrf);
-    try h.raw("><button type=\"submit\" class=\"secondary\">Reset Key</button></form>\n");
-    try h.raw("<p><small>This key allows anyone to upload as you. Do not let anyone else see it.</small></p>\n");
-    try h.raw("<details>\n<summary>API</summary>\n<p><code>POST ");
-    try h.text(v.api_url);
-    try h.raw("</code></p>\n<table><thead><tr><th>Parameter</th><th>Description</th></tr></thead>\n");
-    try h.raw("<tbody><tr><td>key</td><td>Your API key.</td></tr><tr><td>file</td><td>The file to upload.</td></tr></tbody></table>\n<pre>curl -F key=");
-    try h.text(v.api_key);
-    try h.raw(" -F file=@example.png ");
-    try h.text(v.api_url);
-    try h.raw("</pre>\n</details>\n<div id=\"uploader\" hidden data-upload-url=\"/api/upload\"");
-    try h.attr("data-max-bytes", try std.fmt.allocPrint(arena, "{d}", .{v.max_upload_bytes}));
-    try h.raw(">\n<div id=\"drop\" tabindex=\"0\" role=\"button\">Drag and drop or click to upload files</div>\n");
-    try h.raw("<input id=\"files\" type=\"file\" multiple hidden>\n<ul id=\"results\"></ul>\n</div>\n");
-    // Without JavaScript the form posts straight to the API and the browser shows its JSON answer.
-    try h.raw("<noscript>\n<form method=\"post\" action=\"/api/upload\" enctype=\"multipart/form-data\">\n<input type=\"hidden\" name=\"key\"");
-    try h.attr("value", v.api_key);
-    try h.raw(">\n<input type=\"file\" name=\"file\" required>\n<button type=\"submit\">Upload</button>\n</form>\n</noscript>\n</section>\n");
-    try h.raw("<script");
-    try path(&h, ctx, "src", "/assets/upload.js");
-    try h.raw("></script>\n");
-    try end(&h);
-    return h.finish();
+    return render(arena, views.Account, .{ try shell(arena, ctx, "My Account", v.signed), v, max_size });
 }
 
 /// A plain page for errors that have no better home (403, 404, 405, 413, 5xx).
 pub fn problem(arena: std.mem.Allocator, ctx: Ctx, title: []const u8, text: []const u8) Error![]const u8 {
-    var h = Html.init(arena);
-    try begin(&h, ctx, title, null);
-    try h.raw("<article>\n<h1>");
-    try h.text(title);
-    try h.raw("</h1>\n<p>");
-    try h.text(text);
-    try h.raw("</p>\n<p><a");
-    try path(&h, ctx, "href", "/login");
-    try h.raw(">Back to the login page</a></p>\n</article>\n");
-    try end(&h);
-    return h.finish();
+    return render(arena, views.Problem, .{ try shell(arena, ctx, title, null), text });
 }
 
 fn contains(hay: []const u8, needle: []const u8) bool {
```

- [ ] **Step 7: 生成物のない状態から通ることを確かめる**

Run: `rm -f src/web/views/*.zig && zig build test -Dmariadb-include=/usr/include/mysql --summary all && zig build -Dmariadb-include=/usr/include/mysql && zig build dev-build -Dmariadb-include=/usr/include/mysql && zig fmt --check src build.zig build.zig.zon && git status --short`
Expected: `499/499 tests passed`。`git status` に `src/web/views/*.zig` が出ない。

- [ ] **Step 8: コミット**

```bash
git add build.zig build.zig.zon .gitignore .dockerignore src/web/pages.zig src/web/views/layout.zt src/web/views/pages.zt
git commit -m "feat: render the login, account and error pages with zt" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 2: 設定、リソース、FAQ、パスワード再設定、登録、captcha

**Files:**
- Modify: `build.zig`、`src/web/account_pages.zig`、`src/web/password_pages.zig`、`src/web/register_pages.zig`、`src/captcha.zig`、`src/web/account_ui.zig`(テストの 1 行)
- Create: `src/web/views/account.zt`、`captcha.zt`、`password.zt`、`register.zt`

**Interfaces:**
- Consumes: `pages.shell`、`pages.render`、`layout.Layout`、`layout.Notice`(Task 1)
- Produces: `views/captcha.zt` の `pub templ Widget(w: captcha.Widget)`。`captcha.widgetHtml` はなくなる。

- [ ] **Step 1: テストを直す**

`widgetHtml` のテストは、テンプレートを描画する形で `password_pages.zig` に移す。`account_ui.zig` の期待値は、`'` の表記だけが変わる。

```diff
--- a/src/web/password_pages.zig
+++ b/src/web/password_pages.zig
@@ -58,3 +58,13 @@
     try pages.end(&h);
     return h.finish();
 }
+
+test "the captcha widget: the class, the escaped site key, the provider's script, nothing inline" {
+    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena_state.deinit();
+    const out = try pages.render(arena_state.allocator(), @import("views/captcha.zig").Widget, .{.{ .provider = .turnstile, .site_key = "k\"><script>" }});
+    try std.testing.expect(std.mem.indexOf(u8, out, "<div class=\"cf-turnstile\" data-sitekey=\"k&quot;&gt;&lt;script&gt;\"></div>") != null);
+    try std.testing.expect(std.mem.indexOf(u8, out, "<script src=\"https://challenges.cloudflare.com/turnstile/v0/api.js\" async defer></script>") != null);
+    try std.testing.expect(std.mem.indexOf(u8, out, "<noscript><p>Please turn on JavaScript to solve the captcha.</p></noscript>") != null);
+    try std.testing.expect(std.mem.indexOf(u8, out, "style=") == null);
+}
--- a/src/web/account_ui.zig
+++ b/src/web/account_ui.zig
@@ -421,7 +421,7 @@
     const me = fixture.cookiePair(signed_in.set_cookie.?);
 
     const res = try fx.get("/z/u/resources", me, t0);
-    try testing.expect(has(res.body, "key=&#39;APIKEY7&#39;"));
+    try testing.expect(has(res.body, "key=&#x27;APIKEY7&#x27;"));
     try testing.expect(has(res.body, "href=\"/z/u/resources/scripts/bash\""));
     try testing.expect(has(res.body, "pstepw"));
 
```

- [ ] **Step 2: 走らせて、落ちることを見る**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: コンパイルエラー(`unable to load "captcha.zig": FileNotFound`)。`src/web/views/captcha.zig` がまだない。

- [ ] **Step 3: テンプレートを書く**

`src/web/views/account.zt`:

```zig
//! The preferences, resources and FAQ pages. The Zig side is web/account_pages.zig.
const pages = @import("../pages.zig");
const account_pages = @import("../account_pages.zig");
const layout = @import("layout.zig");

pub templ Preferences(shell: pages.Shell, v: account_pages.PreferencesView, listed: bool) {
    @layout.Layout(shell) {
        <h1>My Preferences</h1>
        if (v.message) |m| {
            @layout.Notice(m)
        }
        <form method="post" action="{shell.ctx.base}/u/preferences">
            <input type="hidden" name="csrf" value={v.signed.csrf} />
            <label>Timezone{" "}<select name="timezone">
                <!-- With a value attribute the browser sends it as it is; the text alone would be trimmed. -->
                if (!listed) {
                    <option value={v.timezone} selected>{v.timezone}</option>
                }
                for (v.zones) |z| {
                    <option value={z} selected?={std.mem.eql(u8, z, v.timezone)}>{z}</option>
                }
            </select></label>
            <label>Uploads Per Page{" "}<input type="number" name="pagination-items" min="4" max="50" required value={v.items} /></label>
            <button type="submit">Save</button>
        </form>
    }
}

pub templ Resources(shell: pages.Shell, v: account_pages.ResourcesView) {
    @layout.Layout(shell) {
        <h1>My Resources</h1>
        <h2>Bash script</h2>
        <p>You can upload to {shell.ctx.site_name} with our bash script.</p>
        <p>This script depends on <a href="https://github.com/naelstrof/slop" rel="noopener noreferrer">slop</a> and <a href="https://github.com/naelstrof/maim" rel="noopener noreferrer">maim</a>.</p>
        <p>Save this to <code>~/.config/pstepw</code>:</p>
        <pre>{v.config}</pre>
        <p>Save this to any location in your <code>$PATH</code> (<a href="{shell.ctx.base}/u/resources/scripts/bash">plaintext version</a>):</p>
        <pre>{v.script}</pre>
    }
}

/// `quota`: the limit as text; null when there is none.
pub templ Faq(shell: pages.Shell, v: account_pages.FaqView, quota: ?[]const u8) {
    @layout.Layout(shell) {
        <h1>FAQ</h1>
        <article>
            <h3>Is the EXIF data of my images removed?</h3>
            if (v.strip_exif) {
                <p>Yes, for JPEG and PNG files: EXIF data, such as where a photo was taken, and other metadata, such as comments, are removed when the file is uploaded. The picture itself is not changed, and the orientation of a photo is kept. Other kinds of files are stored exactly as you upload them.</p>
            } else {
                <p>No. Files are stored exactly as you upload them: EXIF data, such as where a photo was taken, stays in the file. Remove it before uploading if you do not want to share it.</p>
            }
        </article>
        <article>
            <h3>How much storage do I have?</h3>
            if (quota) |q| {
                <p>Each user may store up to {q}.</p>
            } else {
                <p>There is no per-user storage limit.</p>
            }
        </article>
        <article>
            <h3>I found a bug or error, where do I report it?</h3>
            <p><a href="https://github.com/onodai145/zup/issues" rel="noopener noreferrer">https://github.com/onodai145/zup/issues</a></p>
        </article>
        <article>
            <h3>I found a security flaw, where do I report it?</h3>
            <p>Email <a href="mailto:{v.owner_email}" title="Send an email to {v.owner_name}">{v.owner_email}</a>
                if (v.owner_gpg.len > 0) {
                    {" ("}<a href={v.owner_gpg} rel="noopener noreferrer">GPG</a>)}.</p>
            <p>Please do not abuse a security bug beyond what is needed to report it.</p>
        </article>
    }
}
```

`src/web/views/captcha.zt`:

```zig
//! The captcha's widget and the provider's script (3b spec, section 5.1): no inline script, no `style` attribute (the
//! CSP forbids both). Without JavaScript there is no widget, and so no token: the `noscript` says why.
const captcha = @import("../../captcha.zig");

pub templ Widget(w: captcha.Widget) {
    <div class={captcha.info(w.provider).div_class} data-sitekey={w.site_key}></div>
    <script src={captcha.info(w.provider).script} async defer></script>
    <noscript><p>Please turn on JavaScript to solve the captcha.</p></noscript>
}
```

`src/web/views/password.zt`:

```zig
//! The pages of the password reset. The Zig side is web/password_pages.zig.
const pages = @import("../pages.zig");
const password_pages = @import("../password_pages.zig");
const layout = @import("layout.zig");
const captcha = @import("captcha.zig");

pub templ Set(shell: pages.Shell, v: password_pages.SetView) {
    @layout.Layout(shell) {
        <article>
            <h1>Reset Password</h1>
            if (v.message) |m| {
                @layout.Notice(m)
            }
            <form method="post" action="{shell.ctx.base}/password/reset">
                <input type="hidden" name="csrf" value={v.csrf} />
                <input type="hidden" name="token" value={v.token} />
                <label>Password{" "}<input type="password" name="password" autocomplete="new-password" required minlength="8" autofocus /></label>
                <label>Confirm Password{" "}<input type="password" name="password_confirmation" autocomplete="new-password" required /></label>
                <button type="submit">Reset</button>
            </form>
        </article>
    }
}

pub templ Request(shell: pages.Shell, v: password_pages.RequestView) {
    @layout.Layout(shell) {
        <article>
            <h1>Reset Password</h1>
            if (v.message) |m| {
                @layout.Notice(m)
            }
            <form method="post" action="{shell.ctx.base}/password/email">
                <input type="hidden" name="csrf" value={v.csrf} />
                <label>Email{" "}<input type="email" name="email" autocomplete="username" required autofocus value={v.email} /></label>
                if (v.captcha) |w| {
                    @captcha.Widget(w)
                }
                <button type="submit">Send Reset Link</button>
            </form>
            <p><a href="{shell.ctx.base}/login">Back to the login page</a></p>
        </article>
    }
}
```

`src/web/views/register.zt`:

```zig
//! The registration page. The Zig side is web/register_pages.zig.
const pages = @import("../pages.zig");
const register_pages = @import("../register_pages.zig");
const layout = @import("layout.zig");
const captcha = @import("captcha.zig");

pub templ Form(shell: pages.Shell, v: register_pages.FormView) {
    @layout.Layout(shell) {
        <article>
            <h1>Register</h1>
            if (v.message) |m| {
                @layout.Notice(m)
            }
            <form method="post" action="{shell.ctx.base}/register">
                <input type="hidden" name="csrf" value={v.csrf} />
                <input type="hidden" name="my_time" value={v.my_time} />
                <label>Name{" "}<input type="text" name="name" autocomplete="username" required maxlength="255" pattern='[A-Za-z0-9]+' autofocus value={v.name} /></label>
                <label>Email{" "}<input type="email" name="email" autocomplete="email" required maxlength="255" value={v.email} /></label>
                <label>Password{" "}<input type="password" name="password" autocomplete="new-password" required minlength="8" /></label>
                <label>Confirm Password{" "}<input type="password" name="password_confirmation" autocomplete="new-password" required /></label>
                <!-- The honeypot: people never see it, and a program that fills in every field does. -->
                <div class="hp" aria-hidden="true"><label>Leave this field empty{" "}<input type="text" name="my_name" tabindex="-1" autocomplete="off" /></label></div>
                if (v.captcha) |w| {
                    @captcha.Widget(w)
                }
                <button type="submit">Register</button>
            </form>
            <p><a href="{shell.ctx.base}/login">Back to the login page</a></p>
        </article>
    }
}
```

- [ ] **Step 4: ビルドの一覧に足し、画面の関数を描画にする**

```diff
--- a/build.zig
+++ b/build.zig
@@ -82,8 +82,12 @@
     const zt_dep = b.dependency("zt", .{ .target = target, .optimize = optimize });
     const zt_module = zt_dep.module("zt");
     const templates = zt.addTemplates(b, zt_dep, &.{
+        b.path("src/web/views/account.zt"),
+        b.path("src/web/views/captcha.zt"),
         b.path("src/web/views/layout.zt"),
         b.path("src/web/views/pages.zt"),
+        b.path("src/web/views/password.zt"),
+        b.path("src/web/views/register.zt"),
     });
 
     const worker = b.addExecutable(.{
--- a/src/web/account_pages.zig
+++ b/src/web/account_pages.zig
@@ -2,7 +2,7 @@
 const std = @import("std");
 const format = @import("../format.zig");
 const pages = @import("pages.zig");
-const Html = @import("html.zig").Html;
+const views = @import("views/account.zig");
 
 pub const PreferencesView = struct {
     signed: pages.Signed,
@@ -13,37 +13,13 @@
     items: i64,
 };
 
-fn option(h: *Html, name: []const u8, selected: bool) pages.Error!void {
-    // With a value attribute the browser sends it as it is; the text alone would be trimmed.
-    try h.raw("<option");
-    try h.attr("value", name);
-    try h.raw(if (selected) " selected>" else ">");
-    try h.text(name);
-    try h.raw("</option>\n");
-}
-
 pub fn preferences(arena: std.mem.Allocator, ctx: pages.Ctx, v: PreferencesView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "My Preferences", v.signed);
-    try h.raw("<h1>My Preferences</h1>\n");
-    if (v.message) |m| try pages.notice(&h, m);
-    try h.raw("<form method=\"post\"");
-    try pages.path(&h, ctx, "action", "/u/preferences");
-    try h.raw(">\n<input type=\"hidden\" name=\"csrf\"");
-    try h.attr("value", v.signed.csrf);
-    try h.raw(">\n<label>Timezone\n<select name=\"timezone\">\n");
     // A stored value the list does not have stays selectable: saving must not change it silently.
     var listed = false;
     for (v.zones) |z| {
         if (std.mem.eql(u8, z, v.timezone)) listed = true;
     }
-    if (!listed) try option(&h, v.timezone, true);
-    for (v.zones) |z| try option(&h, z, std.mem.eql(u8, z, v.timezone));
-    try h.raw("</select></label>\n<label>Uploads Per Page\n<input type=\"number\" name=\"pagination-items\" min=\"4\" max=\"50\" required");
-    try h.attr("value", try std.fmt.allocPrint(arena, "{d}", .{v.items}));
-    try h.raw("></label>\n<button type=\"submit\">Save</button>\n</form>\n");
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.Preferences, .{ try pages.shell(arena, ctx, "My Preferences", v.signed), v, listed });
 }
 
 pub const ResourcesView = struct {
@@ -54,20 +30,7 @@
 };
 
 pub fn resources(arena: std.mem.Allocator, ctx: pages.Ctx, v: ResourcesView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "My Resources", v.signed);
-    try h.raw("<h1>My Resources</h1>\n<h2>Bash script</h2>\n<p>You can upload to ");
-    try h.text(ctx.site_name);
-    try h.raw(" with our bash script.</p>\n<p>This script depends on <a href=\"https://github.com/naelstrof/slop\" rel=\"noopener noreferrer\">slop</a> and <a href=\"https://github.com/naelstrof/maim\" rel=\"noopener noreferrer\">maim</a>.</p>\n");
-    try h.raw("<p>Save this to <code>~/.config/pstepw</code>:</p>\n<pre>");
-    try h.text(v.config);
-    try h.raw("</pre>\n<p>Save this to any location in your <code>$PATH</code> (<a");
-    try pages.path(&h, ctx, "href", "/u/resources/scripts/bash");
-    try h.raw(">plaintext version</a>):</p>\n<pre>");
-    try h.text(v.script);
-    try h.raw("</pre>\n");
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.Resources, .{ try pages.shell(arena, ctx, "My Resources", v.signed), v });
 }
 
 pub const FaqView = struct {
@@ -83,39 +46,9 @@
 };
 
 pub fn faq(arena: std.mem.Allocator, ctx: pages.Ctx, v: FaqView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "FAQ", v.signed);
-    try h.raw("<h1>FAQ</h1>\n<article>\n<h3>Is the EXIF data of my images removed?</h3>\n");
-    if (v.strip_exif) {
-        try h.raw("<p>Yes, for JPEG and PNG files: EXIF data, such as where a photo was taken, and other metadata, such as comments, are removed when the file is uploaded. The picture itself is not changed, and the orientation of a photo is kept. Other kinds of files are stored exactly as you upload them.</p>\n</article>\n");
-    } else {
-        try h.raw("<p>No. Files are stored exactly as you upload them: EXIF data, such as where a photo was taken, stays in the file. Remove it before uploading if you do not want to share it.</p>\n</article>\n");
-    }
-    try h.raw("<article>\n<h3>How much storage do I have?</h3>\n<p>");
-    if (v.quota == 0) {
-        try h.raw("There is no per-user storage limit.");
-    } else {
-        var buf: [48]u8 = undefined;
-        try h.raw("Each user may store up to ");
-        try h.text(try format.formatBytes(&buf, v.quota));
-        try h.raw(".");
-    }
-    try h.raw("</p>\n</article>\n<article>\n<h3>I found a bug or error, where do I report it?</h3>\n");
-    try h.raw("<p><a href=\"https://github.com/onodai145/zup/issues\" rel=\"noopener noreferrer\">https://github.com/onodai145/zup/issues</a></p>\n</article>\n");
-    try h.raw("<article>\n<h3>I found a security flaw, where do I report it?</h3>\n<p>Email <a");
-    try h.attr("href", try std.fmt.allocPrint(arena, "mailto:{s}", .{v.owner_email}));
-    try h.attr("title", try std.fmt.allocPrint(arena, "Send an email to {s}", .{v.owner_name}));
-    try h.raw(">");
-    try h.text(v.owner_email);
-    try h.raw("</a>");
-    if (v.owner_gpg.len > 0) {
-        try h.raw(" (<a");
-        try h.attr("href", v.owner_gpg);
-        try h.raw(" rel=\"noopener noreferrer\">GPG</a>)");
-    }
-    try h.raw(".</p>\n<p>Please do not abuse a security bug beyond what is needed to report it.</p>\n</article>\n");
-    try pages.end(&h);
-    return h.finish();
+    var buf: [48]u8 = undefined;
+    const quota: ?[]const u8 = if (v.quota == 0) null else try format.formatBytes(&buf, v.quota);
+    return pages.render(arena, views.Faq, .{ try pages.shell(arena, ctx, "FAQ", v.signed), v, quota });
 }
 
 // ---- tests -----------------------------------------------------------------------------------
--- a/src/web/password_pages.zig
+++ b/src/web/password_pages.zig
@@ -1,9 +1,8 @@
-//! The pages of the password reset (2d spec, section 8). As in pages.zig, every value goes through
-//! `Html.text` / `Html.attr`.
+//! The pages of the password reset (2d spec, section 8). The markup is in views/password.zt.
 const std = @import("std");
-const Html = @import("html.zig").Html;
 const pages = @import("pages.zig");
 const captcha = @import("../captcha.zig");
+const views = @import("views/password.zig");
 
 pub const RequestView = struct {
     csrf: []const u8,
@@ -22,41 +21,11 @@
 };
 
 pub fn set(arena: std.mem.Allocator, ctx: pages.Ctx, v: SetView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "Reset Password", null);
-    try h.raw("<article>\n<h1>Reset Password</h1>\n");
-    if (v.message) |m| try pages.notice(&h, m);
-    try h.raw("<form method=\"post\"");
-    try pages.path(&h, ctx, "action", "/password/reset");
-    try h.raw(">\n<input type=\"hidden\" name=\"csrf\"");
-    try h.attr("value", v.csrf);
-    try h.raw(">\n<input type=\"hidden\" name=\"token\"");
-    try h.attr("value", v.token);
-    try h.raw(">\n<label>Password\n<input type=\"password\" name=\"password\" autocomplete=\"new-password\" required minlength=\"8\" autofocus></label>\n");
-    try h.raw("<label>Confirm Password\n<input type=\"password\" name=\"password_confirmation\" autocomplete=\"new-password\" required></label>\n");
-    try h.raw("<button type=\"submit\">Reset</button>\n</form>\n</article>\n");
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.Set, .{ try pages.shell(arena, ctx, "Reset Password", null), v });
 }
 
 pub fn request(arena: std.mem.Allocator, ctx: pages.Ctx, v: RequestView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "Reset Password", null);
-    try h.raw("<article>\n<h1>Reset Password</h1>\n");
-    if (v.message) |m| try pages.notice(&h, m);
-    try h.raw("<form method=\"post\"");
-    try pages.path(&h, ctx, "action", "/password/email");
-    try h.raw(">\n<input type=\"hidden\" name=\"csrf\"");
-    try h.attr("value", v.csrf);
-    try h.raw(">\n<label>Email\n<input type=\"email\" name=\"email\" autocomplete=\"username\" required autofocus");
-    try h.attr("value", v.email);
-    try h.raw("></label>\n");
-    if (v.captcha) |w| try captcha.widgetHtml(&h, w);
-    try h.raw("<button type=\"submit\">Send Reset Link</button>\n</form>\n<p><a");
-    try pages.path(&h, ctx, "href", "/login");
-    try h.raw(">Back to the login page</a></p>\n</article>\n");
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.Request, .{ try pages.shell(arena, ctx, "Reset Password", null), v });
 }
 
 test "the captcha widget: the class, the escaped site key, the provider's script, nothing inline" {
--- a/src/web/register_pages.zig
+++ b/src/web/register_pages.zig
@@ -1,9 +1,8 @@
-//! The registration page (2d spec, section 6). As in pages.zig, every value goes through
-//! `Html.text` / `Html.attr`.
+//! The registration page (2d spec, section 6). The markup is in views/register.zt.
 const std = @import("std");
-const Html = @import("html.zig").Html;
 const pages = @import("pages.zig");
 const captcha = @import("../captcha.zig");
+const views = @import("views/register.zig");
 
 pub const FormView = struct {
     csrf: []const u8,
@@ -18,31 +17,7 @@
 };
 
 pub fn form(arena: std.mem.Allocator, ctx: pages.Ctx, v: FormView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "Register", null);
-    try h.raw("<article>\n<h1>Register</h1>\n");
-    if (v.message) |m| try pages.notice(&h, m);
-    try h.raw("<form method=\"post\"");
-    try pages.path(&h, ctx, "action", "/register");
-    try h.raw(">\n<input type=\"hidden\" name=\"csrf\"");
-    try h.attr("value", v.csrf);
-    try h.raw(">\n<input type=\"hidden\" name=\"my_time\"");
-    try h.attr("value", v.my_time);
-    try h.raw(">\n<label>Name\n<input type=\"text\" name=\"name\" autocomplete=\"username\" required maxlength=\"255\" pattern=\"[A-Za-z0-9]+\" autofocus");
-    try h.attr("value", v.name);
-    try h.raw("></label>\n<label>Email\n<input type=\"email\" name=\"email\" autocomplete=\"email\" required maxlength=\"255\"");
-    try h.attr("value", v.email);
-    try h.raw("></label>\n<label>Password\n<input type=\"password\" name=\"password\" autocomplete=\"new-password\" required minlength=\"8\"></label>\n");
-    try h.raw("<label>Confirm Password\n<input type=\"password\" name=\"password_confirmation\" autocomplete=\"new-password\" required></label>\n");
-    // The honeypot: people never see it, and a program that fills in every field does.
-    try h.raw("<div class=\"hp\" aria-hidden=\"true\"><label>Leave this field empty\n");
-    try h.raw("<input type=\"text\" name=\"my_name\" tabindex=\"-1\" autocomplete=\"off\"></label></div>\n");
-    if (v.captcha) |w| try captcha.widgetHtml(&h, w);
-    try h.raw("<button type=\"submit\">Register</button>\n</form>\n<p><a");
-    try pages.path(&h, ctx, "href", "/login");
-    try h.raw(">Back to the login page</a></p>\n</article>\n");
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.Form, .{ try pages.shell(arena, ctx, "Register", null), v });
 }
 
 test "form: the values come back escaped, the passwords are not fields with a value" {
```

- [ ] **Step 5: `captcha.zig` から、HTML の組み立てを外す**

`captcha.zig` はテンプレートを import しない(`test-captcha` のモジュールに zt がないままでよい)。

```diff
--- a/src/captcha.zig
+++ b/src/captcha.zig
@@ -2,7 +2,6 @@
 //! is made by captcha/verify_curl.zig behind `Verify`, so this file and its tests need no libcurl.
 const std = @import("std");
 const Allocator = std.mem.Allocator;
-const Html = @import("web/html.zig").Html;
 
 const log = std.log.scoped(.captcha);
 
@@ -146,19 +145,6 @@
 /// What a page needs to draw the widget: the secret key is not part of it.
 pub const Widget = struct { provider: Provider, site_key: []const u8 };
 
-/// The widget and the provider's script (spec section 5.1): no inline script, no `style` attribute (the CSP forbids both).
-/// Without JavaScript there is no widget, and so no token: the `noscript` says why.
-pub fn widgetHtml(h: *Html, w: Widget) Allocator.Error!void {
-    const i = info(w.provider);
-    try h.raw("<div class=\"");
-    try h.raw(i.div_class);
-    try h.raw("\"");
-    try h.attr("data-sitekey", w.site_key);
-    try h.raw("></div>\n<script");
-    try h.attr("src", i.script);
-    try h.raw(" async defer></script>\n<noscript><p>Please turn on JavaScript to solve the captcha.</p></noscript>\n");
-}
-
 pub const Verdict = enum {
     /// The provider says the token is good.
     passed,
@@ -372,18 +358,6 @@
     try testing.expect(info(.hcaptcha).csp.style.len > 0 and info(.recaptcha).csp.style.len == 0 and info(.turnstile).csp.style.len == 0);
 }
 
-test "widgetHtml: the class, the escaped site key, the provider's script, nothing inline" {
-    var a = std.heap.ArenaAllocator.init(testing.allocator);
-    defer a.deinit();
-    var h = Html.init(a.allocator());
-    try widgetHtml(&h, .{ .provider = .turnstile, .site_key = "k\"><script>" });
-    const out = h.finish();
-    try testing.expect(std.mem.indexOf(u8, out, "<div class=\"cf-turnstile\" data-sitekey=\"k&quot;&gt;&lt;script&gt;\"></div>") != null);
-    try testing.expect(std.mem.indexOf(u8, out, "<script src=\"https://challenges.cloudflare.com/turnstile/v0/api.js\" async defer></script>") != null);
-    try testing.expect(std.mem.indexOf(u8, out, "<noscript><p>Please turn on JavaScript to solve the captcha.</p></noscript>") != null);
-    try testing.expect(std.mem.indexOf(u8, out, "style=") == null);
-}
-
 test "requestBody: encoded, remoteip when known, sitekey only for hCaptcha" {
     var a = std.heap.ArenaAllocator.init(testing.allocator);
     defer a.deinit();
```

- [ ] **Step 6: 通ることを確かめる**

Run: `zig build test -Dmariadb-include=/usr/include/mysql --summary all && scripts/test-captcha.sh start && zig build test-captcha -Dmariadb-include=/usr/include/mysql && scripts/test-captcha.sh stop && zig fmt --check src build.zig build.zig.zon`
Expected: `499/499 tests passed`。`test-captcha` は終了コード 0。

- [ ] **Step 7: コミット**

```bash
git add build.zig src/captcha.zig src/web/account_pages.zig src/web/password_pages.zig src/web/register_pages.zig src/web/account_ui.zig src/web/views/account.zt src/web/views/captcha.zt src/web/views/password.zt src/web/views/register.zt
git commit -m "feat: render the account, password and register pages with zt" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 3: アップロードの一覧、管理の画面、登録申請の画面

**Files:**
- Modify: `build.zig`、`src/web/uploads_pages.zig`、`src/web/admin_pages.zig`、`src/web/requests_pages.zig`
- Create: `src/web/views/uploads.zt`、`admin.zt`、`requests.zt`

**Interfaces:**
- Consumes: `pages.shell`、`pages.render`、`layout.Layout`、`layout.Notice`(Task 1)
- Produces(`views/uploads.zt`): `pub templ Table(ctx: pages.Ctx, v: uploads_pages.TableView)`、`pub templ Pagination(ctx: pages.Ctx, under: []const u8, page: u64, last_page: u64)`、`pub templ ConfirmForm(ctx: pages.Ctx, action: []const u8, csrf: []const u8, back: uploads_pages.Back)`
- Produces(`src/web/uploads_pages.zig`): `pub fn isImage(name: []const u8) bool`、`pub const to_my_uploads: Back`。`src/web/admin_pages.zig`: `pub fn banAction(banned: bool) []const u8`

- [ ] **Step 1: テストを直し、足す**

足す 2 行は、並んだボタンの間の空白を固定する(今も通る)。表とページ送りのテストは、テンプレートを描画する形にする。

```diff
--- a/src/web/uploads_pages.zig
+++ b/src/web/uploads_pages.zig
@@ -217,7 +217,7 @@
     try testing.expect(has(page, "<img loading=\"lazy\" alt=\"\" src=\"/z/u/uploads/5/thumbnail\">"));
     try testing.expect(!has(page, "src=\"/aB3.PNG\""));
     try testing.expect(has(page, "href=\"https://files.example.com/aB3.PNG\""));
-    try testing.expect(has(page, "&lt;img src=x&gt;&quot;&#39;.png"));
+    try testing.expect(has(page, "&lt;img src=x&gt;&quot;&#x27;.png"));
     try testing.expect(!has(page, "<img src=x"));
     try testing.expect(has(page, "1.5 KB") and has(page, ">12<") and has(page, "2026-12-20 21:00:00 JST"));
     try testing.expect(has(page, "action=\"/z/u/uploads/aB3.PNG/delete\""));
@@ -274,29 +274,21 @@
     const rows = [_]Row{.{ .id = 5, .name = "aB3.png", .original_name = "one.png", .size = "1 B", .views = 0, .uploaded = "-" }};
     const base: TableView = .{ .csrf = "TOKEN", .upload_url = "https://files.example.com/", .rows = &rows, .delete_under = "/a/users/8/uploads" };
 
-    var h = Html.init(a);
-    try table(&h, test_ctx, base);
-    const served = h.finish();
+    const served = try pages.render(a, views.Table, .{ test_ctx, base });
     try testing.expect(has(served, "action=\"/z/a/users/8/uploads/aB3.png/delete\""));
     try testing.expect(has(served, "src=\"/aB3.png\""));
     try testing.expect(!has(served, "/thumbnail"));
 
-    var h2 = Html.init(a);
     var hidden = base;
     hidden.served = false;
-    try table(&h2, test_ctx, hidden);
-    const unserved = h2.finish();
+    const unserved = try pages.render(a, views.Table, .{ test_ctx, hidden });
     try testing.expect(!has(unserved, "<img") and !has(unserved, "https://files.example.com/aB3.png"));
     try testing.expect(has(unserved, "one.png") and has(unserved, "/a/users/8/uploads/aB3.png/delete"));
 
-    var h3 = Html.init(a);
     var kept = base;
     kept.can_delete = false;
-    try table(&h3, test_ctx, kept);
-    try testing.expect(!has(h3.finish(), "<form"));
+    try testing.expect(!has(try pages.render(a, views.Table, .{ test_ctx, kept }), "<form"));
 
-    var h4 = Html.init(a);
-    try pagination(&h4, test_ctx, "/a/users", 2, 3);
-    const pager = h4.finish();
+    const pager = try pages.render(a, views.Pagination, .{ test_ctx, "/a/users", 2, 3 });
     try testing.expect(has(pager, "href=\"/z/a/users?page=1\"") and has(pager, "href=\"/z/a/users?page=3\""));
 }
--- a/src/web/admin_pages.zig
+++ b/src/web/admin_pages.zig
@@ -180,6 +180,7 @@
     try testing.expect(has(page, "u@example.com&quot;") and !has(page, "mailto:"));
     try testing.expect(has(page, "href=\"/z/a/users/8/uploads\""));
     try testing.expect(has(page, "action=\"/z/a/users/8/ban\"") and has(page, "href=\"/z/a/users/8/delete\""));
+    try testing.expect(has(page, "</form> <a role=\"button\" class=\"contrast\"")); // the two buttons stand apart
     try testing.expect(has(page, "action=\"/z/a/users/9/unban\"") and !has(page, "/a/users/9/ban\""));
     try testing.expect(!has(page, "/a/users/1/ban") and !has(page, "/a/users/1/delete"));
     try testing.expect(has(page, "href=\"/z/a/users?page=2\""));
--- a/src/web/requests_pages.zig
+++ b/src/web/requests_pages.zig
@@ -94,6 +94,8 @@
     try std.testing.expect(std.mem.indexOf(u8, html, "<table class=\"users requests\">") != null);
     try std.testing.expect(std.mem.indexOf(u8, html, "action=\"/z/a/users/8/accept\"") != null);
     try std.testing.expect(std.mem.indexOf(u8, html, "name=\"csrf\" value=\"TOKEN\"") != null);
+    // the two buttons stand apart
+    try std.testing.expect(std.mem.indexOf(u8, html, "</form> <a role=\"button\" class=\"contrast\"") != null);
     const ask = try confirmReject(a, ctx, .{ .signed = me, .id = 8, .name = "<i>n", .email = "u@example.com" });
     try std.testing.expect(std.mem.indexOf(u8, ask, "&lt;i&gt;n") != null);
     try std.testing.expect(std.mem.indexOf(u8, ask, "action=\"/z/a/users/8/reject\"") != null);
```

- [ ] **Step 2: 走らせて、落ちることを見る**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: コンパイルエラー(`use of undeclared identifier 'views'`)。`views` がまだ定義されていない。

- [ ] **Step 3: テンプレートを書く**

`src/web/views/uploads.zt`:

```zig
//! The upload list and the deletion confirmations. The Zig side is web/uploads_pages.zig; `Table`, `Pagination` and
//! `ConfirmForm` are used by the admin and request pages too.
const names = @import("../../names.zig");
const pages = @import("../pages.zig");
const uploads_pages = @import("../uploads_pages.zig");
const layout = @import("layout.zig");

pub templ Table(ctx: pages.Ctx, v: uploads_pages.TableView) {
    <div class="overflow-auto">
        <table class="uploads">
            <thead><tr><th>Preview</th><th>Name</th><th>Size</th><th>Views</th><th>Uploaded</th><th></th></tr></thead>
            <tbody>
                <!-- A name outside the allowlist (a row the server would not serve either) gets no link, no picture and
                     no button. -->
                for (v.rows) |r| {
                    @Line(ctx, v, r, names.isValidName(r.name))
                }
            </tbody>
        </table>
    </div>
}

templ Line(ctx: pages.Ctx, v: uploads_pages.TableView, r: uploads_pages.Row, usable: bool) {
    <tr>
        <td>
            if (usable and v.served and uploads_pages.isImage(r.name)) {
                <a href="{v.upload_url}{r.name}">
                    <!-- From this origin, whatever UPLOAD_URL says: the CSP allows images from 'self' only. -->
                    if (v.thumbnails) {
                        <img loading="lazy" alt="" src="{ctx.base}/u/uploads/{r.id}/thumbnail" />
                    } else {
                        <img loading="lazy" alt="" src="/{r.name}" />
                    }
                </a>
            }
        </td>
        <td class="name">
            if (usable and v.served) {
                <a href="{v.upload_url}{r.name}">{r.original_name}</a>
            } else {
                {r.original_name}
            }
        </td>
        <td>{r.size}</td>
        <td>{r.views}</td>
        <td>{r.uploaded}</td>
        <td>
            if (usable and v.can_delete) {
                <form method="post" action="{ctx.base}{v.delete_under}/{r.name}/delete"><input type="hidden" name="csrf" value={v.csrf} /><button type="submit" class="secondary">Delete</button></form>
            }
        </td>
    </tr>
}

/// Nothing when there is one page.
pub templ Pagination(ctx: pages.Ctx, under: []const u8, page: u64, last_page: u64) {
    if (last_page > 1) {
        <p class="pagination">
            if (page > 1) {
                <a href="{ctx.base}{under}?page={page - 1}">Previous</a>
            }
            <span>Page {page} of {last_page}</span>
            if (page < last_page) {
                <a href="{ctx.base}{under}?page={page + 1}">Next</a>
            }
        </p>
    }
}

/// The form that does it, and the way back.
pub templ ConfirmForm(ctx: pages.Ctx, action: []const u8, csrf: []const u8, back: uploads_pages.Back) {
    <form method="post" action="{ctx.base}{action}"><input type="hidden" name="csrf" value={csrf} /><button type="submit" class="contrast">Delete</button></form>
    <p><a href="{ctx.base}{back.path}">{back.label}</a></p>
}

pub templ List(shell: pages.Shell, v: uploads_pages.ListView) {
    @layout.Layout(shell) {
        <h1>My Uploads</h1>
        if (v.message) |m| {
            @layout.Notice(m)
        }
        if (v.rows.len == 0) {
            <p>No uploads found.</p>
        } else {
            <p><a role="button" class="secondary outline" href="{shell.ctx.base}/u/uploads/delete">Delete all uploads</a></p>
            @Table(shell.ctx, uploads_pages.TableView{ .csrf = v.signed.csrf, .upload_url = v.upload_url, .rows = v.rows, .thumbnails = true })
        }
        @Pagination(shell.ctx, "/u/uploads", v.page, v.last_page)
    }
}

pub templ ConfirmDelete(shell: pages.Shell, v: uploads_pages.ConfirmView, action: []const u8) {
    @layout.Layout(shell) {
        <article>
            <h1>Delete upload</h1>
            <p>Delete <strong>{v.original_name}</strong> ({v.name})? This cannot be undone.</p>
            @ConfirmForm(shell.ctx, action, v.signed.csrf, uploads_pages.to_my_uploads)
        </article>
    }
}

pub templ ConfirmDeleteAll(shell: pages.Shell, signed: pages.Signed) {
    @layout.Layout(shell) {
        <article>
            <h1>Delete all uploads</h1>
            <p>Delete all {signed.upload_count} uploads? This cannot be undone.</p>
            @ConfirmForm(shell.ctx, "/u/uploads/delete", signed.csrf, uploads_pages.to_my_uploads)
        </article>
    }
}
```

`src/web/views/admin.zt`:

```zig
//! The admin pages. The Zig side is web/admin_pages.zig.
const pages = @import("../pages.zig");
const admin_pages = @import("../admin_pages.zig");
const uploads_pages = @import("../uploads_pages.zig");
const layout = @import("layout.zig");
const uploads = @import("uploads.zig");

pub templ Users(shell: pages.Shell, v: admin_pages.UsersView) {
    @layout.Layout(shell) {
        <h1>Users</h1>
        if (v.message) |m| {
            @layout.Notice(m)
        }
        <div class="overflow-auto">
            <table class="users">
                <thead><tr><th>Name</th><th>Email</th><th>Registered</th><th>Uploads</th><th>Status</th><th></th></tr></thead>
                <tbody>
                    for (v.rows) |r| {
                        @UserLine(shell.ctx, v.signed.csrf, r)
                    }
                </tbody>
            </table>
        </div>
        @uploads.Pagination(shell.ctx, "/a/users", v.page, v.last_page)
    }
}

templ UserLine(ctx: pages.Ctx, csrf: []const u8, r: admin_pages.UserRow) {
    <tr>
        <td class="name"><a href="{ctx.base}/a/users/{r.id}/uploads">{r.name}</a></td>
        <td>{r.email}</td>
        <td>{r.registered}</td>
        <td>{r.usage}</td>
        <td>{if (r.admin) "Admin " else ""}{if (r.banned) "Banned" else ""}</td>
        <td>
            if (r.manageable) {
                <form method="post" action="{ctx.base}/a/users/{r.id}/{admin_pages.banAction(r.banned)}"><input type="hidden" name="csrf" value={csrf} /><button type="submit" class="secondary">{if (r.banned) "Unban" else "Ban"}</button></form>
                {" "}<a role="button" class="contrast" href="{ctx.base}/a/users/{r.id}/delete">Delete</a>
            }
        </td>
    </tr>
}

pub templ ConfirmUser(shell: pages.Shell, v: admin_pages.ConfirmUserView, action: []const u8) {
    @layout.Layout(shell) {
        <article>
            <h1>Delete user</h1>
            <p>Delete <strong>{v.name}</strong> ({v.email}) with all uploads: {v.usage}? This cannot be undone.</p>
            @uploads.ConfirmForm(shell.ctx, action, v.signed.csrf, uploads_pages.Back{ .path = "/a/users", .label = "Back to Users" })
        </article>
    }
}

pub templ UserUploads(shell: pages.Shell, v: admin_pages.UserUploadsView) {
    @layout.Layout(shell) {
        <h1>Uploads of {v.name}</h1>
        <p>Total: {v.usage} &middot; <a href="{shell.ctx.base}/a/users">Back to Users</a></p>
        if (v.message) |m| {
            @layout.Notice(m)
        }
        if (v.table.rows.len == 0) {
            <p>No uploads found.</p>
        } else {
            @uploads.Table(shell.ctx, v.table)
        }
        @uploads.Pagination(shell.ctx, v.table.delete_under, v.page, v.last_page)
    }
}

/// `under`: the path of the owner's upload list; the form posts to `action`.
pub templ ConfirmUpload(shell: pages.Shell, v: admin_pages.ConfirmUploadView, action: []const u8, under: []const u8) {
    @layout.Layout(shell) {
        <article>
            <h1>Delete upload</h1>
            <p>Delete <strong>{v.original_name}</strong> ({v.name}) of {v.owner}? This cannot be undone.</p>
            @uploads.ConfirmForm(shell.ctx, action, v.signed.csrf, uploads_pages.Back{ .path = under, .label = "Back to the list" })
        </article>
    }
}
```

`src/web/views/requests.zt`:

```zig
//! The pages of the account requests. The Zig side is web/requests_pages.zig.
const pages = @import("../pages.zig");
const requests_pages = @import("../requests_pages.zig");
const layout = @import("layout.zig");
const uploads = @import("uploads.zig");

pub templ List(shell: pages.Shell, v: requests_pages.ListView) {
    @layout.Layout(shell) {
        <h1>Account Requests</h1>
        if (v.message) |m| {
            @layout.Notice(m)
        }
        if (v.rows.len == 0) {
            <p>No pending requests.</p>
        } else {
            <div class="overflow-auto">
                <table class="users requests">
                    <thead><tr><th>Name</th><th>Email</th><th>Registered</th><th></th></tr></thead>
                    <tbody>
                        for (v.rows) |r| {
                            @Line(shell.ctx, v.signed.csrf, r)
                        }
                    </tbody>
                </table>
            </div>
        }
        @uploads.Pagination(shell.ctx, "/a/users/requests", v.page, v.last_page)
    }
}

templ Line(ctx: pages.Ctx, csrf: []const u8, r: requests_pages.Row) {
    <tr>
        <td class="name">{r.name}</td>
        <td>{r.email}</td>
        <td>{r.registered}</td>
        <td><form method="post" action="{ctx.base}/a/users/{r.id}/accept"><input type="hidden" name="csrf" value={csrf} /><button type="submit" class="secondary">Accept</button></form>{" "}<a role="button" class="contrast" href="{ctx.base}/a/users/{r.id}/reject">Reject</a></td>
    </tr>
}

pub templ ConfirmReject(shell: pages.Shell, v: requests_pages.ConfirmView) {
    @layout.Layout(shell) {
        <article>
            <h1>Reject request</h1>
            <p>Reject the request of <strong>{v.name}</strong> ({v.email})? The account is deleted, and the person is told by mail. This cannot be undone.</p>
            <form method="post" action="{shell.ctx.base}/a/users/{v.id}/reject"><input type="hidden" name="csrf" value={v.signed.csrf} /><button type="submit" class="contrast">Reject</button></form>
            <p><a href="{shell.ctx.base}/a/users/requests">Back to Requests</a></p>
        </article>
    }
}
```

- [ ] **Step 4: ビルドの一覧に足し、画面の関数を描画にする**

```diff
--- a/build.zig
+++ b/build.zig
@@ -83,11 +83,14 @@
     const zt_module = zt_dep.module("zt");
     const templates = zt.addTemplates(b, zt_dep, &.{
         b.path("src/web/views/account.zt"),
+        b.path("src/web/views/admin.zt"),
         b.path("src/web/views/captcha.zt"),
         b.path("src/web/views/layout.zt"),
         b.path("src/web/views/pages.zt"),
         b.path("src/web/views/password.zt"),
         b.path("src/web/views/register.zt"),
+        b.path("src/web/views/requests.zt"),
+        b.path("src/web/views/uploads.zt"),
     });
 
     const worker = b.addExecutable(.{
--- a/src/web/uploads_pages.zig
+++ b/src/web/uploads_pages.zig
@@ -1,8 +1,8 @@
-//! The upload list and the deletion confirmations (2b spec, sections 4 and 5).
+//! The upload list and the deletion confirmations (2b spec, sections 4 and 5). The markup is in views/uploads.zt.
 const std = @import("std");
 const names = @import("../names.zig");
 const pages = @import("pages.zig");
-const Html = @import("html.zig").Html;
+const views = @import("views/uploads.zig");
 
 pub const Row = struct {
     /// The number of the upload: the thumbnail is asked for by it.
@@ -25,7 +25,7 @@
 };
 
 /// Shown as a picture in the list. By the extension only; the browser decides what it can draw.
-fn isImage(name: []const u8) bool {
+pub fn isImage(name: []const u8) bool {
     const ext = names.extensionOf(name);
     for ([_][]const u8{ "jpg", "jpeg", "png", "gif", "webp" }) |e| {
         if (std.ascii.eqlIgnoreCase(ext, e)) return true;
@@ -33,18 +33,6 @@
     return false;
 }
 
-fn number(h: *Html, n: u64) pages.Error!void {
-    try h.text(try std.fmt.allocPrint(h.arena, "{d}", .{n}));
-}
-
-fn pageLink(h: *Html, ctx: pages.Ctx, under: []const u8, page: u64, label: []const u8) pages.Error!void {
-    try h.raw("<a");
-    try pages.path(h, ctx, "href", try std.fmt.allocPrint(h.arena, "{s}?page={d}", .{ under, page }));
-    try h.raw(">");
-    try h.text(label);
-    try h.raw("</a>");
-}
-
 pub const TableView = struct {
     csrf: []const u8,
     /// `UPLOAD_URL`, with its trailing slash.
@@ -60,89 +48,8 @@
     thumbnails: bool = false,
 };
 
-/// One line of the table. A name outside the allowlist (a row the server would not serve either)
-/// gets no link, no picture and no button.
-fn listRow(h: *Html, ctx: pages.Ctx, v: TableView, r: Row) pages.Error!void {
-    const usable = names.isValidName(r.name);
-    const linked = usable and v.served;
-    const url = try std.fmt.allocPrint(h.arena, "{s}{s}", .{ v.upload_url, r.name });
-    try h.raw("<tr><td>");
-    if (linked and isImage(r.name)) {
-        try h.raw("<a");
-        try h.attr("href", url);
-        // From this origin, whatever UPLOAD_URL says: the CSP allows images from 'self' only.
-        try h.raw("><img loading=\"lazy\" alt=\"\"");
-        if (v.thumbnails) {
-            try pages.path(h, ctx, "src", try std.fmt.allocPrint(h.arena, "/u/uploads/{d}/thumbnail", .{r.id}));
-        } else {
-            try h.attr("src", try std.fmt.allocPrint(h.arena, "/{s}", .{r.name}));
-        }
-        try h.raw("></a>");
-    }
-    try h.raw("</td><td class=\"name\">");
-    if (linked) {
-        try h.raw("<a");
-        try h.attr("href", url);
-        try h.raw(">");
-        try h.text(r.original_name);
-        try h.raw("</a>");
-    } else {
-        try h.text(r.original_name);
-    }
-    try h.raw("</td><td>");
-    try h.text(r.size);
-    try h.raw("</td><td>");
-    try number(h, r.views);
-    try h.raw("</td><td>");
-    try h.text(r.uploaded);
-    try h.raw("</td><td>");
-    if (usable and v.can_delete) {
-        try h.raw("<form method=\"post\"");
-        try pages.path(h, ctx, "action", try std.fmt.allocPrint(h.arena, "{s}/{s}/delete", .{ v.delete_under, r.name }));
-        try h.raw("><input type=\"hidden\" name=\"csrf\"");
-        try h.attr("value", v.csrf);
-        try h.raw("><button type=\"submit\" class=\"secondary\">Delete</button></form>");
-    }
-    try h.raw("</td></tr>\n");
-}
-
-pub fn table(h: *Html, ctx: pages.Ctx, v: TableView) pages.Error!void {
-    try h.raw("<div class=\"overflow-auto\"><table class=\"uploads\">\n");
-    try h.raw("<thead><tr><th>Preview</th><th>Name</th><th>Size</th><th>Views</th><th>Uploaded</th><th></th></tr></thead>\n<tbody>\n");
-    for (v.rows) |r| try listRow(h, ctx, v, r);
-    try h.raw("</tbody>\n</table></div>\n");
-}
-
-/// Nothing when there is one page.
-pub fn pagination(h: *Html, ctx: pages.Ctx, under: []const u8, page: u64, last_page: u64) pages.Error!void {
-    if (last_page <= 1) return;
-    try h.raw("<p class=\"pagination\">");
-    if (page > 1) try pageLink(h, ctx, under, page - 1, "Previous");
-    try h.raw("<span>Page ");
-    try number(h, page);
-    try h.raw(" of ");
-    try number(h, last_page);
-    try h.raw("</span>");
-    if (page < last_page) try pageLink(h, ctx, under, page + 1, "Next");
-    try h.raw("</p>\n");
-}
-
 pub fn list(arena: std.mem.Allocator, ctx: pages.Ctx, v: ListView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "My Uploads", v.signed);
-    try h.raw("<h1>My Uploads</h1>\n");
-    if (v.message) |m| try pages.notice(&h, m);
-    if (v.rows.len == 0) {
-        try h.raw("<p>No uploads found.</p>\n");
-    } else {
-        try h.raw("<p><a role=\"button\" class=\"secondary outline\"");
-        try pages.path(&h, ctx, "href", "/u/uploads/delete");
-        try h.raw(">Delete all uploads</a></p>\n");
-        try table(&h, ctx, .{ .csrf = v.signed.csrf, .upload_url = v.upload_url, .rows = v.rows, .thumbnails = true });
-    }
-    try pagination(&h, ctx, "/u/uploads", v.page, v.last_page);
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.List, .{ try pages.shell(arena, ctx, "My Uploads", v.signed), v });
 }
 
 pub const ConfirmView = struct {
@@ -153,46 +60,16 @@
 
 pub const Back = struct { path: []const u8, label: []const u8 };
 
-const to_my_uploads: Back = .{ .path = "/u/uploads", .label = "Back to My Uploads" };
-
-/// The form that does it, and the way back.
-pub fn confirmForm(h: *Html, ctx: pages.Ctx, action: []const u8, csrf: []const u8, back: Back) pages.Error!void {
-    try h.raw("<form method=\"post\"");
-    try pages.path(h, ctx, "action", action);
-    try h.raw("><input type=\"hidden\" name=\"csrf\"");
-    try h.attr("value", csrf);
-    try h.raw("><button type=\"submit\" class=\"contrast\">Delete</button></form>\n<p><a");
-    try pages.path(h, ctx, "href", back.path);
-    try h.raw(">");
-    try h.text(back.label);
-    try h.raw("</a></p>\n");
-}
+pub const to_my_uploads: Back = .{ .path = "/u/uploads", .label = "Back to My Uploads" };
 
 /// `name` satisfies names.isValidName (the handler checked).
 pub fn confirmDelete(arena: std.mem.Allocator, ctx: pages.Ctx, v: ConfirmView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "Delete upload", v.signed);
-    try h.raw("<article>\n<h1>Delete upload</h1>\n<p>Delete <strong>");
-    try h.text(v.original_name);
-    try h.raw("</strong> (");
-    try h.text(v.name);
-    try h.raw(")? This cannot be undone.</p>\n");
-    try confirmForm(&h, ctx, try std.fmt.allocPrint(arena, "/u/uploads/{s}/delete", .{v.name}), v.signed.csrf, to_my_uploads);
-    try h.raw("</article>\n");
-    try pages.end(&h);
-    return h.finish();
+    const action = try std.fmt.allocPrint(arena, "/u/uploads/{s}/delete", .{v.name});
+    return pages.render(arena, views.ConfirmDelete, .{ try pages.shell(arena, ctx, "Delete upload", v.signed), v, action });
 }
 
 pub fn confirmDeleteAll(arena: std.mem.Allocator, ctx: pages.Ctx, signed: pages.Signed) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "Delete all uploads", signed);
-    try h.raw("<article>\n<h1>Delete all uploads</h1>\n<p>Delete all ");
-    try number(&h, signed.upload_count);
-    try h.raw(" uploads? This cannot be undone.</p>\n");
-    try confirmForm(&h, ctx, "/u/uploads/delete", signed.csrf, to_my_uploads);
-    try h.raw("</article>\n");
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.ConfirmDeleteAll, .{ try pages.shell(arena, ctx, "Delete all uploads", signed), signed });
 }
 
 // ---- tests -----------------------------------------------------------------------------------
--- a/src/web/admin_pages.zig
+++ b/src/web/admin_pages.zig
@@ -1,8 +1,8 @@
-//! The admin pages (2c spec, section 5).
+//! The admin pages (2c spec, section 5). The markup is in views/admin.zt.
 const std = @import("std");
 const pages = @import("pages.zig");
 const uploads_pages = @import("uploads_pages.zig");
-const Html = @import("html.zig").Html;
+const views = @import("views/admin.zig");
 
 pub const UserRow = struct {
     id: u64,
@@ -25,51 +25,17 @@
     last_page: u64,
 };
 
-fn userPath(h: *Html, id: u64, rest: []const u8) pages.Error![]const u8 {
-    return std.fmt.allocPrint(h.arena, "/a/users/{d}{s}", .{ id, rest });
+fn userPath(arena: std.mem.Allocator, id: u64, rest: []const u8) pages.Error![]const u8 {
+    return std.fmt.allocPrint(arena, "/a/users/{d}{s}", .{ id, rest });
 }
 
-fn userRow(h: *Html, ctx: pages.Ctx, csrf: []const u8, r: UserRow) pages.Error!void {
-    try h.raw("<tr><td class=\"name\"><a");
-    try pages.path(h, ctx, "href", try userPath(h, r.id, "/uploads"));
-    try h.raw(">");
-    try h.text(r.name);
-    try h.raw("</a></td><td>");
-    try h.text(r.email);
-    try h.raw("</td><td>");
-    try h.text(r.registered);
-    try h.raw("</td><td>");
-    try h.text(r.usage);
-    try h.raw("</td><td>");
-    if (r.admin) try h.raw("Admin ");
-    if (r.banned) try h.raw("Banned");
-    try h.raw("</td><td>");
-    if (r.manageable) {
-        try h.raw("<form method=\"post\"");
-        try pages.path(h, ctx, "action", try userPath(h, r.id, if (r.banned) "/unban" else "/ban"));
-        try h.raw("><input type=\"hidden\" name=\"csrf\"");
-        try h.attr("value", csrf);
-        try h.raw("><button type=\"submit\" class=\"secondary\">");
-        try h.raw(if (r.banned) "Unban" else "Ban");
-        try h.raw("</button></form> <a role=\"button\" class=\"contrast\"");
-        try pages.path(h, ctx, "href", try userPath(h, r.id, "/delete"));
-        try h.raw(">Delete</a>");
-    }
-    try h.raw("</td></tr>\n");
+/// The last segment of the ban button's address.
+pub fn banAction(banned: bool) []const u8 {
+    return if (banned) "unban" else "ban";
 }
 
 pub fn users(arena: std.mem.Allocator, ctx: pages.Ctx, v: UsersView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "Users", v.signed);
-    try h.raw("<h1>Users</h1>\n");
-    if (v.message) |m| try pages.notice(&h, m);
-    try h.raw("<div class=\"overflow-auto\"><table class=\"users\">\n");
-    try h.raw("<thead><tr><th>Name</th><th>Email</th><th>Registered</th><th>Uploads</th><th>Status</th><th></th></tr></thead>\n<tbody>\n");
-    for (v.rows) |r| try userRow(&h, ctx, v.signed.csrf, r);
-    try h.raw("</tbody>\n</table></div>\n");
-    try uploads_pages.pagination(&h, ctx, "/a/users", v.page, v.last_page);
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.Users, .{ try pages.shell(arena, ctx, "Users", v.signed), v });
 }
 
 pub const ConfirmUserView = struct {
@@ -81,19 +47,7 @@
 };
 
 pub fn confirmDeleteUser(arena: std.mem.Allocator, ctx: pages.Ctx, v: ConfirmUserView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "Delete user", v.signed);
-    try h.raw("<article>\n<h1>Delete user</h1>\n<p>Delete <strong>");
-    try h.text(v.name);
-    try h.raw("</strong> (");
-    try h.text(v.email);
-    try h.raw(") with all uploads: ");
-    try h.text(v.usage);
-    try h.raw("? This cannot be undone.</p>\n");
-    try uploads_pages.confirmForm(&h, ctx, try userPath(&h, v.id, "/delete"), v.signed.csrf, .{ .path = "/a/users", .label = "Back to Users" });
-    try h.raw("</article>\n");
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.ConfirmUser, .{ try pages.shell(arena, ctx, "Delete user", v.signed), v, try userPath(arena, v.id, "/delete") });
 }
 
 pub const UserUploadsView = struct {
@@ -108,24 +62,7 @@
 };
 
 pub fn userUploads(arena: std.mem.Allocator, ctx: pages.Ctx, v: UserUploadsView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "User uploads", v.signed);
-    try h.raw("<h1>Uploads of ");
-    try h.text(v.name);
-    try h.raw("</h1>\n<p>Total: ");
-    try h.text(v.usage);
-    try h.raw(" &middot; <a");
-    try pages.path(&h, ctx, "href", "/a/users");
-    try h.raw(">Back to Users</a></p>\n");
-    if (v.message) |m| try pages.notice(&h, m);
-    if (v.table.rows.len == 0) {
-        try h.raw("<p>No uploads found.</p>\n");
-    } else {
-        try uploads_pages.table(&h, ctx, v.table);
-    }
-    try uploads_pages.pagination(&h, ctx, v.table.delete_under, v.page, v.last_page);
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.UserUploads, .{ try pages.shell(arena, ctx, "User uploads", v.signed), v });
 }
 
 pub const ConfirmUploadView = struct {
@@ -139,20 +76,9 @@
 };
 
 pub fn confirmDeleteUpload(arena: std.mem.Allocator, ctx: pages.Ctx, v: ConfirmUploadView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "Delete upload", v.signed);
-    try h.raw("<article>\n<h1>Delete upload</h1>\n<p>Delete <strong>");
-    try h.text(v.original_name);
-    try h.raw("</strong> (");
-    try h.text(v.name);
-    try h.raw(") of ");
-    try h.text(v.owner);
-    try h.raw("? This cannot be undone.</p>\n");
-    const under = try userPath(&h, v.id, "/uploads");
-    try uploads_pages.confirmForm(&h, ctx, try std.fmt.allocPrint(arena, "{s}/{s}/delete", .{ under, v.name }), v.signed.csrf, .{ .path = under, .label = "Back to the list" });
-    try h.raw("</article>\n");
-    try pages.end(&h);
-    return h.finish();
+    const under = try userPath(arena, v.id, "/uploads");
+    const action = try std.fmt.allocPrint(arena, "{s}/{s}/delete", .{ under, v.name });
+    return pages.render(arena, views.ConfirmUpload, .{ try pages.shell(arena, ctx, "Delete upload", v.signed), v, action, under });
 }
 
 // ---- tests -----------------------------------------------------------------------------------
--- a/src/web/requests_pages.zig
+++ b/src/web/requests_pages.zig
@@ -1,9 +1,7 @@
-//! The pages of the account requests (2d spec, section 9). As in pages.zig, every value goes
-//! through `Html.text` / `Html.attr`.
+//! The pages of the account requests (2d spec, section 9). The markup is in views/requests.zt.
 const std = @import("std");
-const Html = @import("html.zig").Html;
 const pages = @import("pages.zig");
-const uploads_pages = @import("uploads_pages.zig");
+const views = @import("views/requests.zig");
 
 pub const Row = struct {
     id: u64,
@@ -20,40 +18,8 @@
     last_page: u64,
 };
 
-fn userPath(h: *Html, id: u64, rest: []const u8) pages.Error![]const u8 {
-    return std.fmt.allocPrint(h.arena, "/a/users/{d}{s}", .{ id, rest });
-}
-
 pub fn list(arena: std.mem.Allocator, ctx: pages.Ctx, v: ListView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "Account Requests", v.signed);
-    try h.raw("<h1>Account Requests</h1>\n");
-    if (v.message) |m| try pages.notice(&h, m);
-    if (v.rows.len == 0) {
-        try h.raw("<p>No pending requests.</p>\n");
-    } else {
-        try h.raw("<div class=\"overflow-auto\"><table class=\"users requests\">\n");
-        try h.raw("<thead><tr><th>Name</th><th>Email</th><th>Registered</th><th></th></tr></thead>\n<tbody>\n");
-        for (v.rows) |r| {
-            try h.raw("<tr><td class=\"name\">");
-            try h.text(r.name);
-            try h.raw("</td><td>");
-            try h.text(r.email);
-            try h.raw("</td><td>");
-            try h.text(r.registered);
-            try h.raw("</td><td><form method=\"post\"");
-            try pages.path(&h, ctx, "action", try userPath(&h, r.id, "/accept"));
-            try h.raw("><input type=\"hidden\" name=\"csrf\"");
-            try h.attr("value", v.signed.csrf);
-            try h.raw("><button type=\"submit\" class=\"secondary\">Accept</button></form> <a role=\"button\" class=\"contrast\"");
-            try pages.path(&h, ctx, "href", try userPath(&h, r.id, "/reject"));
-            try h.raw(">Reject</a></td></tr>\n");
-        }
-        try h.raw("</tbody>\n</table></div>\n");
-    }
-    try uploads_pages.pagination(&h, ctx, "/a/users/requests", v.page, v.last_page);
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.List, .{ try pages.shell(arena, ctx, "Account Requests", v.signed), v });
 }
 
 pub const ConfirmView = struct {
@@ -64,21 +30,7 @@
 };
 
 pub fn confirmReject(arena: std.mem.Allocator, ctx: pages.Ctx, v: ConfirmView) pages.Error![]const u8 {
-    var h = Html.init(arena);
-    try pages.begin(&h, ctx, "Reject request", v.signed);
-    try h.raw("<article>\n<h1>Reject request</h1>\n<p>Reject the request of <strong>");
-    try h.text(v.name);
-    try h.raw("</strong> (");
-    try h.text(v.email);
-    try h.raw(")? The account is deleted, and the person is told by mail. This cannot be undone.</p>\n<form method=\"post\"");
-    try pages.path(&h, ctx, "action", try userPath(&h, v.id, "/reject"));
-    try h.raw("><input type=\"hidden\" name=\"csrf\"");
-    try h.attr("value", v.signed.csrf);
-    try h.raw("><button type=\"submit\" class=\"contrast\">Reject</button></form>\n<p><a");
-    try pages.path(&h, ctx, "href", "/a/users/requests");
-    try h.raw(">Back to Requests</a></p>\n</article>\n");
-    try pages.end(&h);
-    return h.finish();
+    return pages.render(arena, views.ConfirmReject, .{ try pages.shell(arena, ctx, "Reject request", v.signed), v });
 }
 
 test "the pages escape what they show, and the forms post below the prefix" {
```

- [ ] **Step 5: 通ることを確かめる**

Run: `zig build test -Dmariadb-include=/usr/include/mysql --summary all && zig fmt --check src build.zig build.zig.zon`
Expected: `499/499 tests passed`

- [ ] **Step 6: コミット**

```bash
git add build.zig src/web/uploads_pages.zig src/web/admin_pages.zig src/web/requests_pages.zig src/web/views/uploads.zt src/web/views/admin.zt src/web/views/requests.zt
git commit -m "feat: render the upload, admin and request pages with zt" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 4: `html.zig` を消し、決まりをテストで固定し、出力を比べる

**Files:**
- Modify: `src/web/pages.zig`、`src/all_tests.zig`
- Delete: `src/web/html.zig`

**Interfaces:**
- Consumes: Task 1〜3 のすべての画面

- [ ] **Step 1: 決まりのテストを足し、使わなくなった部品を消す**

```diff
--- a/src/web/pages.zig
+++ b/src/web/pages.zig
@@ -1,9 +1,8 @@
-//! The pages of the UI (2a spec, section 9). English, like the original uPste. Every value goes
-//! through `Html.text` / `Html.attr`; `Html.raw` only receives literals. No page has an inline
-//! script or style: the Content-Security-Policy forbids both.
+//! The pages of the UI (2a spec, section 9). English, like the original uPste. The markup is in
+//! `views/*.zt` (web framework spec, section 7), which escapes every value it shows. No page has an
+//! inline script or style: the Content-Security-Policy forbids both.
 const std = @import("std");
 const format = @import("../format.zig");
-const Html = @import("html.zig").Html;
 const views = @import("views/pages.zig");
 
 pub const Ctx = struct {
@@ -85,84 +84,6 @@
     return out.written();
 }
 
-pub fn path(h: *Html, ctx: Ctx, name: []const u8, suffix: []const u8) !void {
-    try h.attr(name, try std.fmt.allocPrint(h.arena, "{s}{s}", .{ ctx.base, suffix }));
-}
-
-/// `signed` non-null: the header carries the links, the usage and the logout form.
-pub fn begin(h: *Html, ctx: Ctx, title: []const u8, signed: ?Signed) Error!void {
-    try h.raw("<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n");
-    try h.raw("<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>");
-    try h.text(title);
-    try h.raw(" - ");
-    try h.text(ctx.site_name);
-    try h.raw("</title>\n<link rel=\"stylesheet\"");
-    try path(h, ctx, "href", "/assets/pico.min.css");
-    try h.raw(">\n<link rel=\"stylesheet\"");
-    try path(h, ctx, "href", "/assets/app.css");
-    try h.raw(">\n<link rel=\"icon\" type=\"image/svg+xml\"");
-    try path(h, ctx, "href", "/assets/favicon.svg");
-    try h.raw(">\n</head>\n<body>\n<header class=\"container site\"><strong>");
-    const s = signed orelse {
-        try h.text(ctx.site_name);
-        try h.raw("</strong></header>\n<main class=\"container\">\n");
-        return;
-    };
-    try h.raw("<a");
-    try path(h, ctx, "href", "/");
-    try h.raw(">");
-    try h.text(ctx.site_name);
-    try h.raw("</a></strong>\n<nav class=\"site-nav\">");
-    const links = [_]struct { []const u8, []const u8 }{
-        .{ "/u/uploads", "My Uploads" },
-        .{ "/u/resources", "Resources" },
-        .{ "/u/faq", "FAQ" },
-        .{ "/u/preferences", "Preferences" },
-    };
-    for (links) |link| {
-        try h.raw("<a");
-        try path(h, ctx, "href", link[0]);
-        try h.raw(">");
-        try h.text(link[1]);
-        try h.raw("</a>");
-    }
-    if (s.admin) {
-        try h.raw("<a");
-        try path(h, ctx, "href", "/a/users");
-        try h.raw(">Admin</a>");
-        if (s.pending) |n| {
-            try h.raw("<a");
-            try path(h, ctx, "href", "/a/users/requests");
-            try h.raw(">");
-            try h.text(try std.fmt.allocPrint(h.arena, "Requests ({d})", .{n}));
-            try h.raw("</a>");
-        }
-    }
-    var used: [48]u8 = undefined;
-    try h.raw("</nav>\n<span class=\"usage\">Uploads: ");
-    try h.text(try std.fmt.allocPrint(h.arena, "{d} ({s}", .{ s.upload_count, try format.formatBytes(&used, s.upload_bytes) }));
-    if (s.quota) |quota| {
-        var limit: [48]u8 = undefined;
-        try h.raw(" / ");
-        try h.text(try format.formatBytes(&limit, quota));
-    }
-    try h.raw(")</span>\n<form method=\"post\"");
-    try path(h, ctx, "action", "/logout");
-    try h.raw("><input type=\"hidden\" name=\"csrf\"");
-    try h.attr("value", s.csrf);
-    try h.raw("><button type=\"submit\" class=\"secondary\">Logout</button></form></header>\n<main class=\"container\">\n");
-}
-
-pub fn end(h: *Html) !void {
-    try h.raw("</main>\n</body>\n</html>\n");
-}
-
-pub fn notice(h: *Html, m: Message) !void {
-    try h.raw(if (m.is_error) "<p class=\"notice-error\" role=\"alert\">" else "<p class=\"notice-info\" role=\"status\">");
-    try h.text(m.text);
-    try h.raw("</p>\n");
-}
-
 /// The message a redirect asks for (`?done=`). A fixed list: nothing from the query is printed.
 pub fn doneMessage(code: ?[]const u8) ?Message {
     const c = code orelse return null;
@@ -305,3 +226,34 @@
     try std.testing.expect(contains(page, "bad &lt;form&gt; here"));
     try std.testing.expect(contains(page, "href=\"/login\""));
 }
+
+// The templates write `{expr}` escaped. The ways around that are not used; a page that needs one says so here.
+// And inside markup `//` is not a comment, zt would show it on the page: comments there are `<!-- -->`.
+test "templates: no raw output, no unchecked URL, no inline style" {
+    const io = std.testing.io;
+    var dir = try std.Io.Dir.cwd().openDir(io, "src/web/views", .{ .iterate = true });
+    defer dir.close(io);
+    var it = dir.iterate();
+    var seen: usize = 0;
+    while (try it.next(io)) |entry| {
+        if (!std.mem.endsWith(u8, entry.name, ".zt")) continue;
+        seen += 1;
+        const text = try dir.readFileAlloc(io, entry.name, std.testing.allocator, .limited(64 * 1024));
+        defer std.testing.allocator.free(text);
+        for ([_][]const u8{ "{!", "zt.Url", "formatHtml", "<style", "style=" }) |banned| {
+            std.testing.expect(!contains(text, banned)) catch |err| {
+                std.debug.print("{s} contains {s}\n", .{ entry.name, banned });
+                return err;
+            };
+        }
+        var lines = std.mem.splitScalar(u8, text, '\n');
+        while (lines.next()) |line| {
+            const indented = line.len > 0 and line[0] == ' ';
+            std.testing.expect(!indented or !std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//")) catch |err| {
+                std.debug.print("{s} has `//` in an indented line: {s}\n", .{ entry.name, line });
+                return err;
+            };
+        }
+    }
+    try std.testing.expectEqual(9, seen);
+}
--- a/src/all_tests.zig
+++ b/src/all_tests.zig
@@ -36,7 +36,6 @@
     _ = @import("web/assets.zig");
     _ = @import("web/csrf.zig");
     _ = @import("web/forms.zig");
-    _ = @import("web/html.zig");
     _ = @import("web/pages.zig");
     _ = @import("web/password.zig");
     _ = @import("web/password_pages.zig");
```

Run: `git rm -q src/web/html.zig`

- [ ] **Step 2: テストが違反を見つけることを確かめる**

`src/web/views/layout.zt` の `<p class="notice-info" role="status">{m.text}</p>` を、一時的に `{!m.text}` にする。

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: FAIL。`layout.zt contains {!` と出て、「templates: no raw output, no unchecked URL, no inline style」だけが落ちる。

- [ ] **Step 3: 戻して、通ることを確かめる**

Run: `git checkout -- src/web/views/layout.zt && zig build test -Dmariadb-include=/usr/include/mysql --summary all && zig fmt --check src build.zig build.zig.zon && ! grep -rn 'html\.zig\|Html\.init\|pages\.begin' src`
Expected: `496/496 tests passed`。`grep` は何も出さない。

- [ ] **Step 4: 書き換えの前後で、全画面の出力を比べる**

使い捨ての 2 つの木(`main` と今の `HEAD`)で、全画面を、引用符や `<` を含む値で書き出して比べる。2 つの道具は、この計画の作業場所 `.superpowers/sdd/2026-12-26-zup-web-framework-zt/` に置き、コミットしない。

`dump.zig`:

```zig
//! Writes every page with inputs that reach every branch, to compare the output before and after zt.
const std = @import("std");
const pages = @import("web/pages.zig");
const account = @import("web/account_pages.zig");
const password = @import("web/password_pages.zig");
const register = @import("web/register_pages.zig");
const requests = @import("web/requests_pages.zig");
const admin = @import("web/admin_pages.zig");
const uploads = @import("web/uploads_pages.zig");

const bad = "a\"b'c<d>&e";
const captcha = @import("captcha.zig");

test "dump pages" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    const ctxs = [_]pages.Ctx{ .{ .site_name = "uPste", .base = "" }, .{ .site_name = bad, .base = "/z" } };
    const signeds = [_]pages.Signed{
        .{ .csrf = "T" },
        .{ .csrf = bad, .upload_count = 3, .upload_bytes = 12345, .quota = 100_000_000, .admin = true },
        .{ .csrf = "T", .admin = true, .pending = 2 },
    };
    const msgs = [_]?pages.Message{ null, .{ .is_error = true, .text = bad }, .{ .is_error = false, .text = "done" } };
    const up_rows = [_]uploads.Row{
        .{ .id = 5, .name = "aB3.PNG", .original_name = bad, .size = "1.5 KB", .views = 12, .uploaded = "2026-12-20" },
        .{ .id = 2, .name = "a.svg", .original_name = "drawing.svg", .size = "1 B", .views = 0, .uploaded = "-" },
        .{ .id = 3, .name = "../x.png", .original_name = "legacy.png", .size = "1 B", .views = 0, .uploaded = "-" },
    };
    const user_rows = [_]admin.UserRow{
        .{ .id = 8, .name = bad, .email = bad, .registered = "-", .usage = "2 (30 B)", .admin = false, .banned = false, .manageable = true },
        .{ .id = 9, .name = "banned", .email = "b@example.com", .registered = "-", .usage = "0 (0 B)", .admin = false, .banned = true, .manageable = true },
        .{ .id = 1, .name = "owner", .email = "o@example.com", .registered = "-", .usage = "0 (0 B)", .admin = true, .banned = true, .manageable = false },
    };
    const add = struct {
        fn f(al: std.mem.Allocator, o: *std.ArrayList(u8), name: []const u8, page: []const u8) !void {
            try o.appendSlice(al, "\n=== ");
            try o.appendSlice(al, name);
            try o.appendSlice(al, "\n");
            try o.appendSlice(al, page);
        }
    }.f;
    for (ctxs) |ctx| {
        for (msgs) |m| {
            try add(a, &out, "login", try pages.login(a, ctx, .{ .csrf = bad, .email = bad, .message = m }));
            try add(a, &out, "login-local", try pages.login(a, ctx, .{ .csrf = "T", .message = m, .local_reset = true, .local_register = true }));
            try add(a, &out, "password-set", try password.set(a, ctx, .{ .csrf = bad, .token = bad, .message = m }));
            try add(a, &out, "password-request", try password.request(a, ctx, .{ .csrf = "T", .email = bad, .message = m }));
            try add(a, &out, "register", try register.form(a, ctx, .{ .csrf = bad, .my_time = bad, .name = bad, .email = bad, .message = m }));
        }
        for ([_]captcha.Provider{ .recaptcha, .turnstile, .hcaptcha }) |p| {
            try add(a, &out, "captcha-request", try password.request(a, ctx, .{ .csrf = "T", .captcha = .{ .provider = p, .site_key = bad } }));
            try add(a, &out, "captcha-register", try register.form(a, ctx, .{ .csrf = "T", .my_time = "1.a", .captcha = .{ .provider = p, .site_key = bad } }));
        }
        try add(a, &out, "problem", try pages.problem(a, ctx, bad, bad));
        for (signeds) |s| {
            for (msgs) |m| {
                try add(a, &out, "account", try pages.account(a, ctx, .{ .signed = s, .user_name = bad, .api_key = bad, .max_upload_bytes = 20_000_000, .owner_name = bad, .owner_email = "o'w@example.com", .api_url = "https://files.example.com/api/upload", .message = m }));
                try add(a, &out, "preferences", try account.preferences(a, ctx, .{ .signed = s, .message = m, .zones = &.{ "Asia/Tokyo", "UTC" }, .timezone = "UTC", .items = 9 }));
                try add(a, &out, "preferences-unlisted", try account.preferences(a, ctx, .{ .signed = s, .message = m, .zones = &.{"UTC"}, .timezone = bad, .items = 9 }));
            }
            try add(a, &out, "resources", try account.resources(a, ctx, .{ .signed = s, .config = "upload_url=\"x\"\nkey='" ++ bad ++ "'\n", .script = "#!/bin/sh\n  if [ \"$1\" ]; then\n\techo <x>\nfi\n" }));
            try add(a, &out, "faq", try account.faq(a, ctx, .{ .signed = s, .owner_name = bad, .owner_email = "o@example.com", .owner_gpg = "", .quota = 0, .strip_exif = true }));
            try add(a, &out, "faq-gpg", try account.faq(a, ctx, .{ .signed = s, .owner_name = "O", .owner_email = "o@example.com", .owner_gpg = "https://example.com/key.asc?a=1&b=2", .quota = 5_000_000, .strip_exif = false }));
            for (msgs) |m| {
                try add(a, &out, "requests-empty", try requests.list(a, ctx, .{ .signed = s, .message = m, .rows = &.{}, .page = 1, .last_page = 1 }));
                try add(a, &out, "requests", try requests.list(a, ctx, .{ .signed = s, .message = m, .rows = &.{ .{ .id = 8, .name = bad, .email = bad, .registered = "2026" }, .{ .id = 9, .name = "n", .email = "e", .registered = "-" } }, .page = 2, .last_page = 3 }));
                try add(a, &out, "users", try admin.users(a, ctx, .{ .signed = s, .message = m, .rows = &user_rows, .page = 1, .last_page = 2 }));
                try add(a, &out, "user-uploads-empty", try admin.userUploads(a, ctx, .{ .signed = s, .message = m, .name = bad, .usage = "0 (0 B)", .page = 1, .last_page = 1, .table = .{ .csrf = "T", .upload_url = "https://files.example.com/", .rows = &.{}, .delete_under = "/a/users/8/uploads" } }));
                try add(a, &out, "uploads-empty", try uploads.list(a, ctx, .{ .signed = s, .message = m, .upload_url = "https://files.example.com/", .rows = &.{}, .page = 1, .last_page = 1 }));
                for ([_][2]u64{ .{ 1, 1 }, .{ 1, 3 }, .{ 2, 3 }, .{ 3, 3 } }) |p| {
                    try add(a, &out, "uploads", try uploads.list(a, ctx, .{ .signed = s, .message = m, .upload_url = "https://files.example.com/", .rows = &up_rows, .page = p[0], .last_page = p[1] }));
                }
            }
            for ([_][2]bool{ .{ true, true }, .{ false, true }, .{ true, false }, .{ false, false } }) |f| {
                try add(a, &out, "user-uploads", try admin.userUploads(a, ctx, .{ .signed = s, .name = "n", .usage = "1", .page = 1, .last_page = 2, .table = .{ .csrf = bad, .upload_url = "https://files.example.com/", .rows = &up_rows, .delete_under = "/a/users/8/uploads", .served = f[0], .can_delete = f[1] } }));
            }
            try add(a, &out, "reject", try requests.confirmReject(a, ctx, .{ .signed = s, .id = 8, .name = bad, .email = bad }));
            try add(a, &out, "delete-user", try admin.confirmDeleteUser(a, ctx, .{ .signed = s, .id = 8, .name = bad, .email = bad, .usage = "2 (30 B)" }));
            try add(a, &out, "delete-user-upload", try admin.confirmDeleteUpload(a, ctx, .{ .signed = s, .id = 8, .owner = bad, .name = "aB3.png", .original_name = bad }));
            try add(a, &out, "delete-upload", try uploads.confirmDelete(a, ctx, .{ .signed = s, .name = "aB3.png", .original_name = bad }));
            try add(a, &out, "delete-all", try uploads.confirmDeleteAll(a, ctx, s));
        }
    }
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = "pages.dump", .data = out.items });
}
```

`compare.py`:

```python
"""Compares two page dumps the way a browser lays them out: entities decoded, runs of white space collapsed (except in
pre and textarea), white space next to a block element dropped."""
import sys, re
from html.parser import HTMLParser

BLOCK = set("html head body meta link title header main article section h1 h2 h3 p ul li table thead tbody tr td th div "
            "details summary noscript script pre nav option select label".split())
RAW = {"pre", "textarea"}

class Tokens(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.out, self.raw = [], 0
    def handle_decl(self, d): self.out.append(("decl", d))
    def handle_starttag(self, tag, attrs):
        self.out.append(("start", tag, tuple(attrs)))
        if tag in RAW: self.raw += 1
    def handle_startendtag(self, tag, attrs): self.handle_starttag(tag, attrs)
    def handle_endtag(self, tag):
        self.out.append(("end", tag))
        if tag in RAW: self.raw -= 1
    def handle_data(self, data):
        kind = "raw" if self.raw else "text"
        if self.out and self.out[-1][0] == kind:
            self.out[-1] = (kind, self.out[-1][1] + data)
        else:
            self.out.append((kind, data))
    def handle_comment(self, c): self.out.append(("comment", c))

def tokens(page):
    t = Tokens(); t.feed(page); t.close()
    toks = [("text", re.sub(r"[ \t\r\n]+", " ", x[1])) if x[0] == "text" else x for x in t.out]
    def block(i):
        if i < 0 or i >= len(toks) or toks[i][0] == "decl": return True
        # A hidden field draws nothing: white space next to it, at the start of its form, collapses away.
        if toks[i][0] == "start" and toks[i][1] == "input" and ("type", "hidden") in toks[i][2]: return True
        return toks[i][0] in ("start", "end") and toks[i][1] in BLOCK
    res = []
    for i, x in enumerate(toks):
        if x[0] == "text":
            s = x[1]
            if block(i - 1): s = s.lstrip(" ")
            if block(i + 1): s = s.rstrip(" ")
            if x[1] == " " and 0 < i < len(toks) - 1:
                prev, nxt = toks[i - 1], toks[i + 1]
                # The end of a form after its button, and the flex items of the header: the space draws nothing.
                if prev == ("end", "button") and nxt == ("end", "form"): s = ""
                if prev == ("end", "span") and nxt[0] == "start" and nxt[1] == "form": s = ""
            if not s: continue
            x = ("text", s)
        res.append(x)
    return res

def pages(path):
    parts = re.split(r"\n=== ([^\n]+)\n", open(path, encoding="utf-8").read())
    return list(zip(parts[1::2], parts[2::2]))

a, b = pages(sys.argv[1]), pages(sys.argv[2])
assert [n for n, _ in a] == [n for n, _ in b]
bad, seen = 0, {}
for i, ((name, x), (_, y)) in enumerate(zip(a, b)):
    tx, ty = tokens(x), tokens(y)
    if tx == ty: continue
    bad += 1
    k = next((k for k in range(min(len(tx), len(ty))) if tx[k] != ty[k]), min(len(tx), len(ty)))
    sig = (name, str(tx[k-1:k+2]), str(ty[k-1:k+2]))
    if name not in seen:
        seen[name] = 1
        print(f"--- #{i} {name}\n  old {sig[1]}\n  new {sig[2]}")
print(f"{len(a)} pages, {bad} differ")
```

Run(リポジトリの直下で):

```bash
W=.superpowers/sdd/2026-12-26-zup-web-framework-zt
rm -rf "$W/cmp" && mkdir -p "$W/cmp/old" "$W/cmp/new"
git archive main | tar -x -C "$W/cmp/old"
git archive HEAD | tar -x -C "$W/cmp/new"
for t in old new; do
  cp -r zig-pkg "$W/cmp/$t/"
  cp "$W/dump.zig" "$W/cmp/$t/src/dump.zig"
  sed -i 's|^comptime {|comptime {\n    _ = @import("dump.zig");|' "$W/cmp/$t/src/all_tests.zig"
  (cd "$W/cmp/$t" && zig build test -Dmariadb-include=/usr/include/mysql) || break
done
python3 -I "$W/compare.py" "$W/cmp/old/pages.dump" "$W/cmp/new/pages.dump"
```

Expected: `332 pages, 0 differ`。

- [ ] **Step 5: コミット**

```bash
git add src/web/pages.zig src/all_tests.zig
git commit -m "refactor: drop the HTML builder and pin the template rules" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 5: 通知と文書

**Files:**
- Modify: `THIRD_PARTY_LICENSES`、`README.md`、`docs/ops.md`、`docs/docker.md`、`docs/superpowers/specs/2026-12-18-zup-web-ui-2a-design.md`

- [ ] **Step 1: zt の MIT の表示を足す**

v0.2.1 のパッケージには `LICENSE` がない(`main` に後から足された。コミット `61acc270553b`)。本文はそれを写したもの。

```diff
--- a/THIRD_PARTY_LICENSES
+++ b/THIRD_PARTY_LICENSES
@@ -73,3 +73,27 @@
 DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
 OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE
 USE OR OTHER DEALINGS IN THE SOFTWARE.
+
+----
+
+zt v0.2.1 (https://github.com/lalinsky/zt), its runtime linked into zup.
+
+Copyright (c) 2026 Lukas Lalinsky
+
+Permission is hereby granted, free of charge, to any person obtaining a copy
+of this software and associated documentation files (the "Software"), to deal
+in the Software without restriction, including without limitation the rights
+to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
+copies of the Software, and to permit persons to whom the Software is
+furnished to do so, subject to the following conditions:
+
+The above copyright notice and this permission notice shall be included in all
+copies or substantial portions of the Software.
+
+THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
+IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
+FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
+AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
+LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
+OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
+SOFTWARE.
```

- [ ] **Step 2: 文書を直す**

```diff
--- a/README.md
+++ b/README.md
@@ -50,6 +50,7 @@
 - libcurl(メールの送信とキャプチャの検証。使わなくてもビルドと実行に要ります)。Debian / Ubuntu では `libcurl4-openssl-dev` と `libcurl4`。
 - libjpeg(libjpeg-turbo)、libpng、giflib(画像ワーカー。Debian / Ubuntu では `libjpeg-dev`、`libpng-dev`、`libgif-dev`)。
 - Zig のパッケージ [dusty](https://github.com/lalinsky/dusty) v0.6.0(HTTP サーバー)。初回の `zig build` が取得し、`build.zig.zon` のハッシュで検証します(取得にはネットワークが要ります)。MIT の著作権表示は `THIRD_PARTY_LICENSES` にあります。
+- Zig のパッケージ [zt](https://github.com/lalinsky/zt) v0.2.1(画面のテンプレート)。`zig build` が `src/web/views/*.zt` から `.zig` を作ります。取得と検証、著作権表示は dusty と同じです。
 - 本番では、リバースプロキシ(nginx か Traefik)と、MariaDB か MySQL(MySQL 8 以降の既定の認証には、`caching_sha2_password` のプラグインが必要)
 
 ```sh
--- a/docs/ops.md
+++ b/docs/ops.md
@@ -15,6 +15,7 @@
   - `jpeglib.h` が読む `jconfig.h` は、Debian と Ubuntu では `/usr/include/<アーキテクチャ>-linux-gnu/` にあるので、`-Dimage-include=/usr/include/x86_64-linux-gnu`(arm64 は `aarch64-linux-gnu`)を付ける(Dockerfile と CI は付けている)。別の場所なら `-Dimage-include=<ディレクトリ>` と `-Dimage-libdir=<ディレクトリ>`。
   - ビルドした環境と、動かす環境の、libjpeg の ABI(Debian は 62、Arch などは 8)は、そろえる。違うと、zup は起動しない(zup 本体が 3 つのライブラリを動的にリンクしているので、ローダーが `libjpeg.so.62` などを見つけられない)。ビルドした環境で動かすか、動かす環境でビルドする。ヘッダと、動かすライブラリの版が食い違う場合(同じ ABI の別の版)だけ、起動時の自己検査が `jpeg` の画像で失敗し、サムネイルが無効になる(zup は、起動を続ける)。
 - HTTP サーバーは Zig のパッケージ dusty v0.6.0(解析は llhttp)。初回の `zig build` が取得し、`build.zig.zon` のハッシュで検証する(取得にはネットワークが要る)。
+- 画面のテンプレートは zt v0.2.1(取得と検証は dusty と同じ)。`zig build` が `src/web/views/*.zt` から隣に `.zig` を作る(コミットしない)。そのため、ビルドするソースの木は、書き込めること。
 - 画像ワーカーのテスト(C のライブラリと、実カーネルの seccomp を使う): `zig build test-image`(Debian と Ubuntu では `-Dimage-include=…` を付ける)。`zig build test` は、これを含まず、C の画像ライブラリを要らない。
 - `zig build --release=safe -Dmariadb-include=<mysql.h のあるディレクトリ> -Dmariadb-libdir=<libmariadb.so のあるディレクトリ>`
   既定は `/usr/include/mariadb` とシステムの検索パス。
--- a/docs/docker.md
+++ b/docs/docker.md
@@ -22,7 +22,7 @@
   値は https://ziglang.org/download/index.json のもの。Zig の版を上げるときは `ZIG_VERSION` と一緒に更新する)。
   linux/amd64 と linux/arm64 の両方で、ビルドと `scripts/docker-smoke.sh` を確認済み(arm64 は GitHub の arm64 ランナー。CI は、PR のたびに両方を通す)。
 - ベースイメージ `debian:bookworm-slim` は、マルチアーキテクチャのインデックスの digest で固定している(`Dockerfile` の `DEBIAN_IMAGE`。更新手順は同じ場所のコメント)。
-- ビルド段の `zig build` は、HTTP サーバーの dusty を GitHub から取得する(`build.zig.zon` のハッシュで検証する)。実行段には、著作権表示を `/usr/share/doc/zup/THIRD_PARTY_LICENSES` に入れる。
+- ビルド段の `zig build` は、HTTP サーバーの dusty と、画面のテンプレートの zt を GitHub から取得する(`build.zig.zon` のハッシュで検証する)。実行段には、著作権表示を `/usr/share/doc/zup/THIRD_PARTY_LICENSES` に入れる。
 - 実行段は `debian:bookworm-slim` + `libmariadb3`(`mysql_native_password` は組み込み。`MARIADB_PLUGIN_DIR` は不要)+ `libcurl4` と `ca-certificates`(メールの送信、キャプチャの検証、TLS の検証)+ `libjpeg62-turbo`、`libpng16-16`、`libgif7`(サムネイルの画像ワーカー)。
 - 画像ワーカーは、コンテナの既定の seccomp の下で、`read_only`、`cap_drop: [ALL]`、`no-new-privileges`、非 root のままで、自分のフィルタを入れられる(`scripts/docker-smoke.sh` が、起動ログの `thumbnails are on` で確かめる)。`/proc` が見えること(`/proc/self/exe` で自分を起動する)が、前提。サムネイルを作って保存するところまで(アップロードした JPEG の `/u/uploads/{番号}/thumbnail` が 200 `image/jpeg` で、`thumbnails/` に保存されること)も、同じスクリプトが確かめる。
 - 既定のユーザーは `65534:65534`。compose の例は `user:` で、旧 PHP コンテナの `www-data` と同じ UID:GID にする
--- a/docs/superpowers/specs/2026-12-18-zup-web-ui-2a-design.md
+++ b/docs/superpowers/specs/2026-12-18-zup-web-ui-2a-design.md
@@ -58,7 +58,7 @@
 
 | ファイル | 役割 |
 |---|---|
-| `html.zig` | HTML を書き出す Writer。`text()` と属性値は既定でエスケープ(`& < > " '`)。エスケープしない出力は `raw()` と明示したときだけ |
+| `html.zig` | HTML を書き出す Writer。`text()` と属性値は既定でエスケープ(`& < > " '`)。エスケープしない出力は `raw()` と明示したときだけ(2026-12-26 改訂: zt のテンプレート `views/*.zt` に置き換えた。`2026-12-26-zup-web-framework-design.md`) |
 | `pages.zig` | 画面(ログイン、アカウントのトップ、エラー)と共通レイアウト。UI の言語は英語(旧 uPste と同じ) |
 | `assets.zig` | Pico CSS、自前の CSS・JS、favicon の埋め込みと配信(`ETag`) |
 | `session.zig` | セッションの保管庫(メモリ)。差し替え口を持つ |
```

- [ ] **Step 3: コミット**

```bash
git add THIRD_PARTY_LICENSES README.md docs/ops.md docs/docker.md docs/superpowers/specs/2026-12-18-zup-web-ui-2a-design.md
git commit -m "docs: add zt to the dependencies and notices" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 6: 受け入れの確認(仕様 7、8 章)

**Files:** なし(直すものが出たら、そのタスクの範囲で直し、記録する)

- [ ] **Step 1: 本体と HTTP 層**

```bash
INC=-Dmariadb-include=/usr/include/mysql
zig fmt --check src build.zig build.zig.zon
zig build test $INC --summary all
zig build dev-build $INC && scripts/smoke.sh && python3 scripts/conn_test.py
zig build dev-build --release=safe $INC && python3 scripts/conn_test.py
zig build --release=safe $INC
zig build test-image
```

Expected: smoke は `86 passed, 0 failed`、`conn_test.py` は 2 回とも `57 passed, 0 failed`、ほかは終了コード 0。

- [ ] **Step 2: DB、メール、captcha、e2e、コンテナ**

```bash
export ZUP_TEST_MYSQL_IMAGE=mariadb:10.11
scripts/test-db.sh start && zig build test-db $INC && scripts/e2e.sh
scripts/test-mail.sh start && zig build test-mail && scripts/test-mail.sh verify
scripts/test-captcha.sh start && zig build test-captcha
scripts/test-db.sh start && scripts/docker-smoke.sh
scripts/test-captcha.sh stop; scripts/test-mail.sh stop; scripts/test-db.sh stop
```

Expected: e2e は `196 passed, 0 failed`、docker-smoke は `29 passed, 0 failed`、ほかは終了コード 0。

- [ ] **Step 3: すべての画面の見た目を、実機のブラウザで比べる**

Task 4 の比較で作った 2 つの出力から、画面を 1 種類ずつ HTML に書き出し、同じアセットで表示する。メールを使う画面(登録、パスワード再設定)も、これで見られる。`split_dump.py` は、作業場所に置き、コミットしない。

```python
"""Writes one page of each kind from a dump (the site without a prefix) as HTML files, for looking at in a browser."""
import pathlib, re, sys

parts = re.split(r"\n=== ([^\n]+)\n", pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
pages = list(zip(parts[1::2], parts[2::2]))
# The first half is the site without a prefix; the later variants of a page carry more (admin links, a message).
chosen = dict(pages[: len(pages) // 2])
out = pathlib.Path(sys.argv[2])
out.mkdir(parents=True, exist_ok=True)
for name, page in chosen.items():
    (out / f"{name}.html").write_text(page, encoding="utf-8")
print(len(chosen), "pages")
```

```bash
W=.superpowers/sdd/2026-12-26-zup-web-framework-zt
rm -rf "$W/view" && mkdir -p "$W/view/assets"
cp src/web/assets/pico.min.css src/web/assets/app.css src/web/assets/favicon.svg "$W/view/assets/"
python3 -I "$W/split_dump.py" "$W/cmp/old/pages.dump" "$W/view/old"
python3 -I "$W/split_dump.py" "$W/cmp/new/pages.dump" "$W/view/new"
python3 -I -m http.server 18099 --bind 127.0.0.1 --directory "$W/view"   # 裏で動かし、終わったら、この PID だけを止める
```

ユーザーの Chrome の新しいタブで、`http://127.0.0.1:18099/old/<名前>.html` と `.../new/<名前>.html` を、すべての名前について比べる。余白、ボタンの並び、表、入力欄の幅に差がないこと。

- [ ] **Step 4: 動いているサーバーで、CSP の違反がないことを見る**

```bash
zig build dev-build -Dmariadb-include=/usr/include/mysql
mkdir -p "$W/store" && ./zig-out/bin/zup-dev "$W/store"   # 裏で動かす。127.0.0.1:18080。終わったら、この PID だけを止める
```

`http://127.0.0.1:18080/login` を開き、開発用サーバーの試験用の利用者(`src/dev_main.zig`)でログインする。アカウント、一覧、設定、リソース、FAQ、管理の利用者一覧を開き、ブラウザのコンソールに CSP の違反が出ないこと、ログアウトができることを確かめる。

- [ ] **Step 5: 結果を記録する**

各コマンドの結果と、見た画面を、台帳に残す。
