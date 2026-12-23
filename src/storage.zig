//! Filesystem side of uploads: stream to a temp file, then place it.
//! `root` is the opened STORAGE_PATH directory (storage/app).
const std = @import("std");
const Io = std.Io;
const slug = @import("slug.zig");
const strip = @import("image/strip.zig");

pub const tmp_dir = "tmp";
pub const Sha1Hex = [40]u8;

pub const Stored = struct {
    sha1: Sha1Hex,
    size: u64,
};

/// Streams `src` into `root/<temp_sub>`, hashing as it goes. `src` is any
/// pointer with `fn readBody(src, out: []u8) !usize` returning 0 at the end
/// (multipart.Parser qualifies). Fails with error.TooLarge once more than
/// `limit` bytes were read; in every failure case the temp file is removed.
pub fn storeStream(io: Io, root: Io.Dir, temp_sub: []const u8, src: anytype, limit: u64) !Stored {
    try root.createDirPath(io, tmp_dir);
    var file = try root.createFile(io, temp_sub, .{ .exclusive = true });
    var closed = false;
    errdefer {
        if (!closed) file.close(io);
        root.deleteFile(io, temp_sub) catch {};
    }

    var wbuf: [8192]u8 = undefined;
    var fw = file.writer(io, &wbuf);
    var hasher = std.crypto.hash.Sha1.init(.{});
    var chunk: [8192]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = try src.readBody(&chunk);
        if (n == 0) break;
        total += n;
        if (total > limit) return error.TooLarge;
        hasher.update(chunk[0..n]);
        try fw.interface.writeAll(chunk[0..n]);
    }
    try fw.interface.flush();
    file.close(io);
    closed = true;

    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    return .{ .sha1 = std.fmt.bytesToHex(digest, .lower), .size = total };
}

/// Copies `src_sub` to `dst_sub` without the metadata of a JPEG or PNG (spec 3a, section 3.1) and
/// returns the SHA-1 and size of the copy. Null, with nothing written, for any other file.
/// error.MalformedImage: it starts like a JPEG or PNG but its structure cannot be walked.
/// `dst_sub` is removed on every failure.
pub fn stripCopy(io: Io, gpa: std.mem.Allocator, root: Io.Dir, src_sub: []const u8, dst_sub: []const u8) !?Stored {
    var src = try root.openFile(io, src_sub, .{});
    defer src.close(io);
    var rbuf: [8192]u8 = undefined;
    var fr = src.reader(io, &rbuf);
    const head = fr.interface.peek(8) catch |e| switch (e) {
        error.EndOfStream => return null, // shorter than any image header
        error.ReadFailed => return error.ReadFailed,
    };
    const kind = strip.detect(head) orelse return null;

    var dst = try root.createFile(io, dst_sub, .{ .exclusive = true });
    var closed = false;
    errdefer {
        if (!closed) dst.close(io);
        root.deleteFile(io, dst_sub) catch {};
    }
    var wbuf: [8192]u8 = undefined;
    var fw = dst.writer(io, &wbuf);
    var hbuf: [256]u8 = undefined;
    var hashed = Io.Writer.Hashed(std.crypto.hash.Sha1).initHasher(&fw.interface, .init(.{}), &hbuf);
    strip.strip(gpa, kind, &fr.interface, &hashed.writer) catch |e| {
        return if (e == error.Malformed) error.MalformedImage else e;
    };
    try fw.interface.flush();
    dst.close(io);
    closed = true;

    var digest: [20]u8 = undefined;
    hashed.hasher.final(&digest);
    const st = try root.statFile(io, dst_sub, .{});
    return .{ .sha1 = std.fmt.bytesToHex(digest, .lower), .size = st.size };
}

/// Moves the temp file to its final relative path (creating directories).
/// Callers must have reserved `rel` (unique DB row) first: rename replaces.
pub fn place(io: Io, root: Io.Dir, temp_sub: []const u8, rel: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| try root.createDirPath(io, parent);
    try root.rename(temp_sub, root, rel, io);
}

