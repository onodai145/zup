//! Development server: the real HTTP layer on top of the in-memory fake DB.
//! `zig build dev-build && zig-out/bin/zup-dev <storage dir>`, then curl
//! against 127.0.0.1:18080 (Host: files.localhost serves uploads).
//! Not part of the production binary.
const std = @import("std");
const Io = std.Io;
const Config = @import("config.zig").Config;
const debounce_mod = @import("debounce.zig");
const FakeDb = @import("fake_db.zig").FakeDb;
const logging = @import("logging.zig");
const password = @import("web/password.zig");
const proxy = @import("proxy.zig");
const refused = @import("refused.zig");
const server = @import("server.zig");
const conn_guard = @import("conn_guard.zig");
const GuardIo = @import("guard_io.zig").GuardIo;
const upload_limit = @import("upload_limit.zig");
const web = @import("web/ui.zig");

/// dusty's debug lines hold the request's URL, and with it `?key=` (web framework spec, section 5).
pub const std_options: std.Options = .{
    .log_scope_levels = &.{.{ .scope = .dusty, .level = .info }},
    .logFn = logging.logFn,
};

pub fn main(init: std.process.Init) !void {
    var guard_io: GuardIo = .init(init.gpa, .{ .argv0 = .init(init.minimal.args), .environ = init.minimal.environ });
    defer guard_io.deinit();
    const io = guard_io.io();
    var args = init.minimal.args.iterate();
    _ = args.next();
    const storage_dir = args.next() orelse return error.UsageStorageDirRequired;

    var cfg: Config = .{
        .db_host = "",
        .db_port = 3306,
        .db_database = "",
        .db_username = "",
        .db_password = "",
        .upload_url = "http://files.localhost:18080/",
        .upload_host = "files.localhost",
        .slug_length = 3,
        .per_upload_limit = 1_000_000,
        .user_storage_quota = 0,
        .require_user_approval = true,
        .require_email_verification = false,
        .sendfile = .none,
        .storage_path = storage_dir,
        .listen_host = "127.0.0.1",
        .listen_port = 18080,
        .password_hash_rounds = 4,
    };

    // Settings for tests: KEY=VALUE after the storage directory.
    while (args.next()) |arg| {
        const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return error.BadSetting;
        const key = arg[0..eq];
        const value = arg[eq + 1 ..];
        if (std.mem.eql(u8, key, "TRUSTED_PROXIES")) {
            cfg.trusted_proxies = try proxy.parseCidrList(init.arena.allocator(), value);
            continue;
        }
        if (std.mem.eql(u8, key, "ACCESS_LOG")) {
            cfg.access_log = !std.mem.eql(u8, value, "false");
            continue;
        }
        const n = try std.fmt.parseInt(u32, value, 10);
        if (std.mem.eql(u8, key, "PER_UPLOAD_LIMIT")) cfg.per_upload_limit = @as(u64, n) * 1_000_000 //
        else if (std.mem.eql(u8, key, "HEADER_TIMEOUT")) cfg.header_timeout = n //
        else if (std.mem.eql(u8, key, "KEEPALIVE_TIMEOUT")) cfg.keepalive_timeout = n //
        else if (std.mem.eql(u8, key, "IO_TIMEOUT")) cfg.io_timeout = n //
        else if (std.mem.eql(u8, key, "BODY_TIMEOUT")) cfg.body_timeout = n //
        else if (std.mem.eql(u8, key, "MAX_CONNECTIONS")) cfg.max_connections = n //
        else if (std.mem.eql(u8, key, "MAX_CONNECTIONS_PER_IP")) cfg.max_connections_per_ip = n //
        else if (std.mem.eql(u8, key, "MAX_REQUESTS_PER_IP")) cfg.max_requests_per_ip = n //
        else if (std.mem.eql(u8, key, "UPLOAD_RATE_LIMIT")) cfg.upload_rate_limit = n //
        else if (std.mem.eql(u8, key, "UPLOAD_FAILURE_LIMIT")) cfg.upload_failure_limit = n //
        else return error.BadSetting;
    }

    var db = FakeDb.init(init.gpa);
    defer db.deinit();
    try db.addUser("devkey", .{ .id = 1, .admin = true, .enabled = true, .banned = false, .confirmed = true });
    // Web UI: sign in as dev@example.com / devpass (the hash is made at startup).
    const dev_hash = try password.hash(io, "devpass", cfg.password_hash_rounds);
    try db.addLogin(.{ .id = 1, .name = "dev", .email = "dev@example.com", .apikey = "devkey", .password = &dev_hash, .admin = true });
    var ui_state = try web.State.init(init.gpa, io, &cfg);
    defer ui_state.deinit();

    const root = try Io.Dir.cwd().openDir(io, storage_dir, .{});
    var debounce = debounce_mod.ViewDebounce.init(init.gpa);
    defer debounce.deinit();

    var guard = conn_guard.Guard.init(init.gpa, .{
        .header_ms = @as(i64, cfg.header_timeout) * 1000,
        .keepalive_ms = @as(i64, cfg.keepalive_timeout) * 1000,
        .io_ms = @as(i64, cfg.io_timeout) * 1000,
        .body_ms = @as(i64, cfg.body_timeout) * 1000,
        .max_total = cfg.max_connections,
        .max_per_source = cfg.max_connections_per_ip,
        .max_per_client = cfg.max_requests_per_ip,
    });
    defer guard.deinit();
    var refusals: refused.Log = .{};
    if (cfg.access_log) guard.refusals = &refusals;
    guard_io.watch(&guard, cfg.trusted_proxies, cfg.client_ip_header);
    var uploads = upload_limit.UploadLimits.init(init.gpa, cfg.upload_rate_limit, cfg.upload_failure_limit);
    defer uploads.deinit();
    var app: server.App(FakeDb) = .{ .gpa = init.gpa, .io = io, .cfg = &cfg, .db = &db, .root = root, .debounce = &debounce, .ui = &ui_state, .guard_io = &guard_io, .uploads = &uploads };
    const addr = try Io.net.IpAddress.parse(cfg.listen_host, cfg.listen_port);
    const announce = try std.fmt.allocPrint(init.arena.allocator(), "dev server on {s}:{d}, key=devkey, UI login dev@example.com / devpass", .{ cfg.listen_host, cfg.listen_port });
    try app.serve(addr, announce);
}
