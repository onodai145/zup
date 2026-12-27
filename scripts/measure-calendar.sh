#!/bin/sh
# How long the upload calendar takes for one user with 10,000 uploads in one month.
#   scripts/measure-calendar.sh [image]   e.g. mariadb:10.11 (default: that of test-db.sh)
# Needs a release build first: zig build --release=safe
# Recreates the test database container (test-db.sh start) and leaves it running; port 18080 must be free.
set -eu
cd "$(dirname "$0")/.."
[ $# -gt 0 ] && export ZUP_TEST_MYSQL_IMAGE="$1"
scripts/test-db.sh start
. scripts/lib.sh
W=$(mktemp -d); mkdir -p "$W/storage"
PWHASH='$2y$04$t2ineQWtS3RL9.YJ9fJvmOkL3GTuc8zsTNqKjttx9pHTaQzvJ4tt2' # "correct horse"
D='(SELECT 0 d UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4 UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9)'
N='(a.d*1000+b.d*100+c.d*10+e.d)'
scripts/test-db.sh sql "INSERT INTO users (id,name,email,apikey,password,admin,enabled,banned,confirmed) VALUES (4,'web','web@example.com','WEBKEY','$PWHASH',0,1,0,1);
INSERT INTO uploads (user_id,hash,name,size,original_name,original_hash,created_at,views)
SELECT 4,'h',CONCAT('m',$N,'.png'),1000,CONCAT('photo-',$N,'.png'),'h',TIMESTAMP('2026-11-01') + INTERVAL ($N*250) SECOND,0 FROM $D a, $D b, $D c, $D e;"
env DB_CONNECTION=mysql DB_HOST=127.0.0.1 DB_PORT=13306 DB_DATABASE=upste DB_USERNAME=zup DB_PASSWORD=zup-test-pw \
    UPLOAD_URL=http://files.localhost:18080 STORAGE_PATH="$W/storage" LISTEN=127.0.0.1:18080 zig-out/bin/zup > "$W/server.log" 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null || true; rm -rf "$W"' EXIT
fail() { echo "$1; the server's log:" >&2; cat "$W/server.log" >&2; exit 1; }
wait_for_port 18080 || fail "no answer on port 18080"
kill -0 $PID 2>/dev/null || fail "the server stopped (is port 18080 taken?)"
H='Host: files.localhost'; U=http://127.0.0.1:18080
TK=$(curl -s -c "$W/jar" -H "$H" "$U/login" | token_of)
CODE=$(curl -s -b "$W/jar" -c "$W/jar" -o /dev/null -w '%{http_code}' -H "$H" --data-urlencode "csrf=$TK" --data-urlencode email=web@example.com --data-urlencode "password=correct horse" "$U/login")
[ "$CODE" = 303 ] || fail "sign-in answered $CODE"
for i in 1 2 3 4 5; do
  OUT=$(curl -s -b "$W/jar" -o "$W/page" -w '%{http_code} %{time_total}s' -H "$H" "$U/u/uploads/calendar?month=2026-11")
  echo "$OUT"
  [ "${OUT%% *}" = 200 ] || fail "the calendar answered ${OUT%% *}"
done
grep -o '>[0-9]* files<' "$W/page" | tr -dc '0-9\n' | awk '{n+=$1} END {print n " uploads on the page"}'
