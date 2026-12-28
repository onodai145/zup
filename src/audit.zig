//! The `audit` lines (spec 2026-12-27-zup-access-log, section 4): who did what, from where. A record
//! has no field for an address, a password, a key, a session, a token or a code.
const std = @import("std");
const logging = @import("logging.zig");

pub const Event = enum {
    login,
    logout,
    session_revoked,
    login_failed,
    upload,
    upload_refused,
    delete,
    apikey_reset,
    preferences_changed,
    register,
    register_confirmed,
    password_reset_requested,
    password_reset,
    register_refused,
    password_reset_refused,
    user_banned,
    user_unbanned,
    user_accepted,
    user_rejected,
    user_deleted,
    upload_deleted,
    admin_refused,

    pub fn level(e: Event) std.log.Level {
        return switch (e) {
            .session_revoked, .login_failed, .upload_refused, .register_refused, .password_reset_refused, .admin_refused => .warn,
            else => .info,
        };
    }
};

pub const Reason = enum {
    bad_credentials,
    banned,
    not_approved,
    not_confirmed,
    /// The limit of the source.
    rate_limited,
    /// A limit that goes by the address: of an address and its source at the login, of an address at the reset.
    address_rate_limited,
    busy,
    missing_api_key,
    invalid_api_key,
    quota,
    honeypot,
    /// The time of a form is not signed by this process (a restart changes the key).
    form,
    form_too_early,
    form_expired,
    captcha,
    captcha_unavailable,
    /// The `Origin` of a visitor's post names another host.
    origin,
    /// A visitor's post without the form's cookie and token, or with ones that do not match.
    csrf,
    /// A reset link that zup made, after its hour.
    token_expired,
    /// Any other reset link that does not work: never made, used, replaced, misshapen, or of no account.
    token_unknown,
    /// A session of an account that is no more.
    account_deleted,
    /// A session made with another hash than the stored one: a new password, or a rehash by zup or the PHP application.
    password_hash_changed,
};

/// How a session came about.
pub const Via = enum { password, password_reset, register };

pub const Record = struct {
    event: Event,
    reason: ?Reason = null,
    via: ?Via = null,
    /// Who did it; an admin for the admin events.
    user: ?u64 = null,
    ip: []const u8,
    /// The account an admin acted on.
    target: ?u64 = null,
    target_name: ?[]const u8 = null,
    /// The public name of the upload.
    file: ?[]const u8 = null,
    /// What an admin was refused.
    action: ?[]const u8 = null,
};

/// Where the records go: the log, or a test that reads them.
pub const Sink = struct {
    context: ?*anyopaque = null,
    recordFn: *const fn (context: ?*anyopaque, r: Record) void = toLog,

    pub fn record(self: Sink, r: Record) void {
        self.recordFn(self.context, r);
    }
};

fn toLog(_: ?*anyopaque, r: Record) void {
    var buf: [max_fields]logging.Field = undefined;
    logging.emit(r.event.level(), "audit", fields(r, &buf));
}

pub const max_fields = 9;

pub fn fields(r: Record, buf: *[max_fields]logging.Field) []const logging.Field {
    var list: std.ArrayList(logging.Field) = .initBuffer(buf);
    list.appendAssumeCapacity(.{ .key = "event", .value = .{ .str = @tagName(r.event) } });
    if (r.reason) |v| list.appendAssumeCapacity(.{ .key = "reason", .value = .{ .str = @tagName(v) } });
    if (r.via) |v| list.appendAssumeCapacity(.{ .key = "via", .value = .{ .str = @tagName(v) } });
    if (r.user) |v| list.appendAssumeCapacity(.{ .key = "user", .value = .{ .num = v } });
    list.appendAssumeCapacity(.{ .key = "ip", .value = .{ .str = r.ip } });
    if (r.target) |v| list.appendAssumeCapacity(.{ .key = "target", .value = .{ .num = v } });
    if (r.target_name) |v| list.appendAssumeCapacity(.{ .key = "target_name", .value = .{ .str = v } });
    if (r.file) |v| list.appendAssumeCapacity(.{ .key = "file", .value = .{ .str = v } });
    if (r.action) |v| list.appendAssumeCapacity(.{ .key = "action", .value = .{ .str = v } });
    return list.items;
}

/// The record of an upload's answer; null when there is nothing to record (a bad request, say).
pub fn ofUpload(user: ?u64, refused: ?Reason, file: ?[]const u8, ip: []const u8) ?Record {
    if (refused) |why| return .{ .event = .upload_refused, .reason = why, .user = user, .ip = ip };
    if (file) |name| return .{ .event = .upload, .user = user, .file = name, .ip = ip };
    return null;
}

test "the fields of a record, and the level of its event" {
    var buf: [max_fields]logging.Field = undefined;
    var out: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    const r: Record = .{ .event = .admin_refused, .user = 5, .ip = "::1", .target = 6, .action = "delete_upload" };
    try logging.writeRecord(&w, .logfmt, 0, r.event.level(), "audit", fields(r, &buf));
    try std.testing.expectEqualStrings("time=1970-01-01T00:00:00.000Z level=warn scope=audit event=admin_refused user=5 ip=::1 target=6 action=delete_upload\n", w.buffered());
}

test "an upload is recorded when it was stored or refused for who sent it" {
    try std.testing.expectEqual(Event.upload, ofUpload(7, null, "a.txt", "ip").?.event);
    try std.testing.expectEqualStrings("a.txt", ofUpload(7, null, "a.txt", "ip").?.file.?);
    const r = ofUpload(null, .invalid_api_key, null, "ip").?;
    try std.testing.expectEqual(Event.upload_refused, r.event);
    try std.testing.expectEqual(Reason.invalid_api_key, r.reason.?);
    try std.testing.expect(ofUpload(7, null, null, "ip") == null);
}
