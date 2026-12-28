#!/bin/sh
# End-to-end test of the production binary against the throwaway MySQL.
#   scripts/test-db.sh start
#   zig build --release=safe && scripts/e2e.sh   (the production build mode; needs libmariadb and its
#                                                  auth plugins, see docs/ops.md)
set -u
# The checks read the log: pin its form, whatever the caller's environment says. The JSON and the
# ACCESS_LOG=false instances set their own.
export LOG_FORMAT=logfmt ACCESS_LOG=true
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/lib.sh"
BIN="${ZUP_BIN:-$HERE/../zig-out/bin/zup}"
PORT=18080
U="http://127.0.0.1:$PORT"
WORK="$(mktemp -d)"
ST="$WORK/storage"
PID=""
EXTRA_PID=""
CAPTCHA_PID=""
cleanup() { [ -n "$PID" ] && kill "$PID" 2>/dev/null; [ -n "$EXTRA_PID" ] && kill "$EXTRA_PID" 2>/dev/null; [ -n "$CAPTCHA_PID" ] && kill "$CAPTCHA_PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
sql() { "$HERE/test-db.sh" sql "$1" 2>&1 | grep -v 'Using a password'; }
md5() { printf '%s' "$1" | md5sum | cut -d' ' -f1; }
H='Host: files.localhost'

mkdir -p "$ST"
# A hash as PHP writes it (`password_hash('correct horse', PASSWORD_BCRYPT, ['cost' => 4])`, PHP 8.5).
PWHASH='$2y$04$t2ineQWtS3RL9.YJ9fJvmOkL3GTuc8zsTNqKjttx9pHTaQzvJ4tt2'
sql "DELETE FROM uploads; DELETE FROM users;
INSERT INTO users (id,name,email,apikey,password,admin,enabled,banned,confirmed) VALUES
 (1,'me','me@example.com','E2EKEY','$PWHASH',1,1,0,1),
 (2,'bad','b@example.com','BADKEY','$PWHASH',0,1,1,1),
 (3,'wait','w@example.com','WAITKEY','$PWHASH',0,0,0,1),
 (4,'web','web@example.com','WEBKEY','$PWHASH',0,1,0,1);" >/dev/null

# Rows and files as the PHP application would have left them.
mkdir -p "$ST/uploads/$(md5 1)/$(md5 o)" "$ST/uploads/$(md5 2)/$(md5 b)"
printf 'legacy file\n' > "$ST/uploads/$(md5 1)/$(md5 o)/old.txt"
printf 'banned\n' > "$ST/uploads/$(md5 2)/$(md5 b)/ban.txt"
sql "INSERT INTO uploads (user_id,hash,name,size,original_name,created_at,updated_at,original_hash,views) VALUES
 (1,'h','old.txt',12,'legacy.txt','2016-01-01 00:00:00','2016-01-01 00:00:00','legacyhash',5);
INSERT INTO uploads (user_id,hash,name,size,original_name,original_hash) VALUES (2,'h','ban.txt',7,'ban.txt','bh');" >/dev/null

env DB_CONNECTION=mysql DB_HOST=127.0.0.1 DB_PORT=13306 DB_DATABASE=upste DB_USERNAME=zup DB_PASSWORD=zup-test-pw \
    UPLOAD_URL="http://files.localhost:$PORT" STORAGE_PATH="$ST" LISTEN="127.0.0.1:$PORT" PER_UPLOAD_LIMIT=1 \
    UPLOAD_RATE_LIMIT=0 UPLOAD_FAILURE_LIMIT=0 \
    LOGIN_RATE_LIMIT=1000 \
    "$BIN" > "$WORK/server.log" 2>&1 &
PID=$!
wait_for_port "$PORT" || { cat "$WORK/server.log"; exit 1; }

check "legacy file from the PHP layout is served" "legacy file" "$(curl -s -m 5 -H "$H" "$U/old.txt")"
check "legacy original_name becomes the download name" 'content-disposition: inline; filename="legacy.txt"' \
  "$(curl -s -m 5 -D - -o /dev/null -H "$H" "$U/old.txt" | tr -d '\r' | grep -i '^content-disposition')"
check "banned owner's file is hidden" "404" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$U/ban.txt")"

head -c 700000 /dev/urandom > "$WORK/rand.bin"
R=$(curl -s -m 10 -w ' %{http_code}' -F key=E2EKEY -F "file=@$WORK/rand.bin;filename=rand.bin" "$U/api/upload")
check "upload" "201" "${R##* }"
NAME=$(json_name "${R% *}")
check "binary roundtrip is identical" "same" "$(curl -s -m 10 -H "$H" "$U/$NAME" | cmp -s - "$WORK/rand.bin" && echo same || echo different)"
tail -c +1001 "$WORK/rand.bin" | head -c 1000 > "$WORK/slice"
check "range slice is identical" "same" "$(curl -s -m 10 -H "$H" -H 'Range: bytes=1000-1999' "$U/$NAME" | cmp -s - "$WORK/slice" && echo same || echo different)"

check "file is stored under the md5 layout" "yes" "$([ -f "$ST/uploads/$(md5 1)/$(md5 "$(printf '%s' "$NAME" | cut -c1)")/$NAME" ] && echo yes || echo no)"
check "temp dir is empty" "0" "$(ls "$ST/tmp" 2>/dev/null | wc -l | tr -d ' ')"
check "hash columns agree" "1" "$(sql "SELECT hash = original_hash FROM uploads WHERE name = '$NAME'" | tail -1)"
check "size column" "700000" "$(sql "SELECT size FROM uploads WHERE name = '$NAME'" | tail -1)"
check "created_at is a UTC timestamp" "1" "$(sql "SELECT created_at REGEXP '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\$' FROM uploads WHERE name = '$NAME'" | tail -1)"

check "banned user cannot upload" '["user_banned"] 401' "$(curl -s -m 5 -w ' %{http_code}' -F key=BADKEY -F "file=@$WORK/rand.bin" "$U/api/upload")"
check "unapproved user cannot upload" '["account_not_approved"] 401' "$(curl -s -m 5 -w ' %{http_code}' -F key=WAITKEY -F "file=@$WORK/rand.bin" "$U/api/upload")"

before=$(sql "SELECT views FROM uploads WHERE name='old.txt'" | tail -1)
for i in 1 2 3; do curl -s -m 5 -o /dev/null -H "$H" -H 'X-Forwarded-For: 9.9.9.9' "$U/old.txt"; done
after=$(sql "SELECT views FROM uploads WHERE name='old.txt'" | tail -1)
check "three views from one IP count once" "1" "$((after - before))"

printf 'x' > "$WORK/one"
curl -s -m 5 -o /dev/null -F key=E2EKEY -F "file=@$WORK/one;filename=日本語.txt" "$U/api/upload"
# E697A5 E69CAC E8AA9E = 日本語 in UTF-8
check "utf-8 file name is stored as sent" "E697A5E69CACE8AA9E2E747874" "$(sql "SELECT HEX(original_name) FROM uploads WHERE original_name LIKE '%.txt' AND size = 1" | tail -1)"
printf 'y' > "$WORK/two"
check "invalid utf-8 file name is a 400" '["The file you'"'"'re trying to upload isn'"'"'t a valid form upload."] 400' \
  "$(curl -s -m 5 -w ' %{http_code}' -F key=E2EKEY -F "file=@$WORK/two;filename=$(printf 'bad\377.txt')" "$U/api/upload")"

# 4-byte characters: the tables are utf8 (3 bytes), so the name is stored with U+FFFD instead of a 500.
printf 'em' > "$WORK/emoji"
R=$(curl -s -m 5 -w ' %{http_code}' -F key=E2EKEY -F "file=@$WORK/emoji;filename=$(printf 'a\360\237\230\200b.txt')" "$U/api/upload")
check "emoji file name is accepted" "201" "${R##* }"
# 61 EFBFBD 62 2E747874 = "a", U+FFFD, "b", ".txt"
check "emoji is stored as U+FFFD" "61EFBFBD622E747874" "$(sql "SELECT HEX(original_name) FROM uploads WHERE name = '$(json_name "${R% *}")'" | tail -1)"

# Orphan row (file removed behind zup's back): the same content is uploaded as new, not handed out dead.
rm -f "$ST/uploads/$(md5 1)/$(md5 "$(printf '%s' "$NAME" | cut -c1)")/$NAME"
R=$(curl -s -m 10 -w ' %{http_code}' -F key=E2EKEY -F "file=@$WORK/rand.bin;filename=rand.bin" "$U/api/upload")
check "re-upload after the file vanished is a 201" "201" "${R##* }"
NAME2=$(json_name "${R% *}")
check "orphan row is not reused" "different" "$([ "$NAME2" != "$NAME" ] && echo different || echo same)"
check "the new url serves the content" "same" "$(curl -s -m 10 -H "$H" "$U/$NAME2" | cmp -s - "$WORK/rand.bin" && echo same || echo different)"

# Metadata removal (spec 3a): the fixtures carry fake camera, GPS, comment and author data.
FIX="$HERE/../src/image/testdata"
hex_of() { od -An -tx1 | tr -d ' \n'; }
R=$(curl -s -m 10 -w ' %{http_code}' -F key=E2EKEY -F "file=@$FIX/exif-gps.jpg;filename=photo.jpg" "$U/api/upload")
check "JPEG with EXIF: upload" "201" "${R##* }"
PHOTO=$(json_name "${R% *}")
curl -s -m 10 -H "$H" "$U/$PHOTO" -o "$WORK/photo.out"
check "JPEG: camera name and comment are gone" "0" "$(grep -c -a -e 'zup-test-camera' -e 'secret comment' "$WORK/photo.out")"
check "JPEG: only the Orientation is kept (one EXIF block)" "1" "$(grep -a -o 'Exif' "$WORK/photo.out" | wc -l | tr -d ' ')"
check "JPEG: still starts with SOI and ends with EOI" "ffd8ffd9" "$(head -c 2 "$WORK/photo.out" | hex_of)$(tail -c 2 "$WORK/photo.out" | hex_of)"
check "JPEG: smaller than what was sent" "smaller" "$([ "$(wc -c < "$WORK/photo.out")" -lt "$(wc -c < "$FIX/exif-gps.jpg")" ] && echo smaller || echo not)"
check "JPEG: size column is the stored size" "$(wc -c < "$WORK/photo.out" | tr -d ' ')" "$(sql "SELECT size FROM uploads WHERE name = '$PHOTO'" | tail -1)"
check "JPEG: hash column is the stored file's SHA-1" "$(sha1sum < "$WORK/photo.out" | cut -d' ' -f1)" "$(sql "SELECT hash FROM uploads WHERE name = '$PHOTO'" | tail -1)"
check "JPEG: original_hash is the received file's SHA-1" "$(sha1sum < "$FIX/exif-gps.jpg" | cut -d' ' -f1)" "$(sql "SELECT original_hash FROM uploads WHERE name = '$PHOTO'" | tail -1)"
R=$(curl -s -m 10 -w ' %{http_code}' -F key=E2EKEY -F "file=@$FIX/exif-gps.jpg;filename=photo.jpg" "$U/api/upload")
check "the same photo again gives the same name" "$PHOTO" "$(json_name "${R% *}")"

R=$(curl -s -m 10 -w ' %{http_code}' -F key=E2EKEY -F "file=@$FIX/text-exif.png;filename=pic.png" "$U/api/upload")
check "PNG with text chunks: upload" "201" "${R##* }"
PIC=$(json_name "${R% *}")
curl -s -m 10 -H "$H" "$U/$PIC" -o "$WORK/pic.out"
check "PNG: text chunks are gone" "0" "$(grep -c -a -e 'tEXt' -e 'secret comment' -e 'zup-test-author' -e 'zup-test-camera' "$WORK/pic.out")"
check "PNG: only the Orientation is kept (one eXIf chunk)" "1" "$(grep -a -o 'eXIf' "$WORK/pic.out" | wc -l | tr -d ' ')"
check "PNG: signature and IEND are intact" "89504e470d0a1a0a49454e44ae426082" "$(head -c 8 "$WORK/pic.out" | hex_of)$(tail -c 8 "$WORK/pic.out" | hex_of)"

printf '\377\330\377\341\000\040cut short' > "$WORK/broken.jpg"
check "a JPEG that cannot be read is a 400" '["The file you'"'"'re trying to upload isn'"'"'t a valid image."] 400' \
  "$(curl -s -m 5 -w ' %{http_code}' -F key=E2EKEY -F "file=@$WORK/broken.jpg;filename=broken.jpg" "$U/api/upload")"
check "nothing of it is left in tmp/" "0" "$(find "$ST/tmp" -type f 2>/dev/null | wc -l | tr -d ' ')"

# Client address (spec docker-design 4.2): who counts as a distinct viewer depends on TRUSTED_PROXIES.
start_extra() { # port, then VAR=value pairs for the extra instance
  p="$1"; shift
  env DB_CONNECTION=mysql DB_HOST=127.0.0.1 DB_PORT=13306 DB_DATABASE=upste DB_USERNAME=zup DB_PASSWORD=zup-test-pw \
      UPLOAD_URL="http://files.localhost:$p" STORAGE_PATH="$ST" LISTEN="127.0.0.1:$p" PER_UPLOAD_LIMIT=1 UPLOAD_RATE_LIMIT=0 UPLOAD_FAILURE_LIMIT=0 "$@" \
      ${EXTRA_PREFIX:-} "$BIN" > "$WORK/server-$p.log" 2>&1 &
  EXTRA_PID=$!
  wait_for_port "$p" || { cat "$WORK/server-$p.log"; exit 1; }
}
stop_extra() { kill "$EXTRA_PID" 2>/dev/null; wait "$EXTRA_PID" 2>/dev/null; EXTRA_PID=""; }
views() { sql "SELECT views FROM uploads WHERE name='old.txt'" | tail -1; }
# view_delta port header-name value1 value2 value3: three requests, each with another header value
view_delta() {
  b=$(views)
  for v in "$3" "$4" "$5"; do curl -s -m 5 -o /dev/null -H "$H" -H "$2: $v" "http://127.0.0.1:$1/old.txt"; done
  a=$(views)
  echo $((a - b))
}
# The image worker (3a spec, section 5): zup checks it on start, as the very process that serves.
check "thumbnails: the image worker passes its start-up check" "1" "$(grep -c 'thumbnails are on (2 image workers)' "$WORK/server.log")"
check "thumbnails: no image worker is left running" "0" "$(pgrep -c -f 'image-worker' || true)"
start_extra 18090 THUMBNAILS=false THUMBNAIL_WORKERS=3
check "THUMBNAILS=false: no worker is started, and the log says why" "1" "$(grep -c 'thumbnail: disabled: THUMBNAILS is false' "$WORK/server-18090.log")"
stop_extra
start_extra 18091 THUMBNAIL_WORKERS=3
check "THUMBNAIL_WORKERS=3 is used" "1" "$(grep -c 'thumbnails are on (3 image workers)' "$WORK/server-18091.log")"
stop_extra
# A worker that cannot confine itself (the hard address-space limit is below the 768 MiB it asks for, but high enough for zup itself): the
# check fails, thumbnails are off, and the server still serves.
EXTRA_PREFIX="prlimit --as=700000000" start_extra 18092
check "a worker that cannot be confined: thumbnails are off, and the log says on which picture" "1" "$(grep -c 'thumbnail: disabled: the image worker failed its check on a jpeg picture: exit' "$WORK/server-18092.log")"
check "a worker that cannot be confined: the server still serves" "200" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "http://127.0.0.1:18092/old.txt")"
stop_extra

