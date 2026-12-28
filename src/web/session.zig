//! In-memory session store (2a spec, section 5). The cookie carries a random id; the store is
//! keyed by the SHA-256 of that id, so a dump of the process memory is no use as a cookie.
//! Only a successful sign-in makes a session: a visitor without the password cannot use up
//! anything here. Bounded in all and per user. All state is lost on restart (accepted).
//! The operations below are the whole interface; a Redis or database store would offer the same.
const std = @import("std");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const b64 = std.base64.url_safe_no_pad;

/// 32 random bytes in unpadded base64url.
pub const id_len = 43;
pub const Id = [id_len]u8;
pub const Token = [id_len]u8;

pub const absolute_ttl_ms: i64 = 24 * 60 * 60 * 1000;
pub const sweep_interval_ms: i64 = 60 * 1000;
/// Sessions one user may hold (spec section 5).
pub const max_per_user: usize = 16;

pub const Session = struct {
    /// Never 0.
    user_id: u64,
    csrf: Token,
    created_ms: i64,
    last_ms: i64,
    /// `password.fingerprint` of the user's hash when the session was made.
    pw_fp: [32]u8,
};

pub const Created = struct { id: Id, session: Session };

/// Why a session was ended from outside it (access log spec, section 4.2).
pub const Revocation = enum { banned, account_deleted, password_hash_changed };

pub const Revoked = struct { user_id: u64, why: Revocation };

/// What is kept of an ended session, until its cookie comes back.
const Ended = struct { user_id: u64, why: Revocation, created_ms: i64 };

pub const Store = struct {
    gpa: std.mem.Allocator,
    /// Idle lifetime of a session (`SESSION_LIFETIME`).
    idle_ms: i64,
    /// Sessions of all users together.
    max_sessions: usize = 4096,
    mutex: Io.Mutex = .init,
    map: std.AutoHashMapUnmanaged([32]u8, Session) = .empty,
    last_sweep_ms: i64 = 0,
    /// Sessions ended for their users, by the same key as `map`. Apart from it: they are no session,
    /// and take no place of one.
    revoked: std.AutoHashMapUnmanaged([32]u8, Ended) = .empty,
    max_revoked: usize = 4096,

    pub fn init(gpa: std.mem.Allocator, idle_ms: i64) Store {
        return .{ .gpa = gpa, .idle_ms = idle_ms };
    }

    pub fn deinit(self: *Store) void {
        self.map.deinit(self.gpa);
        self.revoked.deinit(self.gpa);
    }

    /// Makes a session and returns the id for the cookie. Fails only without memory or randomness.
    pub fn create(self: *Store, io: Io, now_ms: i64, user_id: u64, pw_fp: [32]u8) !Created {
        std.debug.assert(user_id != 0);
        const id = try randomToken(io);
        const csrf = try randomToken(io);
        const s: Session = .{ .user_id = user_id, .csrf = csrf, .created_ms = now_ms, .last_ms = now_ms, .pw_fp = pw_fp };

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (now_ms - self.last_sweep_ms >= sweep_interval_ms) self.sweep(now_ms);
        self.makeRoomForUser(user_id, now_ms);
        if (self.map.count() >= self.max_sessions) {
            self.sweep(now_ms);
            if (self.map.count() >= self.max_sessions) self.evictOldest();
        }
        try self.map.put(self.gpa, keyOf(&id), s);
        return .{ .id = id, .session = s };
    }

    /// The live session for a cookie value, or null (unknown, malformed or expired; expired
    /// ones are dropped). `touch` renews the idle timer; the owner-view check passes false.
    pub fn lookup(self: *Store, io: Io, now_ms: i64, id: []const u8, touch: bool) ?Session {
        const key = keyFromCookie(id) orelse return null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const p = self.map.getPtr(key) orelse return null;
        if (self.expired(p.*, now_ms)) {
            _ = self.map.remove(key);
            return null;
        }
        if (touch) p.last_ms = now_ms;
        return p.*;
    }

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
            // Full of live ones: the oldest session goes, which may be this one.
            if (self.revoked.count() >= self.max_revoked and !self.dropEndedOlderThan(e.created_ms)) return;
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

    /// Drops the ended session made longest ago; false when all are younger than `created_ms`.
    fn dropEndedOlderThan(self: *Store, created_ms: i64) bool {
        var oldest: ?[32]u8 = null;
        var oldest_ms: i64 = std.math.maxInt(i64);
        var it = self.revoked.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.created_ms < oldest_ms) {
                oldest_ms = e.value_ptr.created_ms;
                oldest = e.key_ptr.*;
            }
        }
        const k = oldest orelse return false;
        if (created_ms < oldest_ms) return false;
        return self.revoked.remove(k);
    }

    /// At the per-user cap, that user's least recently used session goes (spec section 17): one
    /// account can hold only a small part of the shared table.
    fn makeRoomForUser(self: *Store, user_id: u64, now_ms: i64) void {
        var n: usize = 0;
        var oldest: ?[32]u8 = null;
        var oldest_ms: i64 = std.math.maxInt(i64);
        var it = self.map.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.user_id != user_id) continue;
            if (self.expired(e.value_ptr.*, now_ms)) {
                // Not yet swept: it must not push a live one out.
                self.map.removeByPtr(e.key_ptr);
                continue;
            }
            n += 1;
            if (e.value_ptr.last_ms < oldest_ms) {
                oldest_ms = e.value_ptr.last_ms;
                oldest = e.key_ptr.*;
            }
        }
        if (n >= max_per_user) _ = self.map.remove(oldest.?);
    }

    fn expired(self: *const Store, s: Session, now_ms: i64) bool {
        if (now_ms - s.created_ms >= absolute_ttl_ms) return true;
        return now_ms - s.last_ms >= self.idle_ms;
    }

    /// One pass; removing the entry just visited is safe (the std hash map only marks its slot).
    fn sweep(self: *Store, now_ms: i64) void {
        self.last_sweep_ms = now_ms;
        var it = self.map.iterator();
        while (it.next()) |e| {
            if (self.expired(e.value_ptr.*, now_ms)) self.map.removeByPtr(e.key_ptr);
        }
        self.sweepEnded(now_ms);
    }

    /// Drops the least recently used session (only reached with the cap full of live ones).
    fn evictOldest(self: *Store) void {
        var oldest: ?[32]u8 = null;
        var oldest_ms: i64 = std.math.maxInt(i64);
        var it = self.map.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.last_ms < oldest_ms) {
                oldest_ms = e.value_ptr.last_ms;
                oldest = e.key_ptr.*;
            }
        }
        if (oldest) |k| _ = self.map.remove(k);
    }
};

