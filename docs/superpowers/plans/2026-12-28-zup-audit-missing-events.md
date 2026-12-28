# Audit records the log does not have yet — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Write `audit` lines for a revoked session being used, a changed display preference, a reset token that does not work, and a visitor's post refused for CSRF or Origin (Issue #50).

**Architecture:** Three of the four are a record at the place that already makes the decision (`account_ui.preferences`, `ui.visitorPost`, `password_ui.accountFor`'s callers). For revocation, `session.Store` keeps a second, bounded table of ended sessions (with the reason); the next request that sends such a cookie takes the entry and records it once. Screens and responses do not change.

**Tech Stack:** Zig 0.17.1, `zig build test` (no database needed), `scripts/e2e.sh` (throwaway MySQL in Docker).

**Spec:** `docs/superpowers/specs/2026-12-27-zup-access-log-design.md`, chapter 4 (4.2 to 4.5) and chapter 6.

## Global Constraints

- New events: `session_revoked` (warn: `reason`, `user`, `ip`), `preferences_changed` (info: `user`, `ip`).
- New reasons: `account_deleted`, `password_hash_changed`, `token_expired`, `token_unknown`, `origin`, `csrf`.
- No line carries an address, a password, a key, a session, a token or a code.
- Screens, status codes, headers and cookies of every response stay as they are.
- A record never makes a database query of its own.
- Ended sessions are kept until 24 h after the session was made, at most 4096 of them, oldest session dropped first; they do not count against the 16 per user.
- Commit messages are the subject line only (plus the `Co-Authored-By` trailer). Never `--no-verify`. If a commit fails, stop and report.
- Work on the branch `feat/audit-missing-events`.

## Review Focus

- Signing in again while the browser still sends a revoked cookie: one `session_revoked`, then the `login` (test in Task 5).
- A revoked cookie on a file request: no line, and the entry stays for the next page request (test in Task 5).
- A request that sees the change in the database before the store has ended the sessions, then the store ends them: one line, not two (test in Task 5).
- A reset token whose account is gone: `token_unknown`, no `user` (test in Task 3).
- A saved preference that is a zone no longer in the list, sent back unchanged: no line (test in Task 1).

## File Structure

| File | Change |
|---|---|
| `src/audit.zig` | 2 events, 6 reasons |
| `src/web/session.zig` | ended sessions: `Revocation`, `takeRevoked`; `destroyAllForUser` takes the time and the reason; `destroy` returns `bool` |
| `src/web/ui.zig` | record `session_revoked`; `visitorPost` takes the event of its refusals |
| `src/web/account_ui.zig` | record `preferences_changed` |
| `src/web/password_ui.zig` | token reasons; event for `visitorPost`; reason for `destroyAllForUser` |
| `src/web/register_ui.zig` | event for `visitorPost` |
| `src/web/admin_ui.zig` | reason for `destroyAllForUser` |
| `scripts/e2e.sh`, `docs/ops.md` | checks and documentation |

---

### Task 1: `preferences_changed`

**Files:**
- Modify: `src/audit.zig` (`Event`)
- Modify: `src/web/account_ui.zig` (`preferences`, about line 119)
- Test: `src/web/account_ui.zig`

**Interfaces:**
- Produces: `audit.Event.preferences_changed` (level info).

- [ ] **Step 1: Write the failing test** — in `src/web/account_ui.zig`, after the test `"preferences: what is not allowed is a 400 and changes nothing"`:

```zig
test "preferences: a change is recorded once, a save that changes nothing is not" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    const line = "level=info scope=audit event=preferences_changed user=7 ip=203.0.113.5\n";
    const cases = [_]struct { fields: []const u8, record: []const u8 }{
        // no row yet: the defaults are what is stored
        .{ .fields = "timezone=UTC&pagination-items=6", .record = "" },
        .{ .fields = "timezone=UTC&pagination-items=9", .record = line },
        .{ .fields = "timezone=UTC&pagination-items=9", .record = "" },
        .{ .fields = "timezone=Asia%2FTokyo&pagination-items=9", .record = line },
        // refused: nothing is saved
        .{ .fields = "timezone=Mars%2FBase&pagination-items=4", .record = "" },
    };
    for (cases) |c| {
        _ = try fx.signedPost("/u/preferences", me, c.fields, t0);
        try testing.expectEqualStrings(c.record, try fx.takeAudit());
    }
    // a stored zone that the list no longer has, sent back as it is
    try fx.db.savePreferences(7, "Old/Name", 9, "now");
    _ = try fx.signedPost("/u/preferences", me, "timezone=Old%2FName&pagination-items=9", t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
}
```

- [ ] **Step 2: Run it and see it fail**

Run: `zig build test`
Expected: FAIL in this test, expected the `preferences_changed` line, found empty.

- [ ] **Step 3: Implement**

`src/audit.zig`, in `Event`, after `apikey_reset,`:

```zig
    preferences_changed,
```

`src/web/account_ui.zig`, replace from `var buf: [19]u8 = undefined;` to the end of `preferences`:

```zig
    var buf: [19]u8 = undefined;
    const now = clock.formatUtc(&buf, @intCast(@divFloor(now_ms, 1000)));
    // Looked at before the write: a save that changes nothing is not recorded (spec 4.5).
    const changed = !std.mem.eql(u8, zone, stored.timezone) or items.? != stored.pagination_items;
    try self.db.savePreferences(v.user.id, zone, items.?, now);
    if (changed) self.state.audit.record(.{ .event = .preferences_changed, .user = v.user.id, .ip = v.ip });
    return self.redirect(arena, .see_other, "/u/preferences?done=saved");
}
```

- [ ] **Step 4: Run the tests**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/audit.zig src/web/account_ui.zig
git commit -m "feat(audit): record a change of the display preferences" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 2: visitor posts refused for CSRF or Origin

**Files:**
- Modify: `src/audit.zig` (`Reason`)
- Modify: `src/web/ui.zig` (`visitorPost`, about line 786; `loginSubmit`)
- Modify: `src/web/register_ui.zig` (`submit`, about line 122)
- Modify: `src/web/password_ui.zig` (`setSubmit`, `requestSubmit`)
- Test: `src/web/ui.zig`, `src/web/register_ui.zig`, `src/web/password_ui.zig`

**Interfaces:**
- Produces: `audit.Reason.origin`, `audit.Reason.csrf`; `pub fn visitorPost(self: Self, arena: Allocator, req: Request, now_ms: i64, event: audit.Event) !Entry`.

- [ ] **Step 1: Write the failing tests**

`src/web/ui.zig`, after the test `"a refused source leaves nothing in the table of emails"`:

```zig
test "a sign-in post refused for its Origin or its token is recorded" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const page = try fx.loginPage("/login", t0);
    const body = try fx.form(page.token, "me%40example.com", "correct+horse");
    const foreign = try fx.call(.{ .method = .POST, .path = "/login", .host = host, .origin = "https://evil.example", .cookie = page.cookie, .body = body, .client_ip = "203.0.113.50" }, t0);
    try testing.expectEqual(http.Status.forbidden, foreign.status);
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=origin ip=203.0.113.50\n", try fx.takeAudit());
    const csrf_line = "level=warn scope=audit event=login_failed reason=csrf ip=203.0.113.5\n";
    const wrong = try fx.form(try wrongToken(fx.arena(), page.token), "me%40example.com", "correct+horse");
    // no cookie of the form, a token that is not the cookie's, no token at all
    const posts = [_]struct { []const u8, ?[]const u8 }{ .{ body, null }, .{ wrong, page.cookie }, .{ "x=1", page.cookie } };
    for (posts) |p| {
        try testing.expectEqual(http.Status.forbidden, (try fx.post("/login", p[0], p[1], t0)).status);
        try testing.expectEqualStrings(csrf_line, try fx.takeAudit());
    }
}
```

`src/web/register_ui.zig`, in the test `"a post without the token or from another origin is refused before anything is read"`, add after the `no_token` status check:

```zig
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=csrf ip=203.0.113.5\n", try fx.takeAudit());
```

and after the `foreign` status check:

```zig
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=origin ip=203.0.113.5\n", try fx.takeAudit());
```

`src/web/password_ui.zig`, at the end of the file:

```zig
test "reset posts refused for their Origin or their token are recorded" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    for ([_][]const u8{ "/password/email", "/password/reset" }) |path| {
        const page = try fx.loginPage("/password/email", t0);
        const body = try std.fmt.allocPrint(fx.arena(), "csrf={s}&email=me%40example.com", .{page.token});
        const foreign = try fx.call(.{ .method = .POST, .path = path, .host = fixture.host, .origin = "https://evil.example", .cookie = page.cookie, .body = body, .client_ip = "203.0.113.5" }, t0);
        try testing.expectEqual(http.Status.forbidden, foreign.status);
        try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=origin ip=203.0.113.5\n", try fx.takeAudit());
        try testing.expectEqual(http.Status.forbidden, (try fx.post(path, "x=1", page.cookie, t0)).status);
        try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=csrf ip=203.0.113.5\n", try fx.takeAudit());
    }
}
```

- [ ] **Step 2: Run them and see them fail**

Run: `zig build test`
Expected: FAIL in the three tests (empty audit output).

- [ ] **Step 3: Implement**

`src/audit.zig`, at the end of `Reason`:

```zig
    /// The `Origin` of a visitor's post names another host.
    origin,
    /// A visitor's post without the form's cookie and token, or with ones that do not match.
    csrf,
```

`src/web/ui.zig`, replace `visitorPost` and add `turnAway` after it:

```zig
        /// The post of such a form: `Origin` and the token are checked before anything is read. A
        /// refusal is recorded as `event`, the one the page uses for what it turns away.
        pub fn visitorPost(self: Self, arena: Allocator, req: Request, now_ms: i64, event: audit.Event) !Entry {
            const a = try self.authenticate(arena, req, now_ms);
            if (a.user) |u| {
                var r = try self.redirect(arena, .see_other, "/");
                r.user = u.id;
                return .{ .answer = r };
            }
            if (!csrf.originOk(req.origin, req.host)) return self.turnAway(arena, req, a, event, .origin);
            const value = loginCookie(req) orelse return self.turnAway(arena, req, a, event, .csrf);
            const token = csrf.loginToken(&self.state.login_key, &value);
            if (!csrf.tokenMatches(&token, try forms.field(arena, req.body, "csrf"))) return self.turnAway(arena, req, a, event, .csrf);
            return .{ .visitor = .{ .token = token, .sid = a.sid } };
        }

        fn turnAway(self: Self, arena: Allocator, req: Request, a: Auth, event: audit.Event, reason: audit.Reason) !Entry {
            self.state.audit.record(.{ .event = event, .reason = reason, .ip = req.client_ip });
            return .{ .answer = try self.forbidden(arena, a, req.secure) };
        }
```

Callers:

- `src/web/ui.zig` `loginSubmit`: `self.visitorPost(arena, req, now_ms, .login_failed)`
- `src/web/register_ui.zig` `submit`: `self.visitorPost(arena, req, now_ms, .register_refused)`
- `src/web/password_ui.zig` `setSubmit` and `requestSubmit`: `self.visitorPost(arena, req, now_ms, .password_reset_refused)`

- [ ] **Step 4: Run the tests**

Run: `zig build test`
Expected: PASS. If an older test now sees an extra line in `takeAudit`, it posted without a token on purpose: add the expected `reason=csrf` line to that test, do not drop the record.

- [ ] **Step 5: Commit**

```bash
git add src/audit.zig src/web/ui.zig src/web/register_ui.zig src/web/password_ui.zig
git commit -m "feat(audit): record visitor posts refused for CSRF or Origin" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 3: reset tokens that do not work

**Files:**
- Modify: `src/audit.zig` (`Reason`)
- Modify: `src/web/password_ui.zig` (`accountFor`, `badToken`, `linkPage`, `setSubmit`)
- Test: `src/web/password_ui.zig`

**Interfaces:**
- Produces: `audit.Reason.token_expired`, `audit.Reason.token_unknown`.

- [ ] **Step 1: Write the failing test** — at the end of `src/web/password_ui.zig`:

```zig
test "reset: a token that does not work is recorded as expired or unknown, with no user" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const token = try mailedToken(&fx, &box, t0);
    _ = try fx.takeAudit();
    const expired = "level=warn scope=audit event=password_reset_refused reason=token_expired ip=203.0.113.5\n";
    const unknown = "level=warn scope=audit event=password_reset_refused reason=token_unknown ip=203.0.113.5\n";
    const late = t0 + 3_600_000;

    _ = try fx.get(try linkPath(&fx, token), null, t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
    _ = try fx.get(try linkPath(&fx, token), null, late);
    try testing.expectEqualStrings(expired, try fx.takeAudit());
    _ = try setPassword(&fx, token, "battery+staple", "battery+staple", "203.0.113.5", late);
    try testing.expectEqualStrings(expired, try fx.takeAudit());

    const zeros: [64]u8 = @splat('0');
    for ([_][]const u8{ "", "abc", &zeros }) |bad| {
        _ = try fx.get(try linkPath(&fx, bad), null, t0);
        try testing.expectEqualStrings(unknown, try fx.takeAudit());
        _ = try setPassword(&fx, bad, "battery+staple", "battery+staple", "203.0.113.5", t0);
        try testing.expectEqualStrings(unknown, try fx.takeAudit());
    }

    // an account that is gone
    _ = fx.db.logins.orderedRemove(0); // the fixture's row owns nothing of its own
    _ = try fx.get(try linkPath(&fx, token), null, t0);
    try testing.expectEqualStrings(unknown, try fx.takeAudit());
}
```

- [ ] **Step 2: Run it and see it fail**

Run: `zig build test`
Expected: FAIL (expected `token_expired`, found empty).

- [ ] **Step 3: Implement**

`src/audit.zig`, at the end of `Reason`:

```zig
    /// A reset link that zup made, after its hour.
    token_expired,
    /// Any other reset link that does not work: never made, used, replaced, misshapen, or of no account.
    token_unknown,
```

`src/web/password_ui.zig`, replace `accountFor` and `badToken`:

```zig
/// What a link's token names.
const Link = union(enum) {
    account: model.LoginUser,
    /// zup made it, and its hour is over.
    expired,
    /// Anything else.
    unknown,
};

fn accountFor(self: anytype, arena: Allocator, now_ms: i64, token: []const u8) !Link {
    if (!wellFormed(token)) return .unknown;
    const row = (try self.db.findResetToken(arena, &tokenHash(token))) orelse return .unknown;
    // zup wrote the time and only zup reads it: a row from the future is not a live one either.
    const age = @divFloor(now_ms, 1000) - row.created;
    if (row.created < 0 or age < 0) return .unknown;
    if (age >= token_lifetime_s) return .expired;
    const user = (try self.db.findUserByEmail(arena, row.email)) orelse return .unknown;
    return .{ .account = user };
}

fn badToken(self: anytype, arena: Allocator, client_ip: []const u8, reason: audit.Reason) !ui.Response {
    refusedPost(self, client_ip, reason);
    return .{ .status = .not_found, .body = try layout.problem(arena, self.ctx(), "Reset Password", msg_bad_token) };
}
```

`refusedPost` is now also used for the link page: rename it to `recordRefusal` (all its callers in this file), keeping its doc comment `/// The source only: never the address that was asked for.`

In `linkPage`, replace the `if ((try accountFor(...)) == null) { ... }` block:

```zig
    const why: ?audit.Reason = switch (try accountFor(self, arena, now_ms, token)) {
        .account => null,
        .expired => .token_expired,
        .unknown => .token_unknown,
    };
    if (why) |reason| {
        var r = try badToken(self, arena, req.client_ip, reason);
        r.set_cookie = v.set_cookie;
        return r;
    }
```

In `setSubmit`, replace `const user = (try accountFor(...)) orelse return badToken(self, arena);`:

```zig
    const user = switch (try accountFor(self, arena, now_ms, token)) {
        .account => |u| u,
        .expired => return badToken(self, arena, req.client_ip, .token_expired),
        .unknown => return badToken(self, arena, req.client_ip, .token_unknown),
    };
```

and the race below it:

```zig
        if (err == error.TokenGone) return badToken(self, arena, req.client_ip, .token_unknown);
```

- [ ] **Step 4: Run the tests**

Run: `zig build test`
Expected: PASS. If an older test now sees an extra line in `takeAudit`, that record is wanted: add the expected line to that test, do not drop the record.

- [ ] **Step 5: Commit**

```bash
git add src/audit.zig src/web/password_ui.zig
git commit -m "feat(audit): record password reset tokens that do not work" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 4: the store keeps ended sessions

**Files:**
- Modify: `src/web/session.zig`
- Modify: `src/web/ui.zig` (the two `destroy` calls, and the one in `logout`)
- Modify: `src/web/admin_ui.zig` (`writeBanned` and its two callers)
- Modify: `src/web/password_ui.zig` (`setSubmit`)
- Test: `src/web/session.zig`

**Interfaces:**
- Produces, in `session.zig`:
  - `pub const Revocation = enum { banned, account_deleted, password_hash_changed };`
  - `pub const Revoked = struct { user_id: u64, why: Revocation };`
  - `pub fn destroy(self: *Store, io: Io, id: []const u8) bool` — true when it removed a session.
  - `pub fn destroyAllForUser(self: *Store, io: Io, now_ms: i64, user_id: u64, why: ?Revocation) usize` — the number removed from the live table; with a null `why` nothing is kept.
  - `pub fn takeRevoked(self: *Store, io: Io, now_ms: i64, id: []const u8) ?Revoked` — once per cookie.
  - fields `revoked`, `max_revoked: usize = 4096`.

- [ ] **Step 1: Write the failing tests** — in `src/web/session.zig`, replace the test `"destroy and destroyAllForUser"` and add the ones after it:

```zig
test "destroy and destroyAllForUser" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const a = try st.create(io, 0, 1, no_fp);
    const b = try st.create(io, 0, 1, no_fp);
    const c = try st.create(io, 0, 2, no_fp);
    try std.testing.expect(st.destroy(io, &a.id));
    try std.testing.expect(!st.destroy(io, &a.id));
    try std.testing.expect(st.lookup(io, 1, &a.id, true) == null);
    try std.testing.expect(!st.destroy(io, "not an id")); // harmless
    try std.testing.expectEqual(@as(usize, 1), st.destroyAllForUser(io, 1, 1, .banned));
    try std.testing.expect(st.lookup(io, 1, &b.id, true) == null);
    try std.testing.expect(st.lookup(io, 1, &c.id, true) != null);
    try std.testing.expectEqual(@as(usize, 0), st.destroyAllForUser(io, 1, 0, .banned));
    try std.testing.expectEqual(@as(usize, 1), st.map.count());
}

