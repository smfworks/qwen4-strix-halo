#!/usr/bin/env bash
# Thermal and memory guard for the Qwen4 llama.cpp service.
#
# Every second it reads the amdgpu "edge" temperature and MemAvailable. If the temperature
# reaches LIMIT_C (default 85) or available memory drops below MEM_FLOOR_GB (default 12.4),
# it stops GUARD_SERVICE (default qwen4-llama.service). Nothing restarts it: a trip is
# deliberate, so a human (or agent) decides when to start the model again.
# Every 5 s it appends "temp / available RAM / GTT in use" to $LOG_DIR/monitor.log;
# trips are recorded in $LOG_DIR/guard-trips.log.
#
# The amdgpu hwmon directory is found by its "name" file, never by number, because hwmonN
# numbering changes between boots. Override with HWMON=/sys/class/hwmon/hwmonN if needed.
#
# Usage: thermal-guard.sh [--once]
#   --once  print the detected sensors and current readings, then exit. Read-only: no
#           logging, never stops anything. Use it to check the guard will work on this box.
# Settings (environment or serve.env): LIMIT_C, MEM_FLOOR_GB, GUARD_SERVICE, LOG_DIR, SERVE_ENV
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVE_ENV="${SERVE_ENV:-$SCRIPT_DIR/serve.env}"
# shellcheck source=/dev/null
[[ -f "$SERVE_ENV" ]] && source "$SERVE_ENV"

INSTALL_DIR="${INSTALL_DIR:-$HOME/qwen4-llama}"
LIMIT_C="${LIMIT_C:-85}"
MEM_FLOOR_GB="${MEM_FLOOR_GB:-12.4}"
GUARD_SERVICE="${GUARD_SERVICE:-qwen4-llama.service}"
LOG_DIR="${LOG_DIR:-$INSTALL_DIR/logs}"
HWMON="${HWMON:-}"

die() { echo "thermal-guard: $*" >&2; exit 1; }

ONCE=0
case "${1:-}" in
  "") ;;
  --once) ONCE=1 ;;
  -h|--help) sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die "unknown argument: $1 (try --help)" ;;
esac

[[ "$LIMIT_C" =~ ^[0-9]+$ ]] || die "LIMIT_C must be an integer, got '$LIMIT_C'"
[[ "$MEM_FLOOR_GB" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "MEM_FLOOR_GB must be a number, got '$MEM_FLOOR_GB'"
MEM_FLOOR_KB="$(awk -v g="$MEM_FLOOR_GB" 'BEGIN { printf "%d", g * 1000000 }')"   # decimal GB, as in the original setup

if [[ -z "$HWMON" ]]; then
  for h in /sys/class/hwmon/hwmon*; do
    if [[ -r "$h/name" && "$(cat "$h/name")" == "amdgpu" && -r "$h/temp1_input" ]]; then
      HWMON="$h"; break
    fi
  done
fi
[[ -n "$HWMON" && -r "$HWMON/temp1_input" ]] || die "no readable amdgpu hwmon temp1_input found (is the amdgpu driver loaded?)"

GTT_FILE=""
for c in /sys/class/drm/card*/device; do
  if [[ -r "$c/mem_info_gtt_used" ]]; then GTT_FILE="$c/mem_info_gtt_used"; break; fi
done

read_temp_c() { echo $(( $(cat "$HWMON/temp1_input") / 1000 )); }
read_mem_kb() { awk '/^MemAvailable:/ { print $2 }' /proc/meminfo; }
read_gtt_mib() { if [[ -n "$GTT_FILE" ]]; then echo $(( $(cat "$GTT_FILE") / 1048576 )); else echo 0; fi; }
stamp() { date '+%F %T'; }

if [[ "$ONCE" == "1" ]]; then
  label="$(cat "$HWMON/temp1_label" 2>/dev/null || echo '?')"
  mem_kb="$(read_mem_kb)"
  echo "hwmon:        $HWMON (name=amdgpu, temp1_label=$label)"
  echo "temperature:  $(read_temp_c) C (trip at >= $LIMIT_C C)"
  echo "mem available: $(awk -v m="$mem_kb" 'BEGIN { printf "%.1f", m / 1048576 }') GiB (trip below $MEM_FLOOR_GB GB = $MEM_FLOOR_KB kB)"
  echo "gtt in use:   $(read_gtt_mib) MiB (${GTT_FILE:-not found})"
  echo "would stop:   $GUARD_SERVICE (systemctl --user)"
  echo "log dir:      $LOG_DIR"
  exit 0
fi

# Stop the service. On success the guard's job is done (the service is PartOf-linked to it,
# so it goes down with the model). On failure keep watching and retry.
trip() {
  echo "$(stamp) TRIP $1: stopping $GUARD_SERVICE" >> "$LOG_DIR/guard-trips.log"
  if systemctl --user stop "$GUARD_SERVICE"; then
    exit 0
  fi
  echo "$(stamp) ERROR: could not stop $GUARD_SERVICE, will retry" >> "$LOG_DIR/guard-trips.log"
  sleep 4
}

mkdir -p "$LOG_DIR"
echo "$(stamp) guard start: hwmon=$HWMON limit=${LIMIT_C}C mem_floor=${MEM_FLOOR_GB}GB service=$GUARD_SERVICE" >> "$LOG_DIR/monitor.log"

i=0
while true; do
  t="$(read_temp_c)"
  m="$(read_mem_kb)"
  if (( i % 5 == 0 )); then
    echo "$(stamp) edge_c=$t memavail_gib=$(awk -v m="$m" 'BEGIN { printf "%.1f", m / 1048576 }') gtt_used_mib=$(read_gtt_mib)" >> "$LOG_DIR/monitor.log"
  fi
  if (( t >= LIMIT_C )); then
    trip "edge_c=$t >= $LIMIT_C"
  elif (( m < MEM_FLOOR_KB )); then
    trip "memavail_kb=$m < $MEM_FLOOR_KB"
  fi
  i=$((i + 1)); sleep 1
done
