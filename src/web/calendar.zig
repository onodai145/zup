//! The month calendar of the uploads (Issue #38): which month the query string asks for, where its days start, and
//! which uploads fall on which day. Knows nothing of HTTP or of the database.
const std = @import("std");
const model = @import("../model.zig");
const tz = @import("tz.zig");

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

/// The day the clocks of `zone` show at the instant `now`, as days since 1970-01-01.
pub fn dayAt(zone: ?std.Tz, now: i64) i64 {
    return @divFloor(tz.localSeconds(zone, now), std.time.s_per_day);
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
            break; // The days do not overlap.
        }
    }
    return days;
}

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

test "dayAt: the day of the zone's clocks" {
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, tz.zoneinfo_dir, .{});
    defer dir.close(testing.io);
    var tokyo = (try tz.open(testing.allocator, testing.io, dir, "Asia/Tokyo")).?;
    defer tokyo.deinit();
    const evening = tz.epochDay(2026, 12, 31) * std.time.s_per_day + 20 * 3600;
    try testing.expectEqual(tz.epochDay(2026, 12, 31), dayAt(null, evening));
    try testing.expectEqual(tz.epochDay(2027, 1, 1), dayAt(tokyo, evening));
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
