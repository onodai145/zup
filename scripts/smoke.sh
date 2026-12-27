#!/bin/sh
# HTTP-level regression test against the in-memory dev server.
#   zig build dev-build && scripts/smoke.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/lib.sh"
BIN="${ZUP_DEV_BIN:-$HERE/../zig-out/bin/zup-dev}"
PORT=18080
U="http://127.0.0.1:$PORT"
WORK="$(mktemp -d)"
PID=""
cleanup() { [ -n "$PID" ] && kill "$PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

mkdir -p "$WORK/storage"
printf 'hello zup\n' > "$WORK/hello.txt"
head -c 1000000 /dev/zero > "$WORK/atlimit.bin"      # == PER_UPLOAD_LIMIT of the dev server
head -c 999999 /dev/zero > "$WORK/justunder.bin"
head -c 1200000 /dev/zero > "$WORK/big.bin"           # > limit + framing overhead

"$BIN" "$WORK/storage" > "$WORK/server.log" 2>&1 &
PID=$!
wait_for_port "$PORT" || exit 1
H='Host: files.localhost'

R=$(curl -s -m 5 -w ' %{http_code}' -F key=devkey -F "file=@$WORK/hello.txt;filename=hello.txt" "$U/api/upload")
check "upload returns 201" "201" "${R##* }"
BODY="${R% *}"
check_contains "url is on the upload host" '"url":"http://files.localhost:18080/' "$BODY"
check_contains "delete_url is on the app host" '"delete_url":"http://127.0.0.1:18080/u/uploads/' "$BODY"
NAME=$(json_name "$BODY")

R2=$(curl -s -m 5 -F key=devkey -F "file=@$WORK/hello.txt;filename=again.txt" "$U/api/upload")
check "same content returns the same name" "$NAME" "$(json_name "$R2")"

check "bad key" '["invalid_api_key"] 401' "$(curl -s -m 5 -w ' %{http_code}' -F key=wrong -F "file=@$WORK/hello.txt" "$U/api/upload")"
check "no key" '["missing_api_key"] 401' "$(curl -s -m 5 -w ' %{http_code}' -F "file=@$WORK/hello.txt" "$U/api/upload")"
check "no file" "[\"You didn't supply a file to upload.\"] 400" "$(curl -s -m 5 -w ' %{http_code}' -F key=devkey "$U/api/upload")"
check "not multipart" "[\"You didn't supply a file to upload.\"] 400" "$(curl -s -m 5 -w ' %{http_code}' -d x=1 "$U/api/upload")"
check "key in query string" "201" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -F "file=@$WORK/hello.txt;filename=q.md" "$U/api/upload?key=devkey")"
check "chunked upload" "201" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H 'Transfer-Encoding: chunked' -F key=devkey -F "file=@$WORK/hello.txt;filename=c.txt" "$U/api/upload")"
check "malformed multipart" "400" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H 'Content-Type: multipart/form-data; boundary=ZZ' --data-binary "$(printf -- '--ZZ\r\nbroken')" "$U/api/upload")"

check "size == limit is refused" "413" "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -F key=devkey -F "file=@$WORK/atlimit.bin" "$U/api/upload")"
check "size == limit - 1 is accepted" "201" "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -F key=devkey -F "file=@$WORK/justunder.bin;filename=j.bin" "$U/api/upload")"
check "body far over the limit" "413" "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -F key=devkey -F "file=@$WORK/big.bin" "$U/api/upload")"
check_contains "413 message names the limit" "max upload size of 1 MB" "$(curl -s -m 10 -F key=devkey -F "file=@$WORK/big.bin" "$U/api/upload")"

