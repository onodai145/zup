//! What the image worker and the server say to each other (3a spec, section 5.3), and the worker's way of
//! ending: a status byte on standard output, then the process ends at once (no libc `exit`, no atexit).
const std = @import("std");
const linux = std.os.linux;

/// The largest file the worker takes.
pub const max_input: usize = 32 * 1024 * 1024;
/// The largest reply the server accepts.
pub const max_output: usize = 128 * 1024;

/// The first byte of a reply. 0 is a thumbnail; the others say why there is none.
pub const Status = enum(u8) {
    ok = 0,
    bad_image = 1,
    too_large = 2,
    unsupported = 3,
    internal = 4,
    sandbox = 5,
};

/// Writes all of `bytes` to `fd`, with the raw system call: the worker never uses `std.Io`.
pub fn writeAll(fd: i32, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len > 0) {
        const r = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(r)) {
            .SUCCESS => rest = rest[r..],
            .INTR => {},
            else => return false,
        }
    }
    return true;
}

/// The reply header: a status byte and a 4 byte length, big endian.
pub fn header(status: Status, len: u32) [5]u8 {
    var h: [5]u8 = undefined;
    h[0] = @backingInt(status);
    std.mem.writeInt(u32, h[1..5], len, .big);
    return h;
}

pub fn die(status: Status) noreturn {
    _ = writeAll(1, &header(status, 0));
    linux.exit_group(1);
}
