# Upload Calendar Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A month calendar of a user's own uploads (`GET /u/uploads/calendar`), with a count and up to four thumbnails a day, each day linking to the existing search of that day.

**Architecture:** A pure module `src/web/calendar.zig` reads `?month=`, computes where each day starts in the user's zone and groups rows into days. The handler fetches the month with the existing `listUploads` and the search's own `from`/`until`, so the counts match the search by construction. A small script loads the thumbnails two at a time.

**Tech Stack:** Zig 0.17.1, zt templates, Pico CSS, MariaDB Connector/C (MySQL 8.0 and MariaDB 10.11).

**Spec:** `docs/superpowers/specs/2026-12-27-zup-upload-calendar-design.md`

## Global Constraints

- No schema change; no change to `src/db/mysql.zig`, `src/fake_db.zig` or `src/model.zig`; no change to the API, the search or the list's behaviour.
- UI text is English. Code comments are English. Docs under `docs/` and `README.md` are Japanese.
- No inline script, no `style=` / `<style>`, no `on…=` attribute in templates (CSP, checked by a test in `web/pages.zig`). Comments inside template markup are `<!-- -->`.
- A day is `tz.startOfDay(zone, D)` up to `tz.startOfDay(zone, D + 1)`. Never derive a day by formatting a row's date.
- At most 4 pictures a day, newest first (`created_at DESC, id DESC`). At most 2 thumbnails loading at a time.
- Months are 1970-01 to 9999-12. Weeks start on Sunday.
- Commits: subject line only, then the trailer `Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>` as a second `-m`. Never `--no-verify`. If a commit fails, stop and report.
- Work on the branch `feat/upload-calendar` (already created).

**Commands used below** (run from the repository root):

- Unit tests: `mise exec -- zig build test -Dmariadb-include=/usr/include/mysql` — expected: exit 0. The `[thumbnail] (warn)` / `[mail] (warn)` lines and a `failed command:` line are normal output of the passing suite; judge by the exit status.
- Format: `mise exec -- zig fmt --check src` — expected: no output.

## Review Focus

- A thumbnail that fails (404, 429, broken file): the pictures after it must still load. (Task 5, browser check.)
- A row whose `created_at` is NULL (left by the PHP application): on no day, and no error. (Task 2 test.)
- A row whose name is outside the allowlist: counted, no picture, never in a URL. (Task 2 test.)
- `UI_BASE_PATH=/z`: every link, `data-src` and the script carry the prefix. (Task 2 and 3 tests.)
- A user whose zone is already in the next month while UTC is not: the default month is theirs. (Task 1 and 2 tests.)

## File Structure

| File | Change |
|---|---|
| `src/web/tz.zig` | Public `daysInMonth`, `epochDay`, `localSeconds` |
| `src/web/upload_filter.zig` | Uses those instead of its own date math |
| `src/web/calendar.zig` (new) | Month parsing and moving, day starts, grouping rows into days |
| `src/web/uploads_pages.zig` | `Cell`, `MonthLink`, `CalendarView`, `calendar()` |
| `src/web/views/uploads.zt` | `Calendar` template; the "Calendar" link on the list |
| `src/web/uploads_ui.zig` | `calendar()` handler and its tests |
| `src/web/ui.zig` | Route `/u/uploads/calendar` |
| `src/web/assets/calendar.js` (new), `src/web/assets.zig` | The loader |
| `src/web/assets/app.css` | Calendar styles |
| `src/all_tests.zig` | Imports `web/calendar.zig` |
| `src/db_tests.zig`, `scripts/e2e.sh` | Real-database checks |
| `README.md`, `docs/ops.md`, `src/web/assets/README.md`, the spec | Docs |

---

### Task 1: Date math and the calendar module

**Files:**
- Modify: `src/web/tz.zig` (add three public functions after `startOfDay`/`offsetAt`; tests at the end)
- Modify: `src/web/upload_filter.zig` (`epochDay`)
- Create: `src/web/calendar.zig`
- Modify: `src/all_tests.zig`

**Interfaces:**
- Consumes: `tz.startOfDay(zone: ?std.Tz, epoch_day: i64) i64`, `model.UploadRow`.
- Produces:
  - `tz.daysInMonth(year: i64, month: i64) i64`, `tz.epochDay(year: i64, month: i64, day: i64) i64`, `tz.localSeconds(zone: ?std.Tz, t: i64) i64`
  - `calendar.Month{ year: u16, month: u8 }`, `calendar.pictures_per_day = 4`, `calendar.max_starts = 32`
  - `calendar.parseMonth(s: []const u8) ?Month`, `calendar.monthAt(zone, now: i64) Month`, `calendar.shift(m, by: i32) ?Month`
  - `calendar.monthName(m) []const u8`, `calendar.dayCount(m) u8`, `calendar.firstWeekday(m) u8` (0 = Sunday)
  - `calendar.dayStarts(zone, m, buf: *[max_starts]i64) []const i64` (dayCount + 1 instants)
  - `calendar.Day{ count: u64, pictures: [4]u64, shown: u8 }`
  - `calendar.group(rows: []const model.UploadRow, starts: []const i64, isPicture: *const fn ([]const u8) bool, out: *[max_starts - 1]Day) []const Day`

- [ ] **Step 1: Write the failing tests**

Append to `src/web/tz.zig`:

```zig
test "epochDay and daysInMonth: the Gregorian calendar" {
    try testing.expectEqual(@as(i64, 0), epochDay(1970, 1, 1));
    try testing.expectEqual(@as(i64, 11017), epochDay(2000, 3, 1));
    try testing.expectEqual(@as(i64, 20520), epochDay(2026, 3, 8));
    try testing.expectEqual(@as(i64, 29), daysInMonth(2024, 2));
    try testing.expectEqual(@as(i64, 29), daysInMonth(2000, 2));
    try testing.expectEqual(@as(i64, 28), daysInMonth(2100, 2));
    try testing.expectEqual(@as(i64, 30), daysInMonth(2026, 11));
    try testing.expectEqual(@as(i64, 31), daysInMonth(2026, 12));
}

test "localSeconds: the zone's clocks, UTC's without a zone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var fixed = try parsed(try tzif(arena_state.allocator(), &.{}, &.{.{ .off = 32400, .name = "JST" }}, "JST-9"));
    defer fixed.deinit();
    try testing.expectEqual(@as(i64, 32400), localSeconds(fixed, 0));
    try testing.expectEqual(@as(i64, 0), localSeconds(null, 0));
}
```

