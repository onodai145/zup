//! Login attempt limiter (2a spec, section 6, step 4): at most `max_attempts` failures per
//! (email, client address) in a window of `window_ms`, like Laravel's ThrottlesLogins.
//! Process-local and bounded: keys are SHA-256 digests, so memory does not depend on input size.
const std = @import("std");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_attempts: u32 = 5;
pub const window_ms: i64 = 60 * 1000;
/// Hard cap on remembered keys. At the cap, expired entries are swept; if it is still full a new
/// failure is not recorded (the limiter fails open rather than growing without bound).
pub const max_entries: usize = 10_000;

pub const Key = [Sha256.digest_length]u8;

/// The key of one (email, address) pair; the email is compared without regard to ASCII case.
pub fn keyFor(email: []const u8, address: []const u8) Key {
    var h = Sha256.init(.{});
    for (email) |ch| h.update(&.{std.ascii.toLower(ch)});
    h.update(&.{0});
    h.update(address);
    var out: Key = undefined;
    h.final(&out);
    return out;
}

pub const Limiter = struct {
    gpa: std.mem.Allocator,
    mutex: Io.Mutex = .init,
    map: std.AutoHashMapUnmanaged(Key, Entry) = .empty,

    const Entry = struct { count: u32, start_ms: i64 };

    pub fn init(gpa: std.mem.Allocator) Limiter {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Limiter) void {
        self.map.deinit(self.gpa);
    }

    /// Seconds until attempts are allowed again, or null when this key may try now.
    pub fn retryAfter(self: *Limiter, io: Io, now_ms: i64, key: Key) ?u32 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const e = self.map.get(key) orelse return null;
        const end = e.start_ms + window_ms;
        if (now_ms >= end or e.count < max_attempts) return null;
        const left_ms: u64 = @intCast(end - now_ms);
        return @intCast(@max(1, (left_ms + 999) / 1000));
    }

    /// Records one failed attempt.
    pub fn fail(self: *Limiter, io: Io, now_ms: i64, key: Key) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.map.getPtr(key)) |e| {
            if (now_ms < e.start_ms + window_ms) {
                e.count +|= 1;
                return;
            }
            e.* = .{ .count = 1, .start_ms = now_ms };
            return;
        }
        if (self.map.count() >= max_entries) {
            self.sweep(now_ms);
            if (self.map.count() >= max_entries) return;
        }
        self.map.put(self.gpa, key, .{ .count = 1, .start_ms = now_ms }) catch {};
    }

    /// A successful login clears the key.
    pub fn succeed(self: *Limiter, io: Io, key: Key) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = self.map.remove(key);
    }

    fn sweep(self: *Limiter, now_ms: i64) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            if (now_ms >= e.value_ptr.start_ms + window_ms) self.map.removeByPtr(e.key_ptr);
        }
    }
};

fn failTimes(l: *Limiter, n: u32, now_ms: i64, key: Key) void {
    var i: u32 = 0;
    while (i < n) : (i += 1) l.fail(std.testing.io, now_ms, key);
}

test "five failures lock the key until the window ends" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    const k = keyFor("me@example.com", "1.2.3.4");
    failTimes(&l, 4, 1000, k);
    try std.testing.expect(l.retryAfter(io, 1000, k) == null);
    l.fail(io, 2000, k);
    try std.testing.expectEqual(@as(?u32, 59), l.retryAfter(io, 2000, k)); // window began at 1000
    try std.testing.expectEqual(@as(?u32, 1), l.retryAfter(io, 60_999, k));
    try std.testing.expect(l.retryAfter(io, 61_000, k) == null);
}

test "the window restarts after it ends" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    const k = keyFor("me@example.com", "1.2.3.4");
    failTimes(&l, 5, 0, k);
    try std.testing.expect(l.retryAfter(io, 1, k) != null);
    l.fail(io, 70_000, k); // expired: starts over at one failure
    try std.testing.expect(l.retryAfter(io, 70_001, k) == null);
    failTimes(&l, 3, 70_002, k);
    try std.testing.expect(l.retryAfter(io, 70_003, k) == null);
    l.fail(io, 70_004, k);
    try std.testing.expect(l.retryAfter(io, 70_005, k) != null);
}

test "success clears the key" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    const k = keyFor("me@example.com", "1.2.3.4");
    failTimes(&l, 5, 0, k);
    try std.testing.expect(l.retryAfter(io, 1, k) != null);
    l.succeed(io, k);
    try std.testing.expect(l.retryAfter(io, 1, k) == null);
}

test "email case is ignored, address and email separate keys" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    failTimes(&l, 5, 0, keyFor("Me@Example.COM", "1.2.3.4"));
    try std.testing.expect(l.retryAfter(io, 1, keyFor("me@example.com", "1.2.3.4")) != null);
    try std.testing.expect(l.retryAfter(io, 1, keyFor("me@example.com", "1.2.3.5")) == null);
    try std.testing.expect(l.retryAfter(io, 1, keyFor("you@example.com", "1.2.3.4")) == null);
    // the separator keeps ("ab", "c") apart from ("a", "bc")
    try std.testing.expect(!std.mem.eql(u8, &keyFor("ab", "c"), &keyFor("a", "bc")));
}

test "memory is bounded: at the cap new failures are dropped until entries expire" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    var i: usize = 0;
    while (i < max_entries) : (i += 1) {
        var addr: [16]u8 = undefined;
        const s = std.fmt.bufPrint(&addr, "10.0.{d}", .{i}) catch unreachable;
        l.fail(io, 0, keyFor("a@example.com", s));
    }
    try std.testing.expectEqual(max_entries, l.map.count());
    const extra = keyFor("extra@example.com", "9.9.9.9");
    failTimes(&l, 5, 1, extra);
    try std.testing.expectEqual(max_entries, l.map.count());
    try std.testing.expect(l.retryAfter(io, 2, extra) == null); // dropped, not recorded
    l.fail(io, window_ms + 1, extra); // the old entries are expired now: swept, then recorded
    try std.testing.expect(l.map.count() < max_entries);
    try std.testing.expect(l.map.contains(extra));
}
