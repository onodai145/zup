//! The queue between the pages and the mail server (spec 2d, section 4.2). A page calls `enqueue`
//! and goes on; one worker takes the mails in order and hands each to the transport. Nothing is kept
//! on disk and nothing is sent twice: a mail that cannot be queued or sent is logged and lost.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const message = @import("message.zig");

const log = std.log.scoped(.mail);

pub const default_capacity = 64;

/// What a mail is for (logs name it; the texts are in texts.zig).
pub const Kind = enum { confirm, new_user, accepted, rejected, password_reset, api_key_reset };

/// What a page asks to send. The strings are copied by `enqueue`.
pub const Mail = struct {
    kind: Kind,
    /// The account it concerns, for the log; null when there is none to name.
    user_id: ?u64,
    to: []const u8,
    subject: []const u8,
    body: []const u8,
};

pub const Outcome = union(enum) {
    sent,
    /// The transport's own number (libcurl's code); negative: the mail could not be built.
    failed: i32,
};

/// The transport. `run` blocks until the mail is sent or has failed; it runs on the worker only.
pub const Deliver = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, mail: Mail) Outcome,
    /// Names the transport in the log, for the number.
    label: []const u8,
};

const Node = struct { mail: Mail };

pub const Outbox = struct {
    gpa: Allocator,
    io: Io,
    deliver: Deliver,
    buffer: []*Node,
    queue: Io.Queue(*Node),
    group: Io.Group = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Mails dropped because the queue was full (tests read it).
    dropped: std.atomic.Value(usize) = .init(0),
    /// Mails thrown away at shutdown.
    discarded: std.atomic.Value(usize) = .init(0),

    /// Does not start the worker. Once `start` has run, the Outbox must stay where it is.
    pub fn init(gpa: Allocator, io: Io, deliver: Deliver, capacity: usize) Allocator.Error!Outbox {
        const buffer = try gpa.alloc(*Node, capacity);
        return .{ .gpa = gpa, .io = io, .deliver = deliver, .buffer = buffer, .queue = .init(buffer) };
    }

    pub fn start(self: *Outbox) Io.ConcurrentError!void {
        try self.group.concurrent(self.io, worker, .{self});
    }

    /// Finishes the mail being sent, throws the rest away (and says how many), frees everything.
    pub fn deinit(self: *Outbox) void {
        self.stopping.store(true, .release);
        self.queue.close(self.io);
        self.group.await(self.io) catch {};
        // Whatever the worker never took (it was never started, or it was canceled).
        var one: [1]*Node = undefined;
        while (true) {
            const n = self.queue.get(self.io, &one, 0) catch break;
            if (n == 0) break;
            self.destroy(one[0]);
            _ = self.discarded.fetchAdd(1, .monotonic);
        }
        const lost = self.discarded.load(.monotonic);
        if (lost > 0) log.warn("{d} queued mail(s) were discarded at shutdown", .{lost});
        self.gpa.free(self.buffer);
    }

    /// Never blocks and never fails the page: a mail that cannot go is logged and dropped.
    pub fn enqueue(self: *Outbox, m: Mail) void {
        _ = self.tryEnqueue(m);
    }

    /// As `enqueue`, and says whether the mail is in the queue. A caller that has used up
    /// something for the mail (a quota) may give it back when it is not.
    pub fn tryEnqueue(self: *Outbox, m: Mail) bool {
        if (!message.validAddress(m.to)) {
            log.warn("{s} was not queued: the recipient address is not acceptable", .{@tagName(m.kind)});
            return false;
        }
        const node = self.copy(m) catch {
            log.warn("{s} was not queued: out of memory", .{@tagName(m.kind)});
            return false;
        };
        const n = self.queue.put(self.io, &.{node}, 0) catch {
            self.destroy(node);
            log.warn("{s} was not queued: the queue is closed", .{@tagName(m.kind)});
            return false;
        };
        if (n == 0) {
            self.destroy(node);
            _ = self.dropped.fetchAdd(1, .monotonic);
            log.warn("mail: queue is full, {s} was dropped", .{@tagName(m.kind)});
            return false;
        }
        return true;
    }

    fn worker(self: *Outbox) Io.Cancelable!void {
        while (true) {
            const node = self.queue.getOne(self.io) catch |err| switch (err) {
                error.Closed => return,
                error.Canceled => return error.Canceled,
            };
            defer self.destroy(node);
            if (self.stopping.load(.acquire)) {
                _ = self.discarded.fetchAdd(1, .monotonic);
                continue;
            }
            switch (self.deliver.run(self.deliver.ctx, node.mail)) {
                .sent => {},
                .failed => |code| {
                    const tag = @tagName(node.mail.kind);
                    if (node.mail.user_id) |id| {
                        log.warn("mail: {s} to user {d} failed ({s} {d})", .{ tag, id, self.deliver.label, code });
                    } else {
                        log.warn("mail: {s} failed ({s} {d})", .{ tag, self.deliver.label, code });
                    }
                },
            }
        }
    }

    fn copy(self: *Outbox, m: Mail) Allocator.Error!*Node {
        const node = try self.gpa.create(Node);
        errdefer self.gpa.destroy(node);
        const to = try self.gpa.dupe(u8, m.to);
        errdefer self.gpa.free(to);
        const subject = try self.gpa.dupe(u8, m.subject);
        errdefer self.gpa.free(subject);
        const body = try self.gpa.dupe(u8, m.body);
        node.* = .{ .mail = .{ .kind = m.kind, .user_id = m.user_id, .to = to, .subject = subject, .body = body } };
        return node;
    }

    fn destroy(self: *Outbox, node: *Node) void {
        self.gpa.free(node.mail.to);
        self.gpa.free(node.mail.subject);
        self.gpa.free(node.mail.body);
        self.gpa.destroy(node);
    }
};