pub fn exists(io: Io, root: Io.Dir, rel: []const u8) bool {
    root.access(io, rel, .{}) catch return false;
    return true;
}

pub fn discard(io: Io, root: Io.Dir, rel: []const u8) void {
    root.deleteFile(io, rel) catch {};
}

/// Removes files in `tmp/` last modified more than `max_age_seconds` ago (left
/// behind by a crash mid-upload). Returns how many were removed.
pub fn sweepTemp(io: Io, root: Io.Dir, max_age_seconds: i64) !usize {
    var dir = root.openDir(io, tmp_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(io);
    const now_s = Io.Timestamp.now(io, .real).toSeconds();
    var removed: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const st = dir.statFile(io, entry.name, .{}) catch continue;
        if (now_s - st.mtime.toSeconds() >= max_age_seconds) {
            dir.deleteFile(io, entry.name) catch continue;
            removed += 1;
        }
    }
    return removed;
}

/// `tmp/<16 random alphanumerics>`.
pub fn tempName(rng: anytype, buf: *[tmp_dir.len + 1 + 16]u8) []const u8 {
    @memcpy(buf[0 .. tmp_dir.len + 1], tmp_dir ++ "/");
    slug.fill(rng, buf[tmp_dir.len + 1 ..]);
    return buf[0..];
}

/// Test helper: adapts an Io.Reader to the `readBody` shape.
const ReaderSource = struct {
    r: *Io.Reader,
    pub fn readBody(self: *ReaderSource, out: []u8) !usize {
        return self.r.readSliceShort(out);
    }
};

test "storeStream hashes, sizes and place() moves into the layout" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var reader: Io.Reader = .fixed("abc");
    var src: ReaderSource = .{ .r = &reader };
    var name_buf: [tmp_dir.len + 1 + 16]u8 = undefined;
    const t = tempName(io, &name_buf);
    const stored = try storeStream(io, tmp.dir, t, &src, 1000);
    try std.testing.expectEqualStrings("a9993e364706816aba3e25717850c26c9cd0d89d", &stored.sha1);
    try std.testing.expectEqual(@as(u64, 3), stored.size);
    try std.testing.expect(exists(io, tmp.dir, t));

    try place(io, tmp.dir, t, "uploads/aa/bb/x.png");
    try std.testing.expect(!exists(io, tmp.dir, t));
    try std.testing.expect(exists(io, tmp.dir, "uploads/aa/bb/x.png"));

    discard(io, tmp.dir, "uploads/aa/bb/x.png");
    try std.testing.expect(!exists(io, tmp.dir, "uploads/aa/bb/x.png"));
}

test "storeStream enforces the limit and removes the temp file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var reader: Io.Reader = .fixed("abcdef");
    var src: ReaderSource = .{ .r = &reader };
    try std.testing.expectError(error.TooLarge, storeStream(io, tmp.dir, "tmp/t1", &src, 5));
    try std.testing.expect(!exists(io, tmp.dir, "tmp/t1"));
}

test "storeStream accepts exactly the limit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var reader: Io.Reader = .fixed("abcde");
    var src: ReaderSource = .{ .r = &reader };
    const s = try storeStream(io, tmp.dir, "tmp/t2", &src, 5);
    try std.testing.expectEqual(@as(u64, 5), s.size);
}

test "sweepTemp removes only stale files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, tmp_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "tmp/a", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tmp/b", .data = "y" });
    try std.testing.expectEqual(@as(usize, 0), try sweepTemp(io, tmp.dir, 3600)); // fresh files stay
    try std.testing.expect(exists(io, tmp.dir, "tmp/a"));
    try std.testing.expectEqual(@as(usize, 2), try sweepTemp(io, tmp.dir, 0)); // everything is older than 0 s
    try std.testing.expect(!exists(io, tmp.dir, "tmp/a"));
}