test "a session ended for its user is told of once, with the first reason" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const a = try st.create(io, 0, 7, no_fp);
    _ = st.destroyAllForUser(io, 1, 7, .banned);
    _ = st.destroyAllForUser(io, 2, 7, .account_deleted); // nothing live is left
    const got = st.takeRevoked(io, 3, &a.id).?;
    try std.testing.expectEqual(@as(u64, 7), got.user_id);
    try std.testing.expectEqual(Revocation.banned, got.why);
    try std.testing.expect(st.takeRevoked(io, 4, &a.id) == null);
    try std.testing.expect(st.takeRevoked(io, 4, "not an id") == null);
}

test "what was ended by its owner, or had expired, is not told of" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const out = try st.create(io, 0, 1, no_fp);
    _ = st.destroy(io, &out.id);
    try std.testing.expect(st.takeRevoked(io, 1, &out.id) == null);
    const old = try st.create(io, 0, 1, no_fp);
    try std.testing.expectEqual(@as(usize, 1), st.destroyAllForUser(io, idle, 1, .banned));
    try std.testing.expect(st.takeRevoked(io, idle + 1, &old.id) == null);
    try std.testing.expectEqual(@as(usize, 0), st.revoked.count());
}

test "an ended session is kept until the session's lifetime would have run out" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const a = try st.create(io, 0, 1, no_fp);
    const b = try st.create(io, 0, 1, no_fp);
    _ = st.destroyAllForUser(io, 1, 1, .banned);
    // past the idle time, which no longer applies
    try std.testing.expect(st.takeRevoked(io, absolute_ttl_ms - 1, &a.id) != null);
    try std.testing.expect(st.takeRevoked(io, absolute_ttl_ms, &b.id) == null);
}

