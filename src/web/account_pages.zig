//! The preferences, resources and FAQ pages (2b spec, sections 7 and 9).
const std = @import("std");
const format = @import("../format.zig");
const pages = @import("pages.zig");
const Html = @import("html.zig").Html;

pub const PreferencesView = struct {
    signed: pages.Signed,
    message: ?pages.Message = null,
    zones: []const []const u8,
    /// The stored value.
    timezone: []const u8,
    items: i64,
};

fn option(h: *Html, name: []const u8, selected: bool) pages.Error!void {
    try h.raw(if (selected) "<option selected>" else "<option>");
    try h.text(name);
    try h.raw("</option>\n");
}

pub fn preferences(arena: std.mem.Allocator, ctx: pages.Ctx, v: PreferencesView) pages.Error![]const u8 {
    var h = Html.init(arena);
    try pages.begin(&h, ctx, "My Preferences", v.signed);
    try h.raw("<h1>My Preferences</h1>\n");
    if (v.message) |m| try pages.notice(&h, m);
    try h.raw("<form method=\"post\"");
    try pages.path(&h, ctx, "action", "/u/preferences");
    try h.raw(">\n<input type=\"hidden\" name=\"csrf\"");
    try h.attr("value", v.signed.csrf);
    try h.raw(">\n<label>Timezone\n<select name=\"timezone\">\n");
    // A stored value the list does not have stays selectable: saving must not change it silently.
    var listed = false;
    for (v.zones) |z| {
        if (std.mem.eql(u8, z, v.timezone)) listed = true;
    }
    if (!listed) try option(&h, v.timezone, true);
    for (v.zones) |z| try option(&h, z, std.mem.eql(u8, z, v.timezone));
    try h.raw("</select></label>\n<label>Uploads Per Page\n<input type=\"number\" name=\"pagination-items\" min=\"4\" max=\"50\" required");
    try h.attr("value", try std.fmt.allocPrint(arena, "{d}", .{v.items}));
    try h.raw("></label>\n<button type=\"submit\">Save</button>\n</form>\n");
    try pages.end(&h);
    return h.finish();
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
    try testing.expect(has(listed, "<option selected>Asia/Tokyo</option>"));
    try testing.expect(has(listed, "<option>UTC</option>"));
    try testing.expect(has(listed, "name=\"pagination-items\" min=\"4\" max=\"50\" required value=\"9\""));
    try testing.expect(has(listed, "action=\"/z/u/preferences\""));
    const odd = try preferences(a, test_ctx, .{ .signed = .{ .csrf = "T" }, .zones = &zones, .timezone = "US/Old<x>", .items = 6 });
    try testing.expect(has(odd, "<option selected>US/Old&lt;x&gt;</option>"));
}
