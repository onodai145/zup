//! Configuration, same variable names and semantics as uPste's .env.
//! See spec section 5. Pure: values come from a `lookup` callable so tests
//! need no process environment.
const std = @import("std");
const names = @import("names.zig");
const proxy = @import("proxy.zig");
const mail_message = @import("mail/message.zig");
const mail_settings = @import("mail/settings.zig");
const captcha = @import("captcha.zig");
const logging = @import("logging.zig");

pub const Sendfile = enum { none, x_accel, x_sendfile };

pub const Config = struct {
    db_host: []const u8,
    db_port: u16,
    db_database: []const u8,
    db_username: []const u8,
    db_password: []const u8,
    /// `UPLOAD_URL` with exactly one trailing slash.
    upload_url: []const u8,
    /// Host part of UPLOAD_URL (route condition for GET /{name}).
    upload_host: []const u8,
    slug_length: usize,
    per_upload_limit: u64, // bytes
    user_storage_quota: u64, // bytes, 0 = unlimited
    require_user_approval: bool,
    require_email_verification: bool,
    /// `STRIP_EXIF` (uPste's name): remove the metadata of uploaded JPEG and PNG files (spec 3a, section 3).
    strip_exif: bool = true,
    /// `THUMBNAILS`: make the thumbnails of the upload list (3a spec, section 6).
    thumbnails: bool = true,
    /// `THUMBNAIL_WORKERS`: how many image workers may run at the same time.
    thumbnail_workers: u8 = 2,
    sendfile: Sendfile,
    storage_path: []const u8,
    listen_host: []const u8,
    listen_port: u16,
    /// `LOG_FORMAT`: how every log line is written.
    log_format: logging.Format = .logfmt,
    /// `ACCESS_LOG`: one `access` line for every request zup handles.
    access_log: bool = true,
    /// Peers whose forwarding headers are believed (CIDR list). Default: loopback.
    trusted_proxies: []const proxy.Cidr = &proxy.loopback_default,
    /// Header that carries the client address when the peer is trusted.
    client_ip_header: []const u8 = "X-Forwarded-For",
    /// Prefix of the web UI paths: empty, or one segment such as `/z` (spec 2a, section 3).
    ui_base_path: []const u8 = "",
    /// bcrypt cost for new hashes (`PASSWORD_HASH_ROUNDS`, uPste's name).
    password_hash_rounds: u6 = 10,
    /// Idle lifetime of a UI session in minutes (`SESSION_LIFETIME`).
    session_lifetime_min: u32 = 120,
    /// Sign-in posts one source may send in a minute (`LOGIN_RATE_LIMIT`, spec 2a, section 6).
    login_rate_limit: u32 = 20,
    /// Connection guard (spec 2026-12-24-zup-connection-guard), seconds.
    header_timeout: u32 = 10,
    keepalive_timeout: u32 = 120,
    io_timeout: u32 = 30,
    body_timeout: u32 = 600,
    /// Concurrent connections, in all and per untrusted source; 0: no limit.
    max_connections: u32 = 256,
    max_connections_per_ip: u32 = 32,
    /// Behind a trusted proxy, requests in flight per client; 0: no limit.
    max_requests_per_ip: u32 = 64,
    /// `POST /api/upload` per source and minute, all requests and refused keys; 0: no limit.
    upload_rate_limit: u32 = 60,
    upload_failure_limit: u32 = 10,
    site_name: []const u8 = "uPste",
    owner_name: []const u8 = "Me",
    owner_email: []const u8 = "me@example.com",
    /// URL of the key to encrypt security reports with (`OWNER_GPG`); empty: none.
    owner_gpg: []const u8 = "",
    /// A channel and a server where users can reach the owner (`IRC_CHANNEL`, `IRC_SERVER`); empty: none.
    /// They appear in the body of the rejection mail only.
    irc_channel: []const u8 = "",
    irc_server: []const u8 = "",
    /// `APP_URL`: where the links in mails point (`https://host[:port]`, no path, no trailing slash).
    /// Empty exactly when `mail` is null. The `Host` header of a request is never used for them.
    app_url: []const u8 = "",
    /// The mail server (spec 2d, section 3); null when `APP_URL` and `MAIL_HOST` are both unset: mail is off.
    mail: ?mail_settings.Settings = null,
    /// The captcha of the registration and of the reset request (3b spec, section 3); null: off.
    captcha: ?captcha.Settings = null,
};

pub const Error = error{ MissingSetting, InvalidSetting, UnsupportedDb, MailSettingIncomplete, OutOfMemory };

/// Laravel env() semantics for booleans: true/(true), false/(false).
pub fn parseBool(v: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(v, "true") or std.ascii.eqlIgnoreCase(v, "(true)")) return true;
    if (std.ascii.eqlIgnoreCase(v, "false") or std.ascii.eqlIgnoreCase(v, "(false)")) return false;
    return null;
}

/// Laravel env(): the strings null/(null) and empty/(empty) are special.
fn isNull(v: []const u8) bool {
    return std.ascii.eqlIgnoreCase(v, "null") or std.ascii.eqlIgnoreCase(v, "(null)");
}

