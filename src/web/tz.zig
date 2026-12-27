//! Time zones for the dates shown in the UI (2b spec, section 8). Reads the TZif files of the
//! system's tzdata; only the offset and the abbreviation at an instant are needed.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const clock = @import("../clock.zig");

pub const zoneinfo_dir = "/usr/share/zoneinfo";
pub const max_name_len = 64;
/// Length of the buffer `format` writes into.
pub const stamp_len = 32;
const max_file_len = 64 * 1024;
const max_tab_len = 256 * 1024;

/// A name that may be opened below the zoneinfo directory: no dot, so no `..`, and relative.
pub fn isSafeName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_len or name[0] == '/') return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '+' and ch != '-' and ch != '/') return false;
    }
    return true;
}

/// The names offered on the preferences page: those of `zone.tab`, and `UTC`, sorted.
/// (`zone1970.tab` merges names that PHP offered separately.)
pub const Zones = struct {
    arena: std.heap.ArenaAllocator,
    names: []const []const u8,

    /// A missing or unreadable `zone.tab` leaves just `UTC`.
    pub fn load(gpa: Allocator, io: Io, dir: ?Io.Dir) Allocator.Error!Zones {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_state.deinit();
        const a = arena_state.allocator();
        var list: std.ArrayList([]const u8) = .empty;
        try list.append(a, "UTC");
        if (dir) |d| {
            if (d.readFileAlloc(io, "zone.tab", a, .limited(max_tab_len))) |text| {
                var lines = std.mem.splitScalar(u8, text, '\n');
                while (lines.next()) |line| {
                    if (line.len == 0 or line[0] == '#') continue;
                    var columns = std.mem.splitScalar(u8, line, '\t');
                    _ = columns.next(); // country
                    _ = columns.next(); // coordinates
                    const name = columns.next() orelse continue;
                    if (isSafeName(name)) try list.append(a, name);
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }
        std.mem.sort([]const u8, list.items, {}, before);
        return .{ .arena = arena_state, .names = list.items };
    }

    fn before(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    pub fn deinit(self: *Zones) void {
        self.arena.deinit();
    }

    pub fn has(self: *const Zones, name: []const u8) bool {
        for (self.names) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }
};

/// The zone of this name. Null for `UTC`, an unsafe name, no tzdata, or a file that is missing
/// or not TZif: the date is then shown in UTC.
pub fn open(gpa: Allocator, io: Io, dir: ?Io.Dir, name: []const u8) Allocator.Error!?std.Tz {
    const d = dir orelse return null;
    if (std.mem.eql(u8, name, "UTC") or !isSafeName(name)) return null;
    const data = d.readFileAlloc(io, name, gpa, .limited(max_file_len)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(data);
    var reader: Io.Reader = .fixed(data);
    return std.Tz.parse(gpa, &reader) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// The local time type in force at `t`, or null when the file does not tell: after its last
/// listed change, when the closing rule has daylight saving (that rule is not evaluated here).
fn timetypeAt(zone: std.Tz, t: i64) ?std.tz.Timetype {
    const list = zone.transitions;
    const saving = if (zone.footer) |f| std.mem.indexOfScalar(u8, f, ',') != null else false;
    if (list.len == 0) return if (saving) null else zone.timetypes[0];
    if (t < list[0].ts) return zone.timetypes[0]; // RFC 8536 section 3.2
    var lo: usize = 0;
    var hi: usize = list.len;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (list[mid].ts <= t) lo = mid else hi = mid;
    }
    if (lo == list.len - 1 and t > list[lo].ts and saving) return null;
    return list[lo].timetype.*;
}

/// `YYYY-MM-DD HH:MM:SS ABBR` at the instant `t` (epoch seconds) in `zone`; in UTC, and saying
/// so, when there is no zone or it does not tell.
pub fn format(buf: *[stamp_len]u8, zone: ?std.Tz, t: i64) []const u8 {
    var offset: i64 = 0;
    var found: std.tz.Timetype = undefined;
    var abbreviation: []const u8 = "UTC";
    if (zone) |z| if (timetypeAt(z, t)) |tt| {
        found = tt;
        offset = found.offset;
        abbreviation = found.name();
    };
    var civil: [19]u8 = undefined;
    const local = clock.formatUtc(&civil, @intCast(@max(t + offset, 0)));
    return std.fmt.bufPrint(buf, "{s} {s}", .{ local, abbreviation }) catch unreachable; // 19 + 1 + 6
}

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

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;

const Tr = struct { at: i64, idx: u8 };
const Ty = struct { off: i32, dst: u8 = 0, name: []const u8 };

fn putInt(a: Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) !void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .big);
    try out.appendSlice(a, &b);
}

fn putHeader(a: Allocator, out: *std.ArrayList(u8), timecnt: usize, typecnt: usize, charcnt: usize) !void {
    try out.appendSlice(a, "TZif2");
    try out.appendNTimes(a, 0, 15);
    for ([_]usize{ 0, 0, 0, timecnt, typecnt, charcnt }) |n| try putInt(a, out, u32, @intCast(n));
}

/// A version 2 TZif file: an empty version 1 block, then the data and the closing rule.
fn tzif(a: Allocator, transitions: []const Tr, types: []const Ty, footer: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var chars: std.ArrayList(u8) = .empty;
    const desig = try a.alloc(u8, types.len);
    for (types, desig) |t, *d| {
        d.* = @intCast(chars.items.len);
        try chars.appendSlice(a, t.name);
        try chars.append(a, 0);
    }
    try putHeader(a, &out, 0, 0, 0);
    try putHeader(a, &out, transitions.len, types.len, chars.items.len);
    for (transitions) |t| try putInt(a, &out, i64, t.at);
    for (transitions) |t| try out.append(a, t.idx);
    for (types, desig) |t, d| {
        try putInt(a, &out, i32, t.off);
        try out.append(a, t.dst);
        try out.append(a, d);
    }
    try out.appendSlice(a, chars.items);
    try out.append(a, '\n');
    try out.appendSlice(a, footer);
    try out.append(a, '\n');
    return out.items;
}

fn parsed(data: []const u8) !std.Tz {
    var reader: Io.Reader = .fixed(data);
    return std.Tz.parse(testing.allocator, &reader);
}

test "isSafeName: zone names pass, anything that could leave the directory does not" {
    for ([_][]const u8{ "UTC", "Asia/Tokyo", "America/Argentina/Buenos_Aires", "Etc/GMT+9", "America/Port-au-Prince" }) |n| try testing.expect(isSafeName(n));
    for ([_][]const u8{ "", "/etc/passwd", "../passwd", "Asia/../../etc", "zone.tab", "Asia Tokyo", "a\x00b" }) |n| try testing.expect(!isSafeName(n));
    const long: [max_name_len + 1]u8 = @splat('A');
    try testing.expect(!isSafeName(&long));
}

test "format follows the transitions, and says UTC past the end of a daylight saving rule" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const spring: i64 = 1772953200; // 2026-03-08 07:00:00 UTC
    const fall: i64 = 1793512800; // 2026-11-01 06:00:00 UTC
    const types = [_]Ty{ .{ .off = -18000, .name = "EST" }, .{ .off = -14400, .dst = 1, .name = "EDT" } };
    const transitions = [_]Tr{ .{ .at = spring, .idx = 1 }, .{ .at = fall, .idx = 0 } };
    var with_rule = try parsed(try tzif(a, &transitions, &types, "EST5EDT,M3.2.0,M11.1.0"));
    defer with_rule.deinit();
    var buf: [stamp_len]u8 = undefined;
    try testing.expectEqualStrings("2023-11-14 17:13:20 EST", format(&buf, with_rule, 1_700_000_000)); // before the first
    try testing.expectEqualStrings("2026-03-08 01:59:59 EST", format(&buf, with_rule, spring - 1));
    try testing.expectEqualStrings("2026-03-08 03:00:00 EDT", format(&buf, with_rule, spring));
    try testing.expectEqualStrings("2026-11-01 01:59:59 EDT", format(&buf, with_rule, fall - 1));
    try testing.expectEqualStrings("2026-11-01 01:00:00 EST", format(&buf, with_rule, fall));
    try testing.expectEqualStrings("2026-11-01 06:00:01 UTC", format(&buf, with_rule, fall + 1));

    var no_dst = try parsed(try tzif(a, &transitions, &types, "EST5"));
    defer no_dst.deinit();
    try testing.expectEqualStrings("2026-11-01 01:00:01 EST", format(&buf, no_dst, fall + 1));
}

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

test "format: a zone without transitions, and no zone at all" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var fixed = try parsed(try tzif(arena_state.allocator(), &.{}, &.{.{ .off = 32400, .name = "JST" }}, "JST-9"));
    defer fixed.deinit();
    var buf: [stamp_len]u8 = undefined;
    try testing.expectEqualStrings("2026-12-20 21:00:00 JST", format(&buf, fixed, 1797768000));
    try testing.expectEqualStrings("2026-12-20 12:00:00 UTC", format(&buf, null, 1797768000));
}

