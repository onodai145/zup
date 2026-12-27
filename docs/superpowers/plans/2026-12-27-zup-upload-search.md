# zup: アップロードの検索 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `/u/uploads` を、名前、拡張子、サイズ、期間で絞り込めるようにする(Issue #37)。

**Architecture:** クエリ文字列の解析は、DB と HTTP に依存しない `src/web/upload_filter.zig` に置く。DB には固定の SQL を 1 本使い、指定のない条件は値で無効にする。画面は GET のフォームで、JavaScript を使わない。

**Tech Stack:** Zig 0.17.1、MariaDB Connector/C(prepared statement)、zt テンプレート、dusty。

**Spec:** `docs/superpowers/specs/2026-12-27-zup-upload-search-design.md`

## Global Constraints

- スキーマは変えない(列も索引も足さない)。
- 値はすべて prepared statement のパラメータで渡す。SQL を値から組み立てない。
- `LIKE` は `ESCAPE '!'`。語の中の `!`、`%`、`_` の前に `!` を付ける。
- 文字の比較は `CONVERT(列 USING utf8mb4) COLLATE utf8mb4_unicode_ci`。
- 読めない値はエラーにせず無視し、欄にも残さない。
- 対象は自分のアップロードだけ。管理画面の動きは変えない。
- 画面の文言は英語。JavaScript とインラインの style は使わない。テンプレートで `{!...}` は使わない。
- 作業ブランチは `feat/search-uploads`。コミットメッセージは件名 1 行と、次の行だけ: `Co-Authored-By: Claude Code <noreply@anthropic.com>`
- `--no-verify` と `--no-gpg-sign` は使わない。`git commit` が失敗したら、再試行せずに報告する。
- 各コミットの前に `mise exec -- zig fmt --check src build.zig build.zig.zon` を通す。

## Review Focus

- フォームを空のまま送る(`q=&ext=&min=&max=&from=&to=`): 今の一覧と同じで、「Delete all uploads」も出る。(Task 1, Task 3)
- 検索語に `&` `=` `+` `%` や日本語がある: ページ送りのリンクを経ても、同じ語のまま。(Task 1)
- 絞り込みで件数が減った状態の `?page=5`: 最終ページ(0 件なら 1 ページ目)になり、エラーにならない。(Task 3)
- `ext` に `.PNG` や `tar.gz` を入れる: 公開名の末尾と、大文字と小文字を区別せずに比べる。(Task 1, Task 2)
- `min=1e3`、`-1`、巨大な数、不正な UTF-8: その条件を無視し、500 にしない。(Task 1)

## File Structure

| ファイル | 役割 |
|---|---|
| `src/web/upload_filter.zig`(新規) | クエリ文字列から、条件、欄の値、ページ送りのクエリ文字列を作る |
| `src/web/tz.zig` | `startOfDay` を足す |
| `src/model.zig` | `UploadFilter` を足す |
| `src/db/mysql.zig`, `src/fake_db.zig` | `listUploads` の条件の引数と、`countUploads` |
| `src/web/uploads_ui.zig`, `src/web/admin_ui.zig` | ハンドラ |
| `src/web/uploads_pages.zig`, `src/web/views/*.zt` | 画面 |

---

### Task 1: 条件の解析

**Files:**
- Create: `src/web/upload_filter.zig`
- Modify: `src/model.zig`(`UploadRow` の後ろ), `src/web/tz.zig`(`format` の後ろ), `src/all_tests.zig`
- Test: `src/web/upload_filter.zig`, `src/web/tz.zig` の中

**Interfaces:**
- Consumes: `forms.field(arena, encoded, name)`, `names.isStorableOriginalName(s)`, `names.replaceNonBmp(arena, s)`, `names.max_name_len`, `tz.open`
- Produces:
  - `model.UploadFilter{ term: ?[]const u8, ext: ?[]const u8, min_size: ?u64, max_size: ?u64, from: ?i64, until: ?i64 }`(すべて既定は null)
  - `tz.startOfDay(zone: ?std.Tz, epoch_day: i64) i64`
  - `upload_filter.Fields{ q, ext, min, max, from, to: []const u8 = "" }`
  - `upload_filter.Parsed{ filter: model.UploadFilter, fields: Fields, query: []const u8 }` と `Parsed.active() bool`
  - `upload_filter.parse(arena, query: []const u8, zone: ?std.Tz) Allocator.Error!Parsed`

- [ ] **Step 1: `tz.zig` に失敗するテストを足す**

`src/web/tz.zig` の `test "format: a zone without transitions, and no zone at all"` の前に足す。

```zig
test "startOfDay: the local midnight, on both sides of a daylight saving change" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const spring: i64 = 1772953200; // 2026-03-08 07:00:00 UTC
    const fall: i64 = 1793512800; // 2026-11-01 06:00:00 UTC
    const types = [_]Ty{ .{ .off = -18000, .name = "EST" }, .{ .off = -14400, .dst = 1, .name = "EDT" } };
    const transitions = [_]Tr{ .{ .at = spring, .idx = 1 }, .{ .at = fall, .idx = 0 } };
    var zone = try parsed(try tzif(a, &transitions, &types, "EST5"));
    defer zone.deinit();
    const march8: i64 = 20520; // days since 1970-01-01
    try testing.expectEqual(@as(i64, 1772946000), startOfDay(zone, march8)); // 05:00 UTC, still EST
    try testing.expectEqual(@as(i64, 1773028800), startOfDay(zone, march8 + 1)); // 04:00 UTC, EDT
    try testing.expectEqual(@as(i64, 1772928000), startOfDay(null, march8));
}
```

- [ ] **Step 2: `src/web/upload_filter.zig` を、テストだけで作る**

`src/all_tests.zig` の `_ = @import("web/tz.zig");` の後ろに `_ = @import("web/upload_filter.zig");` を足し、次の内容で作る。