# Keep-alive desync regression: bytes after the closing multipart boundary (inside
# Content-Length) must never be parsed as a second request. Each case sends one upload
# followed by `epilogue` filler bytes and a smuggled GET; the server must answer exactly
# ONE response and close. (needs bash for /dev/tcp)
desync_case() { # label epilogue_bytes
  {
    printf -- '--XB\r\nContent-Disposition: form-data; name="key"\r\n\r\ndevkey\r\n'
    printf -- '--XB\r\nContent-Disposition: form-data; name="file"; filename="ka.txt"\r\n\r\nka-data\r\n--XB--\r\n'
    [ "$2" -gt 0 ] && head -c "$2" /dev/zero | tr '\0' 'A' && printf '\r\n'
    printf 'GET /nonexistent HTTP/1.1\r\nHost: files.localhost\r\n\r\n'
  } > "$WORK/desync.body"
  {
    printf 'POST /api/upload HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nContent-Type: multipart/form-data; boundary=XB\r\nContent-Length: %s\r\n\r\n' "$PORT" "$(wc -c < "$WORK/desync.body" | tr -d ' ')"
    cat "$WORK/desync.body"
  } > "$WORK/desync.req"
  timeout 10 bash -c 'exec 3<>/dev/tcp/127.0.0.1/$1; cat "$2" >&3; timeout 4 cat <&3' _ "$PORT" "$WORK/desync.req" > "$WORK/desync.resp" 2>/dev/null
  RC=$?
  # 124 = the client had to give up waiting; any other status means the server ended the
  # connection (an RST because of the unread epilogue is fine, the response still arrived).
  check "desync ($1): connection closed by the server (no hang)" "closed" "$([ "$RC" -ne 124 ] && echo closed || echo hung)"
  check "desync ($1): exactly one response" "1" "$(grep -c -a '^HTTP/1.1 ' "$WORK/desync.resp")"
  check_contains "desync ($1): upload response says 201" "HTTP/1.1 201" "$(head -c 200 "$WORK/desync.resp")"
  check_contains "desync ($1): 201 carries connection: close" "connection: close" "$(head -c 400 "$WORK/desync.resp" | tr -d '\r' | tr 'A-Z' 'a-z')"
}
if command -v bash >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
  desync_case "smuggled request right after the closing boundary" 0
  desync_case "40000 byte epilogue then smuggled request" 40000
else
  echo "skip - desync regression test needs bash and timeout"
fi

check "download body" "hello zup" "$(curl -s -m 5 -H "$H" "$U/$NAME")"
HEADERS=$(curl -s -m 5 -D - -o /dev/null -H "$H" "$U/$NAME" | tr -d '\r')
check_contains "content-disposition keeps the latest original name" 'content-disposition: inline; filename="c.txt"' "$HEADERS"
check_contains "nosniff" "x-content-type-options: nosniff" "$HEADERS"
check_contains "text is served as text/plain" "content-type: text/plain" "$HEADERS"
check "range" "llo 206" "$(curl -s -m 5 -w ' %{http_code}' -H "$H" -H 'Range: bytes=2-4' "$U/$NAME")"
check "unsatisfiable range" "416" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" -H 'Range: bytes=999-' "$U/$NAME")"
check_contains "HEAD announces the length" "content-length: 10" "$(curl -s -m 5 -I -H "$H" "$U/$NAME" | tr -d '\r')"
check "wrong host" "404" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H 'Host: app.localhost' "$U/$NAME")"
check "path traversal" "404" "$(curl -s -m 5 --path-as-is -o /dev/null -w '%{http_code}' -H "$H" "$U/../etc/passwd")"
check "encoded slash" "404" "$(curl -s -m 5 --path-as-is -o /dev/null -w '%{http_code}' -H "$H" "$U/a%2f..%2fb.txt")"
check "unknown name" "404" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$U/nope.png")"

# ---- web UI (spec 2a): sign in as dev@example.com / devpass ----------------------------------
JAR="$WORK/jar"
hdrs() { curl -s -m 5 -D - -o /dev/null -H "$H" "$@" | tr -d '\r'; }
token_of() { sed -n 's/.*name="csrf" value="\([^"]*\)".*/\1/p' | head -1; }
LOGIN_PAGE=$(curl -s -m 5 -c "$JAR" -H "$H" "$U/login")
check_contains "login page has a form" '<form method="post" action="/login">' "$LOGIN_PAGE"
TOKEN=$(printf '%s' "$LOGIN_PAGE" | token_of)
check "the csrf token is 43 characters" "43" "${#TOKEN}"
LH=$(hdrs "$U/login")
check_contains "login page: CSP" "content-security-policy: default-src 'none'" "$LH"
check_contains "login page: nosniff" "x-content-type-options: nosniff" "$LH"
check_contains "login page: not cached" "cache-control: no-store" "$LH"
# "no-referrer" would make browsers send "Origin: null" with the form, which is refused.
check_contains "login page: the form may send its Origin" "referrer-policy: same-origin" "$LH"
check_contains "the login page sets a cookie for its form" "set-cookie: zup_login=" "$LH"
check_contains "the form cookie is HttpOnly and SameSite" "; HttpOnly; SameSite=Lax" "$LH"
check "no cookie, no account page" "303 /login" "$(curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" "$U/" | sed 's|http://[^/]*||')"

