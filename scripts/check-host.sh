#!/usr/bin/env bash
# Read-only preflight: is this machine ready to run the Qwen4 Strix Halo recipe?
# Prints PASS/WARN/FAIL lines and exits 1 if anything FAILed. Changes nothing.
#
# Usage: check-host.sh
# Settings (environment): INSTALL_DIR (default $HOME/qwen4-llama), NEED_GIB (disk, default 70)
set -uo pipefail

INSTALL_DIR="${INSTALL_DIR:-$HOME/qwen4-llama}"
NEED_GIB="${NEED_GIB:-70}"
fails=0
pass() { echo "PASS  $*"; }
warn() { echo "WARN  $*"; }
fail() { echo "FAIL  $*"; fails=$((fails + 1)); }

case "${1:-}" in
  "") ;;
  -h|--help) sed -n '2,7p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "check-host: unknown argument: $1" >&2; exit 2 ;;
esac

# GPU: Strix Halo reports gfx target 110501 (gfx1151) in the KFD topology.
gfx="$(cat /sys/class/kfd/kfd/topology/nodes/*/properties 2>/dev/null | awk '/^gfx_target_version/ && $2 != 0 { print $2; exit }')"
if [[ "$gfx" == "110501" ]]; then pass "GPU is gfx1151 (Strix Halo)"
elif [[ -n "$gfx" ]]; then fail "GPU gfx_target_version is $gfx, this recipe is for 110501 (gfx1151); see the README for other GPUs"
else fail "no KFD GPU found (is amdgpu loaded and /dev/kfd present?)"; fi

if [[ -r /dev/kfd && -w /dev/kfd ]]; then pass "/dev/kfd is accessible"
else fail "/dev/kfd is not accessible by $(id -un); add the user to the video and render groups and log in again"; fi
if id -nG | tr ' ' '\n' | grep -qx video && id -nG | tr ' ' '\n' | grep -qx render; then pass "user is in the video and render groups"
else warn "user is not in both the video and render groups (fine only if /dev/kfd and /dev/dri/renderD* are world-accessible)"; fi

# Memory: Q8 weights are ~58 GiB; GTT must be larger than what the model needs.
mem_gib=$(( $(awk '/^MemTotal:/ { print $2 }' /proc/meminfo) / 1048576 ))
if (( mem_gib >= 120 )); then pass "RAM: ${mem_gib} GiB"
elif (( mem_gib >= 64 )); then warn "RAM: ${mem_gib} GiB. UD-Q8_K_XL (58 GiB) is too tight; use QUANT=UD-Q4_K_XL or UD-Q6_K_XL"
else fail "RAM: ${mem_gib} GiB is too small for this recipe"; fi

gtt=""
for c in /sys/class/drm/card*/device; do
  [[ -r "$c/mem_info_gtt_total" ]] && { gtt="$(cat "$c/mem_info_gtt_total")"; break; }
done
if [[ -n "$gtt" ]]; then
  gtt_gib=$(( gtt / 1073741824 ))
  if (( gtt_gib >= 90 )); then pass "GTT (GPU-visible system memory): ${gtt_gib} GiB"
  else warn "GTT is only ${gtt_gib} GiB; add 'amdgpu.gttsize=98304 ttm.pages_limit=25165824' to the kernel command line and reboot"; fi
else warn "could not read GTT size from /sys/class/drm"; fi

# Thermal guard prerequisites.
hw=""
for h in /sys/class/hwmon/hwmon*; do
  [[ -r "$h/name" && "$(cat "$h/name")" == "amdgpu" && -r "$h/temp1_input" ]] && { hw="$h"; break; }
done
if [[ -n "$hw" ]]; then pass "amdgpu temperature sensor: $hw ($(( $(cat "$hw/temp1_input") / 1000 )) C now)"
else fail "no readable amdgpu hwmon temp1_input; the thermal guard cannot work"; fi

# Tools.
for t in curl tar sha256sum python3 socat; do
  if command -v "$t" >/dev/null 2>&1; then pass "tool: $t"; else fail "missing tool: $t"; fi
done
if command -v hf >/dev/null 2>&1; then pass "tool: hf (Hugging Face CLI)"; else warn "hf CLI not found; download-model.sh will fall back to curl"; fi
if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then pass "systemd user manager is reachable"
else warn "systemd user manager not reachable from this shell; the service units need it"; fi

# Disk.
probe="$INSTALL_DIR"
while [[ ! -d "$probe" && "$probe" != "/" ]]; do probe="$(dirname "$probe")"; done
avail_gib=$(( $(df -B1 --output=avail "$probe" 2>/dev/null | tail -n1 | tr -d ' ') / 1073741824 ))
if (( avail_gib >= NEED_GIB )); then pass "disk: ${avail_gib} GiB free where $INSTALL_DIR lives"
else fail "disk: only ${avail_gib} GiB free where $INSTALL_DIR lives (need about ${NEED_GIB})"; fi

echo "kernel: $(uname -r)"
(( fails == 0 )) && { echo "RESULT: ready"; exit 0; }
echo "RESULT: $fails check(s) failed"; exit 1
