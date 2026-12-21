//! The SMTP transport (spec 2d, section 4.3): libcurl's easy API, one handle per mail, on the
//! worker's thread. Certificate and host name are always verified; STARTTLS, when asked for, is
//! required, never optional.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = @import("curl");
const message = @import("message.zig");
const outbox = @import("outbox.zig");
const settings_mod = @import("settings.zig");

/// `Outcome.failed` for a mail that never reached libcurl (it could not be built or set up).
pub const local_failure: i32 = -1;

/// Once, before any thread uses libcurl (curl_global_init is not thread-safe).
pub fn globalInit() error{CurlInit}!void {
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
}

pub fn globalCleanup() void {
    c.curl_global_cleanup();
}

const Payload = struct { data: []const u8, pos: usize = 0 };

fn readCallback(buf: [*c]u8, size: usize, nitems: usize, userp: ?*anyopaque) callconv(.c) usize {
    const p: *Payload = @ptrCast(@alignCast(userp.?));
    const n = @min(size * nitems, p.data.len - p.pos);
    @memcpy(buf[0..n], p.data[p.pos..][0..n]);
    p.pos += n;
    return n;
}

pub const Smtp = struct {
    gpa: Allocator,
    io: Io,
    settings: *const settings_mod.Settings,
    /// `SITE_NAME`, the sender's display name where it is safe.
    site_name: []const u8,

    pub fn deliverer(self: *Smtp) outbox.Deliver {
        return .{ .ctx = self, .run = run, .label = "curl" };
    }

    fn run(ctx: *anyopaque, mail: outbox.Mail) outbox.Outcome {
        const self: *Smtp = @ptrCast(@alignCast(ctx));
        return self.send(mail);
    }

    fn send(self: *Smtp, mail: outbox.Mail) outbox.Outcome {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const s = self.settings;

        var random: [16]u8 = undefined;
        self.io.random(&random);
        const text = message.build(arena, .{
            .from = s.from,
            .from_name = self.site_name,
            .to = mail.to,
            .subject = mail.subject,
            .body = mail.body,
            .now = Io.Timestamp.now(self.io, .real).toSeconds(),
            .random = random,
        }) catch return .{ .failed = local_failure };

        // The part after the last slash is what libcurl says in EHLO; without it, this machine's host name.
        const scheme = if (s.encryption == .smtps) "smtps" else "smtp";
        const url = std.fmt.allocPrintSentinel(arena, "{s}://{s}:{d}/{s}", .{ scheme, s.host, s.port, message.domainOf(s.from) }, 0) catch return .{ .failed = local_failure };
        const sender = std.fmt.allocPrintSentinel(arena, "<{s}>", .{s.from}, 0) catch return .{ .failed = local_failure };
        const rcpt = std.fmt.allocPrintSentinel(arena, "<{s}>", .{mail.to}, 0) catch return .{ .failed = local_failure };

        const h = c.curl_easy_init() orelse return .{ .failed = local_failure };
        defer c.curl_easy_cleanup(h);
        const list = c.curl_slist_append(null, rcpt.ptr) orelse return .{ .failed = local_failure };
        defer c.curl_slist_free_all(list);
        var payload: Payload = .{ .data = text };

        var rc: c.CURLcode = c.CURLE_OK;
        rc = setup(h, s, url.ptr, sender.ptr, list, &payload, arena);
        if (rc == c.CURLE_OK) rc = c.curl_easy_perform(h);
        if (rc == c.CURLE_OK) return .sent;
        return .{ .failed = @intCast(rc) };
    }
};

/// Every option, in one place; the first one libcurl refuses is the result.
fn setup(h: *c.CURL, s: *const settings_mod.Settings, url: [*:0]const u8, sender: [*:0]const u8, rcpt: *c.curl_slist, payload: *Payload, arena: Allocator) c.CURLcode {
    const long = struct {
        fn of(v: anytype) c_long {
            return @as(c_long, @intCast(v));
        }
    }.of;
    var rc: c.CURLcode = undefined;
    inline for (.{
        .{ c.CURLOPT_URL, url },
        // Nothing but SMTP, whatever a server or a redirect might say.
        .{ c.CURLOPT_PROTOCOLS_STR, @as([*:0]const u8, "smtp,smtps") },
        // An empty proxy string also switches off the proxy variables of the environment (all_proxy and the like).
        .{ c.CURLOPT_PROXY, @as([*:0]const u8, "") },
        .{ c.CURLOPT_MAIL_FROM, sender },
        .{ c.CURLOPT_MAIL_RCPT, rcpt },
        .{ c.CURLOPT_UPLOAD, long(1) },
        .{ c.CURLOPT_READFUNCTION, &readCallback },
        .{ c.CURLOPT_READDATA, @as(?*anyopaque, payload) },
        .{ c.CURLOPT_CONNECTTIMEOUT, long(10) },
        .{ c.CURLOPT_TIMEOUT, long(30) },
        .{ c.CURLOPT_NOSIGNAL, long(1) },
        // Always on: there is no setting that turns them off.
        .{ c.CURLOPT_SSL_VERIFYPEER, long(1) },
        .{ c.CURLOPT_SSL_VERIFYHOST, long(2) },
        .{ c.CURLOPT_USE_SSL, long(if (s.encryption == .starttls) c.CURLUSESSL_ALL else c.CURLUSESSL_NONE) },
    }) |o| {
        rc = c.curl_easy_setopt(h, o[0], o[1]);
        if (rc != c.CURLE_OK) return rc;
    }
    if (s.ca_file.len > 0) {
        const path = arena.dupeSentinel(u8, s.ca_file, 0) catch return c.CURLE_OUT_OF_MEMORY;
        rc = c.curl_easy_setopt(h, c.CURLOPT_CAINFO, path.ptr);
        if (rc != c.CURLE_OK) return rc;
    }
    if (s.username.len > 0) {
        const user = arena.dupeSentinel(u8, s.username, 0) catch return c.CURLE_OUT_OF_MEMORY;
        const pass = arena.dupeSentinel(u8, s.password, 0) catch return c.CURLE_OUT_OF_MEMORY;
        rc = c.curl_easy_setopt(h, c.CURLOPT_USERNAME, user.ptr);
        if (rc != c.CURLE_OK) return rc;
        rc = c.curl_easy_setopt(h, c.CURLOPT_PASSWORD, pass.ptr);
        if (rc != c.CURLE_OK) return rc;
    }
    return c.CURLE_OK;
}
