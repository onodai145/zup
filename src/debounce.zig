//! Process-local view counter debounce. See spec section 7.4.
//! The same (ip, name) pair counts at most once per `window_ms`.
const std = @import("std");
const Io = std.Io;

pub const window_ms: i64 = 60_000;
pub const max_key_len = 128;
/// Expired entries are swept when the map grows past this size.
const sweep_threshold = 4096;

pub const ViewDebounce = struct {
    gpa: std.mem.Allocator,
    mutex: Io.Mutex = .init,
    /// key -> expiry (ms); keys are owned copies.
    seen: std.StringHashMapUnmanaged(i64) = .empty,

    pub fn init(gpa: std.mem.Allocator) ViewDebounce {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *ViewDebounce) void {
        var it = self.seen.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.seen.deinit(self.gpa);
    }

    /// Returns true when this view should be counted (and records it).
    /// On allocation failure the view is counted (never lose a count).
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
        if (self.seen.count() >= sweep_threshold) self.sweep(now_ms);
        const owned = self.gpa.dupe(u8, key) catch return true;
        self.seen.put(self.gpa, owned, now_ms + window_ms) catch {
            self.gpa.free(owned);
            return true;
        };
        return true;
    }

    fn sweep(self: *ViewDebounce, now_ms: i64) void {
        var it = self.seen.iterator();
        while (it.next()) |e| {
            if (now_ms >= e.value_ptr.*) {
                const k = e.key_ptr.*;
                self.seen.removeByPtr(e.key_ptr);
                self.gpa.free(k);
                it = self.seen.iterator(); // iterator invalidated by removal
            }
        }
    }
};

test "same ip and name counts once per window" {
    const io = std.testing.io;
    var d = ViewDebounce.init(std.testing.allocator);
    defer d.deinit();
    try std.testing.expect(d.shouldCount(io, 0, "1.2.3.4", "a.png"));
    try std.testing.expect(!d.shouldCount(io, 59_999, "1.2.3.4", "a.png"));
    try std.testing.expect(d.shouldCount(io, 60_000, "1.2.3.4", "a.png"));
    try std.testing.expect(!d.shouldCount(io, 60_001, "1.2.3.4", "a.png"));
}

test "different ip or name are independent" {
    const io = std.testing.io;
    var d = ViewDebounce.init(std.testing.allocator);
    defer d.deinit();
    try std.testing.expect(d.shouldCount(io, 0, "1.2.3.4", "a.png"));
    try std.testing.expect(d.shouldCount(io, 1, "1.2.3.5", "a.png"));
    try std.testing.expect(d.shouldCount(io, 2, "1.2.3.4", "b.png"));
}

test "expired entries are swept when the map is large" {
    const io = std.testing.io;
    var d = ViewDebounce.init(std.testing.allocator);
    defer d.deinit();
    var buf: [16]u8 = undefined;
    var i: usize = 0;
    while (i < sweep_threshold) : (i += 1) {
        const ip = std.fmt.bufPrint(&buf, "10.0.{d}.{d}", .{ i / 256, i % 256 }) catch unreachable;
        _ = d.shouldCount(io, 0, ip, "a.png");
    }
    try std.testing.expectEqual(@as(usize, sweep_threshold), d.seen.count());
    _ = d.shouldCount(io, 120_000, "9.9.9.9", "a.png"); // everything above expired
    try std.testing.expectEqual(@as(usize, 1), d.seen.count());
}
