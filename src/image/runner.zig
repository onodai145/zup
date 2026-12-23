//! The server's side of the image worker (3a spec, section 5.1 and 5.3): starts one worker process for one
//! picture, gives it the file as standard input, reads at most `protocol.max_output` bytes back within a
//! deadline, and says what came of it. Knows nothing of images and links no C library.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const protocol = @import("protocol.zig");

const log = std.log.scoped(.thumbnail);

/// Why there is no thumbnail (the reasons of the log line, spec 5.5).
/// `spawn` and `io` are about the server (it could not start the worker, or could not read or wait for it), the others
/// are about what the worker did.
pub const Failure = enum { spawn, exit, signal, timeout, too_large, bad_output, io };

pub const Outcome = union(enum) {
    /// The thumbnail, owned by the caller (`gpa.free`).
    thumbnail: []u8,
    /// Every worker was busy for the whole wait.
    busy,
    failed: Failure,
};

/// What the worker is given as its standard input.
pub const Input = union(enum) {
    /// A file open for reading, at its start: the worker reads the file itself, the server copies nothing. The
    /// worker's standard input is this very file description, so whoever looked at the file first used `pread`.
    file: Io.File,
    /// A few bytes (the start-up check).
    bytes: []const u8,
};

pub const Options = struct {
    /// The worker: `argv[0]` is run as it is, never searched on `PATH`.
    argv: []const []const u8,
    /// How many may run at the same time.
    workers: u32,
    deadline_ms: u32 = 15_000,
    wait_ms: u32 = 5_000,
};

pub const Runner = struct {
    io: Io,
    opts: Options,
    slots: Io.Semaphore,

    pub fn init(io: Io, opts: Options) Runner {
        return .{ .io = io, .opts = opts, .slots = .{ .permits = opts.workers } };
    }

    /// Runs the worker on `input`.
    pub fn run(self: *Runner, gpa: Allocator, input: Input) Outcome {
        const io = self.io;
        self.slots.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(self.opts.wait_ms), .clock = .awake } }) catch return .busy;
        defer self.slots.post(io);

        // Nothing of the server's environment goes to the worker: no database password, no key.
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        var child = std.process.spawn(io, .{
            .argv = self.opts.argv,
            .environ_map = &env,
            .stdin = switch (input) {
                .file => |f| .{ .file = f },
                .bytes => .pipe,
            },
            .stdout = .pipe,
            .stderr = .inherit,
        }) catch return .{ .failed = .spawn };

        var watch: Watchdog = .{ .pid = child.id.? };
        // Nothing else would end a worker that hangs, so there is no run without a watchdog.
        var timer = io.concurrent(Watchdog.run, .{ &watch, io, self.opts.deadline_ms }) catch {
            // `kill` sends SIGTERM and waits without a limit, and nothing watches: make sure of it.
            std.posix.kill(watch.pid, .KILL) catch {};
            child.kill(io);
            return .{ .failed = .spawn };
        };
        // The watchdog stays until the worker is reaped: one that closes its output and then hangs is
        // killed too.
        defer timer.cancel(io);

        if (input == .bytes) {
            // A worker that ended before it read it all makes this fail: its reply tells why.
            child.stdin.?.writeStreamingAll(io, input.bytes) catch {};
            child.stdin.?.close(io);
            child.stdin = null;
        }

        const reply = read: {
            var buf: [4096]u8 = undefined;
            var reader = child.stdout.?.readerStreaming(io, &buf);
            break :read reader.interface.allocRemaining(gpa, .limited(5 + protocol.max_output));
        };

        if (reply) |bytes| {
            defer gpa.free(bytes);
            // Not cancellable: a cancelled `wait` lets go of the child without reaping it, and what is left is a
            // zombie, or a worker nobody watches. The watchdog bounds the wait.
            const protect = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protect);
            const term = child.wait(io) catch {
                watch.reaped(io);
                return .{ .failed = .io };
            };
            watch.reaped(io);
            return classify(gpa, term, bytes, watch.fired);
        } else |err| {
            child.kill(io);
            watch.reaped(io);
            return .{ .failed = if (err == error.StreamTooLong) .too_large else .io };
        }
    }
};

