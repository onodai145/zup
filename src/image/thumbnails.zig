//! The thumbnails of the web UI (3a spec, sections 4.1 and 4.2): the stored one, or one made by the image worker
//! now, or the word that there is none. Knows nothing of HTTP or of the database: the caller has already
//! checked that the upload is the user's.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const names = @import("../names.zig");
const runner = @import("runner.zig");
const storage = @import("../storage.zig");
const storage_path = @import("../storage_path.zig");

const log = std.log.scoped(.thumbnail);

/// What a stored thumbnail may be, and so what `Content-Type` is sent (decided by the bytes, not the name).
pub const Kind = enum {
    jpeg,
    png,

    pub fn mime(self: Kind) []const u8 {
        return switch (self) {
            .jpeg => "image/jpeg",
            .png => "image/png",
        };
    }
};

const jpeg_magic = "\xff\xd8\xff";
const png_magic = "\x89PNG\r\n\x1a\n";

pub fn kindOf(bytes: []const u8) ?Kind {
    if (std.mem.startsWith(u8, bytes, jpeg_magic)) return .jpeg;
    if (std.mem.startsWith(u8, bytes, png_magic)) return .png;
    return null;
}

/// What the worker can be given: JPEG, PNG and GIF, by the first bytes.
fn isPicture(head: []const u8) bool {
    return kindOf(head) != null or std.mem.startsWith(u8, head, "GIF87a") or std.mem.startsWith(u8, head, "GIF89a");
}

pub const Thumbnail = struct {
    kind: Kind,
    /// Owned by the caller (`gpa.free`).
    bytes: []u8,
};

pub const Result = union(enum) {
    thumbnail: Thumbnail,
    /// There is none, and none is made now: the caller sends the original instead.
    original,
};

/// A thumbnail PHP made may be as large as a picture; ours are under 128 KiB.
const max_stored = 1 << 20;
/// How many times a request looks again after waiting for another request that makes the same thumbnail.
const max_rounds = 3;

pub const default_memory = 4096;

