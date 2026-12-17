#!/bin/zsh
# SpaceLaunch benchmark: runs a fixed task suite through the real app (so it uses SpaceLaunch.app's
# Screen Recording / Accessibility grants) and records wall time, turns, actions,
# screenshots, tokens and cost per task.
#
#   scripts/bench.sh [tier ...]            # default: fast balanced
#   PILOT_BENCH_SHOTS_ONLY=1 scripts/bench.sh fast   # screenshot-only baseline (no AX tools)
#
# It drives your real Mac: don't touch the mouse/keyboard while it runs (touching pauses
# the task, Esc Esc stops it). Results: bench-results/<timestamp>/*.json + summary.tsv
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/SpaceLaunch.app"
[[ -d $APP ]] || { echo "Build first: ./make-app.sh"; exit 1; }

# Refuse to run on a locked screen (synthetic input would go to the lock screen).
if ioreg -n Root -d1 | grep -q "\"CGSSessionScreenIsLocked\"=Yes"; then
  echo "Screen is locked; not running."; exit 1
fi

TIERS=(${@:-fast balanced})
STAMP=$(date +%Y%m%d-%H%M%S)
OUT=bench-results/$STAMP
mkdir -p "$OUT"
FIX=/tmp/space-launch-bench
EXTRA=()
[[ "${PILOT_BENCH_SHOTS_ONLY:-0}" == 1 ]] && EXTRA+=(--screenshot-only)

reset_fixtures() {
  rm -rf "$FIX"; mkdir -p "$FIX/rename"
  for i in 1 2 3 4 5; do echo "photo $i" > "$FIX/rename/IMG_00$i.txt"; done
  cat > "$FIX/sales.txt" <<'TXT'
Quarterly sales report
Q1 revenue: 1200
Q2 revenue: 1850
Q3 revenue: 2100
Q4 revenue: 2675
TXT
  /usr/sbin/cupsfilter "$FIX/sales.txt" > "$FIX/sales.pdf" 2>/dev/null || true
}

typeset -A TASKS
TASKS=(
  textedit "Open TextEdit, create a new document, type 'SpaceLaunch benchmark line', and save it as plain text to /tmp/space-launch-bench/note.txt. Then close the document."
  rename   "In Finder, rename every file in /tmp/space-launch-bench/rename to the pattern trip-01.txt, trip-02.txt, … in their current name order."
  settings "Open System Settings and find the setting that controls how long before the display turns off on battery. Tell me its current value. Then quit System Settings."
  pdf      "Open /tmp/space-launch-bench/sales.pdf, read the four quarterly revenue numbers, and put them in a new Numbers spreadsheet with a header row (Quarter, Revenue). Save it as /tmp/space-launch-bench/sales.numbers."
  safari   "In Safari, search the web for 'population of Toronto' and copy the first number you find for the population to the clipboard. Tell me the number."
)

verify() {
  case $1 in
    textedit) [[ -f $FIX/note.txt ]] && grep -q "SpaceLaunch benchmark line" $FIX/note.txt ;;
    rename)   [[ $(ls $FIX/rename | grep -c '^trip-0[1-5]\.txt$') == 5 ]] ;;
    settings) true ;;  # answer-only; check the reply in the JSON
    pdf)      [[ -e $FIX/sales.numbers ]] ;;
    safari)   pbpaste | grep -qE '[0-9]' ;;
  esac
}

printf "tier\ttask\tok\tseconds\tturns\tactions\tshots\tcost_usd\tfinal_tier\n" > "$OUT/summary.tsv"
for tier in $TIERS; do
  for name in textedit rename settings pdf safari; do
    reset_fixtures
    f="$OUT/$tier-$name.json"
    echo "▶ $tier / $name"
    open -W -n "$APP" --args --task "${TASKS[$name]}" --tier "$tier" --out "$PWD/$f" "${EXTRA[@]}"
    ok=no; verify $name && ok=yes
    python3 - "$f" "$tier" "$name" "$ok" >> "$OUT/summary.tsv" <<'PY'
import json, sys
f, tier, name, ok = sys.argv[1:]
try:
    d = json.load(open(f))
except Exception as e:
    print(f"{tier}\t{name}\terror\t\t\t\t\t\t"); sys.exit()
print(f"{tier}\t{name}\t{ok}\t{d['seconds']:.1f}\t{d['turns']}\t{d['actions']}\t{d['screenshots']}\t{d['cost_usd']:.4f}\t{d['final_tier']}")
PY
    osascript -e 'tell application "TextEdit" to quit saving no' -e 'tell application "Numbers" to quit saving no' >/dev/null 2>&1 || true
  done
done
column -t -s $'\t' "$OUT/summary.tsv"