test "ended sessions are bounded: the one of the oldest session goes first" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    st.max_revoked = 2;
    const newest = try st.create(io, 30, 1, no_fp);
    const oldest = try st.create(io, 10, 2, no_fp);
    const middle = try st.create(io, 20, 3, no_fp);
    _ = st.destroyAllForUser(io, 40, 1, .banned);
    _ = st.destroyAllForUser(io, 40, 2, .banned);
    _ = st.destroyAllForUser(io, 40, 3, .banned);
    try std.testing.expectEqual(@as(usize, 2), st.revoked.count());
    try std.testing.expect(st.takeRevoked(io, 41, &oldest.id) == null);
    try std.testing.expect(st.takeRevoked(io, 41, &middle.id) != null);
    try std.testing.expect(st.takeRevoked(io, 41, &newest.id) != null);
}

test "sessions ended with no reason are not told of" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const a = try st.create(io, 0, 1, no_fp);
    try std.testing.expectEqual(@as(usize, 1), st.destroyAllForUser(io, 1, 1, null));
    try std.testing.expect(st.lookup(io, 2, &a.id, false) == null);
    try std.testing.expect(st.takeRevoked(io, 2, &a.id) == null);
}

test "ended sessions do not count against the per-user cap" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    for (0..max_per_user) |_| _ = try st.create(io, 0, 1, no_fp);
    _ = st.destroyAllForUser(io, 1, 1, .password_hash_changed);
    var live: [max_per_user]Id = undefined;
    for (&live) |*id| id.* = (try st.create(io, 2, 1, no_fp)).id;
    for (live) |id| try std.testing.expect(st.lookup(io, 3, &id, false) != null);
    try std.testing.expectEqual(@as(usize, max_per_user), st.revoked.count());
}
```

- [ ] **Step 2: Run them and see them fail**

Run: `zig build test`
Expected: compile errors (`Revocation`, `takeRevoked`, `revoked` do not exist).

- [ ] **Step 3: Implement the store**

In `src/web/session.zig`, change the module comment's last line to
`//! The operations below are the whole interface; a Redis or database store would offer the same.`
and add after `pub const Created`:

