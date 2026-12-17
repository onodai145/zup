# Shared helpers for smoke.sh / e2e.sh (POSIX sh + curl).
PASS=0
FAIL=0

# check "description" expected actual
check() {
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1)); echo "ok   - $1"
  else
    FAIL=$((FAIL + 1)); echo "FAIL - $1"; echo "       expected: $2"; echo "       actual:   $3"
  fi
}

# check_contains "description" needle haystack
check_contains() {
  case "$3" in
    *"$2"*) PASS=$((PASS + 1)); echo "ok   - $1" ;;
    *) FAIL=$((FAIL + 1)); echo "FAIL - $1"; echo "       missing: $2"; echo "       in:      $3" ;;
  esac
}

summary() {
  echo "$PASS passed, $FAIL failed"
  [ "$FAIL" -eq 0 ]
}

# json_name <upload response> -> file name taken from "url"
json_name() {
  printf '%s' "$1" | sed 's/^{"url":"[^"]*\/\([^"\/]*\)","delete_url".*/\1/'
}

wait_for_port() { # port
  i=0
  until curl -s -m 1 -o /dev/null "http://127.0.0.1:$1/"; do
    i=$((i + 1)); [ "$i" -gt 50 ] && { echo "server did not start" >&2; return 1; }
    sleep 0.1
  done
}
