//! SMTP integration tests against the throwaway Mailpit servers of scripts/test-mail.sh:
//!   scripts/test-mail.sh start
//!   zig build test-mail
//!   scripts/test-mail.sh verify     (what the servers received is checked there)
//! Each test sends mails with a subject of its own and asserts only the sender's side (sent, or
//! failed); `verify` then checks that exactly the mails that were reported sent have arrived, and
//! that none of the refused ones did.
const std = @import("std");
const c = @import("curl");
const outbox = @import("mail/outbox.zig");
const settings_mod = @import("mail/settings.zig");
const smtp_curl = @import("mail/smtp_curl.zig");

const testing = std.testing;

const plain_port = 11025;
const starttls_port = 11026;
const smtps_port = 11027;
/// scripts/test-mail.sh writes it; its subject alternative name is `localhost` and nothing else.
const ca_file = ".zig-cache/test-mail/cert.pem";

fn base(port: u16, encryption: settings_mod.Encryption) settings_mod.Settings {
    return .{ .host = "127.0.0.1", .port = port, .encryption = encryption, .username = "", .password = "", .from = "noreply@example.com", .ca_file = "" };
}

fn send(s: settings_mod.Settings, to: []const u8, subject: []const u8, body: []const u8) outbox.Outcome {
    var smtp: smtp_curl.Smtp = .{ .gpa = testing.allocator, .io = testing.io, .settings = &s, .site_name = "uPste" };
    const d = smtp.deliverer();
    return d.run(d.ctx, .{ .kind = .confirm, .user_id = null, .to = to, .subject = subject, .body = body });
}

fn failedWith(o: outbox.Outcome) !i32 {
    switch (o) {
        .sent => return error.TestExpectedFailure,
        .failed => |code| return code,
    }
}

test "plain: a mail is sent" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    const o = send(base(plain_port, .none), "you@example.com", "t1 plain", "Hello.\n");
    try testing.expectEqual(outbox.Outcome.sent, o);
}

test "plain: a body with other scripts and a line that starts with a dot arrives whole" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    const o = send(base(plain_port, .none), "you@example.com", "t2 utf8", "\xe5\x90\x8d\xe5\x89\x8d,\n.dot first\n..two dots\n");
    try testing.expectEqual(outbox.Outcome.sent, o);
}

test "starttls with a password: sent over TLS to a server that insists on it" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var s = base(starttls_port, .starttls);
    s.host = "localhost";
    s.ca_file = ca_file;
    s.username = "zup";
    s.password = "zup-test-secret";
    try testing.expectEqual(outbox.Outcome.sent, send(s, "you@example.com", "t3 starttls auth", "Hello.\n"));
}

test "starttls required: a server that cannot do it is sent nothing" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    const code = try failedWith(send(base(plain_port, .starttls), "you@example.com", "t4 no downgrade", "Hello.\n"));
    try testing.expectEqual(@as(i32, c.CURLE_USE_SSL_FAILED), code);
}

test "starttls: a certificate for another name is refused" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    // The server's certificate names `localhost`; this connects to 127.0.0.1.
    var s = base(starttls_port, .starttls);
    s.ca_file = ca_file;
    s.username = "zup";
    s.password = "zup-test-secret";
    const code = try failedWith(send(s, "you@example.com", "t5 wrong name", "Hello.\n"));
    try testing.expect(code == c.CURLE_PEER_FAILED_VERIFICATION or code == c.CURLE_SSL_CONNECT_ERROR);
}

test "starttls: a certificate from a CA that is not trusted is refused" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var s = base(starttls_port, .starttls);
    s.host = "localhost"; // the right name, but no MAIL_CA_FILE: only the system's CAs count
    s.username = "zup";
    s.password = "zup-test-secret";
    const code = try failedWith(send(s, "you@example.com", "t6 untrusted", "Hello.\n"));
    try testing.expect(code == c.CURLE_PEER_FAILED_VERIFICATION or code == c.CURLE_SSL_CONNECT_ERROR);
}

test "starttls: a wrong password is refused" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var s = base(starttls_port, .starttls);
    s.host = "localhost";
    s.ca_file = ca_file;
    s.username = "zup";
    s.password = "not-the-password";
    try testing.expectEqual(@as(i32, c.CURLE_LOGIN_DENIED), try failedWith(send(s, "you@example.com", "t7 wrong password", "Hello.\n")));
}

test "smtps: TLS from the first byte" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    var s = base(smtps_port, .smtps);
    s.host = "localhost";
    s.ca_file = ca_file;
    try testing.expectEqual(outbox.Outcome.sent, send(s, "you@example.com", "t8 smtps", "Hello.\n"));
}

test "smtps against a server that does not speak TLS fails" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    _ = try failedWith(send(base(plain_port, .smtps), "you@example.com", "t9 smtps to plain", "Hello.\n"));
}

test "a line break in the address never reaches the server" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    const o = send(base(plain_port, .none), "you@example.com\r\nRCPT TO:<evil@example.com>", "t10 injection", "Hello.\n");
    try testing.expectEqual(@as(i32, smtp_curl.local_failure), try failedWith(o));
}

test "a server that is not there fails, and soon" {
    try smtp_curl.globalInit();
    defer smtp_curl.globalCleanup();
    const code = try failedWith(send(base(11099, .none), "you@example.com", "t11 nobody home", "Hello.\n"));
    try testing.expectEqual(@as(i32, c.CURLE_COULDNT_CONNECT), code);
}
