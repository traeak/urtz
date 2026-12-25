#!/usr/bin/env bash
# Differential sweep: regenerate each oracle with real collision, then diff
# the native module against it.  Prints one line per scenario as
#   map/scenario  missing/extra/order/value
# Usage: tools/sweep.sh [map ...]   (default: the four maps wired so far)
set -u
cd "$(dirname "$0")/.." || exit 1

MAPS=("${@:-firingrange mandolin abbey austria}")
read -r MAPS <<< "${MAPS[*]}"

ORACLE_DIR=${ORACLE_DIR:-/tmp/oracles}
mkdir -p "$ORACLE_DIR"

printf '%-24s %s\n' "scenario" "missing/extra/order/value"
printf '%-24s %s\n' "--------" "-------------------------"
for m in $MAPS; do
  for sc in boot shot live move ffa ctf dmg; do
    o="$ORACLE_DIR/${m}_${sc}.jsonl"
    # Only regenerate if missing, or if the caller forces it.
    if [ ! -s "$o" ] || [ -n "${REGEN:-}" ]; then
      ./zig-out/bin/qvmrec extracted/pk3/vm/qagame.qvm "$o" "$sc" "ut4_$m" >/dev/null 2>&1 || continue
    fi
    # qvmdiff reports on stderr, so capture 2>&1, not 2>/dev/null.
    out=$(URTMAP="maps/ut4_$m.bsp" ./zig-out/bin/qvmdiff "$o" "/tmp/native_${m}_${sc}.jsonl" "ut4_$m" "$sc" 2>&1)
    line=$(printf '%s\n' "$out" | grep '^qvmdiff:' | tail -1 | sed 's/^qvmdiff: //')
    [ -n "$line" ] && printf '%-24s %s\n' "$m/$sc" "$line"
  done
done
