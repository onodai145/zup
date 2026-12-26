//! The preferences, resources and FAQ pages (2b spec, sections 7 and 9).
const std = @import("std");
const format = @import("../format.zig");
const pages = @import("pages.zig");
const views = @import("views/account.zig");

pub const PreferencesView = struct {
    signed: pages.Signed,
    message: ?pages.Message = null,
    zones: []const []const u8,
    /// The stored value.
    timezone: []const u8,
    items: i64,
};

pub fn preferences(arena: std.mem.Allocator, ctx: pages.Ctx, v: PreferencesView) pages.Error![]const u8 {
    // A stored value the list does not have stays selectable: saving must not change it silently.
    var listed = false;
    for (v.zones) |z| {
        if (std.mem.eql(u8, z, v.timezone)) listed = true;
    }
    return pages.render(arena, views.Preferences, .{ try pages.shell(arena, ctx, "My Preferences", v.signed), v, listed });
}

pub const ResourcesView = struct {
    signed: pages.Signed,
    /// The `~/.config/pstepw` of this user, key included.
    config: []const u8,
    script: []const u8,
};

pub fn resources(arena: std.mem.Allocator, ctx: pages.Ctx, v: ResourcesView) pages.Error![]const u8 {
    return pages.render(arena, views.Resources, .{ try pages.shell(arena, ctx, "My Resources", v.signed), v });
}

pub const FaqView = struct {
    signed: pages.Signed,
    owner_name: []const u8,
    owner_email: []const u8,
    /// Empty: none.
    owner_gpg: []const u8,
    /// 0: unlimited.
    quota: u64,
    /// `STRIP_EXIF`: whether the metadata of JPEG and PNG files is removed on upload.
    strip_exif: bool,
};

pub fn faq(arena: std.mem.Allocator, ctx: pages.Ctx, v: FaqView) pages.Error![]const u8 {
    var buf: [48]u8 = undefined;
    const quota: ?[]const u8 = if (v.quota == 0) null else try format.formatBytes(&buf, v.quota);
    return pages.render(arena, views.Faq, .{ try pages.shell(arena, ctx, "FAQ", v.signed), v, quota });
}

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

const test_ctx: pages.Ctx = .{ .site_name = "uPste", .base = "/z" };

test "preferences: the stored zone is selected, also when the list does not have it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const zones = [_][]const u8{ "Asia/Tokyo", "UTC" };
    const listed = try preferences(a, test_ctx, .{ .signed = .{ .csrf = "T" }, .zones = &zones, .timezone = "Asia/Tokyo", .items = 9 });
    try testing.expect(has(listed, "<option value=\"Asia/Tokyo\" selected>Asia/Tokyo</option>"));
    try testing.expect(has(listed, "<option value=\"UTC\">UTC</option>"));
    try testing.expect(has(listed, "name=\"pagination-items\" min=\"4\" max=\"50\" required value=\"9\""));
    try testing.expect(has(listed, "action=\"/z/u/preferences\""));
    const odd = try preferences(a, test_ctx, .{ .signed = .{ .csrf = "T" }, .zones = &zones, .timezone = "US/Old<x>", .items = 6 });
    try testing.expect(has(odd, "<option value=\"US/Old&lt;x&gt;\" selected>US/Old&lt;x&gt;</option>"));
}
