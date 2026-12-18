//! Trusted proxies and the client address. See
//! docs/superpowers/specs/2026-12-18-zup-docker-design.md section 4.2.
const std = @import("std");
const Io = std.Io;

/// An address in IPv6 form. IPv4 addresses are stored as ::ffff:a.b.c.d (and
/// their prefix length is shifted by 96), so one comparison serves both.
pub const Addr = [16]u8;

pub const ParseError = error{InvalidAddress};

pub fn mapV4(b: [4]u8) Addr {
    var r: Addr = @splat(0);
    r[10] = 0xff;
    r[11] = 0xff;
    @memcpy(r[12..], &b);
    return r;
}

pub const Cidr = struct {
    addr: Addr,
    /// 0..128, in the IPv6 form.
    prefix: u8,

    pub fn contains(c: Cidr, ip: Addr) bool {
        const full = c.prefix / 8;
        if (!std.mem.eql(u8, c.addr[0..full], ip[0..full])) return false;
        const rem: u3 = @intCast(c.prefix % 8);
        if (rem == 0) return true;
        const mask: u8 = ~(@as(u8, 0xff) >> rem);
        return (c.addr[full] & mask) == (ip[full] & mask);
    }
};

fn v6Loopback() Addr {
    var r: Addr = @splat(0);
    r[15] = 1;
    return r;
}

/// 127.0.0.0/8 and ::1, the default of TRUSTED_PROXIES.
pub const loopback_default = [_]Cidr{
    .{ .addr = mapV4(.{ 127, 0, 0, 0 }), .prefix = 104 },
    .{ .addr = v6Loopback(), .prefix = 128 },
};

/// "1.2.3.4", "::1" or "[::1]". No port, no zone id.
pub fn parseAddr(text: []const u8) ParseError!Addr {
    var t = text;
    if (t.len >= 2 and t[0] == '[' and t[t.len - 1] == ']') t = t[1 .. t.len - 1];
    const ip = Io.net.IpAddress.parse(t, 0) catch return error.InvalidAddress;
    return switch (ip) {
        .ip4 => |a| mapV4(a.bytes),
        .ip6 => |a| a.bytes,
    };
}

pub fn fromIpAddress(ip: Io.net.IpAddress) Addr {
    return switch (ip) {
        .ip4 => |a| mapV4(a.bytes),
        .ip6 => |a| a.bytes,
    };
}

/// "10.0.0.0/8", "fd00::/8" or a single address ("1.2.3.4" is /32).
pub fn parseCidr(text: []const u8) ParseError!Cidr {
    const t = std.mem.trim(u8, text, " \t");
    const slash = std.mem.indexOfScalar(u8, t, '/');
    const addr_text = if (slash) |i| t[0..i] else t;
    const is_v4 = std.mem.indexOfScalar(u8, addr_text, ':') == null;
    const addr = try parseAddr(addr_text);
    const max: u8 = if (is_v4) 32 else 128;
    var prefix: u8 = max;
    if (slash) |i| {
        prefix = std.fmt.parseInt(u8, t[i + 1 ..], 10) catch return error.InvalidAddress;
        if (prefix > max) return error.InvalidAddress;
    }
    return .{ .addr = addr, .prefix = if (is_v4) prefix + 96 else prefix };
}

/// Comma separated CIDRs; blanks around entries and empty entries are ignored.
/// An empty list is valid (nobody is trusted).
pub fn parseCidrList(arena: std.mem.Allocator, text: []const u8) (ParseError || std.mem.Allocator.Error)![]const Cidr {
    var list: std.ArrayList(Cidr) = .empty;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t");
        if (t.len == 0) continue;
        try list.append(arena, try parseCidr(t));
    }
    return list.items;
}

pub fn isTrusted(trusted: []const Cidr, ip: Addr) bool {
    for (trusted) |c| if (c.contains(ip)) return true;
    return false;
}

/// A header token (RFC 9110 tchar subset): letters, digits and '-'.
pub fn isHeaderName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}

/// One header element: "1.2.3.4", "1.2.3.4:5678", "::1", "[::1]" or "[::1]:5678".
fn parseElement(raw: []const u8) ?Addr {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len == 0 or t.len > 64) return null;
    if (t[0] == '[') {
        const end = std.mem.indexOfScalar(u8, t, ']') orelse return null;
        return parseAddr(t[1..end]) catch null;
    }
    const colon = std.mem.indexOfScalar(u8, t, ':');
    if (colon != null and std.mem.indexOfScalarPos(u8, t, colon.? + 1, ':') == null) {
        return parseAddr(t[0..colon.?]) catch null; // IPv4 with a port
    }
    return parseAddr(t) catch null;
}

