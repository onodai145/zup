# zup: アクセスログと操作の記録 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** zup の全ログを logfmt か JSON の 1 行 1 記録にし、リクエストごとの `access` 行と、操作の `audit` 行を出す(Issue #48)。

**Architecture:** `src/logging.zig` が 2 形式の書き出しとエスケープを持ち、`std_options.logFn` と `access`・`audit` の 3 つがすべてここを通る。`access` は dusty のミドルウェア(`src/access.zig`)の `onComplete` で出す。`audit` は型と差し替え可能な出力先(`src/audit.zig`)にして、`ui.State` に置く。

**Tech Stack:** Zig 0.17.1(`mise exec -- zig …`)、dusty 0.6.0、MariaDB Connector/C。

**Spec:** `docs/superpowers/specs/2026-12-27-zup-access-log-design.md`(先に読むこと)

## Global Constraints

- すべてのログの行は標準エラー出力へ。形式の外に残るのは、起動失敗の Zig の `error: …` と、異常終了のスタックトレースだけ。
- `LOG_FORMAT` は `logfmt`(既定)か `json`。ほかの値(空文字を含む)は起動を止める。`ACCESS_LOG` は既定 `true`。`false` は `access` だけを止める。
- `time` は UTC のミリ秒まで(`2026-12-27T04:03:26.474Z`)。`level` は `debug`、`info`、`warn`、`error`。
- 長さの上限(バイト、文字の境界で切る): `path` 1024、`ua` 256、`msg` 4096、ほかの文字列 1024。
- logfmt で `"` で囲むのは、空、空白、`"`、`\`、`=`、エスケープする文字を含む値だけ。したがって `ShareX/17.0` は囲まない(仕様 3 章の例は囲んでいるが、2 章の規則を採る)。
- メールアドレス、パスワード、API キー、セッション、トークン、確認コードは、どの行にも出さない。
- `log_scope_levels`(dusty は `info` まで)は、`main.zig` と `dev_main.zig` の両方に残す。dusty の `debug` 行は URL を `?key=` ごと含む。
- dusty のミドルウェアと処理関数は、エラーを dusty に返さない(dusty はエラーのログに URL を `?key=` ごと書く)。
- 画像ワーカー(`image-worker`)は、今までどおり最初に分岐し、ログの処理を通らない。
- テストから `std.log.err` を呼ぶと、テストランナーは失敗にする。テストで通る経路に `log.err` を足さない。
- 実装の最初のコミットの前に、作業ブランチの名前を `docs/access-log-design` から `feat/access-log` に変える(`git branch -m feat/access-log`)。設計、計画、実装を 1 つのブランチにまとめる。
- コミットメッセージは件名 1 行と、次の行だけ: `Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>`
- `--no-verify` と `--no-gpg-sign` は使わない。`git commit` が失敗したら、再試行せずに報告する。`push` はしない(指示があるまで)。
- 各コミットの前に `mise exec -- zig fmt --check src build.zig build.zig.zon` と `mise exec -- zig build test --summary all` を通す。

## Review Focus

- 並行するリクエストで行が混ざる: どの行も、単独で 1 つの記録として解析できる。(Task 10 の並行アップロードと JSON 解析)
- `UI_BASE_PATH=/z` の下のリセット用リンク `/z/password/reset/<トークン>`: トークンは出ない。(Task 4)
- `msg` や `ua` の上限が、複数バイトの文字の途中に当たる: 文字の手前で切れ、壊れた UTF-8 も切れた JSON も出ない。(Task 1)
- ダウンロードの途中で相手が切れる: `access` の行が 1 本だけ出て、`error=` が付く。(Task 5)
- `HEAD`、範囲指定、空の応答: `bytes` は、実際に送る予定の本文の長さ(`HEAD` は 0、206 は範囲の長さ)。(Task 10)

## File Structure

| ファイル | 役割 |
|---|---|
| `src/logging.zig`(新規) | 1 記録の書き出し(2 形式)、エスケープ、切り詰め、`logFn`、`emit` |
| `src/access.zig`(新規) | パスの伏せ方、`access` の記録の組み立て、dusty のミドルウェア |
| `src/audit.zig`(新規) | event、reason、記録の型、出力先、「アップロードの応答 → 記録」 |
| `src/config.zig` | `LOG_FORMAT`、`ACCESS_LOG` |
| `src/main.zig`、`src/dev_main.zig` | `std_options`、形式の設定、版の行の位置 |
| `src/server.zig` | ミドルウェアの登録、`ip`・`user` の受け渡し、アップロードの記録 |
| `src/upload.zig` | 応答に利用者、断った理由、公開名を足す |
| `src/web/ui.zig` | `State.audit`、`Viewer.ip`、`Response.user`、ログイン系の記録 |
| `src/web/{register,password,admin,requests,uploads,account}_ui.zig` | 各操作の記録 |
| `src/web/ui_fixture.zig` | テスト用の受け口(`Trail`) |

Task 1〜3(形式の統一)は、それだけで動く区切り。PR を分けたくなったら、ここが切れ目。

---

### Task 1: 1 記録の書き出し(`src/logging.zig`)

**Files:**
- Create: `src/logging.zig`
- Modify: `src/all_tests.zig`(`_ = @import("logging.zig");` を `listen.zig` の次の行に足す)

**Interfaces:**
- Consumes: `clock.formatUtc(buf: *[19]u8, epoch_seconds: u64) []const u8`
- Produces:
  - `pub const Format = enum { logfmt, json };`
  - `pub const Value = union(enum) { str: []const u8, num: u64 };`
  - `pub const Field = struct { key: []const u8, value: Value, max: usize = max_other };`
  - `pub const max_path = 1024; max_ua = 256; max_msg = 4096; max_other = 1024;`
  - `pub fn parseFormat(s: []const u8) ?Format`
  - `pub fn setFormat(f: Format) void`
  - `pub fn writeRecord(w: *Io.Writer, format: Format, ms: i64, level: std.log.Level, scope: []const u8, fields: []const Field) Io.Writer.Error!void`
  - `pub fn formatMsg(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8`
  - `pub fn emit(level: std.log.Level, scope: []const u8, fields: []const Field) void`
  - `pub fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void`

- [ ] **Step 1: 失敗するテストを書く**

`src/logging.zig` を、テストだけで作る。

```zig
//! The log (spec 2026-12-27-zup-access-log, section 2): one record per line on stderr, as logfmt
//! or JSON. zup's and dusty's `std.log` lines and the `access` and `audit` records all go through here.
const std = @import("std");
const Io = std.Io;
const clock = @import("clock.zig");

const testing = std.testing;

fn render(buf: []u8, format: Format, fields: []const Field) []const u8 {
    var w: Io.Writer = .fixed(buf);
    writeRecord(&w, format, 1_798_344_206_474, .info, "zup", fields) catch unreachable;
    return w.buffered();
}

fn str(key: []const u8, value: []const u8) Field {
    return .{ .key = key, .value = .{ .str = value } };
}

test "a record in both formats: time, level, scope, then the fields; numbers stay numbers in JSON" {
    var buf: [512]u8 = undefined;
    const fields = [_]Field{ str("msg", "zup 0.2.1"), .{ .key = "status", .value = .{ .num = 201 } } };
    try testing.expectEqualStrings(
        "time=2026-12-27T04:03:26.474Z level=info scope=zup msg=\"zup 0.2.1\" status=201\n",
        render(&buf, .logfmt, &fields),
    );
    try testing.expectEqualStrings(
        "{\"time\":\"2026-12-27T04:03:26.474Z\",\"level\":\"info\",\"scope\":\"zup\",\"msg\":\"zup 0.2.1\",\"status\":201}\n",
        render(&buf, .json, &fields),
    );
}

test "level names" {
    var buf: [256]u8 = undefined;
    for ([_]struct { std.log.Level, []const u8 }{ .{ .debug, "debug" }, .{ .info, "info" }, .{ .warn, "warn" }, .{ .err, "error" } }) |case| {
        var w: Io.Writer = .fixed(&buf);
        try writeRecord(&w, .logfmt, 0, case[0], "zup", &.{});
        var want: [128]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "time=1970-01-01T00:00:00.000Z level={s} scope=zup\n", .{case[1]}), w.buffered());
    }
}

test "logfmt quotes what would not be one bare word" {
    var buf: [512]u8 = undefined;
    const fields = [_]Field{
        str("a", "ShareX/17.0"), str("b", ""),        str("c", "x y"),
        str("d", "k=v"),         str("e", "say\"hi"), str("f", "a\\b"),
    };
    const out = render(&buf, .logfmt, &fields);
    try testing.expect(std.mem.endsWith(u8, out, " a=ShareX/17.0 b=\"\" c=\"x y\" d=\"k=v\" e=\"say\\\"hi\" f=\"a\\\\b\"\n"));
}

test "a value cannot end its line or its field" {
    var buf: [512]u8 = undefined;
    const evil = "a\" user=1\nlevel=error \x00\x1b\x7f\u{9b}\ttail\r";
    const escaped = "a\\\" user=1\\nlevel=error \\u0000\\u001b\\u007f\\u009b\\ttail\\r";
    const lf = render(&buf, .logfmt, &.{str("ua", evil)});
    try testing.expect(std.mem.endsWith(u8, lf, " ua=\"" ++ escaped ++ "\"\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, lf, "\n"));
    const js = render(&buf, .json, &.{str("ua", evil)});
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, js, "\n"));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, js, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(evil, parsed.value.object.get("ua").?.string);
    try testing.expect(parsed.value.object.get("user") == null);
}

test "bytes that are not UTF-8 become U+FFFD" {
    var buf: [512]u8 = undefined;
    // A lone continuation byte, a byte no character starts with, a character cut off, an overlong "/".
    const out = render(&buf, .json, &.{str("ua", "a\x80b\xffc\xe3\x81 d\xc0\xaf")});
    try testing.expect(std.unicode.utf8ValidateSlice(out));
    const r = "\u{fffd}";
    try testing.expect(std.mem.indexOf(u8, out, "a" ++ r ++ "b" ++ r ++ "c" ++ r ++ r ++ " d" ++ r ++ r) != null);
}

test "a value is cut at its limit, between characters" {
    var buf: [512]u8 = undefined;
    // "あ" is three bytes: the limit of 5 falls inside the second one.
    const out = render(&buf, .logfmt, &.{.{ .key = "ua", .value = .{ .str = "ああああ" }, .max = 5 }});
    try testing.expect(std.mem.endsWith(u8, out, " ua=あ\n"));
    const whole = render(&buf, .logfmt, &.{.{ .key = "ua", .value = .{ .str = "ああ" }, .max = 6 }});
    try testing.expect(std.mem.endsWith(u8, whole, " ua=ああ\n"));
}

test "a message longer than the limit is cut, not dropped" {
    var msg_buf: [max_msg + 4]u8 = undefined;
    const chars: [2000][3]u8 = @splat("あ".*);
    const long: []const u8 = @ptrCast(&chars);
    // 2 + 2000 * 3 bytes: byte 4096 is inside a character.
    const msg = formatMsg(&msg_buf, "xx{s}", .{long});
    try testing.expectEqual(@as(usize, max_msg + 4), msg.len);
    var out_buf: [max_msg + 256]u8 = undefined;
    const out = render(&out_buf, .logfmt, &.{.{ .key = "msg", .value = .{ .str = msg }, .max = max_msg }});
    const value = out[std.mem.indexOf(u8, out, "msg=").? + 4 .. out.len - 1];
    try testing.expectEqualStrings("xx", value[0..2]);
    try testing.expectEqualStrings(long[0 .. 1364 * 3], value[2..]);
}

