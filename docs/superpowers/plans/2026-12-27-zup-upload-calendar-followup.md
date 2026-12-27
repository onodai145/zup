# Upload Calendar Follow-up Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Fix the minor points left after the branch review of the upload calendar.

**Spec:** `docs/superpowers/specs/2026-12-27-zup-upload-calendar-design.md`, section 9.

## Global Constraints

Those of `2026-12-27-zup-upload-calendar.md` (same branch, same commands, same commit form). No inline style or script; at most 2 thumbnails in flight.

## Review Focus

- A user whose "today" differs from UTC's: their day is the one marked. (Task 1 test.)
- A day without uploads that is today: still marked. (Task 1 test.)
- Several thumbnails that never answer: never more than 2 requests open. (Task 2 check.)

### Task 1: Today's mark and the links' names

**Files:** `src/web/calendar.zig`, `src/web/uploads_pages.zig`, `src/web/uploads_ui.zig`, `src/web/views/uploads.zt`, `src/web/assets/app.css`

**Interfaces:** Produces `calendar.dayAt(zone: ?std.Tz, now: i64) i64` (days since 1970-01-01 on the zone's clocks); `Cell.today: bool`, `Cell.aria_label`, `MonthLink.aria_label`.

- [ ] Tests first: in `calendar.zig`, `dayAt` at 2026-12-31 20:00 UTC is 31 December without a zone and 1 January in Tokyo. In `uploads_ui.zig`, a new test (now is `t0`, 2027-01-15): January contains `<td class="today" aria-current="date"><span class="day">15</span>` once; `month=2026-12` has no `aria-current`; at 2026-12-31 20:00 UTC a UTC user has the 31st marked and a Tokyo user 1 January. Extend the day test with `aria-label="January 10, 2027: 6 files"`, and the month-link assertions with the labels of section 9.2. Run: they fail.
- [ ] `calendar.zig`: add `dayAt`.

```zig
/// The day the clocks of `zone` show at the instant `now`, as days since 1970-01-01.
pub fn dayAt(zone: ?std.Tz, now: i64) i64 {
    return @divFloor(tz.localSeconds(zone, now), std.time.s_per_day);
}
```

- [ ] `uploads_pages.zig`: add `today: bool = false` and `aria_label: []const u8 = ""` to `Cell`, `aria_label: []const u8` to `MonthLink`.
- [ ] `uploads_ui.zig`: in the cell loop set `cell.today = tz.epochDay(month.year, month.month, cell.day) == today` (before the `count == 0` skip), and `cell.aria_label = "{month name} {day}, {year}: {label}"`. In `monthLink`, build `"Previous year ({year})"`, `"Previous month ({short} {year})"`, `"Next month ({short} {year})"`, `"Next year ({year})"`.
- [ ] `uploads.zt`: `aria-label={link...}` on both kinds of link; the `<td>` written twice, `if (cell.today) { <td class="today" aria-current="date"> ... } else { <td> ... }`.
- [ ] `app.css`: `.calendar td.today { box-shadow: inset 0 0 0 2px var(--pico-primary, #1976d2); }` and `.calendar td.today .day > span:first-child, .calendar td.today > .day { font-weight: 700; color: var(--pico-primary, #1976d2); }`
- [ ] Unit tests and `zig fmt --check`; commit `feat(calendar): mark today and name the calendar's links`.

### Task 2: A thumbnail that never answers

**Files:** `src/web/assets/calendar.js`, `docs/ops.md`

- [ ] Check first (scratchpad, not committed): a small Python server serves a page with `.calendar img[data-src]` (two paths that never answer, then four pictures) and the real `calendar.js`; it logs when a client closes a hanging request and the number open at once. Headless Chromium, wait 70 s. Now: the four pictures do not load (fails).
- [ ] `calendar.js`: in `next()`:

```js
    var timer;
    function done() {
      clearTimeout(timer);
      img.removeEventListener('load', done);
      img.removeEventListener('error', done);
      next();
    }
    img.addEventListener('load', done);
    img.addEventListener('error', done);
    // No answer in a minute: the request is given up, so that there are never more than two, and the next goes.
    timer = setTimeout(function () {
      img.removeAttribute('src');
      done();
    }, 60000);
    img.src = img.getAttribute('data-src');
```

- [ ] Run the check again. Expected: the four load, the server saw both hanging requests closed by the browser, never more than 2 open. **If the requests are not closed, revert the change and report** (spec 9.3).
- [ ] `docs/ops.md`: after `2 枚ずつ読み込む。` add `60 秒で応答がない画像は、打ち切って次に進む。`
- [ ] Unit tests; commit `fix(calendar): give up a thumbnail that never answers`.

### Task 3: Grouping, e2e and the measurement script

**Files:** `src/web/calendar.zig`, `scripts/e2e.sh`, `scripts/lib.sh`, `scripts/measure-calendar.sh` (new), the spec

- [ ] `group`: `break;` after the day that matched (no behaviour change; the existing `group` and count tests stay green).
- [ ] `e2e.sh`: read today's count from the database, ask for that month, and expect `1 file` / `N files`.

```sh
TODAY=$(sql "SELECT DATE(created_at) FROM uploads WHERE name='$P1'" | tail -1)
N=$(sql "SELECT COUNT(*) FROM uploads WHERE user_id = 4 AND DATE(created_at) = '$TODAY'" | tail -1)
[ "$N" = 1 ] && FILES="1 file" || FILES="$N files"
CAL=$(page "/u/uploads/calendar?month=${TODAY%-*}")
```

- [ ] Move `token_of` from `e2e.sh` to `lib.sh`. Add `scripts/measure-calendar.sh [image]`: the script of the first plan's Task 4 Step 5, run from any directory, with a header saying that it needs a release build and recreates the test container. Name it in the spec's section 5.
- [ ] Run unit tests, fmt, `scripts/e2e.sh`, and the measurement on one image; commit `test(calendar): make the e2e count safe at midnight and keep the measurement`.

### Then

The browser check again (today marked, at most 2 in flight, no console problems), and one more whole-branch review on Opus.