/// `lookup.get(key) ?[]const u8`. Strings in the result are allocated from `arena`.
pub fn load(arena: std.mem.Allocator, lookup: anytype) Error!Config {
    const db_conn = lookup.get("DB_CONNECTION") orelse return error.MissingSetting;
    if (!std.mem.eql(u8, db_conn, "mysql")) return error.UnsupportedDb;

    const upload_url_raw = lookup.get("UPLOAD_URL") orelse "https://a.example.com";
    const trimmed = std.mem.trimEnd(u8, upload_url_raw, "/");
    const upload_url = try std.fmt.allocPrint(arena, "{s}/", .{trimmed});
    const uri = std.Uri.parse(trimmed) catch return error.InvalidSetting;
    const host_comp = uri.host orelse return error.InvalidSetting;
    const upload_host = switch (host_comp) {
        .raw => |h| h,
        .percent_encoded => |h| h,
    };

    var listen_host: []const u8 = "127.0.0.1";
    var listen_port: u16 = 8080;
    if (lookup.get("LISTEN")) |l| {
        const colon = std.mem.lastIndexOfScalar(u8, l, ':') orelse return error.InvalidSetting;
        listen_host = l[0..colon];
        listen_port = std.fmt.parseInt(u16, l[colon + 1 ..], 10) catch return error.InvalidSetting;
    }

    const sendfile: Sendfile = blk: {
        const v = lookup.get("SENDFILE_METHOD") orelse break :blk .none;
        if (isNull(v) or v.len == 0) break :blk .none;
        if (std.mem.eql(u8, v, "x-accel")) break :blk .x_accel;
        if (std.mem.eql(u8, v, "x-sendfile")) break :blk .x_sendfile;
        return error.InvalidSetting;
    };

    const trusted_proxies = proxy.parseCidrList(arena, lookup.get("TRUSTED_PROXIES") orelse "127.0.0.0/8,::1") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidAddress => return error.InvalidSetting,
    };
    const client_ip_header = lookup.get("CLIENT_IP_HEADER") orelse "X-Forwarded-For";
    if (!proxy.isHeaderName(client_ip_header)) return error.InvalidSetting;

    const ui_base_path = try parseUiBasePath(arena, lookup.get("UI_BASE_PATH"));
    const password_hash_rounds = try parseBounded(u6, lookup.get("PASSWORD_HASH_ROUNDS"), 10, 4, 31);
    const session_lifetime_min = try parseBounded(u32, lookup.get("SESSION_LIFETIME"), 120, 1, 1440);
    const login_rate_limit = try parseBounded(u32, lookup.get("LOGIN_RATE_LIMIT"), 20, 1, 10000);
    const header_timeout = try parseBounded(u32, lookup.get("HEADER_TIMEOUT"), 10, 1, 86400);
    const keepalive_timeout = try parseBounded(u32, lookup.get("KEEPALIVE_TIMEOUT"), 120, 1, 86400);
    const io_timeout = try parseBounded(u32, lookup.get("IO_TIMEOUT"), 30, 1, 86400);
    const body_timeout = try parseBounded(u32, lookup.get("BODY_TIMEOUT"), 600, 1, 86400);
    const max_connections = try parseBounded(u32, lookup.get("MAX_CONNECTIONS"), 256, 0, 65535);
    const max_connections_per_ip = try parseBounded(u32, lookup.get("MAX_CONNECTIONS_PER_IP"), 32, 0, 65535);
    const max_requests_per_ip = try parseBounded(u32, lookup.get("MAX_REQUESTS_PER_IP"), 64, 0, 65535);
    const upload_rate_limit = try parseBounded(u32, lookup.get("UPLOAD_RATE_LIMIT"), 60, 0, 10000);
    const upload_failure_limit = try parseBounded(u32, lookup.get("UPLOAD_FAILURE_LIMIT"), 10, 0, 10000);
    const site_name = try parseText(arena, lookup.get("SITE_NAME"), "uPste", 1, 100);
    const owner_name = try parseText(arena, lookup.get("OWNER_NAME"), "Me", 1, 255);
    const owner_email = try parseText(arena, lookup.get("OWNER_EMAIL"), "me@example.com", 1, 255);
    const mail = try parseMail(arena, lookup);
    // With mail on, the owner is told of every registration: an address nobody can send to would drop them all.
    if (mail.settings != null and !mail_message.validAddress(owner_email)) return error.InvalidSetting;
    const owner_gpg = blk: {
        const v = lookup.get("OWNER_GPG") orelse break :blk "";
        if (v.len == 0 or isNull(v)) break :blk "";
        if (!std.mem.startsWith(u8, v, "https://") or v.len > 500) return error.InvalidSetting;
        break :blk try arena.dupe(u8, v);
    };
    const irc_channel = try parseOptionalText(arena, lookup.get("IRC_CHANNEL"), 100);
    const irc_server = try parseOptionalText(arena, lookup.get("IRC_SERVER"), 255);
    const captcha_settings = try captcha.parse(arena, .{
        .provider = setValue(lookup.get("CAPTCHA_PROVIDER")),
        .site_key = setValue(lookup.get("CAPTCHA_SITE_KEY")),
        .secret_key = setValue(lookup.get("CAPTCHA_SECRET_KEY")),
        .verify_url = setValue(lookup.get("CAPTCHA_VERIFY_URL")),
        .legacy_public = setValue(lookup.get("RECAPTCHA_PUBLIC_KEY")),
        .legacy_private = setValue(lookup.get("RECAPTCHA_PRIVATE_KEY")),
    });

    const log_format = if (lookup.get("LOG_FORMAT")) |v| logging.parseFormat(v) orelse return error.InvalidSetting else logging.Format.logfmt;

    return .{
        .db_host = try arena.dupe(u8, lookup.get("DB_HOST") orelse "localhost"),
        .db_port = try parseInt(u16, lookup.get("DB_PORT"), 3306),
        .db_database = try arena.dupe(u8, lookup.get("DB_DATABASE") orelse return error.MissingSetting),
        .db_username = try arena.dupe(u8, lookup.get("DB_USERNAME") orelse return error.MissingSetting),
        .db_password = try arena.dupe(u8, lookup.get("DB_PASSWORD") orelse ""),
        .upload_url = upload_url,
        .upload_host = try arena.dupe(u8, upload_host),
        .slug_length = try parseSlugLength(lookup.get("UPLOAD_SLUG_LENGTH")),
        .per_upload_limit = try parseMegabytes(lookup.get("PER_UPLOAD_LIMIT"), 20),
        .user_storage_quota = try parseMegabytes(lookup.get("USER_STORAGE_QUOTA"), 0),
        .require_user_approval = try parseFlag(lookup.get("REQUIRE_USER_APPROVAL"), true),
        .require_email_verification = try parseFlag(lookup.get("REQUIRE_EMAIL_VERIFICATION"), false),
        .strip_exif = try parseFlag(lookup.get("STRIP_EXIF"), true),
        .thumbnails = try parseFlag(lookup.get("THUMBNAILS"), true),
        .thumbnail_workers = try parseBounded(u8, lookup.get("THUMBNAIL_WORKERS"), 2, 1, 8),
        .sendfile = sendfile,
        .storage_path = try arena.dupe(u8, lookup.get("STORAGE_PATH") orelse return error.MissingSetting),
        .listen_host = try arena.dupe(u8, listen_host),
        .listen_port = listen_port,
        .log_format = log_format,
        .access_log = try parseFlag(lookup.get("ACCESS_LOG"), true),
        .trusted_proxies = trusted_proxies,
        .client_ip_header = try arena.dupe(u8, client_ip_header),
        .ui_base_path = ui_base_path,
        .password_hash_rounds = password_hash_rounds,
        .session_lifetime_min = session_lifetime_min,
        .login_rate_limit = login_rate_limit,
        .header_timeout = header_timeout,
        .keepalive_timeout = keepalive_timeout,
        .io_timeout = io_timeout,
        .body_timeout = body_timeout,
        .max_connections = max_connections,
        .max_connections_per_ip = max_connections_per_ip,
        .max_requests_per_ip = max_requests_per_ip,
        .upload_rate_limit = upload_rate_limit,
        .upload_failure_limit = upload_failure_limit,
        .site_name = site_name,
        .owner_name = owner_name,
        .owner_email = owner_email,
        .owner_gpg = owner_gpg,
        .irc_channel = irc_channel,
        .irc_server = irc_server,
        .app_url = mail.app_url,
        .mail = mail.settings,
        .captcha = captcha_settings,
    };
}