WRONG=$(curl -s -m 5 -b "$JAR" -c "$JAR" -o /dev/null -w '%{http_code}' -H "$H" --data-urlencode "csrf=$TOKEN" --data-urlencode "email=dev@example.com" --data-urlencode "password=nope" "$U/login")
check "wrong password" "401" "$WRONG"
check "no token" "403" "$(curl -s -m 5 -b "$JAR" -o /dev/null -w '%{http_code}' -H "$H" --data-urlencode "email=dev@example.com" --data-urlencode "password=devpass" "$U/login")"
check "foreign origin" "403" "$(curl -s -m 5 -b "$JAR" -o /dev/null -w '%{http_code}' -H "$H" -H 'Origin: https://evil.example' --data-urlencode "csrf=$TOKEN" --data-urlencode "email=dev@example.com" --data-urlencode "password=devpass" "$U/login")"
check "body over 8 KiB" "413" "$(head -c 9000 /dev/zero | tr '\0' 'a' | curl -s -m 5 -b "$JAR" -o /dev/null -w '%{http_code}' -H "$H" --data-binary @- "$U/login")"
check "GET /logout" "405" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$U/logout")"

SIGNIN=$(curl -s -m 5 -b "$JAR" -c "$JAR" -D - -o /dev/null -H "$H" --data-urlencode "csrf=$TOKEN" --data-urlencode "email=dev@example.com" --data-urlencode "password=devpass" "$U/login" | tr -d '\r')
check_contains "sign in redirects to the account page" "location: /" "$SIGNIN"
check_contains "sign in sets a new session cookie" "set-cookie: zup_session=" "$SIGNIN"
ACCOUNT=$(curl -s -m 5 -b "$JAR" -H "$H" "$U/")
check_contains "account page greets the user" "Welcome to uPste, dev." "$ACCOUNT"
check_contains "account page shows the API key" 'id="apikey" class="apikey" type="text" readonly value="devkey"' "$ACCOUNT"
check "no inline script in the account page" "0" "$(printf '%s' "$ACCOUNT" | grep -c -E '<script[^>]*>[^<]' )"
SESSION=$(sed -n 's/.*zup_session\t//p' "$JAR" | head -1)
check "the session id was taken from the cookie jar" "43" "${#SESSION}"
check "the cookie alone is a session" "200" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" -H "Cookie: zup_session=$SESSION" "$U/")"
check "the same cookie twice is no session" "303" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" -H "Cookie: zup_session=$SESSION; zup_session=$SESSION" "$U/")"
check "HEAD works" "200" "$(curl -s -m 5 -I -o /dev/null -w '%{http_code}' -H "$H" -b "$JAR" "$U/")"

A1=$(hdrs "$U/assets/app.css")
check_contains "asset is served" "HTTP/1.1 200" "$A1"
check_contains "asset type" "content-type: text/css" "$A1"
ETAG=$(printf '%s' "$A1" | sed -n 's/^etag: //Ip')
check "asset revalidation" "304" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" -H "If-None-Match: $ETAG" "$U/assets/app.css")"
check "unknown asset" "404" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$U/assets/nope.css")"
check "upload.js is there" "200" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$U/assets/upload.js")"

ACCOUNT_TOKEN=$(printf '%s' "$ACCOUNT" | token_of)
check "logout without the token is refused" "403" "$(curl -s -m 5 -b "$JAR" -o /dev/null -w '%{http_code}' -H "$H" -X POST "$U/logout")"
check "still signed in" "200" "$(curl -s -m 5 -b "$JAR" -o /dev/null -w '%{http_code}' -H "$H" "$U/")"
OUT=$(curl -s -m 5 -b "$JAR" -c "$JAR" -D - -o /dev/null -H "$H" --data-urlencode "csrf=$ACCOUNT_TOKEN" "$U/logout" | tr -d '\r')
check_contains "logout redirects to the login page" "location: /login?msg=loggedout" "$OUT"
check "the session is gone" "303" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" -H "Cookie: zup_session=$SESSION" "$U/")"
check_contains "logged-out notice" "You have been logged out." "$(curl -s -m 5 -H "$H" "$U/login?msg=loggedout")"
check "the upload API still answers next to the UI" "201" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -F key=devkey -F "file=@$WORK/hello.txt;filename=after-ui.txt" "$U/api/upload")"

