//! zup: uPste-compatible file host (core stage). See docs/superpowers/specs.
const std = @import("std");
const Io = std.Io;
const captcha = @import("captcha.zig");
const config = @import("config.zig");
const debounce_mod = @import("debounce.zig");
const listen = @import("listen.zig");
const logging = @import("logging.zig");
const mysql = @import("db/mysql.zig");
const outbox = @import("mail/outbox.zig");
const server = @import("server.zig");
const conn_guard = @import("conn_guard.zig");
const GuardIo = @import("guard_io.zig").GuardIo;
const refused = @import("refused.zig");
const upload_limit = @import("upload_limit.zig");
const smtp_curl = @import("mail/smtp_curl.zig");
const verify_curl = @import("captcha/verify_curl.zig");
const storage = @import("storage.zig");
const build_version = @import("version.zig");
const web = @import("web/ui.zig");
const image_worker = @import("image/worker.zig");
const image_runner = @import("image/runner.zig");
const image_selftest = @import("image/selftest.zig");
const image_thumbnails = @import("image/thumbnails.zig");

const log = std.log.scoped(.zup);

/// dusty's debug lines hold the request's URL, and with it `?key=` (web framework spec, section 5).
pub const std_options: std.Options = .{
    .log_scope_levels = &.{.{ .scope = .dusty, .level = .info }},
    .logFn = logging.logFn,
};

/// Environment variables plus `.env` from the working directory (if any).
/// Real environment variables win over the file, as in Laravel.
const Settings = struct {
    map: std.StringHashMapUnmanaged([]const u8) = .empty,
    pub fn get(self: Settings, key: []const u8) ?[]const u8 {
        return self.map.get(key);
    }
};

pub fn main(init: std.process.Init) !void {
    // The image worker is this binary started with `image-worker` (3a spec, section 5.1). It must come
    // before anything that reads the environment, a file or the settings: it is the confined process.
    {
        var args = init.minimal.args.iterate();
        _ = args.next();
        if (args.next()) |a| if (std.mem.eql(u8, a, "image-worker")) image_worker.run();
    }
    // The whole process runs on one `Io`, which puts the connection guard under the server's sockets.
    var guard_io: GuardIo = .init(init.gpa, .{ .argv0 = .init(init.minimal.args), .environ = init.minimal.environ });
    defer guard_io.deinit();
    const io = guard_io.io();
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
    // Before the first line. A value that is not a format is left for `config.load` to refuse.
    if (settings.get("LOG_FORMAT")) |v| if (logging.parseFormat(v)) |f| logging.setFormat(f);
    log.info("zup {s}", .{build_version.string});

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

    if (cfg.mail) |m| {
        log.info("mail is on: {s}:{d} ({s}), links point at {s}", .{ m.host, m.port, @tagName(m.encryption), cfg.app_url });
        if (m.encryption == .none) log.warn("MAIL_ENCRYPTION is off: mail, and the SMTP password if there is one, cross the network in the clear", .{});
        if (config.plainHttpAppUrl(cfg.app_url)) log.warn("APP_URL is http:// on a host that is not this machine: the links in mails would cross the network in the clear", .{});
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

    // The queue and its worker (spec 2d, section 4.2). The queue stays where it is: the worker holds its address.
    var smtp: smtp_curl.Smtp = undefined;
    var mail_queue: outbox.Outbox = undefined;
    // Each stage is undone on its own, however far the start got.
    var curl_ready = false;
    var queue_ready = false;
    defer {
        if (queue_ready) mail_queue.deinit();
        if (curl_ready) smtp_curl.globalCleanup();
    }
    // libcurl is shared by the mail and by the captcha (3b spec, section 6.1).
    if (cfg.mail != null or cfg.captcha != null) {
        try smtp_curl.globalInit();
        curl_ready = true;
    }
    if (cfg.mail != null) {
        smtp = .{ .gpa = init.gpa, .io = io, .settings = &cfg.mail.?, .site_name = cfg.site_name };
        mail_queue = try outbox.Outbox.init(init.gpa, io, smtp.deliverer(), outbox.default_capacity);
        queue_ready = true;
        try mail_queue.start();
        ui_state.mail = &mail_queue;
    }

    // The captcha of the registration and of the reset request (3b spec, section 6).
    var captcha_http: verify_curl.Http = .{};
    var captcha_checker: captcha.Checker = undefined;
    if (cfg.captcha) |s| {
        captcha_checker = .{ .settings = s, .verify = captcha_http.verifier() };
        ui_state.captcha = &captcha_checker;
        log.info("captcha: on ({s})", .{@tagName(s.provider)});
        if (captcha.plainHttp(s.verify_url)) log.warn("captcha: CAPTCHA_VERIFY_URL is plain http: for tests only", .{});
        if (cfg.mail == null) log.warn("captcha: the registration and the reset request pages exist only while mail is on (APP_URL and MAIL_HOST): there is nothing for the captcha to protect", .{});
    }

    // The image worker (3a spec, sections 5.1 and 5.4): on only if it does its work under its own sandbox.
    var thumbnails: image_runner.Runner = undefined;
    var thumbnail_service: image_thumbnails.Service = undefined;
    var thumbnail_service_ready = false;
    defer if (thumbnail_service_ready) thumbnail_service.deinit();
    if (!cfg.thumbnails) {
        log.info("thumbnail: disabled: THUMBNAILS is false", .{});
    } else if (!image_selftest.supported) {
        log.warn("thumbnail: disabled: no sandbox for the image worker on this platform", .{});
    } else {
        thumbnails = image_runner.Runner.init(io, .{
            .argv = &.{ "/proc/self/exe", "image-worker" },
            .workers = cfg.thumbnail_workers,
        });
        if (image_selftest.check(&thumbnails, init.gpa)) |p| {
            log.warn("thumbnail: disabled: the image worker failed its check on a {s} picture: {s}", .{ p.picture, p.why });
        } else {
            thumbnail_service = try image_thumbnails.Service.init(init.gpa, io, root, &thumbnails, image_thumbnails.default_memory);
            thumbnail_service_ready = true;
            ui_state.thumbs = &thumbnail_service;
            log.info("thumbnails are on ({d} image workers)", .{cfg.thumbnail_workers});
        }
    }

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
    var app: server.App(mysql.Db) = .{ .gpa = init.gpa, .io = io, .cfg = &cfg, .db = &db, .root = root, .debounce = &debounce, .ui = &ui_state, .guard_io = &guard_io, .uploads = &uploads };
    const announce = try std.fmt.allocPrint(arena, "listening on {s}:{d}, uploads at {s}, web UI at {s}/", .{ cfg.listen_host, cfg.listen_port, cfg.upload_url, cfg.ui_base_path });
    try app.serve(addr, announce);
}