```zig
//! The search of the upload list (Issue #37): what the query string asks for. A value that cannot be read is left
//! out, as `?page=` is.
const std = @import("std");
const Allocator = std.mem.Allocator;

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;

test "every field is read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try parse(a, "page=2&q=Cat&ext=png&min=1.5&max=20&from=2026-12-20&to=2026-12-21", null);
    try testing.expect(p.active());
    try testing.expectEqualStrings("Cat", p.filter.term.?);
    try testing.expectEqualStrings("png", p.filter.ext.?);
    try testing.expectEqual(@as(?u64, 1_500_000), p.filter.min_size);
    try testing.expectEqual(@as(?u64, 20_000_000), p.filter.max_size);
    try testing.expectEqual(@as(?i64, 1797724800), p.filter.from);
    try testing.expectEqual(@as(?i64, 1797897600), p.filter.until); // the end of the last day
    try testing.expectEqualStrings("1.5", p.fields.min);
    try testing.expectEqualStrings("2026-12-21", p.fields.to);
    try testing.expectEqualStrings("&q=Cat&ext=png&min=1.5&max=20&from=2026-12-20&to=2026-12-21", p.query);
}

test "nothing given, or every field empty: no filter" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ "", "page=2", "q=&ext=&min=&max=&from=&to=", "q=+++&ext=." }) |query| {
        const p = try parse(a, query, null);
        try testing.expect(!p.active());
        try testing.expectEqualStrings("", p.query);
        try testing.expectEqualStrings("", p.fields.q);
        try testing.expectEqualStrings("", p.fields.ext);
    }
}

test "a value that cannot be read is left out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{
        "q=%FF",
        "q=" ++ &@as([256]u8, @splat('a')),
        "ext=p%2Fg",
        "ext=a%25b",
        "ext=" ++ &@as([32]u8, @splat('a')),
        "min=-1",
        "min=1e3",
        "min=1_000",
        "min=1.",
        "min=.5",
        "min=1.2345678",
        "max=99999999999999999999",
        "max=18446744073710",
        "from=2026-02-29",
        "from=2026-13-01",
        "from=2026-04-31",
        "from=1969-12-31",
        "to=2026-1-1",
        "to=yesterday",
    }) |query| {
        const p = try parse(a, query, null);
        testing.expect(!p.active()) catch |err| {
            std.debug.print("read: {s}\n", .{query});
            return err;
        };
        try testing.expectEqualStrings("", p.query);
    }
}

test "the edges of what is read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqual(@as(usize, 255), (try parse(a, "q=" ++ &@as([255]u8, @splat('a')), null)).filter.term.?.len);
    try testing.expectEqualStrings("PNG", (try parse(a, "ext=.PNG", null)).filter.ext.?);
    try testing.expectEqualStrings("tar.gz", (try parse(a, "ext=+tar.gz+", null)).filter.ext.?);
    try testing.expectEqual(@as(?u64, 0), (try parse(a, "min=0", null)).filter.min_size);
    try testing.expectEqual(@as(?u64, 1), (try parse(a, "min=0.000001", null)).filter.min_size);
    try testing.expectEqual(@as(?i64, 1709164800), (try parse(a, "from=2024-02-29", null)).filter.from);
}

test "the words survive the pager's link" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try parse(a, "q=a%26b%3Dc%2Bd+%25_%E6%97%A5%E6%9C%AC", null);
    try testing.expectEqualStrings("a&b=c+d %_日本", p.filter.term.?);
    try testing.expectEqualStrings("&q=a%26b%3Dc%2Bd%20%25_%E6%97%A5%E6%9C%AC", p.query);
    try testing.expectEqualStrings(p.filter.term.?, (try parse(a, p.query, null)).filter.term.?);
    // A character the column cannot hold is searched as it was stored (names.replaceNonBmp); the box keeps it.
    const emoji = try parse(a, "q=%F0%9F%98%80", null);
    try testing.expectEqualStrings("\u{FFFD}", emoji.filter.term.?);
    try testing.expectEqualStrings("\u{1F600}", emoji.fields.q);
}

test "the dates are those of the zone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, tz.zoneinfo_dir, .{});
    defer dir.close(testing.io);
    const tokyo = (try tz.open(a, testing.io, dir, "Asia/Tokyo")).?;
    const p = try parse(a, "from=2026-12-20&to=2026-12-20", tokyo);
    try testing.expectEqual(@as(?i64, 1797692400), p.filter.from);
    try testing.expectEqual(@as(?i64, 1797778800), p.filter.until);
}
```

- [ ] **Step 3: テストが失敗することを確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`use of undeclared identifier 'parse'`, `'startOfDay'`)

- [ ] **Step 4: `model.zig` と `tz.zig` を実装する**

`src/model.zig` の `UploadRow` の後ろ:

```zig
/// What the upload list is narrowed to (Issue #37). Null: that condition is not asked.
pub const UploadFilter = struct {
    /// A part of the original name or of the public name.
    term: ?[]const u8 = null,
    /// The public name ends in `.` and this.
    ext: ?[]const u8 = null,
    min_size: ?u64 = null,
    max_size: ?u64 = null,
    /// `created_at` as epoch seconds: from this one on.
    from: ?i64 = null,
    /// ... and before this one.
    until: ?i64 = null,
};
```

`src/web/tz.zig` の `format` の後ろ:

```zig
/// The instant (epoch seconds) at which the day `epoch_day` (days since 1970-01-01) starts in `zone`; UTC's when
/// there is no zone or it does not tell, as `format`. A midnight the clocks skip or repeat may be off by the step.
pub fn startOfDay(zone: ?std.Tz, epoch_day: i64) i64 {
    const utc = epoch_day * std.time.s_per_day;
    const z = zone orelse return utc;
    const guess = utc - offsetAt(z, utc);
    return utc - offsetAt(z, guess);
}

fn offsetAt(zone: std.Tz, t: i64) i64 {
    return if (timetypeAt(zone, t)) |tt| tt.offset else 0;
}
```

- [ ] **Step 5: `upload_filter.zig` を実装する**

`const Allocator = std.mem.Allocator;` とテストの間に足す。

