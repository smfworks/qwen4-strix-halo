#!/usr/bin/env bash
# Install the run/guard/smoke scripts into INSTALL_DIR and the two systemd *user* units into
# UNIT_DIR. Idempotent and non-destructive: an existing serve.env is never overwritten, and
# unchanged files are left alone.
#
# Usage: install-services.sh [--enable] [--start] [--dry-run]
#   --enable   also `systemctl --user enable qwen4-llama.service` and `loginctl enable-linger`
#              so the model starts at boot even before anyone logs in
#   --start    also start the service now
#   --dry-run  print what would change and touch nothing
# Settings (environment):
#   INSTALL_DIR   default $HOME/qwen4-llama
#   UNIT_DIR      default ${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
#   NO_SYSTEMCTL  1 = never call systemctl/loginctl (used for testing)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_DIR="${INSTALL_DIR:-$HOME/qwen4-llama}"
UNIT_DIR="${UNIT_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user}"
NO_SYSTEMCTL="${NO_SYSTEMCTL:-0}"

die() { echo "install-services: $*" >&2; exit 1; }
log() { echo "install-services: $*"; }

ENABLE=0; START=0; DRY=0
for a in "$@"; do
  case "$a" in
    --enable) ENABLE=1 ;;
    --start) START=1 ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $a (try --help)" ;;
  esac
done

[[ "$INSTALL_DIR" == /* ]] || die "INSTALL_DIR must be an absolute path"
[[ "$INSTALL_DIR" =~ ^/[A-Za-z0-9._/+-]+$ ]] || die "INSTALL_DIR may only contain letters, digits and . _ / + - (no spaces or shell characters)"

do_run() { if [[ "$DRY" == "1" ]]; then echo "  [dry-run] $*"; else "$@"; fi; }

# install_file <src> <dest> <mode>: copy only when content differs.
install_file() {
  if [[ -f "$2" ]] && cmp -s "$1" "$2"; then
    log "unchanged: $2"
  else
    log "install:   $2"
    do_run install -D -m "$3" "$1" "$2"
  fi
}

for f in run-server.sh thermal-guard.sh install-llama.sh download-model.sh; do
  install_file "$REPO_DIR/scripts/$f" "$INSTALL_DIR/$f" 0755
done
install_file "$REPO_DIR/scripts/smoke-test.py" "$INSTALL_DIR/smoke-test.py" 0755

if [[ -f "$INSTALL_DIR/serve.env" ]]; then
  log "keeping existing $INSTALL_DIR/serve.env"
else
  log "create:    $INSTALL_DIR/serve.env (from config/serve.env.example)"
  tmp_env="$(mktemp)"
  # Bake the chosen INSTALL_DIR in as the default, so the installed scripts find their files.
  sed "s|^INSTALL_DIR=.*|INSTALL_DIR=\"\${INSTALL_DIR:-$INSTALL_DIR}\"|" "$REPO_DIR/config/serve.env.example" > "$tmp_env"
  do_run install -D -m 0644 "$tmp_env" "$INSTALL_DIR/serve.env"
  rm -f "$tmp_env"
fi

render_unit() {  # render_unit <name>: write systemd/<name>.in with INSTALL_DIR substituted
  local name="$1" tmp
  tmp="$(mktemp)"
  sed "s|@INSTALL_DIR@|$INSTALL_DIR|g" "$REPO_DIR/systemd/$name.in" > "$tmp"
  install_file "$tmp" "$UNIT_DIR/$name" 0644
  rm -f "$tmp"
}
render_unit qwen4-llama.service
render_unit qwen4-thermal-guard.service

if [[ "$NO_SYSTEMCTL" == "1" ]]; then
  log "NO_SYSTEMCTL=1: skipping systemctl/loginctl"
  exit 0
fi
command -v systemctl >/dev/null 2>&1 || die "systemctl not found"

do_run systemctl --user daemon-reload
if [[ "$ENABLE" == "1" ]]; then
  do_run systemctl --user enable qwen4-llama.service
  if ! do_run loginctl enable-linger "$(id -un)"; then
    log "WARNING: could not enable linger; run: sudo loginctl enable-linger $(id -un)"
  fi
fi
if [[ "$START" == "1" ]]; then
  do_run systemctl --user start qwen4-llama.service
fi
log "done. Status: systemctl --user status qwen4-llama.service qwen4-thermal-guard.service"