check "default (loopback trusted): three clients behind the proxy count three times" "3" "$(view_delta "$PORT" X-Forwarded-For 9.8.0.1 9.8.0.2 9.8.0.3)"
# Two X-Forwarded-For lines are one list: the client is the right-most untrusted element (loopback is trusted here).
b=$(views)
for v in 9.8.4.1 9.8.4.2 9.8.4.3; do curl -s -m 5 -o /dev/null -H "$H" -H "X-Forwarded-For: $v" -H "X-Forwarded-For: 127.0.0.1" "$U/old.txt"; done
check "default: a header split over two lines is read as one list" "3" "$(($(views) - b))"
# X-Forwarded-Proto only counts from a trusted peer (it decides the scheme of delete_url).
echo hello > "$WORK/proto.txt"
check "trusted peer: X-Forwarded-Proto https is used" "https" "$(curl -s -m 5 -H 'X-Forwarded-Proto: https' -F key=E2EKEY -F "file=@$WORK/proto.txt" "$U/api/upload" | sed 's/.*"delete_url":"\([a-z]*\):.*/\1/')"
start_extra 18081 TRUSTED_PROXIES=10.255.255.255/32
check "peer not trusted: forged X-Forwarded-For does not create extra viewers" "1" "$(view_delta 18081 X-Forwarded-For 9.8.1.1 9.8.1.2 9.8.1.3)"
check "peer not trusted: X-Forwarded-Proto is ignored" "http" "$(curl -s -m 5 -H 'X-Forwarded-Proto: https' -F key=E2EKEY -F "file=@$WORK/proto.txt" "http://127.0.0.1:18081/api/upload" | sed 's/.*"delete_url":"\([a-z]*\):.*/\1/')"
check "peer not trusted: ignored forwarding headers are warned about, once" "1" "$(grep -c 'not in TRUSTED_PROXIES' "$WORK/server-18081.log")"
check "peer trusted: no such warning" "0" "$(grep -c 'not in TRUSTED_PROXIES' "$WORK/server.log")"
stop_extra
start_extra 18093 UPLOAD_RATE_LIMIT=1
curl -s -m 5 -o /dev/null -F key=E2EKEY -F "file=@$WORK/proto.txt" "http://127.0.0.1:18093/api/upload"
check "production binary: the upload limit answers 429" "429" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -F key=E2EKEY -F "file=@$WORK/proto.txt" "http://127.0.0.1:18093/api/upload")"
stop_extra
start_extra 18082 TRUSTED_PROXIES=127.0.0.0/8 CLIENT_IP_HEADER=CF-Connecting-IP
check "CLIENT_IP_HEADER: three CF-Connecting-IP values count three times" "3" "$(view_delta 18082 CF-Connecting-IP 9.8.2.1 9.8.2.2 9.8.2.3)"
check "CLIENT_IP_HEADER: X-Forwarded-For is ignored then" "1" "$(view_delta 18082 X-Forwarded-For 9.8.3.1 9.8.3.2 9.8.3.3)"
stop_extra
start_extra 18083 LISTEN=0.0.0.0:18083
check "non-loopback LISTEN starts" "yes" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "http://127.0.0.1:18083/old.txt" | grep -q 200 && echo yes || echo no)"
check "non-loopback LISTEN is warned about" "1" "$(grep -c 'non-loopback' "$WORK/server-18083.log")"
stop_extra
# One client behind the proxy (client request limit spec): MAX_REQUESTS_PER_IP reaches the guard.
start_extra 18095 MAX_REQUESTS_PER_IP=1
python3 -c 'import socket, time
s = socket.create_connection(("127.0.0.1", 18095))
s.sendall(b"POST /login HTTP/1.1\r\nHost: files.localhost:18095\r\nX-Forwarded-For: 203.0.113.9\r\nContent-Length: 100\r\n\r\nx")
time.sleep(5)' &
SLOW_PID=$!
sleep 1
limited() { curl -s -m 5 -o /dev/null -w '%{http_code}' -H 'Host: files.localhost:18095' -H "X-Forwarded-For: $1" http://127.0.0.1:18095/login; }
check "one client behind the proxy: a second request in flight is refused" "429" "$(limited 203.0.113.9)"
check "one client behind the proxy: another client is served" "200" "$(limited 198.51.100.7)"
wait "$SLOW_PID"
sleep 1
check "one client behind the proxy: served again once its request has ended" "200" "$(limited 203.0.113.9)"
stop_extra
# LISTEN is checked before the database is touched; the message proves it was LISTEN that stopped the start
# (without DB settings a start would fail anyway).
check "a name instead of an IP in LISTEN is refused for that reason" "1" "$(env DB_CONNECTION=mysql DB_DATABASE=upste DB_USERNAME=zup STORAGE_PATH="$ST" LISTEN=example.com:18084 "$BIN" 2>&1 | grep -c 'LISTEN must be an IP address')"

# ---- web UI (spec 2a) ----------------------------------------------------------------------------
JAR="$WORK/ui-jar"
hdrs() { curl -s -m 5 -D - -o /dev/null -H "$H" "$@" | tr -d '\r'; }
# ui_login jar email password [port [path prefix]] -> prints "<status> <location>"; the jar keeps the cookies
ui_login() {
  rm -f "$1"
  tk=$(curl -s -m 5 -c "$1" -H "$H" "http://127.0.0.1:${4:-$PORT}${5:-}/login" | token_of)
  curl -s -m 5 -b "$1" -c "$1" -o "$WORK/ui-body" -w '%{http_code} %{redirect_url}' -H "$H" \
    --data-urlencode "csrf=$tk" --data-urlencode "email=$2" --data-urlencode "password=$3" "http://127.0.0.1:${4:-$PORT}${5:-}/login" | sed 's|http://[^/]*||'
}
check "PHP-made hash: sign in" "303 /" "$(ui_login "$JAR" web@example.com 'correct horse')"
check_contains "account page shows the stored API key" 'value="WEBKEY"' "$(curl -s -m 5 -b "$JAR" -H "$H" "$U/")"
check "the cost-4 hash was upgraded to the configured cost 10 (PHP prefix kept)" '$2y$10$' "$(sql "SELECT LEFT(password, 7) FROM users WHERE id = 4" | tail -1)"
check "the upgrade stamps updated_at" "1" "$(sql "SELECT updated_at IS NOT NULL FROM users WHERE id = 4" | tail -1)"
check "the other users were not touched" '$2y$04$' "$(sql "SELECT LEFT(password, 7) FROM users WHERE id = 1" | tail -1)"
if command -v php >/dev/null 2>&1; then
  check "PHP password_verify accepts the hash zup wrote" "ok" "$(php -r 'echo password_verify("correct horse", $argv[1]) ? "ok" : "bad";' -- "$(sql "SELECT password FROM users WHERE id = 4" | tail -1)")"
else
  echo "skip - PHP is not installed: cannot cross-check the hash zup wrote"
fi
check "signing in again with the upgraded hash" "303 /" "$(ui_login "$WORK/ui-jar2" web@example.com 'correct horse')"
check "wrong password" "401 " "$(ui_login "$WORK/ui-jar3" web@example.com 'Correct horse')"
check "unknown email gives the same answer" "401 " "$(ui_login "$WORK/ui-jar3" nobody@example.com 'correct horse')"
check "banned user, right password" "403 " "$(ui_login "$WORK/ui-jar3" b@example.com 'correct horse')"
check_contains "banned user is told" "You have been banned." "$(cat "$WORK/ui-body")"
check "unapproved user, right password" "403 " "$(ui_login "$WORK/ui-jar3" w@example.com 'correct horse')"
check_contains "unapproved user is told" "has not been approved yet" "$(cat "$WORK/ui-body")"
check "banned user, wrong password is not told" "401 " "$(ui_login "$WORK/ui-jar3" b@example.com 'nope')"
check "UI: a sign-in from another origin" "403" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" -H 'Origin: https://evil.example' -H 'X-Forwarded-For: 9.6.6.6' --data-urlencode csrf=x "$U/login")"
check "UI: ... is logged with its reason" "1" "$(grep -c ' event=login_failed reason=origin ip=9\.6\.6\.6$' "$WORK/server.log")"

# Rate limit: 5 failures per (email, address) per minute, then 429 with Retry-After.
for i in 1 2 3 4 5; do ui_login "$WORK/ui-jar3" throttle@example.com bad >/dev/null; done
check "sixth attempt is a 429" "429 " "$(ui_login "$WORK/ui-jar3" throttle@example.com bad)"
check_contains "429 carries Retry-After" "retry-after: " "$(tk=$(curl -s -m 5 -c "$WORK/ui-jar3" -H "$H" "$U/login" | token_of); curl -s -m 5 -D - -o /dev/null -b "$WORK/ui-jar3" -H "$H" --data-urlencode "csrf=$tk" --data-urlencode "email=throttle@example.com" --data-urlencode "password=bad" "$U/login" | tr -d '\r')"
check "another email is not affected" "401 " "$(ui_login "$WORK/ui-jar3" other-throttle@example.com bad)"

# The owner's own views are not counted (spec 2a, section 11); anybody else's are.
printf 'owner view test' > "$WORK/own.txt"
OWN=$(json_name "$(curl -s -m 5 -F key=WEBKEY -F "file=@$WORK/own.txt;filename=own.txt" "$U/api/upload")")
own_views() { sql "SELECT views FROM uploads WHERE name='$OWN'" | tail -1; }
ui_login "$JAR" web@example.com 'correct horse' >/dev/null
b=$(own_views)
for ip in 9.7.0.1 9.7.0.2 9.7.0.3; do curl -s -m 5 -o /dev/null -b "$JAR" -H "$H" -H "X-Forwarded-For: $ip" "$U/$OWN"; done
check "three views by the signed-in owner count nothing" "0" "$(($(own_views) - b))"
ui_login "$WORK/ui-jar-me" me@example.com 'correct horse' >/dev/null
b=$(own_views)
for ip in 9.7.1.1 9.7.1.2 9.7.1.3; do curl -s -m 5 -o /dev/null -b "$WORK/ui-jar-me" -H "$H" -H "X-Forwarded-For: $ip" "$U/$OWN"; done
check "a signed-in user who is not the owner counts" "3" "$(($(own_views) - b))"
b=$(own_views)
for ip in 9.7.2.1 9.7.2.2 9.7.2.3; do curl -s -m 5 -o /dev/null -H "$H" -H "X-Forwarded-For: $ip" "$U/$OWN"; done
check "anonymous visitors count" "3" "$(($(own_views) - b))"
SES=$(sed -n 's/.*zup_session\t//p' "$JAR" | head -1)
b=$(own_views)
curl -s -m 5 -o /dev/null -H "$H" -H "X-Forwarded-For: 9.7.3.1" -H "Cookie: zup_session=$SES; zup_session=$SES" "$U/$OWN"
check "a doubled cookie is no session: the view counts" "1" "$(($(own_views) - b))"
curl -s -m 5 -o /dev/null -b "$JAR" -c "$JAR" -H "$H" --data-urlencode "csrf=$(curl -s -m 5 -b "$JAR" -H "$H" "$U/" | token_of)" "$U/logout"
b=$(own_views)
curl -s -m 5 -o /dev/null -b "$JAR" -H "$H" -H "X-Forwarded-For: 9.7.4.1" -H "Cookie: zup_session=$SES" "$U/$OWN"
check "after logout the owner counts again" "1" "$(($(own_views) - b))"

# One source may post the sign-in form only so often (spec 2a, section 6, step 4).
start_extra 18086 LOGIN_RATE_LIMIT=2
check "source limit: the first post is answered" "401 " "$(ui_login "$WORK/ui-jar-l" l1@example.com bad 18086)"
check "source limit: so is the second" "401 " "$(ui_login "$WORK/ui-jar-l" l2@example.com bad 18086)"
check "source limit: the third is refused, right password or not" "429 " "$(ui_login "$WORK/ui-jar-l" web@example.com 'correct horse' 18086)"
stop_extra

# Cookie flags follow the trust in the proxy; the prefix moves the UI.
check_contains "trusted proxy, https: the cookie is Secure" "; Secure" "$(hdrs -H 'X-Forwarded-Proto: https' "$U/login")"
# Over https the cookie is "__Host-"; curl's jar is not used (the test connection itself is http).
https() { curl -s -m 5 -D - -o "$WORK/https.body" -H "$H" -H 'X-Forwarded-Proto: https' "$@" | tr -d '\r'; }
cookie_of() { sed -n 's/^set-cookie: \([^;]*\).*/\1/Ip' | head -1; }
SC=$(https "$U/login" | cookie_of)
check_contains "https: the form cookie has the __Host- prefix" "__Host-zup_login=" "$SC"
SC2=$(https -H "Cookie: zup_session=planted; zup_login=planted; $SC" --data-urlencode "csrf=$(token_of < "$WORK/https.body")" --data-urlencode "email=web@example.com" --data-urlencode "password=correct horse" "$U/login" | cookie_of)
check_contains "https: signing in gives a __Host- cookie" "__Host-zup_session=" "$SC2"
check_contains "https: a planted plain cookie does not lock the user out" "HTTP/1.1 200" "$(https -H "Cookie: zup_session=planted; $SC2" "$U/")"
# A flood of login pages from elsewhere cancels nobody's open form (spec section 17).
curl -s -m 5 -c "$WORK/ui-jar-f" -o "$WORK/flood.html" -H "$H" "$U/login"
check "4200 more login pages are served" "4200" "$(curl -s -m 60 -o /dev/null -w '\n%{http_code}\n' -H "$H" "$U/login?n=[1-4200]" | grep -c '^200$')"
check "the form opened before them still signs in" "303" "$(curl -s -m 5 -b "$WORK/ui-jar-f" -o /dev/null -w '%{http_code}' -H "$H" --data-urlencode "csrf=$(token_of < "$WORK/flood.html")" --data-urlencode "email=web@example.com" --data-urlencode "password=correct horse" "$U/login")"
check "plain http: no Secure" "0" "$(hdrs "$U/login" | grep -c '; Secure')"
start_extra 18081 TRUSTED_PROXIES=10.255.255.255/32
check "untrusted peer: a forged X-Forwarded-Proto does not make the cookie Secure" "0" "$(hdrs -H 'X-Forwarded-Proto: https' "http://127.0.0.1:18081/login" | grep -c '; Secure')"
stop_extra
start_extra 18085 UI_BASE_PATH=/z
check "prefix: the login page is under it" "200" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "http://127.0.0.1:18085/z/login")"
check "prefix: the bare prefix redirects" "301 /z/" "$(curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" "http://127.0.0.1:18085/z" | sed 's|http://[^/]*||')"
check "prefix: the root login is not the UI" "404" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "http://127.0.0.1:18085/login")"
check "prefix: sign in lands under the prefix" "303 /z/" "$(ui_login "$WORK/ui-jar-z" web@example.com 'correct horse' 18085 /z)"
check_contains "prefix: the account page links stay under it" 'action="/z/logout"' "$(curl -s -m 5 -b "$WORK/ui-jar-z" -H "$H" "http://127.0.0.1:18085/z/")"
check "prefix: another Host is not served the UI (single domain only)" "404" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H 'Host: other.example' "http://127.0.0.1:18085/z/login")"
check "prefix: files and the API are where they were" "200" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "http://127.0.0.1:18085/old.txt")"
stop_extra
check "a bad UI_BASE_PATH is refused" "1" "$(env DB_CONNECTION=mysql DB_DATABASE=upste DB_USERNAME=zup STORAGE_PATH="$ST" UI_BASE_PATH=/a/b "$BIN" 2>&1 | grep -c 'invalid configuration: InvalidSetting')"