```zig
const forms = @import("forms.zig");
const model = @import("../model.zig");
const names = @import("../names.zig");
const tz = @import("tz.zig");

/// What the boxes of the form show again: empty for a value that was not read. The names are the parameters.
pub const Fields = struct {
    q: []const u8 = "",
    ext: []const u8 = "",
    min: []const u8 = "",
    max: []const u8 = "",
    from: []const u8 = "",
    to: []const u8 = "",
};

pub const Parsed = struct {
    filter: model.UploadFilter = .{},
    fields: Fields = .{},
    /// The conditions as `&name=value...`, percent-encoded, for the pager's links. Empty without a condition.
    query: []const u8 = "",

    pub fn active(self: Parsed) bool {
        return self.query.len > 0;
    }
};

/// `query` is the request's query string; the dates are days of `zone`.
pub fn parse(arena: Allocator, query: []const u8, zone: ?std.Tz) Allocator.Error!Parsed {
    var out: Parsed = .{};
    var link: std.ArrayList(u8) = .empty;
    if (try value(arena, query, "q")) |s| if (names.isStorableOriginalName(s)) {
        out.filter.term = try names.replaceNonBmp(arena, s);
        out.fields.q = s;
    };
    if (try value(arena, query, "ext")) |raw| {
        const s = if (raw[0] == '.') raw[1..] else raw;
        if (isExtension(s)) {
            out.filter.ext = s;
            out.fields.ext = s;
        }
    }
    if (try value(arena, query, "min")) |s| if (megabytes(s)) |bytes| {
        out.filter.min_size = bytes;
        out.fields.min = s;
    };
    if (try value(arena, query, "max")) |s| if (megabytes(s)) |bytes| {
        out.filter.max_size = bytes;
        out.fields.max = s;
    };
    if (try value(arena, query, "from")) |s| if (epochDay(s)) |day| {
        out.filter.from = tz.startOfDay(zone, day);
        out.fields.from = s;
    };
    if (try value(arena, query, "to")) |s| if (epochDay(s)) |day| {
        out.filter.until = tz.startOfDay(zone, day + 1);
        out.fields.to = s;
    };
    inline for (@typeInfo(Fields).@"struct".field_names) |name| {
        const s = @field(out.fields, name);
        if (s.len > 0) {
            try link.appendSlice(arena, "&" ++ name ++ "=");
            try encode(arena, &link, s);
        }
    }
    out.query = link.items;
    return out;
}

/// The field without the blanks around it; null when it is absent or nothing is left.
fn value(arena: Allocator, query: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    const raw = (try forms.field(arena, query, name)) orelse return null;
    const s = std.mem.trim(u8, raw, " \t\r\n");
    return if (s.len == 0) null else s;
}

fn isExtension(s: []const u8) bool {
    if (s.len == 0 or s.len >= names.max_name_len) return false;
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '.')) return false;
    return true;
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// `12` or `1.5` megabytes (10^6 bytes, as the list shows them) in bytes; at most six decimals.
fn megabytes(s: []const u8) ?u64 {
    const dot = std.mem.indexOfScalar(u8, s, '.');
    const whole = s[0 .. dot orelse s.len];
    if (!allDigits(whole)) return null;
    var fraction: u64 = 0;
    if (dot) |at| {
        const digits = s[at + 1 ..];
        if (!allDigits(digits) or digits.len > 6) return null;
        var place: u64 = 100_000;
        for (digits) |ch| {
            fraction += (ch - '0') * place;
            place /= 10;
        }
    }
    const n = std.fmt.parseInt(u64, whole, 10) catch return null;
    const bytes = std.math.mul(u64, n, 1_000_000) catch return null;
    return std.math.add(u64, bytes, fraction) catch null;
}

/// `YYYY-MM-DD`, a real date from 1970 on, as days since 1970-01-01.
fn epochDay(s: []const u8) ?i64 {
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return null;
    for ([_][]const u8{ s[0..4], s[5..7], s[8..10] }) |part| if (!allDigits(part)) return null;
    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i64, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, s[8..10], 10) catch return null;
    if (year < 1970 or month < 1 or month > 12 or day < 1) return null;
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    const days: i64 = switch (month) {
        2 => if (leap) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
    if (day > days) return null;
    // The year starting in March puts the leap day last, so the months before have fixed lengths.
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const of_era = y - era * 400;
    const m = if (month > 2) month - 3 else month + 9;
    const of_year = @divFloor(153 * m + 2, 5) + day - 1;
    const in_era = of_era * 365 + @divFloor(of_era, 4) - @divFloor(of_era, 100) + of_year;
    return era * 146097 + in_era - 719468;
}

fn encode(arena: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    const hex = "0123456789ABCDEF";
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_' or ch == '~') {
            try out.append(arena, ch);
        } else {
            try out.appendSlice(arena, &.{ '%', hex[ch >> 4], hex[ch & 15] });
        }
    }
}
```

- [ ] **Step 6: テストが通ることを確かめる**

Run: `mise exec -- zig build test --summary all && mise exec -- zig fmt --check src build.zig build.zig.zon`
Expected: すべて PASS。fmt の出力なし。

- [ ] **Step 7: コミット**

```bash
git add src/web/upload_filter.zig src/web/tz.zig src/model.zig src/all_tests.zig
git commit -m "feat: read the conditions of an upload search

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 2: DB の絞り込み

**Files:**
- Modify: `src/db/mysql.zig`(`listUploads` と `listUploadsOp`)
- Modify: `src/fake_db.zig`(`listUploads`、フィールド、テストの呼び出し)
- Modify: `src/web/uploads_ui.zig:59`, `src/web/admin_ui.zig:120`(呼び出しに `.{}` を足す)
- Test: `src/db_tests.zig`, `src/fake_db.zig`

**Interfaces:**
- Consumes: `model.UploadFilter`
- Produces(`mysql.Db` と `FakeDb` の両方):
  - `listUploads(arena, user_id: u64, filter: model.UploadFilter, limit: u64, offset: u64) ![]const model.UploadRow`
  - `countUploads(arena, user_id: u64, filter: model.UploadFilter) !u64`
  - `FakeDb.upload_counts: u32`(`countUploads` が呼ばれた回数)

- [ ] **Step 1: 実 DB の失敗するテストを書く**

`src/db_tests.zig` の `test "uploads: stats, the list's order, lookup by owner, deletion and batches"` の後ろに足す。
同じファイルの `listUploads(a, 1, 10, 0)` と `listUploads(a, 1, 1, 1)` は、`listUploads(a, 1, .{}, 10, 0)` と `listUploads(a, 1, .{}, 1, 1)` に直す。

```zig
/// The public names the filter leaves of user 1's uploads, in the list's order; the count must agree.
fn found(db: *mysql.Db, a: std.mem.Allocator, filter: model.UploadFilter) ![]const u8 {
    const rows = try db.listUploads(a, 1, filter, 50, 0);
    try testing.expectEqual(@as(u64, rows.len), try db.countUploads(a, 1, filter));
    const list = try a.alloc([]const u8, rows.len);
    for (rows, list) |r, *name| name.* = r.name;
    return std.mem.join(a, ",", list);
}

