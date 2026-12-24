//! The call to the provider (3b spec, section 6.1): libcurl's easy API, one handle per call, on the
//! thread that handles the request. Certificate and host name are always verified, redirects are never
//! followed, and the answer is read up to `max_reply` bytes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("curl");
const captcha = @import("../captcha.zig");

/// A longer answer is a failure: the real ones are a few hundred bytes.
pub const max_reply = 16 * 1024;

const Sink = struct {
    arena: Allocator,
    list: std.ArrayList(u8) = .empty,
    over: bool = false,
};

fn writeCallback(ptr: [*c]u8, size: usize, nmemb: usize, userp: ?*anyopaque) callconv(.c) usize {
    const sink: *Sink = @ptrCast(@alignCast(userp.?));
    const n = size * nmemb;
    if (sink.list.items.len + n > max_reply) {
        sink.over = true;
        return 0;
    }
    sink.list.appendSlice(sink.arena, ptr[0..n]) catch return 0;
    return n;
}

/// `captcha.Verify` over libcurl. `smtp_curl.globalInit` must have run once before (main.zig does it).
pub const Http = struct {
    pub fn verifier(self: *Http) captcha.Verify {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: *anyopaque, arena: Allocator, url: []const u8, body: []const u8) captcha.Reply {
        _ = ctx;
        return post(arena, url, body);
    }
};

/// A form-encoded POST of `body` to `url`.
pub fn post(arena: Allocator, url: []const u8, body: []const u8) captcha.Reply {
    const url_z = arena.dupeSentinel(u8, url, 0) catch return .{ .failed = "out of memory" };
    const body_z = arena.dupeSentinel(u8, body, 0) catch return .{ .failed = "out of memory" };
    const h = c.curl_easy_init() orelse return .{ .failed = "curl_easy_init failed" };
    defer c.curl_easy_cleanup(h);
    var sink: Sink = .{ .arena = arena };
    // Nothing but https; plain http only for the URL the tests (and nobody else) set.
    const protocols: [*:0]const u8 = if (captcha.plainHttp(url)) "https,http" else "https";
    var rc = setup(h, url_z.ptr, body_z.ptr, body.len, protocols, &sink);
    if (rc == c.CURLE_OK) rc = c.curl_easy_perform(h);
    if (rc != c.CURLE_OK) {
        if (sink.over) return .{ .failed = "the answer is too long" };
        return .{ .failed = std.mem.span(c.curl_easy_strerror(rc)) };
    }
    var status: c_long = 0;
    if (c.curl_easy_getinfo(h, c.CURLINFO_RESPONSE_CODE, &status) != c.CURLE_OK) return .{ .failed = "no status" };
    return .{ .http = .{ .status = std.math.cast(u16, status) orelse 0, .body = sink.list.items } };
}

/// Every option, in one place; the first one libcurl refuses is the result.
fn setup(h: *c.CURL, url: [*:0]const u8, body: [*:0]const u8, body_len: usize, protocols: [*:0]const u8, sink: *Sink) c.CURLcode {
    const long = struct {
        fn of(v: anytype) c_long {
            return @as(c_long, @intCast(v));
        }
    }.of;
    inline for (.{
        .{ c.CURLOPT_URL, url },
        .{ c.CURLOPT_PROTOCOLS_STR, protocols },
        // An empty proxy string also switches off the proxy variables of the environment (all_proxy and the like).
        .{ c.CURLOPT_PROXY, @as([*:0]const u8, "") },
        .{ c.CURLOPT_POST, long(1) },
        .{ c.CURLOPT_POSTFIELDS, body },
        .{ c.CURLOPT_POSTFIELDSIZE, long(body_len) },
        .{ c.CURLOPT_WRITEFUNCTION, &writeCallback },
        .{ c.CURLOPT_WRITEDATA, @as(?*anyopaque, sink) },
        .{ c.CURLOPT_FOLLOWLOCATION, long(0) },
        .{ c.CURLOPT_CONNECTTIMEOUT, long(3) },
        .{ c.CURLOPT_TIMEOUT, long(5) },
        .{ c.CURLOPT_NOSIGNAL, long(1) },
        .{ c.CURLOPT_USERAGENT, @as([*:0]const u8, "zup") },
        // Always on: there is no setting that turns them off.
        .{ c.CURLOPT_SSL_VERIFYPEER, long(1) },
        .{ c.CURLOPT_SSL_VERIFYHOST, long(2) },
    }) |o| {
        const rc = c.curl_easy_setopt(h, o[0], o[1]);
        if (rc != c.CURLE_OK) return rc;
    }
    return c.CURLE_OK;
}
