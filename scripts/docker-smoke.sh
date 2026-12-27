#!/bin/sh
# The container image against the throwaway MySQL, run the way deploy/docker/compose.example.yml runs it
# (non-root, read-only root, no capabilities, init, a user-defined network).
#   scripts/test-db.sh start && scripts/docker-smoke.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/lib.sh"
IMAGE="${ZUP_IMAGE:-zup:smoke}"
NET=zup-smoke-net
APP=zup-smoke-app
DB=zup-test-mysql
PORT=18090
U="http://127.0.0.1:$PORT"
H='Host: files.localhost'
WORK="$(mktemp -d)"
ST="$WORK/storage"
cleanup() {
  docker rm -f "$APP" >/dev/null 2>&1
  docker network disconnect "$NET" "$DB" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
sql() { "$HERE/test-db.sh" sql "$1" 2>&1 | grep -v 'Using a password'; }
mkdir -p "$ST"

[ -z "${ZUP_IMAGE:-}" ] && docker build -q -t "$IMAGE" "$HERE/.." >/dev/null
# Everything below runs on the CPU that may have built the image; other machines have older ones.
check_contains "the binary starts on the oldest CPU of its architecture (emulated)" "invalid configuration: MissingSetting" "$("$HERE/docker-cpu-check.sh" "$IMAGE" 2>&1)"
docker network create "$NET" >/dev/null && docker network connect "$NET" "$DB"
# A hash as PHP writes it (`password_hash('correct horse', PASSWORD_BCRYPT, ['cost' => 4])`, PHP 8.5).
PWHASH='$2y$04$t2ineQWtS3RL9.YJ9fJvmOkL3GTuc8zsTNqKjttx9pHTaQzvJ4tt2'
sql "DELETE FROM uploads; DELETE FROM users;
INSERT INTO users (id,name,email,apikey,password,admin,enabled,banned,confirmed) VALUES (1,'me','me@example.com','DKEY','$PWHASH',1,1,0,1);" >/dev/null

# run_app [extra docker run args...] [-- VAR=value ...]
run_app() {
  docker rm -f "$APP" >/dev/null 2>&1
  docker run -d --name "$APP" --network "$NET" -p "127.0.0.1:$PORT:8080" \
    --init --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true \
    --user "$(id -u):$(id -g)" -v "$ST:/data" \
    -e DB_CONNECTION=mysql -e DB_HOST="$DB" -e DB_PORT=3306 -e DB_DATABASE=upste -e DB_USERNAME=zup -e DB_PASSWORD=zup-test-pw \
    -e UPLOAD_URL="http://files.localhost:$PORT" -e STORAGE_PATH=/data -e LISTEN=0.0.0.0:8080 -e SENDFILE_METHOD=null \
    "$@" "$IMAGE" >/dev/null
  wait_for_port "$PORT" || { docker logs "$APP"; return 1; }
}
views() { sql "SELECT views FROM uploads WHERE name='$NAME'" | tail -1; }
view_delta() { # three requests, each with a different X-Forwarded-For
  b=$(views)
  for ip in 9.9.0.1 9.9.0.2 9.9.0.3; do curl -s -m 5 -o /dev/null -H "$H" -H "X-Forwarded-For: $ip" "$U/$NAME"; done
  echo $(($(views) - b))
}

run_app || exit 1
check "the container runs as the requested non-root user" "$(id -u)" "$(docker exec "$APP" id -u)"
check "non-loopback LISTEN is warned about" "1" "$(docker logs "$APP" 2>&1 | grep -c 'non-loopback')"
ZON_VERSION="$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' "$HERE/../build.zig.zon" | head -n 1)"
check "version: the start-up log names the version of build.zig.zon" "1" "$(docker logs "$APP" 2>&1 | grep -c -F "level=info scope=zup msg=\"zup $ZON_VERSION\"")"
head -c 300000 /dev/urandom > "$WORK/rand.bin"
R=$(curl -s -m 10 -w ' %{http_code}' -F key=DKEY -F "file=@$WORK/rand.bin;filename=rand.bin" "$U/api/upload")
check "upload through the published port" "201" "${R##* }"
NAME=$(json_name "${R% *}")
check "the file is served from the mounted storage" "same" "$(curl -s -m 10 -H "$H" "$U/$NAME" | cmp -s - "$WORK/rand.bin" && echo same || echo different)"
check "no temp files left" "0" "$(ls "$ST/tmp" 2>/dev/null | wc -l | tr -d ' ')"
# The download above already counted the gateway address as a viewer (60 minute debounce), so forged
# X-Forwarded-For values from this untrusted peer must add nothing.
check "default TRUSTED_PROXIES: forged X-Forwarded-For from the gateway adds no viewers" "0" "$(view_delta)"