```zig
/// Why a session was ended from outside it (access log spec, section 4.2).
pub const Revocation = enum { banned, account_deleted, password_hash_changed };

pub const Revoked = struct { user_id: u64, why: Revocation };

/// What is kept of an ended session, until its cookie comes back.
const Ended = struct { user_id: u64, why: Revocation, created_ms: i64 };
```

In `Store`, add the fields after `last_sweep_ms`:

```zig
    /// Sessions ended for their users, by the same key as `map`. Apart from it: they are no session,
    /// and take no place of one.
    revoked: std.AutoHashMapUnmanaged([32]u8, Ended) = .empty,
    max_revoked: usize = 4096,
```

`deinit` also does `self.revoked.deinit(self.gpa);`.

Replace `destroy` and `destroyAllForUser`, and add `takeRevoked`:

```zig
    /// Ends one session; true when there was one.
    pub fn destroy(self: *Store, io: Io, id: []const u8) bool {
        const key = keyFromCookie(id) orelse return false;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.map.remove(key);
    }

    /// Ends every session of a user (a ban, a deletion or a password reset) and keeps why, for
    /// `takeRevoked`; returns how many. A null `why` keeps nothing: there is nothing to tell of.
    pub fn destroyAllForUser(self: *Store, io: Io, now_ms: i64, user_id: u64, why: ?Revocation) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var n: usize = 0;
        var it = self.map.iterator();
        while (it.next()) |e| {
            const s = e.value_ptr.*;
            if (s.user_id != user_id) continue;
            // One that had run out was over already.
            if (why) |w| {
                if (!self.expired(s, now_ms)) self.keepEnded(now_ms, e.key_ptr.*, .{ .user_id = user_id, .why = w, .created_ms = s.created_ms });
            }
            self.map.removeByPtr(e.key_ptr);
            n += 1;
        }
        return n;
    }

    /// Whether this cookie was of a session ended for its user; it is told only once.
    pub fn takeRevoked(self: *Store, io: Io, now_ms: i64, id: []const u8) ?Revoked {
        const key = keyFromCookie(id) orelse return null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const e = (self.revoked.fetchRemove(key) orelse return null).value;
        if (now_ms - e.created_ms >= absolute_ttl_ms) return null;
        return .{ .user_id = e.user_id, .why = e.why };
    }

    fn keepEnded(self: *Store, now_ms: i64, key: [32]u8, e: Ended) void {
        if (self.revoked.count() >= self.max_revoked) {
            self.sweepEnded(now_ms);
            if (self.revoked.count() >= self.max_revoked) self.dropOldestEnded();
        }
        // Without memory there is no line later; the session ends all the same.
        self.revoked.put(self.gpa, key, e) catch {};
    }

    fn sweepEnded(self: *Store, now_ms: i64) void {
        var it = self.revoked.iterator();
        while (it.next()) |e| {
            if (now_ms - e.value_ptr.created_ms >= absolute_ttl_ms) self.revoked.removeByPtr(e.key_ptr);
        }
    }

    fn dropOldestEnded(self: *Store) void {
        var oldest: ?[32]u8 = null;
        var oldest_ms: i64 = std.math.maxInt(i64);
        var it = self.revoked.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.created_ms < oldest_ms) {
                oldest_ms = e.value_ptr.created_ms;
                oldest = e.key_ptr.*;
            }
        }
        if (oldest) |k| _ = self.revoked.remove(k);
    }
```

