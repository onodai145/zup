# zup Web Framework (PR 1: dusty) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** zup serves HTTP with dusty, and matches the UI's paths with dusty's router, with the same URLs, permissions and connection protections as before.

**Architecture:** `src/guard_io.zig` replaces the socket entries of `std.Io.Threaded`'s table, so `conn_guard.zig` watches dusty's connections without dusty knowing. `src/server.zig` registers one catch-all handler in dusty and keeps the routing it had. `src/web/ui.zig` declares its pages in one table and uses `dusty.Router` only to match paths.

**Tech Stack:** Zig 0.17.1, `std.Io.Threaded`, dusty v0.6.0 (llhttp), Python 3 (standard library only) for the connection test.

**Spec:** `docs/superpowers/specs/2026-12-26-zup-web-framework-design.md`

**Issue:** #30. PR 2 (zt) stays open, so the pull request says `Refs #30`.

**The code in this plan was run.** It was taken from a throwaway copy of the repository in which the unit tests, `conn_test.py` (Debug and ReleaseSafe), `smoke.sh`, `e2e.sh` (MariaDB 10.11), `test-db`, `test-mail`, `test-captcha` and `test-image` passed. The diffs apply with `git apply` to the tree of the preceding task. `docker-smoke.sh` was not run.

## Global Constraints

- Zig 0.17.1. On this machine every `zig build` of the whole project takes `-Dmariadb-include=/usr/include/mysql`.
- dependency: `dusty` v0.6.0, commit `102b0c76eee2ed9c0ea3fff199473a7d731eb258`, hash `dusty-0.6.0-Qdw7RhVxJgA6uMKSP4-Ll-7uj8fkY7BJQ9VcRFMAFVk0`, default build options. `zig fetch` with `?ref=` takes the tip of `main`; use the `#v0.6.0` form.
- No change to URLs, permissions, uPste compatibility, or the conditions and defaults of the connection guard. `conn_guard.zig`'s decisions are unchanged.
- The types `ui.Request`, `ui.Response` and `handle(arena, req, now_ms)` do not change. Existing test bodies do not change.
- A handler never returns an error to dusty. Log error names only. `std_options` sets the `.dusty` log scope to `.info`.
- Response headers go in with `res.headers.add` (never `res.header`, which replaces), and a value with CR, LF or NUL is refused.
- dusty's settings: `timeout.request` and `timeout.keepalive` null, `max_connections` null, `request.decompress` false, `request.max_header_count` 100, `request.buffer_size` 16 KiB (default), `request.max_body_size` 0.
- `zig fmt --check src build.zig build.zig.zon` passes before every commit.
- Commit messages: subject line only, plus `Co-Authored-By: Claude Code <noreply@anthropic.com>`.
- Documents in Japanese, code comments in English. No real domain, address or mail address in the repository.
- Stop and ask (spec section 10) if the `std.Io` replacement does not carry the guard, if a check in `conn_test.py` or `smoke.sh` cannot pass without changing dusty, or if an existing UI test body would have to be rewritten.

## Review Focus

Each line has its check in the task named.

1. A chunked upload larger than `PER_UPLOAD_LIMIT` (no `Content-Length`, and dusty's own limit does not cover a body reader): refused, nothing stored (Task 1).
2. A chunked UI form larger than `forms.max_body`: 413 (Task 1).
3. A UI form whose body ends before its `Content-Length`: 400, and not acted on (Task 4). Today's server acts on the part that arrived.
4. A UI form whose body never comes: cut by the guard's deadlines (Task 1).
5. An absolute-form target (`GET http://other/...`) naming another host: not served as the upload host (Task 1).

## File Structure

| File | Responsibility |
|---|---|
| `src/guard_io.zig` (new) | the connection guard under `std.Io`: accept, close, read, write |
| `src/server.zig` | dusty's server, routing, request to handler to response |
| `src/web/ui.zig` | the route table and its matching; the handlers are as before |
| `src/web/register_ui.zig`, `src/web/password_ui.zig` | lose their own `route` functions |
| `src/conn_guard.zig` | loses its `Reader` and `Writer` wrappers |
| `src/main.zig`, `src/dev_main.zig` | run the process on `GuardIo`'s `Io`; `std_options` |
| `scripts/conn_test.py` | checks of the HTTP layer |
| `build.zig`, `build.zig.zon`, `Dockerfile`, ignore files, `THIRD_PARTY_LICENSES` | the dependency and its notices |

---

### Task 1: Checks of the HTTP layer, against the server as it is

These pin what has to stay true. They pass before the migration.

**Files:**
- Modify: `scripts/conn_test.py`

**Interfaces:**
- Produces: in `scripts/conn_test.py`, `recv_all(s, seconds=1.5) -> bytes`, `ask(request: bytes) -> bytes`, `http()`, `bounds()`.

- [ ] **Step 1: Add the checks**

The first hunk makes an existing check accept `Connection: close` in any case: header names are case-insensitive, and dusty writes this one capitalised.

```diff
--- a/scripts/conn_test.py
+++ b/scripts/conn_test.py
@@ -190,7 +190,7 @@
     def closes(label, request, status, **kw):
         data, running = exchange(request, **kw)
         ok = (running and data.startswith(b"HTTP/1.1 %d " % status) and data.count(b"HTTP/1.1 ") == 1
-              and b"\r\nconnection: close\r\n" in data)
+              and b"\r\nconnection: close\r\n" in data.lower())
         check(label, ok, (running, data[:200]))
 
     for method in (b"GET", b"HEAD", b"PUT", b"POST"):
@@ -214,6 +214,122 @@
     empty = b"POST /nothing.txt HTTP/1.1\r\n" + host + b"Content-Length: 0\r\n\r\n"
     data, running = exchange(empty + empty, shut=False)
     check("an empty body keeps the connection", running and data.count(b"HTTP/1.1 404 ") == 2, (running, data[:300]))
+
+
+def recv_all(s, seconds=1.5):
+    """Everything the server sends until it closes, or until `seconds` pass without anything."""
+    data = b""
+    s.settimeout(seconds)
+    try:
+        while True:
+            more = s.recv(65536)
+            if not more:
+                break
+            data += more
+    except OSError:
+        pass
+    return data
+
+
+def ask(request):
+    s = conn()
+    s.sendall(request)
+    data = recv_all(s)
+    s.close()
+    return data
+
+
+def http():
+    """What the HTTP layer has to keep doing, whichever server library is under it."""
+    host = b"Host: files.localhost\r\n"
+    close = b"Connection: close\r\n\r\n"
+    with Server() as srv:
+        data = ask(b"GET /login HTTP/1.1\r\n" + host + b"Cookie: zup_session=stale\r\n" + close)
+        cookies = [l for l in data.lower().split(b"\r\n") if l.startswith(b"set-cookie:")]
+        check("a stale session at the sign-in page gets two cookies", len(cookies) == 2, data[:600])
+
+        two = ask(b"GET /nothing.txt HTTP/1.1\r\n" + host + b"\r\n" + b"GET /nothing.txt HTTP/1.1\r\n" + host + close)
+        check("two pipelined requests get two answers", two.count(b"HTTP/1.1 404 ") == 2, two[:300])
+
+        content = b"0123456789" * 3
+        status, _, reply = upload(content, name="r.bin")
+        check("upload for the range checks", status == 201, status)
+        name = reply.decode().split('"url":"')[1].split('"')[0].rsplit("/", 1)[1].encode()
+        line = b" /" + name + b" HTTP/1.1\r\n" + host
+        head = ask(b"HEAD" + line + close)
+        check("HEAD says the length and sends nothing",
+              head.startswith(b"HTTP/1.1 200 ") and b"\r\ncontent-length: 30\r\n" in head.lower() and head.endswith(b"\r\n\r\n"),
+              head)
+        part = ask(b"GET" + line + b"Range: bytes=10-14\r\n" + close)
+        check("a range is a 206 with its bytes",
+              part.startswith(b"HTTP/1.1 206 ") and b"\r\ncontent-range: bytes 10-14/30\r\n" in part.lower() and part.endswith(b"\r\n\r\n01234"),
+              part)
+        past = ask(b"GET" + line + b"Range: bytes=99-\r\n" + close)
+        check("a range past the end is a 416",
+              past.startswith(b"HTTP/1.1 416 ") and b"\r\ncontent-range: bytes */30\r\n" in past.lower(), past)
+
+        data = ask(b"GET http://other.localhost/login HTTP/1.1\r\n" + host + close)
+        check("an absolute-form target naming another host is not served as ours", data.startswith(b"HTTP/1.1 404 "), data[:200])
+
+        # `?key=` is how some clients send the API key: it must be in no log line.
+        secret = "s3cr3tK3yInTheQuery"
+        ask(f"GET /nothing.txt?key={secret} HTTP/1.1\r\n".encode() + host + close)
+        for key in (secret, "devkey"):
+            form, body = upload_bytes(b"q")
+            data = ask(form.replace(b"/api/upload ", f"/api/upload?key={key} ".encode()) + body)
+            check("an upload with the key in the query is answered (%s)" % key, data.startswith(b"HTTP/1.1 "), data[:200])
+        form, body = upload_bytes(b"z" * 4000)
+        s = conn()
+        s.sendall(form.replace(b"/api/upload ", f"/api/upload?key={secret} ".encode()) + body[:100])
+        s.close()
+        time.sleep(0.5)
+        check("a client gone in mid-upload leaves the server running", alive())
+        output = srv.output()
+        check("no log line has the key of a query", secret not in output and "?key=" not in output, output[-800:])
+
+    with Server("UPLOAD_RATE_LIMIT=1"):
+        def from_addresses(*lines):
+            form, body = upload_bytes(b"f")
+            extra = b"".join(b"\r\nX-Forwarded-For: " + l for l in lines)
+            data = ask(form.replace(b"\r\nContent-Type:", extra + b"\r\nContent-Type:") + body)
+            return int(data.split(b" ", 2)[1])
+
+        first = from_addresses(b"203.0.113.1", b"203.0.113.2")
+        codes = (first, from_addresses(b"203.0.113.2"), from_addresses(b"203.0.113.1"))
+        check("two X-Forwarded-For lines are one list, read from the right", codes == (201, 429, 201), codes)
+
+
+def bounds():
+    """Bodies with no Content-Length, or less than it says: bounded and never half used."""
+    host = b"Host: files.localhost\r\n"
+    chunked = b"Transfer-Encoding: chunked\r\n\r\n"
+
+    def chunks(data):
+        return b"%x\r\n" % len(data) + data + b"\r\n0\r\n\r\n"
+
+    with Server(*TIMES, "PER_UPLOAD_LIMIT=1", "UPLOAD_FAILURE_LIMIT=0") as srv:
+        form, body = upload_bytes(b"c" * 2_000_000)
+        head = form.split(b"Content-Length:")[0] + chunked
+        s = conn()
+        try:
+            s.sendall(head + chunks(body))
+        except OSError:
+            pass
+        data = recv_all(s)
+        s.close()
+        check("a chunked upload over the limit is refused", data[9:10] == b"4", data[:200])
+        stored = [f for _, _, files in os.walk(os.path.join(srv.work, "uploads")) for f in files]
+        check("and nothing of it is stored", not stored, stored)
+
+        login = b"POST /login HTTP/1.1\r\n" + host + b"Content-Type: application/x-www-form-urlencoded\r\n"
+        data = ask(login + chunked + chunks(b"email=" + b"a" * 100_000))
+        check("a chunked form over the limit is a 413", data.startswith(b"HTTP/1.1 413 "), data[:200])
+
+        s = conn()
+        s.sendall(login + b"Content-Length: 100\r\n\r\n")
+        took = closed_within(s, 9)
+        check("a stalled form body is cut", took is not None and took <= 5, took)
+        check("and the server still answers", alive())
 
 
 def timeouts():
@@ -337,6 +453,8 @@
 
 
 unread_bodies()
+http()
+bounds()
 timeouts()
 caps()
 limits()
```

- [ ] **Step 2: Run against today's server**

Run: `zig build dev-build -Dmariadb-include=/usr/include/mysql && scripts/conn_test.py`
Expected: the last line is `53 passed, 0 failed`.

- [ ] **Step 3: Commit**

```bash
git add scripts/conn_test.py
git commit -m "test: pin the HTTP behaviour the server library must keep" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 2: The dusty dependency, and the guard under `std.Io`

**Files:**
- Create: `src/guard_io.zig`, `THIRD_PARTY_LICENSES`
- Modify: `build.zig`, `build.zig.zon`, `.gitignore`, `.dockerignore`, `Dockerfile`, `src/all_tests.zig`

**Interfaces:**
- Consumes: `conn_guard.Guard.admit/release/requestDone/bodyStarts/readBegins/readEnds/writeBegins/writeEnds/wasCut` (unchanged), `proxy.peerIsTrusted`, `proxy.clientAddress`, `throttle.sourceKey`.
- Produces:
  - `GuardIo.init(gpa: std.mem.Allocator, options: std.Io.Threaded.InitOptions) GuardIo`
  - `GuardIo.deinit(self) void`
  - `GuardIo.watch(self, guard: *conn_guard.Guard, trusted_proxies: []const proxy.Cidr, client_ip_header: []const u8) void`
  - `GuardIo.io(self) std.Io` (the value `self` points at must not move afterwards)
  - `GuardIo.bodyStarts(self, handle: Io.net.Socket.Handle) void`, `.requestDone(self, handle) void`, `.wasCut(self, handle) bool`
  - the field `guard: ?*conn_guard.Guard`
  - the module import `dusty` in the exe, dev and test root modules

- [ ] **Step 1: Add the dependency**

```diff
--- a/build.zig
+++ b/build.zig
@@ -73,6 +73,9 @@
     const build_options = b.addOptions();
     build_options.addOption([]const u8, "version", zon.version);
 
+    // The HTTP server and the matching of the UI's paths (spec 2026-12-26-zup-web-framework, section 3).
+    const dusty = b.dependency("dusty", .{ .target = target, .optimize = optimize }).module("dusty");
+
     const worker = b.addExecutable(.{
         .name = "zup-image-worker",
         .root_module = b.createModule(.{
@@ -103,6 +106,7 @@
     linkMariadb(b, exe.root_module, mariadb, target, optimize);
     linkCurl(b, exe.root_module, curl, target, optimize);
     linkImage(b, exe.root_module, image, target, optimize);
+    exe.root_module.addImport("dusty", dusty);
     exe.root_module.addOptions("build_options", build_options);
     b.installArtifact(exe);
 
@@ -114,6 +118,7 @@
             .optimize = optimize,
         }),
     });
+    dev.root_module.addImport("dusty", dusty);
     const install_dev = b.addInstallArtifact(dev, .{});
     b.step("dev-build", "Build zig-out/bin/zup-dev (in-memory DB dev server)").dependOn(&install_dev.step);
 
@@ -180,6 +185,7 @@
     const run_worker_tests = b.addRunArtifact(worker_tests);
     b.step("test-image", "Run the image worker and sandbox tests (need libjpeg, libpng and giflib)").dependOn(&run_worker_tests.step);
 
+    tests.root_module.addImport("dusty", dusty);
     tests.root_module.addOptions("build_options", build_options);
     const run_tests = b.addRunArtifact(tests);
     // version.zig reads build.zig.zon by a path under the project.
```

```diff
--- a/build.zig.zon
+++ b/build.zig.zon
@@ -3,5 +3,11 @@
     .version = "0.1.1",
     .minimum_zig_version = "0.17.1",
     .paths = .{""},
+    .dependencies = .{
+        .dusty = .{
+            .url = "git+https://github.com/lalinsky/dusty?ref=v0.6.0#102b0c76eee2ed9c0ea3fff199473a7d731eb258",
+            .hash = "dusty-0.6.0-Qdw7RhVxJgA6uMKSP4-Ll-7uj8fkY7BJQ9VcRFMAFVk0",
+        },
+    },
     .fingerprint = 0xa46ac81bf2e3ad2f,
 }
