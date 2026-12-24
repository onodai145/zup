//! The C libraries of the image worker: decode a JPEG, PNG or GIF to RGBA, encode the thumbnail.
//! Only the worker process calls this (3a spec, section 5). Every failure ends the process with a status
//! byte (`die`): the worker handles one picture, so nothing has to be unwound, and the libraries' own
//! `longjmp` error handling, which Zig cannot cross safely, is never used.
const std = @import("std");
const c = @import("imgc");
const orient = @import("orient.zig");
const thumb = @import("thumb.zig");
const protocol = @import("protocol.zig");

const Allocator = std.mem.Allocator;
const die = protocol.die;

pub const Kind = enum(u8) {
    jpeg = 1,
    png = 2,
    gif = 3,

    /// By the first bytes of the file, never by its name.
    pub fn detect(head: []const u8) ?Kind {
        if (std.mem.startsWith(u8, head, "\xFF\xD8\xFF")) return .jpeg;
        if (std.mem.startsWith(u8, head, "\x89PNG\r\n\x1A\n")) return .png;
        if (std.mem.startsWith(u8, head, "GIF87a") or std.mem.startsWith(u8, head, "GIF89a")) return .gif;
        return null;
    }
};

/// A decoded picture: RGBA, row after row.
pub const Image = struct {
    w: u32,
    h: u32,
    px: []u8,
};

fn tooBig(w: u64, h: u64) bool {
    return w == 0 or h == 0 or w * h > thumb.max_pixels;
}

fn alloc(a: Allocator, n: usize) []u8 {
    return a.alloc(u8, n) catch die(.internal);
}

// ---- JPEG ----------------------------------------------------------------------------------------------

fn jpegExit(_: c.j_common_ptr) callconv(.c) noreturn {
    die(.bad_image);
}
fn jpegQuiet(_: c.j_common_ptr) callconv(.c) void {}
fn jpegEmit(_: c.j_common_ptr, _: c_int) callconv(.c) void {}

fn jpegErrors(err: *c.jpeg_error_mgr) void {
    _ = c.jpeg_std_error(err);
    err.error_exit = jpegExit;
    err.output_message = jpegQuiet;
    err.emit_message = jpegEmit;
}

fn decodeJpeg(a: Allocator, data: []const u8) Image {
    var err: c.jpeg_error_mgr = undefined;
    var cinfo: c.jpeg_decompress_struct = undefined;
    cinfo.err = c.jpeg_std_error(&err);
    jpegErrors(&err);
    c.jpeg_CreateDecompress(&cinfo, c.JPEG_LIB_VERSION, @sizeOf(c.jpeg_decompress_struct));
    c.jpeg_mem_src(&cinfo, data.ptr, data.len);
    if (c.jpeg_read_header(&cinfo, 1) != c.JPEG_HEADER_OK) die(.bad_image);
    if (tooBig(cinfo.image_width, cinfo.image_height)) die(.too_large);
    switch (cinfo.jpeg_color_space) {
        c.JCS_GRAYSCALE, c.JCS_YCbCr, c.JCS_RGB => {},
        else => die(.unsupported), // CMYK and YCCK: no RGB conversion in the library
    }
    cinfo.out_color_space = c.JCS_RGB;
    // Decode at a fraction of the size where the picture stays at least `size` pixels on its short side:
    // a big photograph is then never held at full size.
    const short: u32 = @min(cinfo.image_width, cinfo.image_height);
    var denom: c_uint = 1;
    while (denom < 8 and short / (denom * 2) >= thumb.size) denom *= 2;
    cinfo.scale_num = 1;
    cinfo.scale_denom = denom;
    _ = c.jpeg_start_decompress(&cinfo);
    const w = cinfo.output_width;
    const h = cinfo.output_height;
    if (cinfo.output_components != 3 or tooBig(w, h)) die(.bad_image);
    const px = alloc(a, @as(usize, w) * h * 4);
    const row = alloc(a, @as(usize, w) * 3);
    var rows: [1][*c]u8 = .{row.ptr};
    var y: usize = 0;
    while (cinfo.output_scanline < h) : (y += 1) {
        if (c.jpeg_read_scanlines(&cinfo, &rows, 1) != 1) die(.bad_image);
        const line = px[y * w * 4 ..][0 .. w * 4];
        for (0..w) |x| {
            line[x * 4 ..][0..4].* = .{ row[x * 3], row[x * 3 + 1], row[x * 3 + 2], 255 };
        }
    }
    _ = c.jpeg_finish_decompress(&cinfo);
    c.jpeg_destroy_decompress(&cinfo);
    return .{ .w = w, .h = h, .px = px };
}

