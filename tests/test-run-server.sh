#!/usr/bin/env bash
# Test run-server.sh without a GPU: a fake llama-server (a tiny HTTP server) stands in for the
# real one, so this checks the argument list, the socat front end, the optional tailnet
# listener, shutdown cleanup and the error paths. It never loads a model.
#
# Usage: tests/test-run-server.sh
#   TEST_TAILNET_IP=<ip of this machine | auto>  also test the tailnet listener (the IP must be local)
# shellcheck disable=SC2016,SC2329,SC2015  # single-quoted bash -c bodies; functions used via check()
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
PORT="${TEST_PORT:-18180}"; BACKEND_PORT="${TEST_BACKEND_PORT:-18181}"
pids=()
cleanup() { for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$TMP"; }
trap cleanup EXIT

fails=0
ok()  { echo "ok    $*"; }
bad() { echo "FAIL  $*"; fails=$((fails + 1)); }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

# --- fixtures -----------------------------------------------------------------------------
mkdir -p "$TMP/bin" "$TMP/models/UD-Q8_K_XL" "$TMP/www"
echo pong > "$TMP/www/ping"
: > "$TMP/models/UD-Q8_K_XL/Qwen4-35B-A3B-UD-Q8_K_XL-00001-of-00002.gguf"
: > "$TMP/models/UD-Q8_K_XL/Qwen4-35B-A3B-UD-Q8_K_XL-00002-of-00002.gguf"
: > "$TMP/models/mmproj-BF16.gguf"
cat > "$TMP/bin/llama-server" <<FAKE
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$TMP/args.txt"
echo "\$LD_LIBRARY_PATH|\$HSA_ENABLE_SDMA" > "$TMP/env.txt"
port=""; while [[ \$# -gt 0 ]]; do [[ "\$1" == "--port" ]] && port="\$2"; shift; done
exec python3 -m http.server "\$port" --bind 127.0.0.1 --directory "$TMP/www"
FAKE
chmod +x "$TMP/bin/llama-server"

export SERVE_ENV=/nonexistent BIN_DIR="$TMP/bin" MODEL_DIR="$TMP/models" PORT BACKEND_PORT
export INSTALL_DIR="$TMP/install"
RUN="$REPO_DIR/scripts/run-server.sh"

wait_http() { local url="$1"; for _ in $(seq 1 50); do curl -fsS -m 2 "$url" 2>/dev/null | grep -q pong && return 0; sleep 0.2; done; return 1; }
port_closed() { ! curl -s -m 1 -o /dev/null "http://127.0.0.1:$1/ping"; }

# --- 1. --print-cmd validates and prints, starts nothing -------------------------------------
out="$("$RUN" --print-cmd)"
check "print-cmd shows the shard-1 model file" grep -q -- 'UD-Q8_K_XL-00001-of-00002.gguf' <<<"$out"
check "print-cmd shows MTP, unified KV and flash attention" bash -c 'grep -q -- "--spec-type draft-mtp" <<<"$1" && grep -q -- "--kv-unified" <<<"$1" && grep -q -- "--flash-attn on" <<<"$1"' _ "$out"
check "print-cmd shows the projector" grep -q -- 'mmproj-BF16.gguf' <<<"$out"

# --- 2. real run: socat front end -> fake backend --------------------------------------------
"$RUN" > "$TMP/run.log" 2>&1 &
RUN_PID=$!; pids+=("$RUN_PID")
check "request through socat :$PORT reaches the backend :$BACKEND_PORT" wait_http "http://127.0.0.1:$PORT/ping"
check "backend is also reachable directly" wait_http "http://127.0.0.1:$BACKEND_PORT/ping"
args="$(tr '\n' ' ' < "$TMP/args.txt")"
check "default args: ctx 262144, parallel 2, draft 2, cache-ram 4096" bash -c '[[ "$1" == *"--ctx-size 262144"* && "$1" == *"--parallel 2"* && "$1" == *"--spec-draft-n-max 2"* && "$1" == *"--cache-ram 4096"* ]]' _ "$args"
check "backend binds loopback only" bash -c '[[ "$1" == *"--host 127.0.0.1 --port '"$BACKEND_PORT"'"* ]]' _ "$args"
check "LD_LIBRARY_PATH starts with BIN_DIR and SDMA is disabled" grep -q "^$TMP/bin.*|0$" "$TMP/env.txt"
if [[ -n "${TEST_TAILNET_IP:-}" ]]; then
  kill "$RUN_PID"; wait "$RUN_PID" 2>/dev/null
  tip="$TEST_TAILNET_IP"
  [[ "$tip" == auto ]] && tip="$(tailscale ip -4 | head -n1)"
  TAILNET_IP="$TEST_TAILNET_IP" "$RUN" > "$TMP/run2.log" 2>&1 &
  pids+=("$!"); RUN_PID=$!
  check "tailnet listener answers on $tip:$PORT" wait_http "http://$tip:$PORT/ping"
fi

# --- 3. SIGTERM stops everything (no orphan socat or backend) --------------------------------
kill -TERM "$RUN_PID"; wait "$RUN_PID" 2>/dev/null
sleep 1
check "after SIGTERM the front-end port is closed" port_closed "$PORT"
check "after SIGTERM the backend port is closed" port_closed "$BACKEND_PORT"
check "no leftover socat for this test port" bash -c '! pgrep -f "[T]CP-LISTEN:'"$PORT"',bind" >/dev/null'

# --- 4. PROXY=0 binds llama-server straight to PORT, no socat ----------------------------------
PROXY=0 "$RUN" > "$TMP/run3.log" 2>&1 &
pids+=("$!"); RUN_PID=$!
check "PROXY=0 serves on PORT directly" wait_http "http://127.0.0.1:$PORT/ping"
check "PROXY=0 starts no socat" bash -c '! pgrep -f "[T]CP-LISTEN:'"$PORT"',bind" >/dev/null'
kill -TERM "$RUN_PID"; wait "$RUN_PID" 2>/dev/null

# --- 5. error paths ---------------------------------------------------------------------------
check "missing llama-server is a clear error" bash -c 'BIN_DIR=/nonexistent "$1" --print-cmd 2>&1 | grep -q "install-llama.sh"' _ "$RUN"
check "missing model is a clear error" bash -c 'MODEL_DIR=/nonexistent "$1" --print-cmd 2>&1 | grep -q "download-model.sh"' _ "$RUN"
check "MMPROJ=none drops the projector" bash -c '! MMPROJ=none "$1" --print-cmd | grep -q -- --mmproj' _ "$RUN"
check "unknown argument is rejected" bash -c '! "$1" --bogus >/dev/null 2>&1' _ "$RUN"

echo
if (( fails == 0 )); then echo "ALL PASSED"; exit 0; fi
echo "$fails FAILED"; exit 1
