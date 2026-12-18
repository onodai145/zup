//! Streaming multipart/form-data parser. See spec section 10 (item 3).
//!
//! Strictness (deliberate): the body must start with `--boundary` (no
//! preamble), every line ends in CRLF, header and part counts are capped.
//! Part bodies are never buffered whole: `readBody` hands out bytes that are
//! guaranteed not to contain (a prefix of) the closing delimiter.
//! The underlying reader's buffer must be larger than the longest header
//! line and than the delimiter (boundary + 4); use at least 8 KiB.
const std = @import("std");
const Io = std.Io;

pub const max_boundary_len = 70;

pub const Error = error{
    MalformedMultipart,
    HeaderTooLarge,
    TooManyParts,
    PartTooLarge,
    ReadFailed,
};

pub const Limits = struct {
    max_header_bytes: usize = 4096,
    max_parts: usize = 8,
};

pub const Part = struct {
    /// Slices into the `header_buf` passed to `next`.
    name: []const u8,
    filename: ?[]const u8,
};

/// Extracts the boundary from a Content-Type header value, or null when the
/// type is not multipart/form-data or the boundary is unusable.
pub fn boundaryFromContentType(ct: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, ct, ';');
    const first = std.mem.trim(u8, it.first(), " \t");
    if (!std.ascii.eqlIgnoreCase(first, "multipart/form-data")) return null;
    while (it.next()) |param| {
        const p = std.mem.trim(u8, param, " \t");
        if (p.len > 9 and std.ascii.eqlIgnoreCase(p[0..9], "boundary=")) {
            var v = p[9..];
            if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') v = v[1 .. v.len - 1];
            if (v.len == 0 or v.len > max_boundary_len) return null;
            for (v) |c| {
                if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "'()+_,-./:=?", c) != null)) return null;
            }
            return v;
        }
    }
    return null;
}

/// Value of `key` in a `form-data; name="x"; filename="y"` style header value.
fn dispositionParam(value: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < value.len) {
        while (i < value.len and (value[i] == ' ' or value[i] == ';' or value[i] == '\t')) i += 1;
        const k_start = i;
        while (i < value.len and value[i] != '=' and value[i] != ';') i += 1;
        const k = std.mem.trim(u8, value[k_start..i], " \t");
        if (i >= value.len or value[i] != '=') continue; // bare token such as `form-data`
        i += 1; // '='
        var v: []const u8 = undefined;
        if (i < value.len and value[i] == '"') {
            i += 1;
            const v_start = i;
            while (i < value.len and value[i] != '"') {
                if (value[i] == '\\' and i + 1 < value.len) i += 1;
                i += 1;
            }
            v = value[v_start..@min(i, value.len)];
            if (i < value.len) i += 1; // closing quote
        } else {
            const v_start = i;
            while (i < value.len and value[i] != ';') i += 1;
            v = std.mem.trim(u8, value[v_start..i], " \t");
        }
        if (std.ascii.eqlIgnoreCase(k, key)) return v;
    }
    return null;
}