fn encodeJpeg(rgba: *const [thumb.bytes]u8, out: []u8) usize {
    var err: c.jpeg_error_mgr = undefined;
    var cinfo: c.jpeg_compress_struct = undefined;
    cinfo.err = c.jpeg_std_error(&err);
    jpegErrors(&err);
    c.jpeg_CreateCompress(&cinfo, c.JPEG_LIB_VERSION, @sizeOf(c.jpeg_compress_struct));
    var buf: [*c]u8 = null;
    var len: c_ulong = 0;
    c.jpeg_mem_dest(&cinfo, &buf, &len);
    cinfo.image_width = thumb.size;
    cinfo.image_height = thumb.size;
    cinfo.input_components = 3;
    cinfo.in_color_space = c.JCS_RGB;
    c.jpeg_set_defaults(&cinfo);
    c.jpeg_set_quality(&cinfo, 90, 1);
    c.jpeg_start_compress(&cinfo, 1);
    var row: [thumb.size * 3]u8 = undefined;
    var rows: [1][*c]u8 = .{&row};
    var y: usize = 0;
    while (y < thumb.size) : (y += 1) {
        for (0..thumb.size) |x| row[x * 3 ..][0..3].* = rgba[(y * thumb.size + x) * 4 ..][0..3].*;
        _ = c.jpeg_write_scanlines(&cinfo, &rows, 1);
    }
    c.jpeg_finish_compress(&cinfo);
    if (len > out.len) die(.internal);
    @memcpy(out[0..len], buf[0..len]);
    c.jpeg_destroy_compress(&cinfo);
    return len;
}

// ---- PNG -----------------------------------------------------------------------------------------------

const MemSrc = struct { data: []const u8, pos: usize = 0 };

fn pngError(_: ?*c.png_struct, _: [*c]const u8) callconv(.c) noreturn {
    die(.bad_image);
}
fn pngWarn(_: ?*c.png_struct, _: [*c]const u8) callconv(.c) void {}

fn pngRead(png: ?*c.png_struct, out: [*c]u8, n: usize) callconv(.c) void {
    const s: *MemSrc = @ptrCast(@alignCast(c.png_get_io_ptr(png)));
    if (n > s.data.len - s.pos) die(.bad_image);
    @memcpy(out[0..n], s.data[s.pos..][0..n]);
    s.pos += n;
}

