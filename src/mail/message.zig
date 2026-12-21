//! The text of a mail as it goes over SMTP (spec 2d, section 4.1). Built so that no value can add a
//! header or break the body: addresses and header values are checked, the body is base64.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidAddress, InvalidHeaderValue, OutOfMemory };

pub const max_address_len = 255;
const max_subject_len = 200;
const max_display_name_len = 100;

/// Narrower than RFC 5322 on purpose: ASCII only, exactly one `@`, a local part of 1..64 atext
/// characters with single dots inside, a domain of at least two dot-separated labels (letters, digits
/// and hyphens, no hyphen at either end). No quoted strings, comments or domain literals.
pub fn validAddress(s: []const u8) bool {
    if (s.len == 0 or s.len > max_address_len) return false;
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return false;
    if (std.mem.indexOfScalarPos(u8, s, at + 1, '@') != null) return false;
    return validLocal(s[0..at]) and validDomain(s[at + 1 ..]);
}

fn validLocal(l: []const u8) bool {
    if (l.len == 0 or l.len > 64) return false;
    if (l[0] == '.' or l[l.len - 1] == '.') return false;
    var prev_dot = false;
    for (l) |ch| {
        if (ch == '.') {
            if (prev_dot) return false;
            prev_dot = true;
            continue;
        }
        prev_dot = false;
        if (!isAtext(ch)) return false;
    }
    return true;
}

fn isAtext(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "!#$%&'*+-/=?^_`{|}~", ch) != null;
}

fn validDomain(d: []const u8) bool {
    var labels: usize = 0;
    var it = std.mem.splitScalar(u8, d, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
        labels += 1;
    }
    return labels >= 2;
}

/// The part after the `@` of an address that `validAddress` accepted.
pub fn domainOf(addr: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, addr, '@') orelse return "";
    return addr[at + 1 ..];
}

/// Printable ASCII only: no CR, LF, NUL or other control character, nothing above 0x7e.
fn printable(v: []const u8) bool {
    for (v) |ch| if (ch < 0x20 or ch > 0x7e) return false;
    return true;
}

pub const Draft = struct {
    /// `MAIL_FROM`.
    from: []const u8,
    /// `SITE_NAME`: shown as the sender's name when it is safe to put in a header.
    from_name: []const u8,
    to: []const u8,
    /// A fixed ASCII subject (spec section 10).
    subject: []const u8,
    /// UTF-8 text, any line endings.
    body: []const u8,
    /// Unix seconds, for `Date`.
    now: i64,
    /// For `Message-ID`.
    random: [16]u8,
};

const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// RFC 5322 date in UTC, always 31 bytes.
fn formatDate(buf: *[31]u8, secs: i64) []const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(secs, 0)) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} +0000", .{
        weekdays[(day.day + 4) % 7],
        md.day_index + 1,
        months[md.month.numeric() - 1],
        yd.year,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// Every line break becomes CRLF (a lone CR or LF too).
fn crlf(arena: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '\r' => {
                try out.appendSlice(arena, "\r\n");
                if (i + 1 < s.len and s[i + 1] == '\n') i += 1;
            },
            '\n' => try out.appendSlice(arena, "\r\n"),
            else => |ch| try out.append(arena, ch),
        }
    }
    return out.items;
}

/// Base64 in lines of at most 76 characters, each ended by CRLF.
fn base64Lines(arena: Allocator, out: *std.ArrayList(u8), data: []const u8) Allocator.Error!void {
    const enc = std.base64.standard.Encoder;
    const encoded = try arena.alloc(u8, enc.calcSize(data.len));
    _ = enc.encode(encoded, data);
    var rest: []const u8 = encoded;
    while (rest.len > 0) {
        const n = @min(rest.len, 76);
        try out.appendSlice(arena, rest[0..n]);
        try out.appendSlice(arena, "\r\n");
        rest = rest[n..];
    }
}

