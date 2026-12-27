#!/usr/bin/env python3
"""Connection guard against the in-memory dev server: zig build dev-build && scripts/conn_test.py"""
import os, re, shutil, socket, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
BIN = os.environ.get("ZUP_DEV_BIN", os.path.join(HERE, "..", "zig-out", "bin", "zup-dev"))
ADDR = ("127.0.0.1", 18080)
PASS = FAIL = 0
TIMES = ["HEADER_TIMEOUT=2", "KEEPALIVE_TIMEOUT=3", "IO_TIMEOUT=3", "BODY_TIMEOUT=6"]


def check(name, ok, detail=""):
    global PASS, FAIL
    if ok:
        PASS += 1
        print("ok   -", name)
    else:
        FAIL += 1
        print("FAIL -", name, detail)


class Server:
    def __init__(self, *settings):
        self.settings = list(settings)

    def __enter__(self):
        self.work = tempfile.mkdtemp()
        self.log = open(os.path.join(self.work, "log"), "w+")
        self.p = subprocess.Popen([BIN, self.work] + self.settings, stdout=self.log, stderr=self.log)
        for _ in range(100):
            try:
                socket.create_connection(ADDR, 1).close()
                time.sleep(0.2)
                return self
            except OSError:
                time.sleep(0.1)
        raise SystemExit("server did not start")

    def output(self):
        self.log.seek(0)
        return self.log.read()

    def __exit__(self, *exc):
        self.p.kill()
        self.p.wait()
        self.log.close()
        shutil.rmtree(self.work, ignore_errors=True)


def conn(rcvbuf=None):
    s = socket.socket()
    if rcvbuf:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
    s.settimeout(15)
    s.connect(ADDR)
    return s


def closed_within(s, seconds):
    """Seconds until the server closed the connection, or None."""
    t = time.time()
    s.settimeout(seconds)
    try:
        while s.recv(65536):
            pass
    except socket.timeout:
        return None
    except OSError:
        pass
    return time.time() - t


def trickle_until_closed(s, data, every, limit):
    """Sends one byte per `every` seconds; the seconds until the server closed, or None within `limit`."""
    t = time.time()
    i = 0
    s.settimeout(every)
    while time.time() - t < limit:
        try:
            if i < len(data):
                s.send(data[i:i + 1])
                i += 1
            if not s.recv(65536):
                return time.time() - t
        except socket.timeout:
            pass
        except OSError:
            return time.time() - t
    return None


def read_response(s):
    data = b""
    while b"\r\n\r\n" not in data:
        more = s.recv(65536)
        if not more:
            return 0, {}, b""
        data += more
    head, body = data.split(b"\r\n\r\n", 1)
    lines = head.decode().split("\r\n")
    headers = dict((k.lower(), v.strip()) for k, v in (l.split(":", 1) for l in lines[1:]))
    while len(body) < int(headers.get("content-length", 0)):
        more = s.recv(65536)
        if not more:
            break
        body += more
    return int(lines[0].split()[1]), headers, body


def get(s, path, extra=""):
    s.sendall(f"GET {path} HTTP/1.1\r\nHost: files.localhost\r\n{extra}\r\n".encode())


def upload_bytes(content, key="devkey", name="a.bin"):
    b = b"XbOuNdArY"
    body = (b"--" + b + b'\r\nContent-Disposition: form-data; name="key"\r\n\r\n' + key.encode() + b"\r\n"
            + b"--" + b + b'\r\nContent-Disposition: form-data; name="file"; filename="' + name.encode() + b'"\r\n\r\n'
            + content + b"\r\n--" + b + b"--\r\n")
    head = (f"POST /api/upload HTTP/1.1\r\nHost: files.localhost\r\nContent-Type: multipart/form-data; boundary={b.decode()}\r\n"
            f"Content-Length: {len(body)}\r\n\r\n").encode()
    return head, body


def upload(content, **kw):
    s = conn()
    head, body = upload_bytes(content, **kw)
    try:
        s.sendall(head + body)
    except OSError:
        pass
    r = read_response(s)
    s.close()
    return r


def alive():
    s = conn()
    get(s, "/nothing.txt")
    ok = read_response(s)[0] == 404
    s.close()
    return ok