fn decodePng(a: Allocator, data: []const u8) Image {
    var src: MemSrc = .{ .data = data };
    const png = c.png_create_read_struct(c.PNG_LIBPNG_VER_STRING, null, pngError, pngWarn) orelse die(.internal);
    const info = c.png_create_info_struct(png) orelse die(.internal);
    c.png_set_read_fn(png, &src, pngRead);
    c.png_read_info(png, info);
    var w: c.png_uint_32 = 0;
    var h: c.png_uint_32 = 0;
    var depth: c_int = 0;
    var color: c_int = 0;
    _ = c.png_get_IHDR(png, info, &w, &h, &depth, &color, null, null, null);
    if (tooBig(w, h)) die(.too_large);
    if (color == c.PNG_COLOR_TYPE_PALETTE) c.png_set_palette_to_rgb(png);
    if (color == c.PNG_COLOR_TYPE_GRAY and depth < 8) c.png_set_expand_gray_1_2_4_to_8(png);
    if (c.png_get_valid(png, info, c.PNG_INFO_tRNS) != 0) c.png_set_tRNS_to_alpha(png);
    if (depth == 16) c.png_set_strip_16(png);
    if (color == c.PNG_COLOR_TYPE_GRAY or color == c.PNG_COLOR_TYPE_GRAY_ALPHA) c.png_set_gray_to_rgb(png);
    if (color & c.PNG_COLOR_MASK_ALPHA == 0) c.png_set_add_alpha(png, 0xFF, c.PNG_FILLER_AFTER);
    const passes: usize = @intCast(c.png_set_interlace_handling(png));
    c.png_read_update_info(png, info);
    if (c.png_get_rowbytes(png, info) != @as(usize, w) * 4) die(.bad_image);
    const px = alloc(a, @as(usize, w) * h * 4);
    for (0..passes) |_| {
        for (0..h) |y| c.png_read_row(png, px[y * w * 4 ..].ptr, null);
    }
    var png_p: ?*c.png_struct = png;
    var info_p: ?*c.png_info = info;
    c.png_destroy_read_struct(&png_p, &info_p, null);
    return .{ .w = w, .h = h, .px = px };
}

const MemSink = struct { buf: []u8, len: usize = 0 };

fn pngWrite(png: ?*c.png_struct, data: [*c]u8, n: usize) callconv(.c) void {
    const s: *MemSink = @ptrCast(@alignCast(c.png_get_io_ptr(png)));
    if (n > s.buf.len - s.len) die(.internal);
    @memcpy(s.buf[s.len..][0..n], data[0..n]);
    s.len += n;
}
fn pngFlush(_: ?*c.png_struct) callconv(.c) void {}

fn encodePng(rgba: *const [thumb.bytes]u8, out: []u8) usize {
    var sink: MemSink = .{ .buf = out };
    const png = c.png_create_write_struct(c.PNG_LIBPNG_VER_STRING, null, pngError, pngWarn) orelse die(.internal);
    const info = c.png_create_info_struct(png) orelse die(.internal);
    c.png_set_write_fn(png, &sink, pngWrite, pngFlush);
    c.png_set_IHDR(png, info, thumb.size, thumb.size, 8, c.PNG_COLOR_TYPE_RGBA, c.PNG_INTERLACE_NONE, c.PNG_COMPRESSION_TYPE_DEFAULT, c.PNG_FILTER_TYPE_DEFAULT);
    c.png_write_info(png, info);
    for (0..thumb.size) |y| c.png_write_row(png, rgba[y * thumb.size * 4 ..].ptr);
    c.png_write_end(png, null);
    var png_p: ?*c.png_struct = png;
    var info_p: ?*c.png_info = info;
    c.png_destroy_write_struct(&png_p, &info_p);
    return sink.len;
}

// ---- GIF (the first picture only) -----------------------------------------------------------------------

fn gifRead(gif: [*c]c.GifFileType, out: [*c]c.GifByteType, n: c_int) callconv(.c) c_int {
    const s: *MemSrc = @ptrCast(@alignCast(gif.*.UserData));
    const want: usize = @intCast(n);
    const give = @min(want, s.data.len - s.pos);
    @memcpy(out[0..give], s.data[s.pos..][0..give]);
    s.pos += give;
    return @intCast(give);
}