# ---- web UI stage 2b -----------------------------------------------------------------------------
B="$WORK/b-jar"
ui_login "$B" web@example.com 'correct horse' >/dev/null
page() { curl -s -m 5 -b "$B" -H "$H" "$U$1"; }
code() { curl -s -m 5 -o /dev/null -w '%{http_code}' -b "$B" -H "$H" "$U$1"; }
public() { curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$U/$1"; }
# upost path [curl args...] -> "<status> <location>" of a form post with the session's token
upost() {
  p="$1"; shift
  curl -s -m 10 -b "$B" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" --data-urlencode "csrf=$(page / | token_of)" "$@" "$U$p" | sed 's|http://[^/]*||'
}
sql "DELETE FROM uploads WHERE user_id = 4;" >/dev/null
up() { printf '%s' "$2" > "$WORK/$1"; json_name "$(curl -s -m 5 -F key=WEBKEY -F "file=@$WORK/$1" "$U/api/upload")"; }
P1=$(up one.png one); P2=$(up two.txt two); P3=$(up three.txt three)
dir_of() { echo "$(md5 4)/$(md5 "$(printf '%s' "$1" | cut -c1)")"; }
mkdir -p "$ST/thumbnails/$(dir_of "$P3")"; : > "$ST/thumbnails/$(dir_of "$P3")/$P3"
views_of() { sql "SELECT views FROM uploads WHERE name='$1'" | tail -1; }

LIST=$(page /u/uploads)
check_contains "list: shows the original name" "one.png" "$LIST"
check_contains "list: a picture is the thumbnail of the upload, from the same origin" "src=\"/u/uploads/$(sql "SELECT id FROM uploads WHERE name='$P1'" | tail -1)/thumbnail\"" "$LIST"
check_contains "list: usage in the header" "Uploads: 3 (11 B)" "$LIST"
S=$(page '/u/uploads?q=ONE&ext=PNG&max=1&from=1970-01-01')
check_contains "search: counts the matches" "Matching uploads: 1." "$S"
check_contains "search: lists the match" "one.png" "$S"
check "search: leaves the others out" "0" "$(printf '%s' "$S" | grep -c 'two\.txt')"
# The day the database stored (UTC, and the zone is still the default here).
TODAY=$(sql "SELECT DATE(created_at) FROM uploads WHERE name='$P1'" | tail -1)
# Counted on that day in the database: the three uploads may lie on both sides of midnight.
N=$(sql "SELECT COUNT(*) FROM uploads WHERE user_id = 4 AND DATE(created_at) = '$TODAY'" | tail -1)
[ "$N" = 1 ] && FILES="1 file" || FILES="$N files"
CAL=$(page "/u/uploads/calendar?month=${TODAY%-*}")
check_contains "calendar: today links to the search of today" "href=\"/u/uploads?from=$TODAY&amp;to=$TODAY\"" "$CAL"
check_contains "calendar: counts today's uploads" ">$FILES<" "$CAL"
check_contains "calendar: a picture waits for the script" "data-src=\"/u/uploads/$(sql "SELECT id FROM uploads WHERE name='$P1'" | tail -1)/thumbnail\"" "$CAL"
check "calendar: the script is served" "200" "$(code /assets/calendar.js)"
b=$(views_of "$P1")
curl -s -m 5 -o /dev/null -b "$B" -H "$H" -H 'X-Forwarded-For: 198.51.100.1' "$U/$P1"
check "list: the owner's image load is not a view" "$b" "$(views_of "$P1")"

# ---- thumbnails (3a spec, section 4) ----------------------------------------------------------------
FIX="$HERE/../src/image/testdata"
id_of() { sql "SELECT id FROM uploads WHERE name='$1'" | tail -1; }
# thumb ID -> "<status> <content-type> <cache-control>"; the body is left in $WORK/th.body
thumb() {
  s=$(curl -s -m 20 -b "$B" -H "$H" -D "$WORK/th.head" -o "$WORK/th.body" -w '%{http_code}' "$U/u/uploads/$1/thumbnail")
  echo "$s $(sed -n 's/^content-type: *//Ip' "$WORK/th.head" | tr -d '\r') $(sed -n 's/^cache-control: *//Ip' "$WORK/th.head" | tr -d '\r')"
}
# where ID goes when there is no thumbnail: "<status> <path>"
thumb_to() { curl -s -m 20 -b "$B" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" "$U/u/uploads/$1/thumbnail" | sed 's|http://[^/]*||'; }
upf() { json_name "$(curl -s -m 5 -F key=WEBKEY -F "file=@$1" "$U/api/upload")"; }
TJ=$(upf "$FIX/selftest.jpg"); TP=$(upf "$FIX/selftest.png"); TG=$(upf "$FIX/selftest.gif"); TC=$(upf "$FIX/cmyk.jpg")
check "thumbnail: a JPEG is answered with a JPEG, cached privately" "200 image/jpeg private, max-age=3600" "$(thumb "$(id_of "$TJ")")"
check "thumbnail: ... which is JPEG data" "ffd8ff" "$(head -c 3 "$WORK/th.body" | hex_of)"
check "thumbnail: ... and stored under thumbnails/" "yes" "$([ -s "$ST/thumbnails/$(dir_of "$TJ")/$TJ" ] && echo yes || echo no)"
printf '\377\330\377MARK' > "$ST/thumbnails/$(dir_of "$TJ")/$TJ"
thumb "$(id_of "$TJ")" >/dev/null
check "thumbnail: the second request is the stored file, not a new one" "ffd8ff4d41524b" "$(head -c 7 "$WORK/th.body" | hex_of)"
check "thumbnail: a PNG is answered with a PNG" "200 image/png private, max-age=3600" "$(thumb "$(id_of "$TP")")"
check "thumbnail: ... which is PNG data" "89504e47" "$(head -c 4 "$WORK/th.body" | hex_of)"
check "thumbnail: a GIF is answered with a PNG (its first frame)" "200 image/png private, max-age=3600" "$(thumb "$(id_of "$TG")")"
check "thumbnail: a picture the worker refuses is the file itself" "302 /$TC" "$(thumb_to "$(id_of "$TC")")"
check "thumbnail: ... and asking again does not start the worker again" "302 /$TC" "$(thumb_to "$(id_of "$TC")")"
check "thumbnail: ... one warning for the two requests" "1" "$(grep -c "thumbnail: worker failed for user 4 image $(id_of "$TC"):" "$WORK/server.log")"
check "thumbnail: a file that is not a picture is the file itself, no worker" "302 /$P1" "$(thumb_to "$(id_of "$P1")")"
check "thumbnail: ... and no warning" "0" "$(grep -c "thumbnail: worker failed for user 4 image $(id_of "$P1"):" "$WORK/server.log")"
check "thumbnail: someone else's upload is a 404" "404" "$(code "/u/uploads/$(id_of old.txt)/thumbnail")"
check "thumbnail: a number nobody has is a 404" "404" "$(code /u/uploads/99999999/thumbnail)"
check "thumbnail: not a number is a 404" "404" "$(code /u/uploads/x/thumbnail)"
check "thumbnail: a post is a 405" "405" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -b "$B" -H "$H" -d x=1 "$U/u/uploads/$(id_of "$TJ")/thumbnail")"
check "thumbnail: no session, no thumbnail" "303" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$U/u/uploads/$(id_of "$TJ")/thumbnail")"
check "thumbnail: no image worker is left running" "0" "$(pgrep -c -f 'image-worker' || true)"

check "preferences: saved" "303 /u/preferences?done=saved" "$(upost /u/preferences --data-urlencode timezone=Asia/Tokyo --data-urlencode pagination-items=4)"
check "preferences: saved again" "303 /u/preferences?done=saved" "$(upost /u/preferences --data-urlencode timezone=Asia/Tokyo --data-urlencode pagination-items=4)"
check "preferences: still one row" "1" "$(sql "SELECT COUNT(*) FROM preferences WHERE user_id = 4" | tail -1)"
check "preferences: the change is logged once, the same save again is not" "1" "$(grep -c ' event=preferences_changed user=4 ' "$WORK/server.log")"
check_contains "list: dates are in the chosen zone" " JST" "$(page /u/uploads)"

check "delete: GET only asks" "200" "$(code "/u/uploads/$P2/delete")"
check "delete: ... the file is still served" "200" "$(public "$P2")"
check "delete: a POST without the token is refused" "403" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -b "$B" -H "$H" -d x=1 "$U/u/uploads/$P2/delete")"
check "delete: POST" "303 /u/uploads?done=deleted" "$(upost "/u/uploads/$P2/delete")"
check "delete: no longer served" "404" "$(public "$P2")"
check "delete: the file is gone" "no" "$([ -f "$ST/uploads/$(dir_of "$P2")/$P2" ] && echo yes || echo no)"
check "delete: another user's upload is a 404" "404 " "$(upost /u/uploads/old.txt/delete)"
check "delete: ... and still there" "200" "$(public old.txt)"
# A row whose name zup does not open: the row goes, the file cannot be found by it, and that is logged.
sql "INSERT INTO uploads (user_id,hash,name,size,original_name,original_hash) VALUES (4,'h','bad\\nname.txt',1,'x','xh');" >/dev/null
check "delete all" "303 /u/uploads?done=deleted_all" "$(upost /u/uploads/delete)"
check "delete all: a file left behind is logged, on one line" "1" "$(grep -c -F 'left the file of a deleted upload: user 4, name \"bad\nname.txt\"' "$WORK/server.log")"
check "delete all: no rows left" "0" "$(sql "SELECT COUNT(*) FROM uploads WHERE user_id = 4" | tail -1)"
check "delete all: files and PHP's thumbnail are gone" "0" "$(ls "$ST/uploads/$(dir_of "$P1")/$P1" "$ST/uploads/$(dir_of "$P3")/$P3" "$ST/thumbnails/$(dir_of "$P3")/$P3" 2>/dev/null | wc -l | tr -d ' ')"
check "delete all: others keep theirs" "200" "$(public old.txt)"

