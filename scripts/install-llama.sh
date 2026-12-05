#!/usr/bin/env bash
# Install Unsloth's prebuilt llama.cpp ROCm bundle for Strix Halo (gfx1151).
#
# The bundle is a flat tarball of llama.cpp binaries plus the ROCm/HIP runtime libraries they
# need (libamdhip64, rocBLAS, hipBLASLt, ...), so no system ROCm install is required for
# llama-server itself; run-server.sh points LD_LIBRARY_PATH at it. You still need the kernel
# amdgpu driver, /dev/kfd and membership of the "video" and "render" groups.
#
# Idempotent: re-running with the same LLAMA_TAG/LLAMA_ARCH is a no-op unless --force is given.
#
# Usage: install-llama.sh [--force] [--no-verify]
# Settings (environment):
#   INSTALL_DIR   default $HOME/qwen4-llama
#   BIN_DIR       default $INSTALL_DIR/bin/us-rocm
#   LLAMA_TAG     default b12966-mix-e49c75f  (an unslothai/llama.cpp release tag)
#   LLAMA_ARCH    default gfx1151             (Strix Halo; gfx1150 = Strix Point, gfx120X = RDNA4)
#   LLAMA_SHA256  expected tarball checksum; defaults to the pinned value for the default
#                 tag+arch, otherwise taken from the GitHub release metadata
set -euo pipefail

INSTALL_DIR="${INSTALL_DIR:-$HOME/qwen4-llama}"
BIN_DIR="${BIN_DIR:-$INSTALL_DIR/bin/us-rocm}"
LLAMA_TAG="${LLAMA_TAG:-b12966-mix-e49c75f}"
LLAMA_ARCH="${LLAMA_ARCH:-gfx1151}"
LLAMA_SHA256="${LLAMA_SHA256:-}"
PINNED_SHA256_B12966_GFX1151="99994d0cd0ee0e79bc5e08a554400201d3970dafa4cbe82e940bbbf88207fee5"

die() { echo "install-llama: $*" >&2; exit 1; }
log() { echo "install-llama: $*"; }

FORCE=0; VERIFY=1
for a in "$@"; do
  case "$a" in
    --force) FORCE=1 ;;
    --no-verify) VERIFY=0 ;;
    -h|--help) sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $a (try --help)" ;;
  esac
done

[[ "$(uname -m)" == "x86_64" ]] || die "the bundle is x86_64 only (this is $(uname -m))"
for t in curl tar sha256sum; do command -v "$t" >/dev/null 2>&1 || die "missing required tool: $t"; done

ASSET="app-${LLAMA_TAG}-linux-x64-rocm-${LLAMA_ARCH}.tar.gz"
BASE_URL="https://github.com/unslothai/llama.cpp/releases/download/${LLAMA_TAG}"
STAMP="$BIN_DIR/.installed-asset"

if [[ "$FORCE" == "0" && -f "$STAMP" && "$(cat "$STAMP")" == "$ASSET" && -x "$BIN_DIR/llama-server" ]]; then
  log "already installed: $ASSET in $BIN_DIR"
  LD_LIBRARY_PATH="$BIN_DIR" "$BIN_DIR/llama-server" --version 2>&1 | head -n 3 || true
  exit 0
fi

if [[ -z "$LLAMA_SHA256" && "$VERIFY" == "1" ]]; then
  if [[ "$LLAMA_TAG" == "b12966-mix-e49c75f" && "$LLAMA_ARCH" == "gfx1151" ]]; then
    LLAMA_SHA256="$PINNED_SHA256_B12966_GFX1151"
  else
    command -v python3 >/dev/null 2>&1 || die "python3 is needed to look up the checksum for $ASSET (or set LLAMA_SHA256, or use --no-verify)"
    log "looking up checksum for $ASSET from the GitHub release metadata"
    LLAMA_SHA256="$(curl -fsSL "https://api.github.com/repos/unslothai/llama.cpp/releases/tags/${LLAMA_TAG}" |
      ASSET="$ASSET" python3 -c '
import json, os, sys
rel = json.load(sys.stdin)
for a in rel.get("assets", []):
    if a["name"] == os.environ["ASSET"]:
        print((a.get("digest") or "").removeprefix("sha256:"))
        break
')"
    [[ -n "$LLAMA_SHA256" ]] || die "release ${LLAMA_TAG} has no asset/digest for $ASSET; check the tag/arch, or set LLAMA_SHA256, or use --no-verify"
  fi
fi

mkdir -p "$INSTALL_DIR"
WORK="$(mktemp -d "$INSTALL_DIR/.install-llama.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

log "downloading $ASSET"
quiet=(); [[ -t 2 ]] || quiet=(-sS)   # no progress bar when output is not a terminal
curl -fL "${quiet[@]}" --retry 3 --retry-delay 5 -o "$WORK/$ASSET" "$BASE_URL/$ASSET"
if [[ "$VERIFY" == "1" ]]; then
  echo "$LLAMA_SHA256  $WORK/$ASSET" | sha256sum -c --quiet - || die "checksum mismatch for $ASSET"
  log "checksum OK ($LLAMA_SHA256)"
else
  log "WARNING: checksum verification skipped"
fi

mkdir -p "$WORK/new"
tar -xzf "$WORK/$ASSET" -C "$WORK/new"
[[ -x "$WORK/new/llama-server" ]] || die "llama-server not found in the tarball"
LD_LIBRARY_PATH="$WORK/new" "$WORK/new/llama-server" --version >/dev/null 2>&1 || die "extracted llama-server does not run"
echo "$ASSET" > "$WORK/new/.installed-asset"

# Swap in the new directory. A running llama-server keeps its old files open, so this is safe
# while the service is up; restart the service to use the new build.
mkdir -p "$(dirname "$BIN_DIR")"
if [[ -e "$BIN_DIR" ]]; then
  rm -rf "$BIN_DIR.prev"
  mv "$BIN_DIR" "$BIN_DIR.prev"
  log "previous install kept at $BIN_DIR.prev"
fi
mv "$WORK/new" "$BIN_DIR"

log "installed into $BIN_DIR"
LD_LIBRARY_PATH="$BIN_DIR" "$BIN_DIR/llama-server" --version 2>&1 | head -n 3 || true