run_app -e TRUSTED_PROXIES=172.16.0.0/12,192.168.0.0/16,10.0.0.0/8 || exit 1
check "gateway in TRUSTED_PROXIES: X-Forwarded-For is honoured" "3" "$(view_delta)"

# Web UI inside the container (spec 2a): sign in, the account page, the owner's views are not counted.
JAR="$WORK/jar"
token_of() { sed -n 's/.*name="csrf" value="\([^"]*\)".*/\1/p' | head -1; }
TK=$(curl -s -m 5 -c "$JAR" -H "$H" "$U/login" | token_of)
check "web UI: sign in with a PHP-made hash through the published port" "303 /" "$(curl -s -m 5 -b "$JAR" -c "$JAR" -o /dev/null -w '%{http_code} %{redirect_url}' -H "$H" --data-urlencode "csrf=$TK" --data-urlencode "email=me@example.com" --data-urlencode "password=correct horse" "$U/login" | sed 's|http://[^/]*||')"
check_contains "web UI: the account page shows the API key" 'value="DKEY"' "$(curl -s -m 5 -b "$JAR" -H "$H" "$U/")"
check "web UI: the hash was upgraded (the grant allows exactly that)" '$2y$10$' "$(sql "SELECT LEFT(password, 7) FROM users WHERE id = 1" | tail -1)"
b=$(views)
for ip in 9.9.5.1 9.9.5.2 9.9.5.3; do curl -s -m 5 -o /dev/null -b "$JAR" -H "$H" -H "X-Forwarded-For: $ip" "$U/$NAME"; done
check "web UI: the signed-in owner's views are not counted" "0" "$(($(views) - b))"
check_contains "web UI: Secure cookie behind a trusted proxy that says https" "; Secure" "$(curl -s -m 5 -D - -o /dev/null -H "$H" -H 'X-Forwarded-Proto: https' "$U/login" | tr -d '\r')"
# Stage 2b in the image: its tzdata, and deleting a file from the mounted storage.
sql "DELETE FROM preferences; INSERT INTO preferences (user_id, timezone, pagination_items) VALUES (1, 'Asia/Tokyo', 6);" >/dev/null
check_contains "web UI: dates are converted with the image's tzdata" " JST" "$(curl -s -m 5 -b "$JAR" -H "$H" "$U/u/uploads")"
# A summer date where clocks change: a tzdata that does not list the changes to come would show UTC.
sql "UPDATE preferences SET timezone = 'America/New_York' WHERE user_id = 1; UPDATE uploads SET created_at = '2026-07-01 12:00:00' WHERE name = '$NAME';" >/dev/null
check_contains "web UI: the image's tzdata knows the summer time to come" "2026-07-01 08:00:00 EDT" "$(curl -s -m 5 -b "$JAR" -H "$H" "$U/u/uploads")"
TK=$(curl -s -m 5 -b "$JAR" -H "$H" "$U/" | token_of)
check "web UI: delete an upload" "303" "$(curl -s -m 5 -b "$JAR" -o /dev/null -w '%{http_code}' -H "$H" --data-urlencode "csrf=$TK" "$U/u/uploads/$NAME/delete")"
check "web UI: the file is gone from the mounted storage" "0" "$(find "$ST/uploads" -name "$NAME" | wc -l | tr -d ' ')"

