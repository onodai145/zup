//! Test-only: a transport that records the mails it is given (shared by the tests of outbox.zig and
//! the pages that send mail).
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const outbox = @import("outbox.zig");

pub const Seen = struct {
    kind: outbox.Kind,
    user_id: ?u64,
    to: []u8,
    subject: []u8,
    body: []u8,
    failed: bool,
};

pub const Recorder = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    seen: std.ArrayList(Seen) = .empty,
    /// One permit per finished delivery.
    finished: Io.Semaphore = .{},
    /// One permit per delivery begun.
    begun: Io.Semaphore = .{},
    /// When set, a delivery waits here for a permit before it is recorded.
    gate: ?*Io.Semaphore = null,
    /// The next this many deliveries fail (with code 7).
    fail_next: usize = 0,

    pub fn deliverer(self: *Recorder) outbox.Deliver {
        return .{ .ctx = self, .run = run, .label = "test" };
    }

    fn run(ctx: *anyopaque, mail: outbox.Mail) outbox.Outcome {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.begun.post(self.io);
        if (self.gate) |g| g.waitUncancelable(self.io);
        self.mutex.lockUncancelable(self.io);
        const fail = self.fail_next > 0;
        if (fail) self.fail_next -= 1;
        self.record(mail, fail) catch @panic("recorder: out of memory");
        self.mutex.unlock(self.io);
        self.finished.post(self.io);
        return if (fail) .{ .failed = 7 } else .sent;
    }

    fn record(self: *Recorder, mail: outbox.Mail, failed: bool) !void {
        try self.seen.append(self.gpa, .{
            .kind = mail.kind,
            .user_id = mail.user_id,
            .to = try self.gpa.dupe(u8, mail.to),
            .subject = try self.gpa.dupe(u8, mail.subject),
            .body = try self.gpa.dupe(u8, mail.body),
            .failed = failed,
        });
    }

    /// Blocks until `n` more deliveries have finished.
    pub fn waitFor(self: *Recorder, n: usize) !void {
        for (0..n) |_| try self.finished.wait(self.io);
    }

    /// Blocks until `n` more deliveries have begun.
    pub fn waitStarted(self: *Recorder, n: usize) !void {
        for (0..n) |_| try self.begun.wait(self.io);
    }

    pub fn count(self: *Recorder) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.seen.items.len;
    }

    /// The i-th mail seen. Valid until `deinit`.
    pub fn get(self: *Recorder, i: usize) Seen {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.seen.items[i];
    }

    pub fn deinit(self: *Recorder) void {
        for (self.seen.items) |s| {
            self.gpa.free(s.to);
            self.gpa.free(s.subject);
            self.gpa.free(s.body);
        }
        self.seen.deinit(self.gpa);
    }
};
