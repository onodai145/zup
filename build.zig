const std = @import("std");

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

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const mariadb: Mariadb = .{
        .include_dir = b.option([]const u8, "mariadb-include", "Directory holding mysql.h (default /usr/include/mariadb)") orelse "/usr/include/mariadb",
        .lib_dir = b.option([]const u8, "mariadb-libdir", "Directory holding libmariadb.so (default: system)"),
    };

    const exe = b.addExecutable(.{
        .name = "zup",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    linkMariadb(b, exe.root_module, mariadb, target, optimize);
    b.installArtifact(exe);

    const dev = b.addExecutable(.{
        .name = "zup-dev",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/dev_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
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
    b.step("test-db", "Run MySQL integration tests (needs scripts/test-db.sh start)").dependOn(&b.addRunArtifact(db_tests).step);

    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
