#!/usr/bin/env python3
"""A stand-in for the siteverify endpoint of a captcha provider. For tests only: it listens on
127.0.0.1 and answers by the `response` (the token) of the POST.

    fake-siteverify.py PORT

  good       {"success": true}
  bad        {"success": false, "error-codes": ["invalid-input-response"]}
  echo       a refusal that carries the raw request body, to see what was sent
  slow       the good answer after 8 seconds (longer than the client waits)
  huge       a good answer of 100 KB
  redirect   302 to this very address
  html       200 with a page that is not JSON
  error500   500
  other      as bad

A `secret` other than `test-secret` is refused with invalid-input-secret.
"""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

SECRET = "test-secret"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body, content_type="application/json", headers=()):
        data = body.encode() if isinstance(body, str) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode("ascii", "replace")
        form = {k: v[0] for k, v in parse_qs(raw, keep_blank_values=True).items()}
        token = form.get("response", "")
        if form.get("secret") != SECRET:
            return self.reply(200, {"success": False, "error-codes": ["invalid-input-secret"]})
        if token == "good":
            return self.reply(200, {"success": True, "hostname": "files.example.com"})
        if token == "echo":
            return self.reply(200, {"success": False, "error-codes": ["echo"], "raw": raw})
        if token == "slow":
            time.sleep(8)
            return self.reply(200, {"success": True})
        if token == "huge":
            return self.reply(200, {"success": True, "pad": "A" * 100000})
        if token == "redirect":
            return self.reply(302, "", headers=[("Location", self.path)])
        if token == "html":
            return self.reply(200, "<html>not json</html>", "text/html")
        if token == "error500":
            return self.reply(500, "oops", "text/plain")
        return self.reply(200, {"success": False, "error-codes": ["invalid-input-response"]})


ThreadingHTTPServer.daemon_threads = True
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