In `sweep`, add as the last statement: `self.sweepEnded(now_ms);`

- [ ] **Step 4: Fix the callers**

`src/web/ui.zig`: the three calls of `destroy` (in `drop`, `signIn`, `logout`) become `_ = self.state.sessions.destroy(...)`.

`src/web/admin_ui.zig`: add `const session = @import("session.zig");` with the imports. `writeBanned` gets the reason:

```zig
/// Makes the account banned or not.
/// `action` names what the admin asked for, for the log of a refusal: a deletion bans first.
/// `why` is what the holders of the account's sessions are told of in the log.
fn writeBanned(self: anytype, arena: Allocator, v: ui.Viewer, id: u64, banned_now: bool, action: []const u8, why: session.Revocation, now_ms: i64) !Write {
```

and its last lines:

```zig
    // An unban of an account that was not banned changes nothing, and nothing is told of it (#53).
    _ = self.state.sessions.destroyAllForUser(self.io, now_ms, id, if (changed or banned_now) why else null);
```

In `setBanned`: `writeBanned(self, arena, v, id, banned_now, if (banned_now) "ban" else "unban", .banned, now_ms)`.
In `deleteUser`: `writeBanned(self, arena, v, id, true, "delete", .account_deleted, now_ms)`.

`src/web/password_ui.zig` `setSubmit`:

