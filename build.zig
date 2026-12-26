const std = @import("std");
const zt = @import("zt");
const zon = @import("build.zig.zon");

const Mariadb = struct {
    include_dir: []const u8,
    lib_dir: ?[]const u8,
};

/// Makes MariaDB Connector/C available to `m` as `@import("c")` (translate-c
/// of src/db/c.h) and links libmariadb. Defaults match Arch/Debian packages;
/// override with -Dmariadb-include / -Dmariadb-libdir for out-of-tree setups.
fn linkMariadb(b: *std.Build, m: *std.Build.Module, cfg: Mariadb, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const tc = b.addTranslateC(.{ .root_source_file = b.path("src/db/c.h"), .target = target, .optimize = optimize });
    tc.addIncludePath(.{ .cwd_relative = cfg.include_dir });
    m.addImport("c", tc.createModule());
    m.link_libc = true;
    if (cfg.lib_dir) |d| m.addLibraryPath(.{ .cwd_relative = d });
    m.linkSystemLibrary("mariadb", .{ .use_pkg_config = .no });
}

const Curl = struct {
    /// Null: the compiler's default include directories. Debian and Ubuntu put curl/curl.h under
    /// /usr/include/<multiarch triplet>/ (x86_64-linux-gnu, aarch64-linux-gnu): name that directory here.
    include_dir: ?[]const u8,
    lib_dir: ?[]const u8,
};

/// Makes libcurl available to `m` as `@import("curl")` (translate-c of src/mail/c.h) and links it.
/// Override with -Dcurl-include / -Dcurl-libdir for out-of-tree setups.
fn linkCurl(b: *std.Build, m: *std.Build.Module, cfg: Curl, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const tc = b.addTranslateC(.{ .root_source_file = b.path("src/mail/c.h"), .target = target, .optimize = optimize });
    if (cfg.include_dir) |d| tc.addIncludePath(.{ .cwd_relative = d });
    m.addImport("curl", tc.createModule());
    m.link_libc = true;
    if (cfg.lib_dir) |d| m.addLibraryPath(.{ .cwd_relative = d });
    m.linkSystemLibrary("curl", .{ .use_pkg_config = .no });
}

const Image = struct {
    include_dir: ?[]const u8,
    lib_dir: ?[]const u8,
};