test "open reads the system's zones and refuses everything else" {
    var dir = try Io.Dir.openDirAbsolute(testing.io, zoneinfo_dir, .{});
    defer dir.close(testing.io);
    var buf: [stamp_len]u8 = undefined;
    var tokyo = (try open(testing.allocator, testing.io, dir, "Asia/Tokyo")).?;
    defer tokyo.deinit();
    try testing.expectEqualStrings("2026-12-20 21:00:00 JST", format(&buf, tokyo, 1797768000));
    var new_york = (try open(testing.allocator, testing.io, dir, "America/New_York")).?;
    defer new_york.deinit();
    try testing.expectEqualStrings("2026-07-01 08:00:00 EDT", format(&buf, new_york, 1782907200));
    for ([_][]const u8{ "UTC", "No/Such_Zone", "/etc/passwd", "../zoneinfo/Asia/Tokyo", "" }) |n| {
        try testing.expect((try open(testing.allocator, testing.io, dir, n)) == null);
    }
    try testing.expect((try open(testing.allocator, testing.io, null, "Asia/Tokyo")) == null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "NotTzif", .data = "hello" });
    try testing.expect((try open(testing.allocator, testing.io, tmp.dir, "NotTzif")) == null);
}

test "Zones: the names of zone.tab plus UTC, sorted; only UTC without the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zone.tab", .data = "# comment\nNL\t+5222+00454\tEurope/Amsterdam\nJP\t+353916+1394441\tAsia/Tokyo\ncc\tx\t../evil\n\n" });
    var zones = try Zones.load(testing.allocator, testing.io, tmp.dir);
    defer zones.deinit();
    try testing.expectEqual(@as(usize, 3), zones.names.len);
    try testing.expectEqualStrings("Asia/Tokyo", zones.names[0]);
    try testing.expectEqualStrings("Europe/Amsterdam", zones.names[1]);
    try testing.expectEqualStrings("UTC", zones.names[2]);
    try testing.expect(zones.has("Asia/Tokyo") and zones.has("UTC"));
    try testing.expect(!zones.has("asia/tokyo") and !zones.has("../evil"));

    var none = try Zones.load(testing.allocator, testing.io, null);
    defer none.deinit();
    try testing.expectEqual(@as(usize, 1), none.names.len);
}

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