```zig
    _ = self.state.sessions.destroyAllForUser(self.io, now_ms, user.id, .password_hash_changed);
```

- [ ] **Step 5: Run the tests**

Run: `zig build test`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add src/web/session.zig src/web/ui.zig src/web/admin_ui.zig src/web/password_ui.zig
git commit -m "feat(session): keep why a user's sessions were ended" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 5: `session_revoked`

**Files:**
- Modify: `src/audit.zig` (`Event`, `level`, `Reason`)
- Modify: `src/web/ui.zig` (`authenticate`, `drop`, `logout`)
- Test: `src/web/ui.zig`, `src/web/admin_ui.zig`, `src/web/password_ui.zig`

**Interfaces:**
- Consumes: `Store.takeRevoked`, `Store.destroy` returning `bool`, `Store.destroyAllForUser(io, now_ms, user_id, why: ?Revocation)` from Task 4.
- Produces: `audit.Event.session_revoked` (warn), `audit.Reason.account_deleted`, `audit.Reason.password_hash_changed`.

- [ ] **Step 1: Write the failing tests**

`src/web/ui.zig`, after the test of Task 2:

```zig
/// The account page asked for with `cookie` from another source than the sign-in.
fn visit(fx: *Fx, cookie: []const u8, now_ms: i64) !Response {
    return fx.call(.{ .method = .GET, .path = "/", .host = host, .cookie = cookie, .client_ip = "198.51.100.7" }, now_ms);
}

fn revokedLine(comptime reason: []const u8) []const u8 {
    return "level=warn scope=audit event=session_revoked reason=" ++ reason ++ " user=7 ip=198.51.100.7\n";
}

test "a session found invalid against the database is recorded once, with why" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const other = try password.hash(testing.io, "something else", 4);
    const Change = enum { banned, not_approved, not_confirmed, password_hash, gone };
    const lines = [_][]const u8{ revokedLine("banned"), revokedLine("not_approved"), revokedLine("not_confirmed"), revokedLine("password_hash_changed"), revokedLine("account_deleted") };
    for ([_]Change{ .banned, .not_approved, .not_confirmed, .password_hash, .gone }, lines) |change, line| {
        const me = try fx.signIn(t0);
        _ = try fx.takeAudit();
        const before = fx.db.logins.items[0];
        switch (change) {
            .banned => fx.db.logins.items[0].banned = true,
            .not_approved => fx.db.logins.items[0].enabled = false,
            .not_confirmed => fx.db.logins.items[0].confirmed = false,
            .password_hash => fx.db.logins.items[0].password = &other,
            .gone => _ = fx.db.logins.orderedRemove(0), // the fixture's row owns nothing of its own
        }
        try testing.expectEqualStrings("/login", (try visit(&fx, me, t0)).location.?);
        try testing.expectEqualStrings(line, try fx.takeAudit());
        _ = try visit(&fx, me, t0);
        try testing.expectEqualStrings("", try fx.takeAudit());
        if (change == .gone) try fx.db.addLogin(before) else fx.db.logins.items[0] = before;
    }
}

test "a cookie of a session the store ended is recorded once, where it comes back" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const second = try fx.signIn(t0);
    const token = try fx.csrfOf(second, t0);
    _ = try fx.takeAudit();
    _ = fx.state.sessions.destroyAllForUser(testing.io, t0, 7, .banned);
    // a file request neither records nor uses up
    try testing.expect(!fx.state.ownerIsViewing(testing.io, t0 + 1, me, 7));
    try testing.expectEqualStrings("", try fx.takeAudit());
    const r = try visit(&fx, me, t0 + 1);
    try testing.expectEqualStrings("/login", r.location.?);
    try testing.expect(has(r.set_cookie.?, "Max-Age=0"));
    try testing.expect(r.user == null);
    try testing.expectEqualStrings(revokedLine("banned"), try fx.takeAudit());
    _ = try visit(&fx, me, t0 + 1);
    try testing.expectEqualStrings("", try fx.takeAudit());
    // a logout with such a cookie
    const body = try std.fmt.allocPrint(fx.arena(), "csrf={s}", .{token});
    _ = try fx.call(.{ .method = .POST, .path = "/logout", .host = host, .cookie = second, .body = body, .client_ip = "198.51.100.7" }, t0 + 1);
    try testing.expectEqualStrings(revokedLine("banned"), try fx.takeAudit());
}

test "signing in again with a revoked cookie: the revocation, then the login" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const page = try fx.loginPage("/login", t0);
    _ = fx.state.sessions.destroyAllForUser(testing.io, t0, 7, .password_hash_changed);
    _ = try fx.takeAudit();
    const both = try std.fmt.allocPrint(fx.arena(), "{s}; {s}", .{ me, page.cookie });
    const r = try fx.post("/login", try fx.form(page.token, "me%40example.com", "correct+horse"), both, t0);
    try testing.expectEqual(http.Status.see_other, r.status);
    try testing.expectEqualStrings("level=warn scope=audit event=session_revoked reason=password_hash_changed user=7 ip=203.0.113.5\n" ++
        "level=info scope=audit event=login via=password user=7 ip=203.0.113.5\n", try fx.takeAudit());
}

test "a change seen by a request before the store ends the sessions is recorded once" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();
    fx.db.logins.items[0].banned = true;
    _ = try visit(&fx, me, t0);
    try testing.expectEqualStrings(revokedLine("banned"), try fx.takeAudit());
    _ = fx.state.sessions.destroyAllForUser(testing.io, t0, 7, .banned);
    _ = try visit(&fx, me, t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
}
```

