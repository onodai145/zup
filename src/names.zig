//! Upload name / extension rules. See spec section 9.
const std = @import("std");

/// `uploads.name` is varchar(32).
pub const max_name_len = 32;
pub const max_ext_len = 10;
pub const fallback_ext = "txt";
/// `uploads.original_name` is varchar(255): 255 *characters* (utf8mb4).
pub const max_original_name_chars = 255;
/// Upper bound in bytes for buffers holding it (4 bytes per character).
pub const max_original_name_bytes = max_original_name_chars * 4;

/// True when `s` is valid UTF-8 of at most max_original_name_chars characters,
/// i.e. something the utf8mb4 column accepts.
pub fn isStorableOriginalName(s: []const u8) bool {
    const chars = std.unicode.utf8CountCodepoints(s) catch return false;
    return chars <= max_original_name_chars;
}

/// Name as stored in the DB and used in the file path: `[A-Za-z0-9.]` only,
/// 1..max_name_len bytes, not starting with '.', no "..".
pub fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_len) return false;
    if (name[0] == '.') return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.')) return false;
    }
    return std.mem.indexOf(u8, name, "..") == null;
}

/// Mirrors Symfony UploadedFile::getName(): backslashes count as separators,
/// the client-supplied name is reduced to its last path component.
pub fn baseName(raw: []const u8) []const u8 {
    var start: usize = 0;
    for (raw, 0..) |c, i| {
        if (c == '/' or c == '\\') start = i + 1;
    }
    return raw[start..];
}

/// Mirrors PHP pathinfo(PATHINFO_EXTENSION): text after the last '.' of the
/// base name, empty if there is no '.'.
pub fn extensionOf(original_name: []const u8) []const u8 {
    const base = baseName(original_name);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    return base[dot + 1 ..];
}

/// Returns `raw` when it is 1..max_ext_len ASCII alphanumerics, else "txt".
/// Case is preserved (current behaviour keeps the client's spelling).
pub fn sanitizeExt(raw: []const u8) []const u8 {
    if (raw.len == 0 or raw.len > max_ext_len) return fallback_ext;
    for (raw) |c| {
        if (!std.ascii.isAlphanumeric(c)) return fallback_ext;
    }
    return raw;
}

test "isValidName accepts generated names and rejects traversal" {
    try std.testing.expect(isValidName("aB3.png"));
    try std.testing.expect(isValidName("x9.tar"));
    try std.testing.expect(!isValidName(""));
    try std.testing.expect(!isValidName(".htaccess"));
    try std.testing.expect(!isValidName("a..b"));
    try std.testing.expect(!isValidName("a/b.png"));
    try std.testing.expect(!isValidName("a\\b.png"));
    try std.testing.expect(!isValidName("a\x00.png"));
    try std.testing.expect(!isValidName("あ.png"));
    const long33: [33]u8 = @splat('a');
    try std.testing.expect(!isValidName(&long33));
    try std.testing.expect(isValidName(long33[0..32]));
}

/// Test helper: `s` repeated `n` times (Zig 0.17 has no `**` operator).
fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const out = comptime blk: {
        var buf: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        const final = buf;
        break :blk final;
    };
    return &out;
}

test "isStorableOriginalName counts characters, not bytes" {
    try std.testing.expect(isStorableOriginalName("cat.png"));
    try std.testing.expect(isStorableOriginalName(""));
    const jp = repeat("あ", 255); // 765 bytes, 255 characters
    try std.testing.expect(isStorableOriginalName(jp));
    try std.testing.expect(!isStorableOriginalName(jp ++ "あ"));
    try std.testing.expect(!isStorableOriginalName("bad\xff.png"));
    try std.testing.expect(!isStorableOriginalName("trunc\xe3\x81"));
}

test "baseName strips directories like Symfony" {
    try std.testing.expectEqualStrings("x.png", baseName("x.png"));
    try std.testing.expectEqualStrings("x.png", baseName("a/b/x.png"));
    try std.testing.expectEqualStrings("x.png", baseName("C:\\dir\\x.png"));
    try std.testing.expectEqualStrings("", baseName("dir/"));
}

test "extensionOf mirrors pathinfo" {
    try std.testing.expectEqualStrings("png", extensionOf("a.png"));
    try std.testing.expectEqualStrings("gz", extensionOf("a.tar.gz"));
    try std.testing.expectEqualStrings("JPG", extensionOf("dir/x.JPG"));
    try std.testing.expectEqualStrings("", extensionOf("noext"));
    try std.testing.expectEqualStrings("", extensionOf("x."));
    try std.testing.expectEqualStrings("bashrc", extensionOf(".bashrc"));
    try std.testing.expectEqualStrings("", extensionOf("evil.p/hp"));
}

test "sanitizeExt falls back to txt" {
    try std.testing.expectEqualStrings("png", sanitizeExt("png"));
    try std.testing.expectEqualStrings("JPEG", sanitizeExt("JPEG"));
    try std.testing.expectEqualStrings("txt", sanitizeExt(""));
    try std.testing.expectEqualStrings("txt", sanitizeExt("b c"));
    try std.testing.expectEqualStrings("txt", sanitizeExt("tar-gz"));
    try std.testing.expectEqualStrings("txt", sanitizeExt("abcdefghijk"));
    try std.testing.expectEqualStrings("abcdefghij", sanitizeExt("abcdefghij"));
}