fn decodeGif(a: Allocator, data: []const u8) Image {
    var src: MemSrc = .{ .data = data };
    var code: c_int = 0;
    const gif = c.DGifOpen(&src, gifRead, &code) orelse die(.bad_image);
    const w: u32 = @intCast(@max(gif.*.SWidth, 0));
    const h: u32 = @intCast(@max(gif.*.SHeight, 0));
    if (tooBig(w, h)) die(.too_large);
    const px = alloc(a, @as(usize, w) * h * 4);
    @memset(px, 0);
    var transparent: ?u8 = null;
    while (true) {
        var rec: c.GifRecordType = c.UNDEFINED_RECORD_TYPE;
        if (c.DGifGetRecordType(gif, &rec) == c.GIF_ERROR) die(.bad_image);
        switch (rec) {
            c.EXTENSION_RECORD_TYPE => {
                var func: c_int = 0;
                var ext: [*c]c.GifByteType = null;
                if (c.DGifGetExtension(gif, &func, &ext) == c.GIF_ERROR) die(.bad_image);
                if (func == c.GRAPHICS_EXT_FUNC_CODE and ext != null and ext[0] >= 4) {
                    transparent = if (ext[1] & 1 != 0) ext[4] else null;
                }
                while (ext != null) {
                    if (c.DGifGetExtensionNext(gif, &ext) == c.GIF_ERROR) die(.bad_image);
                }
            },
            c.IMAGE_DESC_RECORD_TYPE => {
                if (c.DGifGetImageDesc(gif) == c.GIF_ERROR) die(.bad_image);
                const d = gif.*.Image;
                const map = (if (d.ColorMap != null) d.ColorMap else gif.*.SColorMap) orelse die(.bad_image);
                const fw: usize = @intCast(@max(d.Width, 0));
                const fh: usize = @intCast(@max(d.Height, 0));
                if (tooBig(fw, fh)) die(.too_large);
                const line = alloc(a, fw);
                const left: usize = @intCast(@max(d.Left, 0));
                const top: usize = @intCast(@max(d.Top, 0));
                const starts = [4]usize{ 0, 4, 2, 1 };
                const steps = [4]usize{ 8, 8, 4, 2 };
                var pass: usize = 0;
                var y: usize = 0;
                for (0..fh) |_| {
                    if (c.DGifGetLine(gif, line.ptr, @intCast(fw)) == c.GIF_ERROR) die(.bad_image);
                    const dy = top + y;
                    if (dy < h) {
                        for (0..fw) |x| {
                            const dx = left + x;
                            if (dx >= w) break;
                            const i = line[x];
                            if (transparent != null and transparent.? == i) continue;
                            if (i >= map.*.ColorCount) continue;
                            const col = map.*.Colors[i];
                            px[(dy * w + dx) * 4 ..][0..4].* = .{ col.Red, col.Green, col.Blue, 255 };
                        }
                    }
                    if (d.Interlace) {
                        y += steps[pass];
                        while (y >= fh and pass < 3) {
                            pass += 1;
                            y = starts[pass];
                        }
                    } else y += 1;
                }
                break;
            },
            else => if (rec == c.TERMINATE_RECORD_TYPE) die(.bad_image),
        }
    }
    _ = c.DGifCloseFile(gif, &code);
    return .{ .w = w, .h = h, .px = px };
}

// ---- the whole job -----------------------------------------------------------------------------------

pub fn decode(a: Allocator, kind: Kind, data: []const u8) Image {
    return switch (kind) {
        .jpeg => decodeJpeg(a, data),
        .png => decodePng(a, data),
        .gif => decodeGif(a, data),
    };
}

/// Scales the picture and writes the thumbnail into `out`: a JPEG for a JPEG, a PNG for a PNG or a GIF.
pub fn thumbnail(a: Allocator, kind: Kind, data: []const u8, out: []u8) usize {
    const img = decode(a, kind, data);
    var small: [thumb.bytes]u8 = undefined;
    thumb.fit(&small, img.px, img.w, img.h);
    // The browser turns the picture by its Orientation; the decoder did not (3a spec, section 4.2).
    orient.apply(&small, orient.of(data));
    return switch (kind) {
        .jpeg => encodeJpeg(&small, out),
        .png, .gif => encodePng(&small, out),
    };
}
