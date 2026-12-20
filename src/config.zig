//! Configuration, same variable names and semantics as uPste's .env.
//! See spec section 5. Pure: values come from a `lookup` callable so tests
//! need no process environment.
const std = @import("std");
const names = @import("names.zig");
const proxy = @import("proxy.zig");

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
    sendfile: Sendfile,
    storage_path: []const u8,
    listen_host: []const u8,
    listen_port: u16,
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
    site_name: []const u8 = "uPste",
    owner_name: []const u8 = "Me",
    owner_email: []const u8 = "me@example.com",
    /// URL of the key to encrypt security reports with (`OWNER_GPG`); empty: none.
    owner_gpg: []const u8 = "",
};

pub const Error = error{ MissingSetting, InvalidSetting, UnsupportedDb, OutOfMemory };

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
    const site_name = try parseText(arena, lookup.get("SITE_NAME"), "uPste", 1, 100);
    const owner_name = try parseText(arena, lookup.get("OWNER_NAME"), "Me", 1, 255);
    const owner_email = try parseText(arena, lookup.get("OWNER_EMAIL"), "me@example.com", 1, 255);
    const owner_gpg = blk: {
        const v = lookup.get("OWNER_GPG") orelse break :blk "";
        if (v.len == 0 or isNull(v)) break :blk "";
        if (!std.mem.startsWith(u8, v, "https://") or v.len > 500) return error.InvalidSetting;
        break :blk try arena.dupe(u8, v);
    };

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
        .sendfile = sendfile,
        .storage_path = try arena.dupe(u8, lookup.get("STORAGE_PATH") orelse return error.MissingSetting),
        .listen_host = try arena.dupe(u8, listen_host),
        .listen_port = listen_port,
        .trusted_proxies = trusted_proxies,
        .client_ip_header = try arena.dupe(u8, client_ip_header),
        .ui_base_path = ui_base_path,
        .password_hash_rounds = password_hash_rounds,
        .session_lifetime_min = session_lifetime_min,
        .login_rate_limit = login_rate_limit,
        .site_name = site_name,
        .owner_name = owner_name,
        .owner_email = owner_email,
        .owner_gpg = owner_gpg,
    };
}

/// An integer setting that must lie in `min..max` (inclusive).
fn parseBounded(comptime T: type, v: ?[]const u8, default: T, min: T, max: T) Error!T {
    const n = try parseInt(T, v, default);
    if (n < min or n > max) return error.InvalidSetting;
    return n;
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