def limits():
    with Server("UPLOAD_RATE_LIMIT=3", "UPLOAD_FAILURE_LIMIT=0"):
        codes = [upload(b"x%d" % i)[0] for i in range(3)]
        status, headers, body = upload(b"x")
        check("uploads within the rate are accepted", codes == [201] * 3, codes)
        check("the next one is refused", status == 429 and body == b'["Too Many Requests"]', (status, body))
        check("with Retry-After", 1 <= int(headers.get("retry-after", 0)) <= 60, headers)
    with Server("UPLOAD_FAILURE_LIMIT=2"):
        codes = [upload(b"y%d" % i)[0] for i in range(5)]
        check("good uploads do not count as failures", codes == [201] * 5, codes)
        codes = [upload(b"y", key="wrong")[0] for _ in range(2)]
        status = upload(b"y")[0]
        check("after two bad keys even a good one waits", codes == [401, 401] and status == 429, (codes, status))


def exchange(request, shut=True, upload_first=False):
    """What comes back for `request` from a server of its own, and whether that server is still running.
    `shut` closes the sending side, so a declared body ends early."""
    with Server() as srv:
        if upload_first:
            name = upload(b"hello")[2].decode().split('"url":"')[1].split('"')[0].rsplit("/", 1)[1]
            request = request.replace(b"NAME", name.encode())
        s = conn()
        s.sendall(request)
        if shut:
            s.shutdown(socket.SHUT_WR)
        data = b""
        s.settimeout(1.5)
        try:
            while True:
                more = s.recv(65536)
                if not more:
                    break
                data += more
        except OSError:
            pass
        s.close()
        time.sleep(0.2)
        return data, srv.p.poll() is None


def as_client(ip, path="/login"):
    s = conn()
    get(s, path, "X-Forwarded-For: %s\r\n" % ip)
    r = read_response(s)
    s.close()
    return r


def slow_post(ip):
    """A form post whose body never ends."""
    s = conn()
    s.sendall(("POST /login HTTP/1.1\r\nHost: files.localhost\r\nX-Forwarded-For: %s\r\n"
               "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: 100\r\n\r\nemail=a" % ip).encode())
    return s


def unread_get(ip, name):
    """A download of which nothing is read."""
    s = conn(rcvbuf=4096)
    get(s, "/" + name, "X-Forwarded-For: %s\r\n" % ip)
    return s


def clients():
    """One client behind a trusted proxy (spec 2026-12-26-zup-client-request-limit)."""
    me, other = "203.0.113.9", "198.51.100.7"
    settings = ("TRUSTED_PROXIES=127.0.0.0/8", "MAX_REQUESTS_PER_IP=2", "PER_UPLOAD_LIMIT=20")
    with Server(*settings):
        held = [slow_post(me) for _ in range(2)]
        time.sleep(0.5)
        status, headers, body = as_client(me)
        check("behind the proxy, a third request of one client is refused",
              status == 429 and body == b"Too Many Requests\n" and headers.get("retry-after") == "5"
              and headers.get("connection") == "close", (status, headers, body))
        started = time.time()
        third = slow_post(me)
        status = read_response(third)[0]
        check("refused at once, not after its body", status == 429 and time.time() - started < 2,
              (status, time.time() - started))
        third.close()
        check("another client is served", as_client(other)[0] == 200)
        s = conn()
        head, body = upload_bytes(b"x")
        s.sendall(head.replace(b"\r\n\r\n", b"\r\nX-Forwarded-For: 203.0.113.9\r\n\r\n") + body)
        status, _, got = read_response(s)
        check("an upload is refused in the API's form", status == 429 and got == b'["Too Many Requests"]', (status, got))
        s.close()
        for s in held:
            s.close()
        time.sleep(0.5)
        check("and served again once its requests have ended", as_client(me)[0] == 200)
    with Server(*settings):
        idle, codes = [], []
        for _ in range(4):
            s = conn()
            get(s, "/login", "X-Forwarded-For: %s\r\n" % me)
            codes.append(read_response(s)[0])
            idle.append(s)
        check("connections left open after their answer are not counted", codes == [200] * 4, codes)
        for s in idle:
            s.close()
    for label, size in (("large", 8_000_000), ("small", 300_000)):
        with Server(*settings):
            name = upload(os.urandom(size))[2].decode().split('"url":"')[1].split('"')[0].rsplit("/", 1)[1]
            held = [unread_get(me, name) for _ in range(2)]
            time.sleep(1)
            mine, theirs = as_client(me)[0], as_client(other)[0]
            check("%s downloads nobody reads are counted" % label, mine == 429 and theirs == 200, (mine, theirs))
            for s in held:
                s.close()