test "LOG_FORMAT names" {
    try testing.expectEqual(Format.logfmt, parseFormat("logfmt").?);
    try testing.expectEqual(Format.json, parseFormat("json").?);
    try testing.expect(parseFormat("JSON") == null);
    try testing.expect(parseFormat("") == null);
}
```

- [ ] **Step 2: テストが失敗することを確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`writeRecord`、`Field` などが未定義)

- [ ] **Step 3: 実装を書く**

`const clock = …;` と `const testing = …;` の間に入れる。

```zig
pub const Format = enum { logfmt, json };

pub const Value = union(enum) { str: []const u8, num: u64 };

/// One `key=value` of a record. `key` is zup's own text and is written as it is.
pub const Field = struct { key: []const u8, value: Value, max: usize = max_other };

pub const max_path = 1024;
pub const max_ua = 256;
pub const max_msg = 4096;
pub const max_other = 1024;

/// Set once at start-up, before there is more than one thread.
var current_format: Format = .logfmt;

pub fn parseFormat(s: []const u8) ?Format {
    return std.meta.stringToEnum(Format, s);
}

pub fn setFormat(f: Format) void {
    current_format = f;
}

/// Writes one record, its newline included.
pub fn writeRecord(w: *Io.Writer, format: Format, ms: i64, level: std.log.Level, scope: []const u8, fields: []const Field) Io.Writer.Error!void {
    var time_buf: [24]u8 = undefined;
    const head = [_]Field{
        .{ .key = "time", .value = .{ .str = formatTime(&time_buf, ms) } },
        .{ .key = "level", .value = .{ .str = levelName(level) } },
        .{ .key = "scope", .value = .{ .str = scope } },
    };
    if (format == .json) try w.writeByte('{');
    for (head, 0..) |f, i| try writeField(w, format, f, i == 0);
    for (fields) |f| try writeField(w, format, f, false);
    if (format == .json) try w.writeByte('}');
    try w.writeByte('\n');
}

fn writeField(w: *Io.Writer, format: Format, f: Field, first: bool) Io.Writer.Error!void {
    switch (format) {
        .logfmt => {
            if (!first) try w.writeByte(' ');
            try w.print("{s}=", .{f.key});
        },
        .json => {
            if (!first) try w.writeByte(',');
            try w.print("\"{s}\":", .{f.key});
        },
    }
    switch (f.value) {
        .num => |n| try w.print("{d}", .{n}),
        .str => |s| {
            const v = cut(s, f.max);
            const quoted = format == .json or needsQuotes(v);
            if (quoted) try w.writeByte('"');
            try writeEscaped(w, v);
            if (quoted) try w.writeByte('"');
        },
    }
}

fn levelName(level: std.log.Level) []const u8 {
    return switch (level) {
        .err => "error",
        .warn => "warn",
        .info => "info",
        .debug => "debug",
    };
}

fn formatTime(buf: *[24]u8, ms: i64) []const u8 {
    const t: u64 = @intCast(@max(ms, 0));
    var utc: [19]u8 = undefined;
    const s = clock.formatUtc(&utc, t / 1000);
    return std.fmt.bufPrint(buf, "{s}T{s}.{d:0>3}Z", .{ s[0..10], s[11..19], t % 1000 }) catch unreachable;
}

/// At most `max` bytes, ending between characters.
fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    // Back to where the character at the limit starts: at most three bytes.
    while (end > 0 and max - end < 3 and (s[end] & 0xc0) == 0x80) end -= 1;
    return s[0..end];
}

fn needsQuotes(s: []const u8) bool {
    if (s.len == 0) return true;
    for (s, 0..) |c, i| switch (c) {
        0...' ', '"', '\\', '=', 0x7f => return true,
        // U+0080..U+009F is C2 80..C2 9F.
        0xc2 => if (i + 1 < s.len and s[i + 1] >= 0x80 and s[i + 1] <= 0x9f) return true,
        else => {},
    };
    return false;
}

/// The inside of a quoted string, the same for both formats: control characters escaped, and U+FFFD
/// for every byte that is not part of a UTF-8 character.
fn writeEscaped(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        const n: usize = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n == 0 or i + n > s.len or !std.unicode.utf8ValidateSlice(s[i..][0..n])) {
            try w.writeAll(&std.unicode.replacement_character_utf8);
            i += 1;
            continue;
        }
        const ch = s[i..][0..n];
        i += n;
        if (n == 2 and ch[0] == 0xc2 and ch[1] <= 0x9f) {
            try w.print("\\u00{x:0>2}", .{ch[1]});
        } else if (n == 1) switch (ch[0]) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\u00{x:0>2}", .{ch[0]}),
            else => try w.writeByte(ch[0]),
        } else try w.writeAll(ch);
    }
}

/// The formatted text, or as much of it as `buf` holds.
pub fn formatMsg(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    var w: Io.Writer = .fixed(buf);
    // The writer keeps what fitted.
    w.print(fmt, args) catch {};
    return w.buffered();
}

/// Writes one record to stderr. stderr stays locked for the whole line, so lines do not mix.
pub fn emit(level: std.log.Level, scope: []const u8, fields: []const Field) void {
    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    var buffer: [512]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();
    const ms = Io.Timestamp.now(io, .real).toMilliseconds();
    writeRecord(stderr.writer, current_format, ms, level, scope, fields) catch {};
}

/// `std.Options.logFn` of both executables: the text of the line is the record's `msg`.
pub fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    // Longer than the limit, so that the cut at `max_msg` sees the byte after it.
    var buf: [max_msg + 4]u8 = undefined;
    const msg = formatMsg(&buf, fmt, args);
    emit(level, @tagName(scope), &.{.{ .key = "msg", .value = .{ .str = msg }, .max = max_msg }});
}
```

- [ ] **Step 4: テストが通ることを確かめる**

`src/all_tests.zig` に `_ = @import("logging.zig");` を足してから実行する。

Run: `mise exec -- zig build test --summary all && mise exec -- zig fmt --check src`
Expected: すべて PASS。テスト数が増えている。`formatMsg` の長さのテストが失敗する場合は、`Io.Writer.fixed` が入る分を書き残していないので、実装側を直す(テストの期待値は変えない)。

- [ ] **Step 5: コミット**

```bash
git add src/logging.zig src/all_tests.zig
git commit -m "feat(log): write one record a line as logfmt or JSON" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 2: 設定と起動への組み込み

**Files:**
- Modify: `src/config.zig`(`Config` のフィールド、`load`、末尾のテスト)
- Modify: `src/main.zig`(`std_options`、版の行の移動)
- Modify: `src/dev_main.zig`(`std_options`)
- Modify: `src/web/uploads_ui.zig`(`removeFiles` の `fmtString` をやめる)

**Interfaces:**
- Consumes: Task 1 の `logging.Format`、`logging.parseFormat`、`logging.setFormat`、`logging.logFn`
- Produces: `Config.log_format: logging.Format`、`Config.access_log: bool`

- [ ] **Step 1: 失敗するテストを書く**

`src/config.zig` の末尾(`loadWith` より後)に足す。

```zig
test "LOG_FORMAT is logfmt or json, ACCESS_LOG a flag" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = try loadWith(arena, "");
    try std.testing.expectEqual(logging.Format.logfmt, d.log_format);
    try std.testing.expect(d.access_log);
    const set = try loadWith(arena, "LOG_FORMAT=json\nACCESS_LOG=false\n");
    try std.testing.expectEqual(logging.Format.json, set.log_format);
    try std.testing.expect(!set.access_log);
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "LOG_FORMAT=text\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "LOG_FORMAT=\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "ACCESS_LOG=maybe\n"));
}
```

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`logging` と `log_format` が未定義)

- [ ] **Step 3: 設定を実装する**

`src/config.zig` の import に `const logging = @import("logging.zig");` を足す。`Config` に、`listen_port` の後のデフォルト値を持つフィールドの並びへ足す。

```zig
    /// `LOG_FORMAT`: how every log line is written.
    log_format: logging.Format = .logfmt,
    /// `ACCESS_LOG`: one `access` line for every request.
    access_log: bool = true,
```

`load` の `return .{` より前に足す。

```zig
    const log_format = if (lookup.get("LOG_FORMAT")) |v| logging.parseFormat(v) orelse return error.InvalidSetting else logging.Format.logfmt;
```

`return .{` の中に足す。

```zig
        .log_format = log_format,
        .access_log = try parseFlag(lookup.get("ACCESS_LOG"), true),
```

- [ ] **Step 4: 起動に組み込む**

`src/main.zig`:

1. import に `const logging = @import("logging.zig");` を足す。
2. `std_options` を次にする(直前のコメントは残す)。

```zig
pub const std_options: std.Options = .{
    .log_scope_levels = &.{.{ .scope = .dusty, .level = .info }},
    .logFn = logging.logFn,
};
```

3. `log.info("zup {s}", .{build_version.string});` を、今の位置(`const arena = …` の直後)から消し、`.env` を読む `if (Io.Dir.cwd().readFileAlloc(…)) … else |err| switch (err) { … }` の直後、`const cfg = config.load(…)` の直前に入れる。

```zig
    // Before the first line. A value that is not a format is left for `config.load` to refuse.
    if (settings.get("LOG_FORMAT")) |v| if (logging.parseFormat(v)) |f| logging.setFormat(f);
    log.info("zup {s}", .{build_version.string});
```

`src/dev_main.zig`: 同じ import と `std_options` を置く。

`src/web/uploads_ui.zig` の `removeFiles`(エスケープは `logging` の 1 段だけにする):

```zig
    if (!names.isValidName(name)) {
        // The name comes from the database as it is: the log escapes it, so it stays on one line.
        log.warn("left the file of a deleted upload: user {d}, name \"{s}\"", .{ user_id, name });
        return;
    }
```

- [ ] **Step 5: テストと、実際の出力を確かめる**

Run:

```bash
mise exec -- zig build test --summary all && mise exec -- zig fmt --check src
mise exec -- zig build -Dmariadb-include=/usr/include/mysql
BIN="$PWD/zig-out/bin/zup"; D=$(mktemp -d); (cd "$D" && env -i "$BIN"; env -i LOG_FORMAT=json "$BIN"; env -i LOG_FORMAT=nope "$BIN"); rm -rf "$D"
```

Expected(時刻は実行時のもの。各起動は設定不足で失敗し、Zig の `error: …` とトレースが続く):

```
time=… level=info scope=zup msg="zup <版>"
time=… level=error scope=zup msg="invalid configuration: MissingSetting"
{"time":"…","level":"info","scope":"zup","msg":"zup <版>"}
{"time":"…","level":"error","scope":"zup","msg":"invalid configuration: MissingSetting"}
```

`LOG_FORMAT=nope` は logfmt で出る。原因の行は `InvalidSetting` ではなく `MissingSetting` になりうる(必須の設定がないため)。`env -i DB_CONNECTION=mysql DB_DATABASE=d DB_USERNAME=u STORAGE_PATH=/tmp LOG_FORMAT=nope "$BIN"` で `invalid configuration: InvalidSetting` を確かめる。

- [ ] **Step 6: コミット**