Create `src/web/calendar.zig` with only the header, the imports and these tests:

```zig
//! The month calendar of the uploads (Issue #38): which month the query string asks for, where its days start, and
//! which uploads fall on which day. Knows nothing of HTTP or of the database.
const std = @import("std");
const model = @import("../model.zig");
const tz = @import("tz.zig");

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;

test "parseMonth: YYYY-MM from 1970 to 9999, nothing else" {
    try testing.expectEqual(Month{ .year = 2026, .month = 12 }, parseMonth("2026-12").?);
    try testing.expectEqual(Month{ .year = 1970, .month = 1 }, parseMonth("1970-01").?);
    try testing.expectEqual(Month{ .year = 9999, .month = 12 }, parseMonth("9999-12").?);
    for ([_][]const u8{ "", "2026", "2026-1", "2026-13", "2026-00", "1969-12", "2026/12", "202a-01", "2026-12-01", "+026-12", " 2026-12" }) |s| {
        try testing.expect(parseMonth(s) == null);
    }
}

test "monthAt: the month of the zone's clocks" {
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, tz.zoneinfo_dir, .{});
    defer dir.close(testing.io);
    var tokyo = (try tz.open(testing.allocator, testing.io, dir, "Asia/Tokyo")).?;
    defer tokyo.deinit();
    const evening = tz.epochDay(2026, 12, 31) * std.time.s_per_day + 20 * 3600; // 05:00 on 1 January in Tokyo
    try testing.expectEqual(Month{ .year = 2026, .month = 12 }, monthAt(null, evening));
    try testing.expectEqual(Month{ .year = 2027, .month = 1 }, monthAt(tokyo, evening));
}

test "shift, dayCount, firstWeekday and monthName" {
    try testing.expectEqual(Month{ .year = 2025, .month = 12 }, shift(.{ .year = 2026, .month = 1 }, -1).?);
    try testing.expectEqual(Month{ .year = 2027, .month = 12 }, shift(.{ .year = 2026, .month = 12 }, 12).?);
    try testing.expect(shift(.{ .year = 1970, .month = 1 }, -1) == null);
    try testing.expect(shift(.{ .year = 1970, .month = 12 }, -12) == null);
    try testing.expect(shift(.{ .year = 9999, .month = 12 }, 1) == null);
    try testing.expectEqual(@as(u8, 29), dayCount(.{ .year = 2024, .month = 2 }));
    try testing.expectEqual(@as(u8, 2), firstWeekday(.{ .year = 2026, .month = 12 })); // a Tuesday
    try testing.expectEqual(@as(u8, 4), firstWeekday(.{ .year = 2026, .month = 1 })); // a Thursday
    try testing.expectEqualStrings("December", monthName(.{ .year = 2026, .month = 12 }));
}

test "dayStarts: one instant a day and the next month's first" {
    var buf: [max_starts]i64 = undefined;
    const starts = dayStarts(null, .{ .year = 2026, .month = 12 }, &buf);
    try testing.expectEqual(@as(usize, 32), starts.len);
    try testing.expectEqual(tz.epochDay(2026, 12, 1) * std.time.s_per_day, starts[0]);
    try testing.expectEqual(tz.epochDay(2027, 1, 1) * std.time.s_per_day, starts[31]);
    try testing.expectEqual(@as(usize, 29), dayStarts(null, .{ .year = 2026, .month = 2 }, &buf).len);
}

fn row(id: u64, name: []const u8, created: ?i64) model.UploadRow {
    return .{ .id = id, .name = name, .original_name = name, .size = 1, .views = 0, .created = created };
}

fn isPng(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".png");
}

test "group: from the start of a day up to the next, newest pictures first, at most four" {
    var out: [max_starts - 1]Day = undefined;
    const days = group(&.{
        row(12, "l.png", 300), // the next month
        row(11, "k.png", 299),
        row(10, "j.png", 200),
        row(9, "i.png", 199),
        row(8, "h.txt", 150),
        row(7, "g.png", 140),
        row(6, "f.png", 130),
        row(5, "e.png", 120),
        row(4, "d.png", 110),
        row(3, "c.png", 100),
        row(2, "b.png", 99), // the month before
        row(1, "a.png", null),
    }, &.{ 100, 200, 300 }, &isPng, &out);
    try testing.expectEqual(@as(usize, 2), days.len);
    try testing.expectEqual(@as(u64, 7), days[0].count);
    try testing.expectEqualSlices(u64, &.{ 9, 7, 6, 5 }, days[0].pictures[0..days[0].shown]);
    try testing.expectEqual(@as(u64, 2), days[1].count);
    try testing.expectEqualSlices(u64, &.{ 11, 10 }, days[1].pictures[0..days[1].shown]);
}
```

In `src/all_tests.zig`, add after `_ = @import("web/assets.zig");`:

```zig
    _ = @import("web/calendar.zig");
```

- [ ] **Step 2: Run the unit tests to verify they fail**

Expected: compile errors, `use of undeclared identifier 'epochDay'` / `'parseMonth'`.

- [ ] **Step 3: Write the implementation**

In `src/web/tz.zig`, after `fn offsetAt`:

```zig
/// What the clocks of `zone` show at the instant `t`, as epoch seconds; UTC's when there is no zone or it does not
/// tell, as `format`.
pub fn localSeconds(zone: ?std.Tz, t: i64) i64 {
    const z = zone orelse return t;
    return t + offsetAt(z, t);
}

/// The number of days of `month` (1 to 12) in `year`.
pub fn daysInMonth(year: i64, month: i64) i64 {
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    return switch (month) {
        2 => if (leap) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// A date of the Gregorian calendar as days since 1970-01-01. `month` is 1 to 12; `day` is not checked.
pub fn epochDay(year: i64, month: i64, day: i64) i64 {
    // The year starting in March puts the leap day last, so the months before have fixed lengths.
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const of_era = y - era * 400;
    const m = if (month > 2) month - 3 else month + 9;
    const of_year = @divFloor(153 * m + 2, 5) + day - 1;
    const in_era = of_era * 365 + @divFloor(of_era, 4) - @divFloor(of_era, 100) + of_year;
    return era * 146097 + in_era - 719468;
}
```

