# More Precise Audit Records Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the `audit` lines say what really happened (issue #53): separate reasons for different events, no record for a change that changed nothing, no lost record for a change that was made.

**Architecture:** New values in `audit.Reason`, assigned where each refusal happens. The DB statements say whether they changed a row (`setBanned` gets `banned <> ?`, `deleteUpload` returns `bool`), and the handlers record only then. A statement retried after a lost connection that changes no row counts as a change when the row is as the statement would leave it.

**Tech Stack:** Zig 0.17.1 (`mise`), libmariadb, MySQL/MariaDB in Docker for the DB and e2e tests.

**Spec:** `docs/superpowers/specs/2026-12-27-zup-audit-precision-design.md`

## Global Constraints

- Branch `feat/audit-precision`. Commit messages are the subject line only, in English, plus the trailer `Co-Authored-By: Claude Sonnet 5.6 <noreply@anthropic.com>`. Never `--no-verify`. If a commit fails or times out, stop and report.
- Unit tests: `zig build test -Dmariadb-include=/usr/include/mysql`. Every build that links libmariadb on this machine needs that option.
- Screens, responses, mail texts, the form of a log line, event names, levels and fields do not change.
- Existing reason names keep the meaning that stays with them; new names are exactly `form_too_early`, `form_expired`, `captcha_unavailable`, `address_rate_limited`.
- No email address, password, key, session, token or code in an `audit` line.
- Docs under `docs/` are written in Japanese.

## Review Focus

1. A retried statement that its own guard refuses: not counted as done, so no file is deleted and no mail sent (Task 5, DB test).
2. A second BAN in a later second, on real MySQL, where `updated_at` differs: no change, no record (Task 4, DB test).
3. A form time from the future (clock set back): `form_too_early`, not `form` (Task 1).
4. Deleting an account that is already banned: the deletion goes on and records `user_deleted` only (Task 4).
5. Unbanning an account that is not banned: no record (Task 4).

---

### Task 1: Separate reasons for forms, captcha and limits

**Files:**
- Modify: `src/audit.zig` (`Reason`)
- Modify: `src/web/register_ui.zig` (`submit`), `src/web/password_ui.zig` (`requestSubmit`, `sendLink`), `src/web/ui.zig` (`loginSubmit`)
- Modify: `scripts/e2e.sh` (the check `log: the refused posts are logged, with the source only`)
- Test: the test blocks of the three `.zig` files

**Interfaces:**
- Produces: `audit.Reason` with `form_too_early`, `form_expired`, `captcha_unavailable`, `address_rate_limited`.

- [ ] **Step 1: Write the failing tests**

`src/web/register_ui.zig`: in the test `registrations and refused posts are recorded`, change the line after `_ = try send(&fx, form, .{}, "203.0.113.5", t0 + 2_000);` to expect `reason=form_too_early`:

```zig
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=form_too_early ip=203.0.113.5\n", try fx.takeAudit());
```

Add this test after it:

```zig
test "a refused time says whether the form was too new, too old or not this server's" {
    var fx: Fx = undefined;
    try fx.setup("/z");
    defer fx.deinit();
    var box: Mailbox = undefined;
    try box.start(&fx);
    defer box.deinit();
    const form = try openForm(&fx, t0);
    const stale = t0 + (24 * 60 * 60 + 10) * 1000;
    const cases = [_]struct { my_time: []const u8, at: i64, reason: []const u8 }{
        .{ .my_time = form.my_time, .at = t0 + 2_000, .reason = "form_too_early" },
        .{ .my_time = form.my_time, .at = t0 - 100_000, .reason = "form_too_early" }, // the clock went back
        .{ .my_time = form.my_time, .at = stale, .reason = "form_expired" },
        .{ .my_time = "forged", .at = waited, .reason = "form" },
        .{ .my_time = "", .at = waited, .reason = "form" },
    };
    for (cases, 0..) |c, n| {
        const ip = try std.fmt.allocPrint(fx.arena(), "198.51.100.{d}", .{n + 1});
        _ = try sendWith(&fx, form, c.my_time, .{}, ip, c.at);
        const want = try std.fmt.allocPrint(fx.arena(), "level=warn scope=audit event=register_refused reason={s} ip={s}\n", .{ c.reason, ip });
        try testing.expectEqualStrings(want, try fx.takeAudit());
    }
}
```

