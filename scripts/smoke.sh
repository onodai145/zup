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

check "server survived everything" "alive" "$(kill -0 "$PID" 2>/dev/null && echo alive || echo dead)"
check "no error lines in the server log" "0" "$(grep -c -E '\(err\)|panic' "$WORK/server.log")"
summary
