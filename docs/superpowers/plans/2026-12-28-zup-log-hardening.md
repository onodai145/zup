# zup: ログの伏せ字とエスケープの強化 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 変わった書き方の URL でもトークンがログに残らず、U+2028 や U+202E でログの行の見え方を偽装できないようにする(#52)。

**Architecture:** `access.zig` の `redact` は、判定用の写しを作る `matchCopy` と、区切りを左から整えながらトークンのパスを探す `cutAfterToken` に分ける。`logging.zig` は、エスケープする文字を 1 つの述語にまとめ、引用符の要否と書き出しの両方で使う。どちらも公開している関数のシグネチャは変えない。

**Tech Stack:** Zig 0.17.1(`zig …`)、dusty 0.6.0。

**Spec:** `docs/superpowers/specs/2026-12-27-zup-access-log-design.md`(2 章、3.1、6 章、8 章)

## Global Constraints

- ブランチは `feat/log-hardening`。コミットメッセージは件名 1 行と `Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>` だけ(下の `git commit` は件名だけを示すので、`-m` でこのトレーラーを足す)。`--no-verify`、`--no-gpg-sign` は使わない。コミットが失敗したら再試行せず報告する。`push` はしない。
- 今伏せているパスは、すべて伏せる。伏せるものがないパスは、受け取ったまま出す。
- エスケープを足すのは 14 文字だけ: U+061C、U+200E、U+200F、U+2028、U+2029、U+202A〜U+202E、U+2066〜U+2069。`\u202e` の形(小文字の 16 進 4 桁)。U+200B、U+FEFF などは足さない。
- ビルドには `-Dmariadb-include=/usr/include/mysql` が要る。
- 着手前の基準: 単体 619 件がすべて成功。

## Review Focus

- `/` で始まらない対象(`x/../password/reset/T`、`http://h/password/reset/T`)でも伏せる(Task 1)。
- トークンの区切り自体に `;` で続く値(`/password/reset;TOKEN`)も伏せる(Task 1)。
- `%2525…` を何千回重ねても解け、時間が入力の長さに比例する(Task 1)。
- 秘密のない `.`、`..`、`;`、`\` を含むパスは、書き換えない(Task 1)。
- 途中で切れた UTF-8(`E2 80`)は、今までどおり U+FFFD になり、範囲外を読まない(Task 2)。

---

### Task 1: パスの伏せ方

**Files:**
- Modify: `src/access.zig`(`redact`、テスト)
- Modify: `docs/ops.md`(`access` の行の表の `path`)

**Interfaces:**
- Produces: `redact(arena, url)` のシグネチャは変えない。伏せるものがないときは、`url` の先頭を指すスライスをそのまま返す。

- [ ] **Step 1: 失敗するテストを足す**(`src/access.zig` の `test "a percent sign that is not an escape stays"` の後ろ)

```zig
test "a token written so that no route takes it is still not logged" {
    try expectPath("/password/reset/-", "/password/./reset/TOKEN");
    try expectPath("/password/reset/-", "/password%252Freset%252FTOKEN");
    try expectPath("/password/reset/-", "/%2570assword/reset/TOKEN");
    try expectPath("/password/reset/-", "/password\\reset\\TOKEN");
    try expectPath("/password/reset/-", "/password%5Creset%5CTOKEN");
    try expectPath("/password/reset/-", "/password;x/reset/TOKEN");
    try expectPath("/password/reset/-", "/password/x/../reset/TOKEN");
    try expectPath("/password/reset/-", "/password/x/%2E%2E;y/reset/TOKEN");
    try expectPath("/register/verify/-", "/register/;x/./verify/CODE");
    // The token in the `;…` of the last segment.
    try expectPath("/password/reset/-", "/password/reset;TOKEN");
}

test "what comes after a token cannot take the match away" {
    try expectPath("/password/reset/-", "/password/reset/TOKEN/../..");
    try expectPath("/password/reset/-", "/password/reset/..");
    try expectPath("/password/reset/-", "/password/reset/.");
    try expectPath("/password/reset/-", "/password/x/../reset/TOKEN/..");
}

