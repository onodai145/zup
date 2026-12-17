//! Minimal JSON helpers for the two response shapes of /api/upload.
const std = @import("std");

fn appendEscaped(list: *std.ArrayList(u8), arena: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| switch (c) {
        '"' => try list.appendSlice(arena, "\\\""),
        '\\' => try list.appendSlice(arena, "\\\\"),
        '\n' => try list.appendSlice(arena, "\\n"),
        '\r' => try list.appendSlice(arena, "\\r"),
        '\t' => try list.appendSlice(arena, "\\t"),
        0...8, 11, 12, 14...31 => {
            var tmp: [6]u8 = undefined;
            try list.appendSlice(arena, try std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{c}));
        },
        else => try list.append(arena, c),
    };
}

/// `["message"]` - the error body shape of the uPste API.
pub fn errorArray(arena: std.mem.Allocator, message: []const u8) ![]u8 {
    var l: std.ArrayList(u8) = .empty;
    try l.appendSlice(arena, "[\"");
    try appendEscaped(&l, arena, message);
    try l.appendSlice(arena, "\"]");
    return l.items;
}

/// `{"url":"...","delete_url":"..."}` with slashes left unescaped
/// (PHP JSON_UNESCAPED_SLASHES).
pub fn uploadResult(arena: std.mem.Allocator, url: []const u8, delete_url: []const u8) ![]u8 {
    var l: std.ArrayList(u8) = .empty;
    try l.appendSlice(arena, "{\"url\":\"");
    try appendEscaped(&l, arena, url);
    try l.appendSlice(arena, "\",\"delete_url\":\"");
    try appendEscaped(&l, arena, delete_url);
    try l.appendSlice(arena, "\"}");
    return l.items;
}

test "errorArray escapes quotes and control characters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("[\"You didn't supply a file.\"]", try errorArray(a, "You didn't supply a file."));
    try std.testing.expectEqualStrings("[\"a\\\"b\\\\c\\n\\u0001\"]", try errorArray(a, "a\"b\\c\n\x01"));
}

test "uploadResult keeps slashes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "{\"url\":\"https://a.example.com/aB3.png\",\"delete_url\":\"https://u.example.com/u/uploads/aB3.png/delete\"}",
        try uploadResult(a, "https://a.example.com/aB3.png", "https://u.example.com/u/uploads/aB3.png/delete"),
    );
}