pub const Service = struct {
    gpa: Allocator,
    io: Io,
    /// STORAGE_PATH.
    root: Io.Dir,
    runner: *runner.Runner,
    mutex: Io.Mutex = .init,
    /// Broadcast whenever a thumbnail has been made, or has failed.
    finished: Io.Condition = .init,
    /// `user/name` of the thumbnails being made now.
    making: std.StringHashMapUnmanaged(void) = .empty,
    /// `user/name` of the pictures the worker could not do anything with, and the same in the order they came in.
    failed: std.StringHashMapUnmanaged(void) = .empty,
    order: []?[]u8,
    next: usize = 0,
    /// Whether the last thumbnail that was made could not be stored: told once, not for every picture.
    store_failing: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: Allocator, io: Io, root: Io.Dir, worker: *runner.Runner, memory: usize) Allocator.Error!Service {
        const order = try gpa.alloc(?[]u8, memory);
        @memset(order, null);
        return .{ .gpa = gpa, .io = io, .root = root, .runner = worker, .order = order };
    }

    pub fn deinit(self: *Service) void {
        for (self.order) |k| if (k) |key| self.gpa.free(key);
        self.gpa.free(self.order);
        self.failed.deinit(self.gpa);
        // Nobody is making anything when the server has stopped.
        self.making.deinit(self.gpa);
    }

    /// The thumbnail of upload `upload_id` of `user_id`, which is the file `name` (valid, and the user's: the caller
    /// checked). Never fails: whatever goes wrong is the word `original`.
    pub fn get(self: *Service, gpa: Allocator, user_id: u64, upload_id: u64, name: []const u8) Result {
        var rel_buf: [160]u8 = undefined;
        const rel = storage_path.thumbnailPath(&rel_buf, user_id, name) catch return .original;
        var key_buf: [24 + names.max_name_len]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{d}/{s}", .{ user_id, name }) catch return .original;

        var waited = false;
        var round: usize = 0;
        while (round < max_rounds) : (round += 1) {
            if (self.stored(gpa, rel)) |t| return .{ .thumbnail = t };

            self.mutex.lockUncancelable(self.io);
            if (self.failed.contains(key)) {
                self.mutex.unlock(self.io);
                return .original;
            }
            if (self.making.contains(key)) {
                // The same picture is being done: wait for it, then look at what it left.
                while (self.making.contains(key)) self.finished.waitUncancelable(self.io, &self.mutex);
                self.mutex.unlock(self.io);
                waited = true;
                continue;
            }
            if (waited) {
                // What the other request did left nothing (it could not store it, or no worker was free): one
                // request tries per round of views, not one after another.
                self.mutex.unlock(self.io);
                return .original;
            }
            const mine = self.gpa.dupe(u8, key) catch {
                self.mutex.unlock(self.io);
                return .original;
            };
            self.making.put(self.gpa, mine, {}) catch {
                self.gpa.free(mine);
                self.mutex.unlock(self.io);
                return .original;
            };
            self.mutex.unlock(self.io);

            const made = self.make(gpa, user_id, upload_id, name, rel);

            self.mutex.lockUncancelable(self.io);
            if (self.making.fetchRemove(key)) |kv| self.gpa.free(kv.key);
            if (made == .fail) self.remember(key);
            self.finished.broadcast(self.io);
            self.mutex.unlock(self.io);
            return switch (made) {
                .ok => |t| .{ .thumbnail = t },
                .fail, .skip => .original,
            };
        }
        return .original;
    }

    /// The stored thumbnail, when there is one that is a JPEG or a PNG.
    fn stored(self: *Service, gpa: Allocator, rel: []const u8) ?Thumbnail {
        const bytes = self.root.readFileAlloc(self.io, rel, gpa, .limited(max_stored)) catch return null;
        const kind = kindOf(bytes) orelse {
            gpa.free(bytes);
            return null;
        };
        return .{ .kind = kind, .bytes = bytes };
    }

    const Made = union(enum) {
        ok: Thumbnail,
        /// The picture is no good: do not try it again.
        fail,
        /// Nothing was done, or nothing that says anything about the picture: try again another time.
        skip,
    };

    fn make(self: *Service, gpa: Allocator, user_id: u64, upload_id: u64, name: []const u8, rel: []const u8) Made {
        var orig_buf: [160]u8 = undefined;
        const orig = storage_path.relativePath(&orig_buf, user_id, name) catch return .skip;
        const file = self.root.openFile(self.io, orig, .{}) catch return .skip;
        defer file.close(self.io);
        // Read at an offset: the worker's standard input is this file, and starts where the file is at.
        var head: [8]u8 = undefined;
        const n = file.readPositionalAll(self.io, &head, 0) catch return .skip;
        if (!isPicture(head[0..n])) return .skip;

        switch (self.runner.run(gpa, .{ .file = file })) {
            .busy => return .skip,
            .failed => |why| {
                log.warn("thumbnail: worker failed for user {d} image {d}: {s}", .{ user_id, upload_id, @tagName(why) });
                // Not being able to start it, or to talk to it, says nothing of the picture.
                return if (why == .spawn or why == .io) .skip else .fail;
            },
            .thumbnail => |bytes| {
                const kind = kindOf(bytes) orelse {
                    gpa.free(bytes);
                    log.warn("thumbnail: worker failed for user {d} image {d}: not_a_picture", .{ user_id, upload_id });
                    return .fail;
                };
                if (self.store(bytes, rel)) {
                    if (self.store_failing.swap(false, .monotonic)) log.info("thumbnail: storing thumbnails works again", .{});
                } else |err| {
                    // Told once: with a disk that stays full every picture of every list view would say it.
                    if (!self.store_failing.swap(true, .monotonic)) log.warn("thumbnail: could not store the thumbnail of user {d} image {d}: {s} (not told again until it works)", .{ user_id, upload_id, @errorName(err) });
                }
                log.debug("thumbnail: user {d} image {d}: created", .{ user_id, upload_id });
                return .{ .ok = .{ .kind = kind, .bytes = bytes } };
            },
        }
    }

    /// Written to a temporary file and renamed, so that nobody reads half of it.
    fn store(self: *Service, bytes: []const u8, rel: []const u8) !void {
        try self.root.createDirPath(self.io, storage.tmp_dir);
        var tmp_buf: [storage.tmp_dir.len + 1 + 16]u8 = undefined;
        const tmp = storage.tempName(self.io, &tmp_buf);
        // A write that fails halfway (a full disk) leaves what fitted: it would stay until the next start.
        self.root.writeFile(self.io, .{ .sub_path = tmp, .data = bytes }) catch |err| {
            storage.discard(self.io, self.root, tmp);
            return err;
        };
        storage.place(self.io, self.root, tmp, rel) catch |err| {
            storage.discard(self.io, self.root, tmp);
            return err;
        };
    }

    /// With the mutex held. The oldest is forgotten when the memory is full.
    fn remember(self: *Service, key: []const u8) void {
        if (self.order.len == 0) return;
        const mine = self.gpa.dupe(u8, key) catch return;
        if (self.order[self.next]) |old| {
            _ = self.failed.remove(old);
            self.gpa.free(old);
        }
        self.failed.put(self.gpa, mine, {}) catch {
            self.gpa.free(mine);
            self.order[self.next] = null;
            return;
        };
        self.order[self.next] = mine;
        self.next = (self.next + 1) % self.order.len;
    }
};

