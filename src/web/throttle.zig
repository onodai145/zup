//! Attempt limiter (2a spec, section 6, step 4; 2d spec, section 11): at most `max` attempts per key
//! in a window of `window_ms`, like Laravel's ThrottlesLogins. An attempt is counted when it starts,
//! not when it fails, so attempts still in flight count as well.
//! Process-local and bounded: keys are SHA-256 digests, so memory does not depend on input size.
const std = @import("std");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const proxy = @import("../proxy.zig");

pub const max_attempts: u32 = 5;
pub const window_ms: i64 = 60 * 1000;
/// Hard cap on remembered keys. At the cap, expired entries are swept; if it is still full a new
/// failure is not recorded (the limiter fails open rather than growing without bound).
pub const max_entries: usize = 10_000;

pub const Key = [Sha256.digest_length]u8;

/// The key of one (email, address) pair; the email is compared without regard to ASCII case, and
/// without its trailing spaces: the database's collation (`utf8_bin`, PAD SPACE) ignores them, so
/// every number of them reaches the same account.
pub fn keyFor(email: []const u8, address: []const u8) Key {
    var h = Sha256.init(.{});
    for (std.mem.trimEnd(u8, email, " ")) |ch| h.update(&.{std.ascii.toLower(ch)});
    h.update(&.{0});
    h.update(address);
    var out: Key = undefined;
    h.final(&out);
    return out;
}

/// The key of one mail address, compared without regard to ASCII case.
pub fn emailKey(email: []const u8) Key {
    var h = Sha256.init(.{});
    for (email) |ch| h.update(&.{std.ascii.toLower(ch)});
    var out: Key = undefined;
    h.final(&out);
    return out;
}

/// Where a request comes from, as a limiter key: an IPv4 address as it is, an IPv6 address cut to
/// its /64 (one user may use any address inside it), and text that is not an address as it is.
pub fn sourceKey(client_ip: []const u8) Key {
    var h = Sha256.init(.{});
    if (proxy.parseAddr(client_ip)) |a| {
        const v4 = std.mem.allEqual(u8, a[0..10], 0) and a[10] == 0xff and a[11] == 0xff;
        h.update("address");
        h.update(a[0..if (v4) a.len else 8]);
    } else |_| {
        h.update("text");
        h.update(client_ip);
    }
    var out: Key = undefined;
    h.final(&out);
    return out;
}

pub const Limiter = struct {
    gpa: std.mem.Allocator,
    /// Attempts one key may make in a window.
    max: u32 = max_attempts,
    /// How long a window lasts.
    window_ms: i64 = window_ms,
    /// At the cap, with nothing expired: make room by dropping the entry that began longest ago,
    /// instead of letting the new key go uncounted. For limiters where an uncounted key is the
    /// larger harm (it can be flooded by filling the table); the dropped key starts afresh.
    evict_oldest: bool = false,
    mutex: Io.Mutex = .init,
    map: std.AutoHashMapUnmanaged(Key, Entry) = .empty,

    const Entry = struct { count: u32, start_ms: i64 };

    pub fn init(gpa: std.mem.Allocator) Limiter {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Limiter) void {
        self.map.deinit(self.gpa);
    }

    /// Counts one attempt and returns null when this key may try now. When the limit is already
    /// reached nothing is counted, and the result is the seconds until attempts are allowed again.
    /// Checking and counting are one step, so parallel attempts cannot pass the limit together.
    pub fn tryAcquire(self: *Limiter, io: Io, now_ms: i64, key: Key) ?u32 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.map.getPtr(key)) |e| {
            const end = e.start_ms + self.window_ms;
            if (now_ms >= end) {
                e.* = .{ .count = 1, .start_ms = now_ms };
                return null;
            }
            if (e.count < self.max) {
                e.count += 1;
                return null;
            }
            const left_ms: u64 = @intCast(end - now_ms);
            return @intCast(@max(1, (left_ms + 999) / 1000));
        }
        if (self.map.count() >= max_entries) {
            self.sweep(now_ms);
            if (self.map.count() >= max_entries) {
                if (!self.evict_oldest) return null;
                self.evictOldest();
            }
        }
        self.map.put(self.gpa, key, .{ .count = 1, .start_ms = now_ms }) catch {};
        return null;
    }

    /// Gives back an attempt that turned out not to be a failed one (the database was away, or the
    /// password was right and the account may not sign in).
    pub fn release(self: *Limiter, io: Io, key: Key) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const e = self.map.getPtr(key) orelse return;
        e.count -|= 1;
        if (e.count == 0) _ = self.map.remove(key);
    }

    /// A successful login clears the key.
    pub fn succeed(self: *Limiter, io: Io, key: Key) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = self.map.remove(key);
    }

    fn evictOldest(self: *Limiter) void {
        var oldest: ?*Key = null;
        var at: i64 = std.math.maxInt(i64);
        var it = self.map.iterator();
        while (it.next()) |e| if (e.value_ptr.start_ms < at) {
            at = e.value_ptr.start_ms;
            oldest = e.key_ptr;
        };
        if (oldest) |k| self.map.removeByPtr(k);
    }

    fn sweep(self: *Limiter, now_ms: i64) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            if (now_ms >= e.value_ptr.start_ms + self.window_ms) self.map.removeByPtr(e.key_ptr);
        }
    }
};

