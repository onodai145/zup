//! The version of this build: the `.version` of build.zig.zon, which build.zig hands over as a build option.
const std = @import("std");
const build_options = @import("build_options");

pub const string: []const u8 = build_options.version;

test "the embedded version is a semantic version" {
    _ = try std.SemanticVersion.parse(string);
}