// ---- tests (a shell script plays the worker) ------------------------------------------------------------------------

const testing = std.testing;

/// What a worker says for a 4-byte thumbnail that starts like a JPEG.
const jpeg_reply = "printf '\\000\\000\\000\\000\\004\\377\\330\\377\\340'";

const Fx = struct {
    tmp: testing.TmpDir,
    runner: runner.Runner,
    svc: Service,
    script: []u8,

    /// A user 1 with the pictures of `files` (name, content) and a worker that runs `script`. `{d}` in it is the
    /// directory of the test, where `runs` collects a line per run.
    fn init(fx: *Fx, script: []const u8, files: []const [2][]const u8, workers: u32, memory: usize) !void {
        fx.tmp = testing.tmpDir(.{});
        for (files) |f| {
            var buf: [160]u8 = undefined;
            const rel = try storage_path.relativePath(&buf, 1, f[0]);
            try fx.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(rel).?);
            try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = f[1] });
        }
        const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{fx.tmp.sub_path});
        defer testing.allocator.free(dir);
        fx.script = try std.mem.replaceOwned(u8, testing.allocator, script, "{d}", dir);
        // The argv slice lives as long as the fixture does.
        const argv = try testing.allocator.alloc([]const u8, 3);
        argv[0] = "/bin/sh";
        argv[1] = "-c";
        argv[2] = fx.script;
        fx.runner = runner.Runner.init(testing.io, .{ .argv = argv, .workers = workers, .deadline_ms = 5000, .wait_ms = 200 });
        fx.svc = try Service.init(testing.allocator, testing.io, fx.tmp.dir, &fx.runner, memory);
    }

    fn deinit(fx: *Fx) void {
        fx.svc.deinit();
        testing.allocator.free(fx.runner.opts.argv);
        testing.allocator.free(fx.script);
        fx.tmp.cleanup();
    }

    fn runs(fx: *Fx) usize {
        var buf: [4096]u8 = undefined;
        const text = fx.tmp.dir.readFile(testing.io, "runs", &buf) catch return 0;
        return std.mem.count(u8, text, "\n");
    }

    fn thumbnailExists(fx: *Fx, name: []const u8) bool {
        var buf: [160]u8 = undefined;
        return storage.exists(testing.io, fx.tmp.dir, storage_path.thumbnailPath(&buf, 1, name) catch unreachable);
    }
};

const a_jpeg = "\xff\xd8\xff\xe0 some jpeg";
const counting = "echo x >> {d}/runs; " ++ jpeg_reply;

test "kindOf: the first bytes decide, not the name" {
    try testing.expectEqual(@as(?Kind, .jpeg), kindOf("\xff\xd8\xff\xe0"));
    try testing.expectEqual(@as(?Kind, .png), kindOf("\x89PNG\r\n\x1a\nxx"));
    try testing.expectEqual(@as(?Kind, null), kindOf("GIF89a"));
    try testing.expectEqual(@as(?Kind, null), kindOf("\xff\xd8"));
    try testing.expectEqual(@as(?Kind, null), kindOf(""));
}

test "a stored thumbnail is returned and the worker is not run" {
    var fx: Fx = undefined;
    try fx.init(counting, &.{.{ "a.png", a_jpeg }}, 1, 8);
    defer fx.deinit();
    var buf: [160]u8 = undefined;
    const rel = try storage_path.thumbnailPath(&buf, 1, "a.png");
    try fx.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(rel).?);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = "\x89PNG\r\n\x1a\nstored" });
    const got = fx.svc.get(testing.allocator, 1, 5, "a.png");
    defer testing.allocator.free(got.thumbnail.bytes);
    try testing.expectEqual(Kind.png, got.thumbnail.kind);
    try testing.expectEqualStrings("\x89PNG\r\n\x1a\nstored", got.thumbnail.bytes);
    try testing.expectEqual(@as(usize, 0), fx.runs());
}