check "reset key" "303 /?done=apikey" "$(upost /u/resetkey)"
NEWKEY=$(sql "SELECT apikey FROM users WHERE id = 4" | tail -1)
check "reset key: 64 characters" "64" "${#NEWKEY}"
check "reset key: the old one is refused" '["invalid_api_key"] 401' "$(curl -s -m 5 -w ' %{http_code}' -F key=WEBKEY -F "file=@$WORK/one.png" "$U/api/upload")"

check "resources page" "200" "$(code /u/resources)"
check "FAQ page" "200" "$(code /u/faq)"
check "the /u pages need a session" "303" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$U/u/uploads")"

# The served script, run as a user would, with the API and the files on one host as in production.
page /u/resources/scripts/bash > "$WORK/pstepw"
mkdir -p "$WORK/home/.config"
printf "key='%s'\nlog=false\nclipboard=false\nnotify=false\nbrowser=false\n" "$NEWKEY" > "$WORK/home/.config/pstepw"
printf 'from the script' > "$WORK/script-upload.txt"
OUT=$(HOME="$WORK/home" timeout 20 bash "$WORK/pstepw" "$WORK/script-upload.txt" 2>&1)
check "script: prints exactly one line" "1" "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')"
check_contains "script: the line is the URL of the upload" "http://files.localhost:$PORT/" "$OUT"
check "script: that URL serves the file" "from the script" "$(curl -s -m 5 -H "$H" "$U/${OUT##*/}")"

# curl reads "," and ";" in an unquoted -F file name as a list and options.
run_script() { HOME="$WORK/home" timeout 20 bash "$WORK/pstepw" "$1" 2>&1; }
printf 'comma' > "$WORK/report, final; v2.txt"
OUT=$(run_script "$WORK/report, final; v2.txt")
check "script: a name with , and ; is uploaded" "comma" "$(curl -s -m 5 -H "$H" "$U/${OUT##*/}")"
check "script: ... under its own name" "report, final; v2.txt" "$(sql "SELECT original_name FROM uploads WHERE name='${OUT##*/}'" | tail -1)"
printf 'quote' > "$WORK/say \"hi\" \\ there.txt"
OUT=$(run_script "$WORK/say \"hi\" \\ there.txt")
check "script: a name with a quote and a backslash is uploaded" "quote" "$(curl -s -m 5 -H "$H" "$U/${OUT##*/}")"

# A URL: its query and fragment are not part of the type. wget and curl are stand-ins, so
# nothing is fetched and nothing is written to the real /tmp.
mkdir -p "$WORK/stubs"
cat > "$WORK/stubs/wget" <<EOF
#!/bin/sh
printf '%s\n' "\$*" > "$WORK/wget.args"
EOF
cat > "$WORK/stubs/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$@" > "$WORK/curl.args"
echo '{"url":"http://stub.invalid/x"}'
EOF
chmod +x "$WORK/stubs/wget" "$WORK/stubs/curl"
HOME="$WORK/home" PATH="$WORK/stubs:$PATH" timeout 20 bash "$WORK/pstepw" 'http://example.invalid/x.png?w=1,h=2#a.b' >/dev/null 2>&1
check "script: the URL is fetched whole, into a name from its path" "--quiet http://example.invalid/x.png?w=1,h=2#a.b -O /tmp/url.png" "$(cat "$WORK/wget.args")"
check "script: curl gets that one file, quoted" 'file=@"/tmp/url.png"' "$(grep '^file=' "$WORK/curl.args")"

# ---- web UI stage 2c (admin screens) -------------------------------------------------------------
# #1 "me" is an admin, 5 "adm" another one; 6 is an ordinary user whose name holds a line break.
sql "INSERT INTO users (id,name,email,apikey,password,admin,enabled,banned,confirmed) VALUES
 (5,'adm','adm@example.com','ADMKEY','$PWHASH',1,1,0,1),
 (6,'go\\nne','gone@example.com','GONEKEY','$PWHASH',0,1,0,1);
INSERT INTO preferences (user_id,timezone,pagination_items) VALUES (6,'UTC',6);" >/dev/null
ADM="$WORK/adm-jar"; GJAR="$WORK/gone-jar"
ui_login "$ADM" adm@example.com 'correct horse' >/dev/null
ui_login "$GJAR" gone@example.com 'correct horse' >/dev/null
apage() { curl -s -m 5 -b "$ADM" -H "$H" "$U$1"; }
acode() { curl -s -m 5 -o /dev/null -w '%{http_code}' -b "$ADM" -H "$H" "$U$1"; }
# apost path -> "<status> <location>" of a form post with the admin's token
apost() {
  curl -s -m 20 -b "$ADM" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" --data-urlencode "csrf=$(apage / | token_of)" "$U$1" | sed 's|http://[^/]*||'
}
gcode() { curl -s -m 5 -o /dev/null -w '%{http_code}' -b "$GJAR" -H "$H" "$U/"; }
gup() { printf '%s' "$2" > "$WORK/$1"; json_name "$(curl -s -m 5 -F key=GONEKEY -F "file=@$WORK/$1" "$U/api/upload")"; }
banned_of() { sql "SELECT banned FROM users WHERE id=$1" | tail -1; }

check "admin: a non-admin gets a 404" "404" "$(code /a/users)"
check "admin: ... on a POST too" "404 " "$(upost /a/users/6/ban)"
check "admin: without a session, the login page" "303" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$U/a/users")"
ADMIN_LIST=$(apage /a/users)
check_contains "admin: the list shows the user" "gone@example.com" "$ADMIN_LIST"
check_contains "admin: the header links to it" 'href="/a/users">Admin</a>' "$(apage /)"
check "admin: an account waiting for approval is not listed" "0" "$(printf '%s' "$ADMIN_LIST" | grep -c '/a/users/3/uploads')"

G1=$(gup gone1.png first); G2=$(gup gone2.txt second)
check_contains "admin: a user's uploads" "src=\"/$G1\"" "$(apage /a/users/6/uploads)"

check "admin: ban" "303 /a/users?done=banned" "$(apost /a/users/6/ban)"
check "admin: ... the session is gone" "303" "$(gcode)"
check "admin: ... no upload" '["user_banned"] 401' "$(curl -s -m 5 -w ' %{http_code}' -F key=GONEKEY -F "file=@$WORK/gone1.png" "$U/api/upload")"
check "admin: ... no download" "404" "$(public "$G1")"
check "admin: ... no picture in the list" "0" "$(apage /a/users/6/uploads | grep -c "src=\"/$G1\"")"
check "admin: unban" "303 /a/users?done=unbanned" "$(apost /a/users/6/unban)"
check "admin: ... the old session stays signed out" "303" "$(gcode)"
check "admin: the use of the revoked session is logged once" "1" "$(grep -c -E ' level=warn scope=audit event=session_revoked reason=banned user=6 ip=127\.0\.0\.1$' "$WORK/server.log")"
check "admin: ... served again" "200" "$(public "$G1")"

check "admin: GET of an upload deletion only asks" "200" "$(acode "/a/users/6/uploads/$G2/delete")"
check "admin: delete one upload" "303 /a/users/6/uploads?done=deleted" "$(apost "/a/users/6/uploads/$G2/delete")"
check "admin: ... no longer served" "404" "$(public "$G2")"

check "admin: cannot ban #1" "403 " "$(apost /a/users/1/ban)"
check "admin: cannot ban oneself" "403 " "$(apost /a/users/5/ban)"
check "admin: cannot delete #1" "403 " "$(apost /a/users/1/delete)"
check "admin: ... nobody was banned" "0 0" "$(banned_of 1) $(banned_of 5)"

mkdir -p "$ST/thumbnails/$(md5 6)/x"; : > "$ST/thumbnails/$(md5 6)/x/t"
check "admin: GET of a user deletion only asks" "200" "$(acode /a/users/6/delete)"
check "admin: ... and the file is still served" "200" "$(public "$G1")"
check "admin: delete the user" "303 /a/users?done=user_deleted" "$(apost /a/users/6/delete)"
check "admin: ... the row, the uploads and the preferences are gone" "0 0 0" \
  "$(sql "SELECT COUNT(*) FROM users WHERE id=6" | tail -1) $(sql "SELECT COUNT(*) FROM uploads WHERE user_id=6" | tail -1) $(sql "SELECT COUNT(*) FROM preferences WHERE user_id=6" | tail -1)"
check "admin: ... so are the directories" "no no" "$([ -e "$ST/uploads/$(md5 6)" ] && echo yes || echo no) $([ -e "$ST/thumbnails/$(md5 6)" ] && echo yes || echo no)"
check "admin: ... not served" "404" "$(public "$G1")"
check "admin: ... others keep their files" "200" "$(public old.txt)"

check "admin: a GET of a refused deletion is a 403 too" "403" "$(acode /a/users/1/delete)"
# A user whose row went in an earlier press (an error answered, the files stayed): a press clears them.
sql "INSERT INTO users (id,name,email,apikey,password,admin,enabled,banned,confirmed) VALUES (7,'late','late@example.com','LATEKEY','$PWHASH',0,1,0,1);" >/dev/null
mkdir -p "$ST/uploads/$(md5 7)" "$ST/thumbnails/$(md5 7)"; : > "$ST/uploads/$(md5 7)/left"
sql "DELETE FROM users WHERE id=7" >/dev/null
check "admin: a press on a row that is already gone is a 404" "404 " "$(apost /a/users/7/delete)"
check "admin: ... and clears what was left" "no no" "$([ -e "$ST/uploads/$(md5 7)" ] && echo yes || echo no) $([ -e "$ST/thumbnails/$(md5 7)" ] && echo yes || echo no)"

# The name has a line break: each line of the log still carries it whole.
check "admin: the ban is logged once" "1" "$(grep -c -E ' event=user_banned user=5 ip=[^ ]+ target=6 target_name="go\\nne"' "$WORK/server.log")"
check "admin: the unban is logged" "1" "$(grep -c -E ' event=user_unbanned user=5 ip=[^ ]+ target=6 target_name="go\\nne"' "$WORK/server.log")"
check "admin: the upload deletion is logged" "1" "$(grep -c -E " event=upload_deleted user=5 ip=[^ ]+ target=6 target_name=\"go\\\\nne\" file=$G2" "$WORK/server.log")"
check "admin: the user deletion is logged" "1" "$(grep -c -E ' event=user_deleted user=5 ip=[^ ]+ target=6 target_name="go\\nne"' "$WORK/server.log")"
check "admin: refusals are logged" "3" "$(grep -c ' event=admin_refused user=5 ' "$WORK/server.log")"
check "admin: a row that was already gone is logged" "1" "$(grep -c 'admin 5: user 7 was already gone' "$WORK/server.log")"
check "admin: no address in the log" "0" "$(grep -c 'gone@example.com\|adm@example.com' "$WORK/server.log")"

# ---- mail (spec 2d): the notice that an API key was reset -----------------------------------------------
# Needs the throwaway mail servers (scripts/test-mail.sh start); without them this part is skipped.
if "$HERE/test-mail.sh" running; then
  "$HERE/test-mail.sh" reset
  sql "INSERT INTO users (id,name,email,apikey,password,admin,enabled,banned,confirmed) VALUES (90,'mailer','mailer@example.com','MAILKEY','$PWHASH',0,1,0,1);" >/dev/null
  # The proxy variables are set to a closed port: libcurl would send SMTP through such a proxy, and the mail
  # arriving all the same shows that zup does not let it.
  start_extra 18087 APP_URL=https://app.example.com MAIL_HOST=127.0.0.1 MAIL_PORT=11025 MAIL_ENCRYPTION=null MAIL_FROM=noreply@example.com all_proxy=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9
  MJAR="$WORK/mail-jar"
  check "mail: sign in" "303 /" "$(ui_login "$MJAR" mailer@example.com 'correct horse' 18087)"
  MTOK=$(curl -s -m 5 -b "$MJAR" -H "$H" "http://127.0.0.1:18087/" | token_of)
  # A forged forwarding header must not reach the link in the mail.
  check "mail: reset key" "303 /?done=apikey" "$(curl -s -m 20 -b "$MJAR" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" -H 'X-Forwarded-Host: evil.example' --data-urlencode "csrf=$MTOK" "http://127.0.0.1:18087/u/resetkey" | sed 's|http://[^/]*||')"
  MAILJ=""; i=0
  while [ -z "$MAILJ" ] && [ "$i" -lt 50 ]; do MAILJ=$("$HERE/test-mail.sh" latest); i=$((i + 1)); [ -z "$MAILJ" ] && sleep 0.1; done
  check "mail: the notice arrived, for the owner" "mailer@example.com" "$(printf '%s' "$MAILJ" | jq -r '.To[0].Address')"
  check "mail: with the fixed subject" "API Key Reset" "$(printf '%s' "$MAILJ" | jq -r '.Subject')"
  check_contains "mail: the link is APP_URL's" "https://app.example.com/password/email" "$(printf '%s' "$MAILJ" | jq -r '.Text')"
  check "mail: no forged host in it" "0" "$(printf '%s' "$MAILJ" | jq -r '.Text' | grep -c 'evil.example')"
  check "mail: the new key is not in it" "0" "$(printf '%s' "$MAILJ" | jq -r '.Text' | grep -c "$(sql "SELECT apikey FROM users WHERE id = 90" | tail -1)")"
  check "mail: the start says so" "1" "$(grep -c 'mail is on: 127.0.0.1:11025 (none)' "$WORK/server-18087.log")"
  check "mail: an unencrypted setting is warned about" "1" "$(grep -c 'MAIL_ENCRYPTION is off' "$WORK/server-18087.log")"
  check "mail: the instance without mail settings says nothing about mail" "0" "$(grep -c 'mail is on' "$WORK/server.log")"
  stop_extra
  # ---- password reset (spec 2d, section 8): the link in the mail sets a new password ------------------
  "$HERE/test-mail.sh" reset
  start_extra 18088 UI_BASE_PATH=/z APP_URL=https://app.example.com MAIL_HOST=127.0.0.1 MAIL_PORT=11025 MAIL_ENCRYPTION=null MAIL_FROM=noreply@example.com
  R="http://127.0.0.1:18088/z"
  ROLD="$WORK/reset-old"; RV="$WORK/reset-visitor"
  check "reset: sign in before" "303 /z/" "$(ui_login "$ROLD" mailer@example.com 'correct horse' 18088 /z)"
  check_contains "reset: the login page links to zup's page" 'href="/z/password/email"' "$(curl -s -m 5 -H "$H" "$R/login")"
  RTK=$(curl -s -m 5 -c "$RV" -H "$H" "$R/password/email" | token_of)
  reset_ask() { curl -s -m 20 -b "$RV" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" -H 'X-Forwarded-Host: evil.example' --data-urlencode "csrf=$RTK" --data-urlencode "email=$1" "$R/password/email" | sed 's|http://[^/]*||'; }
  # The unknown address goes first: the queue keeps the order, so a mail for it would be there before the other.
  check "reset: an unknown address" "303 /z/login?msg=reset_sent" "$(reset_ask nobody@example.com)"
  check "reset: the address of an account gets the same answer" "303 /z/login?msg=reset_sent" "$(reset_ask mailer@example.com)"
  MAILJ=""; i=0
  while [ -z "$MAILJ" ] && [ "$i" -lt 50 ]; do MAILJ=$("$HERE/test-mail.sh" latest); i=$((i + 1)); [ -z "$MAILJ" ] && sleep 0.1; done
  check "reset: the mail is for the account" "mailer@example.com" "$(printf '%s' "$MAILJ" | jq -r '.To[0].Address')"
  check "reset: with the fixed subject" "Your Password Reset Link" "$(printf '%s' "$MAILJ" | jq -r '.Subject')"
  check "reset: and it is the only mail" "1" "$(curl -s -m 5 "http://127.0.0.1:18025/api/v1/messages" | jq '.messages | length')"
  RLINK=$(printf '%s' "$MAILJ" | jq -r '.Text' | sed -n 's|^Go here to reset your password: ||p' | tr -d '\r')
  check_contains "reset: the link is APP_URL's, under the prefix" "https://app.example.com/z/password/reset/" "$RLINK"
  RTOKEN=${RLINK##*/}
  check "reset: the token is 64 hex digits" "64" "$(printf '%s' "$RTOKEN" | tr -dc '0-9a-f' | wc -c | tr -d ' ')"
  check "reset: the database holds its hash" "1" "$(sql "SELECT COUNT(*) FROM password_resets WHERE token = SHA2('$RTOKEN', 256)" | tail -1)"
  check "reset: and not the token" "0" "$(sql "SELECT COUNT(*) FROM password_resets WHERE token = '$RTOKEN'" | tail -1)"
  check "reset: the link shows the form" "200" "$(curl -s -m 5 -b "$RV" -o /dev/null -w '%{http_code}' -H "$H" "$R/password/reset/$RTOKEN")"
  check "reset: set the new password" "303 /z/" "$(curl -s -m 20 -b "$RV" -c "$RV" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" --data-urlencode "csrf=$RTK" --data-urlencode "token=$RTOKEN" --data-urlencode 'password=battery staple' --data-urlencode 'password_confirmation=battery staple' "$R/password/reset" | sed 's|http://[^/]*||')"
  check "reset: the new session works" "200" "$(curl -s -m 5 -b "$RV" -o /dev/null -w '%{http_code}' -H "$H" "$R/")"
  check "reset: the old session is gone" "303" "$(curl -s -m 5 -b "$ROLD" -o /dev/null -w '%{http_code}' -H "$H" "$R/")"
  check "reset: the old password fails" "401 " "$(ui_login "$WORK/reset-jar" mailer@example.com 'correct horse' 18088 /z)"
  check "reset: the new one signs in" "303 /z/" "$(ui_login "$WORK/reset-jar" mailer@example.com 'battery staple' 18088 /z)"
  check "reset: the link works once" "404" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$R/password/reset/$RTOKEN")"
  check "reset: the request is logged" "1" "$(grep -c ' event=password_reset_requested user=90 ' "$WORK/server-18088.log")"
  check "reset: the reset is logged" "1" "$(grep -c ' event=password_reset user=90 ' "$WORK/server-18088.log")"
  check "reset: the old session's use is logged" "1" "$(grep -c ' event=session_revoked reason=password_hash_changed user=90 ' "$WORK/server-18088.log")"
  check "reset: the used link is logged as unknown" "1" "$(grep -c ' event=password_reset_refused reason=token_unknown ip=' "$WORK/server-18088.log")"
  check "reset: neither the token nor an address is in the log" "0" "$(grep -c -e "$RTOKEN" -e 'mailer@example.com' -e 'nobody@example.com' "$WORK/server-18088.log")"
  stop_extra
  check "reset: without the mail settings the page is not there" "404" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$U/password/email")"
  # ---- registration, confirmation, approval (spec 2d, sections 6, 7 and 9) --------------------------------
  "$HERE/test-mail.sh" reset
  start_extra 18089 UI_BASE_PATH=/r APP_URL=https://app.example.com MAIL_HOST=127.0.0.1 MAIL_PORT=11025 MAIL_ENCRYPTION=null MAIL_FROM=noreply@example.com OWNER_EMAIL=owner@example.com REQUIRE_USER_APPROVAL=true REQUIRE_EMAIL_VERIFICATION=true IRC_CHANNEL='#zup' IRC_SERVER=irc.example.com
  G="http://127.0.0.1:18089/r"
  GV="$WORK/reg-visitor"
  GPAGE=$(curl -s -m 5 -c "$GV" -H "$H" "$G/register")
  GTK=$(printf '%s' "$GPAGE" | token_of)
  GTIME=$(printf '%s' "$GPAGE" | sed -n 's/.*name="my_time" value="\([^"]*\)".*/\1/p' | head -1)
  check_contains "register: the login page links to zup's page" 'href="/r/register"' "$(curl -s -m 5 -H "$H" "$G/login")"
  check_contains "register: the form has a signed time and a honeypot" 'class="hp"' "$GPAGE"
  reg_post() { # name email my_time honeypot
    curl -s -m 20 -b "$GV" -o "$WORK/reg-body" -w '%{http_code} %{redirect_url}' -H "$H" \
      --data-urlencode "csrf=$GTK" --data-urlencode "my_time=$3" --data-urlencode "name=$1" --data-urlencode "email=$2" \
      --data-urlencode 'password=battery staple' --data-urlencode 'password_confirmation=battery staple' --data-urlencode "my_name=$4" \
      "$G/register" | sed 's|http://[^/]*||'
  }
  # Posted at once: five seconds have not passed.
  check "register: a form posted at once is refused" "422 " "$(reg_post newbie newbie@example.com "$GTIME" '')"
  check_contains "register: without saying why" "Something went wrong. Please try again." "$(cat "$WORK/reg-body")"
  check "register: nothing was made" "0" "$(sql "SELECT COUNT(*) FROM users WHERE name = 'newbie'" | tail -1)"
  sleep 6
  check "register: the honeypot, after the wait" "422 " "$(reg_post newbie newbie@example.com "$GTIME" 'bot')"
  check "register: a name that is taken" "422 " "$(reg_post adm newbie@example.com "$GTIME" '')"
  check_contains "register: and says so" "The name has already been taken." "$(cat "$WORK/reg-body")"
  check "register: a good post asks for the confirmation" "303 /r/login?msg=registered_confirm" "$(reg_post newbie newbie@example.com "$GTIME" '')"
  check "register: the account waits, unconfirmed" "0 0" "$(sql "SELECT CONCAT(confirmed, ' ', enabled) FROM users WHERE name = 'newbie'" | tail -1)"
  check "register: the preferences row came with it" "1" "$(sql "SELECT COUNT(*) FROM preferences p JOIN users u ON u.id = p.user_id WHERE u.name = 'newbie'" | tail -1)"
  check "register: the password is a bcrypt hash" '$2' "$(sql "SELECT LEFT(password, 2) FROM users WHERE name = 'newbie'" | tail -1)"
  MAILJ=""; i=0
  while [ -z "$MAILJ" ] && [ "$i" -lt 50 ]; do MAILJ=$("$HERE/test-mail.sh" latest); i=$((i + 1)); [ -z "$MAILJ" ] && sleep 0.1; done
  check "register: the mail is for the applicant" "newbie@example.com" "$(printf '%s' "$MAILJ" | jq -r '.To[0].Address')"
  check "register: with the fixed subject" "Account Confirmation" "$(printf '%s' "$MAILJ" | jq -r '.Subject')"
  GLINK=$(printf '%s' "$MAILJ" | jq -r '.Text' | grep -o 'https://app.example.com/r/register/verify/[A-Za-z0-9]*' | head -1)
  GCODE=${GLINK##*/}
  check "register: the code is 32 characters" "32" "$(printf '%s' "$GCODE" | wc -c | tr -d ' ')"
  check "register: it is the one in the database" "1" "$(sql "SELECT COUNT(*) FROM users WHERE name = 'newbie' AND confirmation_code = '$GCODE'" | tail -1)"
  check "register: the unconfirmed account cannot sign in" "403 " "$(ui_login "$WORK/reg-jar" newbie@example.com 'battery staple' 18089 /r)"
  check "verify: HEAD does not confirm" "405" "$(curl -s -m 5 -I -o /dev/null -w '%{http_code}' -H "$H" "$G/register/verify/$GCODE")"
  check "verify: an unknown code is 404" "404" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$G/register/verify/$(printf 'x%.0s' $(seq 1 32))")"
  check "verify: the link confirms, and approval is still to come" "303 /r/login?msg=confirmed_pending" "$(curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" "$G/register/verify/$GCODE" | sed 's|http://[^/]*||')"
  check "verify: confirmed, the code spent" "1 " "$(sql "SELECT CONCAT(confirmed, ' ', IFNULL(confirmation_code, '')) FROM users WHERE name = 'newbie'" | tail -1)"
  check "verify: the second press is 404" "404" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$G/register/verify/$GCODE")"
  MAILJ=""; i=0
  while [ -z "$MAILJ" ] && [ "$i" -lt 50 ]; do MAILJ=$("$HERE/test-mail.sh" latest); [ "$(printf '%s' "$MAILJ" | jq -r '.Subject')" = "New User Registration" ] && break; MAILJ=""; i=$((i + 1)); sleep 0.1; done
  check "verify: the owner is told" "owner@example.com" "$(printf '%s' "$MAILJ" | jq -r '.To[0].Address')"
  check_contains "verify: with the link to the requests" "https://app.example.com/r/a/users/requests" "$(printf '%s' "$MAILJ" | jq -r '.Text')"
  check "verify: the unapproved account cannot sign in" "403 " "$(ui_login "$WORK/reg-jar" newbie@example.com 'battery staple' 18089 /r)"
  # the admin
  AJ="$WORK/reg-admin"
  check "approval: the admin signs in" "303 /r/" "$(ui_login "$AJ" adm@example.com 'correct horse' 18089 /r)"
  check_contains "approval: the list shows the request" "newbie@example.com" "$(curl -s -m 5 -b "$AJ" -H "$H" "$G/a/users/requests")"
  check_contains "approval: and the count is in the navigation" "Requests (" "$(curl -s -m 5 -b "$AJ" -H "$H" "$G/")"
  check "approval: /a goes to the requests" "303 /r/a/users/requests" "$(curl -s -m 5 -b "$AJ" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" "$G/a" | sed 's|http://[^/]*||')"
  GNEW=$(sql "SELECT id FROM users WHERE name = 'newbie'" | tail -1)
  ATK=$(curl -s -m 5 -b "$AJ" -H "$H" "$G/a/users/requests" | token_of)
  "$HERE/test-mail.sh" reset
  check "approval: accept" "303 /r/a/users/requests?done=accepted" "$(curl -s -m 20 -b "$AJ" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" --data-urlencode "csrf=$ATK" "$G/a/users/$GNEW/accept" | sed 's|http://[^/]*||')"
  check "approval: the account is enabled" "1" "$(sql "SELECT enabled FROM users WHERE id = $GNEW" | tail -1)"
  MAILJ=""; i=0
  while [ -z "$MAILJ" ] && [ "$i" -lt 50 ]; do MAILJ=$("$HERE/test-mail.sh" latest); i=$((i + 1)); [ -z "$MAILJ" ] && sleep 0.1; done
  check "approval: the applicant is told" "newbie@example.com" "$(printf '%s' "$MAILJ" | jq -r '.To[0].Address')"
  check "approval: with the fixed subject" "Account Request Accepted" "$(printf '%s' "$MAILJ" | jq -r '.Subject')"
  check "approval: a second press finds no request" "404" "$(curl -s -m 20 -b "$AJ" -o /dev/null -w '%{http_code}' -H "$H" --data-urlencode "csrf=$ATK" "$G/a/users/$GNEW/accept")"
  check "approval: the person signs in" "303 /r/" "$(ui_login "$WORK/reg-jar" newbie@example.com 'battery staple' 18089 /r)"
  # a second applicant is rejected (a number far above the ones registration hands out, which follow the 90 above)
  sql "INSERT INTO users (id,name,email,apikey,password,admin,enabled,banned,confirmed) VALUES (9091,'nope','nope@example.com','NOPEKEY','$PWHASH',0,0,0,1);" >/dev/null
  sql "INSERT INTO preferences (user_id) VALUES (9091);" >/dev/null
  "$HERE/test-mail.sh" reset
  check_contains "reject: the confirmation page" "nope@example.com" "$(curl -s -m 5 -b "$AJ" -H "$H" "$G/a/users/9091/reject")"
  check "reject: GET changed nothing" "1" "$(sql "SELECT COUNT(*) FROM users WHERE id = 9091" | tail -1)"
  check "reject: POST" "303 /r/a/users/requests?done=rejected" "$(curl -s -m 20 -b "$AJ" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" --data-urlencode "csrf=$ATK" "$G/a/users/9091/reject" | sed 's|http://[^/]*||')"
  check "reject: the account and its preferences are gone" "0 0" "$(sql "SELECT CONCAT((SELECT COUNT(*) FROM users WHERE id = 9091), ' ', (SELECT COUNT(*) FROM preferences WHERE user_id = 9091))" | tail -1)"
  MAILJ=""; i=0
  while [ -z "$MAILJ" ] && [ "$i" -lt 50 ]; do MAILJ=$("$HERE/test-mail.sh" latest); i=$((i + 1)); [ -z "$MAILJ" ] && sleep 0.1; done
  check "reject: the applicant is told" "Account Request Rejected" "$(printf '%s' "$MAILJ" | jq -r '.Subject')"
  check_contains "reject: with the IRC line" "come by #zup on irc.example.com" "$(printf '%s' "$MAILJ" | jq -r '.Text')"
  check "reject: a second press is 404" "404" "$(curl -s -m 20 -b "$AJ" -o /dev/null -w '%{http_code}' -H "$H" --data-urlencode "csrf=$ATK" "$G/a/users/9091/reject")"
  # the logs: ids, never an address, a code or a password
  check "log: the account is logged" "1" "$(grep -c " event=register user=$GNEW " "$WORK/server-18089.log")"
  check "log: the confirmation is logged" "1" "$(grep -c " event=register_confirmed user=$GNEW " "$WORK/server-18089.log")"
  check "log: the approval and the rejection are logged" "2" "$(grep -c -E " event=user_accepted user=5 ip=[^ ]+ target=$GNEW | event=user_rejected user=5 ip=[^ ]+ target=9091 " "$WORK/server-18089.log")"
  check "log: a form posted at once is logged as too early, with the source only" "yes" "$(grep -q -E ' event=register_refused reason=form_too_early ip=' "$WORK/server-18089.log" && echo yes || echo no)"
  check "log: the honeypot is logged" "yes" "$(grep -q -E ' event=register_refused reason=honeypot ip=' "$WORK/server-18089.log" && echo yes || echo no)"
  check "log: no address, code or password" "0" "$(grep -c -e 'newbie@example.com' -e 'nope@example.com' -e "$GCODE" -e 'battery staple' "$WORK/server-18089.log")"
  # more than five posts from one source in a minute: one of them is limited
  GLIM=0
  for n in 1 2 3 4 5 6; do
    case "$(reg_post "x$n" "x$n@example.com" "$GTIME" 'bot')" in 429*) GLIM=1 ;; esac
  done
  check "register: past five posts a minute, 429" "1" "$GLIM"
  stop_extra
  sql "DELETE FROM users WHERE name = 'newbie'" >/dev/null
  check "register: without the mail settings the page is not there" "404" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "$H" "$U/register")"

  # ---- captcha (3b spec, section 10), against the fake provider ----------------------------------------------
  if command -v python3 >/dev/null 2>&1; then
    check "captcha: off by default, the registration page has no widget" "0" "$(printf '%s' "$GPAGE" | grep -c 'data-sitekey')"
    python3 -I "$HERE/fake-siteverify.py" 18091 >/dev/null 2>&1 &
    CAPTCHA_PID=$!
    i=0
    until curl -s -m 1 -o /dev/null -d 'secret=x&response=x' http://127.0.0.1:18091/siteverify; do
      i=$((i + 1)); [ "$i" -gt 50 ] && break; sleep 0.1
    done
    "$HERE/test-mail.sh" reset
    start_extra 18090 UI_BASE_PATH=/c APP_URL=https://app.example.com MAIL_HOST=127.0.0.1 MAIL_PORT=11025 MAIL_ENCRYPTION=null MAIL_FROM=noreply@example.com OWNER_EMAIL=owner@example.com REQUIRE_USER_APPROVAL=true REQUIRE_EMAIL_VERIFICATION=true CAPTCHA_PROVIDER=turnstile CAPTCHA_SITE_KEY=e2e-site CAPTCHA_SECRET_KEY=test-secret CAPTCHA_VERIFY_URL=http://127.0.0.1:18091/siteverify
    K="http://127.0.0.1:18090/c"
    KV="$WORK/cap-visitor"
    KPAGE=$(curl -s -m 5 -c "$KV" -D "$WORK/cap-head" -H "$H" "$K/register")
    KTK=$(printf '%s' "$KPAGE" | token_of)
    KTIME=$(printf '%s' "$KPAGE" | sed -n 's/.*name="my_time" value="\([^"]*\)".*/\1/p' | head -1)
    check_contains "captcha: the log says it is on" "captcha: on (turnstile)" "$(cat "$WORK/server-18090.log")"
    check_contains "captcha: and warns about the plain http URL" "CAPTCHA_VERIFY_URL is plain http" "$(cat "$WORK/server-18090.log")"
    check_contains "captcha: the registration page has the widget" 'class="cf-turnstile" data-sitekey="e2e-site"' "$KPAGE"
    check_contains "captcha: and the script of the provider" 'src="https://challenges.cloudflare.com/turnstile/v0/api.js"' "$KPAGE"
    check_contains "captcha: and the policy of the page lets the provider in" "frame-src https://challenges.cloudflare.com" "$(tr -d '\r' < "$WORK/cap-head")"
    check "captcha: the login page keeps the usual policy" "0" "$(curl -s -m 5 -D - -o /dev/null -H "$H" "$K/login" | grep -ci 'challenges.cloudflare.com')"
    sleep 6
    cap_reg() { # name email token ('-': none)
      if [ "$3" = "-" ]; then KT=""; else KT="--data-urlencode cf-turnstile-response=$3"; fi
      # shellcheck disable=SC2086
      curl -s -m 20 -b "$KV" -o "$WORK/cap-body" -w '%{http_code} %{redirect_url}' -H "$H" \
        --data-urlencode "csrf=$KTK" --data-urlencode "my_time=$KTIME" --data-urlencode "name=$1" --data-urlencode "email=$2" \
        --data-urlencode 'password=battery staple' --data-urlencode 'password_confirmation=battery staple' --data-urlencode 'my_name=' $KT \
        "$K/register" | sed 's|http://[^/]*||'
    }
    check "captcha: a post without a token is refused" "422 " "$(cap_reg capnew capnew@example.com -)"
    check_contains "captcha: with the fixed text" "A valid captcha is required." "$(cat "$WORK/cap-body")"
    check "captcha: a refused token is refused" "422 " "$(cap_reg capnew capnew@example.com bad)"
    check "captcha: a provider that fails is a 503" "503 " "$(cap_reg capnew capnew@example.com error500)"
    check_contains "captcha: and the page says so" "The captcha could not be checked" "$(cat "$WORK/cap-body")"
    check "captcha: nothing was made" "0" "$(sql "SELECT COUNT(*) FROM users WHERE name = 'capnew'" | tail -1)"
    check "captcha: a good token goes through" "303 /c/login?msg=registered_confirm" "$(cap_reg capnew capnew@example.com good)"
    check "captcha: and the account waits, as without a captcha" "0 0" "$(sql "SELECT CONCAT(confirmed, ' ', enabled) FROM users WHERE name = 'capnew'" | tail -1)"
    sql "DELETE FROM users WHERE name = 'capnew'" >/dev/null
    KRV="$WORK/cap-reset"
    KRPAGE=$(curl -s -m 5 -c "$KRV" -H "$H" "$K/password/email")
    KRTK=$(printf '%s' "$KRPAGE" | token_of)
    check_contains "captcha: the reset request page has the widget" 'class="cf-turnstile" data-sitekey="e2e-site"' "$KRPAGE"
    cap_reset() { # email token ('-': none)
      if [ "$2" = "-" ]; then KT=""; else KT="--data-urlencode cf-turnstile-response=$2"; fi
      # shellcheck disable=SC2086
      curl -s -m 20 -b "$KRV" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" --data-urlencode "csrf=$KRTK" --data-urlencode "email=$1" $KT "$K/password/email" | sed 's|http://[^/]*||'
    }
    sleep 1; "$HERE/test-mail.sh" reset # what the registrations above sent is not what is looked for
    check "captcha: a reset request without a token is refused" "422 " "$(cap_reset mailer@example.com -)"
    check "captcha: and with a refused token" "422 " "$(cap_reset mailer@example.com bad)"
    check "captcha: and while the provider fails it is a 503" "503 " "$(cap_reset mailer@example.com error500)"
    sleep 1
    check "captcha: no mail went after the 422s and the 503" "" "$("$HERE/test-mail.sh" latest)"
    check "captcha: a good token goes through" "303 /c/login?msg=reset_sent" "$(cap_reset mailer@example.com good)"
    MAILJ=""; i=0
    while [ -z "$MAILJ" ] && [ "$i" -lt 50 ]; do MAILJ=$("$HERE/test-mail.sh" latest); i=$((i + 1)); [ -z "$MAILJ" ] && sleep 0.1; done
    check "captcha: and the link for the account is mailed" "mailer@example.com" "$(printf '%s' "$MAILJ" | jq -r '.To[0].Address')"
    stop_extra
    kill "$CAPTCHA_PID" 2>/dev/null; CAPTCHA_PID=""
    "$HERE/test-mail.sh" reset
    check "captcha: a provider without keys stops the start" "1" "$(env DB_CONNECTION=mysql DB_DATABASE=upste DB_USERNAME=zup STORAGE_PATH="$ST" CAPTCHA_PROVIDER=turnstile "$BIN" 2>&1 | grep -c 'invalid configuration: MissingSetting')"
    check "captcha: an unknown provider stops the start" "1" "$(env DB_CONNECTION=mysql DB_DATABASE=upste DB_USERNAME=zup STORAGE_PATH="$ST" CAPTCHA_PROVIDER=nope CAPTCHA_SITE_KEY=a CAPTCHA_SECRET_KEY=b "$BIN" 2>&1 | grep -c 'invalid configuration: InvalidSetting')"
  else
    echo "skip - captcha: python3 is not installed"
  fi
  # One of the two settings alone stops the start.
  check "mail: APP_URL without MAIL_HOST is refused" "1" "$(env DB_CONNECTION=mysql DB_DATABASE=upste DB_USERNAME=zup STORAGE_PATH="$ST" APP_URL=https://app.example.com "$BIN" 2>&1 | grep -c 'invalid configuration: MailSettingIncomplete')"
  sql "DELETE FROM users WHERE id = 90" >/dev/null