/// Canonical text of an address (dotted quad for IPv4, eight hex groups for IPv6).
pub fn format(arena: std.mem.Allocator, a: Addr) std.mem.Allocator.Error![]const u8 {
    if (std.mem.allEqual(u8, a[0..10], 0) and a[10] == 0xff and a[11] == 0xff) {
        return std.fmt.allocPrint(arena, "{d}.{d}.{d}.{d}", .{ a[12], a[13], a[14], a[15] });
    }
    var g: [8]u16 = undefined;
    for (&g, 0..) |*x, i| x.* = std.mem.readInt(u16, a[i * 2 ..][0..2], .big);
    return std.fmt.allocPrint(arena, "{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}", .{ g[0], g[1], g[2], g[3], g[4], g[5], g[6], g[7] });
}

pub const unknown = "unknown";

/// The client address used for view counting and logs.
///
/// 1. The peer is not trusted (or not known): the peer itself. Forwarding
///    headers from anyone else are ignored.
/// 2. The peer is trusted and `header_name` is X-Forwarded-For: the right-most
///    element that is not itself a trusted proxy (all trusted: the left-most).
/// 3. The peer is trusted and it is another header: its value as one address.
/// A missing or unparsable header falls back to the peer.
pub fn clientAddress(
    arena: std.mem.Allocator,
    trusted: []const Cidr,
    peer: ?Io.net.IpAddress,
    header_name: []const u8,
    header_value: ?[]const u8,
) std.mem.Allocator.Error![]const u8 {
    const peer_ip = fromIpAddress(peer orelse return unknown);
    if (!isTrusted(trusted, peer_ip)) return format(arena, peer_ip);
    const value = header_value orelse return format(arena, peer_ip);
    if (std.ascii.eqlIgnoreCase(header_name, "x-forwarded-for")) {
        var it = std.mem.splitBackwardsScalar(u8, value, ',');
        var last: ?Addr = null;
        while (it.next()) |raw| {
            const a = parseElement(raw) orelse return format(arena, peer_ip);
            if (!isTrusted(trusted, a)) return format(arena, a);
            last = a;
        }
        return format(arena, last orelse peer_ip);
    }
    return format(arena, parseElement(value) orelse peer_ip);
}

/// Whether forwarding headers (X-Forwarded-Proto) from this peer may be used.
pub fn peerIsTrusted(trusted: []const Cidr, peer: ?Io.net.IpAddress) bool {
    const p = peer orelse return false;
    return isTrusted(trusted, fromIpAddress(p));
}

const testing = std.testing;

fn ip4(a: u8, b: u8, c: u8, d: u8, port: u16) Io.net.IpAddress {
    return .{ .ip4 = .{ .bytes = .{ a, b, c, d }, .port = port } };
}

test "parseCidr" {
    const c = try parseCidr("10.1.0.0/16");
    try testing.expectEqual(@as(u8, 112), c.prefix);
    try testing.expect(c.contains(try parseAddr("10.1.200.3")));
    try testing.expect(!c.contains(try parseAddr("10.2.0.1")));
    const h = try parseCidr("192.168.1.5");
    try testing.expect(h.contains(try parseAddr("192.168.1.5")));
    try testing.expect(!h.contains(try parseAddr("192.168.1.6")));
    const v6 = try parseCidr("fd00::/8");
    try testing.expect(v6.contains(try parseAddr("fdab::1")));
    try testing.expect(!v6.contains(try parseAddr("fe80::1")));
    const odd = try parseCidr("10.0.0.0/13"); // not a byte boundary
    try testing.expect(odd.contains(try parseAddr("10.7.255.255")));
    try testing.expect(!odd.contains(try parseAddr("10.8.0.0")));
    const all = try parseCidr("0.0.0.0/0");
    try testing.expect(all.contains(try parseAddr("203.0.113.9")));
}

test "parseCidr rejects bad input" {
    for ([_][]const u8{ "", "10.0.0.0/33", "10.0.0.0/-1", "::1/129", "10.0.0/8", "x", "10.0.0.0/", "1.2.3.4/8/8", "fe80::1%eth0" }) |s| {
        try testing.expectError(error.InvalidAddress, parseCidr(s));
    }
}

test "parseCidrList" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const l = try parseCidrList(arena, " 10.0.0.0/8 , 172.16.0.0/12,, ::1 ");
    try testing.expectEqual(@as(usize, 3), l.len);
    try testing.expectEqual(@as(usize, 0), (try parseCidrList(arena, "")).len);
    try testing.expectError(error.InvalidAddress, parseCidrList(arena, "10.0.0.0/8,nope"));
}