pub const Parser = struct {
    reader: *Io.Reader,
    delim_buf: [max_boundary_len + 4]u8 = undefined,
    delim_len: usize,
    limits: Limits,
    state: enum { start, after_delim, in_body, done } = .start,
    parts: usize = 0,

    /// `boundary` must come from `boundaryFromContentType`.
    pub fn init(reader: *Io.Reader, boundary: []const u8, limits: Limits) Parser {
        std.debug.assert(boundary.len > 0 and boundary.len <= max_boundary_len);
        var p: Parser = .{ .reader = reader, .delim_len = boundary.len + 4, .limits = limits };
        @memcpy(p.delim_buf[0..4], "\r\n--");
        @memcpy(p.delim_buf[4..][0..boundary.len], boundary);
        return p;
    }

    fn delim(self: *const Parser) []const u8 {
        return self.delim_buf[0..self.delim_len];
    }

    fn takeLine(self: *Parser) Error![]const u8 {
        return self.reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => error.MalformedMultipart,
            error.StreamTooLong => error.HeaderTooLarge,
            error.ReadFailed => error.ReadFailed,
        };
    }

    /// Advances to the next part. Returns null after the closing delimiter.
    /// Any unread body of the previous part is skipped. `header_buf` holds
    /// the returned slices and bounds the Content-Disposition length.
    pub fn next(self: *Parser, header_buf: []u8) Error!?Part {
        if (self.state == .in_body) {
            while (try self.readBody(header_buf) != 0) {}
        }
        switch (self.state) {
            .done => return null,
            .start => {
                const line = try self.takeLine();
                const d = self.delim();
                // expected: "--" ++ boundary ++ "\r\n"
                if (line.len != d.len - 2 + 2 or !std.mem.eql(u8, line[0 .. d.len - 2], d[2..]) or
                    !std.mem.eql(u8, line[d.len - 2 ..], "\r\n")) return error.MalformedMultipart;
            },
            .after_delim => {
                const two = self.reader.take(2) catch |err| switch (err) {
                    error.EndOfStream => return error.MalformedMultipart,
                    error.ReadFailed => return error.ReadFailed,
                };
                if (std.mem.eql(u8, two, "--")) {
                    self.state = .done;
                    return null;
                }
                if (!std.mem.eql(u8, two, "\r\n")) return error.MalformedMultipart;
            },
            .in_body => unreachable,
        }

        self.parts += 1;
        if (self.parts > self.limits.max_parts) return error.TooManyParts;

        var header_total: usize = 0;
        var disposition_len: ?usize = null;
        while (true) {
            const line = try self.takeLine();
            header_total += line.len;
            if (header_total > self.limits.max_header_bytes) return error.HeaderTooLarge;
            if (line.len < 2 or line[line.len - 2] != '\r') return error.MalformedMultipart;
            const content = line[0 .. line.len - 2];
            if (content.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, content, ':') orelse return error.MalformedMultipart;
            if (std.ascii.eqlIgnoreCase(content[0..colon], "content-disposition")) {
                const v = std.mem.trim(u8, content[colon + 1 ..], " \t");
                if (v.len > header_buf.len) return error.HeaderTooLarge;
                @memcpy(header_buf[0..v.len], v);
                disposition_len = v.len;
            }
        }
        const dl = disposition_len orelse return error.MalformedMultipart;
        const value = header_buf[0..dl];
        const name = dispositionParam(value, "name") orelse return error.MalformedMultipart;
        self.state = .in_body;
        return .{ .name = name, .filename = dispositionParam(value, "filename") };
    }

    /// Reads part body bytes into `out` (len > 0). Returns 0 once the part
    /// ended; the closing delimiter has then been consumed.
    pub fn readBody(self: *Parser, out: []u8) Error!usize {
        std.debug.assert(out.len > 0);
        if (self.state != .in_body) return 0;
        const d = self.delim();
        const buf = self.reader.peekGreedy(d.len) catch |err| switch (err) {
            error.EndOfStream => return error.MalformedMultipart,
            error.ReadFailed => return error.ReadFailed,
        };
        if (std.mem.indexOf(u8, buf, d)) |i| {
            const n = @min(i, out.len);
            @memcpy(out[0..n], buf[0..n]);
            self.reader.toss(n);
            if (n == i) {
                self.reader.toss(d.len);
                self.state = .after_delim;
            }
            return n;
        }
        const safe = buf.len - (d.len - 1);
        const n = @min(safe, out.len);
        @memcpy(out[0..n], buf[0..n]);
        self.reader.toss(n);
        return n;
    }

    /// Reads a whole small part (e.g. the `key` field) into `buf`.
    pub fn readField(self: *Parser, buf: []u8) Error![]u8 {
        var n: usize = 0;
        while (n < buf.len) {
            const got = try self.readBody(buf[n..]);
            if (got == 0) return buf[0..n];
            n += got;
        }
        var probe: [1]u8 = undefined;
        if (try self.readBody(&probe) != 0) return error.PartTooLarge;
        return buf[0..n];
    }
};

// ---- tests ----------------------------------------------------------------

const testing = std.testing;

fn sample(comptime file_body: []const u8) []const u8 {
    return "--XB\r\n" ++
        "Content-Disposition: form-data; name=\"key\"\r\n\r\n" ++
        "secretkey\r\n" ++
        "--XB\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"a;b.png\"\r\n" ++
        "Content-Type: image/png\r\n\r\n" ++
        file_body ++ "\r\n" ++
        "--XB--\r\n";
}

test "boundaryFromContentType" {
    try testing.expectEqualStrings("XB", boundaryFromContentType("multipart/form-data; boundary=XB").?);
    try testing.expectEqualStrings("XB", boundaryFromContentType("Multipart/Form-Data;boundary=\"XB\"").?);
    try testing.expect(boundaryFromContentType("text/plain; boundary=XB") == null);
    try testing.expect(boundaryFromContentType("multipart/form-data") == null);
    try testing.expect(boundaryFromContentType("multipart/form-data; boundary=a b") == null);
    try testing.expect(boundaryFromContentType("multipart/form-data; boundary=") == null);
    const long: [71]u8 = @splat('x');
    try testing.expect(boundaryFromContentType("multipart/form-data; boundary=" ++ long) == null);
    const ok: [70]u8 = @splat('x');
    try testing.expect(boundaryFromContentType("multipart/form-data; boundary=" ++ ok) != null);
}

test "parses key field and file part from a fixed reader" {
    var r: Io.Reader = .fixed(sample("PNGDATA"));
    var p = Parser.init(&r, "XB", .{});
    var hb: [256]u8 = undefined;

    const k = (try p.next(&hb)).?;
    try testing.expectEqualStrings("key", k.name);
    try testing.expect(k.filename == null);
    var fbuf: [32]u8 = undefined;
    try testing.expectEqualStrings("secretkey", try p.readField(&fbuf));

    const f = (try p.next(&hb)).?;
    try testing.expectEqualStrings("file", f.name);
    try testing.expectEqualStrings("a;b.png", f.filename.?);
    var body: [32]u8 = undefined;
    try testing.expectEqualStrings("PNGDATA", try p.readField(&body));

    try testing.expect((try p.next(&hb)) == null);
}