In the test `a post the captcha stops is recorded`, append:

```zig
    fc.reply = .{ .failed = "timeout" };
    _ = try send(&fx, form, .{ .token = "good" }, "203.0.113.5", waited);
    try testing.expectEqualStrings("level=warn scope=audit event=register_refused reason=captcha_unavailable ip=203.0.113.5\n", try fx.takeAudit());
```

`src/web/password_ui.zig`: in `reset requests are recorded for accounts, and refusals for anybody`, the **last** expectation (ip `203.0.113.6`) becomes:

```zig
    try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=address_rate_limited ip=203.0.113.6\n", try fx.takeAudit());
```

In `a request the captcha stops is recorded`, append:

```zig
    fc.reply = .{ .failed = "timeout" };
    _ = try askWith(&fx, "me%40example.com", "good", "203.0.113.5", t0);
    try testing.expectEqualStrings("level=warn scope=audit event=password_reset_refused reason=captcha_unavailable ip=203.0.113.5\n", try fx.takeAudit());
```

`src/web/ui.zig`: in `five failures lock the key: 429 with Retry-After, even for the right password`, the expected line becomes:

```zig
    try testing.expectEqualStrings("level=warn scope=audit event=login_failed reason=address_rate_limited ip=203.0.113.5\n", try fx.takeAudit());
```

(The test `a refused account and a full limit say why` sets `sources.max = 0` and keeps `rate_limited`.)

- [ ] **Step 2: Run the tests to verify they fail**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: FAIL, the changed expectations print `reason=form`, `reason=captcha` or `reason=rate_limited` instead.

- [ ] **Step 3: Implement**

`src/audit.zig`:

```zig
pub const Reason = enum {
    bad_credentials,
    banned,
    not_approved,
    not_confirmed,
    /// The limit of the source.
    rate_limited,
    /// A limit that goes by the address: of an address and its source at the login, of an address at the reset.
    address_rate_limited,
    busy,
    missing_api_key,
    invalid_api_key,
    quota,
    honeypot,
    /// The time of a form is not signed by this process (a restart changes the key).
    form,
    form_too_early,
    form_expired,
    captcha,
    captcha_unavailable,
};
```

`src/web/register_ui.zig`, replace the `if (verdict != .ok)` block:

```zig
    const verdict = csrf.checkTime(&self.state.login_key, my_time, @divFloor(now_ms, 1000));
    if (verdict != .ok) {
        refusedPost(self, req, switch (verdict) {
            .ok => unreachable,
            .too_early => .form_too_early,
            .stale => .form_expired,
            .forged => .form,
        });
        return again(self, arena, &v.token, now_ms, .unprocessable_entity, name, email, null, msg_try_again);
    }
```

In the `.unavailable` branch of the captcha switch: `refusedPost(self, req, .captcha_unavailable);`

`src/web/password_ui.zig`: in the `.unavailable` branch, `refusedPost(self, req.client_ip, .captcha_unavailable);`. In `sendLink`:

```zig
    if (self.state.reset_mails.tryAcquire(self.io, now_ms, key) != null) return refusedPost(self, req.client_ip, .address_rate_limited);
```

`src/web/ui.zig`, only the second limiter (`self.state.throttle.tryAcquire`):

```zig
            if (self.state.throttle.tryAcquire(self.io, now_ms, key)) |seconds| {
                self.loginFailed(req, .address_rate_limited, null);
                return self.tooMany(arena, &token, email, seconds);
            }
```

`scripts/e2e.sh`, replace the check `log: the refused posts are logged, with the source only` with:

```sh
  check "log: a form posted at once is logged as too early, with the source only" "yes" "$(grep -q -E ' event=register_refused reason=form_too_early ip=' "$WORK/server-18089.log" && echo yes || echo no)"
  check "log: the honeypot is logged" "yes" "$(grep -q -E ' event=register_refused reason=honeypot ip=' "$WORK/server-18089.log" && echo yes || echo no)"
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add src/audit.zig src/web/register_ui.zig src/web/password_ui.zig src/web/ui.zig scripts/e2e.sh
git commit -m "feat(audit): tell apart refused forms, captchas and limits"
```

### Task 2: Decide the login refusal by type, not by its text

**Files:**
- Modify: `src/web/ui.zig` (`refusal`, `reasonOf`, `loginSubmit`)

**Interfaces:**
- Produces: `refusal(self, user) ?Refusal`. The callers that only test `!= null` (`ui.zig`, `password_ui.zig`) do not change.

This is a refactoring: the test `a refused account and a full limit say why` already pins the three reasons.

- [ ] **Step 1: Implement**

In `src/web/ui.zig`, at file level (next to the `msg_` constants):

```zig
/// Why an account may not sign in.
pub const Refusal = enum {
    not_confirmed,
    not_approved,
    banned,

    fn message(r: Refusal) []const u8 {
        return switch (r) {
            .not_confirmed => msg_not_confirmed,
            .not_approved => msg_not_activated,
            .banned => msg_banned,
        };
    }

    fn reason(r: Refusal) audit.Reason {
        return switch (r) {
            .not_confirmed => .not_confirmed,
            .not_approved => .not_approved,
            .banned => .banned,
        };
    }
};
```

Replace `refusal`:

```zig
        /// Why this account may not sign in (order as in the original: confirmation, approval, ban).
        pub fn refusal(self: Self, user: model.LoginUser) ?Refusal {
            if (self.cfg.require_email_verification and !user.confirmed) return .not_confirmed;
            if (self.cfg.require_user_approval and !user.enabled) return .not_approved;
            if (user.banned) return .banned;
            return null;
        }
```

Delete `reasonOf` and its doc comment. In `loginSubmit`:

```zig
            if (self.refusal(user)) |why| {
                self.state.throttle.release(self.io, key); // not a guess at the password
                self.loginFailed(req, why.reason(), user.id);
                return self.loginAgain(arena, &token, email, .forbidden, why.message());
            }
```

- [ ] **Step 2: Run the tests**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: PASS

- [ ] **Step 3: Commit**

```bash
git add src/web/ui.zig
git commit -m "refactor(ui): name the login refusals instead of matching their text"
```

### Task 3: Record a deletion only when it removed the row

**Files:**
- Modify: `src/db/mysql.zig` (`deleteUpload`, `deleteUploadOp`), `src/fake_db.zig` (`deleteUpload` and its test), `src/web/uploads_ui.zig` (`deleteOne`, `deleteAll`, the test `deleteExisting removes the files only of the rows the given delete removed`)
- Test: `src/web/uploads_ui.zig`, `src/db_tests.zig`

**Interfaces:**
- Produces: `deleteUpload(id: u64, user_id: u64) !bool` on `mysql.Db` and `FakeDb`.

- [ ] **Step 1: Write the failing test** (`src/web/uploads_ui.zig`, after `delete all stopped by a database failure can be run again`)

```zig
/// Takes the row called `name` away while a deletion is under way, as another request would.
const Rival = struct {
    db: *FakeDb,
    name: []const u8,
    fn run(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.db.during_delete = null;
        self.db.deleteUploadByName(self.name) catch unreachable;
    }
};

test "a row another request removed first is not recorded as deleted here" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    const names_of = [_][]const u8{ "abc.png", "def.png", "ghi.png" };
    for (names_of) |name| {
        try fx.db.seedUploadAt(7, name, name, 4, 1);
        try fx.putFile(7, name);
    }
    const me = try fx.signIn(t0);
    _ = try fx.takeAudit();

    var rival: Rival = .{ .db = &fx.db, .name = "abc.png" };
    fx.db.during_delete = .{ .ctx = &rival, .run = Rival.run };
    const one = try fx.signedPost("/u/uploads/abc.png/delete", me, "", t0);
    try testing.expectEqualStrings("/u/uploads?done=deleted", one.location.?);
    try testing.expectEqualStrings("", try fx.takeAudit());

    rival.name = "def.png";
    fx.db.during_delete = .{ .ctx = &rival, .run = Rival.run };
    _ = try fx.signedPost("/u/uploads/delete", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=delete user=7 ip=203.0.113.5 file=ghi.png\n", try fx.takeAudit());

    // The files go all the same.
    for (names_of) |name| {
        var a: [160]u8 = undefined;
        try testing.expect(!fx.hasFile(try storage_path.relativePath(&a, 7, name)));
    }
}
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: FAIL, a `delete` line for `abc.png` where `""` is expected.

- [ ] **Step 3: Implement**

`src/db/mysql.zig`:

```zig
    pub fn deleteUpload(self: *Db, id: u64, user_id: u64) !bool {
        return self.run(deleteUploadOp, .{ id, user_id });
    }