const MailParts = struct { app_url: []const u8, settings: ?mail_settings.Settings };

/// An unset value, or the Laravel spellings of nothing (`null`, `(null)`, empty): null.
fn setValue(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    if (s.len == 0 or isNull(s)) return null;
    return s;
}

/// `APP_URL` and `MAIL_HOST` switch mail on together: one without the other is a mistake worth stopping for.
fn parseMail(arena: std.mem.Allocator, lookup: anytype) Error!MailParts {
    const app_raw = setValue(lookup.get("APP_URL"));
    const host_raw = setValue(lookup.get("MAIL_HOST"));
    if (app_raw == null and host_raw == null) return .{ .app_url = "", .settings = null };
    const app = app_raw orelse return error.MailSettingIncomplete;
    const host = host_raw orelse return error.MailSettingIncomplete;

    const app_url = try parseAppUrl(arena, app);
    if (!validHost(host)) return error.InvalidSetting;
    const port = try parseBounded(u16, lookup.get("MAIL_PORT"), 587, 1, 65535);
    const encryption: mail_settings.Encryption = blk: {
        const v = lookup.get("MAIL_ENCRYPTION") orelse break :blk .starttls;
        if (v.len == 0 or isNull(v)) break :blk .none;
        if (std.ascii.eqlIgnoreCase(v, "tls")) break :blk .starttls;
        if (std.ascii.eqlIgnoreCase(v, "ssl")) break :blk .smtps;
        return error.InvalidSetting;
    };
    const username = setValue(lookup.get("MAIL_USERNAME")) orelse "";
    const pass = setValue(lookup.get("MAIL_PASSWORD")) orelse "";
    // A password without a user name is a mistake; a user name without a password is allowed.
    if (username.len == 0 and pass.len > 0) return error.InvalidSetting;
    if (hasControl(username) or hasControl(pass) or username.len > 255 or pass.len > 255) return error.InvalidSetting;
    const from = setValue(lookup.get("MAIL_FROM")) orelse return error.MissingSetting;
    if (!mail_message.validAddress(from)) return error.InvalidSetting;
    const ca_file = setValue(lookup.get("MAIL_CA_FILE")) orelse "";
    if (hasControl(ca_file) or ca_file.len > 4096) return error.InvalidSetting;

    return .{ .app_url = app_url, .settings = .{
        .host = try arena.dupe(u8, host),
        .port = port,
        .encryption = encryption,
        .username = try arena.dupe(u8, username),
        .password = try arena.dupe(u8, pass),
        .from = try arena.dupe(u8, from),
        .ca_file = try arena.dupe(u8, ca_file),
    } };
}

fn hasControl(v: []const u8) bool {
    for (v) |ch| if (ch < 0x20 or ch == 0x7f) return true;
    return false;
}

/// A host name (letters, digits, dots, hyphens) or an IP literal in brackets. Nothing that could
/// carry a path, a user or a port into the URL libcurl is given.
fn validHost(h: []const u8) bool {
    if (h.len == 0 or h.len > 253) return false;
    if (h[0] == '[') {
        if (h.len < 4 or h[h.len - 1] != ']') return false;
        for (h[1 .. h.len - 1]) |ch| if (!std.ascii.isHex(ch) and ch != ':' and ch != '.') return false;
        return true;
    }
    if (h[0] == '.' or h[0] == '-' or h[h.len - 1] == '.' or h[h.len - 1] == '-') return false;
    for (h) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '-') return false;
    return true;
}

/// `http(s)://host[:port]` with nothing after it but slashes, which are dropped.
fn parseAppUrl(arena: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    const trimmed = std.mem.trimEnd(u8, raw, "/");
    const rest = if (std.mem.startsWith(u8, trimmed, "https://"))
        trimmed["https://".len..]
    else if (std.mem.startsWith(u8, trimmed, "http://"))
        trimmed["http://".len..]
    else
        return error.InvalidSetting;
    if (rest.len == 0 or trimmed.len > 200) return error.InvalidSetting;
    var host = rest;
    if (rest[0] == '[') {
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse return error.InvalidSetting;
        host = rest[0 .. close + 1];
        if (close + 1 < rest.len) try parsePort(rest[close + 1 ..]);
    } else if (std.mem.lastIndexOfScalar(u8, rest, ':')) |colon| {
        host = rest[0..colon];
        try parsePort(rest[colon..]);
    }
    if (!validHost(host)) return error.InvalidSetting;
    return arena.dupe(u8, trimmed);
}

/// `:` and 1..65535.
fn parsePort(s: []const u8) Error!void {
    if (s.len < 2 or s[0] != ':') return error.InvalidSetting;
    const n = std.fmt.parseInt(u16, s[1..], 10) catch return error.InvalidSetting;
    if (n == 0) return error.InvalidSetting;
}

/// True for `http://` on a host that is not this machine: the links in mails (a password reset
/// among them) would then cross the network in the clear. The caller warns at startup.
pub fn plainHttpAppUrl(app_url: []const u8) bool {
    if (!std.mem.startsWith(u8, app_url, "http://")) return false;
    const rest = app_url["http://".len..];
    return !(std.mem.startsWith(u8, rest, "localhost") or std.mem.startsWith(u8, rest, "127.") or std.mem.startsWith(u8, rest, "[::1]"));
}

/// An integer setting that must lie in `min..max` (inclusive).
fn parseBounded(comptime T: type, v: ?[]const u8, default: T, min: T, max: T) Error!T {
    const n = try parseInt(T, v, default);
    if (n < min or n > max) return error.InvalidSetting;
    return n;
}

/// A value that may be missing: unset, empty, `null` and `(null)` all mean "none". No control characters
/// (the value goes into the body of a mail).
fn parseOptionalText(arena: std.mem.Allocator, v: ?[]const u8, max: usize) Error![]const u8 {
    const s = v orelse return "";
    if (s.len == 0 or isNull(s)) return "";
    if (s.len > max) return error.InvalidSetting;
    for (s) |ch| if (ch < 0x20 or ch == 0x7f) return error.InvalidSetting;
    return arena.dupe(u8, s);
}

/// Free text shown on the pages (escaped there); only its length is checked.
fn parseText(arena: std.mem.Allocator, v: ?[]const u8, default: []const u8, min: usize, max: usize) Error![]const u8 {
    const s = v orelse default;
    if (s.len < min or s.len > max) return error.InvalidSetting;
    return arena.dupe(u8, s);
}

