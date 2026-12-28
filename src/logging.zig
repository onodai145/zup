//! The log (spec 2026-12-27-zup-access-log, section 2): one record per line on stderr, as logfmt
//! or JSON. zup's and dusty's `std.log` lines and the `access` and `audit` records all go through here.
const std = @import("std");
const Io = std.Io;
const clock = @import("clock.zig");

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