(If `password` or `has` is not already in scope in the test section of `ui.zig`, use the file's imports: `password` is imported at the top, `has` is `fixture.has`.)

`src/web/admin_ui.zig`, after the test `"ban and unban: token and Origin needed; the old session does not come back"`:

```zig
test "the holder of a session that a ban or a deletion ended is recorded with that reason" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    try fx.addAccount(9, "nine", "nine@example.com", false);
    const me = try fx.signIn(t0);
    const theirs = try fx.signInAs("user%40example.com", t0);
    const deleted = try fx.signInAs("nine%40example.com", t0);
    _ = try fx.signedPost("/a/users/8/ban", me, "", t0);
    _ = try fx.signedPost("/a/users/8/unban", me, "", t0);
    _ = try fx.signedPost("/a/users/9/delete", me, "", t0);
    _ = try fx.takeAudit();
    _ = try fx.get("/", theirs, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=session_revoked reason=banned user=8 ip=203.0.113.5\n", try fx.takeAudit());
    _ = try fx.get("/", deleted, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=session_revoked reason=account_deleted user=9 ip=203.0.113.5\n", try fx.takeAudit());
}
```

`src/web/password_ui.zig`, in the test `"reset: the new password works, every old session ends and a new one starts"`, add at the end:

```zig
    _ = try fx.takeAudit();
    _ = try fx.get("/z/", old_a, t0);
    try testing.expectEqualStrings("level=warn scope=audit event=session_revoked reason=password_hash_changed user=7 ip=203.0.113.5\n", try fx.takeAudit());
```

And after it:

```zig
test "an unban that changes nothing ends the sessions and records nothing" {
    var fx: Fx = undefined;
    try cast(&fx, "");
    defer fx.deinit();
    const me = try fx.signIn(t0);
    const theirs = try fx.signInAs("user%40example.com", t0);
    _ = try fx.takeAudit();
    _ = try fx.signedPost("/a/users/8/unban", me, "", t0);
    try testing.expectEqualStrings("/login", (try fx.get("/", theirs, t0)).location.?);
    try testing.expectEqualStrings("", try fx.takeAudit());
}
```

- [ ] **Step 2: Run them and see them fail**

Run: `zig build test`
Expected: FAIL (empty audit output where a `session_revoked` line is expected; the unban test passes already).

- [ ] **Step 3: Implement**

`src/audit.zig`:

- `Event`, after `logout,`: `session_revoked,`
- `level`, the warn arm: `.session_revoked, .login_failed, .upload_refused, .register_refused, .password_reset_refused, .admin_refused => .warn,`
- `Reason`, at the end:

```zig
    /// A session of an account that is no more.
    account_deleted,
    /// A session made with another hash than the stored one: a new password, or the PHP application's rehash.
    password_hash_changed,
```

`src/web/ui.zig`, in `authenticate`, replace from `const s = self.state.sessions.lookup(...)` to the fingerprint check:

```zig
            const s = self.state.sessions.lookup(self.io, now_ms, sid, true) orelse {
                self.reportRevoked(req, sid, now_ms);
                a.stale_cookie = true;
                return a;
            };
            const user = (try self.db.findUserById(arena, s.user_id)) orelse return self.drop(a, req, now_ms, s.user_id, .account_deleted);
            if (self.refusal(user)) |why| return self.drop(a, req, now_ms, s.user_id, why.reason());
            if (!std.mem.eql(u8, &password.fingerprint(user.password), &s.pw_fp)) return self.drop(a, req, now_ms, s.user_id, .password_hash_changed);
```

Replace `drop` and add the two helpers:

```zig
        /// The database no longer allows the session of this request's cookie.
        fn drop(self: Self, a: Auth, req: Request, now_ms: i64, user_id: u64, why: audit.Reason) Auth {
            const sid = a.sid.?;
            // Not there any more: another request recorded it, or the store ended it meanwhile.
            if (self.state.sessions.destroy(self.io, sid)) self.revoked(req, user_id, why) else self.reportRevoked(req, sid, now_ms);
            var out = a;
            out.stale_cookie = true;
            return out;
        }

        /// Records it if this cookie is of a session that the store ended for its user (spec 4.2).
        fn reportRevoked(self: Self, req: Request, sid: []const u8, now_ms: i64) void {
            const r = self.state.sessions.takeRevoked(self.io, now_ms, sid) orelse return;
            self.revoked(req, r.user_id, switch (r.why) {
                .banned => .banned,
                .account_deleted => .account_deleted,
                .password_hash_changed => .password_hash_changed,
            });
        }

        fn revoked(self: Self, req: Request, user_id: u64, why: audit.Reason) void {
            self.state.audit.record(.{ .event = .session_revoked, .reason = why, .user = user_id, .ip = req.client_ip });
        }
```

In `logout`, replace the `lookup` line:

```zig
            const s = self.state.sessions.lookup(self.io, now_ms, sid, false) orelse {
                self.reportRevoked(req, sid, now_ms);
                return self.toLogin(arena, .{ .stale_cookie = true }, req.secure);
            };
```

- [ ] **Step 4: Run the tests**

Run: `zig build test`
Expected: PASS. If an older test now sees an extra line in `takeAudit`, that record is wanted: add the expected line to that test, do not drop the record.

- [ ] **Step 5: Commit**

```bash
git add src/audit.zig src/web/ui.zig src/web/admin_ui.zig src/web/password_ui.zig
git commit -m "feat(audit): record the use of a revoked session" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```

---

### Task 6: documentation and end-to-end checks

**Files:**
- Modify: `docs/ops.md` (the `audit` table and the notes under it, about lines 140-171)
- Modify: `scripts/e2e.sh`

- [ ] **Step 1: Add the end-to-end checks**

In `scripts/e2e.sh`:

After `check "preferences: still one row" ...`:

```sh
check "preferences: the change is logged once, the same save again is not" "1" "$(grep -c ' event=preferences_changed user=4 ' "$WORK/server.log")"
```

After `check "banned user, wrong password is not told" ...`:

```sh
check "UI: a sign-in from another origin" "403" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" -H 'Origin: https://evil.example' -H 'X-Forwarded-For: 9.6.6.6' --data-urlencode csrf=x "$U/login")"
check "UI: ... is logged with its reason" "1" "$(grep -c ' event=login_failed reason=origin ip=9\.6\.6\.6$' "$WORK/server.log")"
```

After `check "admin: ... the old session stays signed out" ...`:

```sh
check "admin: the use of the revoked session is logged once" "1" "$(grep -c -E ' level=warn scope=audit event=session_revoked reason=banned user=6 ip=127\.0\.0\.1$' "$WORK/server.log")"
```

After `check "reset: the reset is logged" ...`:

```sh
  check "reset: the old session's use is logged" "1" "$(grep -c ' event=session_revoked reason=password_hash_changed user=90 ' "$WORK/server-18088.log")"
  check "reset: the used link is logged as unknown" "1" "$(grep -c ' event=password_reset_refused reason=token_unknown ip=' "$WORK/server-18088.log")"
```

- [ ] **Step 2: Run the end-to-end test**

```bash
scripts/test-db.sh start
scripts/test-mail.sh start
zig build --release=safe && scripts/e2e.sh
```

Expected: every line `ok`, exit status 0. If `libmariadb` headers are not found, add `-Dmariadb-include=/usr/include/mysql` to `zig build`. Afterwards stop the containers that this task started (`scripts/test-db.sh` and `scripts/test-mail.sh` have a stop command; read their usage).

- [ ] **Step 3: Update `docs/ops.md`**

In the `audit` table:

- add after the `logout` row:
  `| `session_revoked` | warn | `reason`(`banned`、`account_deleted`、`password_hash_changed`、`not_approved`、`not_confirmed`)、`user` |`
- add after the `apikey_reset` row:
  `| `preferences_changed` | info | `user` |`
- add `origin`、`csrf` to the reasons of `login_failed` and `register_refused`;
- add `token_expired`、`token_unknown`、`origin`、`csrf` to the reasons of `password_reset_refused`.

Add to the list under `理由の読み方:`:

```markdown
- `origin` は、サインインしていない人の投稿の `Origin` ヘッダが別のホストを指していた(別のサイトからの投稿が疑われる)。`csrf` は、フォームの Cookie かトークンがないか一致しない(古い画面や、zup の再起動をまたいだ画面でも出る)。回数制限より前の確認なので、送られた数だけ行が出る(`ACCESS_LOG=false` でも止まらない)。サインインした後の投稿を断った場合は、`audit` の行がない。
- `token_expired` は zup が発行して 1 時間を過ぎたリンク、`token_unknown` はそれ以外(未発行、使用済み、新しいリンクで置き換わった、形式違い、アカウントがない)。リンクを開く GET には回数制限がないので、叩かれた数だけ行が出る。
```

Add a paragraph after the `記録と実際の操作:` list:

```markdown
セッションの失効(`session_revoked`):

- BAN、BAN の解除、ユーザーの削除、パスワードの再設定で消したセッションは、その Cookie が次にページかログアウトに届いたときに 1 回記録する。`ip` は Cookie を送ってきた接続元。Cookie が届かなければ行はない。
- PHP 版や DB の直接の操作で変えた場合は、次のリクエストの確認で記録する。
- `password_hash_changed` は、パスワードの変更のほか、zup か PHP 版がコストの違いでハッシュを書き直したときにも出る。
- zup はこの控えをメモリに持つので、再起動すると失われる(元のセッションの作成から 24 時間、4096 件まで)。ログアウト、時間切れ、上限で追い出されたセッションは記録しない。BAN されていないユーザーへの解除でも、セッションは終わるが記録しない。
```

- [ ] **Step 4: Run the unit tests once more and commit**

```bash
zig build test
git add docs/ops.md scripts/e2e.sh
git commit -m "docs: describe the new audit records and test them end to end" -m "Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>"
```