/// `UI_BASE_PATH`: empty, or `/` plus one segment of `[A-Za-z0-9_-]` (1..32 bytes).
/// `/api` is refused: it would shadow `POST /api/upload`.
fn parseUiBasePath(arena: std.mem.Allocator, v: ?[]const u8) Error![]const u8 {
    const s = v orelse return "";
    if (s.len == 0) return "";
    if (s.len < 2 or s.len > 33 or s[0] != '/') return error.InvalidSetting;
    for (s[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return error.InvalidSetting;
    }
    if (std.ascii.eqlIgnoreCase(s, "/api")) return error.InvalidSetting;
    return arena.dupe(u8, s);
}

fn parseInt(comptime T: type, v: ?[]const u8, default: T) Error!T {
    const s = v orelse return default;
    return std.fmt.parseInt(T, s, 10) catch error.InvalidSetting;
}

/// `uploads.name` is varchar(32) and holds `<slug>.<ext>`: the slug needs room
/// for the dot and the longest extension, or uploads with that extension fail.
pub const max_slug_length = names.max_name_len - 1 - names.max_ext_len;

fn parseSlugLength(v: ?[]const u8) Error!usize {
    const n = try parseInt(usize, v, 3);
    if (n < 1 or n > max_slug_length) return error.InvalidSetting;
    return n;
}

/// Megabytes (10^6 bytes, as in uPste) to bytes; overflow is a configuration error.
fn parseMegabytes(v: ?[]const u8, default: u64) Error!u64 {
    const mb = try parseInt(u64, v, default);
    return std.math.mul(u64, mb, 1_000_000) catch error.InvalidSetting;
}

fn parseFlag(v: ?[]const u8, default: bool) Error!bool {
    const s = v orelse return default;
    return parseBool(s) orelse error.InvalidSetting;
}

/// Parses `.env` text (KEY=value lines, `#` comments, optional quotes) into
/// `map`. Keys already present in `map` are kept (the process environment wins).
pub fn parseDotenv(arena: std.mem.Allocator, text: []const u8, map: *std.StringHashMapUnmanaged([]const u8)) Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        var val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (val.len >= 2 and (val[0] == '"' or val[0] == '\'') and val[val.len - 1] == val[0]) {
            val = val[1 .. val.len - 1];
        }
        if (map.contains(key)) continue;
        try map.put(arena, try arena.dupe(u8, key), try arena.dupe(u8, val));
    }
}

const MapLookup = struct {
    map: *const std.StringHashMapUnmanaged([]const u8),
    pub fn get(self: MapLookup, key: []const u8) ?[]const u8 {
        return self.map.get(key);
    }
};

test "defaults and conversions follow .env.example" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var map: std.StringHashMapUnmanaged([]const u8) = .empty;
    try parseDotenv(arena,
        \\# comment
        \\DB_CONNECTION=mysql
        \\DB_DATABASE="upste"
        \\DB_USERNAME=zup
        \\DB_PASSWORD=pw=with=equals
        \\UPLOAD_URL=https://a.example.com
        \\SENDFILE_METHOD=x-accel
        \\STORAGE_PATH=/srv/upste/storage/app
        \\
    , &map);
    const cfg = try load(arena, MapLookup{ .map = &map });

    try std.testing.expectEqualStrings("upste", cfg.db_database);
    try std.testing.expectEqualStrings("pw=with=equals", cfg.db_password);
    try std.testing.expectEqual(@as(u16, 3306), cfg.db_port);
    try std.testing.expectEqualStrings("https://a.example.com/", cfg.upload_url);
    try std.testing.expectEqualStrings("a.example.com", cfg.upload_host);
    try std.testing.expectEqual(@as(usize, 3), cfg.slug_length);
    try std.testing.expectEqual(@as(u64, 20_000_000), cfg.per_upload_limit);
    try std.testing.expectEqual(@as(u64, 0), cfg.user_storage_quota);
    try std.testing.expect(cfg.require_user_approval);
    try std.testing.expect(!cfg.require_email_verification);
    try std.testing.expect(cfg.strip_exif);
    try std.testing.expect(cfg.thumbnails);
    try std.testing.expectEqual(@as(u8, 2), cfg.thumbnail_workers);
    try std.testing.expectEqual(Sendfile.x_accel, cfg.sendfile);
    try std.testing.expectEqualStrings("127.0.0.1", cfg.listen_host);
    try std.testing.expectEqual(@as(u16, 8080), cfg.listen_port);
    try std.testing.expectEqual(@as(usize, 2), cfg.trusted_proxies.len);
    try std.testing.expectEqualStrings("X-Forwarded-For", cfg.client_ip_header);
}

test "TRUSTED_PROXIES and CLIENT_IP_HEADER" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try loadWith(arena, "TRUSTED_PROXIES=172.18.0.0/16, 10.0.0.0/8\nCLIENT_IP_HEADER=CF-Connecting-IP\n");
    try std.testing.expectEqual(@as(usize, 2), cfg.trusted_proxies.len);
    try std.testing.expect(proxy.isTrusted(cfg.trusted_proxies, try proxy.parseAddr("172.18.3.4")));
    try std.testing.expect(!proxy.isTrusted(cfg.trusted_proxies, try proxy.parseAddr("127.0.0.1")));
    try std.testing.expectEqualStrings("CF-Connecting-IP", cfg.client_ip_header);
    // empty list: nobody is trusted
    try std.testing.expectEqual(@as(usize, 0), (try loadWith(arena, "TRUSTED_PROXIES=\n")).trusted_proxies.len);
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "TRUSTED_PROXIES=10.0.0.0/8,nope\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "CLIENT_IP_HEADER=\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "CLIENT_IP_HEADER=X Bad\n"));
}