test "key= is found where `;` or `..` would take it out" {
    try expectPath("/key=-", "/key=SECRET/..");
    try expectPath("/a;key=-", "/a;key=SECRET");
    try expectPath("/a?key=-", "/a%253Fkey%253DSECRET");
    try expectPath("/a/password/reset/-", "/a;key=SECRET/password/reset/TOKEN");
}

test "a target that does not start with a slash" {
    try expectPath("password/reset/-", "x/../password/reset/TOKEN");
    try expectPath("http:/h/password/reset/-", "http://h/password/reset/TOKEN");
}

test "dots, semicolons and backslashes with nothing to hide stay as sent" {
    try expectPath("/a%252Fb//c", "/a%252Fb//c");
    try expectPath("/a/../b;c\\d/.", "/a/../b;c\\d/.");
    try expectPath("/password/./reset", "/password/./reset");
}

test "an escape nested thousands of times is decoded" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const twos: [4000][2]u8 = @splat("25".*);
    const nest: []const u8 = @ptrCast(&twos);
    const url = try std.mem.concat(arena, u8, &.{ "/password%", nest, "2Freset/TOKEN" });
    try testing.expectEqualStrings("/password/reset/-", try redact(arena, url));
}
```

- [ ] **Step 2: テストが失敗することを確かめる**

Run: `zig build test -Dmariadb-include=/usr/include/mysql --summary all`
Expected: FAIL。足した 6 件のうち、「dots, semicolons and backslashes…」を除く 5 件が失敗する。

- [ ] **Step 3: 今の `redact` を控える**(Step 5 の照合用。後で消す)

`src/access.zig` の今の `redact` を `redactBefore` という名前で `hexByte` の後ろにコピーする(`pub` は付けない)。

- [ ] **Step 4: `redact` を書き換える**

今の `redact`(doc コメントから閉じ括弧まで)を次に置き換える。`hexByte` と `token_paths` はそのまま使う。

```zig
/// The path of the request target `url` as it may be logged: never the query, and never what follows
/// a token path or `key=`, on whatever route or host (spec, section 3.1), also when it is written so
/// that no route takes it. A path with nothing to hide is returned as it was sent.
pub fn redact(arena: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const path = url[0 .. std.mem.indexOfScalar(u8, url, '?') orelse url.len];
    const copy = try matchCopy(arena, path);
    const cut = try cutAfterToken(arena, copy);
    // `key=` is looked for where nothing has been taken out; after a token cut, in what is left.
    const shown = cut orelse copy;
    if (std.ascii.findIgnoreCase(shown, "key=")) |k| {
        return std.mem.concat(arena, u8, &.{ shown[0 .. k + "key=".len], "-" });
    }
    return cut orelse path;
}

/// The copy that is matched: escapes decoded until none is left, `\` as `/`, repeated slashes as one.
/// Decoding is one pass: an escape is taken as its last digit arrives, and what it gives may complete
/// the one before it.
fn matchCopy(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, path.len);
    var n: usize = 0;
    for (path) |c| {
        out[n] = c;
        n += 1;
        while (n >= 3 and out[n - 3] == '%') {
            out[n - 3] = hexByte(out[n - 2 ..][0..2]) orelse break;
            n -= 2;
        }
    }
    var m: usize = 0;
    for (out[0..n]) |c| {
        const d: u8 = if (c == '\\') '/' else c;
        if (d == '/' and m > 0 and out[m - 1] == '/') continue;
        out[m] = d;
        m += 1;
    }
    return out[0..m];
}