In `src/web/upload_filter.zig`, in `fn epochDay`, replace everything from `if (year < 1970 or month < 1 or month > 12 or day < 1) return null;` to the end of the function with:

```zig
    if (year < 1970 or month < 1 or month > 12 or day < 1 or day > tz.daysInMonth(year, month)) return null;
    return tz.epochDay(year, month, day);
}
```

In `src/web/calendar.zig`, between the imports and the tests:

```zig
/// The years the search reads (upload_filter.zig), so every day of the calendar can be searched.
pub const first_year = 1970;
pub const last_year = 9999;
/// Pictures shown on one day.
pub const pictures_per_day = 4;
/// Room for `dayStarts`: the longest month and the start of the next.
pub const max_starts = 32;

pub const Month = struct {
    year: u16,
    /// 1 to 12.
    month: u8,
};

/// `YYYY-MM` from 1970 to 9999; null for anything else.
pub fn parseMonth(s: []const u8) ?Month {
    if (s.len != 7 or s[4] != '-') return null;
    for (s[0..4]) |ch| if (!std.ascii.isDigit(ch)) return null;
    for (s[5..7]) |ch| if (!std.ascii.isDigit(ch)) return null;
    const year = std.fmt.parseInt(u16, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    if (year < first_year or month < 1 or month > 12) return null;
    return .{ .year = year, .month = month };
}

/// The month the clocks of `zone` are in at the instant `now` (epoch seconds, from 1970 on).
pub fn monthAt(zone: ?std.Tz, now: i64) Month {
    const local: u64 = @intCast(@max(tz.localSeconds(zone, now), 0));
    const of_year = (std.time.epoch.EpochSeconds{ .secs = local }).getEpochDay().calculateYearDay();
    return .{ .year = of_year.year, .month = of_year.calculateMonthDay().month.numeric() };
}

/// `m` moved by `by` months; null when that leaves 1970-01 to 9999-12.
pub fn shift(m: Month, by: i32) ?Month {
    const index = @as(i32, m.year) * 12 + (m.month - 1) + by;
    const year = @divFloor(index, 12);
    if (year < first_year or year > last_year) return null;
    return .{ .year = @intCast(year), .month = @intCast(@mod(index, 12) + 1) };
}

pub fn monthName(m: Month) []const u8 {
    const all = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
    return all[m.month - 1];
}

pub fn dayCount(m: Month) u8 {
    return @intCast(tz.daysInMonth(m.year, m.month));
}

/// The weekday of the 1st, 0 for Sunday. 1970-01-01 was a Thursday.
pub fn firstWeekday(m: Month) u8 {
    return @intCast(@mod(tz.epochDay(m.year, m.month, 1) + 4, 7));
}

/// The instant each day of `m` starts in `zone`, and the one the next month starts: day `d` (1 to `dayCount`) is
/// from `[d - 1]` on and before `[d]`. These are the search's own `from` and `until` of that day.
pub fn dayStarts(zone: ?std.Tz, m: Month, buf: *[max_starts]i64) []const i64 {
    const first = tz.epochDay(m.year, m.month, 1);
    const out = buf[0 .. @as(usize, dayCount(m)) + 1];
    for (out, 0..) |*start, i| start.* = tz.startOfDay(zone, first + @as(i64, @intCast(i)));
    return out;
}

pub const Day = struct {
    count: u64 = 0,
    /// The upload numbers of the newest pictures: `pictures[0..shown]`.
    pictures: [pictures_per_day]u64 = @splat(0),
    shown: u8 = 0,
};

/// The rows of a month, newest first as the database lists them, by day; the first of what is returned is the 1st.
pub fn group(rows: []const model.UploadRow, starts: []const i64, isPicture: *const fn ([]const u8) bool, out: *[max_starts - 1]Day) []const Day {
    const days = out[0 .. starts.len - 1];
    @memset(days, .{});
    for (rows) |r| {
        const t = r.created orelse continue;
        // Every day is asked on its own, as the search asks: a day the clocks skipped stays empty.
        for (days, starts[0..days.len], starts[1..]) |*day, from, until| {
            if (t < from or t >= until) continue;
            day.count += 1;
            if (day.shown < pictures_per_day and isPicture(r.name)) {
                day.pictures[day.shown] = r.id;
                day.shown += 1;
            }
        }
    }
    return days;
}
```

- [ ] **Step 4: Run the unit tests and the format check**

Expected: both pass, including the existing `upload_filter` tests (they pin the refactored date math).

- [ ] **Step 5: Commit**

```bash
git add src/web/tz.zig src/web/upload_filter.zig src/web/calendar.zig src/all_tests.zig
git commit -m "feat(calendar): work out the days of a month and what falls on each" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 2: The calendar page

**Files:**
- Modify: `src/web/uploads_pages.zig` (types and `calendar()`, after `list`)
- Modify: `src/web/views/uploads.zt`
- Modify: `src/web/uploads_ui.zig` (handler and tests)
- Modify: `src/web/ui.zig` (`Page` enum, `table`, `answer`)
- Modify: `src/web/assets/app.css`

**Interfaces:**
- Consumes: everything Task 1 produces; `self.db.listUploads(arena, user_id, filter, limit, offset)`; `self.state.thumbs`.
- Produces: `uploads_ui.calendar(self, arena, req, v, now_ms) !ui.Response`; the page's `<img alt="" data-src="{base}/u/uploads/{id}/thumbnail">` inside `.calendar .thumbs` (Task 3 loads them).

- [ ] **Step 1: Write the failing tests**

In `src/web/uploads_ui.zig`, add to the test section (before `const FakeDb`):

```zig
const image_runner = @import("../image/runner.zig");
const thumbnails = @import("../image/thumbnails.zig");

/// A thumbnail service for a test: the calendar only asks whether there is one.
const Thumbs = struct {
    runner: image_runner.Runner = undefined,
    service: thumbnails.Service = undefined,

    fn start(self: *Thumbs, fx: *Fx) !void {
        self.service = try thumbnails.Service.init(testing.allocator, testing.io, fx.tmp.dir, &self.runner, 1);
        fx.state.thumbs = &self.service;
    }
};