test "sweepTemp removes a backdated file and keeps a fresh one in the same sweep" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, tmp_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "tmp/old", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tmp/fresh", .data = "y" });

    // Backdate tmp/old's modify time by 2 hours.
    const now_s = Io.Timestamp.now(io, .real).toSeconds();
    const old_ts = Io.Timestamp.fromNanoseconds(@as(i96, now_s - 2 * 3600) * std.time.ns_per_s);
    try tmp.dir.setTimestamps(io, "tmp/old", .{ .modify_timestamp = .{ .new = old_ts } });

    try std.testing.expectEqual(@as(usize, 1), try sweepTemp(io, tmp.dir, 3600));
    try std.testing.expect(!exists(io, tmp.dir, "tmp/old"));
    try std.testing.expect(exists(io, tmp.dir, "tmp/fresh"));
}

test "sweepTemp without a tmp directory is a no-op" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(@as(usize, 0), try sweepTemp(std.testing.io, tmp.dir, 0));
}

test "stripCopy: metadata goes, the hash and size describe the copy, other files are left alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, tmp_dir);

    const dirty = "\xFF\xD8\xFF\xE1\x00\x08Exif\x00\x00\xFF\xDB\x00\x03\x00\xFF\xC0\x00\x02\xFF\xDA\x00\x02\x55\xFF\xD9TRAILER";
    const clean = "\xFF\xD8\xFF\xDB\x00\x03\x00\xFF\xC0\x00\x02\xFF\xDA\x00\x02\x55\xFF\xD9";
    try tmp.dir.writeFile(io, .{ .sub_path = "tmp/in", .data = dirty });
    const got = (try stripCopy(io, std.testing.allocator, tmp.dir, "tmp/in", "tmp/out")).?;
    var expected: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(clean, &expected, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(expected, .lower), &got.sha1);
    try std.testing.expectEqual(@as(u64, clean.len), got.size);
    var buf: [64]u8 = undefined;
    const text = try tmp.dir.readFile(io, "tmp/out", &buf);
    try std.testing.expectEqualStrings(clean, text);

    // Not an image: null, and no copy.
    try tmp.dir.writeFile(io, .{ .sub_path = "tmp/txt", .data = "hello" });
    try std.testing.expect((try stripCopy(io, std.testing.allocator, tmp.dir, "tmp/txt", "tmp/txt2")) == null);
    try std.testing.expect(!exists(io, tmp.dir, "tmp/txt2"));
    // A GIF is not touched either.
    try tmp.dir.writeFile(io, .{ .sub_path = "tmp/gif", .data = "GIF89a\x01\x00" });
    try std.testing.expect((try stripCopy(io, std.testing.allocator, tmp.dir, "tmp/gif", "tmp/gif2")) == null);
}

test "stripCopy: a broken JPEG is refused and leaves no copy" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, tmp_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "tmp/bad", .data = "\xFF\xD8\xFF\xE1\x00\x20only a few bytes" });
    try std.testing.expectError(error.MalformedImage, stripCopy(io, std.testing.allocator, tmp.dir, "tmp/bad", "tmp/bad2"));
    try std.testing.expect(!exists(io, tmp.dir, "tmp/bad2"));
}

test "stripCopy: a file shorter than a signature is not an image, a bare signature is a broken one" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, tmp_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "tmp/empty", .data = "" });
    try std.testing.expect((try stripCopy(io, std.testing.allocator, tmp.dir, "tmp/empty", "tmp/empty2")) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "tmp/short", .data = "\xFF\xD8\xFF" });
    try std.testing.expect((try stripCopy(io, std.testing.allocator, tmp.dir, "tmp/short", "tmp/short2")) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "tmp/sig", .data = "\x89PNG\r\n\x1a\n" });
    try std.testing.expectError(error.MalformedImage, stripCopy(io, std.testing.allocator, tmp.dir, "tmp/sig", "tmp/sig2"));
    try std.testing.expect(!exists(io, tmp.dir, "tmp/sig2"));
}