```

```diff
--- a/.gitignore
+++ b/.gitignore
@@ -1,5 +1,6 @@
 .zig-cache/
 zig-out/
+zig-pkg/
 .env
 
 # compose env file with secrets (deploy/docker/zup.env.example is the template)
```

```diff
--- a/.dockerignore
+++ b/.dockerignore
@@ -2,6 +2,7 @@
 .github
 .zig-cache
 zig-out
+zig-pkg
 docs
 deploy
 scripts
```

```diff
--- a/Dockerfile
+++ b/Dockerfile
@@ -43,6 +43,8 @@
  && apt-get install -y --no-install-recommends libmariadb3 libcurl4 libjpeg62-turbo libpng16-16 libgif7 ca-certificates \
  && rm -rf /var/lib/apt/lists/*
 COPY --from=build /src/zig-out/bin/zup /usr/local/bin/zup
+# The notices of the code built into the binary.
+COPY THIRD_PARTY_LICENSES /usr/share/doc/zup/THIRD_PARTY_LICENSES
 # No .env is read from "/" and nothing is written here: configure with environment variables.
 WORKDIR /
 USER 65534:65534
```

Run: `zig build --fetch && ls zig-pkg/`
Expected: a directory `dusty-0.6.0-Qdw7RhVxJgA6uMKSP4-Ll-7uj8fkY7BJQ9VcRFMAFVk0`.

Then write the notices. dusty's `LICENSE` also carries those of the code it includes (http.zig, llhttp):

```bash
{ printf 'dusty v0.6.0 (https://github.com/lalinsky/dusty), linked into zup.\n\n'
  cat zig-pkg/dusty-0.6.0-Qdw7RhVxJgA6uMKSP4-Ll-7uj8fkY7BJQ9VcRFMAFVk0/LICENSE; } > THIRD_PARTY_LICENSES
grep -c '^Copyright' THIRD_PARTY_LICENSES
```

Expected: `3`.

- [ ] **Step 2: Write the failing tests**

Add `_ = @import("guard_io.zig");` to `src/all_tests.zig`:

```diff
--- a/src/all_tests.zig
+++ b/src/all_tests.zig
@@ -7,6 +7,7 @@
     _ = @import("disposition.zig");
     _ = @import("download.zig");
     _ = @import("format.zig");
+    _ = @import("guard_io.zig");
     _ = @import("image/orient.zig");
     _ = @import("image/runner.zig");
     _ = @import("image/sandbox.zig");
```

Create `src/guard_io.zig` with only this:

```zig
//! Puts the connection guard (conn_guard.zig) under a server that only takes a `std.Io`, as dusty does: the
//! socket entries of the Io table are replaced and everything else goes to `Io.Threaded`. A socket accepted here
//! is registered with the guard, its waits are reported to it, and it is released just before it is closed.
const std = @import("std");
const Io = std.Io;
const conn_guard = @import("conn_guard.zig");
const proxy = @import("proxy.zig");
const throttle = @import("web/throttle.zig");

const testing = std.testing;
const dusty = @import("dusty");

fn testGuard() conn_guard.Guard {
    return .init(testing.allocator, .{ .header_ms = 60_000, .keepalive_ms = 60_000, .io_ms = 60_000, .body_ms = 60_000, .max_total = 8, .max_per_source = 8 });
}

test "an accepted socket is registered, its reads are reported, and closing it releases it" {
    var guard = testGuard();
    defer guard.deinit();
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &.{}, "X-Forwarded-For");
    const io = guard_io.io();

    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var accepted = try listener.accept(io);
    const handle = accepted.socket.handle;
    try testing.expectEqual(@as(u32, 1), guard.count);
    const conn = guard_io.connOf(handle).?;

    guard_io.bodyStarts(handle);
    try testing.expect(conn.phase == .body);
    guard_io.requestDone(handle);
    try testing.expect(conn.phase == .idle);
    try testing.expect(!guard_io.wasCut(handle));

    var write_buffer: [4]u8 = undefined;
    var writer = client.writer(io, &write_buffer);
    try writer.interface.writeAll("x");
    try writer.interface.flush();
    var read_buffer: [4]u8 = undefined;
    var reader = accepted.reader(io, &read_buffer);
    try testing.expectEqual(@as(u8, 'x'), try reader.interface.takeByte());
    // Bytes on an idle connection are the next request's header: the read went through the guard.
    try testing.expect(conn.phase == .header);

    accepted.close(io);
    try testing.expectEqual(@as(u32, 0), guard.count);
    try testing.expect(guard_io.connOf(handle) == null);
}

test "a write that fails on a cut connection is reported as the peer being gone" {
    var guard = testGuard();
    defer guard.deinit();
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &.{}, "X-Forwarded-For");
    const io = guard_io.io();

    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var accepted = try listener.accept(io);
    defer accepted.close(io);
    const conn = guard_io.connOf(accepted.socket.handle).?;
    // What the watchdog does to a connection past its deadline.
    conn.cut = true;
    try accepted.shutdown(io, .both);

    var write_buffer: [16]u8 = undefined;
    var writer = accepted.writer(io, &write_buffer);
    try writer.interface.writeAll("answer");
    try testing.expectError(error.WriteFailed, writer.interface.flush());
    try testing.expectEqual(error.ConnectionResetByPeer, writer.err.?);
}

test "the source key of a peer, and none for a trusted proxy" {
    var guard = testGuard();
    defer guard.deinit();
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &proxy.loopback_default, "X-Forwarded-For");
    try testing.expect(guard_io.sourceOf(try Io.net.IpAddress.parse("127.0.0.1", 1)) == null);
    const key = guard_io.sourceOf(try Io.net.IpAddress.parse("203.0.113.5", 1)).?;
    try testing.expectEqualSlices(u8, &throttle.sourceKey("203.0.113.5"), &key);
}

const Ping = struct {
    fn handle(_: *Ping, _: *dusty.Request, res: *dusty.Response) !void {
        res.body = "pong\n";
    }
};

test "dusty serves a request over the guard, which sees the connection come and go" {
    var guard = testGuard();
    defer guard.deinit();
    var guard_io: GuardIo = .init(testing.allocator, .{});
    defer guard_io.deinit();
    guard_io.watch(&guard, &.{}, "X-Forwarded-For");
    const io = guard_io.io();

    var ping: Ping = .{};
    var server = dusty.Server(Ping).init(testing.allocator, io, .{
        .listeners = &.{.{ .address = .{ .ip = try Io.net.IpAddress.parse("127.0.0.1", 0) } }},
        .timeout = .{ .request = null, .keepalive = null },
        .max_connections = null,
    }, &ping);
    defer server.deinit();
    server.router.any("/ping", Ping.handle);
    var running = try io.concurrent(dusty.Server(Ping).run, .{&server});
    defer running.cancel(io) catch {};
    try server.ready.wait(io);

    var client = try server.address.ip.connect(io, .{ .mode = .stream });
    var write_buffer: [256]u8 = undefined;
    var writer = client.writer(io, &write_buffer);
    try writer.interface.writeAll("GET /ping HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n");
    try writer.interface.flush();
    var read_buffer: [1024]u8 = undefined;
    var reader = client.reader(io, &read_buffer);
    const status = try reader.interface.takeDelimiterExclusive('\r');
    try testing.expectEqualStrings("HTTP/1.1 200 OK", status);
    _ = try reader.interface.discardRemaining();
    client.close(io);

    var waited: u32 = 0;
    while (guard.count != 0 and waited < 500) : (waited += 1) try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(@as(u32, 0), guard.count);
}
```

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: FAIL to compile, `use of undeclared identifier 'GuardIo'`.

- [ ] **Step 3: Write the adapter**

Insert this between the imports and `const testing = std.testing;`:

```zig
pub const GuardIo = struct {
    threaded: Io.Threaded,
    gpa: std.mem.Allocator,
    /// Null until `watch`: a socket accepted before that is not watched.
    guard: ?*conn_guard.Guard = null,
    trusted_proxies: []const proxy.Cidr = &.{},
    client_ip_header: []const u8 = "",
    base_vtable: *const Io.VTable = undefined,
    vtable: Io.VTable = undefined,
    mutex: Io.Mutex = .init,
    conns: std.AutoHashMapUnmanaged(Io.net.Socket.Handle, *conn_guard.Conn) = .empty,

    pub fn init(gpa: std.mem.Allocator, options: Io.Threaded.InitOptions) GuardIo {
        return .{ .threaded = .init(gpa, options), .gpa = gpa };
    }

    pub fn deinit(self: *GuardIo) void {
        self.conns.deinit(self.gpa);
        self.threaded.deinit();
    }

    /// Call before the server starts. The last two name a peer as the upload and sign-in limits do.
    pub fn watch(self: *GuardIo, guard: *conn_guard.Guard, trusted_proxies: []const proxy.Cidr, client_ip_header: []const u8) void {
        self.guard = guard;
        self.trusted_proxies = trusted_proxies;
        self.client_ip_header = client_ip_header;
    }

    /// The `Io` of the whole process. The value `self` points at must not move after this call.
    pub fn io(self: *GuardIo) Io {
        const under = self.threaded.io();
        self.base_vtable = under.vtable;
        self.vtable = under.vtable.*;
        self.vtable.netAccept = netAccept;
        self.vtable.netClose = netClose;
        self.vtable.netWriteFile = netWriteFile;
        self.vtable.operate = operate;
        return .{ .userdata = under.userdata, .vtable = &self.vtable };
    }

    /// The socket is about to receive a request body: it gets the body's deadlines.
    pub fn bodyStarts(self: *GuardIo, handle: Io.net.Socket.Handle) void {
        const conn = self.connOf(handle) orelse return;
        self.guard.?.bodyStarts(self.base(), conn, self.now());
    }

    /// The handler is done with this request: once its answer is out, the next request is what is awaited.
    pub fn requestDone(self: *GuardIo, handle: Io.net.Socket.Handle) void {
        const conn = self.connOf(handle) orelse return;
        self.guard.?.requestDone(self.base(), conn);
    }

    /// Whether the guard itself shut the connection down: its task's errors are then expected.
    pub fn wasCut(self: *GuardIo, handle: Io.net.Socket.Handle) bool {
        const conn = self.connOf(handle) orelse return false;
        return self.guard.?.wasCut(self.base(), conn);
    }

    /// The per-source key of a peer, null for a trusted proxy.
    fn sourceOf(self: *GuardIo, peer: Io.net.IpAddress) ?throttle.Key {
        if (proxy.peerIsTrusted(self.trusted_proxies, peer)) return null;
        var buf: [256]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const text = proxy.clientAddress(fba.allocator(), self.trusted_proxies, peer, self.client_ip_header, null) catch proxy.unknown;
        return throttle.sourceKey(text);
    }

    /// The connection of a socket accepted here. The pointer stays good until that socket is closed, which only
    /// the task that reads and writes it does.
    fn connOf(self: *GuardIo, handle: Io.net.Socket.Handle) ?*conn_guard.Conn {
        self.mutex.lockUncancelable(self.base());
        defer self.mutex.unlock(self.base());
        return self.conns.get(handle);
    }

    fn base(self: *GuardIo) Io {
        return self.threaded.io();
    }

    fn now(self: *GuardIo) i64 {
        return Io.Timestamp.now(self.base(), .awake).toMilliseconds();
    }

    /// The table's functions get `Io.Threaded`'s own userdata, a field of this struct.
    fn from(userdata: ?*anyopaque) *GuardIo {
        const threaded: *Io.Threaded = @ptrCast(@alignCast(userdata));
        return @alignCast(@fieldParentPtr("threaded", threaded));
    }

    fn netAccept(userdata: ?*anyopaque, server: Io.net.Socket.Handle, options: Io.net.Server.AcceptOptions) Io.net.Server.AcceptError!Io.net.Socket {
        const self = from(userdata);
        while (true) {
            const socket = try self.base_vtable.netAccept(userdata, server, options);
            const guard = self.guard orelse return socket;
            const conn = guard.admit(self.base(), self.now(), .{ .socket = socket }, self.sourceOf(socket.address)) orelse {
                self.base_vtable.netClose(userdata, &.{socket});
                continue;
            };
            self.mutex.lockUncancelable(self.base());
            defer self.mutex.unlock(self.base());
            self.conns.put(self.gpa, socket.handle, conn) catch {
                guard.release(self.base(), conn);
                self.base_vtable.netClose(userdata, &.{socket});
                return error.SystemResources;
            };
            return socket;
        }
    }

    fn netClose(userdata: ?*anyopaque, sockets: []const Io.net.Socket) void {
        const self = from(userdata);
        for (sockets) |socket| {
            const removed = removed: {
                self.mutex.lockUncancelable(self.base());
                defer self.mutex.unlock(self.base());
                break :removed self.conns.fetchRemove(socket.handle);
            };
            // Released before the close: the watchdog must never shut down a reused descriptor.
            if (removed) |kv| self.guard.?.release(self.base(), kv.value);
        }
        self.base_vtable.netClose(userdata, sockets);
    }

    fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const self = from(userdata);
        switch (operation) {
            .net_read => |read| if (self.connOf(read.socket_handle)) |conn| {
                const guard = self.guard.?;
                guard.readBegins(self.base(), conn, self.now());
                var got = false;
                defer guard.readEnds(self.base(), conn, self.now(), got);
                const result = try self.base_vtable.operate(userdata, operation);
                got = if (result.net_read) |r| r.data_len > 0 else |_| false;
                return result;
            },
            .net_write => |write| if (self.connOf(write.socket_handle)) |conn| {
                const guard = self.guard.?;
                guard.writeBegins(self.base(), conn, self.now());
                defer guard.writeEnds(self.base(), conn);
                return self.base_vtable.operate(userdata, operation);
            },
            else => {},
        }
        return self.base_vtable.operate(userdata, operation);
    }

    fn netWriteFile(userdata: ?*anyopaque, handle: Io.net.Socket.Handle, header: []const u8, file_reader: *Io.File.Reader, limit: Io.Limit) Io.net.Stream.Writer.WriteFileError!usize {
        const self = from(userdata);
        const conn = self.connOf(handle) orelse return self.base_vtable.netWriteFile(userdata, handle, header, file_reader, limit);
        const guard = self.guard.?;
        guard.writeBegins(self.base(), conn, self.now());
        defer guard.writeEnds(self.base(), conn);
        return self.base_vtable.netWriteFile(userdata, handle, header, file_reader, limit);
    }
};
```

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: FAIL in one test, `a write that fails on a cut connection is reported as the peer being gone`: `expected error.ConnectionResetByPeer, found error.SocketUnconnected`. dusty logs any such write as an error, and the guard cutting a slow client must not produce one.

- [ ] **Step 4: Report writes on a cut connection as the peer being gone**

In `operate`, replace the `.net_write` arm with:

```zig
            .net_write => |write| if (self.connOf(write.socket_handle)) |conn| {
                const guard = self.guard.?;
                guard.writeBegins(self.base(), conn, self.now());
                defer guard.writeEnds(self.base(), conn);
                const result = try self.base_vtable.operate(userdata, operation);
                if (result.net_write) |_| {} else |_| {
                    // dusty logs a failed write as an error unless the peer is gone, and a
                    // connection the guard itself cut is as good as gone.
                    if (guard.wasCut(self.base(), conn)) return .{ .net_write = error.ConnectionResetByPeer };
                }
                return result;
            },
```

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: exit 0. The warnings the tests print to stderr are normal.

- [ ] **Step 5: Commit**

```bash
zig fmt --check src build.zig build.zig.zon
git add build.zig build.zig.zon .gitignore .dockerignore Dockerfile THIRD_PARTY_LICENSES src/all_tests.zig src/guard_io.zig
git commit -m "feat: add dusty and put the connection guard under std.Io" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 3: The UI's route table

The server is still `std.http.Server` here: only `ui.handle` changes inside.

**Files:**
- Modify: `src/web/ui.zig` (the `Route` union and `route`, `State`, `handle`, `methodRefusal`, `signedRoute`, `accountPage`), `src/web/register_ui.zig`, `src/web/password_ui.zig` (remove `route`)

**Interfaces:**
- Consumes: the import `dusty` (Task 2); `dusty.Router(void)`, `dusty.Request.splitTarget`, `Router.findHandler`.
- Produces (private to `ui.zig`): `const table: [29]Row`, `Routes.init(gpa) Routes`, `Routes.deinit()`, `Routes.match(arena, rel) Allocator.Error!?Routes.Found` with `.row`, `.value`, `.id`; `State.routes: Routes`. Nothing outside `ui.zig` changes its signature.

- [ ] **Step 1: Write the tests**

Append to `src/web/ui.zig`:

```zig
test "every row of the table is what dusty's router finds for its path" {
    var routes = Routes.init(testing.allocator);
    defer routes.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (table) |row| {
        var sample: []const u8 = row.path;
        inline for (.{ ":id", ":name", ":code", ":token", "*path" }) |part| {
            sample = try std.mem.replaceOwned(u8, arena, sample, part, "7");
        }
        const found = (try routes.match(arena, sample)).?;
        try testing.expectEqual(row.page, found.row.page);
        if (std.mem.indexOf(u8, row.path, ":id") != null) try testing.expectEqual(@as(u64, 7), found.id);
    }
    for ([_][]const u8{ "/password/reset/", "/register/verify/" }) |path| {
        const found = (try routes.match(arena, path)).?;
        try testing.expect(found.row.empty_value);
        try testing.expectEqualStrings("", found.value);
    }
    try testing.expectEqualStrings("a.png", (try routes.match(arena, "/u/uploads/a.png/delete")).?.value);
    try testing.expect(try routes.match(arena, "/u/uploads/x/thumbnail") == null);
    try testing.expect(try routes.match(arena, "/a/users/requests/ban") == null);
}

test "paths are taken as written: a doubled or trailing slash, or a percent sign, is not found" {
    var fx: Fx = undefined;
    try fx.setup("");
    defer fx.deinit();
    for ([_][]const u8{ "//login", "/login/", "/%6Cogin", "/u/uploads/", "/u//uploads", "/u/uploads/a%2Fb/delete", "/assets//pico.min.css" }) |path| {
        try testing.expectEqual(http.Status.not_found, (try fx.get(path, null, t0)).status);
    }
}
```

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: FAIL to compile, `use of undeclared identifier 'Routes'`.

- [ ] **Step 2: Replace the routing**

```diff
--- a/src/web/ui.zig
+++ b/src/web/ui.zig
@@ -24,6 +24,7 @@
 const throttle = @import("throttle.zig");
 const tz = @import("tz.zig");
 const thumbnails = @import("../image/thumbnails.zig");
+const dusty = @import("dusty");
 const uploads_ui = @import("uploads_ui.zig");
 
 const log = std.log.scoped(.ui);
@@ -169,8 +170,26 @@
 /// A signed-in request on its way to a page under `/u`.
 pub const Viewer = struct { user: model.LoginUser, csrf: []const u8 };
 
-/// The pages under `/u` (2b spec, section 3) and `/a` (2c spec, section 3).
-const Route = union(enum) {
+/// Who may see a page. `.admin` answers 404 to everyone else.
+const Access = enum { public, login, admin };
+
+/// The methods a page takes; `.get` includes HEAD. `.own`: the handler decides.
+const Methods = enum { get, post, both, own };
+
+/// What has to be switched on for the page to exist (2d spec, section 3).
+const Needs = enum { nothing, mail, requests };
+
+/// What answers a path: `Ui.answer` has one arm per value.
+const Page = enum {
+    home,
+    login,
+    logout,
+    asset,
+    register,
+    register_verify,
+    password_email,
+    password_reset,
+    password_link,
     home_alias,
     resources,
     script,
@@ -179,45 +198,63 @@
     reset_key,
     uploads,
     delete_all,
-    /// The name as it came in the path; the handler checks it.
-    delete_one: []const u8,
-    /// `/u/uploads/{id}/thumbnail`
-    thumbnail: u64,
+    delete_one,
+    thumbnail,
     admin_home,
     admin_users,
     admin_requests,
-    admin_accept: u64,
-    admin_reject: u64,
-    admin_ban: u64,
-    admin_unban: u64,
-    admin_uploads: u64,
-    admin_user_delete: u64,
-    admin_upload_delete: struct { id: u64, name: []const u8 },
-
-    const Methods = enum { get, post, both };
-
-    fn methods(self: Route) Methods {
-        return switch (self) {
-            .home_alias, .uploads, .thumbnail, .resources, .script, .faq, .admin_home, .admin_users, .admin_uploads, .admin_requests => .get,
-            .delete_all, .delete_one, .preferences, .admin_user_delete, .admin_upload_delete, .admin_reject => .both,
-            .reset_key, .admin_ban, .admin_unban, .admin_accept => .post,
-        };
-    }
-
-    fn adminOnly(self: Route) bool {
-        return switch (self) {
-            .admin_home, .admin_users, .admin_ban, .admin_unban, .admin_uploads, .admin_user_delete, .admin_upload_delete, .admin_requests, .admin_accept, .admin_reject => true,
-            .home_alias, .resources, .script, .faq, .preferences, .reset_key, .uploads, .thumbnail, .delete_all, .delete_one => false,
-        };
-    }
-
-    /// These exist only while mail is on and approval is required (2d spec, section 3).
-    fn needsRequests(self: Route) bool {
-        return switch (self) {
-            .admin_requests, .admin_accept, .admin_reject => true,
-            else => false,
-        };
-    }
+    admin_accept,
+    admin_reject,
+    admin_ban,
+    admin_unban,
+    admin_uploads,
+    admin_user_delete,
+    admin_upload_delete,
+};
+
+const Row = struct {
+    /// Below `UI_BASE_PATH`, as dusty's router writes it. `:id` takes digits only.
+    path: []const u8,
+    page: Page,
+    access: Access = .login,
+    methods: Methods = .get,
+    needs: Needs = .nothing,
+    /// The path also matches with its last part left empty: a link cut off after the last `/` is
+    /// answered as a bad link is.
+    empty_value: bool = false,
+};
+
+/// Every path of the UI (2a to 3b specs).
+const table = [_]Row{
+    .{ .path = "/", .page = .home },
+    .{ .path = "/login", .page = .login, .access = .public, .methods = .both },
+    .{ .path = "/logout", .page = .logout, .access = .public, .methods = .post },
+    .{ .path = "/assets/*path", .page = .asset, .access = .public },
+    .{ .path = "/register", .page = .register, .access = .public, .methods = .own, .needs = .mail },
+    .{ .path = "/register/verify/:code", .page = .register_verify, .access = .public, .methods = .own, .needs = .mail, .empty_value = true },
+    .{ .path = "/password/email", .page = .password_email, .access = .public, .methods = .own, .needs = .mail },
+    .{ .path = "/password/reset", .page = .password_reset, .access = .public, .methods = .own, .needs = .mail },
+    .{ .path = "/password/reset/:token", .page = .password_link, .access = .public, .methods = .own, .needs = .mail, .empty_value = true },
+    .{ .path = "/u", .page = .home_alias },
+    .{ .path = "/u/resources", .page = .resources },
+    .{ .path = "/u/resources/scripts/bash", .page = .script },
+    .{ .path = "/u/faq", .page = .faq },
+    .{ .path = "/u/preferences", .page = .preferences, .methods = .both },
+    .{ .path = "/u/resetkey", .page = .reset_key, .methods = .post },
+    .{ .path = "/u/uploads", .page = .uploads },
+    .{ .path = "/u/uploads/delete", .page = .delete_all, .methods = .both },
+    .{ .path = "/u/uploads/:id/thumbnail", .page = .thumbnail },
+    .{ .path = "/u/uploads/:name/delete", .page = .delete_one, .methods = .both },
+    .{ .path = "/a", .page = .admin_home, .access = .admin },
+    .{ .path = "/a/users", .page = .admin_users, .access = .admin },
+    .{ .path = "/a/users/requests", .page = .admin_requests, .access = .admin, .needs = .requests },
+    .{ .path = "/a/users/:id/accept", .page = .admin_accept, .access = .admin, .methods = .post, .needs = .requests },
+    .{ .path = "/a/users/:id/reject", .page = .admin_reject, .access = .admin, .methods = .both, .needs = .requests },
+    .{ .path = "/a/users/:id/ban", .page = .admin_ban, .access = .admin, .methods = .post },
+    .{ .path = "/a/users/:id/unban", .page = .admin_unban, .access = .admin, .methods = .post },
+    .{ .path = "/a/users/:id/uploads", .page = .admin_uploads, .access = .admin },
+    .{ .path = "/a/users/:id/delete", .page = .admin_user_delete, .access = .admin, .methods = .both },
+    .{ .path = "/a/users/:id/uploads/:name/delete", .page = .admin_upload_delete, .access = .admin, .methods = .both },
 };
 
 /// `{id}`: digits only.
@@ -227,58 +264,74 @@
     return std.fmt.parseInt(u64, s, 10) catch null;
 }
 
-/// What follows `/a/users/`.
-fn adminUserRoute(rest: []const u8) ?Route {
-    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
-    const id = accountId(rest[0..slash]) orelse return null;
-    const action = rest[slash + 1 ..];
-    if (std.mem.eql(u8, action, "ban")) return .{ .admin_ban = id };
-    if (std.mem.eql(u8, action, "unban")) return .{ .admin_unban = id };
-    if (std.mem.eql(u8, action, "delete")) return .{ .admin_user_delete = id };
-    if (std.mem.eql(u8, action, "uploads")) return .{ .admin_uploads = id };
-    if (std.mem.eql(u8, action, "accept")) return .{ .admin_accept = id };
-    if (std.mem.eql(u8, action, "reject")) return .{ .admin_reject = id };
-    const uploads = "uploads/";
-    if (std.mem.startsWith(u8, action, uploads)) {
-        // `uploads/delete` is not a name: the tail is matched on its own.
-        const tail = action[uploads.len..];
-        if (std.mem.endsWith(u8, tail, "/delete")) {
-            const name = tail[0 .. tail.len - "/delete".len];
-            if (name.len > 0 and std.mem.indexOfScalar(u8, name, '/') == null) {
-                return .{ .admin_upload_delete = .{ .id = id, .name = name } };
-            }
-        }
-    }
-    return null;
-}
-
-fn route(rel: []const u8) ?Route {
-    if (std.mem.eql(u8, rel, "/u")) return .home_alias;
-    if (std.mem.eql(u8, rel, "/u/resources")) return .resources;
-    if (std.mem.eql(u8, rel, "/u/resources/scripts/bash")) return .script;
-    if (std.mem.eql(u8, rel, "/u/faq")) return .faq;
-    if (std.mem.eql(u8, rel, "/u/preferences")) return .preferences;
-    if (std.mem.eql(u8, rel, "/u/resetkey")) return .reset_key;
-    const uploads = "/u/uploads";
-    if (std.mem.eql(u8, rel, uploads)) return .uploads;
-    if (std.mem.startsWith(u8, rel, uploads ++ "/")) {
-        const rest = rel[uploads.len + 1 ..];
-        if (std.mem.eql(u8, rest, "delete")) return .delete_all;
-        if (std.mem.endsWith(u8, rest, "/thumbnail")) {
-            if (accountId(rest[0 .. rest.len - "/thumbnail".len])) |id| return .{ .thumbnail = id };
-        }
-        if (std.mem.endsWith(u8, rest, "/delete")) {
-            const name = rest[0 .. rest.len - "/delete".len];
-            if (name.len > 0 and std.mem.indexOfScalar(u8, name, '/') == null) return .{ .delete_one = name };
-        }
-    }
-    if (std.mem.eql(u8, rel, "/a")) return .admin_home;
-    const users = "/a/users";
-    if (std.mem.eql(u8, rel, users)) return .admin_users;
-    if (std.mem.eql(u8, rel, users ++ "/requests")) return .admin_requests;
-    if (std.mem.startsWith(u8, rel, users ++ "/")) return adminUserRoute(rel[users.len + 1 ..]);
-    return null;
-}
+/// The table in dusty's router, used to match a path and nothing else: there is no server or socket behind it.
+const Routes = struct {
+    router: dusty.Router(void),
+
+    const Found = struct {
+        row: Row,
+        /// The `:name`, `:code`, `:token` or `*path` part, as written; "" where there is none.
+        value: []const u8 = "",
+        /// The `:id` part; 0 where there is none.
+        id: u64 = 0,
+    };
+
+    fn none(_: *dusty.Request, _: *dusty.Response) !void {}
+
+    fn init(gpa: Allocator) Routes {
+        var router = dusty.Router(void).init(gpa);
+        inline for (table) |row| router.any(row.path, none);
+        return .{ .router = router };
+    }
+
+    fn deinit(self: *Routes) void {
+        self.router.deinit();
+    }
+
+    /// The row of a path below the prefix, or null. The path is taken as written: dusty alone would
+    /// also give `//login`, `/login/` and `/%6Cogin` to `/login`.
+    fn match(self: *const Routes, arena: Allocator, rel: []const u8) Allocator.Error!?Found {
+        for (table) |row| {
+            if (!row.empty_value) continue;
+            const stem = row.path[0 .. std.mem.lastIndexOfScalar(u8, row.path, '/').? + 1];
+            if (std.mem.eql(u8, rel, stem)) return .{ .row = row };
+        }
+        if (std.mem.indexOf(u8, rel, "//") != null or std.mem.indexOfScalar(u8, rel, '%') != null) return null;
+        if (rel.len > 1 and rel[rel.len - 1] == '/') return null;
+
+        // `splitTarget` and `findHandler` read the url and the arena only.
+        var request: dusty.Request = .{ .method = .get, .url = rel, .arena = arena, .parser = undefined, .transport = undefined };
+        request.splitTarget() catch |err| switch (err) {
+            error.OutOfMemory => return error.OutOfMemory,
+            else => return null,
+        };
+        const hit = (self.router.findHandler(&request) catch |err| switch (err) {
+            error.OutOfMemory => return error.OutOfMemory,
+            else => return null,
+        }) orelse return null;
+        for (table) |row| {
+            if (!std.mem.eql(u8, row.path, hit.info.path)) continue;
+            var found: Found = .{ .row = row };
+            found.value = request.params.get("name") orelse request.params.get("code") orelse
+                request.params.get("token") orelse request.params.get("path") orelse "";
+            if (request.params.get("id")) |id| found.id = accountId(id) orelse return null;
+            return found;
+        }
+        return null;
+    }
+};
+
+/// What a matched request is answered from.
+const Call = struct {
+    arena: Allocator,
+    req: Request,
+    now_ms: i64,
+    page: Page,
+    value: []const u8,
+    id: u64,
+    /// Set for every page that is not public.
+    viewer: ?Viewer = null,
+};
 
 /// What the UI keeps in memory. Created once at startup.
 pub const State = struct {
@@ -320,6 +373,7 @@
     /// The captcha of the registration and of the reset request (3b spec); null when it is off. main.zig sets it.
     captcha: ?*const captcha.Checker = null,
     io: Io,
+    routes: Routes,
 
     pub fn init(gpa: Allocator, io: Io, cfg: *const Config) !State {
         var login_key: csrf.LoginKey = undefined;
@@ -331,6 +385,7 @@
         const zones = try tz.Zones.load(gpa, io, zone_dir);
         if (zones.names.len <= 1) log.warn("no time zone list in {s}: only UTC can be chosen", .{tz.zoneinfo_dir});
         return .{
+            .routes = .init(gpa),
             .login_key = login_key,
             .sessions = session.Store.init(gpa, @as(i64, cfg.session_lifetime_min) * 60 * 1000),
             .throttle = throttle.Limiter.init(gpa),
@@ -352,6 +407,7 @@
     }
 
     pub fn deinit(self: *State) void {
+        self.routes.deinit();
         self.sessions.deinit();
         self.throttle.deinit();
         self.sources.deinit();
@@ -457,93 +513,94 @@
 
         /// Errors are the database's (and out-of-memory): the caller turns them into a 503 / 500.
         pub fn handle(self: Self, arena: Allocator, req: Request, now_ms: i64) !Response {
-            const rel = relative(self.cfg.ui_base_path, req.path) orelse return self.problem(arena, .not_found, "Not Found", "There is nothing here.");
+            const rel = relative(self.cfg.ui_base_path, req.path) orelse return self.notFound(arena);
             if (rel.len == 0) return self.redirect(arena, .moved_permanently, "/");
-            if (std.mem.eql(u8, rel, "/")) {
-                if (req.method != .GET and req.method != .HEAD) return methodNotAllowed("GET, HEAD");
-                return self.accountPage(arena, req, now_ms);
-            }
-            if (std.mem.eql(u8, rel, "/login")) return switch (req.method) {
-                .GET, .HEAD => self.loginForm(arena, req, now_ms),
-                .POST => self.loginSubmit(arena, req, now_ms),
-                else => methodNotAllowed("GET, HEAD, POST"),
+            const found = (try self.state.routes.match(arena, rel)) orelse return self.notFound(arena);
+            const row = found.row;
+            const exists = switch (row.needs) {
+                .nothing => true,
+                // Off until `APP_URL` and `MAIL_HOST` are both set (2d spec, section 3).
+                .mail => self.state.mail != null,
+                .requests => self.requestsOn(),
             };
-            if (std.mem.eql(u8, rel, "/logout")) {
-                if (req.method != .POST) return methodNotAllowed("POST");
-                return self.logout(arena, req, now_ms);
-            }
-            if (std.mem.startsWith(u8, rel, "/assets/")) {
-                if (req.method != .GET and req.method != .HEAD) return methodNotAllowed("GET, HEAD");
-                return self.asset(arena, req, rel["/assets/".len..]);
-            }
-            if (register_ui.route(rel)) |page| {
-                // Off until `APP_URL` and `MAIL_HOST` are both set (2d spec, section 3).
-                const mail = self.state.mail orelse return self.notFound(arena);
-                return register_ui.handle(self, arena, req, now_ms, page, mail);
-            }
-            if (password_ui.route(rel)) |page| {
-                // Off until `APP_URL` and `MAIL_HOST` are both set (2d spec, section 3).
-                const mail = self.state.mail orelse return self.notFound(arena);
-                return password_ui.handle(self, arena, req, now_ms, page, mail);
-            }
-            if (route(rel)) |r| {
-                if (r.needsRequests() and !self.requestsOn()) return self.notFound(arena);
-                return self.signedRoute(arena, req, r, now_ms);
-            }
-            return self.notFound(arena);
-        }
-
-        fn methodRefusal(r: Route, method: http.Method) ?Response {
+            if (!exists) return self.notFound(arena);
+            const call: Call = .{ .arena = arena, .req = req, .now_ms = now_ms, .page = row.page, .value = found.value, .id = found.id };
+            if (row.access != .public) return self.signedRoute(row, call);
+            if (methodRefusal(row.methods, req.method)) |no| return no;
+            return self.answer(call);
+        }
+
+        fn methodRefusal(methods: Methods, method: http.Method) ?Response {
             const get = method == .GET or method == .HEAD;
             const post = method == .POST;
-            switch (r.methods()) {
+            switch (methods) {
                 .get => if (!get) return methodNotAllowed("GET, HEAD"),
                 .post => if (!post) return methodNotAllowed("POST"),
                 .both => if (!get and !post) return methodNotAllowed("GET, HEAD, POST"),
+                .own => {},
             }
             return null;
         }
 
-        /// The pages under `/u` and `/a`: every one needs a session, and every POST the Origin and
-        /// the token.
-        fn signedRoute(self: Self, arena: Allocator, req: Request, r: Route, now_ms: i64) !Response {
-            const post = req.method == .POST;
+        /// The pages that need a session: every POST to one also needs the Origin and the token.
+        fn signedRoute(self: Self, row: Row, call: Call) !Response {
+            const arena = call.arena;
+            const req = call.req;
+            const admin = row.access == .admin;
             // The pages under /a answer 404 to anyone who is not an admin, whatever the method, so
             // for them the method is looked at after the session (2c spec, section 3).
-            if (!r.adminOnly()) if (methodRefusal(r, req.method)) |no| return no;
-            const a = try self.authenticate(arena, req, now_ms);
+            if (!admin) if (methodRefusal(row.methods, req.method)) |no| return no;
+            const a = try self.authenticate(arena, req, call.now_ms);
             const user = a.user orelse return self.toLogin(arena, a, req.secure);
-            if (r.adminOnly()) {
+            if (admin) {
                 if (!user.isPrivileged()) return self.notFound(arena);
-                if (methodRefusal(r, req.method)) |no| return no;
+                if (methodRefusal(row.methods, req.method)) |no| return no;
             }
             const s = a.session.?;
-            if (post) {
+            if (req.method == .POST) {
                 if (!csrf.originOk(req.origin, req.host)) return self.forbidden(arena, .{}, req.secure);
                 if (!csrf.tokenMatches(&s.csrf, try forms.field(arena, req.body, "csrf"))) return self.forbidden(arena, .{}, req.secure);
             }
-            const viewer: Viewer = .{ .user = user, .csrf = try arena.dupe(u8, &s.csrf) };
-            return switch (r) {
+            var signed_call = call;
+            signed_call.viewer = .{ .user = user, .csrf = try arena.dupe(u8, &s.csrf) };
+            return self.answer(signed_call);
+        }
+
+        fn answer(self: Self, c: Call) !Response {
+            const arena = c.arena;
+            const req = c.req;
+            const now_ms = c.now_ms;
+            return switch (c.page) {
+                .login => if (req.method == .POST) self.loginSubmit(arena, req, now_ms) else self.loginForm(arena, req, now_ms),
+                .logout => self.logout(arena, req, now_ms),
+                .asset => self.asset(arena, req, c.value),
+                // `.needs = .mail` on these five rows: the queue is there.
+                .register => register_ui.handle(self, arena, req, now_ms, .form, self.state.mail.?),
+                .register_verify => register_ui.handle(self, arena, req, now_ms, .{ .verify = c.value }, self.state.mail.?),
+                .password_email => password_ui.handle(self, arena, req, now_ms, .request, self.state.mail.?),
+                .password_reset => password_ui.handle(self, arena, req, now_ms, .set, self.state.mail.?),
+                .password_link => password_ui.handle(self, arena, req, now_ms, .{ .link = c.value }, self.state.mail.?),
+                .home => self.accountPage(arena, req, c.viewer.?),
                 .home_alias => self.redirect(arena, .see_other, "/"),
-                .reset_key => account_ui.resetKey(self, arena, viewer, now_ms),
-                .preferences => account_ui.preferences(self, arena, req, viewer, now_ms),
-                .resources => account_ui.resources(self, arena, viewer),
+                .reset_key => account_ui.resetKey(self, arena, c.viewer.?, now_ms),
+                .preferences => account_ui.preferences(self, arena, req, c.viewer.?, now_ms),
+                .resources => account_ui.resources(self, arena, c.viewer.?),
                 .script => account_ui.script(self, arena),
-                .faq => account_ui.faq(self, arena, viewer),
-                .uploads => uploads_ui.list(self, arena, req, viewer),
-                .delete_all => uploads_ui.deleteAll(self, arena, req, viewer),
-                .delete_one => |name| uploads_ui.deleteOne(self, arena, req, viewer, name),
-                .thumbnail => |id| uploads_ui.thumbnail(self, arena, viewer, id),
+                .faq => account_ui.faq(self, arena, c.viewer.?),
+                .uploads => uploads_ui.list(self, arena, req, c.viewer.?),
+                .delete_all => uploads_ui.deleteAll(self, arena, req, c.viewer.?),
+                .delete_one => uploads_ui.deleteOne(self, arena, req, c.viewer.?, c.value),
+                .thumbnail => uploads_ui.thumbnail(self, arena, c.viewer.?, c.id),
                 .admin_home => self.redirect(arena, .see_other, if (self.requestsOn()) "/a/users/requests" else "/a/users"),
-                .admin_requests => requests_ui.list(self, arena, req, viewer),
-                .admin_accept => |id| requests_ui.accept(self, arena, viewer, id, now_ms),
-                .admin_reject => |id| requests_ui.reject(self, arena, req, viewer, id),
-                .admin_users => admin_ui.users(self, arena, req, viewer),
-                .admin_ban => |id| admin_ui.setBanned(self, arena, viewer, id, true, now_ms),
-                .admin_unban => |id| admin_ui.setBanned(self, arena, viewer, id, false, now_ms),
-                .admin_uploads => |id| admin_ui.uploads(self, arena, req, viewer, id),
-                .admin_upload_delete => |p| admin_ui.deleteUpload(self, arena, req, viewer, p.id, p.name),
-                .admin_user_delete => |id| admin_ui.deleteUser(self, arena, req, viewer, id, now_ms),
+                .admin_requests => requests_ui.list(self, arena, req, c.viewer.?),
+                .admin_accept => requests_ui.accept(self, arena, c.viewer.?, c.id, now_ms),
+                .admin_reject => requests_ui.reject(self, arena, req, c.viewer.?, c.id),
+                .admin_users => admin_ui.users(self, arena, req, c.viewer.?),
+                .admin_ban => admin_ui.setBanned(self, arena, c.viewer.?, c.id, true, now_ms),
+                .admin_unban => admin_ui.setBanned(self, arena, c.viewer.?, c.id, false, now_ms),
+                .admin_uploads => admin_ui.uploads(self, arena, req, c.viewer.?, c.id),
+                .admin_upload_delete => admin_ui.deleteUpload(self, arena, req, c.viewer.?, c.id, c.value),
+                .admin_user_delete => admin_ui.deleteUser(self, arena, req, c.viewer.?, c.id, now_ms),
             };
         }
 
@@ -648,11 +705,8 @@
             return r;
         }
 
-        fn accountPage(self: Self, arena: Allocator, req: Request, now_ms: i64) !Response {
-            const a = try self.authenticate(arena, req, now_ms);
-            const user = a.user orelse return self.toLogin(arena, a, req.secure);
-            const s = a.session.?;
-            const viewer: Viewer = .{ .user = user, .csrf = try arena.dupe(u8, &s.csrf) };
+        fn accountPage(self: Self, arena: Allocator, req: Request, viewer: Viewer) !Response {
+            const user = viewer.user;
             return .{ .body = try pages.account(arena, self.ctx(), .{
                 .signed = try self.signed(viewer),
                 .user_name = user.name,
```

```diff
--- a/src/web/register_ui.zig
+++ b/src/web/register_ui.zig
@@ -41,14 +41,6 @@
     /// `/register/verify/{code}`, the code as it came. Only while confirmation is required.
     verify: []const u8,
 };
-
-pub fn route(rel: []const u8) ?Page {
-    if (std.mem.eql(u8, rel, "/register")) return .form;
-    const link = "/register/verify/";
-    if (std.mem.startsWith(u8, rel, link) and std.mem.indexOfScalar(u8, rel[link.len..], '/') == null)
-        return .{ .verify = rel[link.len..] };
-    return null;
-}
 
 pub fn handle(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64, page: Page, mail: *outbox.Outbox) !ui.Response {
     if (std.meta.activeTag(page) == .verify and !self.cfg.require_email_verification) return self.notFound(arena);
```

```diff
--- a/src/web/password_ui.zig
+++ b/src/web/password_ui.zig
@@ -41,15 +41,6 @@
     link: []const u8,
 };
 
-pub fn route(rel: []const u8) ?Page {
-    if (std.mem.eql(u8, rel, "/password/email")) return .request;
-    if (std.mem.eql(u8, rel, "/password/reset")) return .set;
-    const link = "/password/reset/";
-    if (std.mem.startsWith(u8, rel, link) and std.mem.indexOfScalar(u8, rel[link.len..], '/') == null)
-        return .{ .link = rel[link.len..] };
-    return null;
-}
-
 pub fn handle(self: anytype, arena: Allocator, req: ui.Request, now_ms: i64, page: Page, mail: *outbox.Outbox) !ui.Response {
     switch (page) {
         .request => return switch (req.method) {
```

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: exit 0, every existing UI test included.

- [ ] **Step 3: See the path test fail without the canonical-form check**

dusty alone gives `//login`, `/login/` and `/%6Cogin` to `/login`. Delete the two `if` lines in `Routes.match` that return null for `//`, `%` and a trailing `/`, then:

Run: `zig build test -Dmariadb-include=/usr/include/mysql`
Expected: FAIL in `paths are taken as written: a doubled or trailing slash, or a percent sign, is not found` and in two existing tests of `admin_ui.zig` and `uploads_ui.zig`.

Put the two lines back (`git diff src/web/ui.zig` shows them), run again.
Expected: exit 0.

- [ ] **Step 4: Run the outside checks**

Run: `zig build dev-build -Dmariadb-include=/usr/include/mysql && scripts/conn_test.py && scripts/smoke.sh`
Expected: `53 passed, 0 failed`, then `86 passed, 0 failed`.

- [ ] **Step 5: Commit**

```bash
zig fmt --check src build.zig build.zig.zon
git add src/web/ui.zig src/web/register_ui.zig src/web/password_ui.zig
git commit -m "refactor: declare the UI's pages in one route table" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 4: The server on dusty

**Files:**
- Modify: `src/server.zig` (rewritten), `src/main.zig`, `src/dev_main.zig`, `src/conn_guard.zig` (remove `Reader`, `Writer`, `nowMs`), `scripts/conn_test.py`

**Interfaces:**
- Consumes: `GuardIo` (Task 2), `ui.Ui(Db).handle` (unchanged), `recv_all`, `ask` (Task 1).
- Produces:
  - `server.App(Db)` with fields `gpa, io, cfg, db, root, debounce, ui, guard_io: *GuardIo, uploads` (the field `guard` is gone)
  - `App.serve(self, address: Io.net.IpAddress, announce: []const u8) !void`
  - `server.body_overhead` (unchanged)

- [ ] **Step 1: Add the two checks that change behaviour**

```diff
--- a/scripts/conn_test.py
+++ b/scripts/conn_test.py
@@ -271,6 +271,9 @@
         data = ask(b"GET http://other.localhost/login HTTP/1.1\r\n" + host + close)
         check("an absolute-form target naming another host is not served as ours", data.startswith(b"HTTP/1.1 404 "), data[:200])
 
+        data = ask(b"PROPFIND /nothing.txt HTTP/1.1\r\n" + host + b"\r\n")
+        check("a method zup does not know is a 400", data.startswith(b"HTTP/1.1 400 "), data[:200])
+
         # `?key=` is how some clients send the API key: it must be in no log line.
         secret = "s3cr3tK3yInTheQuery"
         ask(f"GET /nothing.txt?key={secret} HTTP/1.1\r\n".encode() + host + close)
@@ -324,6 +327,13 @@
         login = b"POST /login HTTP/1.1\r\n" + host + b"Content-Type: application/x-www-form-urlencoded\r\n"
         data = ask(login + chunked + chunks(b"email=" + b"a" * 100_000))
         check("a chunked form over the limit is a 413", data.startswith(b"HTTP/1.1 413 "), data[:200])
+
+        s = conn()
+        s.sendall(login + b"Content-Length: 100\r\n\r\nemail=a")
+        s.shutdown(socket.SHUT_WR)
+        data = recv_all(s)
+        s.close()
+        check("a form cut short is a 400, not acted on", data.startswith(b"HTTP/1.1 400 "), data[:200])
 
         s = conn()
         s.sendall(login + b"Content-Length: 100\r\n\r\n")
```

Run: `zig build dev-build -Dmariadb-include=/usr/include/mysql && scripts/conn_test.py`
Expected: `53 passed, 2 failed`: `a method zup does not know is a 400` and `a form cut short is a 400, not acted on`.

- [ ] **Step 2: Replace the server**

Replace the whole of `src/server.zig` with:

```zig
//! HTTP glue: the dusty server, routing, request -> handler -> response.
//! Generic over the DB type so it runs against fake_db in tests and the dev
//! server, and against db/mysql.zig in production.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const dusty = @import("dusty");
const clock = @import("clock.zig");
const conn_guard = @import("conn_guard.zig");
const Config = @import("config.zig").Config;
const debounce_mod = @import("debounce.zig");
const download = @import("download.zig");
const forms = @import("web/forms.zig");
const GuardIo = @import("guard_io.zig").GuardIo;
const json = @import("json.zig");
const multipart = @import("multipart.zig");
const names = @import("names.zig");
const proxy = @import("proxy.zig");
const ui = @import("web/ui.zig");
const upload = @import("upload.zig");
const upload_limit = @import("upload_limit.zig");

const log = std.log.scoped(.zup);

/// Slack on top of PER_UPLOAD_LIMIT for multipart framing and the other parts.
pub const body_overhead: u64 = 64 * 1024;
/// Header lines a request may have. dusty holds the response's in as many.
const max_header_count = 100;

pub fn App(comptime Db: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        io: Io,
        cfg: *const Config,
        db: *Db,
        root: Io.Dir,
        debounce: *debounce_mod.ViewDebounce,
        /// Sessions and login limits of the web UI.
        ui: *ui.State,
        /// The process's `Io`, which puts the connection guard under the server's sockets.
        guard_io: *GuardIo,
        /// Per-source limits of the upload endpoint.
        uploads: *upload_limit.UploadLimits,
        /// Set once the warning about ignored forwarding headers is out.
        warned_untrusted_forwarding: std.atomic.Value(bool) = .init(false),

        /// Serves `address` until cancelled. `announce` is logged once the socket listens.
        /// `guard_io.watch` comes first.
        pub fn serve(self: *Self, address: Io.net.IpAddress, announce: []const u8) !void {
            var watchdog = try self.io.concurrent(conn_guard.Guard.run, .{ self.guard_io.guard.?, self.io });
            defer watchdog.cancel(self.io) catch {};

            var server = dusty.Server(Self).init(self.gpa, self.io, .{
                .listeners = &.{.{ .address = .{ .ip = address } }},
                // The connection guard has the deadlines and the caps.
                .timeout = .{ .request = null, .keepalive = null },
                .max_connections = null,
                // max_body_size 0: a body a handler did not read is never discarded to keep the
                // connection, it is closed (issue #28). The body readers are not limited by it.
                .request = .{ .decompress = false, .max_header_count = max_header_count, .max_body_size = 0 },
            }, self);
            defer server.deinit();
            // Every method and every path: the routing is `route`.
            server.router.any("/", handler);
            server.router.any("/*path", handler);

            var announcer = try self.io.concurrent(announceWhenReady, .{ &server.ready, self.io, announce });
            defer announcer.cancel(self.io) catch {};
            try server.run();
        }

        fn announceWhenReady(ready: *Io.Event, io: Io, text: []const u8) Io.Cancelable!void {
            try ready.wait(io);
            log.info("{s}", .{text});
        }

        /// The one function dusty calls. It never returns an error: for one that reaches dusty it
        /// logs the URL, `?key=` and all.
        fn handler(self: *Self, req: *dusty.Request, res: *dusty.Response) !void {
            const socket = res.conn.stream.socket.handle;
            defer self.guard_io.requestDone(socket);
            self.route(req, res, socket) catch |err| self.fail(res, socket, err);
        }

        /// A request that failed with nothing sent yet: a 500, and the connection is closed.
        fn fail(self: *Self, res: *dusty.Response, socket: Io.net.Socket.Handle, err: anyerror) void {
            if (self.guard_io.wasCut(socket)) {
                log.debug("request failed on a connection that was cut: {s}", .{@errorName(err)});
            } else log.err("request failed: {s}", .{@errorName(err)});
            if (res.file) |f| f.handle.close(self.io);
            res.file = null;
            res.headers.len = 0;
            res.keepalive = false;
            res.status = statusOf(.internal_server_error);
            res.body = "Internal Server Error\n";
        }

        fn route(self: *Self, req: *dusty.Request, res: *dusty.Response, socket: Io.net.Socket.Handle) !void {
            const method = methodOf(req.method) orelse return refuse(res, .bad_request, "Bad Request\n");
            const headers = try self.copyHeaders(res.arena, req, res.conn.stream.socket.address);
            // The path as it was sent: `req.path` is decoded.
            const q = std.mem.indexOfScalar(u8, req.url, '?');
            const path = if (q) |i| req.url[0..i] else req.url;
            const query = if (q) |i| req.url[i + 1 ..] else "";
            const host = hostOnly(headers.host);
            const own_host = std.ascii.eqlIgnoreCase(host, self.cfg.upload_host);

            if (method == .POST and std.mem.eql(u8, path, "/api/upload")) {
                return self.handleUpload(req, res, headers, query, socket);
            }
            if (own_host and ui.matches(self.cfg, path)) return self.handleUi(req, res, headers, method, path, query, socket);
            if ((method == .GET or method == .HEAD) and path.len > 1 and path[0] == '/' and own_host) {
                return self.handleDownload(res, headers, path[1..]);
            }
            res.status = statusOf(.not_found);
            res.body = "Not Found\n";
        }

        const Headers = struct {
            host: []const u8 = "",
            /// Only set when the peer is a trusted proxy.
            forwarded_proto: ?[]const u8 = null,
            /// The client address (view counter, logs), see proxy.clientAddress.
            client_ip: []const u8 = proxy.unknown,
            content_type: ?[]const u8 = null,
            range: ?[]const u8 = null,
            cookie: ?[]const u8 = null,
            origin: ?[]const u8 = null,
            if_none_match: ?[]const u8 = null,
        };

        /// The strings point into the request's buffer, which holds them until the next request.
        fn copyHeaders(self: *Self, arena: std.mem.Allocator, req: *dusty.Request, peer: Io.net.IpAddress) !Headers {
            var h: Headers = .{};
            const trusted = proxy.peerIsTrusted(self.cfg.trusted_proxies, peer);
            // The lines of the client address header, joined into one list (RFC 9110 5.3). Appending to one
            // buffer keeps the memory linear in the header size, however many lines the peer sends.
            var ip_lines: std.ArrayList(u8) = .empty;
            var ip_seen = false;
            // Cookie lines are one list too: the UI must see them all, or a second line could hide
            // a duplicate of the session cookie.
            var cookie_lines: std.ArrayList(u8) = .empty;
            var cookie_seen = false;
            // A forwarding header from a peer that is not trusted: often a proxy TRUSTED_PROXIES misses.
            var forwarding_ignored = false;
            var it = req.headers.iterator();
            while (it.next()) |hd| {
                if (std.ascii.eqlIgnoreCase(hd.key, "host")) h.host = hd.value;
                if (!trusted and (std.ascii.eqlIgnoreCase(hd.key, "x-forwarded-proto") or
                    std.ascii.eqlIgnoreCase(hd.key, "x-forwarded-for") or
                    std.ascii.eqlIgnoreCase(hd.key, self.cfg.client_ip_header))) forwarding_ignored = true;
                if (trusted and std.ascii.eqlIgnoreCase(hd.key, "x-forwarded-proto")) h.forwarded_proto = hd.value;
                if (trusted and std.ascii.eqlIgnoreCase(hd.key, self.cfg.client_ip_header)) {
                    if (ip_seen) try ip_lines.appendSlice(arena, ", ");
                    try ip_lines.appendSlice(arena, hd.value);
                    ip_seen = true;
                }
                if (std.ascii.eqlIgnoreCase(hd.key, "content-type")) h.content_type = hd.value;
                if (std.ascii.eqlIgnoreCase(hd.key, "range")) h.range = hd.value;
                if (std.ascii.eqlIgnoreCase(hd.key, "cookie")) {
                    if (cookie_seen) try cookie_lines.appendSlice(arena, "; ");
                    try cookie_lines.appendSlice(arena, hd.value);
                    cookie_seen = true;
                }
                if (std.ascii.eqlIgnoreCase(hd.key, "origin")) h.origin = hd.value;
                if (std.ascii.eqlIgnoreCase(hd.key, "if-none-match")) h.if_none_match = hd.value;
            }
            if (cookie_seen) h.cookie = cookie_lines.items;
            h.client_ip = try proxy.clientAddress(arena, self.cfg.trusted_proxies, peer, self.cfg.client_ip_header, if (ip_seen) ip_lines.items else null);
            // Nothing else shows the mistake: sign-in works, but everyone is one source to the login limit.
            // Once, because anyone who reaches zup directly can send these headers.
            if (forwarding_ignored and !self.warned_untrusted_forwarding.swap(true, .monotonic)) {
                log.warn("ignoring forwarding headers from {s}, which is not in TRUSTED_PROXIES: if that is your reverse proxy, every visitor counts as this one address (logged once)", .{h.client_ip});
            }
            return h;
        }

        /// The web UI (spec 2a). The POST body is read here, bounded; the decisions are `ui.Ui.handle`'s.
        fn handleUi(self: *Self, req: *dusty.Request, res: *dusty.Response, headers: Headers, method: http.Method, path: []const u8, query: []const u8, socket: Io.net.Socket.Handle) !void {
            const arena = res.arena;
            var body: []const u8 = "";
            if (method == .POST) {
                if (req.content_length) |len| if (len > forms.max_body) return refuse(res, .payload_too_large, "Payload Too Large\n");
                var buf: [4096]u8 = undefined;
                self.guard_io.bodyStarts(socket);
                var reader = try req.reader(&buf);
                body = reader.interface.allocRemaining(arena, .limited(forms.max_body)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.StreamTooLong => return refuse(res, .payload_too_large, "Payload Too Large\n"),
                    error.ReadFailed => return refuse(res, .bad_request, "Bad Request\n"),
                };
            }

            const handler_ui: ui.Ui(Db) = .{ .cfg = self.cfg, .db = self.db, .io = self.io, .state = self.ui, .root = self.root };
            const now_ms: i64 = Io.Timestamp.now(self.io, .real).toMilliseconds();
            const resp = handler_ui.handle(arena, .{
                .method = method,
                .path = path,
                .query = query,
                .host = headers.host,
                .origin = headers.origin,
                .cookie = headers.cookie,
                .if_none_match = headers.if_none_match,
                .body = body,
                .client_ip = headers.client_ip,
                .secure = if (headers.forwarded_proto) |p| std.ascii.eqlIgnoreCase(p, "https") else false,
            }, now_ms) catch |err| {
                if (isDbUnavailable(err)) {
                    log.err("ui request failed, database unavailable: {s}", .{@errorName(err)});
                    return refuse(res, .service_unavailable, "Service Unavailable\n");
                }
                log.err("ui request failed: {s}", .{@errorName(err)});
                return refuse(res, .internal_server_error, "Internal Server Error\n");
            };
            var hbuf: [ui.Response.max_headers]http.Header = undefined;
            for (resp.headers(&hbuf)) |hd| try addHeader(res, hd.name, hd.value);
            res.status = statusOf(resp.status);
            res.body = resp.body;
        }

        fn handleUpload(self: *Self, req: *dusty.Request, res: *dusty.Response, headers: Headers, query: []const u8, socket: Io.net.Socket.Handle) !void {
            const arena = res.arena;
            // Never reuse the connection after an upload, success included: the multipart parser
            // stops at the closing boundary, and whatever follows it must not be read as a request.
            res.keepalive = false;
            try addHeader(res, "content-type", "application/json");
            const now_ms = Io.Timestamp.now(self.io, .awake).toMilliseconds();
            const source = switch (self.uploads.begin(self.io, now_ms, headers.client_ip)) {
                .ok => |key| key,
                .retry_after => |seconds| {
                    try addHeader(res, "retry-after", try std.fmt.allocPrint(arena, "{d}", .{seconds}));
                    return reply(res, .too_many_requests, try json.errorArray(arena, "Too Many Requests"));
                },
            };
            var status: u16 = 400;
            defer self.uploads.end(self.io, source, status);
            const content_type = headers.content_type orelse "";
            const boundary = multipart.boundaryFromContentType(content_type) orelse {
                return reply(res, .bad_request, try json.errorArray(arena, "You didn't supply a file to upload."));
            };

            const max_body = self.cfg.per_upload_limit +| body_overhead;
            if (req.content_length) |len| if (len > max_body) {
                return reply(res, .payload_too_large, try json.errorArray(arena, try upload.limitMessage(arena, "This file exceeds the max upload size of ", self.cfg.per_upload_limit, ".")));
            };

            const query_key = queryParam(query, "key");
            const scheme = if (headers.forwarded_proto) |p| (if (std.ascii.eqlIgnoreCase(p, "https")) "https" else "http") else "http";
            var now_buf: [19]u8 = undefined;
            const now = try arena.dupe(u8, clock.formatUtc(&now_buf, @intCast(Io.Timestamp.now(self.io, .real).toSeconds())));

            self.guard_io.bodyStarts(socket);
            var body_buf: [8 * 1024]u8 = undefined;
            var body = try req.reader(&body_buf);
            var limit_buf: [8 * 1024]u8 = undefined;
            var limited = body.interface.limited(.limited64(max_body), &limit_buf);
            var parser = multipart.Parser.init(&limited.interface, boundary, .{});

            const result = upload.handle(arena, self.io, self.io, self.cfg, self.db, self.root, &parser, .{
                .query_key = query_key,
                .host = headers.host,
                .scheme = scheme,
                .now = now,
            }) catch |err| blk: {
                if (isMalformedBody(err)) {
                    break :blk upload.Reply{ .status = 400, .body = try json.errorArray(arena, "The file you're trying to upload isn't a valid form upload.") };
                }
                if (isDbUnavailable(err)) {
                    log.err("upload failed, database unavailable: {s}", .{@errorName(err)});
                    break :blk upload.Reply{ .status = 503, .body = try json.errorArray(arena, "Service Unavailable") };
                }
                if (self.guard_io.wasCut(socket)) {
                    log.debug("upload on a connection that was cut: {s}", .{@errorName(err)});
                } else log.err("upload failed: {s}", .{@errorName(err)});
                break :blk upload.Reply{ .status = 500, .body = try json.errorArray(arena, "Internal Server Error") };
            };
            status = result.status;
            reply(res, @fromBackingInt(@intCast(result.status)), result.body);
        }

        fn handleDownload(self: *Self, res: *dusty.Response, headers: Headers, name: []const u8) !void {
            const arena = res.arena;
            const plan = download.resolve(arena, self.io, self.db, self.root, name) catch |err| {
                if (!isDbUnavailable(err)) return respondServerError(res, err);
                log.err("download failed, database unavailable: {s}", .{@errorName(err)});
                res.keepalive = false;
                return reply(res, .service_unavailable, "Service Unavailable\n");
            };
            const found = switch (plan) {
                .not_found => return reply(res, .not_found, "Not Found\n"),
                .found => |f| f,
            };

            const ip = headers.client_ip;
            const now_ms: i64 = Io.Timestamp.now(self.io, .real).toMilliseconds();
            // Not the owner looking at their own file (spec 2a, section 11).
            const owner_viewing = self.ui.ownerIsViewing(self.io, now_ms, headers.cookie, found.user_id);
            if (!owner_viewing and self.debounce.shouldCount(self.io, now_ms, ip, found.name)) {
                self.db.incrementViews(found.upload_id) catch |err| log.warn("view counter failed: {s}", .{@errorName(err)});
            }

            const prepared = download.prepare(arena, self.cfg, found) catch |err| return respondServerError(res, err);
            const all = [_]http.Header{
                .{ .name = "content-disposition", .value = prepared.content_disposition },
                .{ .name = "x-content-type-options", .value = "nosniff" },
                .{ .name = "content-security-policy", .value = "sandbox" },
            };
            const common: []const http.Header = all[0..if (download.sandboxed(found.name)) all.len else all.len - 1];
            switch (prepared.body) {
                .x_accel => |p| try proxyResponse(res, common, "x-accel-redirect", p, found.name),
                .x_sendfile => |p| try proxyResponse(res, common, "x-sendfile", p, found.name),
                .direct => |content_type| try self.sendDirect(res, found.rel_path, content_type, common, headers.range),
            }
        }

        /// The headers for the proxy-served modes. Content-Type is sent only when
        /// the file must be forced to text/plain; otherwise the proxy decides.
        fn proxyResponse(res: *dusty.Response, common: []const http.Header, accel_name: []const u8, accel_value: []const u8, name: []const u8) !void {
            for (common) |h| try addHeader(res, h.name, h.value);
            try addHeader(res, accel_name, accel_value);
            if (forcedPlainType(name)) |ct| try addHeader(res, "content-type", ct);
        }

        /// The file itself. dusty sends it, and closes it, after the handler returns; one that has
        /// shrunk by then cannot fill the length promised, and the connection is closed.
        fn sendDirect(self: *Self, res: *dusty.Response, rel_path: []const u8, content_type: []const u8, common: []const http.Header, range_header: ?[]const u8) !void {
            const arena = res.arena;
            var f = self.root.openFile(self.io, rel_path, .{}) catch |err| return respondServerError(res, err);
            var handed_over = false;
            defer if (!handed_over) f.close(self.io);
            const size = f.length(self.io) catch |err| return respondServerError(res, err);

            const range = download.parseRange(range_header, size) catch {
                try addHeader(res, "content-range", try std.fmt.allocPrint(arena, "bytes */{d}", .{size}));
                res.status = statusOf(.range_not_satisfiable);
                return;
            };
            var start: u64 = 0;
            var len: u64 = size;
            if (range) |r| {
                start = r.start;
                len = r.end_inclusive - r.start + 1;
            }
            const length = std.math.cast(usize, len) orelse return respondServerError(res, error.FileTooBig);

            for (common) |h| try addHeader(res, h.name, h.value);
            try addHeader(res, "content-type", content_type);
            try addHeader(res, "accept-ranges", "bytes");
            if (range) |r| {
                res.status = statusOf(.partial_content);
                try addHeader(res, "content-range", try std.fmt.allocPrint(arena, "bytes {d}-{d}/{d}", .{ r.start, r.end_inclusive, size }));
            }
            // By hand: HEAD sends no body and has to say the same length.
            try addHeader(res, "content-length", try std.fmt.allocPrint(arena, "{d}", .{len}));
            res.file = .{ .handle = f, .offset = start, .size = length };
            handed_over = true;
        }
    };
}

