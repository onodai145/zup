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
    // With a value attribute the browser sends it as it is; the text alone would be trimmed.
    try h.raw("<option");
    try h.attr("value", name);
    try h.raw(if (selected) " selected>" else ">");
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

pub const ResourcesView = struct {
    signed: pages.Signed,
    /// The `~/.config/pstepw` of this user, key included.
    config: []const u8,
    script: []const u8,
};

pub fn resources(arena: std.mem.Allocator, ctx: pages.Ctx, v: ResourcesView) pages.Error![]const u8 {
    var h = Html.init(arena);
    try pages.begin(&h, ctx, "My Resources", v.signed);
    try h.raw("<h1>My Resources</h1>\n<h2>Bash script</h2>\n<p>You can upload to ");
    try h.text(ctx.site_name);
    try h.raw(" with our bash script.</p>\n<p>This script depends on <a href=\"https://github.com/naelstrof/slop\" rel=\"noopener noreferrer\">slop</a> and <a href=\"https://github.com/naelstrof/maim\" rel=\"noopener noreferrer\">maim</a>.</p>\n");
    try h.raw("<p>Save this to <code>~/.config/pstepw</code>:</p>\n<pre>");
    try h.text(v.config);
    try h.raw("</pre>\n<p>Save this to any location in your <code>$PATH</code> (<a");
    try pages.path(&h, ctx, "href", "/u/resources/scripts/bash");
    try h.raw(">plaintext version</a>):</p>\n<pre>");
    try h.text(v.script);
    try h.raw("</pre>\n");
    try pages.end(&h);
    return h.finish();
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
    var h = Html.init(arena);
    try pages.begin(&h, ctx, "FAQ", v.signed);
    try h.raw("<h1>FAQ</h1>\n<article>\n<h3>Is the EXIF data of my images removed?</h3>\n");
    if (v.strip_exif) {
        try h.raw("<p>Yes, for JPEG and PNG files: EXIF data, such as where a photo was taken, and other metadata, such as comments, are removed when the file is uploaded. The picture itself is not changed, and the orientation of a photo is kept. Other kinds of files are stored exactly as you upload them.</p>\n</article>\n");
    } else {
        try h.raw("<p>No. Files are stored exactly as you upload them: EXIF data, such as where a photo was taken, stays in the file. Remove it before uploading if you do not want to share it.</p>\n</article>\n");
    }
    try h.raw("<article>\n<h3>How much storage do I have?</h3>\n<p>");
    if (v.quota == 0) {
        try h.raw("There is no per-user storage limit.");
    } else {
        var buf: [48]u8 = undefined;
        try h.raw("Each user may store up to ");
        try h.text(try format.formatBytes(&buf, v.quota));
        try h.raw(".");
    }
    try h.raw("</p>\n</article>\n<article>\n<h3>I found a bug or error, where do I report it?</h3>\n");
    try h.raw("<p><a href=\"https://github.com/onodai145/zup/issues\" rel=\"noopener noreferrer\">https://github.com/onodai145/zup/issues</a></p>\n</article>\n");
    try h.raw("<article>\n<h3>I found a security flaw, where do I report it?</h3>\n<p>Email <a");
    try h.attr("href", try std.fmt.allocPrint(arena, "mailto:{s}", .{v.owner_email}));
    try h.attr("title", try std.fmt.allocPrint(arena, "Send an email to {s}", .{v.owner_name}));
    try h.raw(">");
    try h.text(v.owner_email);
    try h.raw("</a>");
    if (v.owner_gpg.len > 0) {
        try h.raw(" (<a");
        try h.attr("href", v.owner_gpg);
        try h.raw(" rel=\"noopener noreferrer\">GPG</a>)");
    }
    try h.raw(".</p>\n<p>Please do not abuse a security bug beyond what is needed to report it.</p>\n</article>\n");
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
    try testing.expect(has(listed, "<option value=\"Asia/Tokyo\" selected>Asia/Tokyo</option>"));
    try testing.expect(has(listed, "<option value=\"UTC\">UTC</option>"));
    try testing.expect(has(listed, "name=\"pagination-items\" min=\"4\" max=\"50\" required value=\"9\""));
    try testing.expect(has(listed, "action=\"/z/u/preferences\""));
    const odd = try preferences(a, test_ctx, .{ .signed = .{ .csrf = "T" }, .zones = &zones, .timezone = "US/Old<x>", .items = 6 });
    try testing.expect(has(odd, "<option value=\"US/Old&lt;x&gt;\" selected>US/Old&lt;x&gt;</option>"));
}