test "the first request makes the thumbnail and stores it, the second reads what is stored" {
    var fx: Fx = undefined;
    try fx.init(counting, &.{.{ "a.png", "GIF89a....." }}, 1, 8);
    defer fx.deinit();
    const first = fx.svc.get(testing.allocator, 1, 5, "a.png");
    defer testing.allocator.free(first.thumbnail.bytes);
    try testing.expectEqual(Kind.jpeg, first.thumbnail.kind);
    try testing.expectEqualStrings("\xff\xd8\xff\xe0", first.thumbnail.bytes);
    try testing.expect(fx.thumbnailExists("a.png"));
    const second = fx.svc.get(testing.allocator, 1, 5, "a.png");
    defer testing.allocator.free(second.thumbnail.bytes);
    try testing.expectEqualStrings("\xff\xd8\xff\xe0", second.thumbnail.bytes);
    try testing.expectEqual(@as(usize, 1), fx.runs());
    // Nothing is left in tmp/.
    var d = try fx.tmp.dir.openDir(testing.io, "tmp", .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    try testing.expect((try it.next(testing.io)) == null);
}

test "the worker is given the whole file, although its first bytes were looked at" {
    var fx: Fx = undefined;
    try fx.init("cat > {d}/seen; " ++ jpeg_reply, &.{.{ "a.png", "GIF89a-and-the-rest" }}, 1, 8);
    defer fx.deinit();
    const got = fx.svc.get(testing.allocator, 1, 5, "a.png");
    defer testing.allocator.free(got.thumbnail.bytes);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("GIF89a-and-the-rest", try fx.tmp.dir.readFile(testing.io, "seen", &buf));
}

test "a picture the worker cannot do is remembered: the next request does not run it" {
    var fx: Fx = undefined;
    try fx.init("echo x >> {d}/runs; exit 1", &.{.{ "a.png", "GIF89a....." }}, 1, 8);
    defer fx.deinit();
    try testing.expectEqual(Result.original, fx.svc.get(testing.allocator, 1, 5, "a.png"));
    try testing.expectEqual(Result.original, fx.svc.get(testing.allocator, 1, 5, "a.png"));
    try testing.expectEqual(@as(usize, 1), fx.runs());
    try testing.expect(!fx.thumbnailExists("a.png"));
}

test "a reply that is not a JPEG or a PNG is a failure too, and nothing is stored" {
    var fx: Fx = undefined;
    try fx.init("echo x >> {d}/runs; printf '\\000\\000\\000\\000\\003abc'", &.{.{ "a.png", "GIF89a....." }}, 1, 8);
    defer fx.deinit();
    try testing.expectEqual(Result.original, fx.svc.get(testing.allocator, 1, 5, "a.png"));
    try testing.expectEqual(Result.original, fx.svc.get(testing.allocator, 1, 5, "a.png"));
    try testing.expectEqual(@as(usize, 1), fx.runs());
    try testing.expect(!fx.thumbnailExists("a.png"));
}

test "a file that is not a picture never reaches the worker, and is not remembered" {
    var fx: Fx = undefined;
    try fx.init(counting, &.{ .{ "a.webp", "RIFF....WEBP" }, .{ "b.txt", "hello" } }, 1, 8);
    defer fx.deinit();
    try testing.expectEqual(Result.original, fx.svc.get(testing.allocator, 1, 5, "a.webp"));
    try testing.expectEqual(Result.original, fx.svc.get(testing.allocator, 1, 6, "b.txt"));
    try testing.expectEqual(@as(usize, 0), fx.runs());
    try testing.expectEqual(@as(usize, 0), fx.svc.failed.count());
}

test "a file that is gone is the original, which says 404 itself" {
    var fx: Fx = undefined;
    try fx.init(counting, &.{}, 1, 8);
    defer fx.deinit();
    try testing.expectEqual(Result.original, fx.svc.get(testing.allocator, 1, 5, "gone.png"));
    try testing.expectEqual(@as(usize, 0), fx.runs());
}

test "when every worker is busy the answer is the original, and the picture is not remembered" {
    var fx: Fx = undefined;
    try fx.init("sleep 1; " ++ jpeg_reply, &.{ .{ "a.png", "GIF89a....." }, .{ "b.png", "GIF89a....." } }, 1, 8);
    defer fx.deinit();
    var first = try testing.io.concurrent(Service.get, .{ &fx.svc, testing.allocator, @as(u64, 1), @as(u64, 5), @as(([]const u8), "a.png") });
    try testing.io.sleep(.fromMilliseconds(300), .awake);
    try testing.expectEqual(Result.original, fx.svc.get(testing.allocator, 1, 6, "b.png"));
    try testing.expectEqual(@as(usize, 0), fx.svc.failed.count());
    testing.allocator.free(first.await(testing.io).thumbnail.bytes);
}

test "a worker that cannot be started says nothing of the picture" {
    var fx: Fx = undefined;
    try fx.init(counting, &.{.{ "a.png", "GIF89a....." }}, 1, 8);
    defer fx.deinit();
    testing.allocator.free(fx.runner.opts.argv);
    const argv = try testing.allocator.alloc([]const u8, 1);
    argv[0] = "/nonexistent/zup-worker";
    fx.runner.opts.argv = argv;
    try testing.expectEqual(Result.original, fx.svc.get(testing.allocator, 1, 5, "a.png"));
    try testing.expectEqual(@as(usize, 0), fx.svc.failed.count());
}

test "requests for one picture at the same time run one worker" {
    var fx: Fx = undefined;
    try fx.init("echo x >> {d}/runs; sleep 1; " ++ jpeg_reply, &.{.{ "a.png", "GIF89a....." }}, 2, 8);
    defer fx.deinit();
    var calls: [4]Io.Future(Result) = undefined;
    for (&calls) |*c| c.* = try testing.io.concurrent(Service.get, .{ &fx.svc, testing.allocator, @as(u64, 1), @as(u64, 5), @as(([]const u8), "a.png") });
    for (&calls) |*c| {
        const got = c.await(testing.io);
        try testing.expectEqualStrings("\xff\xd8\xff\xe0", got.thumbnail.bytes);
        testing.allocator.free(got.thumbnail.bytes);
    }
    try testing.expectEqual(@as(usize, 1), fx.runs());
}

test "the memory of failures forgets the oldest picture when it is full" {
    var fx: Fx = undefined;
    try fx.init("echo x >> {d}/runs; exit 1", &.{ .{ "a.png", "GIF89a" }, .{ "b.png", "GIF89a" }, .{ "c.png", "GIF89a" } }, 1, 2);
    defer fx.deinit();
    _ = fx.svc.get(testing.allocator, 1, 1, "a.png");
    _ = fx.svc.get(testing.allocator, 1, 2, "b.png");
    _ = fx.svc.get(testing.allocator, 1, 3, "c.png"); // a.png is forgotten
    try testing.expectEqual(@as(usize, 3), fx.runs());
    _ = fx.svc.get(testing.allocator, 1, 2, "b.png");
    _ = fx.svc.get(testing.allocator, 1, 3, "c.png");
    try testing.expectEqual(@as(usize, 3), fx.runs()); // still remembered
    _ = fx.svc.get(testing.allocator, 1, 1, "a.png");
    try testing.expectEqual(@as(usize, 4), fx.runs()); // tried again
    try testing.expectEqual(@as(usize, 2), fx.svc.failed.count());
}

test "a stored file that is neither JPEG nor PNG is replaced" {
    var fx: Fx = undefined;
    try fx.init(counting, &.{.{ "a.gif", "GIF89a....." }}, 1, 8);
    defer fx.deinit();
    var buf: [160]u8 = undefined;
    const rel = try storage_path.thumbnailPath(&buf, 1, "a.gif");
    try fx.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(rel).?);
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = "GIF89a made by PHP" });
    const got = fx.svc.get(testing.allocator, 1, 5, "a.gif");
    defer testing.allocator.free(got.thumbnail.bytes);
    try testing.expectEqual(Kind.jpeg, got.thumbnail.kind);
    try testing.expectEqual(@as(usize, 1), fx.runs());
}