fn statusOf(status: http.Status) dusty.Status {
    return @fromBackingInt(@intCast(@backingInt(status)));
}

/// The methods std knows, or null.
fn methodOf(method: dusty.Method) ?http.Method {
    return switch (method) {
        .get => .GET,
        .head => .HEAD,
        .post => .POST,
        .put => .PUT,
        .delete => .DELETE,
        .connect => .CONNECT,
        .options => .OPTIONS,
        .trace => .TRACE,
        .patch => .PATCH,
        .query => .QUERY,
        else => null,
    };
}

/// A line break or a NUL in a value would end the header and start another of the peer's choosing.
fn headerValueOk(value: []const u8) bool {
    return std.mem.indexOfAny(u8, value, "\r\n\x00") == null;
}

/// Appends a header line; dusty's `add` checks nothing. `value` must live until the response is out.
fn addHeader(res: *dusty.Response, name: []const u8, value: []const u8) !void {
    if (!headerValueOk(value)) return error.InvalidHeaderValue;
    try res.headers.add(name, value);
}

fn reply(res: *dusty.Response, status: http.Status, body: []const u8) void {
    res.status = statusOf(status);
    res.body = body;
}

/// A plain-text refusal of a request whose body may be unread: the connection is closed.
fn refuse(res: *dusty.Response, status: http.Status, text: []const u8) !void {
    res.keepalive = false;
    try addHeader(res, "content-type", "text/plain; charset=utf-8");
    try addHeader(res, "x-content-type-options", "nosniff");
    try addHeader(res, "cache-control", "no-store");
    reply(res, status, text);
}