test "sourceKey: an IPv4 address is itself, IPv6 is grouped by /64" {
    const eq = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, &sourceKey(a), &sourceKey(b));
        }
    }.f;
    try std.testing.expect(eq("203.0.113.7", "203.0.113.7"));
    try std.testing.expect(!eq("203.0.113.7", "203.0.113.8"));
    // eight hex groups is how `proxy.format` writes an IPv6 address
    try std.testing.expect(eq("2001:db8:1:2:3:4:5:6", "2001:db8:1:2:ffff:ffff:ffff:ffff"));
    try std.testing.expect(eq("2001:db8:1:2:3:4:5:6", "2001:db8:1:2::1"));
    try std.testing.expect(!eq("2001:db8:1:2:3:4:5:6", "2001:db8:1:3:3:4:5:6"));
    // IPv4 written as IPv6 is that IPv4 address: cut to 64 bits, all of IPv4 would be one source
    try std.testing.expect(eq("::ffff:203.0.113.7", "203.0.113.7"));
    try std.testing.expect(!eq("::ffff:203.0.113.8", "::ffff:203.0.113.7"));
    // what is not an address stands for itself
    try std.testing.expect(eq("unknown", "unknown"));
    try std.testing.expect(!eq("unknown", "unknowm"));
}

test "a limiter can allow another number of attempts" {
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    l.max = 2;
    const key = sourceKey("203.0.113.7");
    try std.testing.expect(l.tryAcquire(std.testing.io, 0, key) == null);
    try std.testing.expect(l.tryAcquire(std.testing.io, 0, key) == null);
    try std.testing.expectEqual(@as(?u32, 60), l.tryAcquire(std.testing.io, 0, key));
}

fn failTimes(l: *Limiter, n: u32, now_ms: i64, key: Key) void {
    var i: u32 = 0;
    while (i < n) : (i += 1) _ = l.tryAcquire(std.testing.io, now_ms, key);
}

test "five attempts, then the key is locked until the window ends" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    const k = keyFor("me@example.com", "1.2.3.4");
    failTimes(&l, 4, 1000, k);
    try std.testing.expect(l.tryAcquire(io, 2000, k) == null); // the fifth
    try std.testing.expectEqual(@as(?u32, 59), l.tryAcquire(io, 2000, k)); // window began at 1000
    try std.testing.expectEqual(@as(?u32, 1), l.tryAcquire(io, 60_999, k)); // refusals do not extend it
    try std.testing.expect(l.tryAcquire(io, 61_000, k) == null);
}

test "the window restarts after it ends" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    const k = keyFor("me@example.com", "1.2.3.4");
    failTimes(&l, 5, 0, k);
    try std.testing.expect(l.tryAcquire(io, 1, k) != null);
    try std.testing.expect(l.tryAcquire(io, 70_000, k) == null); // expired: starts over at one
    failTimes(&l, 4, 70_002, k);
    try std.testing.expect(l.tryAcquire(io, 70_005, k) != null);
}

test "success clears the key" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    const k = keyFor("me@example.com", "1.2.3.4");
    failTimes(&l, 5, 0, k);
    try std.testing.expect(l.tryAcquire(io, 1, k) != null);
    l.succeed(io, k);
    try std.testing.expect(l.tryAcquire(io, 1, k) == null);
}

test "release gives one attempt back and forgets a key with none left" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    const k = keyFor("me@example.com", "1.2.3.4");
    l.release(io, k); // unknown key: nothing happens
    failTimes(&l, 1, 0, k);
    l.release(io, k);
    try std.testing.expectEqual(@as(usize, 0), l.map.count());
    failTimes(&l, 5, 0, k);
    l.release(io, k);
    try std.testing.expect(l.tryAcquire(io, 1, k) == null);
    try std.testing.expect(l.tryAcquire(io, 1, k) != null);
}