def unnamed_clients():
    """A proxy that sends no client address makes everyone one client: the log has to say so."""
    for label, line, warnings in (("without", "", 1), ("with", "X-Forwarded-For: 203.0.113.9\r\n", 0)):
        with Server("TRUSTED_PROXIES=127.0.0.0/8", "MAX_REQUESTS_PER_IP=1") as srv:
            held = conn()
            held.sendall(("POST /login HTTP/1.1\r\nHost: files.localhost\r\n" + line
                          + "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: 100\r\n\r\nemail=a").encode())
            time.sleep(0.5)
            codes = []
            for _ in range(2):
                s = conn()
                get(s, "/login", line)
                codes.append(read_response(s)[0])
                s.close()
            time.sleep(0.2)
            n = srv.output().count("no client address in X-Forwarded-For")
            check("refusals %s a client address: %d warning about it" % (label, warnings),
                  codes == [429, 429] and n == warnings, (codes, n))
            held.close()


def threads(pid):
    with open("/proc/%d/status" % pid) as f:
        return next(int(l.split()[1]) for l in f if l.startswith("Threads:"))


def refused_flood():
    """Refused requests whose body is still coming wait a second to be closed: they must not fill the server."""
    me, other = "203.0.113.9", "198.51.100.7"
    for label, path, held in (("429", "/login", 2), ("404", "/nothing.txt", 0)):
        with Server("TRUSTED_PROXIES=127.0.0.0/8", "MAX_REQUESTS_PER_IP=2", "MAX_CONNECTIONS=16") as srv:
            keep = [slow_post(me) for _ in range(held)]
            time.sleep(0.3)
            flood = []
            for _ in range(300):
                try:
                    s = conn()
                    flood.append(s)
                    s.sendall(("POST %s HTTP/1.1\r\nHost: files.localhost\r\nX-Forwarded-For: %s\r\n"
                               "Content-Length: 100\r\n\r\nx" % (path, me)).encode())
                except OSError:
                    pass
                time.sleep(0.005)  # spaced out, so each is accepted and refused before the next arrives
            time.sleep(0.2)
            try:
                status = as_client(other)[0]
            except OSError as e:
                status = str(e)
            check("another client is served while %s refusals wait to be closed" % label, status == 200, status)
            # A refused connection keeps its task until it is closed: the tasks must not outgrow the cap.
            n = threads(srv.p.pid)
            check("%s refusals do not pile up tasks" % label, n < 60, n)
            for s in keep + flood:
                s.close()


def unread_bodies():
    """Bodies zup does not read (issue #28): answered at once, then the connection is closed."""
    host = b"Host: files.localhost\r\n"
    ten = b"Content-Length: 10\r\n\r\n"

    def closes(label, request, status, **kw):
        data, running = exchange(request, **kw)
        ok = (running and data.startswith(b"HTTP/1.1 %d " % status) and data.count(b"HTTP/1.1 ") == 1
              and b"\r\nconnection: close\r\n" in data.lower())
        check(label, ok, (running, data[:200]))

    for method in (b"GET", b"HEAD", b"PUT", b"POST"):
        closes("%s of an unknown file with a body cut short" % method.decode(),
               method + b" /nothing.txt HTTP/1.1\r\n" + host + ten, 404)
    closes("GET of a stored file with a body cut short", b"GET /NAME HTTP/1.1\r\n" + host + ten, 200, upload_first=True)
    closes("a client that never sends the body is answered at once",
           b"GET /nothing.txt HTTP/1.1\r\n" + host + ten, 404, shut=False)
    closes("POST to a UI path on another host, body cut short",
           b"POST /login HTTP/1.1\r\nHost: other.localhost\r\n" + ten, 404)
    inner = b"GET /nothing.txt HTTP/1.1\r\n" + host + b"\r\n"
    closes("an unread body is not taken for the next request",
           b"GET /nothing.txt HTTP/1.1\r\n" + host + b"Content-Length: %d\r\n\r\n" % len(inner) + inner, 404,
           shut=False)

    for label, rest in (("Content-Length", ten), ("chunked", b"Transfer-Encoding: chunked\r\n\r\n5\r\nab"),
                        ("chunked without its end", b"Transfer-Encoding: chunked\r\n\r\n0\r\n")):
        data, running = exchange(b"POST /login HTTP/1.1\r\n" + host + rest)
        check("a form post cut short leaves the server running (%s)" % label, running, data[:200])

    empty = b"POST /nothing.txt HTTP/1.1\r\n" + host + b"Content-Length: 0\r\n\r\n"
    data, running = exchange(empty + empty, shut=False)
    check("an empty body keeps the connection", running and data.count(b"HTTP/1.1 404 ") == 2, (running, data[:300]))