/// Generic 500 for faults hit while preparing a download. Only the error name
/// is logged (never the key, query or host). The connection is closed.
fn respondServerError(res: *dusty.Response, err: anyerror) void {
    log.err("download failed: {s}", .{@errorName(err)});
    res.keepalive = false;
    reply(res, .internal_server_error, "Internal Server Error\n");
}

/// Markup, SVG and JavaScript must never be served as active content. For
/// those (anything direct mode forces to text/plain) returns the Content-Type
/// to send in the proxy modes; null leaves the decision to the proxy.
fn forcedPlainType(name: []const u8) ?[]const u8 {
    const ct = download.contentTypeFor(names.extensionOf(name));
    return if (std.mem.startsWith(u8, ct, "text/plain")) ct else null;
}

test "forcedPlainType forces text/plain only for texty extensions" {
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", forcedPlainType("abc.html").?);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", forcedPlainType("abc.svg").?);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", forcedPlainType("abc.js").?);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", forcedPlainType("abc.HTML").?);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", forcedPlainType("abc.SvG").?);
    try std.testing.expect(forcedPlainType("abc.png") == null);
    try std.testing.expect(forcedPlainType("abc") == null);
}

/// Errors that mean "the client sent a broken body" (as opposed to a server fault).
fn isMalformedBody(err: anyerror) bool {
    return err == error.MalformedMultipart or err == error.HeaderTooLarge or
        err == error.TooManyParts or err == error.EndOfStream or err == error.ReadFailed;
}