test "a thumbnail that cannot be stored is still answered, and nothing is remembered against the picture" {
    var fx: Fx = undefined;
    try fx.init(counting, &.{.{ "a.png", "GIF89a....." }}, 1, 8);
    defer fx.deinit();
    // A file where the directory `thumbnails` should be: nothing can be stored below it.
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "thumbnails", .data = "in the way" });
    const got = fx.svc.get(testing.allocator, 1, 5, "a.png");
    defer testing.allocator.free(got.thumbnail.bytes);
    try testing.expectEqual(Kind.jpeg, got.thumbnail.kind);
    try testing.expectEqual(@as(usize, 0), fx.svc.failed.count());
    try testing.expectEqual(@as(usize, 1), fx.runs());
}

test "a thumbnail whose write fails halfway leaves nothing in tmp/" {
    // The worker says a 4000 byte JPEG; the file size limit of the process lets 1000 bytes of it be written, so the
    // write fails after it has begun (what a full disk does).
    var fx: Fx = undefined;
    try fx.init("printf '\\000\\000\\000\\017\\240\\377\\330\\377\\340'; head -c 3996 /dev/zero", &.{.{ "a.png", "GIF89a....." }}, 1, 8);
    defer fx.deinit();
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var old_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(.XFSZ, &ignore, &old_action);
    defer std.posix.sigaction(.XFSZ, &old_action, null);
    const old_limit = try std.posix.getrlimit(.FSIZE);
    try std.posix.setrlimit(.FSIZE, .{ .cur = 1000, .max = old_limit.max });
    const got = fx.svc.get(testing.allocator, 1, 5, "a.png");
    std.posix.setrlimit(.FSIZE, old_limit) catch {};
    defer testing.allocator.free(got.thumbnail.bytes);
    // Still answered, with what the worker made...
    try testing.expectEqual(@as(usize, 4000), got.thumbnail.bytes.len);
    try testing.expect(!fx.thumbnailExists("a.png"));
    // ...and nothing is left behind in tmp/.
    var dir = try fx.tmp.dir.openDir(testing.io, storage.tmp_dir, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    try testing.expect((try it.next(testing.io)) == null);
}

test "requests for one picture at the same time run one worker even when the thumbnail cannot be stored" {
    var fx: Fx = undefined;
    try fx.init("echo x >> {d}/runs; sleep 1; " ++ jpeg_reply, &.{.{ "a.png", "GIF89a....." }}, 2, 8);
    defer fx.deinit();
    // Nothing can be stored below a file: those who wait for the first request find nothing, and must not each run
    // the worker again.
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "thumbnails", .data = "in the way" });
    var calls: [3]Io.Future(Result) = undefined;
    for (&calls) |*c| c.* = try testing.io.concurrent(Service.get, .{ &fx.svc, testing.allocator, @as(u64, 1), @as(u64, 5), @as(([]const u8), "a.png") });
    var made: usize = 0;
    for (&calls) |*c| switch (c.await(testing.io)) {
        .thumbnail => |t| {
            made += 1;
            testing.allocator.free(t.bytes);
        },
        .original => {},
    };
    try testing.expectEqual(@as(usize, 1), made);
    try testing.expectEqual(@as(usize, 1), fx.runs());
}