else
  echo "skip - mail: the test mail servers are not running (scripts/test-mail.sh start)"
fi

# ---- the log (spec 2026-12-27-zup-access-log) -------------------------------------------------------
lines() { wc -l < "$WORK/server.log" | tr -d ' '; }
in_log() { grep -c -E "$1" "$WORK/server.log"; }
# A line is written after its response is sent: these wait for it (up to 30 s) instead of guessing how long that
# takes. They only wait; the check after them fails if the line never came.
wait_log() { # pattern, how many lines must match it
  i=0
  while [ "$(in_log "$1")" -lt "$2" ] && [ "$i" -lt 300 ]; do i=$((i + 1)); sleep 0.1; done
}
wait_lines() { # how many lines the log must have
  i=0
  while [ "$(lines)" -lt "$1" ] && [ "$i" -lt 300 ]; do i=$((i + 1)); sleep 0.1; done
}
settle() { # until the log stays the same for 1 s: what earlier requests still had to write is in it
  i=0 quiet=0 last=$(lines)
  while [ "$quiet" -lt 10 ] && [ "$i" -lt 300 ]; do
    sleep 0.1
    i=$((i + 1)) n=$(lines)
    if [ "$n" = "$last" ]; then quiet=$((quiet + 1)); else quiet=0 last=$n; fi
  done
}
settle
before=$(lines)
curl -s -m 5 -o /dev/null -H "$H" -A "$(printf 'x" user=1 \\ a=b \200\377')" "$U/log-ua"
wait_lines $((before + 1))
settle
check "log: a forged user agent adds one line" "1" "$(($(lines) - before))"
check "log: and stays one field" "1" "$(grep -c -F "$(printf 'ua="x\\" user=1 \\\\ a=b \357\277\275\357\277\275"')" "$WORK/server.log")"