/// `copy` cut after a token path, or null when it has none with something after it. `;…`, `.` and `..`
/// are taken out of the segments from the left, and the first match ends the walk, so that a later `..`
/// cannot take it away.
fn cutAfterToken(arena: Allocator, copy: []const u8) Allocator.Error!?[]const u8 {
    // Every segment is written with a slash before it: at most one byte more than `copy`.
    const norm = try arena.alloc(u8, copy.len + 1);
    var n: usize = 0;
    var segments = std.mem.splitScalar(u8, copy, '/');
    while (segments.next()) |raw| {
        const seg = raw[0 .. std.mem.indexOfScalar(u8, raw, ';') orelse raw.len];
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            n = std.mem.lastIndexOfScalar(u8, norm[0..n], '/') orelse 0;
            continue;
        }
        const before = n;
        norm[n] = '/';
        @memcpy(norm[n + 1 ..][0..seg.len], seg);
        n += 1 + seg.len;
        for (token_paths) |prefix| {
            // A new match ends in what was just added.
            const from = before -| prefix.len;
            const at = from + (std.ascii.findIgnoreCase(norm[from..n], prefix) orelse continue) + prefix.len;
            // Something after it: more of the segment, its `;…`, or more of the path.
            if (at == n and seg.len == raw.len and segments.index == null) continue;
            const start: usize = if (copy[0] == '/') 0 else 1;
            return try std.mem.concat(arena, u8, &.{ norm[start..at], "/-" });
        }
    }
    return null;
}
```

- [ ] **Step 5: 今伏せているものを落としていないか、乱数で照合する**(一時的なテスト。コミットしない)

`src/access.zig` の末尾に足す。

```zig
test "tmp: what was hidden before is hidden now" {
    const parts = [_][]const u8{
        "/",     "\\",        ".",      "..",       ";",       "%",     "2",   "5",    "F",   "C",
        "7",     "0",         "x",      "?",        "key=",    "TOKEN", "%2F", "%2E",  "%25", "password",
        "reset", "/password", "/reset", "/register", "/verify", "/..",   "/.", "%70", "%3F",
    };
    var prng = std.Random.DefaultPrng.init(52);
    const rand = prng.random();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var buf: [256]u8 = undefined;
    var hidden: usize = 0;
    for (0..2_000_000) |_| {
        _ = arena_state.reset(.retain_capacity);
        var n: usize = 0;
        for (0..rand.intRangeAtMost(usize, 1, 12)) |_| {
            const p = parts[rand.uintLessThan(usize, parts.len)];
            @memcpy(buf[n..][0..p.len], p);
            n += p.len;
        }
        const url = buf[0..n];
        const old = try redactBefore(arena_state.allocator(), url);
        if (old.ptr == url.ptr) continue;
        hidden += 1;
        const new = try redact(arena_state.allocator(), url);
        if (new.ptr == url.ptr) {
            std.debug.print("no longer hidden: {s}\n", .{url});
            return error.NoLongerHidden;
        }
    }
    std.debug.print("hidden before and now: {d}\n", .{hidden});
    try testing.expect(hidden > 1000);
}
```

Run: `zig build test -Dmariadb-include=/usr/include/mysql --summary all`
Expected: PASS。`hidden before and now: N`(N は 1000 より大きい)。`no longer hidden:` が出たら、その入力を Step 1 のテストに足して直す。

- [ ] **Step 6: 一時的なコードを消す**

`test "tmp: …"` と `redactBefore` を消し、残っていないことを確かめる。

Run: `grep -c -E 'redactBefore|tmp:' src/access.zig; zig fmt --check src/access.zig; zig build test -Dmariadb-include=/usr/include/mysql --summary all`
Expected: `0`、整形の指摘なし、625 件がすべて成功。

- [ ] **Step 7: `docs/ops.md` を直す**

`| `method`、`path` |` の行を次に置き換える。

```markdown
| `method`、`path` | `path` はクエリ文字列を落とし、`/password/reset`、`/register/verify`、`key=` の後ろを `-` にする。`%` の二重のエンコード、`\`、`;`、`.`、`..` を使った書き方も同じ。伏せるときは、解いて整えた後のパスを出す |
```

- [ ] **Step 8: コミット**

```bash
git add src/access.zig docs/ops.md
git commit -m "feat(access): hide a token however its path is written (#52)"
```

---

### Task 2: 区切りと双方向制御文字のエスケープ

**Files:**
- Modify: `src/logging.zig`(`needsQuotes`、`writeEscaped`、テスト)
- Modify: `docs/ops.md`(「ログ」の節の値の扱い)

**Interfaces:**
- Produces: `logging` の公開している型と関数は変えない。

- [ ] **Step 1: 失敗するテストを足す**(`src/logging.zig` の `test "bytes that are not UTF-8 become U+FFFD"` の後ろ)