```bash
git add src/config.zig src/main.zig src/dev_main.zig src/web/uploads_ui.zig
git commit -m "feat(log): log every line as logfmt, or JSON with LOG_FORMAT" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 3: ログの文字列を見ているスクリプトを直す

**Files:**
- Modify: `scripts/e2e.sh`(383、501〜504、747 行付近)
- Modify: `scripts/smoke.sh`(182 行付近)
- Modify: `scripts/docker-smoke.sh`(58 行付近)
- Modify: `scripts/conn_test.py`(561 行付近)

**Interfaces:**
- Consumes: Task 2 の出力形式
- Produces: なし

- [ ] **Step 1: 今の「エラーの行がない」チェックが何も確かめていないことを示す(RED)**

```bash
BIN="$PWD/zig-out/bin/zup"; D=$(mktemp -d); (cd "$D" && env -i "$BIN" 2>err.log; grep -c -E '\(err\)|panic' err.log; grep -c -E '^time=[^ ]* level=error |panic' err.log); rm -rf "$D"
```

Expected: 1 つ目(今のチェック)は `0`、2 つ目(直した後)は `1`。

conn_test の今のチェックも同じ:

```bash
python3 -I -c 'l="time=2026-12-27T00:00:00.000Z level=error scope=zup msg=x"; print(l.startswith("error"), " level=error " in l)'
```

Expected: `False True`

- [ ] **Step 2: スクリプトを直す**

`scripts/smoke.sh`:

```sh
check "no error lines in the server log" "0" "$(grep -c -E '^time=[^ ]* level=error |panic' "$WORK/server.log")"
```

`scripts/e2e.sh`(747 行付近):

```sh
check "only the outage produced error lines" "0" "$(grep -E '^time=[^ ]* level=error ' "$WORK/server.log" | grep -v -c -E 'database unavailable')"
```

`scripts/e2e.sh`(383 行付近。名前の改行と `"` は、ログ側でエスケープされる):

```sh
check "delete all: a file left behind is logged, on one line" "1" "$(grep -c -F 'left the file of a deleted upload: user 4, name \"bad\nname.txt\"' "$WORK/server.log")"
```

`scripts/e2e.sh`(501、502、504 行付近。Task 8 で `audit` の形に置き換える):

```sh
check "admin: the ban is logged once" "1" "$(grep -c -F 'admin 5 banned user 6 \"go\\nne\"' "$WORK/server.log")"
check "admin: the unban is logged" "1" "$(grep -c -F 'admin 5 unbanned user 6 \"go\\nne\"' "$WORK/server.log")"
```

```sh
check "admin: the user deletion is logged" "1" "$(grep -c -F 'admin 5 deleted user 6 \"go\\nne\"' "$WORK/server.log")"
```

`scripts/docker-smoke.sh`(58 行付近):

```sh
check "version: the start-up log names the version of build.zig.zon" "1" "$(docker logs "$APP" 2>&1 | grep -c -F "level=info scope=zup msg=\"zup $ZON_VERSION\"")"
```

`scripts/conn_test.py`(561 行付近):

```python
        errors = [l for l in srv.output().splitlines() if " level=error " in l]
```

- [ ] **Step 3: 流して確かめる**

`scripts/test-db.sh` のコンテナ名とポートは固定で、ほかのセッションと取り合う。先に `docker ps --filter name=zup-` で、動いているものがないことを確かめる。あれば止めずに、利用者に聞く。

```bash
mise exec -- zig build dev-build && scripts/smoke.sh && python3 -I scripts/conn_test.py
```

`conn_test.py` と `smoke.sh` の呼び出し方(引数、前提)は、`.github/workflows/ci.yml` の「unit, release build and smoke」に合わせる。MySQL を使う `scripts/e2e.sh` と `scripts/docker-smoke.sh` は、同じく ci.yml の「MySQL integration and end-to-end」の手順で流す。

Expected: `0 failed`。`e2e.sh` の「only the outage produced error lines」は、これで初めて実際に確かめる。失敗したら、条件を広げて通さず、出ている `level=error` の行を読んで利用者に報告する。`docker-smoke.sh` の「thumbnails are on (2 image workers)」が通れば、画像ワーカーに影響がないことも分かる。

- [ ] **Step 4: コミット**

```bash
git add scripts/e2e.sh scripts/smoke.sh scripts/docker-smoke.sh scripts/conn_test.py
git commit -m "test(log): match the new log format, and make the error line checks work" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 4: パスの伏せ方と `access` の記録(`src/access.zig` の純粋な部分)

**Files:**
- Create: `src/access.zig`
- Modify: `src/all_tests.zig`(`_ = @import("access.zig");`)

**Interfaces:**
- Consumes: `logging.Field`、`logging.writeRecord`、`logging.max_path`、`logging.max_ua`
- Produces:
  - `pub fn redact(arena: Allocator, url: []const u8) Allocator.Error![]const u8`
  - `pub const Record = struct { ip: []const u8, user: ?u64, method: []const u8, path: []const u8, status: u64, bytes: u64, ms: u64, ua: ?[]const u8, err: ?[]const u8 };`
  - `pub const max_fields = 9;`
  - `pub fn fields(r: Record, buf: *[max_fields]logging.Field) []const logging.Field`

- [ ] **Step 1: 失敗するテストを書く**

```zig
//! The `access` lines (spec 2026-12-27-zup-access-log, section 3): what a request was, written when
//! its answer has been sent.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const logging = @import("logging.zig");

const testing = std.testing;

fn expectPath(want: []const u8, url: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(want, try redact(arena_state.allocator(), url));
}

test "a path without a secret is logged as it was sent, without the query" {
    try expectPath("/abc.png", "/abc.png");
    try expectPath("/api/upload", "/api/upload?key=SECRET");
    try expectPath("/A%20b//c", "/A%20b//c?x=1");
    try expectPath("/password/reset", "/password/reset");
    try expectPath("/password/email", "/password/email");
    try expectPath("/", "/?msg=loggedout");
}

test "what follows a reset or a confirmation path is not logged" {
    try expectPath("/password/reset/-", "/password/reset/TOKEN");
    try expectPath("/password/reset/-", "/password/reset/TOKEN/extra?x=1");
    try expectPath("/register/verify/-", "/register/verify/CODE");
    // Under UI_BASE_PATH, and inside a longer path.
    try expectPath("/z/password/reset/-", "/z/password/reset/TOKEN");
    try expectPath("/x/register/verify/-", "/x/register/verify/CODE");
    // Written another way.
    try expectPath("/Password/Reset/-", "/Password/Reset/TOKEN");
    try expectPath("/password/reset/-", "/%70assword/re%73et/TOKEN");
    try expectPath("/password/reset/-", "/password%2Freset%2FTOKEN");
    try expectPath("/password/reset/-", "//password///reset//TOKEN");
    try expectPath("/password/reset/-", "/password/resetTOKEN");
    try expectPath("/\n/password/reset/-", "/%0A/password/reset/TOKEN");
}

test "what follows key= is not logged" {
    try expectPath("/api/upload&key=-", "/api/upload&key=SECRET");
    try expectPath("/api/upload?key=-", "/api/upload%3Fkey=SECRET");
    try expectPath("/a?KEY=-", "/a%3FKEY%3DSECRET");
    // Both: the cut that keeps the least.
    try expectPath("/key=-", "/key=SECRET/password/reset/TOKEN");
    try expectPath("/password/reset/-", "/password/reset/key=SECRET");
}

test "a percent sign that is not an escape stays" {
    try expectPath("/100%", "/100%");
    try expectPath("/%zz", "/%zz");
    try expectPath("/password/reset/-", "/password/reset/%");
}

test "a forged user agent stays one field" {
    var buf: [max_fields]logging.Field = undefined;
    var out: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try logging.writeRecord(&w, .logfmt, 0, .info, "access", fields(.{
        .ip = "203.0.113.5",
        .user = 3,
        .method = "POST",
        .path = "/api/upload",
        .status = 201,
        .bytes = 112,
        .ms = 48,
        .ua = "a\\\" user=1",
        .err = null,
    }, &buf));
    try testing.expectEqualStrings(
        "time=1970-01-01T00:00:00.000Z level=info scope=access ip=203.0.113.5 user=3 method=POST path=/api/upload status=201 bytes=112 ms=48 ua=\"a\\\\\\\" user=1\"\n",
        w.buffered(),
    );
}

test "user, ua and error are left out when there is none" {
    var buf: [max_fields]logging.Field = undefined;
    var out: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try logging.writeRecord(&w, .logfmt, 0, .info, "access", fields(.{ .ip = "unknown", .user = null, .method = "GET", .path = "/a", .status = 404, .bytes = 10, .ms = 0, .ua = null, .err = null }, &buf));
    try testing.expectEqualStrings("time=1970-01-01T00:00:00.000Z level=info scope=access ip=unknown method=GET path=/a status=404 bytes=10 ms=0\n", w.buffered());
    w = .fixed(&out);
    try logging.writeRecord(&w, .logfmt, 0, .info, "access", fields(.{ .ip = "unknown", .user = null, .method = "GET", .path = "/a", .status = 200, .bytes = 10, .ms = 0, .ua = null, .err = "BrokenPipe" }, &buf));
    try testing.expect(std.mem.endsWith(u8, w.buffered(), " ms=0 error=BrokenPipe\n"));
}
```

- [ ] **Step 2: 失敗を確かめる**

`src/all_tests.zig` に `_ = @import("access.zig");` を足して、Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`redact`、`fields` が未定義)

- [ ] **Step 3: 実装する**

import の後に入れる。

```zig
/// What a secret follows in a path (spec, section 3.1).
const token_paths = [_][]const u8{ "/password/reset", "/register/verify" };

/// The path of the request target `url` as it may be logged: never the query, and never what follows
/// a token path or `key=`, on whatever route or host. Matching is on the decoded, lower-case path with
/// repeated slashes as one; a path with nothing to hide is returned as it was sent.
pub fn redact(arena: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const path = url[0 .. std.mem.indexOfScalar(u8, url, '?') orelse url.len];
    const decoded = try arena.alloc(u8, path.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        var c = path[i];
        if (c == '%' and i + 2 < path.len) if (hexByte(path[i + 1 ..][0..2])) |b| {
            c = b;
            i += 2;
        };
        if (c == '/' and n > 0 and decoded[n - 1] == '/') continue;
        decoded[n] = c;
        n += 1;
    }
    // ASCII lower case keeps the length, so a place in one is the same place in the other.
    const lower = try std.ascii.allocLowerString(arena, decoded[0..n]);

    var hide: ?struct { at: usize, mark: []const u8 } = null;
    for (token_paths) |prefix| {
        const at = (std.mem.indexOf(u8, lower, prefix) orelse continue) + prefix.len;
        if (at < lower.len and (hide == null or at < hide.?.at)) hide = .{ .at = at, .mark = "/-" };
    }
    if (std.mem.indexOf(u8, lower, "key=")) |k| {
        const at = k + "key=".len;
        if (hide == null or at < hide.?.at) hide = .{ .at = at, .mark = "-" };
    }
    const h = hide orelse return path;
    return std.mem.concat(arena, u8, &.{ decoded[0..h.at], h.mark });
}

fn hexByte(two: *const [2]u8) ?u8 {
    const hi = std.fmt.charToDigit(two[0], 16) catch return null;
    const lo = std.fmt.charToDigit(two[1], 16) catch return null;
    return hi * 16 + lo;
}

pub const Record = struct {
    ip: []const u8,
    user: ?u64,
    method: []const u8,
    /// As `redact` gave it.
    path: []const u8,
    status: u64,
    bytes: u64,
    ms: u64,
    ua: ?[]const u8,
    err: ?[]const u8,
};

pub const max_fields = 9;