before=$(lines)
curl -s -m 5 -o /dev/null -H "$H" "$U/%0A/password/reset/sekrit-token-123"
wait_lines $((before + 1))
settle
check "log: a path with a newline in it adds one line" "1" "$(($(lines) - before))"
check "log: with the token hidden" "1" "$(grep -c -F 'path="/\n/password/reset/-"' "$WORK/server.log")"

# Written so that no route takes it (spec, section 3.1). `--path-as-is`: curl would resolve the dots itself.
before=$(lines)
for p in '/password/./reset/sekrit-52' '/password%252Freset%252Fsekrit-52' '/password%5Creset%5Csekrit-52' \
  '/password;x/reset/sekrit-52' '/password/reset/sekrit-52/../..' '/password;%2Fx/reset/sekrit-52' \
  '/password%3B%2Fx/reset/sekrit-52'; do
  curl -s -m 5 -o /dev/null --path-as-is -H "$H" "$U$p"
done
wait_lines $((before + 7))
settle
check "log: a token written another way is not logged" "0" "$(grep -c -F 'sekrit-52' "$WORK/server.log")"
check "log: and each of those requests has its hidden path" "7" \
  "$(tail -n +$((before + 1)) "$WORK/server.log" | grep -c -F ' path=/password/reset/- ')"

