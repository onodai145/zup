//! Storage layout compatible with uPste Upload::getDir()/getPath().
//! `uploads/<md5(user_id)>/<md5(first UTF-8 char of name)>/<name>`
const std = @import("std");

pub const Md5Hex = [32]u8;

fn md5Hex(data: []const u8) Md5Hex {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn userDirHash(user_id: u64) Md5Hex {
    var buf: [20]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{user_id}) catch unreachable; // u64 is at most 20 digits
    return md5Hex(s);
}

pub fn firstCharHash(name: []const u8) Md5Hex {
    if (name.len == 0) return md5Hex("");
    const n = std.unicode.utf8ByteSequenceLength(name[0]) catch 1;
    return md5Hex(name[0..@min(n, name.len)]);
}

/// Path relative to STORAGE_PATH, e.g. `uploads/<h>/<h>/aB3.png`.
/// `name` must already satisfy names.isValidName.
pub fn relativePath(buf: []u8, user_id: u64, name: []const u8) std.fmt.BufPrintError![]u8 {
    return std.fmt.bufPrint(buf, "uploads/{s}/{s}/{s}", .{
        &userDirHash(user_id),
        &firstCharHash(name),
        name,
    });
}

/// Where the PHP application put the thumbnail of an upload: the same layout under `thumbnails/`.
/// zup makes none; it only removes them with their upload.
pub fn thumbnailPath(buf: []u8, user_id: u64, name: []const u8) std.fmt.BufPrintError![]u8 {
    return std.fmt.bufPrint(buf, "thumbnails/{s}/{s}/{s}", .{
        &userDirHash(user_id),
        &firstCharHash(name),
        name,
    });
}

/// The directory above all files of a user under `top` ("uploads" or "thumbnails").
pub fn userDir(buf: []u8, top: []const u8, user_id: u64) std.fmt.BufPrintError![]u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ top, &userDirHash(user_id) });
}

test "md5 hashes match PHP md5()" {
    try std.testing.expectEqualStrings("c4ca4238a0b923820dcc509a6f75849b", &userDirHash(1));
    try std.testing.expectEqualStrings("a1d0c6e83f027327d8461063f4ac58a6", &userDirHash(42));
    try std.testing.expectEqualStrings("0cc175b9c0f1b6a831c399e269772661", &firstCharHash("a.png"));
}

test "first char is a whole UTF-8 code point" {
    try std.testing.expectEqualStrings("8c0c3027e3cfc3d644caab3847a505b0", &firstCharHash("あb.png"));
}

test "relativePath layout" {
    var buf: [128]u8 = undefined;
    const p = try relativePath(&buf, 1, "a.png");
    try std.testing.expectEqualStrings(
        "uploads/c4ca4238a0b923820dcc509a6f75849b/0cc175b9c0f1b6a831c399e269772661/a.png",
        p,
    );
}

test "thumbnailPath mirrors the layout under thumbnails/" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "thumbnails/c4ca4238a0b923820dcc509a6f75849b/0cc175b9c0f1b6a831c399e269772661/a.png",
        try thumbnailPath(&buf, 1, "a.png"),
    );
}

test "userDir is the directory above a user's files" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("uploads/c4ca4238a0b923820dcc509a6f75849b", try userDir(&buf, "uploads", 1));
    try std.testing.expectEqualStrings("thumbnails/c4ca4238a0b923820dcc509a6f75849b", try userDir(&buf, "thumbnails", 1));
}