```zig
test "separators and bidirectional controls are escaped" {
    const all = "\u{61c}\u{200e}\u{200f}\u{2028}\u{2029}\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}\u{2066}\u{2067}\u{2068}\u{2069}";
    const escaped = "\\u061c\\u200e\\u200f\\u2028\\u2029\\u202a\\u202b\\u202c\\u202d\\u202e\\u2066\\u2067\\u2068\\u2069";
    var buf: [512]u8 = undefined;
    const lf = render(&buf, .logfmt, &.{str("ua", all)});
    try testing.expect(std.mem.endsWith(u8, lf, " ua=\"" ++ escaped ++ "\"\n"));
    const js = render(&buf, .json, &.{str("ua", all)});
    try testing.expect(std.mem.indexOf(u8, js, "\"ua\":\"" ++ escaped ++ "\"") != null);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, js, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(all, parsed.value.object.get("ua").?.string);
    // Any one of them is enough to quote the value.
    var chars = std.unicode.Utf8View.initComptime(all).iterator();
    var count: usize = 0;
    while (chars.nextCodepointSlice()) |ch| : (count += 1) {
        try testing.expect(std.mem.endsWith(u8, render(&buf, .logfmt, &.{str("ua", ch)}), "\"\n"));
    }
    try testing.expectEqual(@as(usize, 14), count);
}

test "the characters beside them are written as they are" {
    const near = "\u{61b}\u{61d}\u{200b}\u{200d}\u{2027}\u{202f}\u{2065}\u{206a}\u{feff}";
    var buf: [512]u8 = undefined;
    const out = render(&buf, .logfmt, &.{str("ua", near)});
    try testing.expect(std.mem.endsWith(u8, out, " ua=" ++ near ++ "\n"));
}

test "a character cut off is not taken for one of them" {
    var buf: [256]u8 = undefined;
    const r = "\u{fffd}";
    // U+202E without its last byte: at the end of a value, and before another character.
    const out = render(&buf, .logfmt, &.{ str("a", "x\xe2\x80"), str("b", "\xe2\x80z") });
    try testing.expect(std.mem.endsWith(u8, out, " a=x" ++ r ++ r ++ " b=" ++ r ++ r ++ "z\n"));
}
```

- [ ] **Step 2: テストが失敗することを確かめる**

Run: `zig build test -Dmariadb-include=/usr/include/mysql --summary all`
Expected: FAIL は「separators and bidirectional controls are escaped」の 1 件。ほかの 2 件は今も成功する(壊さないための確認)。

- [ ] **Step 3: 実装する**

今の `needsQuotes` と `writeEscaped`(doc コメントを含む)を次に置き換える。

```zig
/// Whether a character above ASCII is written as `\uXXXX`: the C1 control characters, the line and
/// paragraph separators, and the bidirectional controls (Unicode `Bidi_Control`). A viewer may break
/// or reorder a line at the last two.
fn isEscaped(cp: u21) bool {
    return switch (cp) {
        0x80...0x9f, 0x061c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => true,
        else => false,
    };
}

/// The character that starts `s`, or null when no whole UTF-8 character does.
fn charAt(s: []const u8) ?u21 {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (n > s.len) return null;
    return std.unicode.utf8Decode(s[0..n]) catch null;
}

fn needsQuotes(s: []const u8) bool {
    if (s.len == 0) return true;
    for (s, 0..) |c, i| switch (c) {
        0...' ', '"', '\\', '=', 0x7f => return true,
        // A continuation byte starts no character, so each one is looked at once, from its first byte.
        0x80...0xff => if (charAt(s[i..])) |cp| {
            if (isEscaped(cp)) return true;
        },
        else => {},
    };
    return false;
}

/// The inside of a quoted string, the same for both formats: control characters and those of
/// `isEscaped` escaped, and U+FFFD for every byte that is not part of a UTF-8 character.
fn writeEscaped(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        const cp = charAt(s[i..]) orelse {
            try w.writeAll(&std.unicode.replacement_character_utf8);
            i += 1;
            continue;
        };
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch unreachable;
        const ch = s[i..][0..n];
        i += n;
        if (isEscaped(cp)) {
            try w.print("\\u{x:0>4}", .{cp});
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
```

- [ ] **Step 4: テストが通ることを確かめる**