const Recorder = @import("recorder.zig").Recorder;

fn sample(kind: Kind, subject: []const u8) Mail {
    return .{ .kind = kind, .user_id = 7, .to = "you@example.com", .subject = subject, .body = "body" };
}

test "mails are delivered in order, and the page does not wait" {
    var rec: Recorder = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    defer rec.deinit();
    var ob = try Outbox.init(std.testing.allocator, std.testing.io, rec.deliverer(), 8);
    defer ob.deinit();
    try ob.start();
    ob.enqueue(sample(.confirm, "one"));
    ob.enqueue(sample(.accepted, "two"));
    ob.enqueue(sample(.rejected, "three"));
    try rec.waitFor(3);
    try std.testing.expectEqual(@as(usize, 3), rec.count());
    try std.testing.expectEqualStrings("one", rec.get(0).subject);
    try std.testing.expectEqualStrings("two", rec.get(1).subject);
    try std.testing.expectEqualStrings("three", rec.get(2).subject);
    try std.testing.expectEqual(Kind.accepted, rec.get(1).kind);
    try std.testing.expectEqual(@as(?u64, 7), rec.get(1).user_id);
    try std.testing.expectEqualStrings("you@example.com", rec.get(1).to);
    try std.testing.expectEqualStrings("body", rec.get(1).body);
}

test "a full queue drops the new mail and keeps the others, in order" {
    var gate: Io.Semaphore = .{};
    var rec: Recorder = .{ .gpa = std.testing.allocator, .io = std.testing.io, .gate = &gate };
    defer rec.deinit();
    var ob = try Outbox.init(std.testing.allocator, std.testing.io, rec.deliverer(), 2);
    defer ob.deinit();
    try ob.start();
    ob.enqueue(sample(.confirm, "A"));
    try rec.waitStarted(1); // the worker holds A, blocked on the gate: the queue itself is empty
    ob.enqueue(sample(.confirm, "B"));
    ob.enqueue(sample(.confirm, "C"));
    ob.enqueue(sample(.confirm, "D")); // no room
    try std.testing.expectEqual(@as(usize, 1), ob.dropped.load(.monotonic));
    gate.post(std.testing.io);
    gate.post(std.testing.io);
    gate.post(std.testing.io);
    try rec.waitFor(3);
    try std.testing.expectEqual(@as(usize, 3), rec.count());
    try std.testing.expectEqualStrings("A", rec.get(0).subject);
    try std.testing.expectEqualStrings("B", rec.get(1).subject);
    try std.testing.expectEqualStrings("C", rec.get(2).subject);
}