pub fn fields(r: Record, buf: *[max_fields]logging.Field) []const logging.Field {
    var list: std.ArrayList(logging.Field) = .initBuffer(buf);
    list.appendAssumeCapacity(.{ .key = "ip", .value = .{ .str = r.ip } });
    if (r.user) |u| list.appendAssumeCapacity(.{ .key = "user", .value = .{ .num = u } });
    list.appendAssumeCapacity(.{ .key = "method", .value = .{ .str = r.method } });
    list.appendAssumeCapacity(.{ .key = "path", .value = .{ .str = r.path }, .max = logging.max_path });
    list.appendAssumeCapacity(.{ .key = "status", .value = .{ .num = r.status } });
    list.appendAssumeCapacity(.{ .key = "bytes", .value = .{ .num = r.bytes } });
    list.appendAssumeCapacity(.{ .key = "ms", .value = .{ .num = r.ms } });
    if (r.ua) |ua| list.appendAssumeCapacity(.{ .key = "ua", .value = .{ .str = ua }, .max = logging.max_ua });
    if (r.err) |e| list.appendAssumeCapacity(.{ .key = "error", .value = .{ .str = e } });
    return list.items;
}
```

`/a%3FKEY%3DSECRET` の期待値 `/a?KEY=-` のように、伏せるときは解いた後のパス(大文字小文字はそのまま)を出す。

- [ ] **Step 4: 通ることを確かめる**

Run: `mise exec -- zig build test --summary all && mise exec -- zig fmt --check src`
Expected: すべて PASS

- [ ] **Step 5: コミット**

```bash
git add src/access.zig src/all_tests.zig
git commit -m "feat(log): build the access record and redact its path" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 5: ミドルウェアを組み込む

**Files:**
- Modify: `src/access.zig`(`Context`、`Middleware`)
- Modify: `src/server.zig`(`RequestContext`、`serve`、`route`、`handleUi`)
- Modify: `src/web/ui.zig`(`Response.user`、`signedRoute`、`visitorPage`、`visitorPost`、`signIn`、`logout`)
- Modify: `scripts/conn_test.py`

**Interfaces:**
- Consumes: Task 4 の `redact`、`Record`、`fields`、Task 2 の `Config.access_log`
- Produces:
  - `access.Context = struct { start_ms: ?i64 = null, ip: []const u8 = proxy.unknown, user: ?u64 = null, bytes: u64 = 0 }`
  - `server.App(Db).RequestContext`(`req.ctx(Self)` で取る)
  - `ui.Response.user: ?u64 = null`

- [ ] **Step 1: 失敗するテストを書く**

`src/web/ui.zig` のテストの並びに足す(`fixture`、`Fx`、`t0` は同ファイルにある)。

```zig
test "a response names the signed-in user, for the access line" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try testing.expect((try fx.get("/login", null, t0)).user == null);
    const page = try fx.loginPage("/login", t0);
    const bad = try fx.post("/login", try fx.form(page.token, "me%40example.com", "wrong"), page.cookie, t0);
    try testing.expect(bad.user == null);
    const good = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), page.cookie, t0);
    try testing.expectEqual(@as(?u64, 7), good.user);
    const me = fixture.cookiePair(good.set_cookie.?);
    try testing.expectEqual(@as(?u64, 7), (try fx.get("/", me, t0)).user);
    try testing.expectEqual(@as(?u64, 7), (try fx.get("/login", me, t0)).user);
    const out = try fx.signedPost("/logout", me, "", t0);
    try testing.expectEqual(@as(?u64, 7), out.user);
}
```

`fixture.cookiePair` が `pub` でなければ `pub` にする。`cookiePair` と `Fx` の import 名は、ファイル末尾の既存のテストの書き方に合わせる。

`scripts/conn_test.py` の「cutting a slow client logs no error」の直後に足す。

```python
        cut_lines = [l for l in srv.output().splitlines() if " scope=access " in l and " error=" in l]
        check("a cut download has one access line with the error", len(cut_lines) == 1, cut_lines[:3])
```

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`Response` に `user` がない)

- [ ] **Step 3: `ui.zig` を実装する**

`Response` に足す。

```zig
    /// Who the request was from, when a session said so: the `access` line's `user`.
    user: ?u64 = null,
```

`signedRoute` の末尾:

```zig
            var signed_call = call;
            signed_call.viewer = .{ .user = user, .csrf = try arena.dupe(u8, &s.csrf) };
            var resp = try self.answer(signed_call);
            resp.user = user.id;
            return resp;
```

`visitorPage` と `visitorPost` の、サインイン済みの人を `/` に返す行(2 か所とも同じ形):

```zig
            if (a.user) |u| {
                var r = try self.redirect(arena, .see_other, "/");
                r.user = u.id;
                return .{ .answer = r };
            }
```

`signIn` の `r.set_cookie = …;` の後に `r.user = user_id;`。`logout` の `r.set_cookie = clearCookie(req.secure);` の後に `r.user = s.user_id;`。

- [ ] **Step 4: ミドルウェアを書く**

`src/access.zig` の import に `const dusty = @import("dusty");` と `const proxy = @import("proxy.zig");` を足し、`fields` の後に入れる。`all_tests.zig` のモジュールに `dusty` が入っていることは、`server.zig` のテストが今通っていることで分かる。

```zig
/// What the `access` line needs beyond the request and the response. dusty keeps one per request
/// (`req.ctx`): `server.zig` puts the client and the user in it.
pub const Context = struct {
    /// `.awake` milliseconds when the request reached the middleware.
    start_ms: ?i64 = null,
    ip: []const u8 = proxy.unknown,
    user: ?u64 = null,
    /// The size of the body to be sent. Taken before the send, which closes a file and forgets it.
    bytes: u64 = 0,
};

/// The dusty middleware that writes the line once the answer has been sent, or has failed.
pub const Middleware = struct {
    pub const Config = struct { io: Io, enabled: bool };

    config: Config,

    pub fn init(config: Config) !Middleware {
        return .{ .config = config };
    }

    pub fn execute(self: *Middleware, req: *dusty.Request, res: *dusty.Response, executor: anytype) !void {
        _ = req;
        _ = res;
        executor.ctx.start_ms = self.now();
        return executor.next();
    }

    pub fn onHeaders(_: *Middleware, _: *dusty.Request, res: *dusty.Response, ctx: *Context) !void {
        ctx.bytes = if (res.file) |f| f.size else res.body.len;
    }

    pub fn onComplete(self: *Middleware, req: *dusty.Request, res: *dusty.Response, ctx: *Context, err: ?anyerror) void {
        if (!self.config.enabled) return;
        const start = ctx.start_ms orelse return;
        var buf: [max_fields]logging.Field = undefined;
        logging.emit(.info, "access", fields(.{
            .ip = ctx.ip,
            .user = ctx.user,
            .method = req.method.name(),
            // Out of memory: no path rather than one that was not looked at.
            .path = redact(res.arena, req.url) catch "-",
            .status = @backingInt(res.status),
            .bytes = if (req.method == .head) 0 else ctx.bytes,
            .ms = @intCast(@max(self.now() - start, 0)),
            .ua = req.headers.get("user-agent"),
            .err = if (err) |e| @errorName(e) else null,
        }, &buf));
    }

    fn now(self: *const Middleware) i64 {
        return Io.Timestamp.now(self.config.io, .awake).toMilliseconds();
    }
};
```

- [ ] **Step 5: `server.zig` に組み込む**

import に `const access = @import("access.zig");` を足し、`App(Db)` の構造体の中(フィールドの後)に足す。

```zig
        /// What dusty keeps for one request, for the `access` line.
        pub const RequestContext = access.Context;
```

`serve` の `defer server.deinit();` の後を次にする。`router.any` は登録の時点でミドルウェアを写し取るので、順序を変えない。

```zig
            // Before the routes: a route takes the router's middlewares when it is added.
            const middlewares = [_]dusty.Middleware(Self){
                try server.middleware(access.Middleware, .{ .io = self.io, .enabled = self.cfg.access_log }),
            };
            server.router.middlewares = &middlewares;
            // Every method and every path: the routing is `route`.
            server.router.any("/", handler);
            server.router.any("/*path", handler);
```

`route` の先頭を次にする(知らないメソッドの 400 を `copyHeaders` の後へ移し、その行にも `ip` が入るようにする)。

```zig
            const headers = try self.copyHeaders(res.arena, req, res.conn.stream.socket.address);
            req.ctx(Self).ip = headers.client_ip;
            const method = methodOf(req.method) orelse return refuse(res, .bad_request, "Bad Request\n");
```

`handleUi` の、`res.status = statusOf(resp.status);` の前に足す。

```zig
            req.ctx(Self).user = resp.user;
```

- [ ] **Step 6: 確かめる**

```bash
mise exec -- zig build test --summary all && mise exec -- zig fmt --check src
mise exec -- zig build dev-build && scripts/smoke.sh && python3 -I scripts/conn_test.py
```

Expected: すべて PASS。`conn_test.py` の「a cut download has one access line with the error」が 0 本で失敗する場合は、切断が `response.write()` の失敗にならず `onComplete` に `err` が来ていない。出た `access` の行を読んで、事実を利用者に報告する(チェックを消して通さない)。

- [ ] **Step 7: コミット**