def recv_all(s, seconds=1.5):
    """Everything the server sends until it closes, or until `seconds` pass without anything."""
    data = b""
    s.settimeout(seconds)
    try:
        while True:
            more = s.recv(65536)
            if not more:
                break
            data += more
    except OSError:
        pass
    return data


def ask(request):
    s = conn()
    s.sendall(request)
    data = recv_all(s)
    s.close()
    return data


def http():
    """What the HTTP layer has to keep doing, whichever server library is under it."""
    host = b"Host: files.localhost\r\n"
    close = b"Connection: close\r\n\r\n"
    with Server() as srv:
        data = ask(b"GET /login HTTP/1.1\r\n" + host + b"Cookie: zup_session=stale\r\n" + close)
        cookies = [l for l in data.lower().split(b"\r\n") if l.startswith(b"set-cookie:")]
        check("a stale session at the sign-in page gets two cookies", len(cookies) == 2, data[:600])

        two = ask(b"GET /nothing.txt HTTP/1.1\r\n" + host + b"\r\n" + b"GET /nothing.txt HTTP/1.1\r\n" + host + close)
        check("two pipelined requests get two answers", two.count(b"HTTP/1.1 404 ") == 2, two[:300])

        content = b"0123456789" * 3
        status, _, reply = upload(content, name="r.bin")
        check("upload for the range checks", status == 201, status)
        name = reply.decode().split('"url":"')[1].split('"')[0].rsplit("/", 1)[1].encode()
        line = b" /" + name + b" HTTP/1.1\r\n" + host
        head = ask(b"HEAD" + line + close)
        check("HEAD says the length and sends nothing",
              head.startswith(b"HTTP/1.1 200 ") and b"\r\ncontent-length: 30\r\n" in head.lower() and head.endswith(b"\r\n\r\n"),
              head)
        part = ask(b"GET" + line + b"Range: bytes=10-14\r\n" + close)
        check("a range is a 206 with its bytes",
              part.startswith(b"HTTP/1.1 206 ") and b"\r\ncontent-range: bytes 10-14/30\r\n" in part.lower() and part.endswith(b"\r\n\r\n01234"),
              part)
        past = ask(b"GET" + line + b"Range: bytes=99-\r\n" + close)
        check("a range past the end is a 416",
              past.startswith(b"HTTP/1.1 416 ") and b"\r\ncontent-range: bytes */30\r\n" in past.lower(), past)

        data = ask(b"GET http://other.localhost/login HTTP/1.1\r\n" + host + close)
        check("an absolute-form target naming another host is not served as ours", data.startswith(b"HTTP/1.1 404 "), data[:200])

        data = ask(b"PROPFIND /nothing.txt HTTP/1.1\r\n" + host + b"\r\n")
        check("a method zup does not know is a 400", data.startswith(b"HTTP/1.1 400 "), data[:200])

        # `?key=` is how some clients send the API key: it must be in no log line.
        secret = "s3cr3tK3yInTheQuery"
        ask(f"GET /nothing.txt?key={secret} HTTP/1.1\r\n".encode() + host + close)
        for key in (secret, "devkey"):
            form, body = upload_bytes(b"q")
            data = ask(form.replace(b"/api/upload ", f"/api/upload?key={key} ".encode()) + body)
            check("an upload with the key in the query is answered (%s)" % key, data.startswith(b"HTTP/1.1 "), data[:200])
        form, body = upload_bytes(b"z" * 4000)
        s = conn()
        s.sendall(form.replace(b"/api/upload ", f"/api/upload?key={secret} ".encode()) + body[:100])
        s.close()
        time.sleep(0.5)
        check("a client gone in mid-upload leaves the server running", alive())
        output = srv.output()
        check("no log line has the key of a query", secret not in output and "?key=" not in output, output[-800:])

    with Server("UPLOAD_RATE_LIMIT=1"):
        def from_addresses(*lines):
            form, body = upload_bytes(b"f")
            extra = b"".join(b"\r\nX-Forwarded-For: " + l for l in lines)
            data = ask(form.replace(b"\r\nContent-Type:", extra + b"\r\nContent-Type:") + body)
            return int(data.split(b" ", 2)[1])

        first = from_addresses(b"203.0.113.1", b"203.0.113.2")
        codes = (first, from_addresses(b"203.0.113.2"), from_addresses(b"203.0.113.1"))
        check("two X-Forwarded-For lines are one list, read from the right", codes == (201, 429, 201), codes)