test "tryEnqueue says whether the mail was queued" {
    var gate: Io.Semaphore = .{};
    var rec: Recorder = .{ .gpa = std.testing.allocator, .io = std.testing.io, .gate = &gate };
    defer rec.deinit();
    var ob = try Outbox.init(std.testing.allocator, std.testing.io, rec.deliverer(), 1);
    defer ob.deinit();
    try ob.start();
    try std.testing.expect(ob.tryEnqueue(sample(.confirm, "A")));
    try rec.waitStarted(1); // the worker holds A, blocked on the gate: the queue itself is empty
    try std.testing.expect(ob.tryEnqueue(sample(.confirm, "B")));
    try std.testing.expect(!ob.tryEnqueue(sample(.confirm, "C"))); // no room
    var bad = sample(.confirm, "D");
    bad.to = "not an address";
    try std.testing.expect(!ob.tryEnqueue(bad));
    gate.post(std.testing.io);
    gate.post(std.testing.io);
    try rec.waitFor(2);
}

test "a failed delivery does not stop the next mail" {
    var rec: Recorder = .{ .gpa = std.testing.allocator, .io = std.testing.io, .fail_next = 1 };
    defer rec.deinit();
    var ob = try Outbox.init(std.testing.allocator, std.testing.io, rec.deliverer(), 8);
    defer ob.deinit();
    try ob.start();
    ob.enqueue(sample(.confirm, "fails"));
    ob.enqueue(sample(.confirm, "goes"));
    try rec.waitFor(2);
    try std.testing.expectEqual(@as(usize, 2), rec.count());
    try std.testing.expect(rec.get(0).failed);
    try std.testing.expect(!rec.get(1).failed);
}

test "an address that is not acceptable is not queued" {
    var rec: Recorder = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    defer rec.deinit();
    var ob = try Outbox.init(std.testing.allocator, std.testing.io, rec.deliverer(), 8);
    defer ob.deinit();
    try ob.start();
    var m = sample(.confirm, "never");
    m.to = "you@example.com\r\nBcc: evil@example.com";
    ob.enqueue(m);
    m.to = "not an address";
    ob.enqueue(m);
    ob.enqueue(sample(.confirm, "only"));
    try rec.waitFor(1);
    try std.testing.expectEqual(@as(usize, 1), rec.count());
    try std.testing.expectEqualStrings("only", rec.get(0).subject);
}

test "shutdown finishes the mail in hand and discards the rest, leaking nothing" {
    var gate: Io.Semaphore = .{};
    var rec: Recorder = .{ .gpa = std.testing.allocator, .io = std.testing.io, .gate = &gate };
    defer rec.deinit();
    var ob = try Outbox.init(std.testing.allocator, std.testing.io, rec.deliverer(), 8);
    try ob.start();
    ob.enqueue(sample(.confirm, "in hand"));
    try rec.waitStarted(1);
    ob.enqueue(sample(.confirm, "queued 1"));
    ob.enqueue(sample(.confirm, "queued 2"));
    // let the mail in hand finish only once the shutdown has begun
    var releaser = try std.Thread.spawn(.{}, release, .{&gate});
    ob.deinit();
    releaser.join();
    try std.testing.expectEqual(@as(usize, 1), rec.count());
    try std.testing.expectEqualStrings("in hand", rec.get(0).subject);
}

fn release(gate: *Io.Semaphore) void {
    std.testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
    gate.post(std.testing.io);
}

test "a queue that was never started frees what is in it" {
    var rec: Recorder = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    defer rec.deinit();
    var ob = try Outbox.init(std.testing.allocator, std.testing.io, rec.deliverer(), 4);
    ob.enqueue(sample(.confirm, "waits"));
    ob.deinit();
    try std.testing.expectEqual(@as(usize, 0), rec.count());
}