fn dayStart(year: i64, month: i64, day: i64) i64 {
    return tz.epochDay(year, month, day) * std.time.s_per_day;
}

test "calendar: a day shows its count and the four newest pictures, and links to that day's search" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var th: Thumbs = .{};
    try th.start(&fx);
    defer th.service.deinit();
    const day = dayStart(2027, 1, 10);
    // The numbers of the uploads are 1, 2, 3... in this order.
    for ([_][]const u8{ "a1.png", "a2.png", "a3.png", "a4.png", "a5.png", "note.txt" }, 0..) |name, i| {
        try fx.db.seedUploadAt(7, name, name, 1, day + @as(i64, @intCast(i)));
    }
    try fx.db.seedUploadAt(8, "oth.png", "theirs.png", 1, day + 100);
    try fx.db.seedUploadAt(7, "nul.png", "undated.png", 1, null);
    const me = try fx.signIn(t0);
    const r = try fx.get("/u/uploads/calendar", me, t0); // t0 is 2027-01-15
    try testing.expectEqual(std.http.Status.ok, r.status);
    try testing.expect(has(r.body, ">January 2027<"));
    try testing.expect(has(r.body, "href=\"/u/uploads?from=2027-01-10&amp;to=2027-01-10\""));
    try testing.expect(has(r.body, ">6 files<"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.body, "/u/uploads?from="));
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, r.body, "data-src="));
    var at: usize = 0;
    for ([_]u64{ 5, 4, 3, 2 }) |id| {
        const src = try std.fmt.allocPrint(fx.arena(), "data-src=\"/u/uploads/{d}/thumbnail\"", .{id});
        at = std.mem.indexOfPos(u8, r.body, at, src).?;
    }
    // no src of their own: the script gives it
    try testing.expect(!has(r.body, " src=\"/u/uploads/"));
}

test "calendar: without thumbnails a day shows only its count" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "one.png", 1, dayStart(2027, 1, 10));
    const me = try fx.signIn(t0);
    const r = try fx.get("/u/uploads/calendar", me, t0);
    try testing.expect(has(r.body, ">1 file<"));
    try testing.expect(!has(r.body, "<img"));
}

test "calendar: a name the server would not serve gets no picture, and is counted" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var th: Thumbs = .{};
    try th.start(&fx);
    defer th.service.deinit();
    try fx.db.seedUploadAt(7, "../x.png", "legacy.png", 1, dayStart(2027, 1, 10));
    const me = try fx.signIn(t0);
    const r = try fx.get("/u/uploads/calendar", me, t0);
    try testing.expect(has(r.body, ">1 file<"));
    try testing.expect(!has(r.body, "<img") and !has(r.body, "../x.png"));
}

test "calendar: every day's count is what the search of that day finds" {
    const cases = [_]struct { zone: []const u8, year: u16, month: u8, days: u32 }{
        .{ .zone = "UTC", .year = 2026, .month = 12, .days = 31 },
        .{ .zone = "Asia/Tokyo", .year = 2026, .month = 12, .days = 31 },
        .{ .zone = "America/New_York", .year = 2026, .month = 3, .days = 31 }, // the clocks jump on the 8th
        .{ .zone = "America/New_York", .year = 2026, .month = 11, .days = 30 }, // and go back on the 1st
    };
    for (cases) |case| {
        var fx: Fx = undefined;
        try fx.setup("");
        defer fx.deinit();
        try fx.db.seedPreferences(7, case.zone, 6);
        // An upload every 5 h 17 min, from two days before the month to two after: every day has some, and some
        // are close to midnight.
        const first = dayStart(case.year, case.month, 1);
        var t = first - 2 * std.time.s_per_day;
        var i: usize = 0;
        while (t < first + 33 * std.time.s_per_day) : (t += 19_020) {
            const name = try std.fmt.allocPrint(fx.arena(), "f{d}.txt", .{i});
            try fx.db.seedUploadAt(7, name, name, 1, t);
            i += 1;
        }
        const me = try fx.signIn(t0);
        const query = try std.fmt.allocPrint(fx.arena(), "month={d}-{d:0>2}", .{ case.year, case.month });
        const page = try fx.getQuery("/u/uploads/calendar", query, me, t0);
        var links = std.mem.splitSequence(u8, page.body, "href=\"/u/uploads?from=");
        _ = links.first();
        var days: u32 = 0;
        var total: u64 = 0;
        while (links.next()) |part| {
            const date = part[0..10];
            const mark = "class=\"count\">";
            const after = part[std.mem.indexOf(u8, part, mark).? + mark.len ..];
            const count = after[0..std.mem.indexOfScalar(u8, after, ' ').?];
            const found = try fx.getQuery("/u/uploads", try std.fmt.allocPrint(fx.arena(), "from={s}&to={s}", .{ date, date }), me, t0);
            try testing.expect(has(found.body, try std.fmt.allocPrint(fx.arena(), "Matching uploads: {s}.", .{count})));
            days += 1;
            total += try std.fmt.parseInt(u64, count, 10);
        }
        try testing.expectEqual(case.days, days);
        const whole = try fx.getQuery("/u/uploads", try std.fmt.allocPrint(fx.arena(), "from={d}-{d:0>2}-01&to={d}-{d:0>2}-{d}", .{ case.year, case.month, case.year, case.month, case.days }), me, t0);
        try testing.expect(has(whole.body, try std.fmt.allocPrint(fx.arena(), "Matching uploads: {d}.", .{total})));
    }
}

