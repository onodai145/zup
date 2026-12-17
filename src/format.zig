//! Human readable byte sizes, identical to uPste Helpers::formatBytes
//! (1000-based, round half up to 2 decimals, units B KB MB GB TB).
//! Integer arithmetic on purpose: f64 gives 1.00 for 1005 B, PHP gives 1.01.
const std = @import("std");

const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB" };

pub fn formatBytes(buf: []u8, bytes: u64) std.fmt.BufPrintError![]u8 {
    var pow: usize = 0;
    var divisor: u128 = 1;
    var rest = bytes;
    while (rest >= 1000 and pow < units.len - 1) {
        rest /= 1000;
        divisor *= 1000;
        pow += 1;
    }
    const hundredths: u128 = (@as(u128, bytes) * 100 + divisor / 2) / divisor;
    const whole = hundredths / 100;
    const frac: u8 = @intCast(hundredths % 100);
    if (frac == 0) return std.fmt.bufPrint(buf, "{d} {s}", .{ whole, units[pow] });
    if (frac % 10 == 0) return std.fmt.bufPrint(buf, "{d}.{d} {s}", .{ whole, frac / 10, units[pow] });
    return std.fmt.bufPrint(buf, "{d}.{d:0>2} {s}", .{ whole, frac, units[pow] });
}

test "formatBytes matches PHP output" {
    const cases = [_]struct { u64, []const u8 }{
        .{ 0, "0 B" },
        .{ 1, "1 B" },
        .{ 999, "999 B" },
        .{ 1000, "1 KB" },
        .{ 1500, "1.5 KB" },
        .{ 1005, "1.01 KB" },
        .{ 1004, "1 KB" },
        .{ 1995, "2 KB" },
        .{ 999999, "1000 KB" },
        .{ 20000000, "20 MB" },
        .{ 1234567, "1.23 MB" },
        .{ 1999999, "2 MB" },
        .{ 5000000000, "5 GB" },
        .{ 1000000000000, "1 TB" },
        .{ 999999999999999, "1000 TB" },
    };
    var buf: [32]u8 = undefined;
    for (cases) |c| {
        try std.testing.expectEqualStrings(c[1], try formatBytes(&buf, c[0]));
    }
}

test "formatBytes handles the largest u64 without overflow" {
    var buf: [48]u8 = undefined;
    _ = try formatBytes(&buf, std.math.maxInt(u64));
}
