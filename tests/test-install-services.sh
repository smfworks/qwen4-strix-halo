#!/usr/bin/env bash
# Test install-services.sh in throw-away directories, with fake systemctl/loginctl commands on
# PATH that only record their arguments, so the real user services are never touched.
#
# Usage: tests/test-install-services.sh
# shellcheck disable=SC2016,SC2329
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_DIR/scripts/install-services.sh"
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

fails=0
ok()  { echo "ok    $*"; }
bad() { echo "FAIL  $*"; fails=$((fails + 1)); }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

mkdir -p "$TMP/fakebin"
for c in systemctl loginctl; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/calls.log"\n' "$c" "$TMP" > "$TMP/fakebin/$c"
  chmod +x "$TMP/fakebin/$c"
done
export PATH="$TMP/fakebin:$PATH"
export INSTALL_DIR="$TMP/inst" UNIT_DIR="$TMP/units"

# 1. dry run changes nothing
"$SCRIPT" --dry-run --enable --start > "$TMP/dry.log" 2>&1
check "dry-run creates no files" test ! -e "$TMP/inst" -a ! -e "$TMP/units"
check "dry-run makes no systemctl calls" test ! -e "$TMP/calls.log"

# 2. install with enable + start
"$SCRIPT" --enable --start > "$TMP/run1.log" 2>&1
check "scripts installed and executable" test -x "$INSTALL_DIR/run-server.sh" -a -x "$INSTALL_DIR/thermal-guard.sh" -a -x "$INSTALL_DIR/smoke-test.py"
check "serve.env created with the chosen INSTALL_DIR baked in" grep -q "^INSTALL_DIR=\"\${INSTALL_DIR:-$INSTALL_DIR}\"" "$INSTALL_DIR/serve.env"
check "unit files rendered with no placeholder left" bash -c '! grep -q "@INSTALL_DIR@" "$1"/*.service' _ "$UNIT_DIR"
check "ExecStart points at the install dir" grep -q "^ExecStart=$INSTALL_DIR/run-server.sh" "$UNIT_DIR/qwen4-llama.service"
check "daemon-reload, enable, linger and start were requested" bash -c '
  grep -q "systemctl --user daemon-reload" "$1" && grep -q "systemctl --user enable qwen4-llama.service" "$1" &&
  grep -q "loginctl enable-linger" "$1" && grep -q "systemctl --user start qwen4-llama.service" "$1"' _ "$TMP/calls.log"

# 3. idempotent: second run reports unchanged and keeps a customised serve.env
echo "# my edit" >> "$INSTALL_DIR/serve.env"
"$SCRIPT" > "$TMP/run2.log" 2>&1
check "second run reports files unchanged" grep -q "unchanged:" "$TMP/run2.log"
check "second run keeps the edited serve.env" grep -q "^# my edit" "$INSTALL_DIR/serve.env"
check "second run without flags does not enable or start" bash -c '[[ "$(grep -c "enable\|start" "$1")" == "3" ]]' _ "$TMP/calls.log"

# 4. input validation
check "unsafe INSTALL_DIR is rejected" bash -c '! INSTALL_DIR="/tmp/a b" NO_SYSTEMCTL=1 "$1" >/dev/null 2>&1' _ "$SCRIPT"
check "relative INSTALL_DIR is rejected" bash -c '! INSTALL_DIR="rel/dir" NO_SYSTEMCTL=1 "$1" >/dev/null 2>&1' _ "$SCRIPT"

echo
if (( fails == 0 )); then echo "ALL PASSED"; exit 0; fi
echo "$fails FAILED"; exit 1
