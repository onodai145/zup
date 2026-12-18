//! UTC timestamp formatting for DB columns (`Y-m-d H:i:s`).
const std = @import("std");

pub fn formatUtc(buf: *[19]u8, epoch_seconds: u64) []const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = epoch_seconds };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch unreachable; // 19 bytes is always enough for years 0000-9999
}

test "formatUtc" {
    var b: [19]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01 00:00:00", formatUtc(&b, 0));
    try std.testing.expectEqualStrings("2000-02-29 23:59:59", formatUtc(&b, 951868799));
    try std.testing.expectEqualStrings("2026-12-18 01:02:03", formatUtc(&b, 1797555723));
}
