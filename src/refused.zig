//! The refusals no other line records (spec 2026-12-27-zup-refused-log): connections and requests turned
//! away before they reached the handlers. Each reason has its own budget of lines per window.
const std = @import("std");
const Io = std.Io;
const logging = @import("logging.zig");
const proxy = @import("proxy.zig");

pub const Reason = enum {
    invalid,
    incomplete,
    header_timeout,
    no_data_timeout,
    max_connections,
    max_connections_per_ip,
    evicted,
};

pub const per_window: u32 = 10;
pub const window_ms: i64 = 60 * 1000;

/// One line: a refusal (`peer`), or the count of those a window left out (`suppressed`).
pub const Record = struct {
    reason: Reason,
    /// The TCP peer: behind a reverse proxy, the proxy.
    peer: ?Io.net.IpAddress = null,
    /// The status dusty answered with.
    status: ?u16 = null,
    suppressed: ?u64 = null,
};

/// Lines waiting to be written. It holds the most one second can yield: for each reason the end of a window and
/// the start of the next, each with its budget and a count.
pub const Batch = struct {
    pub const capacity = std.enums.values(Reason).len * (per_window + 1) * 2;

    items: [capacity]Record = undefined,
    len: usize = 0,

    pub fn slice(b: *const Batch) []const Record {
        return b.items[0..b.len];
    }

    fn append(b: *Batch, r: Record) void {
        if (b.len == capacity) return;
        b.items[b.len] = r;
        b.len += 1;
    }
};

/// Where the lines go: the log, or a test that reads them.
pub const Sink = struct {
    context: ?*anyopaque = null,
    recordFn: *const fn (context: ?*anyopaque, r: Record) void = toLog,
};

/// Counting and writing are apart: `note` and `flush` only count, so they may be called with a lock held;
/// `write` is called without it.
pub const Log = struct {
    sink: Sink = .{},
    mutex: Io.Mutex = .init,
    windows: std.EnumArray(Reason, Window) = .initFill(.{}),

    /// Open while `lines` is not 0.
    const Window = struct { start_ms: i64 = 0, lines: u32 = 0, suppressed: u64 = 0 };

    pub fn note(self: *Log, io: Io, now_ms: i64, r: Record, out: *Batch) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const w = self.windows.getPtr(r.reason);
        if (w.lines != 0 and now_ms - w.start_ms >= window_ms) close(w, r.reason, out);
        if (w.lines == 0) w.start_ms = now_ms;
        if (w.lines < per_window) {
            w.lines += 1;
            out.append(r);
        } else w.suppressed += 1;
    }

    /// Ends the windows that are over.
    pub fn flush(self: *Log, io: Io, now_ms: i64, out: *Batch) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (std.enums.values(Reason)) |reason| {
            const w = self.windows.getPtr(reason);
            if (w.lines != 0 and now_ms - w.start_ms >= window_ms) close(w, reason, out);
        }
    }

    pub fn write(self: *const Log, batch: *const Batch) void {
        for (batch.slice()) |r| self.sink.recordFn(self.sink.context, r);
    }

    fn close(w: *Window, reason: Reason, out: *Batch) void {
        if (w.suppressed > 0) out.append(.{ .reason = reason, .suppressed = w.suppressed });
        w.* = .{};
    }
};

fn toLog(_: ?*anyopaque, r: Record) void {
    var buf: [max_fields]logging.Field = undefined;
    var scratch: [256]u8 = undefined;
    logging.emit(.info, "access", fields(r, &buf, &scratch));
}

pub const max_fields = 4;

/// `scratch` holds the text of the peer's address.
pub fn fields(r: Record, buf: *[max_fields]logging.Field, scratch: *[256]u8) []const logging.Field {
    var list: std.ArrayList(logging.Field) = .initBuffer(buf);
    list.appendAssumeCapacity(.{ .key = "refused", .value = .{ .str = @tagName(r.reason) } });
    if (r.peer) |peer| {
        var fba = std.heap.FixedBufferAllocator.init(scratch);
        const text = proxy.format(fba.allocator(), proxy.fromIpAddress(peer)) catch proxy.unknown;
        list.appendAssumeCapacity(.{ .key = "peer", .value = .{ .str = text } });
    }
    if (r.status) |v| list.appendAssumeCapacity(.{ .key = "status", .value = .{ .num = v } });
    if (r.suppressed) |v| list.appendAssumeCapacity(.{ .key = "suppressed", .value = .{ .num = v } });
    return list.items;
}