def bounds():
    """Bodies with no Content-Length, or less than it says: bounded and never half used."""
    host = b"Host: files.localhost\r\n"
    chunked = b"Transfer-Encoding: chunked\r\n\r\n"

    def chunks(data):
        return b"%x\r\n" % len(data) + data + b"\r\n0\r\n\r\n"

    with Server(*TIMES, "PER_UPLOAD_LIMIT=1", "UPLOAD_FAILURE_LIMIT=0") as srv:
        form, body = upload_bytes(b"c" * 2_000_000)
        head = form.split(b"Content-Length:")[0] + chunked
        s = conn()
        try:
            s.sendall(head + chunks(body))
        except OSError:
            pass
        data = recv_all(s)
        s.close()
        check("a chunked upload over the limit is refused", data.startswith(b"HTTP/1.1 400 "), data[:200])
        stored = [f for _, _, files in os.walk(os.path.join(srv.work, "uploads")) for f in files]
        check("and nothing of it is stored", not stored, stored)

        # The file's own limit does not see bytes outside the file: only the limit on the whole body does.
        _, body = upload_bytes(b"c")
        junk = b'--XbOuNdArY\r\nContent-Disposition: form-data; name="junk"\r\n\r\n' + b"j" * 2_000_000 + b"\r\n"
        s = conn()
        try:
            s.sendall(head + chunks(junk + body))
        except OSError:
            pass
        data = recv_all(s)
        s.close()
        check("a chunked upload over the limit outside its file is refused", data.startswith(b"HTTP/1.1 400 "), data[:200])
        stored = [f for _, _, files in os.walk(os.path.join(srv.work, "uploads")) for f in files]
        check("and nothing of that one is stored", not stored, stored)

        login = b"POST /login HTTP/1.1\r\n" + host + b"Content-Type: application/x-www-form-urlencoded\r\n"
        data = ask(login + chunked + chunks(b"email=" + b"a" * 100_000))
        check("a chunked form over the limit is a 413", data.startswith(b"HTTP/1.1 413 "), data[:200])

        s = conn()
        s.sendall(login + b"Content-Length: 100\r\n\r\nemail=a")
        s.shutdown(socket.SHUT_WR)
        data = recv_all(s)
        s.close()
        check("a form cut short is a 400, not acted on", data.startswith(b"HTTP/1.1 400 "), data[:200])

        s = conn()
        s.sendall(login + b"Content-Length: 100\r\n\r\n")
        took = closed_within(s, 9)
        check("a stalled form body is cut", took is not None and took <= 5, took)
        check("and the server still answers", alive())


