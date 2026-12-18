//! Listen address. See docs/superpowers/specs/2026-12-18-zup-docker-design.md
//! section 4.1: any IP literal is allowed, a non-loopback one is only warned about.
const std = @import("std");
const Io = std.Io;

pub const Error = error{InvalidListenAddress};

/// Parses `host` (an IP literal, optionally bracketed as in `[::1]`, or the
/// name `localhost`) and returns the address to bind.
/// Pure: no name resolution, so a host that is not a literal is rejected.
pub fn parse(host: []const u8, port: u16) Error!Io.net.IpAddress {
    var text = host;
    if (text.len >= 2 and text[0] == '[' and text[text.len - 1] == ']') text = text[1 .. text.len - 1];
    if (std.mem.eql(u8, text, "localhost")) text = "127.0.0.1";
    return Io.net.IpAddress.parse(text, port) catch return error.InvalidListenAddress;
}

pub fn isLoopback(addr: Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| std.mem.allEqual(u8, a.bytes[0..15], 0) and a.bytes[15] == 1,
    };
}

test "listen addresses are parsed" {
    for ([_][]const u8{ "127.0.0.1", "127.1.2.3", "localhost", "[::1]", "::1", "0.0.0.0", "::", "[::]", "192.168.1.5" }) |h| {
        _ = parse(h, 8080) catch |err| {
            std.debug.print("rejected {s}: {s}\n", .{ h, @errorName(err) });
            return err;
        };
    }
    const a = try parse("[::1]", 8080);
    try std.testing.expectEqual(@as(u16, 8080), a.getPort());
    const l = try parse("localhost", 9);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, l.ip4.bytes);
}

test "names and malformed hosts are rejected" {
    for ([_][]const u8{ "example.com", "", "[", "[::1", "::1]", "1.2.3", "999.0.0.1" }) |h| {
        try std.testing.expectError(error.InvalidListenAddress, parse(h, 8080));
    }
}

test "loopback detection" {
    for ([_][]const u8{ "127.0.0.1", "127.1.2.3", "localhost", "[::1]" }) |h| {
        try std.testing.expect(isLoopback(try parse(h, 1)));
    }
    for ([_][]const u8{ "0.0.0.0", "::", "192.168.1.5", "128.0.0.1", "::ffff:127.0.0.1", "::2" }) |h| {
        try std.testing.expect(!isLoopback(try parse(h, 1)));
    }
}