/// 32 random bytes in the shape of ids and tokens.
pub fn randomToken(io: Io) !Token {
    var raw: [32]u8 = undefined;
    try io.randomSecure(&raw);
    var out: Token = undefined;
    _ = b64.Encoder.encode(&out, &raw);
    return out;
}

fn keyOf(id: *const Id) [32]u8 {
    var k: [32]u8 = undefined;
    Sha256.hash(id, &k, .{});
    return k;
}

/// Has `value` the exact shape `randomToken` makes?
pub fn isWellFormed(value: []const u8) bool {
    if (value.len != id_len) return false;
    for (value) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
    }
    return true;
}

/// The store key for a cookie value; null unless it has the shape of an id.
fn keyFromCookie(id: []const u8) ?[32]u8 {
    if (!isWellFormed(id)) return null;
    return keyOf(id[0..id_len]);
}

const no_fp = std.mem.zeroes([32]u8);
const idle: i64 = 120 * 60 * 1000;

test "isWellFormed accepts exactly the shape randomToken makes" {
    const t = try randomToken(std.testing.io);
    try std.testing.expect(isWellFormed(&t));
    try std.testing.expect(!std.mem.eql(u8, &t, &(try randomToken(std.testing.io))));
    try std.testing.expect(!isWellFormed(""));
    try std.testing.expect(!isWellFormed(t[0..42]));
    try std.testing.expect(!isWellFormed(t ++ "A"));
    var bad = t;
    bad[7] = '=';
    try std.testing.expect(!isWellFormed(&bad));
}

test "create then lookup returns the session; ids and tokens are random and distinct" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const a = try st.create(io, 1000, 7, no_fp);
    const b = try st.create(io, 1000, 7, no_fp);
    try std.testing.expect(!std.mem.eql(u8, &a.id, &b.id));
    try std.testing.expect(!std.mem.eql(u8, &a.session.csrf, &a.id));
    const got = st.lookup(io, 2000, &a.id, true).?;
    try std.testing.expectEqual(@as(u64, 7), got.user_id);
    try std.testing.expectEqualSlices(u8, &a.session.csrf, &got.csrf);
}

test "the store is keyed by a digest of the id, not the id" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const a = try st.create(io, 0, 1, no_fp);
    var digest: [32]u8 = undefined;
    Sha256.hash(&a.id, &digest, .{});
    try std.testing.expect(st.map.contains(digest));
}

test "malformed or unknown cookie values find nothing" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const a = try st.create(io, 0, 1, no_fp);
    try std.testing.expect(st.lookup(io, 1, "", true) == null);
    try std.testing.expect(st.lookup(io, 1, "short", true) == null);
    try std.testing.expect(st.lookup(io, 1, a.id[0..42], true) == null);
    var padded: [44]u8 = undefined;
    @memcpy(padded[0..43], &a.id);
    padded[43] = '=';
    try std.testing.expect(st.lookup(io, 1, &padded, true) == null);
    var wrong = a.id;
    wrong[0] = if (wrong[0] == 'A') 'B' else 'A';
    try std.testing.expect(st.lookup(io, 1, &wrong, true) == null);
    var bad_char = a.id;
    bad_char[5] = '!';
    try std.testing.expect(st.lookup(io, 1, &bad_char, true) == null);
}

