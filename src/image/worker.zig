//! The image worker: reads one picture from standard input, writes a thumbnail to standard output, ends.
const std = @import("std");
const linux = std.os.linux;
const codec = @import("codec.zig");
const protocol = @import("protocol.zig");
const sandbox = @import("sandbox.zig");

const die = protocol.die;

var out_buf: [protocol.max_output]u8 = undefined;

/// Reads standard input to its end, at most `protocol.max_input` bytes; more is too much.
fn readInput(a: std.mem.Allocator) []u8 {
    const buf = a.alloc(u8, protocol.max_input + 1) catch die(.internal);
    var n: usize = 0;
    while (n < buf.len) {
        const r = linux.read(0, buf[n..].ptr, buf.len - n);
        switch (linux.errno(r)) {
            .SUCCESS => {
                if (r == 0) return buf[0..n];
                n += r;
            },
            .INTR => {},
            else => die(.internal),
        }
    }
    die(.too_large);
}

/// libjpeg-turbo looks for the CPU's SIMD support on its first use, and on arm64 it does that by opening
/// /proc/cpuinfo, which the sandbox does not allow. One picture of our own goes through it before the sandbox
/// is entered; the answer is remembered for the thread. The filter stays as narrow as it is.
fn warmUp(a: std.mem.Allocator) void {
    _ = codec.thumbnail(a, .jpeg, @embedFile("testdata/selftest.jpg"), &out_buf);
}

/// Confines the process before it reads anything, then does the one job. Never returns.
pub fn run() noreturn {
    const a = std.heap.page_allocator;
    warmUp(a);
    sandbox.enter();
    const input = readInput(a);
    const kind = codec.Kind.detect(input) orelse die(.bad_image);
    const len = codec.thumbnail(a, kind, input, &out_buf);
    if (!protocol.writeAll(1, &protocol.header(.ok, @intCast(len)))) linux.exit_group(1);
    if (!protocol.writeAll(1, out_buf[0..len])) linux.exit_group(1);
    linux.exit_group(0);
}