test "default trusted list is loopback only" {
    try testing.expect(isTrusted(&loopback_default, try parseAddr("127.0.0.1")));
    try testing.expect(isTrusted(&loopback_default, try parseAddr("127.9.9.9")));
    try testing.expect(isTrusted(&loopback_default, try parseAddr("::1")));
    try testing.expect(isTrusted(&loopback_default, try parseAddr("::ffff:127.0.0.1"))); // dual-stack socket
    try testing.expect(!isTrusted(&loopback_default, try parseAddr("128.0.0.1")));
    try testing.expect(!isTrusted(&loopback_default, try parseAddr("::2")));
}

test "header names" {
    try testing.expect(isHeaderName("CF-Connecting-IP"));
    try testing.expect(isHeaderName("X-Forwarded-For"));
    try testing.expect(!isHeaderName(""));
    try testing.expect(!isHeaderName("A B"));
    try testing.expect(!isHeaderName("X:Y"));
}

test "untrusted peer: forwarding headers are ignored" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const trusted = try parseCidrList(a, "10.0.0.0/8");
    try testing.expectEqualStrings("203.0.113.7", try clientAddress(a, trusted, ip4(203, 0, 113, 7, 5), "X-Forwarded-For", "1.1.1.1"));
    try testing.expectEqualStrings("203.0.113.7", try clientAddress(a, trusted, ip4(203, 0, 113, 7, 5), "CF-Connecting-IP", "1.1.1.1"));
    try testing.expect(!peerIsTrusted(trusted, ip4(203, 0, 113, 7, 5)));
    try testing.expect(peerIsTrusted(trusted, ip4(10, 1, 2, 3, 5)));
}

test "X-Forwarded-For from a trusted peer: right-most untrusted element" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const trusted = try parseCidrList(a, "10.0.0.0/8");
    const peer = ip4(10, 0, 0, 2, 1000);
    // client, then a Cloudflare-like edge that is not a configured proxy: the edge wins (why CLIENT_IP_HEADER exists)
    try testing.expectEqualStrings("198.51.100.1", try clientAddress(a, trusted, peer, "x-forwarded-for", "203.0.113.1, 198.51.100.1"));
    // a forged left part never wins over the right-most untrusted element
    try testing.expectEqualStrings("203.0.113.1", try clientAddress(a, trusted, peer, "X-Forwarded-For", "6.6.6.6, 203.0.113.1, 10.0.0.9"));
    // all trusted: the left-most
    try testing.expectEqualStrings("10.0.0.5", try clientAddress(a, trusted, peer, "X-Forwarded-For", "10.0.0.5, 10.0.0.9"));
    // an unparsable element, or no header: the peer
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "X-Forwarded-For", "garbage"));
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "X-Forwarded-For", "1.2.3.4, garbage"));
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "X-Forwarded-For", null));
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "X-Forwarded-For", ""));
    // ports and IPv6
    try testing.expectEqualStrings("203.0.113.1", try clientAddress(a, trusted, peer, "X-Forwarded-For", "203.0.113.1:4711"));
    try testing.expectEqualStrings("2001:db8:0:0:0:0:0:1", try clientAddress(a, trusted, peer, "X-Forwarded-For", "[2001:db8::1]:80"));
}

test "an over-long element makes the whole header fall back to the peer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const trusted = try parseCidrList(a, "10.0.0.0/8");
    const peer = ip4(10, 0, 0, 2, 1000);
    const long = try a.alloc(u8, 65);
    @memset(long, '1');
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "X-Forwarded-For", long));
    // the right-most element is the long one: the valid element to its left must not be used instead
    const list = try std.fmt.allocPrint(a, "203.0.113.1, {s}", .{long});
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "X-Forwarded-For", list));
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "CF-Connecting-IP", long));
}

test "a single-value header from a trusted peer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const trusted = try parseCidrList(a, "10.0.0.0/8");
    const peer = ip4(10, 0, 0, 2, 1000);
    try testing.expectEqualStrings("203.0.113.9", try clientAddress(a, trusted, peer, "CF-Connecting-IP", " 203.0.113.9 "));
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "CF-Connecting-IP", "nope"));
    try testing.expectEqualStrings("10.0.0.2", try clientAddress(a, trusted, peer, "CF-Connecting-IP", null));
}

test "no peer address" {
    try testing.expectEqualStrings("unknown", try clientAddress(testing.allocator, &loopback_default, null, "X-Forwarded-For", "1.2.3.4"));
    try testing.expect(!peerIsTrusted(&loopback_default, null));
}
