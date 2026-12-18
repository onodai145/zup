//! Listen-address policy: zup trusts X-Forwarded-* from its peer, so it may
//! only bind to a loopback address (nginx sits in front).
const std = @import("std");
const Io = std.Io;

pub const Error = error{NotLoopback};

/// Parses `host` (an IP literal, optionally bracketed as in `[::1]`, or the
/// name `localhost`) and returns the address to bind, or error.NotLoopback.
/// Pure: no name resolution, so a host that is not a literal is rejected.
pub fn loopbackAddress(host: []const u8, port: u16) Error!Io.net.IpAddress {
    var text = host;
    if (text.len >= 2 and text[0] == '[' and text[text.len - 1] == ']') text = text[1 .. text.len - 1];
    if (std.mem.eql(u8, text, "localhost")) text = "127.0.0.1";
    const addr = Io.net.IpAddress.parse(text, port) catch return error.NotLoopback;
    const ok = switch (addr) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| std.mem.allEqual(u8, a.bytes[0..15], 0) and a.bytes[15] == 1,
    };
    if (!ok) return error.NotLoopback;
    return addr;
}

test "loopback listen addresses are accepted" {
    for ([_][]const u8{ "127.0.0.1", "127.1.2.3", "localhost", "[::1]", "::1" }) |h| {
        _ = loopbackAddress(h, 8080) catch |err| {
            std.debug.print("rejected {s}: {s}\n", .{ h, @errorName(err) });
            return err;
        };
    }
    const a = try loopbackAddress("[::1]", 8080);
    try std.testing.expectEqual(@as(u16, 8080), a.getPort());
    const l = try loopbackAddress("localhost", 9);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, l.ip4.bytes);
}

test "everything else is rejected" {
    for ([_][]const u8{ "0.0.0.0", "::", "[::]", "192.168.1.5", "example.com", "", "[", "[::1", "::1]", "128.0.0.1", "::ffff:127.0.0.1" }) |h| {
        try std.testing.expectError(error.NotLoopback, loopbackAddress(h, 8080));
    }
}
