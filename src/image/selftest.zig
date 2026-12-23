//! The start-up check of the image worker (3a spec, section 5.4): a small picture of each kind goes through
//! the real worker. If any of them does not come back as a thumbnail, thumbnails stay off: a worker that
//! cannot do its work under its own sandbox (a system call the libraries need and the filter does not
//! allow, a library that is missing, a kernel without seccomp) is never used on a stranger's file.
const std = @import("std");
const Allocator = std.mem.Allocator;
const runner = @import("runner.zig");
const sandbox = @import("sandbox.zig");

/// False where the sandbox of the worker cannot be made (anything but Linux on x86_64 and aarch64).
pub const supported = sandbox.supported;

const Picture = struct {
    name: []const u8,
    data: []const u8,
    /// How the thumbnail starts: a JPEG for a JPEG, a PNG for a PNG and for a GIF.
    starts: []const u8,
};

const pictures = [_]Picture{
    .{ .name = "jpeg", .data = @embedFile("testdata/selftest.jpg"), .starts = "\xFF\xD8\xFF" },
    .{ .name = "png", .data = @embedFile("testdata/selftest.png"), .starts = "\x89PNG\r\n\x1A\n" },
    .{ .name = "gif", .data = @embedFile("testdata/selftest.gif"), .starts = "\x89PNG\r\n\x1A\n" },
};

/// What went wrong with the first picture that failed.
pub const Problem = struct {
    picture: []const u8,
    /// The worker's failure (`exit`, `signal`, ...), `busy`, or `wrong_type`.
    why: []const u8,
};

/// Null when all pictures came back as thumbnails of the right kind.
pub fn check(r: *runner.Runner, gpa: Allocator) ?Problem {
    for (pictures) |p| {
        switch (r.run(gpa, .{ .bytes = p.data })) {
            .thumbnail => |t| {
                defer gpa.free(t);
                if (!std.mem.startsWith(u8, t, p.starts)) return .{ .picture = p.name, .why = "wrong_type" };
            },
            .busy => return .{ .picture = p.name, .why = "busy" },
            .failed => |f| return .{ .picture = p.name, .why = @tagName(f) },
        }
    }
    return null;
}

const testing = std.testing;

test "a worker that answers with a thumbnail of the wrong kind is not trusted" {
    // A shell script that always answers "ok" with a 2 byte body.
    const argv = [_][]const u8{ "/bin/sh", "-c", "printf '\\000\\000\\000\\000\\002ab'" };
    var r = runner.Runner.init(testing.io, .{ .argv = &argv, .workers = 1, .deadline_ms = 3000 });
    const p = check(&r, testing.allocator).?;
    try testing.expectEqualStrings("jpeg", p.picture);
    try testing.expectEqualStrings("wrong_type", p.why);
}

test "a worker that dies is reported with the picture it died on" {
    const argv = [_][]const u8{ "/bin/sh", "-c", "kill -SYS $$" };
    var r = runner.Runner.init(testing.io, .{ .argv = &argv, .workers = 1, .deadline_ms = 3000 });
    const p = check(&r, testing.allocator).?;
    try testing.expectEqualStrings("jpeg", p.picture);
    try testing.expectEqualStrings("signal", p.why);
}