def timeouts():
    with Server(*TIMES, "PER_UPLOAD_LIMIT=20") as srv:
        took = closed_within(conn(), 8)
        check("a silent connection is closed", took is not None and 1.0 <= took <= 5, took)

        took = trickle_until_closed(conn(), b"GET / HTTP/1.1\r\nHost: a\r\nX: " + b"y" * 60, 0.3, 10)
        check("a trickled header is cut", took is not None and 1.0 <= took <= 5, took)

        s = conn()
        statuses = []
        for _ in range(2):
            get(s, "/nothing.txt")
            statuses.append(read_response(s)[0])
            time.sleep(1.5)
        took = closed_within(s, 8)
        check("keep-alive serves a second request", statuses == [404, 404], statuses)
        check("then the idle connection is closed", took is not None and took <= 4, took)

        head, _ = upload_bytes(b"x" * 1000)
        s = conn()
        s.sendall(head)
        took = closed_within(s, 9)
        check("a stalled body is cut", took is not None and took <= 5, took)

        s = conn()
        s.sendall(head)
        took = trickle_until_closed(s, b"-" * 30, 1.0, 14)
        check("an endlessly trickled body is cut by the total", took is not None and 5 <= took <= 9, took)

        head, body = upload_bytes(b"s" * 5000, name="slow.bin")
        s = conn()
        s.sendall(head)
        step = len(body) // 8 + 1
        for i in range(0, len(body), step):
            time.sleep(0.5)
            s.sendall(body[i:i + step])
        status = read_response(s)[0]
        check("a slow but steady upload is kept", status == 201, status)

        big = os.urandom(16_000_000)
        status, _, reply = upload(big, name="big.bin")
        check("big upload", status == 201, status)
        name = reply.decode().split('"url":"')[1].split('"')[0].rsplit("/", 1)[1]

        s = conn(rcvbuf=64 * 1024)
        get(s, "/" + name)
        got = b""
        t = time.time()
        while time.time() - t < 10:
            got += s.recv(65536)
            time.sleep(0.25)
        while len(got.split(b"\r\n\r\n", 1)[-1]) < len(big):
            more = s.recv(1 << 20)
            if not more:
                break
            got += more
        check("slow download completes", got.split(b"\r\n\r\n", 1)[-1] == big, len(got))
        s.close()

        s = conn(rcvbuf=64 * 1024)
        get(s, "/" + name)
        time.sleep(8)
        n = 0
        try:
            while True:
                more = s.recv(1 << 20)
                if not more:
                    break
                n += len(more)
        except OSError:
            pass
        check("a client that does not read is cut", n < len(big), n)
        s.close()
        check("server still answers and logged no panic", alive() and "panic" not in srv.output(), srv.output()[-500:])
        errors = [l for l in srv.output().splitlines() if " level=error " in l]
        check("cutting a slow client logs no error", not errors, errors[:3])
        # The download's own line: the uploads cut above have theirs.
        cut_lines = [l for l in srv.output().splitlines()
                     if " scope=access " in l and " method=GET path=/%s " % name in l and " error=" in l]
        check("a cut download has one access line with the error", len(cut_lines) == 1, cut_lines[:3])


def caps():
    with Server("MAX_CONNECTIONS_PER_IP=3", "TRUSTED_PROXIES=") as srv:
        held = [conn() for _ in range(3)]
        time.sleep(0.2)
        took = closed_within(conn(), 3)
        check("the fourth connection of one source is closed", took is not None and took < 2, took)
        check("per-source cap logs TRUSTED_PROXIES", "TRUSTED_PROXIES" in srv.output(), srv.output())
        for s in held:
            s.close()
        time.sleep(0.3)
        check("closed connections free their places", alive())

    with Server("MAX_CONNECTIONS_PER_IP=3") as srv:
        held = [conn() for _ in range(10)]
        time.sleep(0.2)
        check("a trusted proxy has no per-source cap", alive())
        for s in held:
            s.close()

    with Server("MAX_CONNECTIONS=3") as srv:
        held = []
        for _ in range(3):
            s = conn()
            get(s, "/nothing.txt")
            read_response(s)
            held.append(s)
            time.sleep(0.1)
        check("idle keep-alive is evicted when full", alive())
        took = closed_within(held[0], 2)
        check("the longest idle one went", took is not None, took)
        for s in held:
            s.close()
        time.sleep(0.3)

        busy = [conn() for _ in range(3)]
        time.sleep(0.2)
        took = closed_within(conn(), 3)
        check("with nobody idle the new one is closed", took is not None and took < 2, took)
        for s in busy:
            s.close()