```

```zig
fn deleteUploadOp(conn: *c.MYSQL, id_in: u64, user_id_in: u64) Error!bool {
```

and end the function with:

```zig
    try st.execute(&params);
    return st.affected() > 0;
}
```

`src/fake_db.zig`:

```zig
    pub fn deleteUpload(self: *FakeDb, id: u64, user_id: u64) !bool {
        return self.removeUpload(id, user_id);
    }
```

In its test, the two calls become:

```zig
    try std.testing.expect(!try db.deleteUpload(new.id, 2)); // not the owner: nothing happens
```

```zig
    try std.testing.expect(try db.deleteUpload(new.id, 1));
```

`src/web/uploads_ui.zig`, in `deleteOne`, replace the two lines `try self.db.deleteUpload(...)` and `self.state.audit.record(...)`:

```zig
    // A row that went since the look-up was deleted, and recorded, by whoever took it.
    if (try self.db.deleteUpload(up.id, v.user.id)) self.state.audit.record(.{ .event = .delete, .user = v.user.id, .ip = v.ip, .file = up.name });
```

In `deleteAll`, `Own.delete` (it still returns `true`: the files go even when the row was already gone):

```zig
        pub fn delete(own: @This(), id: u64, name: []const u8) !bool {
            if (try own.db.deleteUpload(id, own.user_id)) own.sink.record(.{ .event = .delete, .user = own.user_id, .ip = own.ip, .file = name });
            return true;
        }
```

In the test `deleteExisting removes the files only of the rows the given delete removed`, `Rows.delete` ends with:

```zig
            return rows.db.deleteUpload(id, 8);
        }
```

(replacing `try rows.db.deleteUpload(id, 8);` and `return true;`).

`src/db_tests.zig`:

```zig
    try testing.expect(!try db.deleteUpload(new.id, 2)); // not the owner: nothing happens
    try testing.expect((try db.findUploadByName(a, 1, "new.png")) != null);
    try testing.expect(try db.deleteUpload(new.id, 1));
    try testing.expect(!try db.deleteUpload(new.id, 1)); // already gone
    try testing.expect((try db.findUploadByName(a, 1, "new.png")) == null);
