//! The words of the mails (spec 2d, section 10), from uPste's templates. Plain English text; the
//! values (names, the site's name) go in the body only, never into a header.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const subject_api_key_reset = "API Key Reset";
pub const subject_password_reset = "Your Password Reset Link";

/// The mail with the link that sets a new password. `reset_url` carries the token: it is never logged.
pub fn passwordReset(arena: Allocator, reset_url: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(arena, "Go here to reset your password: {s}\n", .{reset_url});
}

/// The mail to the owner of an account whose API key has just been reset. `reset_url` is where the
/// password can be reset (the caller builds it from `APP_URL`).
pub fn apiKeyReset(arena: Allocator, site_name: []const u8, user_name: []const u8, reset_url: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(arena,
        \\Hi {s},
        \\
        \\Somebody, probably you, just reset your API key at {s}.
        \\If this was you, you can safely ignore this email.
        \\If not, we recommend resetting your password at {s} (you'll need to be logged out first).
        \\
    , .{ user_name, site_name, reset_url });
}

test "apiKeyReset: uPste's text, with the values in place" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const body = try apiKeyReset(arena_state.allocator(), "My Host", "taro", "https://files.example.com/password/email");
    try std.testing.expectEqualStrings(
        "Hi taro,\n\n" ++
            "Somebody, probably you, just reset your API key at My Host.\n" ++
            "If this was you, you can safely ignore this email.\n" ++
            "If not, we recommend resetting your password at https://files.example.com/password/email (you'll need to be logged out first).\n",
        body,
    );
}

test "passwordReset: uPste's line, with the link" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const body = try passwordReset(arena_state.allocator(), "https://files.example.com/password/reset/abc");
    try std.testing.expectEqualStrings("Go here to reset your password: https://files.example.com/password/reset/abc\n", body);
    try std.testing.expectEqualStrings("Your Password Reset Link", subject_password_reset);
}