def refused_lines(srv, pattern=""):
    return [l for l in srv.output().splitlines() if re.search(r" scope=access refused=" + pattern, l)]


def refusals():
    """The lines for what is turned away before the handlers (spec 2026-12-27-zup-refused-log)."""
    host = b"Host: files.localhost\r\n"
    peer = r" peer=127\.0\.0\.1"
    with Server(*TIMES) as srv:
        ask(b"NOT A REQUEST\r\n\r\n")
        ask(b"GET /login?key=s3cr3tK3y HTTP/1.1\r\n" + host + b"Bad Header\r\n\r\n")
        ask(b"GET /nothing.txt HTTP/1.1\r\n" + host + b"Expect: nothing\r\n\r\n")
        s = conn()
        s.sendall(b"GET / HTTP/1.1\r\nHos")
        s.close()
        s = conn()
        s.sendall(b"GET / HTTP/1.1\r\nHos")
        closed_within(s, 8)
        closed_within(conn(), 8)
        s = conn()
        get(s, "/nothing.txt")
        read_response(s)
        s.close()
        time.sleep(2.5)  # the watchdog's lines wait up to a second to be written
        for label, pattern, want in (
                ("two malformed heads", "invalid" + peer + " status=400$", 2),
                ("an unknown Expect", "invalid" + peer + " status=417$", 1),
                ("a head the client gave up", "incomplete" + peer + "$", 1),
                ("a head that never ended", "header_timeout" + peer + "$", 1),
                ("a silent connection", "no_data_timeout" + peer + "$", 1),
                ("and nothing else", "", 6)):
            got = refused_lines(srv, pattern)
            check("refused: " + label, len(got) == want, (got, srv.output()[-800:]))
        check("refused: no key in any line", "s3cr3tK3y" not in srv.output(), srv.output()[-800:])

    with Server("MAX_CONNECTIONS_PER_IP=3", "TRUSTED_PROXIES=") as srv:
        time.sleep(0.2)
        held = [conn() for _ in range(3)]
        time.sleep(0.2)
        closed_within(conn(), 3)
        time.sleep(2.5)  # a line waits up to a second to be written
        got = refused_lines(srv, "max_connections_per_ip" + peer + "$")
        check("refused: over the cap of a source", len(got) == 1, refused_lines(srv))
        for s in held:
            s.close()

    with Server("MAX_CONNECTIONS=3") as srv:
        time.sleep(0.2)
        held = []
        for _ in range(3):
            s = conn()
            get(s, "/nothing.txt")
            read_response(s)
            held.append(s)
            time.sleep(0.1)
        alive()
        time.sleep(2.5)
        check("refused: an idle connection evicted", len(refused_lines(srv, "evicted" + peer + "$")) == 1, refused_lines(srv))
        for s in held:
            s.close()
        time.sleep(0.3)
        busy = [conn() for _ in range(3)]
        time.sleep(0.2)
        closed_within(conn(), 3)
        time.sleep(2.5)
        got = refused_lines(srv, "max_connections" + peer + "$")
        check("refused: over the total cap", len(got) == 1, refused_lines(srv))
        for s in busy:
            s.close()

    with Server(*TIMES) as srv:
        held = [conn() for _ in range(40)]
        time.sleep(6)  # the timeout, the watchdog's second and the writer's
        got = refused_lines(srv, "no_data_timeout")
        check("refused: ten lines for forty timeouts", len(got) == 10, len(got))
        time.sleep(62)
        got = refused_lines(srv, "no_data_timeout suppressed=30$")
        check("refused: then the count of the rest", len(got) == 1, refused_lines(srv)[-3:])
        for s in held:
            s.close()

    with Server("ACCESS_LOG=false") as srv:
        ask(b"NOT A REQUEST\r\n\r\n")
        time.sleep(2.5)  # long enough for a line to have been written
        check("refused: ACCESS_LOG=false writes none", " scope=access " not in srv.output(), srv.output()[-500:])


unread_bodies()
http()
bounds()
timeouts()
caps()
limits()
clients()
refused_flood()
unnamed_clients()
refusals()
print(f"{PASS} passed, {FAIL} failed")
sys.exit(1 if FAIL else 0)