fn expectFound(db: *mysql.Db, a: std.mem.Allocator, expected: []const u8, filter: model.UploadFilter) !void {
    try testing.expectEqualStrings(expected, try found(db, a, filter));
}

test "uploads: the search conditions" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root);
    try root.execRaw("INSERT INTO uploads (user_id, hash, name, size, original_name, original_hash, created_at) VALUES " ++
        "(1, 'h', 'aaa.png', 100, 'Photo.PNG', 'a', '2026-01-10 00:00:00'), " ++
        "(1, 'h', 'bbb.txt', 200, 'ＡＢＣ　ｶﾀｶﾅ.txt', 'b', '2026-01-11 00:00:00'), " ++
        "(1, 'h', 'ccc.gz', 300, '100%_!.tar.gz', 'c', '2026-01-12 00:00:00'), " ++
        "(1, 'h', 'ddd.jpg', 400, 'パパ.jpg', 'd', NULL), " ++
        "(2, 'h', 'eee.png', 100, 'Photo.PNG', 'e', '2026-01-10 00:00:00')");
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const all = "ccc.gz,bbb.txt,aaa.png,ddd.jpg";

    try expectFound(&db, a, all, .{});
    // the name: either of the two, case, width, kana and voicing marks folded (spec 2.1)
    try expectFound(&db, a, "aaa.png", .{ .term = "photo" });
    try expectFound(&db, a, "aaa.png", .{ .term = "AAA" });
    try expectFound(&db, a, "bbb.txt", .{ .term = "abc カタカナ" });
    try expectFound(&db, a, "bbb.txt", .{ .term = "かたかな" });
    try expectFound(&db, a, "ddd.jpg", .{ .term = "ハハ" });
    // what LIKE would read as a pattern is text
    try expectFound(&db, a, "ccc.gz", .{ .term = "%" });
    try expectFound(&db, a, "ccc.gz", .{ .term = "_" });
    try expectFound(&db, a, "ccc.gz", .{ .term = "!" });
    try expectFound(&db, a, "ccc.gz", .{ .term = "0%_!" });
    try expectFound(&db, a, "", .{ .term = "a%c" });
    try expectFound(&db, a, "", .{ .term = "x' OR '1'='1" });
    // the extension is that of the public name
    try expectFound(&db, a, "aaa.png", .{ .ext = "PNG" });
    try expectFound(&db, a, "ccc.gz", .{ .ext = "gz" });
    try expectFound(&db, a, "", .{ .ext = "tar.gz" });
    try expectFound(&db, a, "", .{ .ext = "ng" });
    // both ends of a size count
    try expectFound(&db, a, "ccc.gz,bbb.txt,ddd.jpg", .{ .min_size = 200 });
    try expectFound(&db, a, "bbb.txt,aaa.png", .{ .max_size = 200 });
    try expectFound(&db, a, "bbb.txt", .{ .min_size = 200, .max_size = 200 });
    try expectFound(&db, a, "", .{ .min_size = 400, .max_size = 100 });
    try expectFound(&db, a, all, .{ .min_size = 0, .max_size = std.math.maxInt(u64) });
    // from is in, until is out; a row without a date is in no range
    const jan11: i64 = 1768089600;
    try expectFound(&db, a, "ccc.gz,bbb.txt", .{ .from = jan11 });
    try expectFound(&db, a, "aaa.png", .{ .until = jan11 });
    try expectFound(&db, a, "", .{ .from = jan11, .until = jan11 });
    // together, and paged
    try expectFound(&db, a, "aaa.png", .{ .term = "aaa", .ext = "png", .min_size = 100, .max_size = 100 });
    const second = try db.listUploads(a, 1, .{ .min_size = 200 }, 1, 1);
    try testing.expectEqual(@as(usize, 1), second.len);
    try testing.expectEqualStrings("bbb.txt", second[0].name);
    // the longest term that upload_filter.zig lets through, every byte of it escaped
    try expectFound(&db, a, "", .{ .term = &@as([255]u8, @splat('%')) });
}
```

- [ ] **Step 2: FakeDb の失敗するテストを書く**

`src/fake_db.zig` の `test "upload list, stats, ownership and batches"` の後ろに足す。同じファイルの `listUploads` の呼び出しにも `.{}` を足す。

```zig
test "upload search: ASCII case only, the same ends and dates as the real one" {
    var db = FakeDb.init(std.testing.allocator);
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try db.seedUploadAt(1, "aaa.png", "Photo.PNG", 100, 100);
    try db.seedUploadAt(1, "bbb.txt", "notes.txt", 200, null);
    try db.seedUploadAt(2, "ccc.png", "Photo.PNG", 100, 100);

    for ([_]model.UploadFilter{
        .{ .term = "photo" },
        .{ .term = "AAA" },
        .{ .ext = "PNG" },
        .{ .max_size = 100 },
        .{ .from = 100 },
        .{ .until = 101 },
    }) |f| {
        const rows = try db.listUploads(a, 1, f, 10, 0);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("aaa.png", rows[0].name);
        try std.testing.expectEqual(@as(u64, 1), try db.countUploads(a, 1, f));
    }
    try std.testing.expectEqual(@as(u64, 0), try db.countUploads(a, 1, .{ .ext = "ng" }));
    try std.testing.expectEqual(@as(u64, 0), try db.countUploads(a, 1, .{ .until = 100 }));
    try std.testing.expectEqual(@as(u64, 2), try db.countUploads(a, 1, .{}));
}
```

- [ ] **Step 3: テストが失敗することを確かめる**

Run: `mise exec -- zig build test --summary all; scripts/test-db.sh start && mise exec -- zig build test-db --summary all`
Expected: どちらもコンパイルエラー(引数の数の不一致、`countUploads` がない)

- [ ] **Step 4: `mysql.zig` を実装する**

`Db` の `listUploads` を置き換える。

```zig
    pub fn listUploads(self: *Db, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter, limit: u64, offset: u64) ![]const model.UploadRow {
        return self.run(listUploadsOp, .{ arena, user_id, filter, limit, offset });
    }
    pub fn countUploads(self: *Db, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter) !u64 {
        return self.run(countUploadsOp, .{ arena, user_id, filter });
    }