test "UI settings: defaults, and bounds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const d = try loadWith(arena, "");
    try std.testing.expectEqualStrings("", d.ui_base_path);
    try std.testing.expectEqual(@as(u6, 10), d.password_hash_rounds);
    try std.testing.expectEqual(@as(u32, 120), d.session_lifetime_min);
    try std.testing.expectEqual(@as(u32, 20), d.login_rate_limit);
    try std.testing.expectEqual(@as(u32, 5), (try loadWith(arena, "LOGIN_RATE_LIMIT=5\n")).login_rate_limit);
    try std.testing.expectEqual(@as(u32, 10000), (try loadWith(arena, "LOGIN_RATE_LIMIT=10000\n")).login_rate_limit);
    for ([_][]const u8{ "LOGIN_RATE_LIMIT=0\n", "LOGIN_RATE_LIMIT=10001\n", "LOGIN_RATE_LIMIT=many\n" }) |bad| {
        try std.testing.expectError(error.InvalidSetting, loadWith(arena, bad));
    }
    try std.testing.expectEqualStrings("uPste", d.site_name);
    try std.testing.expectEqualStrings("Me", d.owner_name);
    try std.testing.expectEqualStrings("me@example.com", d.owner_email);

    const c = try loadWith(arena, "UI_BASE_PATH=/z\nPASSWORD_HASH_ROUNDS=12\nSESSION_LIFETIME=30\nSITE_NAME=My Host\nOWNER_NAME=Taro\nOWNER_EMAIL=taro@example.com\n");
    try std.testing.expectEqualStrings("/z", c.ui_base_path);
    try std.testing.expectEqual(@as(u6, 12), c.password_hash_rounds);
    try std.testing.expectEqual(@as(u32, 30), c.session_lifetime_min);
    try std.testing.expectEqualStrings("My Host", c.site_name);
    try std.testing.expectEqualStrings("Taro", c.owner_name);
    try std.testing.expectEqualStrings("taro@example.com", c.owner_email);

    try std.testing.expectEqualStrings("", (try loadWith(arena, "UI_BASE_PATH=\n")).ui_base_path);
    for ([_][]const u8{ "UI_BASE_PATH=z", "UI_BASE_PATH=/", "UI_BASE_PATH=/z/", "UI_BASE_PATH=/a/b", "UI_BASE_PATH=/a b", "UI_BASE_PATH=/api", "UI_BASE_PATH=/API", "UI_BASE_PATH=/ü" }) |bad| {
        try std.testing.expectError(error.InvalidSetting, loadWith(arena, bad));
    }
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "PASSWORD_HASH_ROUNDS=3\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "PASSWORD_HASH_ROUNDS=32\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "PASSWORD_HASH_ROUNDS=abc\n"));
    try std.testing.expectEqual(@as(u6, 4), (try loadWith(arena, "PASSWORD_HASH_ROUNDS=4\n")).password_hash_rounds);
    try std.testing.expectEqual(@as(u6, 31), (try loadWith(arena, "PASSWORD_HASH_ROUNDS=31\n")).password_hash_rounds);
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "SESSION_LIFETIME=0\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "SESSION_LIFETIME=1441\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "SITE_NAME=\n"));
}

test "captcha settings: off by default, the three providers, uPste's key names, a mistake stops the start" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect((try loadWith(arena, "")).captcha == null);
    // empty and Laravel's spellings of nothing count as unset
    try std.testing.expect((try loadWith(arena, "CAPTCHA_PROVIDER=null\nCAPTCHA_SITE_KEY=\n")).captcha == null);
    try std.testing.expect((try loadWith(arena, "CAPTCHA_PROVIDER=none\nCAPTCHA_SITE_KEY=a\nCAPTCHA_SECRET_KEY=b\n")).captcha == null);

    const t = (try loadWith(arena, "CAPTCHA_PROVIDER=Turnstile\nCAPTCHA_SITE_KEY=site\nCAPTCHA_SECRET_KEY=secret\n")).captcha.?;
    try std.testing.expectEqual(captcha.Provider.turnstile, t.provider);
    try std.testing.expectEqualStrings("site", t.site_key);
    try std.testing.expectEqualStrings("secret", t.secret_key);
    try std.testing.expectEqualStrings("https://challenges.cloudflare.com/turnstile/v0/siteverify", t.verify_url);
    const u = (try loadWith(arena, "CAPTCHA_PROVIDER=hcaptcha\nCAPTCHA_SITE_KEY=a\nCAPTCHA_SECRET_KEY=b\nCAPTCHA_VERIFY_URL=http://127.0.0.1:11080/siteverify\n")).captcha.?;
    try std.testing.expectEqualStrings("http://127.0.0.1:11080/siteverify", u.verify_url);

    // uPste's names: both, and only while CAPTCHA_PROVIDER says nothing
    const old = (try loadWith(arena, "RECAPTCHA_PUBLIC_KEY=pub\nRECAPTCHA_PRIVATE_KEY=priv\n")).captcha.?;
    try std.testing.expectEqual(captcha.Provider.recaptcha, old.provider);
    try std.testing.expectEqualStrings("pub", old.site_key);
    try std.testing.expectEqualStrings("priv", old.secret_key);
    // "Set either to null to disable recaptcha" (uPste's .env.example)
    try std.testing.expect((try loadWith(arena, "RECAPTCHA_PUBLIC_KEY=pub\nRECAPTCHA_PRIVATE_KEY=null\n")).captcha == null);
    try std.testing.expect((try loadWith(arena, "RECAPTCHA_PUBLIC_KEY=pub\n")).captcha == null);

    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "CAPTCHA_PROVIDER=captcha\nCAPTCHA_SITE_KEY=a\nCAPTCHA_SECRET_KEY=b\n"));
    try std.testing.expectError(error.MissingSetting, loadWith(arena, "CAPTCHA_PROVIDER=hcaptcha\nCAPTCHA_SITE_KEY=a\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "CAPTCHA_PROVIDER=hcaptcha\nCAPTCHA_SITE_KEY=a\nCAPTCHA_SECRET_KEY=b\nCAPTCHA_VERIFY_URL=ftp://x\n"));
}

test "mail settings: off by default, on with APP_URL and MAIL_HOST together" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const off = try loadWith(arena, "");
    try std.testing.expect(off.mail == null);
    try std.testing.expectEqualStrings("", off.app_url);
    // empty and Laravel's spellings of nothing count as unset
    const nothing = try loadWith(arena, "APP_URL=\nMAIL_HOST=null\n");
    try std.testing.expect(nothing.mail == null);

    const on = try loadWith(arena, "APP_URL=https://files.example.com/\nMAIL_HOST=smtp.example.com\nMAIL_FROM=noreply@example.com\n");
    try std.testing.expectEqualStrings("https://files.example.com", on.app_url);
    const m = on.mail.?;
    try std.testing.expectEqualStrings("smtp.example.com", m.host);
    try std.testing.expectEqual(@as(u16, 587), m.port);
    try std.testing.expectEqual(mail_settings.Encryption.starttls, m.encryption);
    try std.testing.expectEqualStrings("", m.username);
    try std.testing.expectEqualStrings("noreply@example.com", m.from);
    try std.testing.expectEqualStrings("", m.ca_file);

    const full = try loadWith(arena,
        \\APP_URL=http://localhost:8080
        \\MAIL_HOST=[::1]
        \\MAIL_PORT=465
        \\MAIL_ENCRYPTION=SSL
        \\MAIL_USERNAME=zup
        \\MAIL_PASSWORD=p#ss word
        \\MAIL_FROM=noreply@example.com
        \\MAIL_CA_FILE=/etc/zup/ca.pem
        \\
    );
    try std.testing.expectEqualStrings("http://localhost:8080", full.app_url);
    try std.testing.expectEqual(mail_settings.Encryption.smtps, full.mail.?.encryption);
    try std.testing.expectEqual(@as(u16, 465), full.mail.?.port);
    try std.testing.expectEqualStrings("[::1]", full.mail.?.host);
    try std.testing.expectEqualStrings("zup", full.mail.?.username);
    try std.testing.expectEqualStrings("p#ss word", full.mail.?.password);
    try std.testing.expectEqualStrings("/etc/zup/ca.pem", full.mail.?.ca_file);
}