test "calendar: the month asked for, this month of the user's zone otherwise, and none past the ends" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const asked = try fx.getQuery("/u/uploads/calendar", "month=2026-12", me, t0);
    try testing.expect(has(asked.body, ">December 2026<"));
    for ([_][]const u8{ "2025-12\">« 2025<", "2026-11\">‹ Nov<", "2027-01\">Jan ›<", "2027-12\">2027 »<" }) |link| {
        try testing.expect(has(asked.body, try std.fmt.allocPrint(fx.arena(), "href=\"/u/uploads/calendar?month={s}", .{link})));
    }
    const oldest = try fx.getQuery("/u/uploads/calendar", "month=1970-01", me, t0);
    try testing.expect(has(oldest.body, ">January 1970<") and !has(oldest.body, "month=1969"));
    try testing.expect(has(oldest.body, "month=1970-02") and has(oldest.body, "month=1971-01"));
    const newest = try fx.getQuery("/u/uploads/calendar", "month=9999-12", me, t0);
    try testing.expect(has(newest.body, "month=9999-11") and !has(newest.body, "month=10000"));
    for ([_][]const u8{ "month=2026-13", "month=abc", "month=" }) |query| {
        try testing.expect(has((try fx.getQuery("/u/uploads/calendar", query, me, t0)).body, ">January 2027<"));
    }

    // 2026-12-31 20:00 UTC is already January in Tokyo.
    var tokyo: Fx = undefined;
    try tokyo.setup("");
    defer tokyo.deinit();
    const now_ms = (dayStart(2026, 12, 31) + 20 * 3600) * 1000;
    const utc_user = try tokyo.signIn(now_ms);
    try testing.expect(has((try tokyo.get("/u/uploads/calendar", utc_user, now_ms)).body, ">December 2026<"));
    try tokyo.db.seedPreferences(7, "Asia/Tokyo", 6);
    try testing.expect(has((try tokyo.get("/u/uploads/calendar", utc_user, now_ms)).body, ">January 2027<"));
}

test "calendar: needs a session, takes only GET, and keeps the base path" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var th: Thumbs = .{};
    try th.start(&fx);
    defer th.service.deinit();
    try fx.db.seedUploadAt(7, "aaa.png", "one.png", 1, dayStart(2027, 1, 10));
    try testing.expectEqualStrings("/z/login", (try fx.get("/z/u/uploads/calendar", null, t0)).location.?);
    const me = try fx.signIn(t0);
    const r = try fx.get("/z/u/uploads/calendar", me, t0);
    for ([_][]const u8{
        "href=\"/z/u/uploads?from=2027-01-10&amp;to=2027-01-10\"",
        "data-src=\"/z/u/uploads/1/thumbnail\"",
        "href=\"/z/u/uploads/calendar?month=2026-12\"",
        "href=\"/z/u/uploads\">Back to My Uploads",
    }) |part| {
        try testing.expect(has(r.body, part));
    }
    try testing.expect(has((try fx.get("/z/u/uploads", me, t0)).body, "href=\"/z/u/uploads/calendar\">Calendar<"));
    try testing.expectEqual(std.http.Status.method_not_allowed, (try fx.post("/z/u/uploads/calendar", "", me, t0)).status);
    // `calendar` as the name of an upload to delete is still that route.
    try testing.expectEqual(std.http.Status.not_found, (try fx.get("/z/u/uploads/calendar/delete", me, t0)).status);
}
```

- [ ] **Step 2: Run the unit tests to verify they fail**

Expected: the new tests fail (404 where 200 is expected).

- [ ] **Step 3: Write the view types**

In `src/web/uploads_pages.zig`, after `pub fn list`:

```zig
/// One square of the calendar (Issue #38).
pub const Cell = struct {
    /// 0: before the 1st or after the last day.
    day: u8 = 0,
    /// `YYYY-MM-DD`, for the link to that day's search; empty for a day without uploads.
    date: []const u8 = "",
    /// `1 file`, `3 files`; empty without uploads.
    label: []const u8 = "",
    /// The numbers of the uploads whose thumbnails are shown.
    pictures: []const u64 = &.{},
};

pub const MonthLink = struct {
    /// `YYYY-MM`, for `?month=`.
    month: []const u8,
    label: []const u8,
};

pub const CalendarView = struct {
    signed: pages.Signed,
    /// `December 2026`.
    title: []const u8,
    /// Each null past 1970-01 or 9999-12.
    previous_year: ?MonthLink,
    previous_month: ?MonthLink,
    next_month: ?MonthLink,
    next_year: ?MonthLink,
    /// Sunday first.
    weeks: []const [7]Cell,
};

pub fn calendar(arena: std.mem.Allocator, ctx: pages.Ctx, v: CalendarView) pages.Error![]const u8 {
    return pages.render(arena, views.Calendar, .{ try pages.shell(arena, ctx, "Upload Calendar", v.signed), v });
}
```

- [ ] **Step 4: Write the template**

In `src/web/views/uploads.zt`, in `List`, add between the `if (v.message)` block and `@SearchForm(...)`:

```
        <p><a href="{shell.ctx.base}/u/uploads/calendar">Calendar</a></p>
```

After the `List` template, add:

```
/// A link to another month; nothing past the first and the last.
templ MonthAnchor(ctx: pages.Ctx, link: ?uploads_pages.MonthLink) {
    if (link) |l| {
        <a href="{ctx.base}/u/uploads/calendar?month={l.month}">{l.label}</a>
    }
}

/// A day with uploads is one link to the search of that day. The pictures have no `src`: assets/calendar.js gives it,
/// two at a time.
templ DayCell(ctx: pages.Ctx, c: uploads_pages.Cell) {
    if (c.date.len > 0) {
        <a href="{ctx.base}/u/uploads?from={c.date}&amp;to={c.date}">
            <span class="day"><span>{c.day}</span><span class="count">{c.label}</span></span>
            if (c.pictures.len > 0) {
                <span class="thumbs">
                    for (c.pictures) |id| {
                        <img alt="" data-src="{ctx.base}/u/uploads/{id}/thumbnail" />
                    }
                </span>
            }
        </a>
    } else {
        if (c.day > 0) {
            <span class="day">{c.day}</span>
        }
    }
}

pub templ Calendar(shell: pages.Shell, v: uploads_pages.CalendarView) {
    @layout.Layout(shell) {
        <h1>Upload Calendar</h1>
        <p><a href="{shell.ctx.base}/u/uploads">Back to My Uploads</a></p>
        <div class="calendar-nav">
            @MonthAnchor(shell.ctx, v.previous_year)
            @MonthAnchor(shell.ctx, v.previous_month)
            <h2>{v.title}</h2>
            @MonthAnchor(shell.ctx, v.next_month)
            @MonthAnchor(shell.ctx, v.next_year)
        </div>
        <table class="calendar">
            <thead><tr><th>Sun</th><th>Mon</th><th>Tue</th><th>Wed</th><th>Thu</th><th>Fri</th><th>Sat</th></tr></thead>
            <tbody>
                for (v.weeks) |week| {
                    <tr>
                        for (week) |cell| {
                            <td>
                                @DayCell(shell.ctx, cell)
                            </td>
                        }
                    </tr>
                }
            </tbody>
        </table>
    }
}
```

- [ ] **Step 5: Write the handler and the route**

In `src/web/uploads_ui.zig`, add the import next to the others:

```zig
const upload_calendar = @import("calendar.zig");
```

Add after `pub fn list`:

```zig
/// The rows the list would put a picture on (uploads.zt, `Line`).
fn hasThumbnail(name: []const u8) bool {
    return names.isValidName(name) and view.isImage(name);
}

