//! The search of the upload list (Issue #37): what the query string asks for. A value that cannot be read is left
//! out, as `?page=` is.
const std = @import("std");
const Allocator = std.mem.Allocator;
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
    if (try value(arena, query, "q")) |s| if (isSearchTerm(s)) {
        out.filter.term = try names.replaceNonBmp(arena, s);
        out.fields.q = s;
    };
    if (try value(arena, query, "ext")) |raw| {
        // A public name has one extension (names.sanitizeExt): of `.png` or `tar.gz` it is what follows the last dot.
        const s = if (std.mem.lastIndexOfScalar(u8, raw, '.')) |at| raw[at + 1 ..] else raw;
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
    const s = trimBlanks(raw);
    return if (s.len == 0) null else s;
}

/// ASCII blanks, and the ideographic space (U+3000) an input method leaves.
fn trimBlanks(text: []const u8) []const u8 {
    const wide = "\u{3000}";
    var s = text;
    while (true) {
        s = std.mem.trim(u8, s, " \t\r\n");
        if (std.mem.startsWith(u8, s, wide)) {
            s = s[wide.len..];
        } else if (std.mem.endsWith(u8, s, wide)) {
            s = s[0 .. s.len - wide.len];
        } else return s;
    }
}

/// Valid UTF-8 of at most as many UTF-16 units as the column has characters: the box's `maxlength` counts units, so
/// the browser stops typing where the search stops reading.
fn isSearchTerm(s: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(s)) return false;
    const units = std.unicode.calcUtf16LeLen(s) catch return false;
    return units <= names.max_original_name_chars;
}

fn isExtension(s: []const u8) bool {
    if (s.len == 0 or s.len >= names.max_name_len) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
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
    try testing.expectEqual(@as(?u64, 0), (try parse(a, "min=0", null)).filter.min_size);
    try testing.expectEqual(@as(?u64, 1), (try parse(a, "min=0.000001", null)).filter.min_size);
    try testing.expectEqual(@as(?i64, 1709164800), (try parse(a, "from=2024-02-29", null)).filter.from);
}

test "of an extension with a dot, what follows the last one is searched: a public name has one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try parse(a, "ext=+tar.gz+", null);
    try testing.expectEqualStrings("gz", p.filter.ext.?);
    try testing.expectEqualStrings("gz", p.fields.ext);
    try testing.expectEqualStrings("&ext=gz", p.query);
    try testing.expectEqualStrings("png", (try parse(a, "ext=..png", null)).filter.ext.?);
    try testing.expect(!(try parse(a, "ext=tar.", null)).active());
}

test "the ideographic space around a value is a blank too" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try parse(a, "q=%E3%80%80+a%E3%80%80b+%E3%80%80&min=1%E3%80%80", null);
    try testing.expectEqualStrings("a\u{3000}b", p.filter.term.?);
    try testing.expectEqual(@as(?u64, 1_000_000), p.filter.min_size);
    try testing.expect(!(try parse(a, "q=%E3%80%80", null)).active());
}

test "the length of the words is counted as the box counts it, in UTF-16 units" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const emoji = "%F0%9F%98%80"; // one code point, two units
    var query: std.ArrayList(u8) = .empty;
    try query.appendSlice(a, "q=");
    for (0..127) |_| try query.appendSlice(a, emoji);
    try query.append(a, 'a'); // 255 units
    try testing.expect((try parse(a, query.items, null)).active());
    try query.append(a, 'a'); // 256 units, 129 code points
    try testing.expect(!(try parse(a, query.items, null)).active());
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