test "mail settings: an OWNER_EMAIL that is not an address stops the start when mail is on, and is left alone when it is off" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const on = "APP_URL=https://files.example.com\nMAIL_HOST=smtp.example.com\nMAIL_FROM=noreply@example.com\n";
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, on ++ "OWNER_EMAIL=not an address\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, on ++ "OWNER_EMAIL=owner@\n"));
    const ok = try loadWith(arena, on ++ "OWNER_EMAIL=owner@example.com\n");
    try std.testing.expectEqualStrings("owner@example.com", ok.owner_email);
    // no mail, no notices: nothing to check (the value is only shown on the pages)
    const off = try loadWith(arena, "OWNER_EMAIL=not an address\n");
    try std.testing.expectEqualStrings("not an address", off.owner_email);
}

test "mail settings: one of APP_URL and MAIL_HOST without the other stops the start" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.MailSettingIncomplete, loadWith(arena, "APP_URL=https://files.example.com\n"));
    try std.testing.expectError(error.MailSettingIncomplete, loadWith(arena, "MAIL_HOST=smtp.example.com\nMAIL_FROM=a@example.com\n"));
    try std.testing.expectError(error.MailSettingIncomplete, loadWith(arena, "APP_URL=https://files.example.com\nMAIL_HOST=\n"));
}

test "mail settings: MAIL_ENCRYPTION" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "APP_URL=https://a.example.com\nMAIL_HOST=smtp.example.com\nMAIL_FROM=a@example.com\n";
    const enc = struct {
        fn of(a: std.mem.Allocator, extra: []const u8) Error!mail_settings.Encryption {
            const text = try std.fmt.allocPrint(a, "{s}{s}", .{ base, extra });
            return (try loadWith(a, text)).mail.?.encryption;
        }
    }.of;
    try std.testing.expectEqual(mail_settings.Encryption.starttls, try enc(arena, ""));
    try std.testing.expectEqual(mail_settings.Encryption.starttls, try enc(arena, "MAIL_ENCRYPTION=tls\n"));
    try std.testing.expectEqual(mail_settings.Encryption.starttls, try enc(arena, "MAIL_ENCRYPTION=TLS\n"));
    try std.testing.expectEqual(mail_settings.Encryption.smtps, try enc(arena, "MAIL_ENCRYPTION=ssl\n"));
    try std.testing.expectEqual(mail_settings.Encryption.none, try enc(arena, "MAIL_ENCRYPTION=null\n"));
    try std.testing.expectEqual(mail_settings.Encryption.none, try enc(arena, "MAIL_ENCRYPTION=(null)\n"));
    try std.testing.expectEqual(mail_settings.Encryption.none, try enc(arena, "MAIL_ENCRYPTION=\n"));
    try std.testing.expectError(error.InvalidSetting, enc(arena, "MAIL_ENCRYPTION=starttls\n"));
    try std.testing.expectError(error.InvalidSetting, enc(arena, "MAIL_ENCRYPTION=tlsv1\n"));
}

test "mail settings: values that would reach the URL or the protocol are refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "APP_URL=https://a.example.com\nMAIL_HOST=smtp.example.com\nMAIL_FROM=a@example.com\n";
    const bad_app = [_][]const u8{
        "ftp://a.example.com",         "a.example.com",             "https://",                "https://a.example.com/path",
        "https://a.example.com?x=1",   "https://a.example.com#x",   "https://u@a.example.com", "https://a.example.com:0",
        "https://a.example.com:99999", "https://a.example.com:80x", "https://a b.example.com", "https://-a.example.com",
        "https://[::1",                "https://[::1]x",
    };
    for (bad_app) |u| {
        const text = try std.fmt.allocPrint(arena, "APP_URL={s}\nMAIL_HOST=smtp.example.com\nMAIL_FROM=a@example.com\n", .{u});
        try std.testing.expectError(error.InvalidSetting, loadWith(arena, text));
    }
    const good_app = [_][]const u8{ "https://a.example.com", "http://a.example.com:8080/", "https://[::1]:8443", "http://localhost" };
    for (good_app) |u| {
        const text = try std.fmt.allocPrint(arena, "APP_URL={s}\nMAIL_HOST=smtp.example.com\nMAIL_FROM=a@example.com\n", .{u});
        _ = try loadWith(arena, text);
    }
    const bad_host = [_][]const u8{ "smtp.example.com/x", "u@smtp.example.com", "a b", "-x.example.com", "smtp.example.com:25", "[::1", "[]", "ex!ample.com" };
    for (bad_host) |h| {
        const text = try std.fmt.allocPrint(arena, "APP_URL=https://a.example.com\nMAIL_HOST={s}\nMAIL_FROM=a@example.com\n", .{h});
        try std.testing.expectError(error.InvalidSetting, loadWith(arena, text));
    }
    for ([_][]const u8{ "MAIL_PORT=0\n", "MAIL_PORT=65536\n", "MAIL_PORT=smtp\n" }) |extra| {
        const text = try std.fmt.allocPrint(arena, "{s}{s}", .{ head, extra });
        try std.testing.expectError(error.InvalidSetting, loadWith(arena, text));
    }
    // a password with no user name
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, head ++ "MAIL_PASSWORD=secret\n"));
    // a control character in a credential: the .env parser cannot carry one, so build the map by hand
    var map: std.StringHashMapUnmanaged([]const u8) = .empty;
    try parseDotenv(arena, "DB_CONNECTION=mysql\nDB_DATABASE=d\nDB_USERNAME=u\nSTORAGE_PATH=/s\n" ++ head, &map);
    try map.put(arena, "MAIL_USERNAME", "zup\r\nRCPT TO:<x@example.com>");
    try std.testing.expectError(error.InvalidSetting, load(arena, MapLookup{ .map = &map }));
    // MAIL_USERNAME=null is how a Laravel .env says "no authentication"
    const none = try loadWith(arena, head ++ "MAIL_USERNAME=null\nMAIL_PASSWORD=null\n");
    try std.testing.expectEqualStrings("", none.mail.?.username);
}