fn noThumbnail(_: []const u8) bool {
    return false;
}

/// The link `by` months away: a year back, a month back, a month on or a year on.
fn monthLink(arena: Allocator, from: upload_calendar.Month, by: i32) Allocator.Error!?view.MonthLink {
    const to = upload_calendar.shift(from, by) orelse return null;
    const short = upload_calendar.monthName(to)[0..3];
    return .{
        .month = try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}", .{ to.year, to.month }),
        .label = switch (by) {
            -12 => try std.fmt.allocPrint(arena, "« {d}", .{to.year}),
            -1 => try std.fmt.allocPrint(arena, "‹ {s}", .{short}),
            1 => try std.fmt.allocPrint(arena, "{s} ›", .{short}),
            else => try std.fmt.allocPrint(arena, "{d} »", .{to.year}),
        },
    };
}

/// `GET /u/uploads/calendar?month=YYYY-MM` (Issue #38): the days of a month in the user's zone, with how many uploads
/// each has and the newest pictures. A day links to the search of that day, which finds as many.
pub fn calendar(self: anytype, arena: Allocator, req: ui.Request, v: ui.Viewer, now_ms: i64) !ui.Response {
    const prefs = (try self.db.findPreferences(arena, v.user.id)) orelse model.Preferences{};
    const zone = try tz.open(arena, self.io, self.state.zone_dir, prefs.timezone);
    const asked = try forms.field(arena, req.query, "month");
    const month = (if (asked) |s| upload_calendar.parseMonth(s) else null) orelse
        upload_calendar.monthAt(zone, @divFloor(now_ms, 1000));

    var starts_buf: [upload_calendar.max_starts]i64 = undefined;
    const starts = upload_calendar.dayStarts(zone, month, &starts_buf);
    // All of the month's rows, by the search's own conditions: the counts are the ones the search finds.
    const filter: model.UploadFilter = .{ .from = starts[0], .until = starts[starts.len - 1] };
    const rows = try self.db.listUploads(arena, v.user.id, filter, std.math.maxInt(u64), 0);
    // Without thumbnails the pictures would be the files themselves, a month of them: none are shown.
    const picture: *const fn ([]const u8) bool = if (self.state.thumbs != null) &hasThumbnail else &noThumbnail;
    var days_buf: [upload_calendar.max_starts - 1]upload_calendar.Day = undefined;
    const days = upload_calendar.group(rows, starts, picture, &days_buf);

    const lead: usize = upload_calendar.firstWeekday(month);
    const weeks = try arena.alloc([7]view.Cell, (lead + days.len + 6) / 7);
    for (weeks) |*week| week.* = @splat(.{});
    for (days, 0..) |d, i| {
        const cell = &weeks[(lead + i) / 7][(lead + i) % 7];
        cell.day = @intCast(i + 1);
        if (d.count == 0) continue;
        cell.date = try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ month.year, month.month, cell.day });
        cell.label = try std.fmt.allocPrint(arena, "{d} {s}", .{ d.count, if (d.count == 1) "file" else "files" });
        cell.pictures = try arena.dupe(u64, d.pictures[0..d.shown]);
    }

    return .{ .body = try view.calendar(arena, self.ctx(), .{
        .signed = try self.signed(v),
        .title = try std.fmt.allocPrint(arena, "{s} {d}", .{ upload_calendar.monthName(month), month.year }),
        .previous_year = try monthLink(arena, month, -12),
        .previous_month = try monthLink(arena, month, -1),
        .next_month = try monthLink(arena, month, 1),
        .next_year = try monthLink(arena, month, 12),
        .weeks = weeks,
    }) };
}
```

In `src/web/ui.zig`:

- in `const Page = enum {`, add `calendar,`;
- in `table`, after the `/u/uploads/delete` row: `.{ .path = "/u/uploads/calendar", .page = .calendar },`
- in `answer`, after `.uploads => ...`: `.calendar => uploads_ui.calendar(self, arena, req, c.viewer.?, now_ms),`

- [ ] **Step 6: Add the styles**

Append to `src/web/assets/app.css`:

```css

/* The upload calendar (Issue #38). Seven equal columns; a day shows at most four pictures, two a row. */
.calendar-nav { display: flex; flex-wrap: wrap; justify-content: center; align-items: center; gap: 1.25rem; }
.calendar-nav h2 { margin: 0; font-size: 1.25rem; }
.calendar { table-layout: fixed; width: 100%; }
.calendar th { text-align: center; padding: 0.25rem; }
.calendar td { vertical-align: top; padding: 0.25rem; border: 1px solid var(--pico-muted-border-color, #ccd); height: 5.5rem; }
.calendar td a { display: block; text-decoration: none; }
.calendar .day { display: flex; flex-wrap: wrap; justify-content: space-between; font-size: 0.8rem; color: var(--pico-muted-color, #666); }
.calendar .count { font-weight: 600; color: var(--pico-primary, #1976d2); }
.calendar .thumbs { display: flex; flex-wrap: wrap; gap: 2px; margin-top: 0.25rem; max-width: 82px; }
.calendar .thumbs img { width: 40px; height: 40px; }
@media (max-width: 640px) {
  .calendar-nav { gap: 0.25rem 1rem; }
  .calendar-nav h2 { order: -1; flex-basis: 100%; text-align: center; }
  .calendar td { padding: 0.1rem; }
  .calendar .thumbs { max-width: 42px; }
  .calendar .thumbs img { width: 20px; height: 20px; }
  .calendar .count { font-size: 0.7rem; }
}
```

- [ ] **Step 7: Run the unit tests and the format check**

Expected: both pass. If zt puts whitespace where a test expects none (for example inside `<h2>`), change the template so the element and its text are on one line, not the test.

- [ ] **Step 8: Commit**

```bash
git add src/web/uploads_pages.zig src/web/views/uploads.zt src/web/uploads_ui.zig src/web/ui.zig src/web/assets/app.css
git commit -m "feat(calendar): show the uploads of a month at /u/uploads/calendar" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 3: Loading the pictures two at a time

**Files:**
- Create: `src/web/assets/calendar.js`
- Modify: `src/web/assets.zig` (`list` and the script test)
- Modify: `src/web/views/uploads.zt` (`Calendar`)
- Modify: `src/web/assets/app.css`, `src/web/assets/README.md`
- Modify: `src/web/uploads_ui.zig` (one line in the base path test)

**Interfaces:**
- Consumes: `.calendar img[data-src]` from Task 2.
- Produces: asset `calendar.js` at `{base}/assets/calendar.js`.

- [ ] **Step 1: Write the failing tests**

In `src/web/assets.zig`, after the test `"the stylesheet and script are served as such, ..."`:

```zig
test "the calendar's script is served as one, never uses innerHTML, and the stylesheet hides a picture without src" {
    const t = Table.init();
    const script = t.find("calendar.js").?.asset;
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", script.content_type);
    try std.testing.expect(std.mem.indexOf(u8, script.body, "innerHTML") == null);
    try std.testing.expect(std.mem.indexOf(u8, script.body, "eval(") == null);
    const css = t.find("app.css").?.asset.body;
    try std.testing.expect(std.mem.indexOf(u8, css, ".calendar .thumbs img:not([src]) { display: none; }") != null);
}
```

In `src/web/uploads_ui.zig`, in the test `"calendar: needs a session, takes only GET, and keeps the base path"`, add to the list of expected parts:

```zig
        "<script src=\"/z/assets/calendar.js\"></script>",
```

- [ ] **Step 2: Run the unit tests to verify they fail**

Expected: both new expectations fail.

- [ ] **Step 3: Write the script**

`src/web/assets/calendar.js`:

```js
// zup: the pictures of the upload calendar, two at a time (Issue #38). A month has up to 124 of them: asked for all
// at once they pass MAX_REQUESTS_PER_IP behind a trusted proxy, and keep the image workers too busy to make
// thumbnails, so the originals would be sent. Without this script a day shows its count only.
(function () {
  'use strict';
  var waiting = Array.prototype.slice.call(document.querySelectorAll('.calendar img[data-src]'));

  function next() {
    var img = waiting.shift();
    if (!img) return;
    function done() {
      img.removeEventListener('load', done);
      img.removeEventListener('error', done);
      next();
    }
    img.addEventListener('load', done);
    img.addEventListener('error', done);
    img.src = img.getAttribute('data-src');
  }

  next();
  next();
}());
```

- [ ] **Step 4: Serve it and use it**

In `src/web/assets.zig`, in `list`, after the `upload.js` entry:

```zig
    .{ .name = "calendar.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("assets/calendar.js") },
```

In `src/web/views/uploads.zt`, in `Calendar`, after `</table>`:

```
        <script src="{shell.ctx.base}/assets/calendar.js"></script>
```

In `src/web/assets/app.css`, after the line `.calendar .thumbs img { width: 40px; height: 40px; }`:

```css
.calendar .thumbs img:not([src]) { display: none; }
```

In `src/web/assets/README.md`, change the row `| `app.css`, `upload.js`, `favicon.svg` | ...` to:

```
| `app.css`, `upload.js`, `calendar.js`, `favicon.svg` | zup's own (AGPL-3.0-only, like the rest of the repository). |
```

- [ ] **Step 5: Run the unit tests and the format check**

Expected: both pass.

- [ ] **Step 6: Commit**

```bash
git add src/web/assets/calendar.js src/web/assets.zig src/web/views/uploads.zt src/web/assets/app.css src/web/assets/README.md src/web/uploads_ui.zig
git commit -m "feat(calendar): load the calendar's thumbnails two at a time" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 4: Real databases

**Files:**
- Modify: `src/db_tests.zig` (test `"uploads: stats, the list's order, ..."`)
- Modify: `scripts/e2e.sh` (after the `search:` checks)
- Modify: the spec, section 5

**Interfaces:**
- Consumes: the page of Tasks 2 and 3.
- Produces: the measured time in the spec.

- [ ] **Step 1: Add the database check**

In `src/db_tests.zig`, in the test `"uploads: stats, the list's order, lookup by owner, deletion and batches"`, after `try testing.expectEqualStrings("old.png", second[0].name);`:

```zig
    // The calendar asks for a whole month: the largest limit there is.
    try testing.expectEqual(@as(usize, 3), (try db.listUploads(a, 1, .{}, std.math.maxInt(u64), 0)).len);
```

- [ ] **Step 2: Run it on MySQL 8.0 and on MariaDB 10.11**

```bash
for image in mysql:8.0 mariadb:10.11; do
  ZUP_TEST_MYSQL_IMAGE=$image scripts/test-db.sh start && mise exec -- zig build test-db -Dmariadb-include=/usr/include/mysql; echo "$image exit=$?"
done
```

Expected: `exit=0` for both. This pins behaviour that should already hold; if a server refuses the limit, stop and report (the spec's section 3 would have to change).

- [ ] **Step 3: Add the end-to-end checks**

In `scripts/e2e.sh`, after the line `check "search: leaves the others out" ...`:

```sh
# The day the database stored (UTC, and the zone is still the default here).
TODAY=$(sql "SELECT DATE(created_at) FROM uploads WHERE name='$P1'" | tail -1)
CAL=$(page /u/uploads/calendar)
check_contains "calendar: today links to the search of today" "href=\"/u/uploads?from=$TODAY&amp;to=$TODAY\"" "$CAL"
check_contains "calendar: counts today's uploads" ">3 files<" "$CAL"
check_contains "calendar: a picture waits for the script" "data-src=\"/u/uploads/$(sql "SELECT id FROM uploads WHERE name='$P1'" | tail -1)/thumbnail\"" "$CAL"
check "calendar: the script is served" "200" "$(code /assets/calendar.js)"
```

- [ ] **Step 4: Run the end-to-end test**

```bash
scripts/test-db.sh start && mise exec -- zig build --release=safe -Dmariadb-include=/usr/include/mysql && scripts/e2e.sh
```

Expected: exit 0, the four `calendar:` lines pass. If other checks fail, run `scripts/e2e.sh` on `main` to see whether they failed before, and report what you find.

- [ ] **Step 5: Measure a heavy month**

Save as `/tmp/claude-1000/s/327706840523/scratchpad/measure.sh` and run it from the repository root once per image (`sh measure.sh mysql:8.0`, `sh measure.sh mariadb:10.11`), after the release build of Step 4:

```sh
set -eu
ZUP_TEST_MYSQL_IMAGE=$1 scripts/test-db.sh start
. scripts/lib.sh
W=$(mktemp -d); mkdir -p "$W/storage"
PWHASH='$2y$04$t2ineQWtS3RL9.YJ9fJvmOkL3GTuc8zsTNqKjttx9pHTaQzvJ4tt2'
D='(SELECT 0 d UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4 UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9)'
N='(a.d*1000+b.d*100+c.d*10+e.d)'
scripts/test-db.sh sql "INSERT INTO users (id,name,email,apikey,password,admin,enabled,banned,confirmed) VALUES (4,'web','web@example.com','WEBKEY','$PWHASH',0,1,0,1);
INSERT INTO uploads (user_id,hash,name,size,original_name,original_hash,created_at,views)
SELECT 4,'h',CONCAT('m',$N,'.png'),1000,CONCAT('photo-',$N,'.png'),'h',TIMESTAMP('2026-11-01') + INTERVAL ($N*250) SECOND,0 FROM $D a, $D b, $D c, $D e;"
env DB_CONNECTION=mysql DB_HOST=127.0.0.1 DB_PORT=13306 DB_DATABASE=upste DB_USERNAME=zup DB_PASSWORD=zup-test-pw \
    UPLOAD_URL=http://files.localhost:18080 STORAGE_PATH="$W/storage" LISTEN=127.0.0.1:18080 zig-out/bin/zup > "$W/server.log" 2>&1 &
PID=$!
trap 'kill $PID; rm -rf "$W"' EXIT
wait_for_port 18080
H='Host: files.localhost'; U=http://127.0.0.1:18080
TK=$(curl -s -c "$W/jar" -H "$H" $U/login | token_of)
curl -s -b "$W/jar" -c "$W/jar" -o /dev/null -H "$H" --data-urlencode "csrf=$TK" --data-urlencode email=web@example.com --data-urlencode "password=correct horse" $U/login
for i in 1 2 3 4 5; do curl -s -b "$W/jar" -o "$W/page" -w '%{http_code} %{time_total}s\n' -H "$H" "$U/u/uploads/calendar?month=2026-11"; done
grep -o '[0-9]* files' "$W/page" | awk '{n+=$1} END {print n " uploads on the page"}'
```

Expected: five `200` lines and `10000 uploads on the page`. Then `scripts/test-db.sh stop`.

**Gate:** if a typical time is over 1 s on either server, stop and report: the spec (section 6) calls for a query that returns only counts and picture numbers, which is a design change.

- [ ] **Step 6: Record the result in the spec and commit**

Add to section 5 of `docs/superpowers/specs/2026-12-27-zup-upload-calendar-design.md`, after the first bullet, one bullet with the measured values, in this form (with the real numbers):

```
- 1 人の 1 か月に 1 万件があるとき、カレンダーの表示は MySQL 8.0 で N ms、MariaDB 10.11 で N ms だった(ReleaseSafe、ローカルのコンテナ、5 回の中央値)。
```

```bash
git add src/db_tests.zig scripts/e2e.sh docs/superpowers/specs/2026-12-27-zup-upload-calendar-design.md
git commit -m "test(calendar): check the calendar against real databases" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 5: Docs and the browser check

**Files:**
- Modify: `README.md` (the Web UI bullet under `## 機能`)
- Modify: `docs/ops.md` (the paragraph that starts `壊れた画像は` under the thumbnail item)

**Interfaces:**
- Consumes: the finished feature.
- Produces: nothing.

- [ ] **Step 1: Update the docs**

In `README.md`, change `一覧と検索と削除` to `一覧と検索と削除、アップロードのカレンダー表示`.

In `docs/ops.md`, at the end of the sentence `サムネイルの作成は、`THUMBNAIL_WORKERS` の数までが同時で、一覧の 1 ページ(最大 50 枚)を開くと、最初は、その数ずつ作られる。` append:

```
カレンダー(`/u/uploads/calendar`)は、最大 124 枚のサムネイルを、2 枚ずつ読み込む。サムネイルが無効なときは、画像を出さず、件数だけを出す。
```

- [ ] **Step 2: Check in a browser**

Start the release build against the test database as in Task 4's script (keep it running), upload a few JPEG/PNG files from `src/image/testdata` and one text file with `curl -F key=WEBKEY -F file=@... http://127.0.0.1:18080/api/upload`, sign in as `web@example.com` / `correct horse` with the Chrome tools, and open `/u/uploads/calendar`. Check each, and report each result:

1. Desktop width: the table has seven equal columns, today shows the count and thumbnails; a day opens the filtered list with the same count.
2. 400px width: the month title is on its own line, the table fits without sideways scrolling.
3. Console: no Content-Security-Policy violation, no script error.
4. Network: no more than two `/thumbnail` requests are in flight at once.
5. A failing picture: move one uploaded file out of the storage directory (so its thumbnail answers with an error), remove its stored thumbnail, reload; the pictures after it still load. Put the file back.

If the Chrome tools have no connected browser, do not wait for one: take the 1200px and 400px screenshots with headless `chromium` (run it with `--enable-logging=stderr` to see CSP violations and script errors), and use the times of the `/thumbnail` lines in the server log to see that no more than two overlap.

Send a screenshot of 1 and 2 to the user.

- [ ] **Step 3: Run the whole suite once more**

Unit tests and format check, as at the top of this plan. Expected: pass.

- [ ] **Step 4: Commit**

```bash
git add README.md docs/ops.md
git commit -m "docs(calendar): describe the upload calendar" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```