/// Kills the worker when the deadline passes, unless it has been reaped by then: a process number that is
/// free may be given to another process, so nobody is killed by a number that is no longer the worker's.
const Watchdog = struct {
    pid: std.posix.pid_t,
    mutex: Io.Mutex = .init,
    done: bool = false,
    fired: bool = false,

    fn run(self: *Watchdog, io: Io, ms: u32) void {
        io.sleep(.fromMilliseconds(ms), .awake) catch return; // cancelled: the worker ended in time
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.done) return;
        self.fired = true;
        std.posix.kill(self.pid, .KILL) catch {};
    }

    /// Called once the worker has been waited for.
    fn reaped(self: *Watchdog, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.done = true;
    }
};

fn classify(gpa: Allocator, term: std.process.Child.Term, bytes: []const u8, timed_out: bool) Outcome {
    switch (term) {
        .signal => return .{ .failed = if (timed_out) .timeout else .signal },
        .exited => |code| if (code != 0) return .{ .failed = .exit },
        else => return .{ .failed = .exit },
    }
    if (bytes.len < 5 or bytes[0] != @backingInt(protocol.Status.ok)) return .{ .failed = .bad_output };
    const len = std.mem.readInt(u32, bytes[1..5], .big);
    // The length it says must be the length there is, and a thumbnail is never empty.
    if (len == 0 or len != bytes.len - 5) return .{ .failed = .bad_output };
    if (len > protocol.max_output) return .{ .failed = .too_large };
    const copy = gpa.dupe(u8, bytes[5..]) catch return .{ .failed = .bad_output };
    return .{ .thumbnail = copy };
}

// ---- tests (a shell script plays the worker) ------------------------------------------------------------

const testing = std.testing;

fn fakeRun(script: []const u8, input_text: []const u8, opts_in: ?Options) !Outcome {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "in", .data = input_text });
    const f = try tmp.dir.openFile(testing.io, "in", .{});
    defer f.close(testing.io);
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    var runner = Runner.init(testing.io, opts_in orelse .{ .argv = &argv, .workers = 2, .deadline_ms = 3000 });
    if (opts_in == null) runner.opts.argv = &argv;
    return runner.run(testing.allocator, .{ .file = f });
}