/// The whole message, headers and body, with CRLF line ends. Allocated from `arena`.
pub fn build(arena: Allocator, d: Draft) Error![]u8 {
    if (!validAddress(d.from)) return error.InvalidAddress;
    if (!validAddress(d.to)) return error.InvalidAddress;
    if (d.subject.len == 0 or d.subject.len > max_subject_len or !printable(d.subject)) return error.InvalidHeaderValue;

    // A display name only when it cannot end the quoted string or carry anything but plain characters.
    const named = d.from_name.len > 0 and d.from_name.len <= max_display_name_len and printable(d.from_name) and
        std.mem.indexOfAny(u8, d.from_name, "\"\\") == null;

    var date_buf: [31]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    if (named) {
        try out.print(arena, "From: \"{s}\" <{s}>\r\n", .{ d.from_name, d.from });
    } else {
        try out.print(arena, "From: {s}\r\n", .{d.from});
    }
    try out.print(arena, "To: {s}\r\n", .{d.to});
    try out.print(arena, "Subject: {s}\r\n", .{d.subject});
    try out.print(arena, "Date: {s}\r\n", .{formatDate(&date_buf, d.now)});
    try out.print(arena, "Message-ID: <{x}@{s}>\r\n", .{ d.random, domainOf(d.from) });
    try out.appendSlice(arena, "MIME-Version: 1.0\r\n");
    try out.appendSlice(arena, "Content-Type: text/plain; charset=utf-8\r\n");
    try out.appendSlice(arena, "Content-Transfer-Encoding: base64\r\n");
    try out.appendSlice(arena, "\r\n");
    try base64Lines(arena, &out, try crlf(arena, d.body));
    return out.items;
}

fn testDraft(over: struct { to: []const u8 = "you@example.com", subject: []const u8 = "Account Confirmation", name: []const u8 = "uPste", body: []const u8 = "Hi,\nbye\n" }) Draft {
    return .{
        .from = "noreply@example.com",
        .from_name = over.name,
        .to = over.to,
        .subject = over.subject,
        .body = over.body,
        .now = 1_800_000_000,
        .random = @splat(0xab),
    };
}

test "validAddress: accepted and refused forms" {
    const good = [_][]const u8{ "a@b.co", "me@example.com", "first.last@sub.example.org", "a+tag@example.com", "o'neil@example.com", "x_y-z@a-b.example.com", "1@2.io" };
    for (good) |a| try std.testing.expect(validAddress(a));
    const bad = [_][]const u8{
        "",         "a",                     "@b.co",    "a@",         "a@b",       "a@@b.co", "a@b@c.co", "a b@c.co", "a@b .co", "\"a\"@b.co", "a<b>@c.co",     "a,b@c.co",
        "a;b@c.co", "a\\b@c.co",             ".a@b.co",  "a.@b.co",    "a..b@c.co", "a@b..co", "a@.co",    "a@b.co.",  "a@-b.co", "a@b-.co",    "a@[127.0.0.1]", "a(b)@c.co",
        "a:b@c.co", "a@b.co\r\nBcc: x@y.co", "a@b.co\n", "a\x00@b.co",
        "é@b.co",
        "a@é.co",
    };
    for (bad) |a| try std.testing.expect(!validAddress(a));
}

/// `n` copies of `ch`, for the limits the tests probe.
fn repeat(arena: Allocator, ch: u8, n: usize) ![]u8 {
    const s = try arena.alloc(u8, n);
    @memset(s, ch);
    return s;
}

test "validAddress: length limits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const local64 = try repeat(a, 'a', 64);
    const local65 = try repeat(a, 'a', 65);
    try std.testing.expect(validAddress(try std.mem.concat(a, u8, &.{ local64, "@example.com" })));
    try std.testing.expect(!validAddress(try std.mem.concat(a, u8, &.{ local65, "@example.com" })));
    const label63 = try repeat(a, 'b', 63);
    const label64 = try repeat(a, 'b', 64);
    try std.testing.expect(validAddress(try std.mem.concat(a, u8, &.{ "a@", label63, ".com" })));
    try std.testing.expect(!validAddress(try std.mem.concat(a, u8, &.{ "a@", label64, ".com" })));
    // 255 bytes in all is the top: 64 + 1 + (63 + 1) * 3 + 2 = 259 is over, 64 + 1 + 63 + 1 + 63 + 1 + 62 = 255 is not.
    const l62 = try repeat(a, 'c', 62);
    const l63 = try repeat(a, 'c', 63);
    const at255 = try std.mem.concat(a, u8, &.{ local64, "@", l63, ".", l63, ".", l62 });
    try std.testing.expectEqual(@as(usize, 255), at255.len);
    try std.testing.expect(validAddress(at255));
    try std.testing.expect(!validAddress(try std.mem.concat(a, u8, &.{ at255, "c" })));
}

test "build: headers in order, From with the site name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = try build(arena_state.allocator(), testDraft(.{}));
    const head = text[0..std.mem.indexOf(u8, text, "\r\n\r\n").?];
    var it = std.mem.splitSequence(u8, head, "\r\n");
    try std.testing.expectEqualStrings("From: \"uPste\" <noreply@example.com>", it.next().?);
    try std.testing.expectEqualStrings("To: you@example.com", it.next().?);
    try std.testing.expectEqualStrings("Subject: Account Confirmation", it.next().?);
    try std.testing.expectEqualStrings("Date: Fri, 15 Jan 2027 08:00:00 +0000", it.next().?);
    try std.testing.expectEqualStrings("Message-ID: <abababababababababababababababab@example.com>", it.next().?);
    try std.testing.expectEqualStrings("MIME-Version: 1.0", it.next().?);
    try std.testing.expectEqualStrings("Content-Type: text/plain; charset=utf-8", it.next().?);
    try std.testing.expectEqualStrings("Content-Transfer-Encoding: base64", it.next().?);
    try std.testing.expect(it.next() == null);
}