test "idle timeout is renewed by touching, not by peeking" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const a = try st.create(io, 0, 1, no_fp);
    // a peek (the owner-view check) does not renew
    try std.testing.expect(st.lookup(io, idle - 1, &a.id, false) != null);
    try std.testing.expect(st.lookup(io, idle, &a.id, false) == null);
    const b = try st.create(io, 0, 1, no_fp);
    try std.testing.expect(st.lookup(io, idle - 1, &b.id, true) != null); // renewed to idle - 1
    try std.testing.expect(st.lookup(io, idle + 1000, &b.id, true) != null); // renewed again, to idle + 1000
    try std.testing.expect(st.lookup(io, idle + 1000 + idle - 1, &b.id, false) != null);
    try std.testing.expect(st.lookup(io, idle + 1000 + idle, &b.id, false) == null);
}

test "the absolute lifetime ends a session that is kept busy" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const a = try st.create(io, 0, 1, no_fp);
    var t: i64 = 0;
    while (t < absolute_ttl_ms - 1) : (t += idle - 1) {
        try std.testing.expect(st.lookup(io, t, &a.id, true) != null);
    }
    try std.testing.expect(st.lookup(io, absolute_ttl_ms, &a.id, true) == null);
    try std.testing.expectEqual(@as(usize, 0), st.map.count());
}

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

test "a session older than every ended one kept does not take the place of one" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    st.max_revoked = 2;
    const oldest = try st.create(io, 10, 1, no_fp);
    const middle = try st.create(io, 20, 2, no_fp);
    const newest = try st.create(io, 30, 3, no_fp);
    _ = st.destroyAllForUser(io, 40, 2, .banned);
    _ = st.destroyAllForUser(io, 40, 3, .banned);
    _ = st.destroyAllForUser(io, 40, 1, .banned);
    try std.testing.expect(st.takeRevoked(io, 41, &oldest.id) == null);
    try std.testing.expect(st.takeRevoked(io, 41, &middle.id) != null);
    try std.testing.expect(st.takeRevoked(io, 41, &newest.id) != null);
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

test "at the cap of all users the least recently used session goes" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    st.max_sessions = 2;
    const a = try st.create(io, 0, 1, no_fp);
    const b = try st.create(io, 10, 2, no_fp);
    try std.testing.expect(st.lookup(io, 20, &a.id, true) != null); // a is now newer than b
    const c = try st.create(io, 30, 3, no_fp);
    try std.testing.expect(st.lookup(io, 31, &b.id, false) == null);
    try std.testing.expect(st.lookup(io, 31, &a.id, false) != null);
    try std.testing.expect(st.lookup(io, 31, &c.id, false) != null);
    try std.testing.expectEqual(@as(usize, 2), st.map.count());
}

test "a user holds at most 16 sessions: the 17th ends that user's least recently used one" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const other = try st.create(io, 0, 2, no_fp); // older than all of user 1's
    var mine: [16]Id = undefined;
    for (&mine, 0..) |*id, i| id.* = (try st.create(io, @intCast(10 + i), 1, no_fp)).id;
    for (mine) |id| try std.testing.expect(st.lookup(io, 100, &id, false) != null);
    try std.testing.expect(st.lookup(io, 101, &mine[0], true) != null); // the first is now the newest
    const extra = try st.create(io, 200, 1, no_fp);
    try std.testing.expect(st.lookup(io, 201, &mine[1], false) == null);
    try std.testing.expect(st.lookup(io, 201, &mine[0], false) != null);
    for (mine[2..]) |id| try std.testing.expect(st.lookup(io, 201, &id, false) != null);
    try std.testing.expect(st.lookup(io, 201, &extra.id, false) != null);
    try std.testing.expect(st.lookup(io, 201, &other.id, false) != null); // never another user's
}

test "an expired session does not count against the per-user cap" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    const old = try st.create(io, 0, 1, no_fp);
    var t: i64 = 0;
    while (t < absolute_ttl_ms - 1) : (t += idle - 1) _ = st.lookup(io, t, &old.id, true);
    var live: [15]Id = undefined;
    for (&live) |*id| id.* = (try st.create(io, absolute_ttl_ms - 10, 1, no_fp)).id;
    // busy to the end, so it is the most recently used of the 16 when its lifetime runs out
    try std.testing.expect(st.lookup(io, absolute_ttl_ms - 5, &old.id, true) != null);
    const extra = try st.create(io, absolute_ttl_ms + 1, 1, no_fp); // before the next sweep
    for (live) |id| try std.testing.expect(st.lookup(io, absolute_ttl_ms + 2, &id, false) != null);
    try std.testing.expect(st.lookup(io, absolute_ttl_ms + 2, &extra.id, false) != null);
}

test "expired sessions are swept before anything live is evicted" {
    const io = std.testing.io;
    var st = Store.init(std.testing.allocator, idle);
    defer st.deinit();
    st.max_sessions = 2;
    const old1 = try st.create(io, 0, 1, no_fp);
    const live = try st.create(io, idle - 5, 2, no_fp);
    _ = old1;
    const fresh = try st.create(io, idle + 1, 3, no_fp); // old1 is idle-expired: it is swept, live stays
    try std.testing.expect(st.lookup(io, idle + 2, &live.id, false) != null);
    try std.testing.expect(st.lookup(io, idle + 2, &fresh.id, false) != null);
    try std.testing.expectEqual(@as(usize, 2), st.map.count());
}