test "unread part bodies are skipped by next()" {
    var r: Io.Reader = .fixed(sample("PNGDATA"));
    var p = Parser.init(&r, "XB", .{});
    var hb: [256]u8 = undefined;
    _ = (try p.next(&hb)).?; // key, body not read
    const f = (try p.next(&hb)).?;
    try testing.expectEqualStrings("file", f.name);
}

test "delimiter straddling every reader refill position" {
    // The reader buffer must hold the longest header line; 80 is just enough
    // for the sample's Content-Disposition line, the delimiter is 6 bytes.
    const io = testing.io;
    const evil = "\r\n--X\r\n--XA\r\n-\r\n--XC-\r\n--X";
    var pad: usize = 0;
    while (pad < 90) : (pad += 1) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();

        const padding = try testing.allocator.alloc(u8, pad);
        defer testing.allocator.free(padding);
        @memset(padding, 'p');
        const file_body = try std.mem.concat(testing.allocator, u8, &.{ padding, evil });
        defer testing.allocator.free(file_body);
        const bytes = try std.fmt.allocPrint(testing.allocator, "--XB\r\n" ++
            "Content-Disposition: form-data; name=\"key\"\r\n\r\n" ++
            "secretkey\r\n--XB\r\n" ++
            "Content-Disposition: form-data; name=\"file\"; filename=\"a;b.png\"\r\n\r\n" ++
            "{s}\r\n--XB--\r\n", .{file_body});
        defer testing.allocator.free(bytes);

        try tmp.dir.writeFile(io, .{ .sub_path = "body", .data = bytes });
        var f = try tmp.dir.openFile(io, "body", .{});
        defer f.close(io);
        var rbuf: [80]u8 = undefined;
        var fr = f.reader(io, &rbuf);
        var p = Parser.init(&fr.interface, "XB", .{});
        var hb: [128]u8 = undefined;

        _ = (try p.next(&hb)).?;
        var small: [16]u8 = undefined;
        try testing.expectEqualStrings("secretkey", try p.readField(&small));
        const part = (try p.next(&hb)).?;
        try testing.expectEqualStrings("file", part.name);
        var out: [256]u8 = undefined;
        try testing.expectEqualStrings(file_body, try p.readField(&out));
        try testing.expect((try p.next(&hb)) == null);
    }
}

test "readField reports PartTooLarge" {
    var r: Io.Reader = .fixed(sample("PNGDATA"));
    var p = Parser.init(&r, "XB", .{});
    var hb: [256]u8 = undefined;
    _ = (try p.next(&hb)).?;
    var tiny: [4]u8 = undefined;
    try testing.expectError(error.PartTooLarge, p.readField(&tiny));
}

test "malformed inputs are rejected" {
    var hb: [256]u8 = undefined;
    {
        var r: Io.Reader = .fixed("garbage");
        var p = Parser.init(&r, "XB", .{});
        try testing.expectError(error.MalformedMultipart, p.next(&hb));
    }
    {
        // preamble before the first boundary is refused
        var r: Io.Reader = .fixed("x\r\n--XB\r\n");
        var p = Parser.init(&r, "XB", .{});
        try testing.expectError(error.MalformedMultipart, p.next(&hb));
    }
    {
        // no Content-Disposition
        var r: Io.Reader = .fixed("--XB\r\nContent-Type: x\r\n\r\nbody\r\n--XB--\r\n");
        var p = Parser.init(&r, "XB", .{});
        try testing.expectError(error.MalformedMultipart, p.next(&hb));
    }
    {
        // truncated body: closing delimiter never arrives
        var r: Io.Reader = .fixed("--XB\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nbody");
        var p = Parser.init(&r, "XB", .{});
        _ = (try p.next(&hb)).?;
        var out: [32]u8 = undefined;
        try testing.expectError(error.MalformedMultipart, p.readField(&out));
    }
    {
        // bare LF line endings
        var r: Io.Reader = .fixed("--XB\nContent-Disposition: form-data; name=\"a\"\n\nbody\n--XB--\n");
        var p = Parser.init(&r, "XB", .{});
        try testing.expectError(error.MalformedMultipart, p.next(&hb));
    }
}

test "part and header limits" {
    var hb: [256]u8 = undefined;
    {
        const many = "--XB\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n" ++
            "--XB\r\nContent-Disposition: form-data; name=\"b\"\r\n\r\n2\r\n" ++
            "--XB\r\nContent-Disposition: form-data; name=\"c\"\r\n\r\n3\r\n--XB--\r\n";
        var r: Io.Reader = .fixed(many);
        var p = Parser.init(&r, "XB", .{ .max_parts = 2 });
        _ = (try p.next(&hb)).?;
        _ = (try p.next(&hb)).?;
        try testing.expectError(error.TooManyParts, p.next(&hb));
    }
    {
        var r: Io.Reader = .fixed(sample("x"));
        var p = Parser.init(&r, "XB", .{ .max_header_bytes = 10 });
        try testing.expectError(error.HeaderTooLarge, p.next(&hb));
    }
}