/// The database could not be reached even after the one reconnect attempt:
/// the client should retry later (503), it is not an application bug (500).
fn isDbUnavailable(err: anyerror) bool {
    return err == error.ConnectionLost or err == error.ConnectFailed;
}

test "database outages are 503, everything else is not" {
    try std.testing.expect(isDbUnavailable(error.ConnectionLost));
    try std.testing.expect(isDbUnavailable(error.ConnectFailed));
    try std.testing.expect(!isDbUnavailable(error.QueryFailed));
    try std.testing.expect(!isDbUnavailable(error.OutOfMemory));
    try std.testing.expect(!isMalformedBody(error.ConnectionLost));
}

fn hostOnly(host_header: []const u8) []const u8 {
    if (host_header.len > 0 and host_header[0] == '[') {
        const end = std.mem.indexOfScalar(u8, host_header, ']') orelse return host_header;
        return host_header[0 .. end + 1];
    }
    const colon = std.mem.lastIndexOfScalar(u8, host_header, ':') orelse return host_header;
    return host_header[0..colon];
}

fn queryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
    }
    return null;
}

test "hostOnly strips ports" {
    try std.testing.expectEqualStrings("a.example.com", hostOnly("a.example.com:8443"));
    try std.testing.expectEqualStrings("a.example.com", hostOnly("a.example.com"));
    try std.testing.expectEqualStrings("[::1]", hostOnly("[::1]:80"));
}

