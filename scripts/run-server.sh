#!/usr/bin/env bash
# Run llama-server for Qwen4-35B-A3B (Unsloth GGUF, MTP + vision) on AMD Strix Halo.
#
#   llama-server  -> 127.0.0.1:$BACKEND_PORT
#   socat         -> 127.0.0.1:$PORT (and, optionally, <tailnet ip>:$PORT)
#
# Configuration comes from the environment, then serve.env next to this script
# (override with SERVE_ENV=/path), then the defaults below. See config/serve.env.example.
#
# Usage: run-server.sh [--print-cmd]
#   --print-cmd  validate files, print the llama-server command and exit (no GPU use)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVE_ENV="${SERVE_ENV:-$SCRIPT_DIR/serve.env}"
# shellcheck source=/dev/null
[[ -f "$SERVE_ENV" ]] && source "$SERVE_ENV"

INSTALL_DIR="${INSTALL_DIR:-$HOME/qwen4-llama}"
BIN_DIR="${BIN_DIR:-$INSTALL_DIR/bin/us-rocm}"
MODEL_DIR="${MODEL_DIR:-$INSTALL_DIR/models/unsloth-Qwen4-35B-A3B-GGUF}"
QUANT="${QUANT:-UD-Q8_K_XL}"
MMPROJ="${MMPROJ:-mmproj-BF16.gguf}"
ALIAS="${ALIAS:-Qwen4-35B-A3B}"
CTX="${CTX:-262144}"
PARALLEL="${PARALLEL:-2}"
DRAFT_N="${DRAFT_N:-2}"
CACHE_RAM="${CACHE_RAM:-4096}"
EXTRA_ARGS="${EXTRA_ARGS:-}"
PORT="${PORT:-8080}"
BACKEND_PORT="${BACKEND_PORT:-8081}"
PROXY="${PROXY:-1}"
TAILNET_IP="${TAILNET_IP:-}"
TAILNET_WAIT_SECS="${TAILNET_WAIT_SECS:-360}"

die() { echo "run-server: $*" >&2; exit 1; }

PRINT_ONLY=0
case "${1:-}" in
  "") ;;
  --print-cmd) PRINT_ONLY=1 ;;
  -h|--help) sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die "unknown argument: $1 (try --help)" ;;
esac

[[ -x "$BIN_DIR/llama-server" ]] || die "no llama-server in BIN_DIR=$BIN_DIR (run scripts/install-llama.sh)"
MODEL_FILE="$(compgen -G "$MODEL_DIR/$QUANT/*-00001-of-*.gguf" | head -n1 || true)"
[[ -n "$MODEL_FILE" ]] || MODEL_FILE="$(compgen -G "$MODEL_DIR/$QUANT/*.gguf" | head -n1 || true)"
[[ -n "$MODEL_FILE" && -f "$MODEL_FILE" ]] || die "no GGUF found under $MODEL_DIR/$QUANT (run scripts/download-model.sh)"
if [[ "$MMPROJ" != "none" ]]; then
  [[ -f "$MODEL_DIR/$MMPROJ" ]] || die "missing $MODEL_DIR/$MMPROJ (run scripts/download-model.sh, or set MMPROJ=none)"
fi
if [[ "$PROXY" == "1" ]]; then
  command -v socat >/dev/null 2>&1 || die "socat is required when PROXY=1 (sudo pacman -S socat), or set PROXY=0"
  LISTEN_PORT="$BACKEND_PORT"
else
  LISTEN_PORT="$PORT"
fi

args=(
  --model "$MODEL_FILE"
  --alias "$ALIAS" --host 127.0.0.1 --port "$LISTEN_PORT"
  # Memory-map the weights and read the huge per-layer (n-gram / "engram") embedding table
  # from disk on demand, keeping it on the CPU side instead of in GPU-visible memory.
  --load-mode mmap --lazy-mode on -ot per_layer_token_embd=CPU
  --n-gpu-layers all --flash-attn on
  # One KV pool of CTX tokens shared by PARALLEL slots (each slot can use all of it).
  --ctx-size "$CTX" --parallel "$PARALLEL" --kv-unified
  # Multi-token prediction: the model's own MTP head drafts DRAFT_N tokens per step.
  --spec-type draft-mtp --spec-draft-n-max "$DRAFT_N"
  # Qwen's recommended sampling for thinking mode.
  --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0
  --cache-ram "$CACHE_RAM" --metrics
)
[[ "$MMPROJ" != "none" ]] && args+=(--mmproj "$MODEL_DIR/$MMPROJ")
if [[ -n "$EXTRA_ARGS" ]]; then
  # shellcheck disable=SC2206  # intentional word splitting of a user-supplied flag string
  args+=($EXTRA_ARGS)
fi

export LD_LIBRARY_PATH="$BIN_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
# Kept from the original working setup (SDMA copy engines off). Not A/B tested here.
export HSA_ENABLE_SDMA=0

if [[ "$PRINT_ONLY" == "1" ]]; then
  printf 'LD_LIBRARY_PATH=%q HSA_ENABLE_SDMA=0 %q' "$LD_LIBRARY_PATH" "$BIN_DIR/llama-server"
  printf ' %q' "${args[@]}"; echo
  [[ "$PROXY" == "1" ]] && echo "socat: 127.0.0.1:$PORT -> 127.0.0.1:$BACKEND_PORT${TAILNET_IP:+ (+ tailnet listener: $TAILNET_IP)}"
  exit 0
fi

resolve_tailnet_ip() {
  case "$TAILNET_IP" in
    "") ;;
    auto) if command -v tailscale >/dev/null 2>&1; then tailscale ip -4 2>/dev/null | head -n1; fi ;;
    *) printf '%s\n' "$TAILNET_IP" ;;
  esac
}
ip_is_local() {
  local addrs
  addrs="$(ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1)"
  grep -qxF "$1" <<<"$addrs"
}

# shellcheck disable=SC2329  # invoked via the EXIT trap
cleanup() {
  local pids=()
  mapfile -t pids < <(jobs -p)
  (( ${#pids[@]} == 0 )) || kill "${pids[@]}" 2>/dev/null || true
}
trap cleanup EXIT

if [[ "$PROXY" == "1" ]]; then
  socat "TCP-LISTEN:$PORT,bind=127.0.0.1,fork,reuseaddr" "TCP:127.0.0.1:$BACKEND_PORT" &
  if [[ -n "$TAILNET_IP" ]]; then
    # At boot the tailnet address often shows up after this unit starts, so wait for it.
    (
      deadline=$((SECONDS + TAILNET_WAIT_SECS))
      while (( SECONDS < deadline )); do
        ip="$(resolve_tailnet_ip || true)"
        if [[ -n "$ip" ]] && ip_is_local "$ip"; then
          echo "run-server: tailnet listener on $ip:$PORT" >&2
          exec socat "TCP-LISTEN:$PORT,bind=$ip,fork,reuseaddr" "TCP:127.0.0.1:$BACKEND_PORT"
        fi
        sleep 2
      done
      echo "run-server: WARNING: TAILNET_IP=$TAILNET_IP never appeared within ${TAILNET_WAIT_SECS}s; no tailnet listener" >&2
    ) &
  fi
fi

rc=0
"$BIN_DIR/llama-server" "${args[@]}" || rc=$?
exit "$rc"
