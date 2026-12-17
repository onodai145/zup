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
