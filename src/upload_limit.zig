//! The limits of `POST /api/upload` per source (spec 2026-12-24-zup-connection-guard, section 6):
//! all requests, and requests whose key was refused. A minute's window, in memory.
const std = @import("std");
const Io = std.Io;
const throttle = @import("web/throttle.zig");

pub const Verdict = union(enum) {
    /// Go on, and give the key back to `end`.
    ok: throttle.Key,
    /// Seconds until the source may try again.
    retry_after: u32,
};

pub const UploadLimits = struct {
    all: throttle.Limiter,
    failures: throttle.Limiter,

    pub fn init(gpa: std.mem.Allocator, rate: u32, failures: u32) UploadLimits {
        return .{
            .all = .{ .gpa = gpa, .max = rate, .evict_oldest = true },
            .failures = .{ .gpa = gpa, .max = failures, .evict_oldest = true },
        };
    }

    pub fn deinit(self: *UploadLimits) void {
        self.all.deinit();
        self.failures.deinit();
    }

    /// A failure is counted when the request starts, so that parallel attempts cannot pass together;
    /// `end` takes it back unless the key was refused.
    pub fn begin(self: *UploadLimits, io: Io, now_ms: i64, client_ip: []const u8) Verdict {
        const key = throttle.sourceKey(client_ip);
        if (self.all.max != 0) if (self.all.tryAcquire(io, now_ms, key)) |s| return .{ .retry_after = s };
        if (self.failures.max != 0) if (self.failures.tryAcquire(io, now_ms, key)) |s| return .{ .retry_after = s };
        return .{ .ok = key };
    }

    pub fn end(self: *UploadLimits, io: Io, key: throttle.Key, status: u16) void {
        if (self.failures.max != 0 and status != 401) self.failures.release(io, key);
    }
};

const t = std.testing;

test "every request counts toward the total" {
    var l = UploadLimits.init(t.allocator, 2, 0);
    defer l.deinit();
    for (0..2) |_| l.end(t.io, l.begin(t.io, 0, "192.0.2.1").ok, 201);
    try t.expectEqual(@as(u32, 60), l.begin(t.io, 0, "192.0.2.1").retry_after);
    _ = l.begin(t.io, 0, "192.0.2.2").ok; // another source
    _ = l.begin(t.io, 60_000, "192.0.2.1").ok; // a new window
}

test "only refused keys count toward the failures" {
    var l = UploadLimits.init(t.allocator, 0, 2);
    defer l.deinit();
    for (0..5) |_| l.end(t.io, l.begin(t.io, 0, "192.0.2.1").ok, 201);
    for (0..2) |_| l.end(t.io, l.begin(t.io, 0, "192.0.2.1").ok, 401);
    try t.expectEqual(@as(u32, 60), l.begin(t.io, 0, "192.0.2.1").retry_after);
}

test "zero switches a limit off" {
    var l = UploadLimits.init(t.allocator, 0, 0);
    defer l.deinit();
    for (0..100) |_| l.end(t.io, l.begin(t.io, 0, "192.0.2.1").ok, 401);
}