```

`listUploadsOp` の doc コメントの前に足す。

```zig
/// The rows of a user's list. A condition the filter does not have is turned off by its value, so the statement is
/// the same text every time. The names are compared without case, width or kana type (upload search spec 2.1).
const upload_where =
    "FROM uploads WHERE user_id = ? " ++
    "AND (? = 0 OR CONVERT(original_name USING utf8mb4) COLLATE utf8mb4_unicode_ci LIKE ? ESCAPE '!' " ++
    "OR CONVERT(name USING utf8mb4) COLLATE utf8mb4_unicode_ci LIKE ? ESCAPE '!') " ++
    "AND (? = 0 OR CONVERT(name USING utf8mb4) COLLATE utf8mb4_unicode_ci LIKE ? ESCAPE '!') " ++
    "AND size >= ? AND size <= ? " ++
    "AND (? = 0 OR TIMESTAMPDIFF(SECOND, '1970-01-01 00:00:00', created_at) >= ?) " ++
    "AND (? = 0 OR TIMESTAMPDIFF(SECOND, '1970-01-01 00:00:00', created_at) < ?) ";

/// The parameters of `upload_where`. The value must not move between `bind` and the execution: the binds point
/// into it.
const UploadParams = struct {
    user_id: u64,
    has_term: u64,
    term: []const u8,
    term_len: c_ulong = 0,
    has_ext: u64,
    ext: []const u8,
    ext_len: c_ulong = 0,
    min_size: u64,
    max_size: u64,
    has_from: u64,
    from: i64,
    has_until: u64,
    until: i64,

    const count = 12;

    fn init(arena: std.mem.Allocator, user_id: u64, f: model.UploadFilter) Error!UploadParams {
        return .{
            .user_id = user_id,
            .has_term = @intFromBool(f.term != null),
            .term = if (f.term) |t| try likePattern(arena, "%", t, "%") else "",
            .has_ext = @intFromBool(f.ext != null),
            .ext = if (f.ext) |e| try likePattern(arena, "%.", e, "") else "",
            .min_size = f.min_size orelse 0,
            .max_size = f.max_size orelse std.math.maxInt(u64),
            .has_from = @intFromBool(f.from != null),
            .from = f.from orelse 0,
            .has_until = @intFromBool(f.until != null),
            .until = f.until orelse 0,
        };
    }

    fn bind(self: *UploadParams, params: *[count]c.MYSQL_BIND) void {
        inU64(&params[0], &self.user_id);
        inU64(&params[1], &self.has_term);
        inStr(&params[2], self.term, &self.term_len);
        inStr(&params[3], self.term, &self.term_len);
        inU64(&params[4], &self.has_ext);
        inStr(&params[5], self.ext, &self.ext_len);
        inU64(&params[6], &self.min_size);
        inU64(&params[7], &self.max_size);
        inU64(&params[8], &self.has_from);
        bindI64(&params[9], &self.from);
        inU64(&params[10], &self.has_until);
        bindI64(&params[11], &self.until);
    }
};

/// `before`, `text` with what `LIKE ... ESCAPE '!'` reads as a pattern escaped, `after`. `!` and not the backslash:
/// what a backslash means depends on the server's sql_mode.
fn likePattern(arena: std.mem.Allocator, before: []const u8, text: []const u8, after: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(arena, before) catch return error.OutOfMemory;
    for (text) |ch| {
        if (ch == '!' or ch == '%' or ch == '_') out.append(arena, '!') catch return error.OutOfMemory;
        out.append(arena, ch) catch return error.OutOfMemory;
    }
    out.appendSlice(arena, after) catch return error.OutOfMemory;
    return out.items;
}

