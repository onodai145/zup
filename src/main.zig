//! zup: uPste-compatible file host (core stage). See docs/superpowers/specs.
const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const debounce_mod = @import("debounce.zig");
const listen = @import("listen.zig");
const mysql = @import("db/mysql.zig");
const server = @import("server.zig");
const storage = @import("storage.zig");
const web = @import("web/ui.zig");

const log = std.log.scoped(.zup);

/// Environment variables plus `.env` from the working directory (if any).
/// Real environment variables win over the file, as in Laravel.
const Settings = struct {
    map: std.StringHashMapUnmanaged([]const u8) = .empty,
    pub fn get(self: Settings, key: []const u8) ?[]const u8 {
        return self.map.get(key);
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    var settings: Settings = .{};
    var env_it = init.environ_map.iterator();
    while (env_it.next()) |e| {
        try settings.map.put(arena, try arena.dupe(u8, e.key_ptr.*), try arena.dupe(u8, e.value_ptr.*));
    }
    if (Io.Dir.cwd().readFileAlloc(io, ".env", arena, .limited(64 * 1024))) |text| {
        try config.parseDotenv(arena, text, &settings.map);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const cfg = config.load(arena, settings) catch |err| {
        log.err("invalid configuration: {s}", .{@errorName(err)});
        return err;
    };
    // Checked first: nothing is opened or swept for a configuration that cannot run.
    const addr = listen.parse(cfg.listen_host, cfg.listen_port) catch {
        log.err("LISTEN must be an IP address or localhost (got {s})", .{cfg.listen_host});
        return error.InvalidListenAddress;
    };
    if (!listen.isLoopback(addr)) {
        log.warn("listening on a non-loopback address ({s}): put a reverse proxy in front and do not expose zup to the internet directly", .{cfg.listen_host});
    }

    var db = try mysql.Db.init(init.gpa, io, .{
        .host = cfg.db_host,
        .port = cfg.db_port,
        .database = cfg.db_database,
        .username = cfg.db_username,
        .password = cfg.db_password,
    });
    defer db.deinit();

    const root = try Io.Dir.cwd().openDir(io, cfg.storage_path, .{});
    defer root.close(io);
    const swept = try storage.sweepTemp(io, root, 3600);
    if (swept > 0) log.info("removed {d} stale temp file(s)", .{swept});
    var debounce = debounce_mod.ViewDebounce.init(init.gpa);
    defer debounce.deinit();

    var ui_state = try web.State.init(init.gpa, io, &cfg);
    defer ui_state.deinit();

    var app: server.App(mysql.Db) = .{ .gpa = init.gpa, .io = io, .cfg = &cfg, .db = &db, .root = root, .debounce = &debounce, .ui = &ui_state };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    log.info("listening on {s}:{d}, uploads at {s}, web UI at {s}/", .{ cfg.listen_host, cfg.listen_port, cfg.upload_url, cfg.ui_base_path });
    app.serve(&listener);
}
