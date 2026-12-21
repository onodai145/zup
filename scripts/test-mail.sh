#!/bin/sh
# Throwaway mail servers (Mailpit) for the SMTP tests.
#   scripts/test-mail.sh start     - make a throwaway CA certificate and start three servers on 127.0.0.1:
#                                      plain      SMTP 11025, web API 18025: no TLS, no login
#                                      starttls   SMTP 11026, web API 18026: STARTTLS required, login zup / zup-test-secret
#                                      smtps      SMTP 11027, web API 18027: TLS from the first byte
#   scripts/test-mail.sh stop      - remove them and the certificate
#   scripts/test-mail.sh running   - exit 0 when they are up
#   scripts/test-mail.sh reset     - delete every mail they hold
#   scripts/test-mail.sh latest    - the newest mail of the plain server, as JSON (empty when there is none)
#   scripts/test-mail.sh verify    - check what `zig build test-mail` made them receive
# Override the image with ZUP_TEST_MAILPIT_IMAGE.
set -eu
HERE="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${ZUP_TEST_MAILPIT_IMAGE:-axllent/mailpit:v1.35.1@sha256:1f1a10999bb1ff72519f4d2693b1e08d878dd90f3beeb6abb5ecf1889f960721}"
CERTDIR="$HERE/.zig-cache/test-mail"
LOGIN="zup:zup-test-secret"

cert() {
  mkdir -p "$CERTDIR"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
    -keyout "$CERTDIR/key.pem" -out "$CERTDIR/cert.pem" -subj "/CN=localhost" \
    -addext "subjectAltName=DNS:localhost" 2>/dev/null
  # A throwaway key that only the test servers read; the container's user must be able to.
  chmod 644 "$CERTDIR/key.pem" "$CERTDIR/cert.pem"
}

# server <name> <smtp port> <api port> [docker run args...]
server() {
  name="zup-test-mailpit-$1"; smtp="$2"; api="$3"; shift 3
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" --cap-drop ALL --security-opt no-new-privileges:true \
    -p "127.0.0.1:$smtp:1025" -p "127.0.0.1:$api:8025" "$@" "$IMAGE" >/dev/null
}

wait_api() { # api port
  i=0
  until curl -s -m 1 -o /dev/null "http://127.0.0.1:$1/api/v1/info"; do
    i=$((i + 1)); [ "$i" -gt 100 ] && { echo "mailpit on $1 did not become ready" >&2; exit 1; }
    sleep 0.1
  done
}

api() { curl -s -m 5 "http://127.0.0.1:$1$2"; } # api port, path

# All the messages of a server as `Subject` values, sorted and comma-joined.
subjects() { api "$1" "/api/v1/messages?limit=200" | jq -r '.messages | map(.Subject) | sort | join(",")'; }

# The JSON of the message with the subject $2 on the server with API port $1.
message() {
  id=$(api "$1" "/api/v1/messages?limit=200" | jq -r --arg s "$2" '.messages[] | select(.Subject == $s) | .ID' | head -1)
  [ -n "$id" ] && api "$1" "/api/v1/message/$id"
}

verify() {
  . "$HERE/scripts/lib.sh"
  check "plain: the mails reported sent are there, and no other" "t1 plain,t2 utf8" "$(subjects 18025)"
  check "starttls: the one reported sent is there, and not the refused ones" "t3 starttls auth" "$(subjects 18026)"
  check "smtps: the one reported sent is there" "t8 smtps" "$(subjects 18027)"

  m=$(message 18025 "t2 utf8" || true)
  check "utf8: the sender" "noreply@example.com" "$(printf '%s' "$m" | jq -r '.From.Address')"
  check "utf8: the recipient" "you@example.com" "$(printf '%s' "$m" | jq -r '.To[0].Address')"
  text=$(printf '%s' "$m" | jq -r '.Text')
  check_contains "utf8: the name arrived whole" "名前," "$text"
  check_contains "utf8: a line that starts with a dot arrived" ".dot first" "$text"
  check_contains "utf8: a line that starts with two dots arrived as written" "..two dots" "$text"
  h=$(api 18025 "/api/v1/message/$(printf '%s' "$m" | jq -r '.ID')/headers")
  check "utf8: the body is base64" "base64" "$(printf '%s' "$h" | jq -r '."Content-Transfer-Encoding"[0]')"
  check "utf8: the charset is declared" "text/plain; charset=utf-8" "$(printf '%s' "$h" | jq -r '."Content-Type"[0]')"
  check_contains "utf8: the Message-ID names the sender's domain" "@example.com>" "$(printf '%s' "$h" | jq -r '."Message-Id"[0] // ."Message-ID"[0]')"
  check "no mail carries the injected recipient" "0" "$(for p in 18025 18026 18027; do api "$p" "/api/v1/messages?limit=200" | jq -r '.messages[].To[].Address'; done | grep -c 'evil@example.com' || true)"
  summary
}

case "${1:-}" in
  start)
    cert
    server plain 11025 18025
    server starttls 11026 18026 -v "$CERTDIR:/certs:ro" \
      -e MP_SMTP_TLS_CERT=/certs/cert.pem -e MP_SMTP_TLS_KEY=/certs/key.pem -e MP_SMTP_REQUIRE_STARTTLS=true -e "MP_SMTP_AUTH=$LOGIN"
    server smtps 11027 18027 -v "$CERTDIR:/certs:ro" \
      -e MP_SMTP_TLS_CERT=/certs/cert.pem -e MP_SMTP_TLS_KEY=/certs/key.pem -e MP_SMTP_REQUIRE_TLS=true
    wait_api 18025; wait_api 18026; wait_api 18027
    echo "ready: smtp 127.0.0.1:11025 (plain), 11026 (starttls, login zup), 11027 (smtps); certificate $CERTDIR/cert.pem"
    ;;
  stop)
    for n in plain starttls smtps; do docker rm -f "zup-test-mailpit-$n" >/dev/null 2>&1 || true; done
    rm -rf "$CERTDIR"
    ;;
  running) curl -s -m 1 -o /dev/null "http://127.0.0.1:18025/api/v1/info" ;;
  reset) for p in 18025 18026 18027; do curl -s -m 5 -o /dev/null -X DELETE "http://127.0.0.1:$p/api/v1/messages"; done ;;
  latest) api 18025 "/api/v1/message/latest" | jq -c 'select(.ID != null)' ;;
  verify) verify ;;
  cert) cert ;; # for trying the certificate alone
  *) echo "usage: $0 start|stop|running|reset|latest|verify" >&2; exit 2 ;;
esac
