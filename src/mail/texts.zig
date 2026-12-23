//! The words of the mails (spec 2d, section 10), from uPste's templates. Plain English text; the
//! values (names, the site's name) go in the body only, never into a header.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const subject_api_key_reset = "API Key Reset";
pub const subject_password_reset = "Your Password Reset Link";
pub const subject_confirmation = "Account Confirmation";
pub const subject_new_user = "New User Registration";
pub const subject_accepted = "Account Request Accepted";
pub const subject_rejected = "Account Request Rejected";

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

/// The mail to a new account with the link that confirms the address. `confirm_url` carries the
/// code: it is never logged.
pub fn confirmation(arena: Allocator, site_name: []const u8, user_name: []const u8, confirm_url: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(arena,
        \\Hi {s},
        \\
        \\Your registration at {s} will need to be confirmed before you can proceed any further. Please click below to confirm your email.
        \\{s}
        \\
    , .{ user_name, site_name, confirm_url });
}

/// The mail to the owner about a new account. `requests_url` is given when an admin has to approve it.
pub fn newRegistration(arena: Allocator, site_name: []const u8, user_name: []const u8, user_email: []const u8, requests_url: ?[]const u8) Allocator.Error![]u8 {
    const head = try std.fmt.allocPrint(arena, "{s} ({s}) has just registered at {s}.\n", .{ user_name, user_email, site_name });
    const url = requests_url orelse return head;
    return std.fmt.allocPrint(arena, "{s}\nCheck pending requests at {s}\n", .{ head, url });
}

pub fn accepted(arena: Allocator, site_name: []const u8, user_name: []const u8, login_url: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(arena,
        \\Hi {s},
        \\
        \\Your request for an account at {s} was just accepted!
        \\Log in at {s} and don't forget to read the new user notice.
        \\
    , .{ user_name, site_name, login_url });
}

/// The IRC line is there only when both the channel and the server are set.
pub fn rejected(arena: Allocator, site_name: []const u8, user_name: []const u8, irc_channel: []const u8, irc_server: []const u8) Allocator.Error![]u8 {
    const head = try std.fmt.allocPrint(arena,
        \\Hi {s},
        \\
        \\Unfortunately, your request for an account at {s} was rejected.
        \\This is most likely because the site owner doesn't know you or wasn't expecting your request.
        \\
    , .{ user_name, site_name });
    if (irc_channel.len == 0 or irc_server.len == 0) return head;
    return std.fmt.allocPrint(arena, "{s}\nIf you feel this is a mistake, please feel free to come by {s} on {s} and let us know.\n", .{ head, irc_channel, irc_server });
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

test "confirmation: uPste's text, with the link" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const body = try confirmation(arena_state.allocator(), "My Host", "taro", "https://files.example.com/register/verify/abc");
    try std.testing.expectEqualStrings(
        "Hi taro,\n\n" ++
            "Your registration at My Host will need to be confirmed before you can proceed any further. Please click below to confirm your email.\n" ++
            "https://files.example.com/register/verify/abc\n",
        body,
    );
    try std.testing.expectEqualStrings("Account Confirmation", subject_confirmation);
}

test "newRegistration: the request link only when an admin has to approve" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "taro (taro@example.com) has just registered at My Host.\n",
        try newRegistration(a, "My Host", "taro", "taro@example.com", null),
    );
    try std.testing.expectEqualStrings(
        "taro (taro@example.com) has just registered at My Host.\n\nCheck pending requests at https://files.example.com/a/users/requests\n",
        try newRegistration(a, "My Host", "taro", "taro@example.com", "https://files.example.com/a/users/requests"),
    );
    try std.testing.expectEqualStrings("New User Registration", subject_new_user);
}

test "accepted: uPste's text, with the login link" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const body = try accepted(arena_state.allocator(), "My Host", "taro", "https://files.example.com/login");
    try std.testing.expectEqualStrings(
        "Hi taro,\n\n" ++
            "Your request for an account at My Host was just accepted!\n" ++
            "Log in at https://files.example.com/login and don't forget to read the new user notice.\n",
        body,
    );
    try std.testing.expectEqualStrings("Account Request Accepted", subject_accepted);
}

test "rejected: the IRC line only when both the channel and the server are set" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const plain = "Hi taro,\n\n" ++
        "Unfortunately, your request for an account at My Host was rejected.\n" ++
        "This is most likely because the site owner doesn't know you or wasn't expecting your request.\n";
    try std.testing.expectEqualStrings(plain, try rejected(a, "My Host", "taro", "", ""));
    try std.testing.expectEqualStrings(plain, try rejected(a, "My Host", "taro", "#zup", ""));
    try std.testing.expectEqualStrings(plain, try rejected(a, "My Host", "taro", "", "irc.example.com"));
    try std.testing.expectEqualStrings(
        plain ++ "\nIf you feel this is a mistake, please feel free to come by #zup on irc.example.com and let us know.\n",
        try rejected(a, "My Host", "taro", "#zup", "irc.example.com"),
    );
    try std.testing.expectEqualStrings("Account Request Rejected", subject_rejected);
}