# Stage 3a-2b in the image: the sandboxed worker makes a thumbnail of a real JPEG and it lands on the mounted storage.
TJ=$(json_name "$(curl -s -m 10 -F key=DKEY -F "file=@$HERE/../src/image/testdata/selftest.jpg" "$U/api/upload")")
TID=$(sql "SELECT id FROM uploads WHERE name='$TJ'" | tail -1)
TS=$(curl -s -m 20 -b "$JAR" -H "$H" -D "$WORK/th.head" -o "$WORK/th.body" -w '%{http_code}' "$U/u/uploads/$TID/thumbnail")
check "thumbnails: the worker makes a thumbnail of a JPEG in the container (200, JPEG)" "200 image/jpeg ffd8ff" "$TS $(sed -n 's/^content-type: *//Ip' "$WORK/th.head" | tr -d '\r') $(head -c 3 "$WORK/th.body" | od -An -tx1 | tr -d ' \n')"
check "thumbnails: ... and stores it on the mounted storage" "1" "$(find "$ST/thumbnails" -name "$TJ" -size +0 | wc -l | tr -d ' ')"

# Stage 2d: libcurl and the CA certificates are in the image, and the image starts with mail settings.
check "mail: libcurl is linked into the binary" "1" "$(docker run --rm --entrypoint sh "$IMAGE" -c 'ldd /usr/local/bin/zup' | grep -c 'libcurl\.so')"
check "mail: the CA bundle is in the image" "yes" "$(docker run --rm --entrypoint sh "$IMAGE" -c 'test -s /etc/ssl/certs/ca-certificates.crt && echo yes || echo no')"
run_app -e APP_URL=https://app.example.com -e MAIL_HOST=smtp.invalid -e MAIL_FROM=noreply@example.com || exit 1
check_contains "mail: the image starts with mail settings, and says so" "mail is on: smtp.invalid:587 (starttls)" "$(docker logs "$APP" 2>&1)"
check "thumbnails: libjpeg, libpng and giflib are linked" "3" "$(docker run --rm --entrypoint sh "$IMAGE" -c 'ldd /usr/local/bin/zup' | grep -c -E 'libjpeg\.so|libpng16\.so|libgif\.so')"
check_contains "thumbnails: the image worker passes its start-up check in the container (read-only, no capabilities, its own seccomp)" "thumbnails are on (2 image workers)" "$(docker logs "$APP" 2>&1)"

# The captcha (3b): the image starts with one, and its pages carry the widget and the policy. Nothing is sent to a provider.
run_app -e APP_URL=https://app.example.com -e MAIL_HOST=smtp.invalid -e MAIL_FROM=noreply@example.com -e CAPTCHA_PROVIDER=turnstile -e CAPTCHA_SITE_KEY=1x00000000000000000000AA -e CAPTCHA_SECRET_KEY=1x0000000000000000000000000000000AA || exit 1
check_contains "captcha: the image starts with a captcha, and says so" "captcha: on (turnstile)" "$(docker logs "$APP" 2>&1)"
CAPPAGE=$(curl -s -m 5 -D "$WORK/cap.head" -H "$H" "$U/register")
check_contains "captcha: the registration page has the widget" 'class="cf-turnstile" data-sitekey="1x00000000000000000000AA"' "$CAPPAGE"
check_contains "captcha: and its policy lets the provider in" "frame-src https://challenges.cloudflare.com" "$(tr -d '\r' < "$WORK/cap.head")"

t0=$(date +%s)
docker stop "$APP" >/dev/null
t1=$(date +%s)
check "docker stop with init finishes within 5 seconds (SIGTERM is delivered)" "fast" "$([ $((t1 - t0)) -le 5 ] && echo fast || echo slow)"
check "exit status after docker stop is not an error from a crash" "no-panic" "$(docker logs "$APP" 2>&1 | grep -q panic && echo panic || echo no-panic)"
summary
