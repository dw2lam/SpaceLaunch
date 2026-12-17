#!/bin/zsh
# Usage: scripts/selftest.sh <area> [extra args…]
# Builds a separate TEST copy of the app (build/test/SpaceLaunch.app, same signature and bundle
# id, so it has the same permissions) and runs `--selftest <area>` in it. Never touches the
# SpaceLaunch the owner is running. A lock serializes concurrent callers.
set -uo pipefail
cd "$(dirname "$0")/.."
AREA="$1"; shift
LOCK=/private/tmp/claude-501/s/711202624415/scratchpad/selftest.lock
OUT=/private/tmp/claude-501/s/711202624415/scratchpad/selftest-$AREA.txt
until mkdir "$LOCK" 2>/dev/null; do sleep 3; done
trap 'rmdir "$LOCK" 2>/dev/null' EXIT
mkdir -p build/test
APP=build/test/SpaceLaunch.app ./make-app.sh release > /private/tmp/claude-501/s/711202624415/scratchpad/selftest-build.log 2>&1 || { echo "BUILD FAILED:"; grep -E "error:" /private/tmp/claude-501/s/711202624415/scratchpad/selftest-build.log | sort -u | head -20; exit 1; }
rm -f "$OUT"
open -W -n build/test/SpaceLaunch.app --args --selftest "$AREA" --out "$OUT" "$@" &
for i in $(seq 1 180); do [ -s "$OUT" ] && break; sleep 1; done
sleep 0.5
cat "$OUT" 2>/dev/null || echo "NO OUTPUT (timed out after 180 s)"
