#!/bin/sh
# Throwaway MySQL for integration tests.
#   scripts/test-db.sh start   - run container zup-test-mysql on 127.0.0.1:13306 and load tests/schema.sql
#   scripts/test-db.sh stop    - remove it
#   scripts/test-db.sh sql "SELECT 1"   - run SQL as root
#   scripts/test-db.sh down    - stop the container (data kept) to simulate an outage
#   scripts/test-db.sh up      - start it again and wait until it answers
# Override the image with ZUP_TEST_MYSQL_IMAGE (default mysql:latest).
set -eu
NAME=zup-test-mysql
IMAGE="${ZUP_TEST_MYSQL_IMAGE:-mysql:latest}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
case "${1:-}" in
  start)
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    docker run -d --name "$NAME" -e MYSQL_ROOT_PASSWORD=zup-test-root -e MYSQL_DATABASE=upste \
      -p 127.0.0.1:13306:3306 "$IMAGE" >/dev/null
    i=0
    until docker exec "$NAME" mysql -uroot -pzup-test-root -e 'SELECT 1' upste >/dev/null 2>&1; do
      i=$((i + 1)); [ "$i" -gt 90 ] && { echo "mysql did not become ready" >&2; exit 1; }
      sleep 1
    done
    docker exec -i "$NAME" mysql -uroot -pzup-test-root upste < "$HERE/tests/schema.sql"
    echo "ready: mysql://zup:zup-test-pw@127.0.0.1:13306/upste"
    ;;
  stop) docker rm -f "$NAME" >/dev/null 2>&1 || true ;;
  down) docker stop "$NAME" >/dev/null ;;
  up)
    docker start "$NAME" >/dev/null
    i=0
    until docker exec "$NAME" mysql -uroot -pzup-test-root -e 'SELECT 1' upste >/dev/null 2>&1; do
      i=$((i + 1)); [ "$i" -gt 90 ] && { echo "mysql did not come back" >&2; exit 1; }
      sleep 1
    done
    ;;
  sql) shift; docker exec -i "$NAME" mysql -uroot -pzup-test-root upste -e "$1" ;;
  *) echo "usage: $0 start|stop|down|up|sql <statement>" >&2; exit 2 ;;
esac
