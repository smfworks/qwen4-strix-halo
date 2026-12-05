#!/usr/bin/env bash
# Run every static check and every GPU-free test in this repo. Safe to run on a machine that is
# serving the model: nothing here touches the real service or loads a model.
#
# Usage: tests/run-all.sh
set -uo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1
rc=0

echo "== bash -n"
for f in scripts/*.sh tests/*.sh; do bash -n "$f" || rc=1; done
echo "== shellcheck"
if command -v shellcheck >/dev/null 2>&1; then shellcheck scripts/*.sh tests/*.sh || rc=1; else echo "(shellcheck not installed, skipped)"; fi
echo "== python"
python3 -m py_compile scripts/smoke-test.py || rc=1
rm -rf scripts/__pycache__
for t in tests/test-*.sh; do
  echo "== $t"
  "$t" || rc=1
done
(( rc == 0 )) && echo "ALL CHECKS PASSED" || echo "SOME CHECKS FAILED"
exit "$rc"
