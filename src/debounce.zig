//! Process-local view counter debounce. See spec section 7.4.
//! The same (ip, name) pair counts at most once per `window_ms`.
const std = @import("std");
const Io = std.Io;

/// uPste: `Cache::put($key, 1, 60)`. Laravel 5.2 takes MINUTES there, so the
/// real debounce window of the PHP application is one hour.
pub const window_minutes: i64 = 60;
pub const window_ms: i64 = window_minutes * 60 * 1000;
pub const max_key_len = 128;
/// Hard cap on remembered pairs (memory bound, roughly 10 MB). At the cap new
/// pairs are counted without being recorded, until expired ones are swept.
pub const max_entries = 65536;
/// Expired entries are swept at most this often while the map is full ...
const full_sweep_interval_ms: i64 = 60 * 1000;
/// ... and in any case once per window, so idle memory is returned.
const periodic_sweep_interval_ms: i64 = window_ms;

pub const ViewDebounce = struct {
    gpa: std.mem.Allocator,
    mutex: Io.Mutex = .init,
    /// key -> expiry (ms); keys are owned copies.
    seen: std.StringHashMapUnmanaged(i64) = .empty,
    /// Time of the last sweep (ms); null until the first insert.
    last_sweep_ms: ?i64 = null,

    pub fn init(gpa: std.mem.Allocator) ViewDebounce {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *ViewDebounce) void {
        var it = self.seen.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.seen.deinit(self.gpa);
    }

    /// Returns true when this view should be counted (and records it).
    /// On allocation failure or a full map the view is counted without being
    /// recorded (never lose a count).
    pub fn shouldCount(self: *ViewDebounce, io: Io, now_ms: i64, ip: []const u8, name: []const u8) bool {
        var buf: [max_key_len]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "{s}:{s}", .{ ip, name }) catch return true;

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.seen.getPtr(key)) |expiry| {
            if (now_ms < expiry.*) return false;
            expiry.* = now_ms + window_ms;
            return true;
        }
        const last = self.last_sweep_ms orelse blk: {
            self.last_sweep_ms = now_ms;
            break :blk now_ms;
        };
        const since = now_ms - last;
        if (since >= periodic_sweep_interval_ms or
            (self.seen.count() >= max_entries and since >= full_sweep_interval_ms))
        {
            self.sweep(now_ms);
        }
        if (self.seen.count() >= max_entries) return true;
        const owned = self.gpa.dupe(u8, key) catch return true;
        self.seen.put(self.gpa, owned, now_ms + window_ms) catch {
            self.gpa.free(owned);
            return true;
        };
        return true;
    }

    /// One pass over the map. Removing the entry just visited is safe: the
    /// std hash map only marks its slot, nothing moves.
    fn sweep(self: *ViewDebounce, now_ms: i64) void {
        self.last_sweep_ms = now_ms;
        var it = self.seen.iterator();
        while (it.next()) |e| {
            if (now_ms >= e.value_ptr.*) {
                const k = e.key_ptr.*;
                self.seen.removeByPtr(e.key_ptr);
                self.gpa.free(k);
            }
        }
    }
};

test "same ip and name counts once per window" {
    const io = std.testing.io;
    var d = ViewDebounce.init(std.testing.allocator);
    defer d.deinit();
    try std.testing.expect(d.shouldCount(io, 0, "1.2.3.4", "a.png"));
    try std.testing.expect(!d.shouldCount(io, 1, "1.2.3.4", "a.png"));
    try std.testing.expect(!d.shouldCount(io, window_ms - 1, "1.2.3.4", "a.png"));
    try std.testing.expect(d.shouldCount(io, window_ms, "1.2.3.4", "a.png"));
    try std.testing.expect(!d.shouldCount(io, window_ms + 1, "1.2.3.4", "a.png"));
}

test "the window is 60 minutes like Laravel 5.2 Cache::put(key, 1, 60)" {
    try std.testing.expectEqual(@as(i64, 3_600_000), window_ms);
}