/// Makes libjpeg, libpng and giflib available to `m` as `@import("imgc")` (translate-c of src/image/c.h).
fn linkImage(b: *std.Build, m: *std.Build.Module, cfg: Image, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const tc = b.addTranslateC(.{ .root_source_file = b.path("src/image/c.h"), .target = target, .optimize = optimize });
    if (cfg.include_dir) |d| tc.addIncludePath(.{ .cwd_relative = d });
    m.addImport("imgc", tc.createModule());
    m.link_libc = true;
    if (cfg.lib_dir) |d| m.addLibraryPath(.{ .cwd_relative = d });
    inline for (.{ "jpeg", "png", "gif" }) |l| m.linkSystemLibrary(l, .{ .use_pkg_config = .no });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const mariadb: Mariadb = .{
        .include_dir = b.option([]const u8, "mariadb-include", "Directory holding mysql.h (default /usr/include/mariadb)") orelse "/usr/include/mariadb",
        .lib_dir = b.option([]const u8, "mariadb-libdir", "Directory holding libmariadb.so (default: system)"),
    };

    const curl: Curl = .{
        .include_dir = b.option([]const u8, "curl-include", "Directory holding curl/curl.h (default: the compiler's system directories)"),
        .lib_dir = b.option([]const u8, "curl-libdir", "Directory holding libcurl.so (default: system)"),
    };

    const image: Image = .{
        .include_dir = b.option([]const u8, "image-include", "Directory holding jpeglib.h, png.h and gif_lib.h (default: the compiler's system directories)"),
        .lib_dir = b.option([]const u8, "image-libdir", "Directory holding libjpeg, libpng and libgif (default: system)"),
    };

    // The version comes from build.zig.zon, the one place it is written down (spec 2026-12-24, section 4).
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", zon.version);

    // The HTTP server and the matching of the UI's paths (spec 2026-12-26-zup-web-framework, section 3).
    const dusty = b.dependency("dusty", .{ .target = target, .optimize = optimize }).module("dusty");

    // The UI's templates (web framework spec, section 7). Each `.zt` is compiled into a `.zig` file next to it, so
    // what imports them is compiled after `templates`.
    const zt_dep = b.dependency("zt", .{ .target = target, .optimize = optimize });
    const zt_module = zt_dep.module("zt");
    const templates = zt.addTemplates(b, zt_dep, &.{
        b.path("src/web/views/account.zt"),
        b.path("src/web/views/admin.zt"),
        b.path("src/web/views/captcha.zt"),
        b.path("src/web/views/layout.zt"),
        b.path("src/web/views/pages.zt"),
        b.path("src/web/views/password.zt"),
        b.path("src/web/views/register.zt"),
        b.path("src/web/views/requests.zt"),
        b.path("src/web/views/uploads.zt"),
    });

    const worker = b.addExecutable(.{
        .name = "zup-image-worker",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/image/worker_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    linkImage(b, worker.root_module, image, target, optimize);
    const probe = b.addExecutable(.{
        .name = "zup-sandbox-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/image/sandbox_probe.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    probe.root_module.link_libc = true;

    const exe = b.addExecutable(.{
        .name = "zup",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    linkMariadb(b, exe.root_module, mariadb, target, optimize);
    linkCurl(b, exe.root_module, curl, target, optimize);
    linkImage(b, exe.root_module, image, target, optimize);
    exe.root_module.addImport("dusty", dusty);
    exe.root_module.addOptions("build_options", build_options);
    exe.root_module.addImport("zt", zt_module);
    exe.step.dependOn(templates);
    b.installArtifact(exe);

    const dev = b.addExecutable(.{
        .name = "zup-dev",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/dev_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    dev.root_module.addImport("dusty", dusty);
    dev.root_module.addImport("zt", zt_module);
    dev.step.dependOn(templates);
    const install_dev = b.addInstallArtifact(dev, .{});
    b.step("dev-build", "Build zig-out/bin/zup-dev (in-memory DB dev server)").dependOn(&install_dev.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/all_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const db_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/db_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    linkMariadb(b, db_tests.root_module, mariadb, target, optimize);
    const run_db_tests = b.addRunArtifact(db_tests);
    // The database is outside the build graph: without this a change to tests/schema.sql (a grant, a
    // column) would not run the tests again.
    run_db_tests.has_side_effects = true;
    b.step("test-db", "Run MySQL integration tests (needs scripts/test-db.sh start)").dependOn(&run_db_tests.step);

    const mail_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mail_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    linkCurl(b, mail_tests.root_module, curl, target, optimize);
    const run_mail_tests = b.addRunArtifact(mail_tests);
    // The tests read the throwaway CA that scripts/test-mail.sh made, by a path under the project.
    run_mail_tests.setCwd(b.path("."));
    // The receivers are outside the build graph: without this the run is cached and never repeated.
    run_mail_tests.has_side_effects = true;
    b.step("test-mail", "Run SMTP integration tests (needs scripts/test-mail.sh start)").dependOn(&run_mail_tests.step);

    const captcha_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/captcha_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    linkCurl(b, captcha_tests.root_module, curl, target, optimize);
    const run_captcha_tests = b.addRunArtifact(captcha_tests);
    // The fake provider is outside the build graph: without this the run is cached and never repeated.
    run_captcha_tests.has_side_effects = true;
    b.step("test-captcha", "Run the captcha provider call tests (needs scripts/test-captcha.sh start)").dependOn(&run_captcha_tests.step);

    const worker_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/image/worker_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const worker_options = b.addOptions();
    worker_options.addOptionPath("worker_path", worker.getEmittedBin());
    worker_options.addOptionPath("probe_path", probe.getEmittedBin());
    worker_tests.root_module.addOptions("worker_options", worker_options);
    const run_worker_tests = b.addRunArtifact(worker_tests);
    b.step("test-image", "Run the image worker and sandbox tests (need libjpeg, libpng and giflib)").dependOn(&run_worker_tests.step);

    tests.root_module.addImport("dusty", dusty);
    tests.root_module.addOptions("build_options", build_options);
    tests.root_module.addImport("zt", zt_module);
    tests.step.dependOn(templates);
    const run_tests = b.addRunArtifact(tests);
    // version.zig reads build.zig.zon by a path under the project.
    run_tests.setCwd(b.path("."));
    // The template rules of web/pages.zig read the sources; a file that nothing compiles changes no test binary.
    run_tests.has_side_effects = true;
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
