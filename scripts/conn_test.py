#!/usr/bin/env python3
"""Connection guard against the in-memory dev server: zig build dev-build && scripts/conn_test.py"""
import os, shutil, socket, subprocess, sys, tempfile, time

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


def unread_bodies():
    """Bodies zup does not read (issue #28): answered at once, then the connection is closed."""
    host = b"Host: files.localhost\r\n"
    ten = b"Content-Length: 10\r\n\r\n"

    def closes(label, request, status, **kw):
        data, running = exchange(request, **kw)
        ok = (running and data.startswith(b"HTTP/1.1 %d " % status) and data.count(b"HTTP/1.1 ") == 1
              and b"\r\nconnection: close\r\n" in data)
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
        errors = [l for l in srv.output().splitlines() if l.startswith("error")]
        check("cutting a slow client logs no error", not errors, errors[:3])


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


unread_bodies()
timeouts()
caps()
limits()
print(f"{PASS} passed, {FAIL} failed")
sys.exit(1 if FAIL else 0)