test "different ip or name are independent" {
    const io = std.testing.io;
    var d = ViewDebounce.init(std.testing.allocator);
    defer d.deinit();
    try std.testing.expect(d.shouldCount(io, 0, "1.2.3.4", "a.png"));
    try std.testing.expect(d.shouldCount(io, 1, "1.2.3.5", "a.png"));
    try std.testing.expect(d.shouldCount(io, 2, "1.2.3.4", "b.png"));
}

fn fillKeys(d: *ViewDebounce, io: Io, n: usize, now_ms: i64) void {
    var buf: [24]u8 = undefined;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const ip = std.fmt.bufPrint(&buf, "10.{d}.{d}.{d}", .{ i / 65536, (i / 256) % 256, i % 256 }) catch unreachable;
        _ = d.shouldCount(io, now_ms, ip, "a.png");
    }
}

test "a full map counts new pairs without recording them, then recovers after a sweep" {
    const io = std.testing.io;
    var d = ViewDebounce.init(std.testing.allocator);
    defer d.deinit();
    fillKeys(&d, io, max_entries, 0);
    try std.testing.expectEqual(@as(usize, max_entries), d.seen.count());
    // Full, nothing expired, sweep interval reached: still counted, not recorded.
    try std.testing.expect(d.shouldCount(io, full_sweep_interval_ms, "9.9.9.9", "a.png"));
    try std.testing.expectEqual(@as(usize, max_entries), d.seen.count());
    try std.testing.expect(d.shouldCount(io, full_sweep_interval_ms + 1, "9.9.9.9", "a.png")); // not remembered
    // After the window everything is expired: one sweep makes room again.
    try std.testing.expect(d.shouldCount(io, window_ms + full_sweep_interval_ms, "9.9.9.9", "a.png"));
    try std.testing.expectEqual(@as(usize, 1), d.seen.count());
    try std.testing.expect(!d.shouldCount(io, window_ms + full_sweep_interval_ms + 1, "9.9.9.9", "a.png"));
}

test "sweep is amortized: a full map is swept once per interval, not on every miss" {
    const io = std.testing.io;
    var d = ViewDebounce.init(std.testing.allocator);
    defer d.deinit();
    fillKeys(&d, io, max_entries, 0);
    // Hammer the full map with distinct new pairs inside one sweep interval: no sweep runs.
    var buf: [24]u8 = undefined;
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        const ip = std.fmt.bufPrint(&buf, "172.16.{d}.{d}", .{ i / 256, i % 256 }) catch unreachable;
        try std.testing.expect(d.shouldCount(io, 1000, ip, "b.png"));
    }
    try std.testing.expectEqual(@as(?i64, 0), d.last_sweep_ms);
    try std.testing.expectEqual(@as(usize, max_entries), d.seen.count());
}

test "one sweep pass removes all expired entries and keeps the live ones" {
    const io = std.testing.io;
    var d = ViewDebounce.init(std.testing.allocator);
    defer d.deinit();
    fillKeys(&d, io, 10_000, 0); // expire at window_ms
    var buf: [24]u8 = undefined;
    var i: usize = 0;
    while (i < 5_000) : (i += 1) { // still alive at the time of the sweep
        const ip = std.fmt.bufPrint(&buf, "192.168.{d}.{d}", .{ i / 256, i % 256 }) catch unreachable;
        _ = d.shouldCount(io, 1_800_000, ip, "a.png");
    }
    try std.testing.expectEqual(@as(usize, 15_000), d.seen.count());
    // The periodic sweep (once per window) triggers on the next new pair.
    try std.testing.expect(d.shouldCount(io, window_ms, "9.9.9.9", "a.png"));
    try std.testing.expectEqual(@as(usize, 5_001), d.seen.count());
    try std.testing.expectEqual(@as(?i64, window_ms), d.last_sweep_ms);
    try std.testing.expect(!d.shouldCount(io, window_ms + 1, "192.168.0.1", "a.png"));
}