test "mail settings: MAIL_FROM is required and must be an address" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "APP_URL=https://a.example.com\nMAIL_HOST=smtp.example.com\n";
    try std.testing.expectError(error.MissingSetting, loadWith(arena, head));
    try std.testing.expectError(error.MissingSetting, loadWith(arena, head ++ "MAIL_FROM=\n"));
    for ([_][]const u8{ "noreply", "a b@example.com", "<a@example.com>", "Name <a@example.com>", "a@example" }) |from| {
        const text = try std.fmt.allocPrint(arena, "{s}MAIL_FROM={s}\n", .{ head, from });
        try std.testing.expectError(error.InvalidSetting, loadWith(arena, text));
    }
}

test "plainHttpAppUrl: http on another host is the one to warn about" {
    try std.testing.expect(plainHttpAppUrl("http://files.example.com"));
    try std.testing.expect(plainHttpAppUrl("http://192.0.2.1:8080"));
    try std.testing.expect(!plainHttpAppUrl("https://files.example.com"));
    try std.testing.expect(!plainHttpAppUrl("http://localhost:8080"));
    try std.testing.expect(!plainHttpAppUrl("http://127.0.0.1:8080"));
    try std.testing.expect(!plainHttpAppUrl("http://[::1]:8080"));
}

test "SENDFILE_METHOD=null means none; trailing slashes are normalised" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var map: std.StringHashMapUnmanaged([]const u8) = .empty;
    try parseDotenv(arena, "DB_CONNECTION=mysql\nDB_DATABASE=d\nDB_USERNAME=u\nSTORAGE_PATH=/s\nSENDFILE_METHOD=null\nUPLOAD_URL=https://a.example.com///\nLISTEN=127.0.0.1:9000\nREQUIRE_USER_APPROVAL=(false)\n", &map);
    const cfg = try load(arena, MapLookup{ .map = &map });
    try std.testing.expectEqual(Sendfile.none, cfg.sendfile);
    try std.testing.expectEqualStrings("https://a.example.com/", cfg.upload_url);
    try std.testing.expectEqual(@as(u16, 9000), cfg.listen_port);
    try std.testing.expect(!cfg.require_user_approval);
}

test "invalid and unsupported settings are rejected" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "DB_DATABASE=d\nDB_USERNAME=u\nSTORAGE_PATH=/s\n";

    var m1: std.StringHashMapUnmanaged([]const u8) = .empty;
    try parseDotenv(arena, "DB_CONNECTION=sqlite\n" ++ base, &m1);
    try std.testing.expectError(error.UnsupportedDb, load(arena, MapLookup{ .map = &m1 }));

    var m2: std.StringHashMapUnmanaged([]const u8) = .empty;
    try parseDotenv(arena, "DB_CONNECTION=mysql\nPER_UPLOAD_LIMIT=abc\n" ++ base, &m2);
    try std.testing.expectError(error.InvalidSetting, load(arena, MapLookup{ .map = &m2 }));

    var m3: std.StringHashMapUnmanaged([]const u8) = .empty;
    try parseDotenv(arena, "DB_CONNECTION=mysql\nSENDFILE_METHOD=x-weird\n" ++ base, &m3);
    try std.testing.expectError(error.InvalidSetting, load(arena, MapLookup{ .map = &m3 }));

    var m4: std.StringHashMapUnmanaged([]const u8) = .empty;
    try parseDotenv(arena, "DB_CONNECTION=mysql\nDB_DATABASE=d\n", &m4);
    try std.testing.expectError(error.MissingSetting, load(arena, MapLookup{ .map = &m4 }));
}

fn loadWith(arena: std.mem.Allocator, extra: []const u8) Error!Config {
    var map: std.StringHashMapUnmanaged([]const u8) = .empty;
    try parseDotenv(arena, "DB_CONNECTION=mysql\nDB_DATABASE=d\nDB_USERNAME=u\nSTORAGE_PATH=/s\n", &map);
    try parseDotenv(arena, extra, &map);
    return load(arena, MapLookup{ .map = &map });
}

test "UPLOAD_SLUG_LENGTH must be 1..21" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "UPLOAD_SLUG_LENGTH=0\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "UPLOAD_SLUG_LENGTH=22\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "UPLOAD_SLUG_LENGTH=31\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "UPLOAD_SLUG_LENGTH=18446744073709551615\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "UPLOAD_SLUG_LENGTH=-1\n"));
    try std.testing.expectEqual(@as(usize, 1), (try loadWith(arena, "UPLOAD_SLUG_LENGTH=1\n")).slug_length);
    try std.testing.expectEqual(@as(usize, 21), (try loadWith(arena, "UPLOAD_SLUG_LENGTH=21\n")).slug_length);
}

test "IRC_CHANNEL and IRC_SERVER: unset, empty and null mean none; control characters are refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const none = try loadWith(arena, "");
    try std.testing.expectEqualStrings("", none.irc_channel);
    try std.testing.expectEqualStrings("", none.irc_server);
    const nulls = try loadWith(arena, "IRC_CHANNEL=null\nIRC_SERVER=(null)\n");
    try std.testing.expectEqualStrings("", nulls.irc_channel);
    try std.testing.expectEqualStrings("", nulls.irc_server);
    const empty = try loadWith(arena, "IRC_CHANNEL=\nIRC_SERVER=\n");
    try std.testing.expectEqualStrings("", empty.irc_channel);
    const set = try loadWith(arena, "IRC_CHANNEL=#zup\nIRC_SERVER=irc.example.com\n");
    try std.testing.expectEqualStrings("#zup", set.irc_channel);
    try std.testing.expectEqualStrings("irc.example.com", set.irc_server);
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "IRC_CHANNEL=#a\tb\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "IRC_SERVER=a\x7fb\n"));
    const long: [101]u8 = @splat('a');
    const text = try std.fmt.allocPrint(arena, "IRC_CHANNEL={s}\n", .{long});
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, text));
}

test "PER_UPLOAD_LIMIT and USER_STORAGE_QUOTA overflow is a configuration error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "PER_UPLOAD_LIMIT=18446744073709551615\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "USER_STORAGE_QUOTA=18446744073710\n")); // *10^6 > 2^64
    // the largest value that still fits
    const cfg = try loadWith(arena, "PER_UPLOAD_LIMIT=18446744073709\nUSER_STORAGE_QUOTA=2\n");
    try std.testing.expectEqual(@as(u64, 18_446_744_073_709_000_000), cfg.per_upload_limit);
    try std.testing.expectEqual(@as(u64, 2_000_000), cfg.user_storage_quota);
}

test "existing keys win over .env contents" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var map: std.StringHashMapUnmanaged([]const u8) = .empty;
    try map.put(arena, "DB_HOST", "from-env");
    try parseDotenv(arena, "DB_HOST=from-file\nOTHER=1\n", &map);
    try std.testing.expectEqualStrings("from-env", map.get("DB_HOST").?);
    try std.testing.expectEqualStrings("1", map.get("OTHER").?);
}