const testing = std.testing;

fn address(text: []const u8) Io.net.IpAddress {
    return Io.net.IpAddress.parse(text, 40000) catch unreachable;
}

fn expectLine(want: []const u8, r: Record) !void {
    var buf: [max_fields]logging.Field = undefined;
    var scratch: [256]u8 = undefined;
    var out: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try logging.writeRecord(&w, .logfmt, 0, .info, "access", fields(r, &buf, &scratch));
    try testing.expectEqualStrings(want, w.buffered()["time=1970-01-01T00:00:00.000Z level=info scope=access ".len..]);
}

test "the lines: the peer without its port, a status, a count" {
    try expectLine("refused=invalid peer=203.0.113.5 status=431\n", .{ .reason = .invalid, .peer = address("203.0.113.5"), .status = 431 });
    try expectLine("refused=evicted peer=2001:db8:0:0:0:0:0:1\n", .{ .reason = .evicted, .peer = address("2001:db8::1") });
    try expectLine("refused=header_timeout suppressed=990\n", .{ .reason = .header_timeout, .suppressed = 990 });
}

test "ten lines a window, then a count when it ends" {
    var l: Log = .{};
    var out: Batch = .{};
    for (0..15) |_| l.note(testing.io, 1000, .{ .reason = .header_timeout }, &out);
    try testing.expectEqual(@as(usize, 10), out.len);
    out.len = 0;
    l.flush(testing.io, 60_999, &out);
    try testing.expectEqual(@as(usize, 0), out.len);
    l.flush(testing.io, 61_000, &out);
    try testing.expectEqual(@as(usize, 1), out.len);
    try testing.expectEqual(@as(?u64, 5), out.items[0].suppressed);
    out.len = 0;
    l.flush(testing.io, 200_000, &out);
    try testing.expectEqual(@as(usize, 0), out.len);
}

test "the next refusal after a window writes its count first and has a new budget" {
    var l: Log = .{};
    var out: Batch = .{};
    for (0..12) |_| l.note(testing.io, 0, .{ .reason = .invalid }, &out);
    out.len = 0;
    l.note(testing.io, 60_000, .{ .reason = .invalid, .status = 400 }, &out);
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqual(@as(?u64, 2), out.items[0].suppressed);
    try testing.expectEqual(@as(?u16, 400), out.items[1].status);
    out.len = 0;
    for (0..10) |_| l.note(testing.io, 60_001, .{ .reason = .invalid }, &out);
    try testing.expectEqual(@as(usize, 9), out.len);
}

test "each reason has its own budget, and a window that left nothing out says nothing" {
    var l: Log = .{};
    var out: Batch = .{};
    for (0..11) |_| l.note(testing.io, 0, .{ .reason = .no_data_timeout }, &out);
    l.note(testing.io, 0, .{ .reason = .header_timeout }, &out);
    try testing.expectEqual(@as(usize, 11), out.len);
    out.len = 0;
    l.flush(testing.io, 60_000, &out);
    try testing.expectEqual(@as(usize, 1), out.len);
    try testing.expectEqual(Reason.no_data_timeout, out.items[0].reason);
}

test "a batch holds what the second around the end of the windows can yield" {
    var l: Log = .{};
    var out: Batch = .{};
    for (std.enums.values(Reason)) |reason| l.note(testing.io, 0, .{ .reason = reason }, &out);
    out.len = 0;
    for (std.enums.values(Reason)) |reason| {
        for (0..10) |_| l.note(testing.io, 59_999, .{ .reason = reason }, &out);
        for (0..10) |_| l.note(testing.io, 60_000, .{ .reason = reason }, &out);
    }
    // Each reason: nine lines, the count of the one left out, ten lines.
    try testing.expectEqual(std.enums.values(Reason).len * 20, out.len);
}