fn countUploadsOp(conn: *c.MYSQL, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter) Error!u64 {
    const st = try Stmt.open(conn, "SELECT COUNT(*) " ++ upload_where);
    defer st.close();
    var where = try UploadParams.init(arena, user_id, filter);
    var params: [UploadParams.count]c.MYSQL_BIND = undefined;
    where.bind(&params);
    try st.execute(&params);
    var n: u64 = 0;
    var res: [1]c.MYSQL_BIND = undefined;
    outU64(&res[0], &n);
    try st.bindResult(&res);
    _ = try st.fetch();
    return n;
}
```

`listUploadsOp` の先頭(`var id: u64 = 0;` の前まで)を置き換える。

```zig
fn listUploadsOp(conn: *c.MYSQL, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter, limit_in: u64, offset_in: u64) Error![]const model.UploadRow {
    const st = try Stmt.open(conn, "SELECT id, name, original_name, size, views, " ++
        "COALESCE(TIMESTAMPDIFF(SECOND, '1970-01-01 00:00:00', created_at), -1) " ++
        upload_where ++ "ORDER BY created_at DESC, id DESC LIMIT ? OFFSET ?");
    defer st.close();
    var where = try UploadParams.init(arena, user_id, filter);
    var limit = limit_in;
    var offset = offset_in;
    var params: [UploadParams.count + 2]c.MYSQL_BIND = undefined;
    where.bind(params[0..UploadParams.count]);
    inU64(&params[UploadParams.count], &limit);
    inU64(&params[UploadParams.count + 1], &offset);
    try st.execute(&params);
```

- [ ] **Step 5: `fake_db.zig` を実装する**

`list_batches: u32 = 0,` の後ろに足す。

```zig
    /// How often `countUploads` was asked.
    upload_counts: u32 = 0,
```

`listUploads` を置き換え、`countUploads` と `inFilter` を足す。

```zig
    pub fn listUploads(self: *FakeDb, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter, limit: u64, offset: u64) ![]const model.UploadRow {
        var all: std.ArrayList(model.UploadRow) = .empty;
        for (self.uploads.items) |r| if (r.user_id == user_id and inFilter(filter, r.name, r.original_name, r.size, r.created)) try all.append(arena, .{
            .id = r.id,
            .name = try arena.dupe(u8, r.name),
            .original_name = try arena.dupe(u8, r.original_name),
            .size = r.size,
            .views = self.views.get(r.id) orelse 0,
            .created = r.created,
        });
        std.mem.sort(model.UploadRow, all.items, {}, newerFirst);
        const start: usize = @intCast(@min(offset, all.items.len));
        const end: usize = @intCast(@min(start +| limit, all.items.len));
        return all.items[start..end];
    }

    pub fn countUploads(self: *FakeDb, arena: std.mem.Allocator, user_id: u64, filter: model.UploadFilter) !u64 {
        _ = arena;
        self.upload_counts += 1;
        var n: u64 = 0;
        for (self.uploads.items) |r| if (r.user_id == user_id and inFilter(filter, r.name, r.original_name, r.size, r.created)) {
            n += 1;
        };
        return n;
    }

    /// The conditions of the real one, but the names are compared without ASCII case only: the collation's folding
    /// is tested against the database (db_tests.zig).
    fn inFilter(f: model.UploadFilter, name: []const u8, original_name: []const u8, size: u64, created: ?i64) bool {
        if (f.term) |t| {
            if (std.ascii.findIgnoreCasePos(original_name, 0, t) == null and std.ascii.findIgnoreCasePos(name, 0, t) == null) return false;
        }
        if (f.ext) |e| {
            if (name.len <= e.len or name[name.len - e.len - 1] != '.') return false;
            if (!std.ascii.eqlIgnoreCase(name[name.len - e.len ..], e)) return false;
        }
        if (f.min_size) |min| if (size < min) return false;
        if (f.max_size) |max| if (size > max) return false;
        if (f.from) |from| if (created == null or created.? < from) return false;
        if (f.until) |until| if (created == null or created.? >= until) return false;
        return true;
    }
```

- [ ] **Step 6: 呼び出しを直す**

`src/web/uploads_ui.zig`: `self.db.listUploads(arena, v.user.id, per, (page - 1) * per)` → `self.db.listUploads(arena, v.user.id, .{}, per, (page - 1) * per)`
`src/web/admin_ui.zig`: `self.db.listUploads(arena, id, per, (page - 1) * per)` → `self.db.listUploads(arena, id, .{}, per, (page - 1) * per)`

- [ ] **Step 7: MySQL と MariaDB で、テストが通ることを確かめる**

Run:
```bash
mise exec -- zig build test --summary all
scripts/test-db.sh start && mise exec -- zig build test-db --summary all
ZUP_TEST_MYSQL_IMAGE=mariadb:10.11 scripts/test-db.sh start && mise exec -- zig build test-db --summary all
scripts/test-db.sh stop
mise exec -- zig fmt --check src build.zig build.zig.zon
```
Expected: すべて PASS。

- [ ] **Step 8: コミット**

```bash
git add src/db/mysql.zig src/fake_db.zig src/db_tests.zig src/web/uploads_ui.zig src/web/admin_ui.zig
git commit -m "feat: narrow and count a user's uploads in the database

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 3: 画面

**Files:**
- Modify: `src/web/uploads_pages.zig`(`Search`、`ListView`、テスト)
- Modify: `src/web/views/uploads.zt`(`SearchForm`、`List`、`Pagination`)
- Modify: `src/web/views/admin.zt:24,66`, `src/web/views/requests.zt:27`
- Modify: `src/web/uploads_ui.zig`(`list`)
- Test: `src/web/uploads_ui.zig`, `src/web/uploads_pages.zig`

**Interfaces:**
- Consumes: `upload_filter.parse`、`Parsed.active()`、`db.countUploads`、`db.listUploads`、`FakeDb.upload_counts`
- Produces: `uploads_pages.Search{ fields: upload_filter.Fields, query: []const u8, matches: ?u64 }`、`Pagination(ctx, under, page, last_page, query)`

- [ ] **Step 1: 失敗するテストを書く**

`src/web/uploads_ui.zig` の `test "preferences from the PHP era: ..."` の前に足す。

```zig
test "search: name, extension, size and dates narrow the list, and only one's own" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "Holiday.png", 2_000_000, 1797768000); // 2026-12-20 12:00 UTC
    try fx.db.seedUploadAt(7, "bbb.txt", "notes.txt", 10, 1451606400); // 2016-01-01
    try fx.db.seedUploadAt(8, "ccc.png", "Holiday2.png", 2_000_000, 1797768000);
    const me = try fx.signIn(t0);
    const cases = [_]struct { query: []const u8, shown: []const u8 }{
        .{ .query = "q=holiday", .shown = "Holiday.png" },
        .{ .query = "ext=txt", .shown = "notes.txt" },
        .{ .query = "min=1", .shown = "Holiday.png" },
        .{ .query = "max=1", .shown = "notes.txt" },
        .{ .query = "from=2026-01-01", .shown = "Holiday.png" },
        .{ .query = "to=2016-01-01", .shown = "notes.txt" },
    };
    for (cases) |case| {
        const r = try fx.getQuery("/u/uploads", case.query, me, t0);
        try testing.expectEqual(std.http.Status.ok, r.status);
        try testing.expect(has(r.body, "Matching uploads: 1."));
        try testing.expect(has(r.body, case.shown));
        try testing.expect(!has(r.body, "Holiday2.png"));
        try testing.expect(has(r.body, "Holiday.png") != has(r.body, "notes.txt"));
    }
}

test "search: the dates are days of the user's zone" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "late.png", 1, 1797796800); // 2026-12-20 20:00 UTC, the 21st in Tokyo
    try fx.db.seedPreferences(7, "Asia/Tokyo", 6);
    const me = try fx.signIn(t0);
    try testing.expect(has((try fx.getQuery("/u/uploads", "from=2026-12-21", me, t0)).body, "late.png"));
    try testing.expect(!has((try fx.getQuery("/u/uploads", "to=2026-12-20", me, t0)).body, "late.png"));
}

test "search: the conditions follow the pages, and delete all is not offered" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    for (0..9) |i| {
        const name = try std.fmt.allocPrint(fx.arena(), "f{d}.txt", .{i});
        try fx.db.seedUploadAt(7, name, name, 1, @intCast(1000 + i));
    }
    const me = try fx.signIn(t0);
    const first = try fx.getQuery("/u/uploads", "q=txt", me, t0);
    try testing.expect(has(first.body, "Matching uploads: 9.") and has(first.body, "Page 1 of 2"));
    try testing.expect(has(first.body, "href=\"/u/uploads?page=2&amp;q=txt\""));
    try testing.expect(has(first.body, "value=\"txt\""));
    try testing.expect(!has(first.body, "href=\"/u/uploads/delete\""));
    const second = try fx.getQuery("/u/uploads", "page=2&q=txt", me, t0);
    try testing.expect(has(second.body, "Page 2 of 2") and has(second.body, "/f2.txt\""));
    // a page past the narrowed list
    const one = try fx.getQuery("/u/uploads", "page=5&q=f8", me, t0);
    try testing.expect(has(one.body, "/f8.txt\"") and !has(one.body, "class=\"pagination\""));
    const none = try fx.getQuery("/u/uploads", "page=5&q=zzz", me, t0);
    try testing.expectEqual(std.http.Status.ok, none.status);
    try testing.expect(has(none.body, "Matching uploads: 0.") and has(none.body, "No uploads match these conditions."));
    try testing.expect(!has(none.body, "No uploads found.") and !has(none.body, "<table"));
    try testing.expect(has(none.body, "href=\"/u/uploads\">Clear the search"));
}

test "search: an empty form is the plain list, and what was typed is escaped" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "one.png", 1, 1);
    const me = try fx.signIn(t0);
    const plain = try fx.getQuery("/u/uploads", "q=&ext=&min=&max=&from=&to=", me, t0);
    try testing.expect(has(plain.body, "href=\"/u/uploads/delete\"") and !has(plain.body, "Matching uploads"));
    try testing.expectEqual(@as(u32, 0), fx.db.upload_counts);
    const typed = try fx.getQuery("/u/uploads", "q=%22%3E%3Cscript%3E", me, t0);
    try testing.expect(!has(typed.body, "<script>") and has(typed.body, "value=\"&quot;&gt;&lt;script&gt;\""));
    try testing.expectEqual(@as(u32, 1), fx.db.upload_counts);
}
```

`src/web/uploads_pages.zig` の `test "list: pagination links, and the empty list"` の後ろに足す。同じファイルの `views.Pagination, .{ test_ctx, "/a/users", 2, 3 }` は `.{ test_ctx, "/a/users", 2, 3, "" }` に直す。

```zig
test "list: the search form posts nothing, keeps the values and sits under the base path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var v = view(&.{}, 1, 1);
    v.search = .{ .fields = .{ .q = "cat", .ext = "png", .min = "1", .max = "2", .from = "2026-01-01", .to = "2026-02-01" }, .query = "&q=cat", .matches = 0 };
    const page = try list(a, test_ctx, v);
    try testing.expect(has(page, "<form method=\"get\" action=\"/z/u/uploads\">"));
    for ([_][]const u8{ "name=\"q\"", "value=\"cat\"", "value=\"png\"", "value=\"1\"", "value=\"2\"", "value=\"2026-01-01\"", "value=\"2026-02-01\"", "href=\"/z/u/uploads\">Clear the search" }) |part| {
        try testing.expect(has(page, part));
    }
}
```

- [ ] **Step 2: テストが失敗することを確かめる**

Run: `mise exec -- zig build test --summary all`
Expected: コンパイルエラー(`search` というフィールドがない、`Pagination` の引数の数)

- [ ] **Step 3: `uploads_pages.zig` を実装する**

`const views = @import("views/uploads.zig");` の前に `const upload_filter = @import("upload_filter.zig");` を足し、`ListView` の前に足す。

```zig
/// The search form above the list (Issue #37).
pub const Search = struct {
    fields: upload_filter.Fields = .{},
    /// The conditions for the pager's links (upload_filter.Parsed.query).
    query: []const u8 = "",
    /// How many uploads match; null without a condition.
    matches: ?u64 = null,
};
```

`ListView` の `last_page: u64,` の後ろに `search: Search = .{},` を足す。

- [ ] **Step 4: テンプレートを実装する**

`src/web/views/uploads.zt` の `Pagination` を置き換える。

```
/// Nothing when there is one page. `query` is what the other pages keep of the address: empty, or `&name=value...`.
pub templ Pagination(ctx: pages.Ctx, under: []const u8, page: u64, last_page: u64, query: []const u8) {
    if (last_page > 1) {
        <p class="pagination">
            if (page > 1) {
                <a href="{ctx.base}{under}?page={page - 1}{query}">Previous</a>
            }
            <span>Page {page} of {last_page}</span>
            if (page < last_page) {
                <a href="{ctx.base}{under}?page={page + 1}{query}">Next</a>
            }
        </p>
    }
}
```

`List` を置き換え、その前に `SearchForm` を足す。

```
/// A GET form: the conditions stay in the address.
templ SearchForm(ctx: pages.Ctx, s: uploads_pages.Search) {
    <form method="get" action="{ctx.base}/u/uploads">
        <div class="grid">
            <label>Name<input type="search" name="q" maxlength="255" value={s.fields.q} /></label>
            <label>Extension<input type="text" name="ext" maxlength="32" placeholder="png" value={s.fields.ext} /></label>
        </div>
        <div class="grid">
            <label>Min size (MB)<input type="number" name="min" min="0" step="any" value={s.fields.min} /></label>
            <label>Max size (MB)<input type="number" name="max" min="0" step="any" value={s.fields.max} /></label>
            <label>From<input type="date" name="from" value={s.fields.from} /></label>
            <label>To<input type="date" name="to" value={s.fields.to} /></label>
        </div>
        <button type="submit">Search</button>
    </form>
}

pub templ List(shell: pages.Shell, v: uploads_pages.ListView) {
    @layout.Layout(shell) {
        <h1>My Uploads</h1>
        if (v.message) |m| {
            @layout.Notice(m)
        }
        @SearchForm(shell.ctx, v.search)
        if (v.search.matches) |n| {
            <p>Matching uploads: {n}. <a href="{shell.ctx.base}/u/uploads">Clear the search</a></p>
        }
        if (v.rows.len == 0) {
            if (v.search.matches == null) {
                <p>No uploads found.</p>
            } else {
                <p>No uploads match these conditions.</p>
            }
        } else {
            <!-- "Delete all" deletes every upload, so it is not offered next to a part of them. -->
            if (v.search.matches == null) {
                <p><a role="button" class="secondary outline" href="{shell.ctx.base}/u/uploads/delete">Delete all uploads</a></p>
            }
            @Table(shell.ctx, uploads_pages.TableView{ .csrf = v.signed.csrf, .upload_url = v.upload_url, .rows = v.rows, .thumbnails = true })
        }
        @Pagination(shell.ctx, "/u/uploads", v.page, v.last_page, v.search.query)
    }
}
```

ほかの呼び出しに `""` を足す。

- `src/web/views/admin.zt`: `@uploads.Pagination(shell.ctx, "/a/users", v.page, v.last_page, "")` と `@uploads.Pagination(shell.ctx, v.table.delete_under, v.page, v.last_page, "")`
- `src/web/views/requests.zt`: `@uploads.Pagination(shell.ctx, "/a/users/requests", v.page, v.last_page, "")`

- [ ] **Step 5: ハンドラを実装する**

`src/web/uploads_ui.zig` に `const upload_filter = @import("upload_filter.zig");` を足し、`list` を置き換える。

```zig
pub fn list(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer) !ui.Response {
    const prefs = (try self.db.findPreferences(arena, v.user.id)) orelse model.Preferences{};
    const per = perPage(prefs);
    const signed = try self.signed(v);
    // The dates of the search are days of the zone the list shows its dates in.
    const zone = try tz.open(arena, self.io, self.state.zone_dir, prefs.timezone);
    const search = try upload_filter.parse(arena, req.query, zone);
    const matches: ?u64 = if (search.active()) try self.db.countUploads(arena, v.user.id, search.filter) else null;
    const last = lastPage(matches orelse signed.upload_count, per);
    const page = pageNumber(try forms.field(arena, req.query, "page"), last);
    const rows = try self.db.listUploads(arena, v.user.id, search.filter, per, (page - 1) * per);
    return .{ .body = try view.list(arena, self.ctx(), .{
        .signed = signed,
        .message = pages.doneMessage(try forms.field(arena, req.query, "done")),
        .upload_url = self.cfg.upload_url,
        .rows = try viewRows(self, arena, prefs.timezone, rows),
        .page = page,
        .last_page = last,
        .search = .{ .fields = search.fields, .query = search.query, .matches = matches },
    }) };
}
```

- [ ] **Step 6: テストが通ることを確かめる**

Run: `mise exec -- zig build test --summary all && mise exec -- zig fmt --check src build.zig build.zig.zon`
Expected: すべて PASS。

- [ ] **Step 7: ブラウザの見た目を確かめる**

Run: `mise exec -- zig build dev-build`、`scripts/smoke.sh` の起動方法に合わせて `zig-out/bin/zup-dev` を起動し、`/u/uploads` を開いて、フォームの並びが崩れないことを狭い幅と広い幅で確かめる。起動した dev サーバーは、確認後に止める。
Expected: 欄が Pico の `grid` で横並びになり、狭い幅では縦に並ぶ。CSP の違反がコンソールに出ない。

- [ ] **Step 8: コミット**

```bash
git add src/web/uploads_pages.zig src/web/uploads_ui.zig src/web/views/uploads.zt src/web/views/admin.zt src/web/views/requests.zt
git commit -m "feat: search the uploaded files from the list

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

(`src/web/views/*.zig` は生成物。`git status` で追跡対象になっていれば、一緒に足す。)

---

### Task 4: e2e、README、速さの測り直し

**Files:**
- Modify: `scripts/e2e.sh`(`list: usage in the header` の確認の後ろ)
- Modify: `README.md`(機能の `Web UI` の行)
- Modify: `docs/superpowers/specs/2026-12-27-zup-upload-search-design.md`(第 2.2 節)

**Interfaces:**
- Consumes: Task 3 の画面の文言 `Matching uploads: N.`
- Produces: なし

- [ ] **Step 1: e2e に確認を足す**

`scripts/e2e.sh` の `check_contains "list: usage in the header" ...` の後ろに足す。

```sh
S=$(page '/u/uploads?q=ONE&ext=PNG&max=1&from=1970-01-01')
check_contains "search: counts the matches" "Matching uploads: 1." "$S"
check_contains "search: lists the match" "one.png" "$S"
check "search: leaves the others out" "0" "$(printf '%s' "$S" | grep -c 'two\.txt')"
```

- [ ] **Step 2: README を直す**

`- **Web UI**: ログイン、ブラウザからのアップロード、一覧と削除、` の `一覧と削除、` を `一覧と検索と削除、` に置き換える。

- [ ] **Step 3: e2e を流す**

Run:
```bash
scripts/test-db.sh start
mise exec -- zig build --release=safe && scripts/e2e.sh
```
Expected: `FAIL` が 0。

- [ ] **Step 4: 実際の SQL で速さを測り直す**

`$CLAUDE_JOB_DIR/tmp/bench/bench.sh` を使う(無ければ、spec 第 2.2 節の条件で作り直す: `uploads` に約 100 万行、利用者ごとに 1,000 / 10,000 / 100,000 / 889,000 件)。`ci_like` の `WHERE` を、Task 2 の `upload_where` の `?` に値を入れた形(名前の語 `zzzz`、拡張子 `png`、サイズ 0〜18446744073709551615、期間 1970 年から 2100 年)に置き換え、`plain` は `upload_where` の条件をすべて無効にした形にする。`mariadb:10.11` と `mysql:8.0` で流す。
Expected: 絞り込みなしの時間が、変更前の `user_id = ?` だけの形と同程度。絞り込みありが、spec 第 2.2 節の 2 倍以内。これを超えたら、止めて報告する。

- [ ] **Step 5: spec に結果を書く**

第 2.2 節の最後の段落(「この測定には、サイズ、期間、拡張子の条件を含まない。…」)を、測り直した件数ごとの時間に置き換える。

- [ ] **Step 6: 全部を確かめる**

Run:
```bash
mise exec -- zig fmt --check src build.zig build.zig.zon
mise exec -- zig build test --summary all
mise exec -- zig build test-db --summary all
mise exec -- zig build --release=safe && scripts/smoke.sh
scripts/test-db.sh stop
git status --short
```
Expected: すべて PASS。

- [ ] **Step 7: コミット**

```bash
git add scripts/e2e.sh README.md docs/superpowers/specs/2026-12-27-zup-upload-search-design.md
git commit -m "test: cover the upload search end to end and record its speed

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```