test "build: a site name that is not safe is left out of From" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const long_name = try repeat(a, 'x', 101);
    for ([_][]const u8{ "My \"Site\"", "back\\slash", "caf\xc3\xa9", "two\r\nlines", "", long_name }) |name| {
        const text = try build(a, testDraft(.{ .name = name }));
        try std.testing.expect(std.mem.startsWith(u8, text, "From: noreply@example.com\r\n"));
    }
}

test "build: a line break or NUL in an address or the subject is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectError(error.InvalidAddress, build(a, testDraft(.{ .to = "you@example.com\r\nBcc: evil@example.com" })));
    try std.testing.expectError(error.InvalidAddress, build(a, testDraft(.{ .to = "you@example.com\n" })));
    try std.testing.expectError(error.InvalidAddress, build(a, testDraft(.{ .to = "you\x00@example.com" })));
    try std.testing.expectError(error.InvalidHeaderValue, build(a, testDraft(.{ .subject = "Hi\r\nBcc: evil@example.com" })));
    try std.testing.expectError(error.InvalidHeaderValue, build(a, testDraft(.{ .subject = "Hi\x00" })));
    try std.testing.expectError(error.InvalidHeaderValue, build(a, testDraft(.{ .subject = "" })));
    try std.testing.expectError(error.InvalidHeaderValue, build(a, testDraft(.{ .subject = "caf\xc3\xa9" })));
    var bad_from = testDraft(.{});
    bad_from.from = "noreply@example.com\r\nX: y";
    try std.testing.expectError(error.InvalidAddress, build(a, bad_from));
}

/// The decoded body of a built message.
fn decodeBody(arena: Allocator, text: []const u8) ![]u8 {
    const sep = std.mem.indexOf(u8, text, "\r\n\r\n").?;
    const b64 = try std.mem.replaceOwned(u8, arena, text[sep + 4 ..], "\r\n", "");
    const dec = std.base64.standard.Decoder;
    const out = try arena.alloc(u8, try dec.calcSizeForSlice(b64));
    try dec.decode(out, b64);
    return out;
}

test "build: the body survives, lines are at most 76 wide, none starts with a dot" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const xs = try repeat(a, 'x', 200);
    const body = try std.mem.concat(a, u8, &.{ "Hi \xe5\x90\x8d\xe5\x89\x8d,\n.dot first\n\n", xs, "\n" });
    const text = try build(a, testDraft(.{ .body = body }));
    const want = try std.mem.concat(a, u8, &.{ "Hi \xe5\x90\x8d\xe5\x89\x8d,\r\n.dot first\r\n\r\n", xs, "\r\n" });
    try std.testing.expectEqualStrings(want, try decodeBody(a, text));
    const sep = std.mem.indexOf(u8, text, "\r\n\r\n").?;
    var lines = std.mem.splitSequence(u8, text[sep + 4 ..], "\r\n");
    var count: usize = 0;
    while (lines.next()) |l| {
        if (l.len == 0) continue; // the one after the last CRLF
        try std.testing.expect(l.len <= 76);
        try std.testing.expect(l[0] != '.');
        count += 1;
    }
    try std.testing.expect(count > 1);
    // every line ends in CRLF, there is no bare LF anywhere
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '\n')) |nl| : (i = nl + 1) try std.testing.expect(nl > 0 and text[nl - 1] == '\r');
}

test "build: lone CR and LF in the body become CRLF" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = try build(a, testDraft(.{ .body = "a\rb\nc\r\nd" }));
    try std.testing.expectEqualStrings("a\r\nb\r\nc\r\nd", try decodeBody(a, text));
}

test "build: Date for known instants" {
    var buf: [31]u8 = undefined;
    try std.testing.expectEqualStrings("Thu, 01 Jan 1970 00:00:00 +0000", formatDate(&buf, 0));
    try std.testing.expectEqualStrings("Tue, 29 Feb 2028 23:59:59 +0000", formatDate(&buf, 1_835_481_599));
    try std.testing.expectEqualStrings("Fri, 15 Jan 2027 08:00:00 +0000", formatDate(&buf, 1_800_000_000));
}