test "queryParam" {
    try std.testing.expectEqualStrings("K1", queryParam("a=1&key=K1", "key").?);
    try std.testing.expect(queryParam("a=1", "key") == null);
}

test "a header value cannot end its line" {
    try std.testing.expect(headerValueOk("attachment; filename=\"a b.png\""));
    try std.testing.expect(!headerValueOk("a\r\nset-cookie: x=1"));
    try std.testing.expect(!headerValueOk("a\nb"));
    try std.testing.expect(!headerValueOk("a\rb"));
    try std.testing.expect(!headerValueOk("a\x00b"));
}

test "statuses and methods cross over to dusty's" {
    for ([_]http.Status{ .ok, .partial_content, .moved_permanently, .see_other, .not_modified, .bad_request, .forbidden, .not_found, .method_not_allowed, .payload_too_large, .range_not_satisfiable, .too_many_requests, .internal_server_error, .service_unavailable }) |status| {
        try std.testing.expectEqual(@as(u32, @backingInt(status)), @as(u32, @backingInt(statusOf(status))));
    }
    try std.testing.expectEqual(http.Method.HEAD, methodOf(.head).?);
    try std.testing.expect(methodOf(.propfind) == null);
}
```

- [ ] **Step 3: Start the process on `GuardIo`**

```diff
--- a/src/main.zig
+++ b/src/main.zig
@@ -9,6 +9,7 @@
 const outbox = @import("mail/outbox.zig");
 const server = @import("server.zig");
 const conn_guard = @import("conn_guard.zig");
