#!/usr/bin/env bash
# Optional end-to-end smoke test: runs the real binary over real HTTP against
# a local mock Garmin API (requires python3 and unzip). Not needed for
# `zig build test`, which covers all requirements with mocked responses.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/zig-out/bin/gpslog-sync"
WORK="$(mktemp -d)"; PORT=18765
trap 'kill $SRV 2>/dev/null || true; rm -rf "$WORK"' EXIT
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
export XDG_CACHE_HOME="$WORK/cache" GARMIN_PERSONAL_API_BASE_URL="http://127.0.0.1:$PORT"

start() { python3 "$ROOT/tests/mock_garmin.py" "$PORT" "$1" & SRV=$!; sleep 0.7; }
stop() { kill $SRV; wait $SRV 2>/dev/null || true; }
cd "$WORK"

echo "== run 1: initial sync (401 renewal + 503 retry exercised)"
start '[[3,"2026-12-10 18:15:00"],[2,"2026-12-09 07:30:00"],[1,"2026-12-08 06:00:01"]]'
GARMIN_PERSONAL_API_KEY=E2E-KEY "$BIN"
unzip -t gpslog.zip
test "$(stat -c %a "$XDG_CACHE_HOME/gpslog-sync/token.json")" = 600
! grep -q E2E-KEY "$XDG_CACHE_HOME/gpslog-sync/token.json"
stop

echo "== run 2: incremental update"
start '[[4,"2026-12-11 07:00:00"],[3,"2026-12-10 18:15:00"],[2,"2026-12-09 07:30:00"]]'
GARMIN_PERSONAL_API_KEY=E2E-KEY "$BIN"
unzip -l gpslog.zip
test "$(unzip -Z1 gpslog.zip | wc -l)" = 4
stop

echo "== run 3: continuity gap must fail and keep the archive"
cp gpslog.zip before.zip
start '[[9,"2027-01-01 07:00:00"]]'
if GARMIN_PERSONAL_API_KEY=E2E-KEY "$BIN"; then echo "expected failure"; exit 1; fi
cmp gpslog.zip before.zip
stop
echo "E2E OK"
