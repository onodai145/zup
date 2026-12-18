//! Content-Disposition filename sanitising. See spec section 7.5.
const std = @import("std");

/// Copies `name` into `out`, dropping `"`, `\` and control characters
/// (including CR/LF and DEL). Bytes >= 0x80 are kept. Truncates to out.len.
pub fn sanitizeFilename(out: []u8, name: []const u8) []u8 {
    var n: usize = 0;
    for (name) |c| {
        if (c == '"' or c == '\\' or c < 0x20 or c == 0x7f) continue;
        if (n == out.len) break;
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

test "sanitizeFilename removes header-breaking bytes" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a.png", sanitizeFilename(&buf, "a.png"));
    try std.testing.expectEqualStrings("ab.png", sanitizeFilename(&buf, "a\"b\\.png"));
    try std.testing.expectEqualStrings("a.pngX-Evil: 1", sanitizeFilename(&buf, "a.png\r\nX-Evil: 1"));
    try std.testing.expectEqualStrings("あ.png", sanitizeFilename(&buf, "あ.png"));
}

test "sanitizeFilename truncates to the buffer" {
    var buf: [3]u8 = undefined;
    try std.testing.expectEqualStrings("abc", sanitizeFilename(&buf, "abcdef"));
}