fn expectThumb(want: []const u8, got: Outcome) !void {
    switch (got) {
        .thumbnail => |t| {
            defer testing.allocator.free(t);
            try testing.expectEqualStrings(want, t);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "a worker that answers: its thumbnail comes back" {
    try expectThumb("abc", try fakeRun("printf '\\000\\000\\000\\000\\003abc'", "", null));
}

test "the file is the worker's standard input" {
    try expectThumb("hello", try fakeRun("printf '\\000\\000\\000\\000\\005'; cat", "hello", null));
}

test "the worker's environment is empty" {
    // HOME and PATH are in the server's environment: a worker that sees either is a leak.
    const script = "[ -z \"${HOME+x}\" ] && [ -z \"${ZUP_PROBE_ENV+x}\" ] && printf '\\000\\000\\000\\000\\002ok'";
    try expectThumb("ok", try fakeRun(script, "", null));
}

test "an exit with a code, a signal, a deadline, too much output and a lying length are told apart" {
    try testing.expectEqual(Outcome{ .failed = .exit }, try fakeRun("printf '\\001\\000\\000\\000\\000'; exit 1", "", null));
    try testing.expectEqual(Outcome{ .failed = .signal }, try fakeRun("kill -SEGV $$", "", null));
    try testing.expectEqual(Outcome{ .failed = .too_large }, try fakeRun("head -c 300000 /dev/zero", "", null));
    try testing.expectEqual(Outcome{ .failed = .bad_output }, try fakeRun("printf '\\000\\000\\000\\000\\010abc'", "", null));
    try testing.expectEqual(Outcome{ .failed = .bad_output }, try fakeRun("printf '\\000\\000\\000\\000\\000'", "", null));
    try testing.expectEqual(Outcome{ .failed = .bad_output }, try fakeRun("printf ''", "", null));
    try testing.expectEqual(Outcome{ .failed = .bad_output }, try fakeRun("printf '\\001\\000\\000\\000\\001x'", "", null));
}

test "a worker that does not end is killed at the deadline" {
    // `exec`: the shell itself must be the process that is killed. A shell that runs `sleep` as a child (dash
    // does; bash execs the last command) leaves a grandchild holding the output open after the kill.
    const argv = [_][]const u8{ "/bin/sh", "-c", "exec sleep 30" };
    const t0 = std.Io.Clock.awake.now(testing.io);
    const got = try fakeRun("", "", .{ .argv = &argv, .workers = 1, .deadline_ms = 200 });
    try testing.expectEqual(Outcome{ .failed = .timeout }, got);
    try testing.expect(t0.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 5000);
}

test "a worker that closes its output and then hangs is killed too" {
    const argv = [_][]const u8{ "/bin/sh", "-c", "exec >&-; exec sleep 30" };
    const t0 = std.Io.Clock.awake.now(testing.io);
    const got = try fakeRun("", "", .{ .argv = &argv, .workers = 1, .deadline_ms = 200 });
    // Its output ended without a reply: that is what is reported, however it was ended.
    try testing.expect(got == .failed);
    try testing.expect(t0.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 5000);
}

test "bytes are given on standard input, and a worker that ignores them does not matter" {
    const argv = [_][]const u8{ "/bin/sh", "-c", "printf '\\000\\000\\000\\000\\005'; cat" };
    var runner = Runner.init(testing.io, .{ .argv = &argv, .workers = 1, .deadline_ms = 3000 });
    try expectThumb("hello", runner.run(testing.allocator, .{ .bytes = "hello" }));
    const quiet = [_][]const u8{ "/bin/sh", "-c", "printf '\\000\\000\\000\\000\\001x'" };
    var runner2 = Runner.init(testing.io, .{ .argv = &quiet, .workers = 1, .deadline_ms = 3000 });
    const big = try testing.allocator.alloc(u8, 1 << 20); // more than a pipe holds: the worker never reads it
    defer testing.allocator.free(big);
    @memset(big, 7);
    try expectThumb("x", runner2.run(testing.allocator, .{ .bytes = big }));
}

test "a program that cannot be started is a spawn failure" {
    const argv = [_][]const u8{"/nonexistent/zup-worker"};
    try testing.expectEqual(Outcome{ .failed = .spawn }, try fakeRun("", "", .{ .argv = &argv, .workers = 1 }));
}

test "when every slot is taken the caller waits, then is told it is busy" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "in", .data = "" });
    const f = try tmp.dir.openFile(testing.io, "in", .{});
    defer f.close(testing.io);
    const argv = [_][]const u8{ "/bin/sh", "-c", "sleep 1; printf '\\000\\000\\000\\000\\001x'" };
    var runner = Runner.init(testing.io, .{ .argv = &argv, .workers = 1, .deadline_ms = 5000, .wait_ms = 100 });
    var first = try testing.io.concurrent(Runner.run, .{ &runner, testing.allocator, Input{ .file = f } });
    try testing.io.sleep(.fromMilliseconds(300), .awake);
    try testing.expectEqual(Outcome.busy, runner.run(testing.allocator, .{ .file = f }));
    try expectThumb("x", first.await(testing.io));
}

test "a caller that is cancelled while it waits for the worker ends and reaps it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "in", .data = "" });
    const f = try tmp.dir.openFile(testing.io, "in", .{});
    defer f.close(testing.io);
    // `exec >&-` closes the output at once, so the caller is left waiting for the process itself.
    const script = try std.fmt.allocPrint(testing.allocator, "echo $$ > .zig-cache/tmp/{s}/pid; exec >&-; exec sleep 29", .{tmp.sub_path});
    defer testing.allocator.free(script);
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    var runner = Runner.init(testing.io, .{ .argv = &argv, .workers = 1, .deadline_ms = 1500 });
    var call = try testing.io.concurrent(Runner.run, .{ &runner, testing.allocator, Input{ .file = f } });
    try testing.io.sleep(.fromMilliseconds(500), .awake);
    try testing.expect(call.cancel(testing.io) == .failed);
    var buf: [32]u8 = undefined;
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, try tmp.dir.readFile(testing.io, "pid", &buf), "\n"), 10);
    // Reaped: the number names nothing any more. A worker left running, or left as a zombie, would still be there.
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
}

test "a caller that is cancelled while it reads the reply is told it was an I/O matter, not a bad picture" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "in", .data = "" });
    const f = try tmp.dir.openFile(testing.io, "in", .{});
    defer f.close(testing.io);
    const argv = [_][]const u8{ "/bin/sh", "-c", "exec sleep 29" };
    var runner = Runner.init(testing.io, .{ .argv = &argv, .workers = 1, .deadline_ms = 5000 });
    var call = try testing.io.concurrent(Runner.run, .{ &runner, testing.allocator, Input{ .file = f } });
    try testing.io.sleep(.fromMilliseconds(400), .awake);
    try testing.expectEqual(Outcome{ .failed = .io }, call.cancel(testing.io));
}
