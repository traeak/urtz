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

printf '%-24s %s\n' "scenario" "missing/extra/order/value   (+ ulp-noise count)"
printf '%-24s %s\n' "--------" "-------------------------   -----------------"
for m in $MAPS; do
  # "wpn" drives `give <weapon>` + held attack, recorded WITHOUT QVMREC_CHEATS:
  # sv_cheats cannot be turned on from the console (setg is game-cvar-only), so both
  # sides take the rejection path and the scenario checks that, plus pmove while
  # attacking. It is now GREEN (0/0/1/0 on all four maps) - the give refusal, the
  # advancing-serverTime freeze accounting, and the first-think-after-spawn shape are
  # all ported.  docs/weapon-give.md and docs/spawn-freeze.md.
  # "fire" is wpn with the firing knobs on (cheats, g_gametype 0, give all, attack
  # tapped, 120 frames): 30 bullet traces per oracle. It is mostly green now — 6 missing
  # on every map, all G_LOCATE_GAME_DATA from free-list state — but still red, so it stays
  # annotated. Read docs/weapon-give.md's firing section before touching fireWeapon: the
  # spread law, ammo, damage and hit effects are deliberately NOT modelled, and the third
  # LINKENTITY on a shot frame is the frame's own relink, not the shot's.
  for sc in boot shot live move ffa ctf dmg wpn fire; do
    o="$ORACLE_DIR/${m}_${sc}.jsonl"
    # Only regenerate if missing, or if the caller forces it.  Worth forcing once in a
    # while: the recorder changed how it writes payloads (embedded newlines are now
    # escaped onto one line), and an old oracle makes every multi-line payload read as
    # truncated, which inflates the value-diff count of every scenario.  wpn's 74 were
    # purely that artifact; dmg's 21 were not.  See docs/spawn-freeze.md.
    if [ ! -s "$o" ] || [ -n "${REGEN:-}" ]; then
      ./zig-out/bin/qvmrec extracted/pk3/vm/qagame.qvm "$o" "$sc" "ut4_$m" >/dev/null 2>&1 || continue
    fi
    # qvmdiff reports on stderr, so capture 2>&1, not 2>/dev/null.
    out=$(URTMAP="maps/ut4_$m.bsp" ./zig-out/bin/qvmdiff "$o" "/tmp/native_${m}_${sc}.jsonl" "ut4_$m" "$sc" 2>&1)
    line=$(printf '%s\n' "$out" | grep 'missing,' | tail -1 | sed 's/^qvmdiff: //')
    # Trace fields that differ by at most two float32 ulp at their own magnitude.
    # Printed alongside, never merged in: a run can be clean and still have these.
    near=$(printf '%s\n' "$out" | grep 'within 2 f32 ulp' | sed 's/^qvmdiff: //;s/ (not counted)//')
    [ -n "$line" ] && printf '%-24s %s   %s\n' "$m/$sc" "$line" "$near"
  done
done
