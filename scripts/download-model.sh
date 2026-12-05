#!/usr/bin/env bash
# Download (and verify) Unsloth's Qwen4-35B-A3B GGUF quant plus the vision projector.
#
# Default: unsloth/Qwen4-35B-A3B-GGUF, quant folder UD-Q8_K_XL (about 58 GiB in 2 shards,
# MTP head included, BF16) and mmproj-BF16.gguf (903 MB), pinned to the revision this recipe
# was built and tested with. Expected sizes and SHA-256 hashes come from the Hugging Face API,
# so the script works for any QUANT/HF_REVISION you choose.
#
# Idempotent: files that already have the right size are not downloaded again; with
# VERIFY_SHA=1 (default) every file's SHA-256 is checked against the hash Hugging Face publishes.
# Uses the `hf` CLI when present (pip install -U "huggingface_hub[cli]"), otherwise resumable curl.
#
# Usage: download-model.sh
# Settings (environment):
#   INSTALL_DIR  default $HOME/qwen4-llama
#   MODEL_DIR    default $INSTALL_DIR/models/unsloth-Qwen4-35B-A3B-GGUF
#   MODEL_REPO   default unsloth/Qwen4-35B-A3B-GGUF
#   HF_REVISION  default 85a51187d937d87d799be9a10fa30732ee31432c (use "main" for the newest)
#   QUANT        default UD-Q8_K_XL   (e.g. UD-Q6_K_XL, UD-Q4_K_XL for smaller/faster)
#   MMPROJ       default mmproj-BF16.gguf   ("none" = skip vision)
#   VERIFY_SHA   default 1 (0 = size check only)
#   FORCE_CURL   default 0 (1 = never use the hf CLI)
#   HF_TOKEN     optional, passed through for gated or rate-limited access
#   SKIP_QUANT   default 0 (1 = fetch only the projector; used by the test-suite)
set -euo pipefail

INSTALL_DIR="${INSTALL_DIR:-$HOME/qwen4-llama}"
MODEL_DIR="${MODEL_DIR:-$INSTALL_DIR/models/unsloth-Qwen4-35B-A3B-GGUF}"
MODEL_REPO="${MODEL_REPO:-unsloth/Qwen4-35B-A3B-GGUF}"
HF_REVISION="${HF_REVISION:-85a51187d937d87d799be9a10fa30732ee31432c}"
QUANT="${QUANT:-UD-Q8_K_XL}"
MMPROJ="${MMPROJ:-mmproj-BF16.gguf}"
VERIFY_SHA="${VERIFY_SHA:-1}"
FORCE_CURL="${FORCE_CURL:-0}"
SKIP_QUANT="${SKIP_QUANT:-0}"
HF_BASE="${HF_ENDPOINT:-https://huggingface.co}"

die() { echo "download-model: $*" >&2; exit 1; }
log() { echo "download-model: $*"; }

case "${1:-}" in
  "") ;;
  -h|--help) sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die "unknown argument: $1 (try --help)" ;;
esac

for t in curl python3 sha256sum; do command -v "$t" >/dev/null 2>&1 || die "missing required tool: $t"; done
quiet=(); [[ -t 2 ]] || quiet=(-sS)   # no progress bar when output is not a terminal
AUTH=()
[[ -n "${HF_TOKEN:-}" ]] && AUTH=(-H "Authorization: Bearer $HF_TOKEN")

# Ask the Hugging Face API for "path<TAB>size<TAB>sha256" of every file we need.
list_files() {
  if [[ "$SKIP_QUANT" != "1" ]]; then
    curl -fsSL "${AUTH[@]}" "$HF_BASE/api/models/$MODEL_REPO/tree/$HF_REVISION/$QUANT" |
      python3 -c '
import json, sys
files = [f for f in json.load(sys.stdin) if f["type"] == "file" and f["path"].endswith(".gguf")]
if not files:
    sys.exit("no .gguf files found in that folder")
for f in sorted(files, key=lambda f: f["path"]):
    print("%s\t%d\t%s" % (f["path"], f["size"], f.get("lfs", {}).get("oid", "")))
'
  fi
  if [[ "$MMPROJ" != "none" ]]; then
    curl -fsSL "${AUTH[@]}" "$HF_BASE/api/models/$MODEL_REPO/tree/$HF_REVISION" |
      MMPROJ="$MMPROJ" python3 -c '
import json, os, sys
want = os.environ["MMPROJ"]
for f in json.load(sys.stdin):
    if f["path"] == want:
        print("%s\t%d\t%s" % (f["path"], f["size"], f.get("lfs", {}).get("oid", "")))
        break
else:
    sys.exit("projector %s not found in the repo" % want)
'
  fi
}

mkdir -p "$MODEL_DIR"
PLAN="$(list_files)" || die "could not list files from $HF_BASE (network, revision or name wrong?)"
[[ -n "$PLAN" ]] || die "nothing to download (SKIP_QUANT=1 and MMPROJ=none?)"

need_bytes=0
while IFS=$'\t' read -r path size _; do
  have=0; [[ -f "$MODEL_DIR/$path" ]] && have="$(stat -c %s "$MODEL_DIR/$path")"
  [[ "$have" == "$size" ]] || need_bytes=$(( need_bytes + size - have ))
done <<<"$PLAN"
avail_bytes="$(df -B1 --output=avail "$MODEL_DIR" | tail -n1 | tr -d ' ')"
if (( need_bytes > 0 )); then
  log "need to download about $(( need_bytes / 1048576 )) MiB; $(( avail_bytes / 1073741824 )) GiB free in $MODEL_DIR"
  (( avail_bytes > need_bytes + 2147483648 )) || die "not enough free disk space"
fi

fetch_one() {  # fetch_one <repo-relative path>
  local path="$1" url="$HF_BASE/$MODEL_REPO/resolve/$HF_REVISION/$1"
  mkdir -p "$MODEL_DIR/$(dirname "$path")"
  if [[ "$FORCE_CURL" != "1" ]] && command -v hf >/dev/null 2>&1; then
    log "hf download $path"
    hf download "$MODEL_REPO" "$path" --revision "$HF_REVISION" --local-dir "$MODEL_DIR" >/dev/null
  else
    log "curl $path (resumable)"
    curl -fL "${quiet[@]}" --retry 5 --retry-delay 10 -C - "${AUTH[@]}" -o "$MODEL_DIR/$path" "$url"
  fi
}

fail=0
while IFS=$'\t' read -r path size oid; do
  have=0; [[ -f "$MODEL_DIR/$path" ]] && have="$(stat -c %s "$MODEL_DIR/$path")"
  if [[ "$have" == "$size" ]]; then
    log "present, size OK: $path"
  else
    fetch_one "$path"
    have="$(stat -c %s "$MODEL_DIR/$path")"
    [[ "$have" == "$size" ]] || { echo "download-model: size mismatch for $path: have $have, want $size" >&2; fail=1; continue; }
  fi
  if [[ "$VERIFY_SHA" == "1" ]]; then
    if [[ -z "$oid" ]]; then
      log "no published SHA-256 for $path, size check only"
    else
      got="$(sha256sum "$MODEL_DIR/$path" | cut -d' ' -f1)"
      if [[ "$got" == "$oid" ]]; then
        log "sha256 OK: $path"
      else
        echo "download-model: SHA-256 mismatch for $path (got $got, want $oid); delete the file and re-run" >&2
        fail=1
      fi
    fi
  fi
done <<<"$PLAN"

(( fail == 0 )) || die "verification failed"
log "done: $MODEL_DIR"