test "OWNER_GPG is empty or an https URL" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("", (try loadWith(arena, "")).owner_gpg);
    try std.testing.expectEqualStrings("", (try loadWith(arena, "OWNER_GPG=null\n")).owner_gpg);
    try std.testing.expectEqualStrings("https://example.com/key.asc", (try loadWith(arena, "OWNER_GPG=https://example.com/key.asc\n")).owner_gpg);
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "OWNER_GPG=http://example.com/key.asc\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "OWNER_GPG=javascript:alert(1)\n"));
}

test "STRIP_EXIF: on by default, off with false, anything else is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "DB_CONNECTION=mysql\nDB_DATABASE=d\nDB_USERNAME=u\nSTORAGE_PATH=/s\n";
    const cases = [_]struct { extra: []const u8, want: ?bool }{
        .{ .extra = "", .want = true },
        .{ .extra = "STRIP_EXIF=true\n", .want = true },
        .{ .extra = "STRIP_EXIF=false\n", .want = false },
        .{ .extra = "STRIP_EXIF=(false)\n", .want = false },
        .{ .extra = "STRIP_EXIF=0\n", .want = null },
        .{ .extra = "STRIP_EXIF=\n", .want = null },
    };
    for (cases) |c| {
        var map: std.StringHashMapUnmanaged([]const u8) = .empty;
        try parseDotenv(arena, try std.mem.concat(arena, u8, &.{ base, c.extra }), &map);
        if (c.want) |want| {
            const cfg = try load(arena, MapLookup{ .map = &map });
            try std.testing.expectEqual(want, cfg.strip_exif);
        } else {
            try std.testing.expectError(error.InvalidSetting, load(arena, MapLookup{ .map = &map }));
        }
    }
}

test "THUMBNAILS and THUMBNAIL_WORKERS: on and 2 by default, a flag and 1 to 8, anything else is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "DB_CONNECTION=mysql\nDB_DATABASE=d\nDB_USERNAME=u\nSTORAGE_PATH=/s\n";
    const cases = [_]struct { extra: []const u8, on: ?bool, workers: u8 }{
        .{ .extra = "", .on = true, .workers = 2 },
        .{ .extra = "THUMBNAILS=false\n", .on = false, .workers = 2 },
        .{ .extra = "THUMBNAILS=true\nTHUMBNAIL_WORKERS=1\n", .on = true, .workers = 1 },
        .{ .extra = "THUMBNAIL_WORKERS=8\n", .on = true, .workers = 8 },
        .{ .extra = "THUMBNAILS=0\n", .on = null, .workers = 0 },
        .{ .extra = "THUMBNAIL_WORKERS=0\n", .on = null, .workers = 0 },
        .{ .extra = "THUMBNAIL_WORKERS=9\n", .on = null, .workers = 0 },
        .{ .extra = "THUMBNAIL_WORKERS=two\n", .on = null, .workers = 0 },
        .{ .extra = "THUMBNAIL_WORKERS=\n", .on = null, .workers = 0 },
    };
    for (cases) |c| {
        var map: std.StringHashMapUnmanaged([]const u8) = .empty;
        try parseDotenv(arena, try std.mem.concat(arena, u8, &.{ base, c.extra }), &map);
        if (c.on) |on| {
            const cfg = try load(arena, MapLookup{ .map = &map });
            try std.testing.expectEqual(on, cfg.thumbnails);
            try std.testing.expectEqual(c.workers, cfg.thumbnail_workers);
        } else {
            try std.testing.expectError(error.InvalidSetting, load(arena, MapLookup{ .map = &map }));
        }
    }
}

test "connection guard settings: defaults and bounds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const d = try loadWith(arena, "");
    try std.testing.expectEqual(@as(u32, 10), d.header_timeout);
    try std.testing.expectEqual(@as(u32, 120), d.keepalive_timeout);
    try std.testing.expectEqual(@as(u32, 30), d.io_timeout);
    try std.testing.expectEqual(@as(u32, 600), d.body_timeout);
    try std.testing.expectEqual(@as(u32, 256), d.max_connections);
    try std.testing.expectEqual(@as(u32, 32), d.max_connections_per_ip);
    try std.testing.expectEqual(@as(u32, 64), d.max_requests_per_ip);
    try std.testing.expectEqual(@as(u32, 60), d.upload_rate_limit);
    try std.testing.expectEqual(@as(u32, 10), d.upload_failure_limit);

    const c = try loadWith(arena, "HEADER_TIMEOUT=1\nKEEPALIVE_TIMEOUT=86400\nMAX_CONNECTIONS=0\nUPLOAD_RATE_LIMIT=0\n");
    try std.testing.expectEqual(@as(u32, 1), c.header_timeout);
    try std.testing.expectEqual(@as(u32, 86400), c.keepalive_timeout);
    try std.testing.expectEqual(@as(u32, 0), c.max_connections);
    try std.testing.expectEqual(@as(u32, 0), c.upload_rate_limit);

    for ([_]u32{ 0, 65535 }) |n| {
        const text = try std.fmt.allocPrint(arena, "MAX_REQUESTS_PER_IP={d}\n", .{n});
        try std.testing.expectEqual(n, (try loadWith(arena, text)).max_requests_per_ip);
    }

    for ([_][]const u8{
        "HEADER_TIMEOUT=0\n",        "KEEPALIVE_TIMEOUT=0\n",        "IO_TIMEOUT=86401\n",
        "BODY_TIMEOUT=x\n",          "MAX_CONNECTIONS=65536\n",      "MAX_CONNECTIONS_PER_IP=-1\n",
        "UPLOAD_RATE_LIMIT=10001\n", "UPLOAD_FAILURE_LIMIT=10001\n", "MAX_REQUESTS_PER_IP=65536\n",
    }) |bad| {
        try std.testing.expectError(error.InvalidSetting, loadWith(arena, bad));
    }
}

test "LOG_FORMAT is logfmt or json, ACCESS_LOG a flag" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = try loadWith(arena, "");
    try std.testing.expectEqual(logging.Format.logfmt, d.log_format);
    try std.testing.expect(d.access_log);
    const set = try loadWith(arena, "LOG_FORMAT=json\nACCESS_LOG=false\n");
    try std.testing.expectEqual(logging.Format.json, set.log_format);
    try std.testing.expect(!set.access_log);
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "LOG_FORMAT=text\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "LOG_FORMAT=\n"));
    try std.testing.expectError(error.InvalidSetting, loadWith(arena, "ACCESS_LOG=maybe\n"));
}
