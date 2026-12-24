//! The version of this build: the `.version` of build.zig.zon, which build.zig hands over as a build option.
const std = @import("std");
const build_options = @import("build_options");

pub const string: []const u8 = build_options.version;

test "the embedded version is a semantic version" {
    _ = try std.SemanticVersion.parse(string);
}

test "the embedded version is the .version of build.zig.zon" {
    // build.zig runs the tests in the project root.
    const zon = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "build.zig.zon", std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(zon);
    const line = try std.fmt.allocPrint(std.testing.allocator, ".version = \"{s}\",", .{string});
    defer std.testing.allocator.free(line);
    try std.testing.expect(std.mem.indexOf(u8, zon, line) != null);
}
