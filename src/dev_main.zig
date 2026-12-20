//! Development server: the real HTTP layer on top of the in-memory fake DB.
//! `zig build dev-build && zig-out/bin/zup-dev <storage dir>`, then curl
//! against 127.0.0.1:18080 (Host: files.localhost serves uploads).
//! Not part of the production binary.
const std = @import("std");
const Io = std.Io;
const Config = @import("config.zig").Config;
const debounce_mod = @import("debounce.zig");
const FakeDb = @import("fake_db.zig").FakeDb;
const password = @import("web/password.zig");
const server = @import("server.zig");
const web = @import("web/ui.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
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

    var app: server.App(FakeDb) = .{ .gpa = init.gpa, .io = io, .cfg = &cfg, .db = &db, .root = root, .debounce = &debounce, .ui = &ui_state };
    const addr = try Io.net.IpAddress.parse(cfg.listen_host, cfg.listen_port);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    std.log.info("dev server on {s}:{d}, key=devkey, UI login dev@example.com / devpass", .{ cfg.listen_host, cfg.listen_port });
    app.serve(&listener);
}