# An Expect value other than 100-continue gets an answer (417), on every route.
expect_code() { curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$@"; }
check "unknown Expect: a UI page" "417" "$(expect_code -H 'Expect: foo' "$U/login")"
check "unknown Expect: a served file" "417" "$(expect_code -H 'Expect: foo' "$U/$NAME")"
check "unknown Expect: no such route" "417" "$(expect_code -H 'Expect: foo' "$U/")"
check "unknown Expect: the upload API" "417" "$(expect_code -H 'Expect: foo' -F key=devkey -F "file=@$WORK/hello.txt" "$U/api/upload")"
check "100-continue is matched without regard to case" "201" "$(expect_code -H 'Expect: 100-Continue' -F key=devkey -F "file=@$WORK/hello.txt;filename=case.txt" "$U/api/upload")"

# A client may split its cookies over several Cookie lines: they are one list.
curl -s -m 5 -c "$WORK/jar2" -o "$WORK/login2.html" -H "$H" "$U/login"
curl -s -m 5 -b "$WORK/jar2" -c "$WORK/jar2" -o /dev/null -H "$H" --data-urlencode "csrf=$(token_of < "$WORK/login2.html")" --data-urlencode "email=dev@example.com" --data-urlencode "password=devpass" "$U/login"
SESSION2=$(sed -n 's/.*zup_session\t//p' "$WORK/jar2" | head -1)
check "a session on the second Cookie line is seen" "200" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" -H 'Cookie: a=1' -H "Cookie: zup_session=$SESSION2" "$U/")"
check "the same cookie on two lines is no session" "303" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" -H "Cookie: zup_session=$SESSION2" -H "Cookie: zup_session=$SESSION2" "$U/")"

# A flood of login pages from elsewhere cancels nobody's open form (spec section 17).
curl -s -m 5 -c "$WORK/jar3" -o "$WORK/login3.html" -H "$H" "$U/login"
check "4200 more login pages are served" "4200" "$(curl -s -m 60 -o /dev/null -w '\n%{http_code}\n' -H "$H" "$U/login?n=[1-4200]" | grep -c '^200$')"
check "the form opened before them still signs in" "303" "$(curl -s -m 5 -b "$WORK/jar3" -o /dev/null -w '%{http_code}' -H "$H" --data-urlencode "csrf=$(token_of < "$WORK/login3.html")" --data-urlencode "email=dev@example.com" --data-urlencode "password=devpass" "$U/login")"
STALE=$(printf 'A%.0s' $(seq 43))
check "a stale session cookie is dropped and the form cookie set, in one answer" "2" "$(hdrs -H "Cookie: zup_session=$STALE" "$U/login" | grep -c '^set-cookie: ')"

# Served files are sandboxed by zup itself (spec 2a, section 18), except PDF, video and audio.
up() { printf '%s\n' "$1" > "$WORK/up"; curl -s -m 5 -F key=devkey -F "file=@$WORK/up;filename=$1" "$U/api/upload" | sed 's/.*"url":"[^"]*\/\([^"\/]*\)".*/\1/'; }
sandboxed() { hdrs "$@" | grep -c -x 'content-security-policy: sandbox'; }
PAGE=$(up page.html)
check "an uploaded page is sandboxed" "1" "$(sandboxed "$U/$PAGE")"
check "on a range request too" "1" "$(sandboxed -H 'Range: bytes=0-1' "$U/$PAGE")"
check "and on HEAD" "1" "$(sandboxed -I "$U/$PAGE")"
check "so is an image" "1" "$(sandboxed "$U/$(up pic.png)")"
check "a PDF is not sandboxed" "0" "$(sandboxed "$U/$(up doc.pdf)")"
check "nor is a video, whatever the case of its extension" "0" "$(sandboxed "$U/$(up clip.MP4)")"

check "server survived everything" "alive" "$(kill -0 "$PID" 2>/dev/null && echo alive || echo dead)"
check "no error lines in the server log" "0" "$(grep -c -E '^time=[^ ]* level=error |panic' "$WORK/server.log")"
summary
