#!/usr/bin/env bash
# Test thermal-guard.sh against a fake amdgpu hwmon directory and a throw-away systemd user
# service, so a trip can be exercised without heating anything and without touching the real
# model service. Needs systemd-run --user.
#
# Usage: tests/test-thermal-guard.sh
# shellcheck disable=SC2016,SC2329,SC2015  # single-quoted bash -c bodies; functions used via check()
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GUARD="$REPO_DIR/scripts/thermal-guard.sh"
TMP="$(mktemp -d)"
UNIT="qwen4-guard-test-$$"
cleanup() { systemctl --user stop "$UNIT.service" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

fails=0
ok()  { echo "ok    $*"; }
bad() { echo "FAIL  $*"; fails=$((fails + 1)); }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

command -v systemd-run >/dev/null && systemctl --user show-environment >/dev/null 2>&1 || { echo "SKIP: no systemd user manager"; exit 0; }

mkdir -p "$TMP/hwmon"
echo amdgpu > "$TMP/hwmon/name"
echo edge > "$TMP/hwmon/temp1_label"
export SERVE_ENV=/nonexistent LOG_DIR="$TMP/logs" HWMON="$TMP/hwmon" GUARD_SERVICE="$UNIT.service"
start_victim() { systemctl --user stop "$UNIT.service" 2>/dev/null; systemd-run --user --quiet --unit="$UNIT" sleep 600; }
victim_active() { systemctl --user is-active --quiet "$UNIT.service"; }

# 1. --once is read-only and reports the sensors
echo 70000 > "$TMP/hwmon/temp1_input"
out="$("$GUARD" --once)"
check "--once prints the temperature" grep -q 'temperature:  70 C' <<<"$out"
check "--once writes no logs" test ! -e "$TMP/logs"

# 2. below the limit: keeps watching, logs, does not stop the service
echo 84000 > "$TMP/hwmon/temp1_input"; start_victim
LIMIT_C=85 timeout 7 "$GUARD"; rc=$?
check "84 C with LIMIT_C=85 runs until killed (rc 124)" test "$rc" -eq 124
check "service still active after 84 C" victim_active
check "monitor.log has readings" grep -q 'edge_c=84' "$TMP/logs/monitor.log"

# 3. at the limit: stops the service and exits 0
echo 85000 > "$TMP/hwmon/temp1_input"
LIMIT_C=85 timeout 20 "$GUARD"; rc=$?
check "85 C trips: guard exits 0" test "$rc" -eq 0
check "85 C trip stopped the service" bash -c '! systemctl --user is-active --quiet "$1.service"' _ "$UNIT"
check "trip is logged" grep -q 'TRIP edge_c=85 >= 85' "$TMP/logs/guard-trips.log"

# 4. memory floor trip
echo 40000 > "$TMP/hwmon/temp1_input"; start_victim; rm -f "$TMP/logs/guard-trips.log"
MEM_FLOOR_GB=99999 timeout 20 "$GUARD"; rc=$?
check "memory floor trips: guard exits 0" test "$rc" -eq 0
check "memory trip stopped the service" bash -c '! systemctl --user is-active --quiet "$1.service"' _ "$UNIT"
check "memory trip is logged" grep -q 'TRIP memavail_kb=' "$TMP/logs/guard-trips.log"

# 5. bad input and missing sensor
check "non-numeric LIMIT_C is rejected" bash -c '! LIMIT_C=hot "$1" --once >/dev/null 2>&1' _ "$GUARD"
check "missing sensor is a clear error" bash -c 'HWMON=/nonexistent "$1" --once 2>&1 | grep -q "no readable amdgpu hwmon"' _ "$GUARD"

echo
if (( fails == 0 )); then echo "ALL PASSED"; exit 0; fi
echo "$fails FAILED"; exit 1