# U+202E, which would show the rest of a line backwards (spec, section 2): in a path that is decoded to hide
# its token, and in a user agent.
before=$(lines)
curl -s -m 5 -o /dev/null -H "$H" -A "$(printf 'zup-52 \342\200\256gnp.exe')" "$U/%E2%80%AE/password/reset/sekrit-52"
wait_lines $((before + 1))
settle
check "log: U+202E is escaped in the path and the user agent" "1" \
  "$(tail -n +$((before + 1)) "$WORK/server.log" | grep -F 'path="/\u202e/password/reset/-"' | grep -c -F 'ua="zup-52 \u202egnp.exe"')"
check "log: and is nowhere as it was sent" "0" "$(grep -c -F "$(printf '\342\200\256')" "$WORK/server.log")"

printf '0123456789\n' > "$WORK/logged"
R=$(curl -s -m 10 -A zup-e2e-log-upload -F key=E2EKEY -F "file=@$WORK/logged;filename=logged.txt" "$U/api/upload")
LOGGED=$(json_name "$R")
curl -s -m 5 -o /dev/null -I -H "$H" "$U/$LOGGED"
curl -s -m 5 -o /dev/null -H "$H" -H 'Range: bytes=0-3' "$U/$LOGGED"
wait_log " method=HEAD path=/$LOGGED " 1
wait_log " method=GET path=/$LOGGED " 1
wait_log " user=1 method=POST path=/api/upload .* ua=zup-e2e-log-upload\$" 1
check "log: HEAD counts no body" "yes" "$(grep -q -E " method=HEAD path=/$LOGGED status=200 bytes=0 " "$WORK/server.log" && echo yes || echo no)"
check "log: a range counts its own length" "yes" "$(grep -q -E " method=GET path=/$LOGGED status=206 bytes=4 " "$WORK/server.log" && echo yes || echo no)"