test "a request that is cancelled while the worker works is not held against the picture" {
    var fx: Fx = undefined;
    try fx.init("exec sleep 29", &.{.{ "a.png", "GIF89a....." }}, 1, 8);
    defer fx.deinit();
    var call = try testing.io.concurrent(Service.get, .{ &fx.svc, testing.allocator, @as(u64, 1), @as(u64, 5), @as(([]const u8), "a.png") });
    try testing.io.sleep(.fromMilliseconds(400), .awake);
    try testing.expect(call.cancel(testing.io) == .original);
    // The worker was not asked a question about the picture: the next request may try it again.
    try testing.expectEqual(@as(usize, 0), fx.svc.failed.count());
}

test "a failing store is reported once, until storing works again" {
    var fx: Fx = undefined;
    try fx.init(counting, &.{ .{ "a.png", "GIF89a....." }, .{ "b.png", "GIF89a....." } }, 1, 8);
    defer fx.deinit();
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "thumbnails", .data = "in the way" });
    testing.allocator.free(fx.svc.get(testing.allocator, 1, 5, "a.png").thumbnail.bytes);
    try testing.expect(fx.svc.store_failing.load(.monotonic));
    try fx.tmp.dir.deleteFile(testing.io, "thumbnails");
    testing.allocator.free(fx.svc.get(testing.allocator, 1, 6, "b.png").thumbnail.bytes);
    try testing.expect(!fx.svc.store_failing.load(.monotonic));
}
