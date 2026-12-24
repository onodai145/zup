//! Integration tests of the call to a captcha provider, against scripts/fake-siteverify.py:
//!   scripts/test-captcha.sh start
//!   zig build test-captcha
//!   scripts/test-captcha.sh stop
//! The fake answers by the token; its table is at the top of the script.
const std = @import("std");
const Allocator = std.mem.Allocator;
const captcha = @import("captcha.zig");
const smtp_curl = @import("mail/smtp_curl.zig");
const verify_curl = @import("captcha/verify_curl.zig");

const testing = std.testing;

const base = "http://127.0.0.1:11080/siteverify";
const secret = "test-secret";

fn settings(secret_key: []const u8, url: []const u8) captcha.Settings {
    return .{ .provider = .hcaptcha, .site_key = "site", .secret_key = secret_key, .verify_url = url };
}

/// What `Checker.check` says about `token`, asked of the fake at `url`.
fn verdict(arena: Allocator, secret_key: []const u8, url: []const u8, token: []const u8) captcha.Verdict {
    var http: verify_curl.Http = .{};
    const checker: captcha.Checker = .{ .settings = settings(secret_key, url), .verify = http.verifier() };
    return checker.check(arena, token, "203.0.113.9");
}

test "a good token passes, a refused one is rejected, and so is a good one with the wrong secret" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(captcha.Verdict.passed, verdict(arena, secret, base, "good"));
    try testing.expectEqual(captcha.Verdict.rejected, verdict(arena, secret, base, "bad"));
    try testing.expectEqual(captcha.Verdict.rejected, verdict(arena, "wrong", base, "good"));
}

test "the request carries the secret, the token, the address and, for hCaptcha, the site key" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try captcha.requestBody(arena, settings(secret, base), "echo", "203.0.113.9");
    const reply = verify_curl.post(arena, base, body);
    try testing.expectEqual(@as(u16, 200), reply.http.status);
    try testing.expect(std.mem.indexOf(u8, reply.http.body, "secret=test-secret&response=echo&remoteip=203.0.113.9&sitekey=site") != null);
}

test "an answer that is not JSON, and a 500, are no answer" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, base, "html"));
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, base, "error500"));
}

test "a redirect is not followed" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reply = verify_curl.post(arena, base, "secret=test-secret&response=redirect");
    try testing.expectEqual(@as(u16, 302), reply.http.status);
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, base, "redirect"));
}

test "an answer of more than 16 KiB is a failure" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reply = verify_curl.post(arena, base, "secret=test-secret&response=huge");
    try testing.expectEqualStrings("the answer is too long", reply.failed);
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, base, "huge"));
}

test "nobody listening, and TLS spoken to a server that has none, are failures" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, "http://127.0.0.1:1/siteverify", "good"));
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, "https://127.0.0.1:11080/siteverify", "good"));
}

test "a provider that takes more than five seconds is given up on" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(captcha.Verdict.unavailable, verdict(arena, secret, base, "slow"));
}