check "log: the upload is recorded, with its user and file" "1" "$(in_log " level=info scope=audit event=upload user=1 ip=127\.0\.0\.1 file=$LOGGED\$")"
check "log: the access line of an API upload names the user" "1" "$(in_log " scope=access ip=127\.0\.0\.1 user=1 method=POST path=/api/upload status=201 .* ua=zup-e2e-log-upload\$")"
# A wrong key, in the query string: refused and recorded, and the key is in no line.
REFUSED=' level=warn scope=audit event=upload_refused reason=invalid_api_key ip=127\.0\.0\.1$'
before=$(in_log "$REFUSED")
curl -s -m 10 -o /dev/null -F "file=@$WORK/logged;filename=logged.txt" "$U/api/upload?key=E2EWRONGKEY"
wait_log "$REFUSED" $((before + 1))
check "log: a wrong key is recorded with its reason" "1" "$(($(in_log "$REFUSED") - before))"

start_extra 18096 LOG_FORMAT=json
J="http://127.0.0.1:18096"
seq 1 40 | xargs -P 20 -I{} curl -s -m 120 -o /dev/null -w '%{http_code}\n' -A 'x" y={}' -F key=E2EKEY -F "file=@$WORK/rand.bin;filename=j{}.bin" "$J/api/upload?key=E2EKEY" > "$WORK/json-codes"
check "log: 40 uploads at once, all answered 201" "40" "$(grep -c '^201$' "$WORK/json-codes")"
# A line is written after its response is sent, so wait for the 40 of them before the instance is stopped; give
# up after 30 s and let the check below fail.
json_access() { jq -R -c 'fromjson? | select(.scope == "access" and .path == "/api/upload")' "$WORK/server-18096.log" 2>/dev/null | wc -l | tr -d ' '; }
i=0
while [ "$(json_access)" -lt 40 ] && [ "$i" -lt 300 ]; do i=$((i + 1)); sleep 0.1; done
stop_extra
check "log: every JSON line parses" "ok" "$(jq -n -R -e '[inputs | fromjson | type == "object"] | length > 0 and all' "$WORK/server-18096.log" >/dev/null 2>&1 && echo ok || echo bad)"
check "log: 40 uploads at once, 40 access lines" "40" "$(json_access)"
check "log: the JSON has no API key" "0" "$(grep -c 'E2EKEY' "$WORK/server-18096.log")"

start_extra 18097 ACCESS_LOG=false
printf 'quiet' > "$WORK/quiet"
curl -s -m 10 -o /dev/null -F key=E2EKEY -F "file=@$WORK/quiet;filename=quiet.txt" "http://127.0.0.1:18097/api/upload"
sleep 1 # a line that must not come cannot be waited for
stop_extra
check "log: ACCESS_LOG=false writes no access line" "0" "$(grep -c ' scope=access ' "$WORK/server-18097.log")"
check "log: and still records the upload" "1" "$(grep -c ' event=upload ' "$WORK/server-18097.log")"
check "log: no API key and no token in any server log" "0" "$(cat "$WORK"/server*.log | grep -c -e 'E2EKEY' -e 'E2EWRONGKEY' -e 'BADKEY' -e 'WAITKEY' -e 'WEBKEY' -e 'ADMKEY' -e 'GONEKEY' -e 'MAILKEY' -e "$NEWKEY" -e 'sekrit-token-123' -e '?key=')"

# A failure after the key was taken (spec 3.3): user 95's directory cannot be made, so the file cannot be
# placed. On an instance of its own: its error line must not count against the last check.
sql "INSERT INTO users (id,name,email,apikey,password,admin,enabled,banned,confirmed) VALUES
 (95,'fail','fail@example.com','FAILKEY','$PWHASH',0,1,0,1);" >/dev/null
: > "$ST/uploads/$(md5 95)"
start_extra 18098
printf 'f' > "$WORK/fails"
check "log: an upload that fails after its key is a 500" "500" "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -F key=FAILKEY -F "file=@$WORK/fails;filename=fails.txt" "http://127.0.0.1:18098/api/upload")"
# The same for a page: the header of a signed-in page counts the user's uploads, after the session was taken.
check "log: sign in on that instance" "303 /" "$(ui_login "$WORK/ui-jar-fail" fail@example.com 'correct horse' 18098)"
sql "RENAME TABLE uploads TO uploads_away" >/dev/null
check "log: a page that fails after its session is a 500" "500" "$(curl -s -m 10 -A zup-e2e-ui-fail -H "$H" -b "$WORK/ui-jar-fail" -o /dev/null -w '%{http_code}' "http://127.0.0.1:18098/")"
sql "RENAME TABLE uploads_away TO uploads" >/dev/null
i=0
while { [ "$(grep -c ' path=/api/upload ' "$WORK/server-18098.log")" -lt 1 ] || [ "$(grep -c ' ua=zup-e2e-ui-fail$' "$WORK/server-18098.log")" -lt 1 ]; } && [ "$i" -lt 300 ]; do i=$((i + 1)); sleep 0.1; done
stop_extra
check "log: and its access line names the user" "1" "$(grep -c -E ' scope=access ip=127\.0\.0\.1 user=95 method=POST path=/api/upload status=500 ' "$WORK/server-18098.log")"
check "log: the access line of the failed page names the user" "1" "$(grep -c -E ' scope=access ip=127\.0\.0\.1 user=95 method=GET path=/ status=500 .* ua=zup-e2e-ui-fail$' "$WORK/server-18098.log")"
check "log: and no line of it has the key" "0" "$(grep -c 'FAILKEY' "$WORK/server-18098.log")"
rm "$ST/uploads/$(md5 95)"
sql "DELETE FROM users WHERE id = 95" >/dev/null

# A signed-in page names the user; an anonymous request on the same connection does not inherit it.
check "log: two pages on one connection" "0" "$(curl -s -m 10 -A zup-e2e-ui-user -H "$H" -b "$WORK/ui-jar2" -o /dev/null "$U/" --next -s -m 10 -A zup-e2e-ui-anon -H "$H" -o /dev/null -w '%{num_connects}' "$U/login")"
wait_log " method=GET path=/login .* ua=zup-e2e-ui-anon\$" 1
check "log: the access line of a signed-in page names the user" "1" "$(in_log ' user=[0-9]+ method=GET path=/ status=200 .* ua=zup-e2e-ui-user$')"
check "log: the next request on the connection names nobody" "1" "$(in_log ' scope=access ip=127\.0\.0\.1 method=GET path=/login status=200 .* ua=zup-e2e-ui-anon$')"

# Outage: the database goes away, zup answers 503 (not 500, not a hang), and recovers by itself.
printf 'z' > "$WORK/three"
"$HERE/test-db.sh" down
check "database outage is a 503" '["Service Unavailable"] 503' "$(curl -s -m 20 -w ' %{http_code}' -A zup-e2e-outage-api -F key=E2EKEY -F "file=@$WORK/three" "$U/api/upload")"
check "download during an outage is a 503" "503" "$(curl -s -m 20 -o /dev/null -w '%{http_code}' -H "$H" "$U/old.txt")"
check "the account page during an outage is a 503" "503" "$(curl -s -m 20 -o /dev/null -w '%{http_code}' -A zup-e2e-outage-ui -H "$H" -b "$WORK/ui-jar2" "$U/")"
"$HERE/test-db.sh" up
# The user was never confirmed during the outage (spec 3.3).
wait_log " status=503 .* ua=zup-e2e-outage-api\$" 1
wait_log " status=503 .* ua=zup-e2e-outage-ui\$" 1
check "log: an outage during authentication names nobody" "2" "$(in_log ' scope=access ip=127\.0\.0\.1 method=[A-Z]+ path=[^ ]+ status=503 .* ua=zup-e2e-outage-(api|ui)$')"
check "upload works again after the database returns" "201" "$(curl -s -m 20 -o /dev/null -w '%{http_code}' -F key=E2EKEY -F "file=@$WORK/three;filename=back.txt" "$U/api/upload")"
check "no temp files after the outage" "0" "$(ls "$ST/tmp" 2>/dev/null | wc -l | tr -d ' ')"

check "server is still alive" "alive" "$(kill -0 "$PID" 2>/dev/null && echo alive || echo dead)"
check "no panic in the server log" "0" "$(grep -c -E 'panic' "$WORK/server.log")"
check "only the outage produced error lines" "0" "$(grep -E '^time=[^ ]* level=error ' "$WORK/server.log" | grep -v -c -E 'database unavailable')"
summary