test "email case is ignored, address and email separate keys" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    failTimes(&l, 5, 0, keyFor("Me@Example.COM", "1.2.3.4"));
    try std.testing.expect(l.tryAcquire(io, 1, keyFor("me@example.com", "1.2.3.4")) != null);
    try std.testing.expect(l.tryAcquire(io, 1, keyFor("me@example.com", "1.2.3.5")) == null);
    try std.testing.expect(l.tryAcquire(io, 1, keyFor("you@example.com", "1.2.3.4")) == null);
    // the separator keeps ("ab", "c") apart from ("a", "bc")
    try std.testing.expect(!std.mem.eql(u8, &keyFor("ab", "c"), &keyFor("a", "bc")));
}

test "trailing spaces are the same address, as the database compares it" {
    try std.testing.expectEqualSlices(u8, &keyFor("me@example.com", "1.2.3.4"), &keyFor("me@example.com   ", "1.2.3.4"));
    // only the trailing ones: MySQL tells a leading space apart
    try std.testing.expect(!std.mem.eql(u8, &keyFor("me@example.com", "1.2.3.4"), &keyFor(" me@example.com", "1.2.3.4")));
}

test "memory is bounded: at the cap new keys are not remembered until entries expire" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    var i: usize = 0;
    while (i < max_entries) : (i += 1) {
        var addr: [16]u8 = undefined;
        const s = std.fmt.bufPrint(&addr, "10.0.{d}", .{i}) catch unreachable;
        _ = l.tryAcquire(io, 0, keyFor("a@example.com", s));
    }
    try std.testing.expectEqual(max_entries, l.map.count());
    const extra = keyFor("extra@example.com", "9.9.9.9");
    failTimes(&l, 5, 1, extra);
    try std.testing.expectEqual(max_entries, l.map.count());
    try std.testing.expect(l.tryAcquire(io, 2, extra) == null); // let through, not recorded
    _ = l.tryAcquire(io, window_ms + 1, extra); // the old entries are expired now: swept, then recorded
    try std.testing.expect(l.map.count() < max_entries);
    try std.testing.expect(l.map.contains(extra));
}

test "a limiter's window can be another length" {
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    l.max = 1;
    l.window_ms = 60 * 60 * 1000;
    const key = emailKey("me@example.com");
    try std.testing.expect(l.tryAcquire(std.testing.io, 0, key) == null);
    // well past the default window, still inside this one
    try std.testing.expectEqual(@as(?u32, 3540), l.tryAcquire(std.testing.io, 60 * 1000, key));
    try std.testing.expectEqual(@as(?u32, 1), l.tryAcquire(std.testing.io, 60 * 60 * 1000 - 1, key));
    try std.testing.expect(l.tryAcquire(std.testing.io, 60 * 60 * 1000, key) == null);
}

test "a full limiter keeps the entries whose own window is still open" {
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    l.max = 1;
    l.window_ms = 60 * 60 * 1000;
    var buf: [32]u8 = undefined;
    for (0..max_entries) |i| {
        const email = try std.fmt.bufPrint(&buf, "u{d}@example.com", .{i});
        try std.testing.expect(l.tryAcquire(std.testing.io, 0, emailKey(email)) == null);
    }
    // two minutes later nothing has expired: the sweep must not use the default minute
    try std.testing.expect(l.tryAcquire(std.testing.io, 120 * 1000, emailKey("late@example.com")) == null);
    try std.testing.expect(l.tryAcquire(std.testing.io, 120 * 1000, emailKey("u0@example.com")) != null);
}

test "a full limiter that evicts makes room for a new key by dropping the oldest entry" {
    const io = std.testing.io;
    var l = Limiter.init(std.testing.allocator);
    defer l.deinit();
    l.max = 1;
    l.window_ms = 60 * 60 * 1000;
    l.evict_oldest = true;
    var buf: [32]u8 = undefined;
    for (0..max_entries) |i| {
        const email = try std.fmt.bufPrint(&buf, "u{d}@example.com", .{i});
        try std.testing.expect(l.tryAcquire(io, @intCast(i), emailKey(email)) == null);
    }
    // nothing has expired, and the new address is still counted: its second try is refused
    const late = emailKey("late@example.com");
    try std.testing.expect(l.tryAcquire(io, 100_000, late) == null);
    try std.testing.expect(l.tryAcquire(io, 100_001, late) != null);
    try std.testing.expectEqual(max_entries, l.map.count());
    // the one that went is the oldest; the next oldest is still counted
    try std.testing.expect(!l.map.contains(emailKey("u0@example.com")));
    try std.testing.expect(l.tryAcquire(io, 100_002, emailKey("u1@example.com")) != null);
}

test "emailKey: one address whatever its letter case" {
    try std.testing.expectEqualSlices(u8, &emailKey("me@example.com"), &emailKey("Me@Example.COM"));
    try std.testing.expect(!std.mem.eql(u8, &emailKey("me@example.com"), &emailKey("you@example.com")));
}
