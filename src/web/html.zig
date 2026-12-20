//! HTML output with escaping by default (2a spec, section 4). `text` and `attr`
//! escape; only `raw` writes markup unchanged, so every `raw` call is a review point:
//! it must only ever receive string literals chosen by the code.
const std = @import("std");

pub const Html = struct {
    arena: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn init(arena: std.mem.Allocator) Html {
        return .{ .arena = arena };
    }

    /// Markup written as is. Never pass request data, database values or settings here.
    pub fn raw(self: *Html, markup: []const u8) std.mem.Allocator.Error!void {
        try self.buf.appendSlice(self.arena, markup);
    }

    /// Text content: `& < > " '` become entities.
    pub fn text(self: *Html, s: []const u8) std.mem.Allocator.Error!void {
        var start: usize = 0;
        for (s, 0..) |ch, i| {
            const entity = switch (ch) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&quot;",
                '\'' => "&#39;",
                else => continue,
            };
            try self.buf.appendSlice(self.arena, s[start..i]);
            try self.buf.appendSlice(self.arena, entity);
            start = i + 1;
        }
        try self.buf.appendSlice(self.arena, s[start..]);
    }

    /// ` name="value"`, the value escaped. `name` is a literal chosen by the code.
    pub fn attr(self: *Html, name: []const u8, value: []const u8) std.mem.Allocator.Error!void {
        try self.raw(" ");
        try self.raw(name);
        try self.raw("=\"");
        try self.text(value);
        try self.raw("\"");
    }

    pub fn finish(self: *const Html) []const u8 {
        return self.buf.items;
    }
};

test "text escapes the five characters and leaves the rest alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var h = Html.init(arena_state.allocator());
    try h.text("a & b < c > d \" e ' f 日本語 plain");
    try std.testing.expectEqualStrings("a &amp; b &lt; c &gt; d &quot; e &#39; f 日本語 plain", h.finish());
}

test "text of nothing, and of only special characters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var h = Html.init(arena_state.allocator());
    try h.text("");
    try std.testing.expectEqualStrings("", h.finish());
    try h.text("<>&\"'");
    try std.testing.expectEqualStrings("&lt;&gt;&amp;&quot;&#39;", h.finish());
}

test "attr cannot be broken out of with a quote" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var h = Html.init(arena_state.allocator());
    try h.raw("<input");
    try h.attr("value", "\" onfocus=\"alert(1)\" x=\"");
    try h.raw(">");
    try std.testing.expectEqualStrings("<input value=\"&quot; onfocus=&quot;alert(1)&quot; x=&quot;\">", h.finish());
}

test "a script tag in text stays inert, raw stays as written" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var h = Html.init(arena_state.allocator());
    try h.raw("<p>");
    try h.text("<script>alert(1)</script>");
    try h.raw("</p>");
    try std.testing.expectEqualStrings("<p>&lt;script&gt;alert(1)&lt;/script&gt;</p>", h.finish());
}