+const GuardIo = @import("guard_io.zig").GuardIo;
 const upload_limit = @import("upload_limit.zig");
 const smtp_curl = @import("mail/smtp_curl.zig");
 const verify_curl = @import("captcha/verify_curl.zig");
@@ -39,7 +40,10 @@
         _ = args.next();
         if (args.next()) |a| if (std.mem.eql(u8, a, "image-worker")) image_worker.run();
     }
-    const io = init.io;
+    // The whole process runs on one `Io`, which puts the connection guard under the server's sockets.
+    var guard_io: GuardIo = .init(init.gpa, .{ .argv0 = .init(init.minimal.args), .environ = init.minimal.environ });
+    defer guard_io.deinit();
+    const io = guard_io.io();
     const arena = init.arena.allocator();
     log.info("zup {s}", .{build_version.string});
 
@@ -160,11 +164,10 @@
         .max_per_source = cfg.max_connections_per_ip,
     });
     defer guard.deinit();
+    guard_io.watch(&guard, cfg.trusted_proxies, cfg.client_ip_header);
     var uploads = upload_limit.UploadLimits.init(init.gpa, cfg.upload_rate_limit, cfg.upload_failure_limit);
     defer uploads.deinit();
-    var app: server.App(mysql.Db) = .{ .gpa = init.gpa, .io = io, .cfg = &cfg, .db = &db, .root = root, .debounce = &debounce, .ui = &ui_state, .guard = &guard, .uploads = &uploads };
-    var listener = try addr.listen(io, .{ .reuse_address = true });
-    defer listener.deinit(io);
-    log.info("listening on {s}:{d}, uploads at {s}, web UI at {s}/", .{ cfg.listen_host, cfg.listen_port, cfg.upload_url, cfg.ui_base_path });
-    app.serve(&listener);
+    var app: server.App(mysql.Db) = .{ .gpa = init.gpa, .io = io, .cfg = &cfg, .db = &db, .root = root, .debounce = &debounce, .ui = &ui_state, .guard_io = &guard_io, .uploads = &uploads };
+    const announce = try std.fmt.allocPrint(arena, "listening on {s}:{d}, uploads at {s}, web UI at {s}/", .{ cfg.listen_host, cfg.listen_port, cfg.upload_url, cfg.ui_base_path });
+    try app.serve(addr, announce);
 }