Run: `zig fmt --check src/logging.zig; zig build test -Dmariadb-include=/usr/include/mysql --summary all`
Expected: 整形の指摘なし、628 件がすべて成功。

- [ ] **Step 5: `docs/ops.md` を直す**

「値の中の改行や制御文字はエスケープし、UTF-8 でないバイトは U+FFFD にする。」を次に置き換える。

```markdown
値の中の改行や制御文字、行と段落の区切り(U+2028、U+2029)、双方向制御文字(U+202E など)はエスケープし、UTF-8 でないバイトは U+FFFD にする。
```

- [ ] **Step 6: コミット**

```bash
git add src/logging.zig docs/ops.md
git commit -m "feat(log): escape line separators and bidirectional controls (#52)"
```

---

### Task 3: 実際のリクエストで確かめる

**Files:**
- Modify: `scripts/e2e.sh`(「the log」の節)

**Interfaces:**
- Consumes: Task 1 の伏せ方、Task 2 のエスケープ。

- [ ] **Step 1: e2e の確認を足す**

`check "log: with the token hidden" …` の行の後ろに足す。

```sh
# Written so that no route takes it (spec, section 3.1). `--path-as-is`: curl would resolve the dots itself.
before=$(lines)
for p in '/password/./reset/sekrit-52' '/password%252Freset%252Fsekrit-52' '/password%5Creset%5Csekrit-52' \
  '/password;x/reset/sekrit-52' '/password/reset/sekrit-52/../..'; do
  curl -s -m 5 -o /dev/null --path-as-is -H "$H" "$U$p"
done
wait_lines $((before + 5))
settle
check "log: a token written another way is not logged" "0" "$(grep -c -F 'sekrit-52' "$WORK/server.log")"
check "log: and each of those requests has its hidden path" "5" \
  "$(tail -n +$((before + 1)) "$WORK/server.log" | grep -c -F ' path=/password/reset/- ')"

# U+202E, which would show the rest of a line backwards (spec, section 2): in a path that is decoded to hide
# its token, and in a user agent.
before=$(lines)
curl -s -m 5 -o /dev/null -H "$H" -A "$(printf 'zup-52 \342\200\256gnp.exe')" "$U/%E2%80%AE/password/reset/sekrit-52"
wait_lines $((before + 1))
settle
check "log: U+202E is escaped in the path and the user agent" "1" \
  "$(tail -n +$((before + 1)) "$WORK/server.log" | grep -F 'path="/\u202e/password/reset/-"' | grep -c -F 'ua="zup-52 \u202egnp.exe"')"
check "log: and is nowhere as it was sent" "0" "$(grep -c -F "$(printf '\342\200\256')" "$WORK/server.log")"
```

- [ ] **Step 2: テスト用の DB を起動し、本番のビルドで e2e を通す**

Run:
```bash
scripts/test-db.sh start
zig build --release=safe -Dmariadb-include=/usr/include/mysql && scripts/e2e.sh
```
Expected: 最後の行が `N passed, 0 failed`。

5 件のうち一部の行が出ない場合は、dusty が処理の手前で断っている(`grep 'refused=' ` で確かめる)。その書き方はループから外して件数を合わせ、単体テストで確かめてあることをコミット後の報告に書く。

- [ ] **Step 3: コミット**

```bash
git add scripts/e2e.sh
git commit -m "test(e2e): check what the log hides and escapes (#52)"
```

- [ ] **Step 4: 新しい確認が、直す前のコードで失敗することを確かめる**

`main` のバイナリを作り、ブランチに戻って、新しい `scripts/e2e.sh` をそのバイナリに対して走らせる。

Run:
```bash
git status --short
git switch --detach main && zig build --release=safe -Dmariadb-include=/usr/include/mysql
git switch feat/log-hardening && scripts/e2e.sh 2>&1 | grep -A2 '^FAIL'
zig build --release=safe -Dmariadb-include=/usr/include/mysql
```
Expected: 最初の `git status --short` は何も出さない。足した 4 件の確認が `FAIL`。最後のビルドでバイナリを戻す。

- [ ] **Step 5: テスト用の DB を止める**

Run: `scripts/test-db.sh stop`