```

- [ ] **Step 4: Run the unit and DB tests**

Run:
```bash
zig build test -Dmariadb-include=/usr/include/mysql
scripts/test-db.sh start && zig build test-db -Dmariadb-include=/usr/include/mysql
```
Expected: PASS. Leave the container running for Tasks 4 to 6.

- [ ] **Step 5: Commit**

```bash
git add src/db/mysql.zig src/fake_db.zig src/web/uploads_ui.zig src/db_tests.zig
git commit -m "fix(audit): record a deletion only when it removed the row"
```

### Task 4: Record a ban only when it changes the account

**Files:**
- Modify: `src/db/mysql.zig` (`setBannedOp`), `src/web/admin_ui.zig` (`writeBanned`, `setBanned`, `deleteUser`)
- Test: `src/web/admin_ui.zig`, `src/db_tests.zig`

**Interfaces:**
- Consumes: `setBanned(...) !bool` — `false` when no row changed (`FakeDb` already behaves so).

- [ ] **Step 1: Write the failing tests**

`src/web/admin_ui.zig`, in `what an admin does is recorded with the target, and what is refused too`, replace the two lines that ban and unban account 8 and their expectations with:

```zig
    // Lifting a ban that is not there changes nothing.
    _ = try fx.signedPost("/a/users/8/unban", me, "", t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
    _ = try fx.signedPost("/a/users/8/ban", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_banned user=7 ip=203.0.113.5 target=8 target_name=user\n", try fx.takeAudit());
    try testing.expectEqualStrings("/a/users?done=banned", (try fx.signedPost("/a/users/8/ban", me, "", t0)).location.?);
    try testing.expectEqualStrings("", try fx.takeAudit());
    _ = try fx.signedPost("/a/users/8/unban", me, "", t0);
    try testing.expectEqualStrings("level=info scope=audit event=user_unbanned user=7 ip=203.0.113.5 target=8 target_name=user\n", try fx.takeAudit());
    _ = try fx.signedPost("/a/users/8/unban", me, "", t0);
    try testing.expectEqualStrings("", try fx.takeAudit());
```

and, before the final `/a/users/8/delete` of that test, ban the account once more so that the deletion meets a banned one:

```zig
    _ = try fx.signedPost("/a/users/8/ban", me, "", t0);
    _ = try fx.takeAudit();
```

`src/db_tests.zig`, after `try testing.expect((try db.findAccount(a, 5)).?.banned);`:

```zig
    // The same again in a later second changes no row, though `updated_at` would differ.
    try testing.expect(!try db.setBanned(4, 5, true, "2026-12-20 01:02:04"));
```

- [ ] **Step 2: Run the tests to verify they fail**

Run:
```bash
zig build test -Dmariadb-include=/usr/include/mysql
zig build test-db -Dmariadb-include=/usr/include/mysql
```
Expected: FAIL in both (a `user_unbanned` line where `""` is expected; `setBanned` returns `true`).

- [ ] **Step 3: Implement**

`src/db/mysql.zig`, `setBannedOp`:

```zig
    const st = try Stmt.open(conn, "UPDATE users SET banned = ?, updated_at = ? " ++
        "WHERE id = ? AND id <> 1 AND id <> ? AND (admin = 0 OR ? = 1) AND banned <> ?");
```

`params` becomes `[6]c.MYSQL_BIND`, with a last line `inU64(&params[5], &banned);`.

`src/web/admin_ui.zig`, replace the doc comment, signature and end of `writeBanned`:

```zig
const Write = union(enum) {
    changed,
    /// It was so already: nothing to record.
    unchanged,
    /// Not done: the answer to send.
    answer: ui.Response,
};

/// Makes the account banned or not.
/// `action` names what the admin asked for, for the log of a refusal: a deletion bans first.
fn writeBanned(self: anytype, arena: Allocator, v: ui.Viewer, id: u64, banned_now: bool, action: []const u8, now_ms: i64) !Write {
    var buf: [19]u8 = undefined;
    const now = clock.formatUtc(&buf, @intCast(@divFloor(now_ms, 1000)));
    const changed = try self.db.setBanned(v.user.id, id, banned_now, now);
    if (!changed) {
        // No row changed. The rule comes before the state, so that a refused write is never
        // taken for one already done (2c spec, section 4).
        const now_is = (try findTarget(self, arena, id)) orelse return .{ .answer = try self.notFound(arena) };
        if (!mayManage(v.user.id, now_is)) return .{ .answer = try refused(self, arena, v, id, action, true) };
        if (now_is.banned != banned_now) return error.AdminWriteFailed;
    }
    // A ban signs the account out. Lifting it signs it out too: a login that read the row before
    // the ban may have made its session after the ban, and must not come back to life now.
    _ = self.state.sessions.destroyAllForUser(self.io, id);
    return if (changed) .changed else .unchanged;
}
```

In `setBanned`, replace the `writeBanned` line and the `audit.record` line:

```zig
    switch (try writeBanned(self, arena, v, id, banned_now, if (banned_now) "ban" else "unban", now_ms)) {
        .answer => |answer| return answer,
        .unchanged => {},
        .changed => self.state.audit.record(.{ .event = if (banned_now) .user_banned else .user_unbanned, .user = v.user.id, .ip = v.ip, .target = id, .target_name = target.name }),
    }
```

In `deleteUser`:

```zig
    // No new sign-in and no new upload while the files go.
    switch (try writeBanned(self, arena, v, id, true, "delete", now_ms)) {
        .answer => |answer| return answer,
        .changed, .unchanged => {},
    }
```

- [ ] **Step 4: Run the tests to verify they pass**

Run:
```bash
zig build test -Dmariadb-include=/usr/include/mysql
zig build test-db -Dmariadb-include=/usr/include/mysql
```
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add src/db/mysql.zig src/web/admin_ui.zig src/db_tests.zig
git commit -m "fix(audit): record a ban only when it changes the account"
```

### Task 5: Keep the record of a change that was retried

**Files:**
- Modify: `src/db/mysql.zig` (`run`, and the six methods)
- Test: `src/db_tests.zig` (and `killZupConnections`)

**Interfaces:**
- Consumes: `deleteUpload !bool` (Task 3), `setBanned` with `banned <> ?` (Task 4).
- Produces: no signature visible outside `mysql.Db` changes.

- [ ] **Step 1: Write the failing test** (`src/db_tests.zig`, after `every pooled connection stale: the single retry gets a fresh connection`)

```zig
/// Two overlapping statements open (or reopen) both pooled connections.
fn openBoth(db: *mysql.Db) !void {
    const Worker = struct {
        fn run(d: *mysql.Db) void {
            d.execRaw("DO SLEEP(1)") catch {};
        }
    };
    var group: std.Io.Group = .init;
    var n: usize = 0;
    while (n < 2) : (n += 1) try group.concurrent(testing.io, Worker.run, .{db});
    try group.await(testing.io);
}

/// Both pooled connections open, then both cut on the server side.
fn cut(db: *mysql.Db) !void {
    try openBoth(db);
    try killZupConnections();
}

test "a retried change counts as done only when the row is as the change would leave it" {
    var root = try connectAs("root", "zup-test-root");
    defer root.deinit();
    try reset(&root); // 1: owner; 2: banned, enabled; 3: pending, unconfirmed
    var db = try connectAs("zup", "zup-test-pw");
    defer db.deinit();
    const none: u64 = 99_999_999;
    const now = "2026-12-20 01:02:03";
    try db.insertUpload(.{ .user_id = 1, .hash = "h", .name = "one.txt", .size = 1, .original_name = "one.txt", .original_hash = "one.txt", .now = now });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const one = (try db.findUploadByName(arena_state.allocator(), 1, "one.txt")).?;

    // While the connection holds, no row changed is no change, whatever the row says.
    try testing.expect(!try db.deleteUpload(none, 1));
    try testing.expect(!try db.adminDeleteUpload(1, 1, none));
    try testing.expect(!try db.setBanned(1, 2, true, now));
    try testing.expect(!try db.acceptUser(1, 1, false, now));
    try testing.expect(!try db.rejectUser(1, none, false));
    try testing.expect(!try db.deleteUser(1, none));

    // Retried, and the row is as asked: the first attempt may have done it.
    try cut(&db);
    try testing.expect(try db.deleteUpload(none, 1));
    try cut(&db);
    try testing.expect(try db.adminDeleteUpload(1, 1, none));
    try cut(&db);
    try testing.expect(try db.setBanned(1, 2, true, now));
    try cut(&db);
    try testing.expect(try db.acceptUser(1, 1, false, now));
    try cut(&db);
    try testing.expect(try db.rejectUser(1, none, false));
    try cut(&db);
    try testing.expect(try db.deleteUser(1, none));

    // Retried, and the row is not as asked (a guard refused): still no change.
    try cut(&db);
    try testing.expect(!try db.deleteUpload(one.id, 2));
    try cut(&db);
    try testing.expect(!try db.adminDeleteUpload(1, 2, one.id)); // not that account's
    try cut(&db);
    try testing.expect(!try db.setBanned(1, 1, true, now)); // never #1
    try cut(&db);
    try testing.expect(!try db.acceptUser(1, 3, true, now)); // not confirmed
    try cut(&db);
    try testing.expect(!try db.rejectUser(1, 1, false));
    try cut(&db);
    try testing.expect(!try db.deleteUser(1, 1));
    try testing.expect((try db.findAccount(arena_state.allocator(), 1)) != null);
}
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `zig build test-db -Dmariadb-include=/usr/include/mysql`
Expected: FAIL at the first `expect(try ...)` after a `cut`.

- [ ] **Step 3: Implement**

`src/db/mysql.zig`, replace `run`:

```zig
    /// Runs `op(conn, args...)`; on a lost connection reconnects once and retries.
    fn run(self: *Db, comptime op: anytype, args: anytype) !Payload(op) {
        return (try self.runCounted(op, args)).value;
    }

    /// For a statement that says whether it changed a row. A retry that changes none cannot tell "no
    /// row may" from "the first attempt did, then the connection was lost": `check` (one number for the
    /// parameter `id`, 1 when the row is as the statement would leave it) tells them apart, so that the
    /// change is recorded and followed up (spec 2026-12-27-zup-audit-precision, section 4).
    fn runChange(self: *Db, comptime op: anytype, args: anytype, check: []const u8, id: u64) !bool {
        const r = try self.runCounted(op, args);
        if (r.value or !r.retried) return r.value;
        return try self.run(countByUser, .{ check, id }) == 1;
    }

    fn runCounted(self: *Db, comptime op: anytype, args: anytype) !struct { value: Payload(op), retried: bool } {
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const lease = try self.acquire(attempt > 0);
            const result = @call(.auto, op, .{lease.conn} ++ args);
            if (result) |v| {
                self.release(lease, true);
                return .{ .value = v, .retried = attempt > 0 };
            } else |err| {
                self.release(lease, err != error.ConnectionLost);
                if (err == error.ConnectionLost and attempt == 0) continue;
                return err;
            }
        }
    }
```

At file level, next to the other statements:

```zig
// What `runChange` asks after a retry that changed no row: 1 when the row is as wanted.
const upload_gone = "SELECT CAST(COUNT(*) = 0 AS UNSIGNED) FROM uploads WHERE id = ?";
const user_gone = "SELECT CAST(COUNT(*) = 0 AS UNSIGNED) FROM users WHERE id = ?";
const user_banned = "SELECT COUNT(*) FROM users WHERE id = ? AND banned = 1";
const user_not_banned = "SELECT COUNT(*) FROM users WHERE id = ? AND banned = 0";
const user_accepted = "SELECT COUNT(*) FROM users WHERE id = ? AND enabled = 1 AND banned = 0";
```

The six methods (no other method changes):

```zig
    pub fn deleteUpload(self: *Db, id: u64, user_id: u64) !bool {
        return self.runChange(deleteUploadOp, .{ id, user_id }, upload_gone, id);
    }
```

```zig
    pub fn setBanned(self: *Db, actor_id: u64, target_id: u64, banned: bool, now: []const u8) !bool {
        return self.runChange(setBannedOp, .{ actor_id, target_id, banned, now }, if (banned) user_banned else user_not_banned, target_id);
    }
    pub fn deleteUser(self: *Db, actor_id: u64, target_id: u64) !bool {
        return self.runChange(deleteUserOp, .{ actor_id, target_id }, user_gone, target_id);
    }
    pub fn adminDeleteUpload(self: *Db, actor_id: u64, target_id: u64, upload_id: u64) !bool {
        return self.runChange(adminDeleteUploadOp, .{ actor_id, target_id, upload_id }, upload_gone, upload_id);
    }
```

```zig
    pub fn acceptUser(self: *Db, actor_id: u64, target_id: u64, require_confirmed: bool, now: []const u8) !bool {
        return self.runChange(acceptUserOp, .{ actor_id, target_id, require_confirmed, now }, user_accepted, target_id);
    }
    pub fn rejectUser(self: *Db, actor_id: u64, target_id: u64, require_confirmed: bool) !bool {
        return self.runChange(rejectUserOp, .{ actor_id, target_id, require_confirmed }, user_gone, target_id);
    }
```

In `src/db_tests.zig`, `killZupConnections` is now called many times in a row, and a connection killed just before may still be listed: its query becomes `SELECT id FROM information_schema.processlist WHERE user = 'zup' AND command <> 'Killed'`.

- [ ] **Step 4: Run the tests to verify they pass**

Run:
```bash
zig build test -Dmariadb-include=/usr/include/mysql
zig build test-db -Dmariadb-include=/usr/include/mysql
```
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add src/db/mysql.zig src/db_tests.zig
git commit -m "fix(db): keep the record of a change that was retried"
```

### Task 6: Document, then verify everything

**Files:**
- Modify: `docs/ops.md`

- [ ] **Step 1: Update `docs/ops.md`**

In the `audit` table, replace these rows:

```markdown
| `login_failed` | warn | `reason`(`bad_credentials`、`banned`、`not_approved`、`not_confirmed`、`rate_limited`、`address_rate_limited`、`busy`)、分かれば `user` |
```

```markdown
| `register_refused` | warn | `reason`(`rate_limited`、`honeypot`、`form`、`form_too_early`、`form_expired`、`captcha`、`captcha_unavailable`) |
| `password_reset_refused` | warn | `reason`(`rate_limited`、`address_rate_limited`、`captcha`、`captcha_unavailable`) |
```

Between the table and `アップロードの記録の注意:`, add:

```markdown
理由の読み方:

- `rate_limited` は接続元の上限。`address_rate_limited` は、ログインではアドレスと接続元の組の上限(1 つの接続元が同じアドレスを繰り返し試した)、パスワードの再設定ではアドレスの 1 時間 3 通の上限(画面の応答は変わらない)。複数の接続元から 1 つのアカウントを狙う試みは、ログインの理由だけでは分からない。
- `form_too_early` は表示から 5 秒未満(未来の時刻を含む)、`form_expired` は 24 時間超。`form` は時刻の署名がないか不正で、zup の再起動より前に開いた画面の送信もここに入る。
- `captcha` はトークンがないか拒否された、`captcha_unavailable` は提供元に問い合わせられないか、応答が使えない。

記録と実際の操作:

- `user_banned` / `user_unbanned` は状態が変わったとき、`delete` は行を消したときだけ記録する。
- DB の接続が切れて文を再試行した場合、BAN、解除、承認、却下、ユーザーとファイルの削除は、0 件でも、行が目的の状態になっていれば行ったものとして記録する。接続断と同じ操作の競合が重なると、記録と通知メールが 2 回になることがある。
- 登録、メールの確認、パスワードの再設定は、DB の反映の直後に接続が切れると、記録が残らないことがある。
```

In the captcha section (the bullet that starts with `ログ(`warn`): `captcha: a token was refused`), after `` `audit` の `register_refused` / `password_reset_refused`(`reason=captcha`)に残る。 `` add:

```markdown
提供元に問い合わせられないときや応答が使えないときは、同じ event の `reason=captcha_unavailable` になる。
```

- [ ] **Step 2: Verify everything**

```bash
grep -rnE "reason=(form|captcha|rate_limited)" scripts docs/ops.md tests
zig build test -Dmariadb-include=/usr/include/mysql
zig build test-db -Dmariadb-include=/usr/include/mysql
ZUP_TEST_MYSQL_IMAGE=mariadb:latest scripts/test-db.sh start && zig build test-db -Dmariadb-include=/usr/include/mysql
scripts/test-db.sh start && scripts/test-mail.sh start && zig build --release=safe -Dmariadb-include=/usr/include/mysql && scripts/e2e.sh
```

Expected: the grep shows no line that relies on the old meaning; all tests and e2e pass. If the MariaDB image cannot run `scripts/test-db.sh` (its client is not called `mysql`), say so and report that only MySQL was verified. Stop the containers that these commands started: `scripts/test-db.sh stop`, `scripts/test-mail.sh stop`.

- [ ] **Step 3: Commit**

```bash
git add docs/ops.md
git commit -m "docs(ops): describe the more precise audit records"
```