```

```diff
--- a/src/dev_main.zig
+++ b/src/dev_main.zig
@@ -11,11 +11,14 @@
 const proxy = @import("proxy.zig");
 const server = @import("server.zig");
 const conn_guard = @import("conn_guard.zig");
+const GuardIo = @import("guard_io.zig").GuardIo;
 const upload_limit = @import("upload_limit.zig");
 const web = @import("web/ui.zig");
 
 pub fn main(init: std.process.Init) !void {
-    const io = init.io;
+    var guard_io: GuardIo = .init(init.gpa, .{ .argv0 = .init(init.minimal.args), .environ = init.minimal.environ });
+    defer guard_io.deinit();
+    const io = guard_io.io();
     var args = init.minimal.args.iterate();
     _ = args.next();
     const storage_dir = args.next() orelse return error.UsageStorageDirRequired;
@@ -84,12 +87,11 @@
         .max_per_source = cfg.max_connections_per_ip,
     });
     defer guard.deinit();
+    guard_io.watch(&guard, cfg.trusted_proxies, cfg.client_ip_header);
     var uploads = upload_limit.UploadLimits.init(init.gpa, cfg.upload_rate_limit, cfg.upload_failure_limit);
     defer uploads.deinit();
-    var app: server.App(FakeDb) = .{ .gpa = init.gpa, .io = io, .cfg = &cfg, .db = &db, .root = root, .debounce = &debounce, .ui = &ui_state, .guard = &guard, .uploads = &uploads };
+    var app: server.App(FakeDb) = .{ .gpa = init.gpa, .io = io, .cfg = &cfg, .db = &db, .root = root, .debounce = &debounce, .ui = &ui_state, .guard_io = &guard_io, .uploads = &uploads };
     const addr = try Io.net.IpAddress.parse(cfg.listen_host, cfg.listen_port);
-    var listener = try addr.listen(io, .{ .reuse_address = true });
-    defer listener.deinit(io);
-    std.log.info("dev server on {s}:{d}, key=devkey, UI login dev@example.com / devpass", .{ cfg.listen_host, cfg.listen_port });
-    app.serve(&listener);
+    const announce = try std.fmt.allocPrint(init.arena.allocator(), "dev server on {s}:{d}, key=devkey, UI login dev@example.com / devpass", .{ cfg.listen_host, cfg.listen_port });
+    try app.serve(addr, announce);
 }
```

```diff
--- a/src/conn_guard.zig
+++ b/src/conn_guard.zig
@@ -262,97 +262,6 @@
     return @intCast(v);
 }
 
-/// A `Io.net.Stream.Reader` that records when it waits on its socket. The std reader is embedded, with
-/// only its vtable replaced; it finds itself through `@fieldParentPtr` as before. Use `inner.interface`,
-/// and do not move the value after `init`.
-pub const Reader = struct {
-    inner: Io.net.Stream.Reader,
-    guard: *Guard,
-    conn: *Conn,
-    original: *const Io.Reader.VTable,
-    vtable: Io.Reader.VTable,
-
-    pub fn init(self: *Reader, stream: Io.net.Stream, io: Io, buffer: []u8, guard: *Guard, conn: *Conn) void {
-        const inner = stream.reader(io, buffer);
-        const original = inner.interface.vtable;
-        self.* = .{ .inner = inner, .guard = guard, .conn = conn, .original = original, .vtable = original.* };
-        self.vtable.stream = streamImpl;
-        self.vtable.readVec = readVec;
-        self.inner.interface.vtable = &self.vtable;
-    }
-
-    fn from(r: *Io.Reader) *Reader {
-        const inner: *Io.net.Stream.Reader = @alignCast(@fieldParentPtr("interface", r));
-        return @alignCast(@fieldParentPtr("inner", inner));
-    }
-
-    fn streamImpl(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
-        const self = from(r);
-        const io = self.inner.io;
-        self.guard.readBegins(io, self.conn, nowMs(io));
-        var got = false;
-        defer self.guard.readEnds(io, self.conn, nowMs(io), got);
-        const n = try self.original.stream(r, w, limit);
-        got = n > 0;
-        return n;
-    }
-
-    fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
-        const self = from(r);
-        const io = self.inner.io;
-        self.guard.readBegins(io, self.conn, nowMs(io));
-        const before = r.end;
-        var got = false;
-        defer self.guard.readEnds(io, self.conn, nowMs(io), got);
-        const n = try self.original.readVec(r, data);
-        got = n > 0 or r.end > before;
-        return n;
-    }
-};
-
-/// The same for the writer.
-pub const Writer = struct {
-    inner: Io.net.Stream.Writer,
-    guard: *Guard,
-    conn: *Conn,
-    original: *const Io.Writer.VTable,
-    vtable: Io.Writer.VTable,
-
-    pub fn init(self: *Writer, stream: Io.net.Stream, io: Io, buffer: []u8, guard: *Guard, conn: *Conn) void {
-        const inner = stream.writer(io, buffer);
-        const original = inner.interface.vtable;
-        self.* = .{ .inner = inner, .guard = guard, .conn = conn, .original = original, .vtable = original.* };
-        self.vtable.drain = drain;
-        self.vtable.sendFile = sendFile;
-        self.inner.interface.vtable = &self.vtable;
-    }
-
-    fn from(w: *Io.Writer) *Writer {
-        const inner: *Io.net.Stream.Writer = @alignCast(@fieldParentPtr("interface", w));
-        return @alignCast(@fieldParentPtr("inner", inner));
-    }
-
-    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
-        const self = from(w);
-        const io = self.inner.io;
-        self.guard.writeBegins(io, self.conn, nowMs(io));
-        defer self.guard.writeEnds(io, self.conn);
-        return self.original.drain(w, data, splat);
-    }
-
-    fn sendFile(w: *Io.Writer, file_reader: *Io.File.Reader, limit: Io.Limit) Io.Writer.FileError!usize {
-        const self = from(w);
-        const io = self.inner.io;
-        self.guard.writeBegins(io, self.conn, nowMs(io));
-        defer self.guard.writeEnds(io, self.conn);
-        return self.original.sendFile(w, file_reader, limit);
-    }
-};
-
-fn nowMs(io: Io) i64 {
-    return Io.Timestamp.now(io, .awake).toMilliseconds();
-}
-
 const t = std.testing;
 
 var fake_down: [8]u32 = @splat(0);
```

Run: `zig build dev-build -Dmariadb-include=/usr/include/mysql && scripts/conn_test.py`
Expected: `54 passed, 1 failed`: `no log line has the key of a query`. A Debug build logs dusty's `debug` lines, and they hold the URL.

- [ ] **Step 4: Keep the URL out of the logs**

In `src/main.zig`, after `const log = std.log.scoped(.zup);`, and in `src/dev_main.zig`, before `pub fn main`, add:

```zig
/// dusty's debug lines hold the request's URL, and with it `?key=` (web framework spec, section 5).
pub const std_options: std.Options = .{ .log_scope_levels = &.{.{ .scope = .dusty, .level = .info }} };
```

Run: `zig build dev-build -Dmariadb-include=/usr/include/mysql && scripts/conn_test.py`
Expected: `55 passed, 0 failed`.

- [ ] **Step 5: Run every check**

```bash
zig build test -Dmariadb-include=/usr/include/mysql
scripts/smoke.sh
zig build dev-build --release=safe -Dmariadb-include=/usr/include/mysql && scripts/conn_test.py
zig build --release=safe -Dmariadb-include=/usr/include/mysql
ZUP_TEST_MYSQL_IMAGE=mariadb:10.11 scripts/test-db.sh start && zig build test-db -Dmariadb-include=/usr/include/mysql && scripts/e2e.sh
scripts/test-db.sh stop
zig build test-image -Dmariadb-include=/usr/include/mysql
scripts/test-mail.sh start && zig build test-mail -Dmariadb-include=/usr/include/mysql && scripts/test-mail.sh verify
scripts/test-mail.sh stop
scripts/test-captcha.sh start && zig build test-captcha -Dmariadb-include=/usr/include/mysql
scripts/test-captcha.sh stop
zig fmt --check src build.zig build.zig.zon
```

Expected: unit tests exit 0; smoke `86 passed, 0 failed`; conn_test `55 passed, 0 failed`; e2e `196 passed, 0 failed`; test-db, test-image, test-mail and test-captcha exit 0; fmt prints nothing.

- [ ] **Step 6: Commit**

```bash
git add src/server.zig src/main.zig src/dev_main.zig src/conn_guard.zig scripts/conn_test.py
git commit -m "feat: serve HTTP with dusty" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 5: Documents, and the container image

**Files:**
- Modify: `README.md`, `docs/ops.md`, `docs/docker.md`, `docs/superpowers/specs/2026-12-18-zup-core-design.md`, `docs/superpowers/specs/2026-12-18-zup-web-ui-2a-design.md`

**Interfaces:**
- Consumes: the finished behaviour of Tasks 2 to 4 (spec section 6).

- [ ] **Step 1: `README.md`**

Under `## ソースからビルドする`, after the bullet that starts `- libjpeg(libjpeg-turbo)`, add:

```markdown
- Zig のパッケージ [dusty](https://github.com/lalinsky/dusty) v0.6.0(HTTP サーバー)。初回の `zig build` が取得し、`build.zig.zon` のハッシュで検証します(取得にはネットワークが要ります)。MIT の著作権表示は `THIRD_PARTY_LICENSES` にあります。
```

- [ ] **Step 2: `docs/ops.md`**

Under `## ビルドと依存`, after the bullet that starts `- libjpeg(libjpeg-turbo)` and its sub-bullets, add:

```markdown
- HTTP サーバーは Zig のパッケージ dusty v0.6.0(解析は llhttp)。初回の `zig build` が取得し、`build.zig.zon` のハッシュで検証する(取得にはネットワークが要る)。
```

At the end of the bullet list of `## 接続の守り`, add:

```markdown
- リクエストのヘッダは 16 KiB・100 個まで(超えると 431)、クエリのパラメータは 32 個まで(超えると 400)。`Host` のない HTTP/1.1 のリクエストと、`Host` が複数あるリクエストは 400。前段の死活監視などで手書きのリクエストを送るときは、`Host` を付ける。
```

- [ ] **Step 3: `docs/docker.md`**

Under `## ビルドと起動`, after the bullet that starts `- ベースイメージ`, add:

```markdown
- ビルド段の `zig build` は、HTTP サーバーの dusty を GitHub から取得する(`build.zig.zon` のハッシュで検証する)。実行段には、著作権表示を `/usr/share/doc/zup/THIRD_PARTY_LICENSES` に入れる。
```

- [ ] **Step 4: Point the older specs at the new one**

In `2026-12-18-zup-core-design.md`, at the end of the bullet `- **HTTP 層の方針(2026-12-18 検証済み)**`, add:

```markdown
 **2026-12-26 改訂: HTTP サーバーは dusty に置き換えた(`2026-12-26-zup-web-framework-design.md`)。上の `std.http.Server` の記述は、当時のもの。**
```

In `2026-12-18-zup-web-ui-2a-design.md`, at the end of the line `- Web フレームワーク、テンプレートエンジンの導入` (section 1) and at the end of the bullet `- **Web フレームワーク(Tokamak、Jetzig/Zmpl など)**` (section 16), add:

```markdown
(2026-12-26 改訂: `2026-12-26-zup-web-framework-design.md` で導入する)
```

- [ ] **Step 5: Build and check the image**

The build downloads Zig, Debian packages and dusty inside Docker.

Run: `scripts/docker-smoke.sh`
Expected: it ends with `0 failed`.

Run: `docker build -q -t zup:notices . | xargs -I{} docker run --rm --entrypoint head {} -n 1 /usr/share/doc/zup/THIRD_PARTY_LICENSES; docker rmi zup:notices`
Expected: the first line is `dusty v0.6.0 (https://github.com/lalinsky/dusty), linked into zup.`

- [ ] **Step 6: Commit**

```bash
git add README.md docs/ops.md docs/docker.md docs/superpowers/specs
git commit -m "docs: describe the move to dusty" -m "Co-Authored-By: Claude Code <noreply@anthropic.com>"
```