```bash
git add src/access.zig src/server.zig src/web/ui.zig src/web/ui_fixture.zig scripts/conn_test.py
git commit -m "feat(log): write an access line for every request" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 6: `audit` の型と出力先、ログインとログアウト

**Files:**
- Create: `src/audit.zig`
- Modify: `src/all_tests.zig`
- Modify: `src/web/ui.zig`(`State.audit`、`Viewer.ip`、`signedRoute`、`loginSubmit`、`signIn`、`logout`)
- Modify: `src/web/password_ui.zig`、`src/web/register_ui.zig`(`signIn` の呼び出しに `via` を足す)
- Modify: `src/web/ui_fixture.zig`(`Trail`)

**Interfaces:**
- Consumes: `logging.Field`、`logging.emit`、`logging.writeRecord`
- Produces:
  - `audit.Event`、`audit.Reason`、`audit.Via`、`audit.Record`、`audit.Sink`、`audit.fields`、`audit.max_fields`
  - `ui.State.audit: audit.Sink`、`ui.Viewer.ip: []const u8`
  - `Ui(Db).signIn(self, arena, req, now_ms, old: ?[]const u8, user_id: u64, stored: []const u8, via: audit.Via) !Response`
  - テスト: `fx.takeAudit() ![]const u8`(前回から後の記録。各行は時刻を除いた logfmt)

- [ ] **Step 1: 失敗するテストを書く**

`src/web/ui.zig` のテストの並びに足す。

```zig
test "sign-in, sign-out and refused sign-ins are recorded, without what was typed" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    _ = try fx.post("/login", try fx.form(page.token, "me%40example.com", "wrong"), page.cookie, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=bad_credentials user=7 ip=203.0.113.5\n", try fx.takeAudit());
    _ = try fx.post("/login", try fx.form(page.token, "nobody%40example.com", "wrong"), page.cookie, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=bad_credentials ip=203.0.113.5\n", try fx.takeAudit());
    const me = try fx.signIn(t0);
    try testing.expectEqualStrings("level=info scope=audit event=login via=password user=7 ip=203.0.113.5\n", try fx.takeAudit());
    _ = try fx.signedPost("/logout", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=logout user=7 ip=203.0.113.5\n", try fx.takeAudit());
}

test "a refused account and a full limit say why" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const good = try fx.form(page.token, "me%40example.com", "correct+horse");
    const states = [_]struct { confirmed: bool, enabled: bool, banned: bool, reason: []const u8 }{
        .{ .confirmed = false, .enabled = true, .banned = false, .reason = "not_confirmed" },
        .{ .confirmed = true, .enabled = false, .banned = false, .reason = "not_approved" },
        .{ .confirmed = true, .enabled = true, .banned = true, .reason = "banned" },
    };
    for (states) |s| {
        fx.db.logins.items[0].confirmed = s.confirmed;
        fx.db.logins.items[0].enabled = s.enabled;
        fx.db.logins.items[0].banned = s.banned;
        _ = try fx.post("/login", good, page.cookie, t0);
        const want = try std.fmt.allocPrint(fx.arena(), "level=warn scope=audit event=login_failed reason={s} user=7 ip=203.0.113.5\n", .{s.reason});
        try testing.expectEqualStrings(want, try fx.takeAudit());
    }
    // The limit is reached before anybody is looked up: no user. (This source has its entry already,
    // so a limit of 0 refuses it.)
    fx.state.sources.max = 0;
    _ = try fx.post("/login", good, page.cookie, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=rate_limited ip=203.0.113.5\n", try fx.takeAudit());
    fx.state.sources.max = 100;
    fx.state.max_places = 0;
    _ = try fx.post("/login", good, page.cookie, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=busy ip=203.0.113.5\n", try fx.takeAudit());
}
```

`fx.db.logins.items[0]` の型に `confirmed`、`enabled`、`banned` があることは、`requests_ui.zig` のテストが `items[0].admin` を書き換えているのと同じ並び。フィールド名が違う場合は `fake_db.zig` に合わせる。

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`takeAudit` がない)

- [ ] **Step 3: `src/audit.zig` を書く**

```zig
//! The `audit` lines (spec 2026-12-27-zup-access-log, section 4): who did what, from where. A record
//! has no field for an address, a password, a key, a session, a token or a code.
const std = @import("std");
const logging = @import("logging.zig");

pub const Event = enum {
    login,
    logout,
    login_failed,
    upload,
    upload_refused,
    delete,
    apikey_reset,
    register,
    register_confirmed,
    password_reset_requested,
    password_reset,
    register_refused,
    password_reset_refused,
    user_banned,
    user_unbanned,
    user_accepted,
    user_rejected,
    user_deleted,
    upload_deleted,
    admin_refused,

    pub fn level(e: Event) std.log.Level {
        return switch (e) {
            .login_failed, .upload_refused, .register_refused, .password_reset_refused, .admin_refused => .warn,
            else => .info,
        };
    }
};

pub const Reason = enum { bad_credentials, banned, not_approved, not_confirmed, rate_limited, busy, missing_api_key, invalid_api_key, quota, honeypot, form, captcha };

/// How a session came about.
pub const Via = enum { password, password_reset, register };

pub const Record = struct {
    event: Event,
    reason: ?Reason = null,
    via: ?Via = null,
    /// Who did it; an admin for the admin events.
    user: ?u64 = null,
    ip: []const u8,
    /// The account an admin acted on.
    target: ?u64 = null,
    target_name: ?[]const u8 = null,
    /// The public name of the upload.
    file: ?[]const u8 = null,
    /// What an admin was refused.
    action: ?[]const u8 = null,
};

/// Where the records go: the log, or a test that reads them.
pub const Sink = struct {
    context: ?*anyopaque = null,
    recordFn: *const fn (context: ?*anyopaque, r: Record) void = toLog,

    pub fn record(self: Sink, r: Record) void {
        self.recordFn(self.context, r);
    }
};

fn toLog(_: ?*anyopaque, r: Record) void {
    var buf: [max_fields]logging.Field = undefined;
    logging.emit(r.event.level(), "audit", fields(r, &buf));
}

pub const max_fields = 9;

pub fn fields(r: Record, buf: *[max_fields]logging.Field) []const logging.Field {
    var list: std.ArrayList(logging.Field) = .initBuffer(buf);
    list.appendAssumeCapacity(.{ .key = "event", .value = .{ .str = @tagName(r.event) } });
    if (r.reason) |v| list.appendAssumeCapacity(.{ .key = "reason", .value = .{ .str = @tagName(v) } });
    if (r.via) |v| list.appendAssumeCapacity(.{ .key = "via", .value = .{ .str = @tagName(v) } });
    if (r.user) |v| list.appendAssumeCapacity(.{ .key = "user", .value = .{ .num = v } });
    list.appendAssumeCapacity(.{ .key = "ip", .value = .{ .str = r.ip } });
    if (r.target) |v| list.appendAssumeCapacity(.{ .key = "target", .value = .{ .num = v } });
    if (r.target_name) |v| list.appendAssumeCapacity(.{ .key = "target_name", .value = .{ .str = v } });
    if (r.file) |v| list.appendAssumeCapacity(.{ .key = "file", .value = .{ .str = v } });
    if (r.action) |v| list.appendAssumeCapacity(.{ .key = "action", .value = .{ .str = v } });
    return list.items;
}

test "the fields of a record, and the level of its event" {
    var buf: [max_fields]logging.Field = undefined;
    var out: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    const r: Record = .{ .event = .admin_refused, .user = 5, .ip = "::1", .target = 6, .action = "delete an upload" };
    try logging.writeRecord(&w, .logfmt, 0, r.event.level(), "audit", fields(r, &buf));
    try std.testing.expectEqualStrings("time=1970-01-01T00:00:00.000Z level=warn scope=audit event=admin_refused user=5 ip=::1 target=6 action=\"delete an upload\"\n", w.buffered());
}
```

`src/all_tests.zig` に `_ = @import("audit.zig");` を足す。

- [ ] **Step 4: テスト用の受け口を書く**

`src/web/ui_fixture.zig` の import に `const audit = @import("../audit.zig");` と `const logging = @import("../logging.zig");` を足し、`Fx` の前に入れる。

```zig
/// Keeps the audit records of a test as their logfmt lines.
pub const Trail = struct {
    out: std.Io.Writer.Allocating,

    pub fn sink(self: *Trail) audit.Sink {
        return .{ .context = self, .recordFn = take };
    }

    fn take(context: ?*anyopaque, r: audit.Record) void {
        const self: *Trail = @ptrCast(@alignCast(context.?));
        var buf: [audit.max_fields]logging.Field = undefined;
        logging.writeRecord(&self.out.writer, .logfmt, 0, r.event.level(), "audit", audit.fields(r, &buf)) catch unreachable;
    }
};
```

`Fx` にフィールド `trail: Trail,` を足す。`setup` の `self.state = …` の後に:

```zig
        self.trail = .{ .out = .init(testing.allocator) };
        self.state.audit = self.trail.sink();
```

`deinit` に `self.trail.out.deinit();`。メソッドを足す。

```zig
    /// The audit records since the last call, each line without its time.
    pub fn takeAudit(self: *Fx) ![]const u8 {
        const out = try std.mem.replaceOwned(u8, self.arena(), self.trail.out.written(), "time=1970-01-01T00:00:00.000Z ", "");
        self.trail.out.clearRetainingCapacity();
        return out;
    }
```

`src/web/ui.zig` に、`fx.state = try State.init(…)` で作り直すテストが 2 つある(1201 行と 1350 行付近)。作り直しの直後に `fx.state.audit = fx.trail.sink();` を足す。

- [ ] **Step 5: `ui.zig` を実装する**

import に `const audit = @import("../audit.zig");`。`State` のフィールドに足す。

```zig
    /// Where the audit records go (spec 2026-12-27-zup-access-log, section 4.1). Uploads use it too.
    audit: audit.Sink = .{},
```

`Viewer`:

```zig
pub const Viewer = struct { user: model.LoginUser, csrf: []const u8, ip: []const u8 = "" };
```

`signedRoute`: `signed_call.viewer = .{ .user = user, .csrf = …, .ip = req.client_ip };`

`loginSubmit` の前に、ヘルパーを 2 つ足す。

```zig
        fn loginFailed(self: Self, req: Request, reason: audit.Reason, user: ?u64) void {
            self.state.audit.record(.{ .event = .login_failed, .reason = reason, .user = user, .ip = req.client_ip });
        }

        /// The audit reason for what `refusal` said.
        fn reasonOf(why: []const u8) audit.Reason {
            if (std.mem.eql(u8, why, msg_not_confirmed)) return .not_confirmed;
            if (std.mem.eql(u8, why, msg_not_activated)) return .not_approved;
            return .banned;
        }
```

`loginSubmit` の各拒否に記録を足す。

```zig
            if (self.state.sources.tryAcquire(self.io, now_ms, source)) |seconds| {
                self.loginFailed(req, .rate_limited, null);
                return self.tooMany(arena, &token, email, seconds);
            }
            // Then a place in the line …(既存のコメントは残す)
            if (!self.state.takePlace()) {
                self.loginFailed(req, .busy, null);
                var r = try self.loginAgain(arena, &token, email, .service_unavailable, msg_busy);
                r.retry_after = "5";
                return r;
            }
            defer self.state.leavePlace();
            const key = throttle.keyFor(email, &source);
            // …(既存のコメントは残す)
            if (self.state.throttle.tryAcquire(self.io, now_ms, key)) |seconds| {
                self.loginFailed(req, .rate_limited, null);
                return self.tooMany(arena, &token, email, seconds);
            }
```

```zig
            if (!matched) {
                self.loginFailed(req, .bad_credentials, if (found) |u| u.id else null);
                return self.loginAgain(arena, &token, email, .unauthorized, msg_bad_credentials);
            }
            const user = found.?;
            // Only now, with the right password in hand, is the state of the account told.
            if (self.refusal(user)) |why| {
                self.state.throttle.release(self.io, key); // not a guess at the password
                self.loginFailed(req, reasonOf(why), user.id);
                return self.loginAgain(arena, &token, email, .forbidden, why);
            }
```

末尾は `return self.signIn(arena, req, now_ms, v.sid, user.id, stored, .password);`。

`signIn`: 引数の末尾に `via: audit.Via` を足し、セッションを作った後に記録する。

```zig
            const created = try self.state.sessions.create(self.io, now_ms, user_id, password.fingerprint(stored));
            self.state.audit.record(.{ .event = .login, .via = via, .user = user_id, .ip = req.client_ip });
```

`logout`: `self.state.sessions.destroy(self.io, sid);` の後に:

```zig
            self.state.audit.record(.{ .event = .logout, .user = s.user_id, .ip = req.client_ip });
```

呼び出し側: `password_ui.zig` の `signIn` に `, .password_reset`、`register_ui.zig` の 2 か所に `, .register` を足す。

- [ ] **Step 6: 確かめる**

Run: `mise exec -- zig build test --summary all && mise exec -- zig fmt --check src`
Expected: すべて PASS。テストの標準エラー出力に `scope=audit` の行が出ていたら、受け口を付け忘れた `State` がある。

- [ ] **Step 7: コミット**

```bash
git add src/audit.zig src/all_tests.zig src/web/
git commit -m "feat(log): record sign-ins, sign-outs and refused sign-ins" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 7: 登録とパスワードのリセットの記録

**Files:**
- Modify: `src/web/register_ui.zig`(`submit`、`verify`)
- Modify: `src/web/password_ui.zig`(`logLimited`、`setSubmit`、`requestSubmit`、`sendLink`)
- Modify: `scripts/e2e.sh`(563、564、646、647、649 行付近)

**Interfaces:**
- Consumes: Task 6 の `self.state.audit.record(audit.Record)`、`fx.takeAudit()`
- Produces: なし

- [ ] **Step 1: 失敗するテストを書く**

`register_ui.zig` の末尾に足す(`openForm`、`send`、`sendWith`、`codeOf`、`waited`、`refused_reply` は同ファイルのテスト用の定義)。

```zig
test "registrations and refused posts are recorded" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    _ = try send(&fx, form, .{ .honey = "bot" }, "203.0.113.5", waited);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=honeypot ip=203.0.113.5\n", try fx.takeAudit());
    _ = try send(&fx, form, .{}, "203.0.113.5", t0 + 2_000);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=form ip=203.0.113.5\n", try fx.takeAudit());
    // A mistake in the form is not recorded.
    _ = try send(&fx, form, .{ .name = "me" }, "203.0.113.5", waited);
    try testing.expectEqualStrings("", try fx.takeAudit());

    _ = try send(&fx, form, .{}, "203.0.113.5", waited);
    const id = fx.db.logins.items[1].id;
    const made = try std.fmt.allocPrint(fx.arena(), "level=info scope=audit event=register user={d} ip=203.0.113.5\n", .{id});
    try testing.expectEqualStrings(made, try fx.takeAudit());
    _ = try box.sent();
    const link = try std.fmt.allocPrint(fx.arena(), "/z/register/verify/{s}", .{codeOf(box.mail(0).body)});
    _ = try fx.get(link, null, waited);
    const confirmed = try std.fmt.allocPrint(fx.arena(), "level=info scope=audit event=register_confirmed user={d} ip=203.0.113.5\n", .{id});
    try testing.expectEqualStrings(confirmed, try fx.takeAudit());

    // Four posts so far: the sixth of the minute is over the limit.
    _ = try send(&fx, form, .{ .honey = "bot" }, "203.0.113.5", waited);
    _ = try fx.takeAudit();
    _ = try send(&fx, form, .{}, "203.0.113.5", waited);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=rate_limited ip=203.0.113.5\n", try fx.takeAudit());
}

test "a post the captcha stops is recorded" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .reply = refused_reply };
    fc.install(&fx);
    const form = try openForm(&fx, t0);
    _ = try send(&fx, form, .{ .token = "bad" }, "203.0.113.5", waited);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=captcha ip=203.0.113.5\n", try fx.takeAudit());
}

test "the first account: the registration, then the sign-in it starts" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    fx.db.logins.clearRetainingCapacity();
    const form = try openForm(&fx, t0);
    _ = try send(&fx, form, .{}, "203.0.113.5", waited);
    const id = fx.db.logins.items[0].id;
    const want = try std.fmt.allocPrint(fx.arena(), "level=info scope=audit event=register user={d} ip=203.0.113.5\nlevel=info scope=audit event=login via=register user={d} ip=203.0.113.5\n", .{ id, id });
    try testing.expectEqualStrings(want, try fx.takeAudit());
}
```

`password_ui.zig` の末尾に足す(`ask`、`askWith`、`mailedToken`、`setPassword` は同ファイルのテスト用の定義)。

```zig
test "reset requests are recorded for accounts, and refusals for anybody" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    _ = try ask(&fx, "nobody%40example.com", "203.0.113.5", t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
    _ = try ask(&fx, "me%40example.com", "203.0.113.5", t0);
    try testing.expectEqualStrings("level=info scope=audit event=password_reset_requested user=7 ip=203.0.113.5\n", try fx.takeAudit());
    // Two posts so far: the sixth of the minute is over the source's limit.
    for (0..3) |_| _ = try ask(&fx, "nobody%40example.com", "203.0.113.5", t0);
    _ = try ask(&fx, "me%40example.com", "203.0.113.5", t0);
    try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=rate_limited ip=203.0.113.5\n", try fx.takeAudit());
    // The address has had one mail of its three.
    _ = try ask(&fx, "me%40example.com", "203.0.113.6", t0);
    _ = try ask(&fx, "me%40example.com", "203.0.113.6", t0);
    _ = try fx.takeAudit();
    _ = try ask(&fx, "me%40example.com", "203.0.113.6", t0);
    try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=rate_limited ip=203.0.113.6\n", try fx.takeAudit());
}

test "a request the captcha stops is recorded" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    var fc: fixture.FakeCaptcha = .{ .reply = refused_reply };
    fc.install(&fx);
    _ = try askWith(&fx, "me%40example.com", "bad", "203.0.113.5", t0);
    try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=captcha ip=203.0.113.5\n", try fx.takeAudit());
}

test "a new password is recorded, then the sign-in it starts" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    _ = try fx.takeAudit();
    _ = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", t0);
    try testing.expectEqualStrings("level=info scope=audit event=password_reset user=7 ip=203.0.113.5\nlevel=info scope=audit event=login via=password_reset user=7 ip=203.0.113.5\n", try fx.takeAudit());
}
```

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: 足した期待値がすべて空文字との不一致で FAIL(入力の間違いと、アカウントのないアドレスの 2 つは、この時点でも通る)

- [ ] **Step 3: `register_ui.zig` を実装する**

`submit` の前に足す(`ip` は `req.client_ip`)。

```zig
fn refusedPost(self: anytype, req: ui.Request, reason: audit.Reason) void {
    self.state.audit.record(.{ .event = .register_refused, .reason = reason, .ip = req.client_ip });
}
```

import に `const audit = @import("../audit.zig");`。置き換え:

- レート制限の `log.warn("register: rate limited a post from …")` → `refusedPost(self, req, .rate_limited);`
- `log.warn("register: the honeypot was filled in by …")` → `refusedPost(self, req, .honeypot);`
- `log.warn("register: a form that was …")` → `refusedPost(self, req, .form);`
- captcha の分岐:

```zig
            .rejected => {
                refusedPost(self, req, .captcha);
                return again(self, arena, &v.token, now_ms, .unprocessable_entity, name, email, kept, msg_captcha);
            },
            .unavailable => {
                refusedPost(self, req, .captcha);
                return again(self, arena, &v.token, now_ms, .service_unavailable, name, email, kept, msg_captcha_unavailable);
            },
```

- `log.info("register: user {d} created", …)` → `self.state.audit.record(.{ .event = .register, .user = registered.id, .ip = req.client_ip });`
- `verify` の `log.info("register: user {d} confirmed", …)` → `verify` は `req` を受け取っていないので、引数に `ip: []const u8` を足し(`handle` の呼び出し側で `req.client_ip` を渡す)、`self.state.audit.record(.{ .event = .register_confirmed, .user = user.id, .ip = ip });`

使わなくなった `const log` は消す(ほかに呼び出しが残るなら残す)。

- [ ] **Step 4: `password_ui.zig` を実装する**

`logLimited` を次に置き換える。

```zig
/// The source only: never the address that was asked for.
fn refusedPost(self: anytype, client_ip: []const u8, reason: audit.Reason) void {
    self.state.audit.record(.{ .event = .password_reset_refused, .reason = reason, .ip = client_ip });
}
```

- `logLimited(req.client_ip)` の 3 か所(`setSubmit`、`requestSubmit`、`sendLink`)→ `refusedPost(self, req.client_ip, .rate_limited)`。`sendLink` は `return refusedPost(self, req.client_ip, .rate_limited);`
- `requestSubmit` の captcha の `.rejected` と `.unavailable` の両方に `refusedPost(self, req.client_ip, .captcha);`(Step 3 の形)
- `log.info("password reset: user {d} set a new password", …)` → `self.state.audit.record(.{ .event = .password_reset, .user = user.id, .ip = req.client_ip });`
- `log.info("password reset: link requested for user {d}", …)` → `self.state.audit.record(.{ .event = .password_reset_requested, .user = user.id, .ip = req.client_ip });`
- トークンを保存できなかった `log.warn` は、そのまま残す。

- [ ] **Step 5: e2e のチェックを直す**

```sh
  check "reset: the request is logged" "1" "$(grep -c ' event=password_reset_requested user=90 ' "$WORK/server-18088.log")"
  check "reset: the reset is logged" "1" "$(grep -c ' event=password_reset user=90 ' "$WORK/server-18088.log")"
```

```sh
  check "log: the account is logged" "1" "$(grep -c " event=register user=$GNEW " "$WORK/server-18089.log")"
  check "log: the confirmation is logged" "1" "$(grep -c " event=register_confirmed user=$GNEW " "$WORK/server-18089.log")"
```

649 行付近の「refused posts」は、条件の `grep -c -e … -e …` を次にする。

```sh
grep -c -E ' event=register_refused reason=(honeypot|form) ip=' "$WORK/server-18089.log"
```

- [ ] **Step 6: 確かめる**

Run: `mise exec -- zig build test --summary all && mise exec -- zig fmt --check src`
Expected: すべて PASS

- [ ] **Step 7: コミット**

```bash
git add src/web/register_ui.zig src/web/password_ui.zig scripts/e2e.sh
git commit -m "feat(log): record registrations and password resets" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 8: 管理者の操作の記録

**Files:**
- Modify: `src/web/admin_ui.zig`(`refused`、`setBanned`、`deleteUpload`、`deleteUser`)
- Modify: `src/web/requests_ui.zig`(`accept`、`reject`)
- Modify: `scripts/e2e.sh`(501〜505、648 行付近)

**Interfaces:**
- Consumes: `ui.Viewer.ip`、`self.state.audit.record`、`fx.takeAudit()`
- Produces: なし

- [ ] **Step 1: 失敗するテストを書く**

`admin_ui.zig` の末尾に足す(`cast` は #7 "me"、#1、#2 "boss" が管理者、#8 "user" が一般。`seed` は行とファイルを作る)。

```zig
test "what an admin does is recorded with the target, and what is refused too" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    for ([_][]const u8{ "aaa.png", "bbb.png", "ccc.png" }) |name| try seed(&fx, 8, name);
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    // Asking is not doing.
    _ = try fx.get("/a/users/8/delete", me, t0);
    try testing.expectEqualStrings("", try fx.takeAudit());

    _ = try fx.signedPost("/a/users/2/ban", me, "", t0);
    try testing.expectEqualStrings("level=warn scope=audit event=admin_refused user=7 ip=203.0.113.5 target=2 action=ban\n", try fx.takeAudit());
    _ = try fx.signedPost("/a/users/8/ban", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_banned user=7 ip=203.0.113.5 target=8 target_name=user\n", try fx.takeAudit());
    _ = try fx.signedPost("/a/users/8/unban", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_unbanned user=7 ip=203.0.113.5 target=8 target_name=user\n", try fx.takeAudit());
    _ = try fx.signedPost("/a/users/8/uploads/aaa.png/delete", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=upload_deleted user=7 ip=203.0.113.5 target=8 target_name=user file=aaa.png\n", try fx.takeAudit());
    // One record for the account, none for each of its files.
    _ = try fx.signedPost("/a/users/8/delete", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_deleted user=7 ip=203.0.113.5 target=8 target_name=user\n", try fx.takeAudit());
}
```

`requests_ui.zig` の末尾に足す。

```zig
test "accepting and rejecting a request are recorded" {
    var fx: Fx = undefined;
    var box: Mailbox = undefined;
    try cast(&fx, &box, "/z");
    defer fx.deinit();
    defer box.deinit();
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    _ = try fx.get("/z/a/users/9/reject", me, t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
    _ = try fx.signedPost("/z/a/users/8/accept", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_accepted user=7 ip=203.0.113.5 target=8 target_name=waiting\n", try fx.takeAudit());
    _ = try fx.signedPost("/z/a/users/9/reject", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_rejected user=7 ip=203.0.113.5 target=9 target_name=later\n", try fx.takeAudit());
}
```

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: 期待の行が空文字との不一致で FAIL

- [ ] **Step 3: 実装する**

`admin_ui.zig`(`refused` の `log.warn` を置き換える):

```zig
/// A refused write is recorded; a GET that only asks is answered the same way but nothing was tried.
pub fn refused(self: anytype, arena: Allocator, v: ui.Viewer, id: u64, action: []const u8, write: bool) !ui.Response {
    if (write) self.state.audit.record(.{ .event = .admin_refused, .user = v.user.id, .ip = v.ip, .target = id, .action = action });
    return self.refused(arena);
}
```

`setBanned` の `log.info`:

```zig
    self.state.audit.record(.{ .event = if (banned_now) .user_banned else .user_unbanned, .user = v.user.id, .ip = v.ip, .target = id, .target_name = target.name });
```

`deleteUpload` の `log.info`:

```zig
    self.state.audit.record(.{ .event = .upload_deleted, .user = v.user.id, .ip = v.ip, .target = id, .target_name = target.name, .file = up.name });
```

`deleteUser` の最後の `log.info`:

```zig
    self.state.audit.record(.{ .event = .user_deleted, .user = v.user.id, .ip = v.ip, .target = id, .target_name = target.name });
```

`alreadyGone` の `log.warn` と、`removeUserDirs` の `log.warn` は残す(不整合と失敗の警告)。

`requests_ui.zig`: `accept` と `reject` の `log.info` を置き換える。

```zig
    self.state.audit.record(.{ .event = .user_accepted, .user = v.user.id, .ip = v.ip, .target = id, .target_name = target.name });
```

```zig
    self.state.audit.record(.{ .event = .user_rejected, .user = v.user.id, .ip = v.ip, .target = id, .target_name = target.name });
```

使わなくなった `const log` は消す。

- [ ] **Step 4: e2e のチェックを直す**

```sh
check "admin: the ban is logged once" "1" "$(grep -c -E ' event=user_banned user=5 ip=[^ ]+ target=6 target_name="go\\nne"' "$WORK/server.log")"
check "admin: the unban is logged" "1" "$(grep -c -E ' event=user_unbanned user=5 ip=[^ ]+ target=6 target_name="go\\nne"' "$WORK/server.log")"
check "admin: the upload deletion is logged" "1" "$(grep -c -E " event=upload_deleted user=5 ip=[^ ]+ target=6 target_name=\"go\\\\nne\" file=$G2" "$WORK/server.log")"
check "admin: the user deletion is logged" "1" "$(grep -c -E ' event=user_deleted user=5 ip=[^ ]+ target=6 target_name="go\\nne"' "$WORK/server.log")"
check "admin: refusals are logged" "3" "$(grep -c ' event=admin_refused user=5 ' "$WORK/server.log")"
```

648 行付近:

```sh
  check "log: the approval and the rejection are logged" "2" "$(grep -c -E " event=user_accepted user=5 ip=[^ ]+ target=$GNEW | event=user_rejected user=5 ip=[^ ]+ target=9091 " "$WORK/server-18089.log")"
```

二重引用符の中の 4 個の `\` は、grep には 2 個(正規表現で `\` 1 文字)として届く。

- [ ] **Step 5: 確かめる**

Run: `mise exec -- zig build test --summary all && mise exec -- zig fmt --check src`
Expected: すべて PASS

- [ ] **Step 6: コミット**

```bash
git add src/web/admin_ui.zig src/web/requests_ui.zig scripts/e2e.sh
git commit -m "feat(log): record what admins do and are refused" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 9: 削除、API キーの再発行、アップロードの記録

**Files:**
- Modify: `src/web/uploads_ui.zig`(`deleteOne`、`deleteExisting`、`deleteAll`)
- Modify: `src/web/admin_ui.zig`(`deleteUser` の `Rows.delete` の引数)
- Modify: `src/web/account_ui.zig`(`resetKey`)
- Modify: `src/upload.zig`(`Reply`、`handle`)
- Modify: `src/audit.zig`(`ofUpload`)
- Modify: `src/server.zig`(`handleUpload`)

**Interfaces:**
- Consumes: `ui.State.audit`、`ui.Viewer.ip`、`access.Context.user`
- Produces:
  - `upload.Reply = struct { status: u16, body: []const u8, user: ?u64 = null, refused: ?audit.Reason = null, file: ?[]const u8 = null }`
  - `audit.ofUpload(user: ?u64, refused: ?Reason, file: ?[]const u8, ip: []const u8) ?Record`
  - `deleteExisting` の `rows.delete(id: u64, name: []const u8) !bool`

- [ ] **Step 1: 失敗するテストを書く**

`src/upload.zig` の末尾(`Harness`、`key_part`、`filePart`、`body` はファイル内にある):

```zig
test "the reply says who sent it, why it was refused and what was stored" {
    const h = try Harness.init();
    defer h.deinit();
    const ok = try h.run(body(key_part, filePart("a.txt", "hello")), null);
    try testing.expectEqual(@as(u16, 201), ok.status);
    try testing.expectEqual(@as(?u64, 7), ok.user);
    try testing.expect(ok.refused == null);
    try testing.expect(std.mem.indexOf(u8, ok.body, ok.file.?) != null);
    // The same file again: nothing new is stored, and the answer names it all the same.
    const again = try h.run(body(key_part, filePart("a.txt", "hello")), null);
    try testing.expectEqualStrings(ok.file.?, again.file.?);

    const none = try h.run(body("", filePart("a.txt", "hello")), null);
    try testing.expectEqual(audit.Reason.missing_api_key, none.refused.?);
    try testing.expect(none.user == null and none.file == null);
    const wrong = try h.run(body("", filePart("a.txt", "hello")), "nope");
    try testing.expectEqual(audit.Reason.invalid_api_key, wrong.refused.?);
    try testing.expect(wrong.user == null);
    // Not an authentication refusal: the sender is known, nothing is recorded.
    const empty = try h.run(body(key_part, ""), null);
    try testing.expectEqual(@as(u16, 400), empty.status);
    try testing.expectEqual(@as(?u64, 7), empty.user);
    try testing.expect(empty.refused == null and empty.file == null);
}
```

`body(key_part, "")` が解析できる形でない場合は、既存の「ファイルがない」テストの本文をそのまま使う。

同じファイルの、`banned`、`email_not_confirmed`、`account_not_approved`、容量超過を確かめている既存のテストそれぞれに、`refused` と `user` の確認を足す(期待する `refused` は順に `.banned`、`.not_confirmed`、`.not_approved`、`.quota`、`user` はそのテストの利用者の番号)。例:

```zig
    try testing.expectEqual(audit.Reason.banned, reply.refused.?);
    try testing.expectEqual(@as(?u64, 7), reply.user);
```

`src/audit.zig`:

```zig
test "an upload is recorded when it was stored or refused for who sent it" {
    try std.testing.expectEqual(Event.upload, ofUpload(7, null, "a.txt", "ip").?.event);
    try std.testing.expectEqualStrings("a.txt", ofUpload(7, null, "a.txt", "ip").?.file.?);
    const r = ofUpload(null, .invalid_api_key, null, "ip").?;
    try std.testing.expectEqual(Event.upload_refused, r.event);
    try std.testing.expectEqual(Reason.invalid_api_key, r.reason.?);
    try std.testing.expect(ofUpload(7, null, null, "ip") == null);
}
```

`src/web/uploads_ui.zig` の末尾:

```zig
test "a deletion is recorded, and delete all records every file" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    for ([_][]const u8{ "aaa.png", "bbb.png", "ccc.png" }) |name| try fx.db.seedUploadAt(7, name, name, 4, 1);
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    _ = try fx.signedPost("/u/uploads/aaa.png/delete", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=delete user=7 ip=203.0.113.5 file=aaa.png\n", try fx.takeAudit());
    _ = try fx.signedPost("/u/uploads/delete", me, "", t0);
    const all = try fx.takeAudit();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, all, "level=info scope=audit event=delete user=7 ip=203.0.113.5 file="));
    for ([_][]const u8{ "file=bbb.png\n", "file=ccc.png\n" }) |line| try testing.expect(std.mem.indexOf(u8, all, line) != null);
}
```

`src/web/account_ui.zig` の末尾:

```zig
test "a new API key is recorded, and the key is not" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    _ = try fx.signedPost("/u/resetkey", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=apikey_reset user=7 ip=203.0.113.5\n", try fx.takeAudit());
}
```

- [ ] **Step 2: 失敗を確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`Reply.user`、`ofUpload` がない)

- [ ] **Step 3: `audit.zig` に足す**

```zig
/// The record of an upload's answer; null when there is nothing to record (a bad request, say).
pub fn ofUpload(user: ?u64, refused: ?Reason, file: ?[]const u8, ip: []const u8) ?Record {
    if (refused) |why| return .{ .event = .upload_refused, .reason = why, .user = user, .ip = ip };
    if (file) |name| return .{ .event = .upload, .user = user, .file = name, .ip = ip };
    return null;
}
```

- [ ] **Step 4: `upload.zig` を実装する**

import に `const audit = @import("audit.zig");`。`Reply` に足す。

```zig
    /// The account of the key, when the key named one.
    user: ?u64 = null,
    /// Why the sender was refused.
    refused: ?audit.Reason = null,
    /// The public name the answer gives.
    file: ?[]const u8 = null,
```

`errReply` の後に足す。

```zig
fn refuseReply(arena: std.mem.Allocator, status: u16, message: []const u8, why: audit.Reason) !Reply {
    var r = try errReply(arena, status, message);
    r.refused = why;
    return r;
}
```

今の `pub fn handle` の名前を `fn run` にして(`pub` を外す)、引数の末尾に `account: *?u64` を足し、次の `handle` を置く。

```zig
/// Handles one upload. Unexpected failures (DB, filesystem) are returned as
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
) !Reply {
    var account: ?u64 = null;
    var reply = try run(arena, io, rng, cfg, db, root, parser, req, &account);
    reply.user = account;
    return reply;
}
```

`run` の中:

```zig
                error.PartTooLarge => return refuseReply(arena, 401, "invalid_api_key", .invalid_api_key),
```

```zig
    const k = key orelse return refuseReply(arena, 401, "missing_api_key", .missing_api_key);
    const user = (try db.findUserByApiKey(arena, k)) orelse return refuseReply(arena, 401, "invalid_api_key", .invalid_api_key);
    account.* = user.id;
    if (cfg.require_email_verification and !user.confirmed) return refuseReply(arena, 401, "email_not_confirmed", .not_confirmed);
    if (cfg.require_user_approval and !user.enabled) return refuseReply(arena, 401, "account_not_approved", .not_approved);
    if (user.banned) return refuseReply(arena, 401, "user_banned", .banned);
```

`quotaReply`:

```zig
fn quotaReply(arena: std.mem.Allocator, cfg: *const Config) !Reply {
    return refuseReply(arena, 403, try limitMessage(arena, "You have reached the per-user storage quota of ", cfg.user_storage_quota, "."), .quota);
}
```

`success` の `return`:

```zig
    return .{ .status = 201, .body = try json.uploadResult(arena, url, delete_url), .file = name };
```

- [ ] **Step 5: 削除とキーの再発行を実装する**

`uploads_ui.zig`(import に `const audit = @import("../audit.zig");`):

`deleteOne` の `removeFiles` の前に:

```zig
    self.state.audit.record(.{ .event = .delete, .user = v.user.id, .ip = v.ip, .file = up.name });
```

`deleteExisting` の呼び出しを `rows.delete(up.id, up.name)` にし、説明のコメントの `rows.delete(id)` を `rows.delete(id, name)` に直す。`deleteAll` の `Own`:

```zig
    const Own = struct {
        db: Db,
        user_id: u64,
        sink: audit.Sink,
        ip: []const u8,
        pub fn delete(own: @This(), id: u64, name: []const u8) !bool {
            try own.db.deleteUpload(id, own.user_id);
            own.sink.record(.{ .event = .delete, .user = own.user_id, .ip = own.ip, .file = name });
            return true;
        }
    };
    try deleteExisting(self, arena, v.user.id, Own{ .db = self.db, .user_id = v.user.id, .sink = self.state.audit, .ip = v.ip });
```

`admin_ui.zig` の `Rows`:

```zig
        pub fn delete(rows: @This(), upload_id: u64, _: []const u8) !bool {
            return rows.db.adminDeleteUpload(rows.actor, rows.target, upload_id);
        }
```

`account_ui.zig` の `resetKey` の、`while` を抜けた直後に:

```zig
    self.state.audit.record(.{ .event = .apikey_reset, .user = v.user.id, .ip = v.ip });
```

- [ ] **Step 6: `server.zig` で記録する**

import に `const audit = @import("audit.zig");`。`handleUpload` の `.retry_after` の分岐の先頭に:

```zig
                    self.ui.audit.record(.{ .event = .upload_refused, .reason = .rate_limited, .ip = headers.client_ip });
```

末尾の `status = result.status;` の後に:

```zig
            req.ctx(Self).user = result.user;
            if (audit.ofUpload(result.user, result.refused, result.file, headers.client_ip)) |r| self.ui.audit.record(r);
```

次の 3 つは、`audit` に記録しない(`access` の行には出る): `Content-Length` が大きすぎる 413、boundary がない 400、`route()` の `MAX_REQUESTS_PER_IP` による 429(同時リクエスト数の上限で、回数制限ではない)。

- [ ] **Step 7: 確かめる**

Run: `mise exec -- zig build test --summary all && mise exec -- zig fmt --check src`
Expected: すべて PASS

- [ ] **Step 8: コミット**

```bash
git add src/upload.zig src/audit.zig src/server.zig src/web/
git commit -m "feat(log): record uploads, deletions and new API keys" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 10: e2e の確認と文書

**Files:**
- Modify: `scripts/e2e.sh`(データベース停止のチェックより前に追加)
- Modify: `docs/ops.md`、`deploy/zup.env.example`、`deploy/docker/zup.env.example`、`docs/docker.md`

**Interfaces:**
- Consumes: これまでのすべて
- Produces: なし

- [ ] **Step 1: e2e のチェックを足す**

`# Outage:` のコメントの直前に入れる。`start_extra`、`stop_extra`、`H`、`U`、`check` は `e2e.sh` にある。ポート 18095 と 18096 が、ファイル内で未使用であることを `grep -n -E '1809[56]' scripts/e2e.sh` で確かめる。使われていれば、空いている番号にする。`extra_url`、`extra_host` は、既存の追加インスタンスへのリクエストの書き方(`G=…` など)に合わせる。

```sh
# ---- the log (spec 2026-12-27-zup-access-log) -------------------------------------------------------
lines() { wc -l < "$WORK/server.log" | tr -d ' '; }
before=$(lines)
curl -s -m 5 -o /dev/null -H "$H" -A "$(printf 'x" user=1 \\ a=b \200\377')" "$U/log-ua"
sleep 0.5
check "log: a forged user agent adds one line" "1" "$(($(lines) - before))"
check "log: and stays one field" "1" "$(grep -c -F "$(printf 'ua="x\\" user=1 \\\\ a=b \357\277\275\357\277\275"')" "$WORK/server.log")"

before=$(lines)
curl -s -m 5 -o /dev/null -H "$H" "$U/%0A/password/reset/sekrit-token-123"
sleep 0.5
check "log: a path with a newline in it adds one line" "1" "$(($(lines) - before))"
check "log: with the token hidden" "1" "$(grep -c -F 'path="/\n/password/reset/-"' "$WORK/server.log")"

printf '0123456789\n' > "$WORK/logged"
R=$(curl -s -m 10 -F key=E2EKEY -F "file=@$WORK/logged;filename=logged.txt" "$U/api/upload")
LOGGED=$(json_name "$R")
curl -s -m 5 -o /dev/null -I -H "$H" "$U/$LOGGED"
curl -s -m 5 -o /dev/null -H "$H" -H 'Range: bytes=0-3' "$U/$LOGGED"
sleep 0.5
check "log: HEAD counts no body" "yes" "$(grep -q -E " method=HEAD path=/$LOGGED status=200 bytes=0 " "$WORK/server.log" && echo yes || echo no)"
check "log: a range counts its own length" "yes" "$(grep -q -E " method=GET path=/$LOGGED status=206 bytes=4 " "$WORK/server.log" && echo yes || echo no)"

check "log: uploads are recorded" "yes" "$(grep -q -E ' scope=audit event=upload user=[0-9]+ ip=[^ ]+ file=' "$WORK/server.log" && echo yes || echo no)"
check "log: no API key and no token in any server log" "0" "$(cat "$WORK"/server*.log | grep -c -e 'E2EKEY' -e 'sekrit-token-123' -e '?key=')"

start_extra 18095 LOG_FORMAT=json
J="http://127.0.0.1:18095"
seq 1 40 | xargs -P 20 -I{} curl -s -m 20 -o /dev/null -A 'x" y={}' -F key=E2EKEY -F "file=@$WORK/rand.bin;filename=j{}.bin" "$J/api/upload?key=E2EKEY"
sleep 0.5
stop_extra
check "log: every JSON line parses" "ok" "$(jq -R 'fromjson' "$WORK/server-18095.log" >/dev/null 2>&1 && echo ok || echo bad)"
check "log: 40 uploads at once, 40 access lines" "40" "$(jq -c 'select(.scope == "access" and .path == "/api/upload")' "$WORK/server-18095.log" 2>/dev/null | wc -l | tr -d ' ')"
check "log: the JSON has no API key" "0" "$(grep -c 'E2EKEY' "$WORK/server-18095.log")"

start_extra 18096 ACCESS_LOG=false
printf 'quiet' > "$WORK/quiet"
curl -s -m 10 -o /dev/null -F key=E2EKEY -F "file=@$WORK/quiet;filename=quiet.txt" "http://127.0.0.1:18096/api/upload"
sleep 0.5
stop_extra
check "log: ACCESS_LOG=false writes no access line" "0" "$(grep -c ' scope=access ' "$WORK/server-18096.log")"
check "log: and still records the upload" "1" "$(grep -c ' event=upload ' "$WORK/server-18096.log")"
```

`/api/upload` は `UPLOAD_URL` のホストを要求しないので、`Host` は指定しない。`jq` の行数は、その時点の `server-18095.log` の実際の中身で確かめる。

- [ ] **Step 2: 流す**

Task 3 の Step 3 と同じ手順で、`scripts/smoke.sh`、`scripts/conn_test.py`、`scripts/e2e.sh`、`scripts/docker-smoke.sh` を流す。

Expected: `0 failed`。失敗は、条件を緩めて通さず、ログの実際の行を読んで直す。

新しいチェックが本当に働くことを 1 つ確かめる: 一時的に `src/access.zig` の `.path = redact(…)` を `.path = req.url,` に変えて `e2e.sh` を流し、「with the token hidden」と「no API key and no token」が FAIL することを確かめて、元に戻す(`git diff --stat src/access.zig` が空になること)。

- [ ] **Step 3: 文書を書く**

`docs/ops.md` の `## 接続の守り` の直前に、節を足す。

```markdown
## ログ

zup のすべてのログは、標準エラー出力に 1 行 1 記録で出る(起動に失敗したときの Zig の `error: …` と、異常終了のスタックトレースだけは、この形式の外)。

- `LOG_FORMAT`: `logfmt`(既定)か `json`。ほかの値では起動しない。
- `ACCESS_LOG`: 既定 `true`。`false` は `access` の行だけを止める。`audit` は止まらない。

```
time=2026-12-27T04:03:26.474Z level=info scope=access ip=203.0.113.5 user=3 method=POST path=/api/upload status=201 bytes=112 ms=48 ua=ShareX/17.0
time=2026-12-27T04:03:27.010Z level=warn scope=audit event=login_failed reason=bad_credentials user=3 ip=203.0.113.5
```

`access` は、処理まで届いたリクエストごとに 1 行。`bytes` は zup が送る予定の本文の長さ(`HEAD` は 0。`SENDFILE_METHOD` が `x-accel`、`x-sendfile` のときは、ファイルは前段が送るので、ダウンロードも 0)、`ms` は処理の開始から送信の完了まで。`path` は、クエリ文字列を落とし、`/password/reset`、`/register/verify`、`key=` の後ろを `-` にする。送信に失敗すると `error=` が付く。接続の上限やヘッダの解析で、処理の手前で断ったものは出ない(Issue #49)。

`audit` の event:

| event | level | 項目(`ip` は全部に付く) |
|---|---|---|
| `login` | info | `user`、`via`(`password`、`password_reset`、`register`) |
| `logout` | info | `user` |
| `login_failed` | warn | `reason`(`bad_credentials`、`banned`、`not_approved`、`not_confirmed`、`rate_limited`、`busy`)、分かれば `user` |
| `upload` | info | `user`、`file` |
| `upload_refused` | warn | `reason`(`missing_api_key`、`invalid_api_key`、`banned`、`not_approved`、`not_confirmed`、`quota`、`rate_limited`)、分かれば `user` |
| `delete`、`apikey_reset` | info | `user`(`delete` は `file` も) |
| `register`、`register_confirmed`、`password_reset_requested`、`password_reset` | info | `user` |
| `register_refused`、`password_reset_refused` | warn | `reason`(`rate_limited`、`honeypot`、`form`、`captcha`) |
| `user_banned`、`user_unbanned`、`user_accepted`、`user_rejected`、`user_deleted` | info | `user`(管理者)、`target`、`target_name` |
| `upload_deleted` | info | `user`(管理者)、`target`、`target_name`、`file` |
| `admin_refused` | warn | `user`、`target`、`action` |

**ログを読める人は、ファイルも開ける。** `file` と `path` に公開名が残り、zup のファイルは URL を知っていれば開ける。ログには IP アドレスと User-Agent も入る。閲覧できる人を絞り、保管の期間は Docker や journald の設定で決める。メールアドレス、パスワード、API キー、セッション、トークン、確認コードは出ない。
```

`docs/ops.md` の「パスワードのリセット」の節の「zup のログには、トークンもアドレスも出さない。」を「zup のログには、トークンもメールアドレスも出さない(IP アドレスは出る)。」に直す。

`deploy/zup.env.example` と `deploy/docker/zup.env.example` の末尾に:

```
# Every log line goes to stderr, as logfmt (default) or json. Another value stops the start.
#LOG_FORMAT=logfmt
# One "access" line for every request. false stops those only, not the "audit" lines.
#ACCESS_LOG=true
```

`docs/docker.md` の「## 設定の要点」の箇条に足す。

```markdown
- ログは `docker logs` で読む。形式は `LOG_FORMAT`(`logfmt` か `json`)、リクエストごとの行は `ACCESS_LOG`(`docs/ops.md` の「ログ」)。IP アドレスとファイルの公開名が残るので、`logging` の `max-size` などで保管の量を決め、読める人を絞る。
```

`docs/docker.md` と `docs/ops.md` に、古い形式(`info(zup):` など)の例が残っていないことを `grep -rn -E '(info|warning|error)\(' docs/*.md deploy` で確かめ、あれば直す。

- [ ] **Step 4: 全体を確かめる**

```bash
mise exec -- zig fmt --check src build.zig build.zig.zon
mise exec -- zig build test --summary all
mise exec -- zig build test-db -Dmariadb-include=/usr/include/mysql
mise exec -- zig build -Dmariadb-include=/usr/include/mysql
git status --short
```

Expected: すべて成功。`git status` は、この Task で変えた文書と `scripts/e2e.sh` だけ。

- [ ] **Step 5: コミット**

```bash
git add scripts/e2e.sh docs/ops.md docs/docker.md deploy/zup.env.example deploy/docker/zup.env.example
git commit -m "docs(log): describe the log, and check it end to end" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

## 仕様との対応

| 仕様 | Task |
|---|---|
| 2 形式、エスケープ、切り詰め、起動の順序 | 1、2 |
| 3 `access` の項目、`ACCESS_LOG` | 4、5、10 |
| 3.1 伏せ方 | 4 |
| 3.2 ミドルウェア、400 の移動 | 5 |
| 4 event の表、置き換え | 6〜9 |
| 4.1 型と出力先、`Viewer`、`Response`、`upload.Reply` | 5、6、9 |
| 6 テスト、スクリプトの修正 | 各 Task、3、10 |
| 7 文書 | 10 |
