const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });

    const exe = b.addExecutable(.{
        .name = "zup",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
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
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
