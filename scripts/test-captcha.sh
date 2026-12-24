#!/bin/sh
# The fake captcha provider (scripts/fake-siteverify.py) for the tests of the call to a provider.
#   scripts/test-captcha.sh start     - listen on 127.0.0.1:11080
#   scripts/test-captcha.sh stop      - stop it
#   scripts/test-captcha.sh running   - exit 0 when it is up
set -eu
HERE="$(cd "$(dirname "$0")/.." && pwd)"
DIR="$HERE/.zig-cache/test-captcha"
PIDFILE="$DIR/pid"
PORT=11080

up() { curl -s -m 1 -o /dev/null -d 'secret=x&response=x' "http://127.0.0.1:$PORT/siteverify"; }

case "${1:-}" in
  start)
    if up; then echo "the fake captcha provider is already up"; exit 0; fi
    mkdir -p "$DIR"
    python3 -I "$HERE/scripts/fake-siteverify.py" "$PORT" >"$DIR/log" 2>&1 &
    echo $! > "$PIDFILE"
    i=0
    until up; do
      i=$((i + 1)); [ "$i" -gt 50 ] && { echo "the fake captcha provider did not start" >&2; exit 1; }
      sleep 0.1
    done
    ;;
  stop)
    # Only the process this script started.
    [ -f "$PIDFILE" ] && kill "$(cat "$PIDFILE")" 2>/dev/null || true
    rm -rf "$DIR"
    ;;
  running) up ;;
  *) echo "usage: $0 start|stop|running" >&2; exit 2 ;;
esac
