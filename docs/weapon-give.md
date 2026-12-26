# `give`, cheats, and what firing still needs

**Scenario.** `wpn` (recorder + `qvmdiff`): connect → join red → frame 3 `give
<weapon>` → frames 5+ hold attack → 27 frames.  `QVMREC_WPN=<item>` picks the
item (default `mg`); `QVMREC_CHEATS=1` prefixes a `setg sv_cheats 1`.  Both sides
run the same script, so their traces are comparable.  Now in `tools/sweep.sh`.

**Where the port stands.** `qagame_native.zig` classifies weapons (`itemByTag`,
`WeaponClass`, the fire/reload/spread speed scales) and nothing else about them:
there is no fire path, no hitscan/bullet spawn, no ammo or `attackTime`.  So the
scenario was built to check what DOES exist, and it found two real rules.

## Rule 1 — `give` is a cheat command

With `sv_cheats` off the game refuses `give` **before reading the item name**:
the oracle goes `G_ARGV` (command) → `G_SEND_SERVER_COMMAND` → `G_GET_USERCMD`,
with **no second `G_ARGV`**.  Reproduce the order and the payload exactly:

```c
trapSendServerCommand(cn, "print \"Cheats are not enabled on this server.");
```

Note there is no closing quote in the payload — the diff is string-exact, so
guessing the punctuation shows up as a failure.  Reading the item first, then
checking the flag, diverges on trap ORDER even if the message is right.

## Rule 2 — `setg` writes game cvars only

`setg sv_cheats 1` does nothing in the QVM: it reads its arguments and emits **no
`G_CVAR_SET`** (mandolin wpn, both sides asked to enable cheats).  The port used
to accept any registered name, so it wrote the cvar and inserted a `G_CVAR_SET`
the oracle never made — a trap-order divergence, easy to misread as a physics bug.
Restricting the write to a registered `g_`-prefixed name makes all four maps exact.

## Verified state

`wpn` is exact — 0 missing, 0 extra, 0 order, 0 value — on firingrange, mandolin,
abbey and austria, both with and without the `QVMREC_CHEATS` prefix (identical,
because of Rule 2).

## Still unexercised: actually firing

Because `setg` cannot raise `sv_cheats`, no scenario has ever reached the fire
path.  To get there, set the flag when the module loads (`+set sv_cheats 1` at
engine start, or a recorder that seeds the cvar before `GAME_INIT`) — not from the
console mid-session.  Until then "weapons" in the port means classification only,
and the first real weapon work is `WP_FireWeapon` → bullet spawn → hit tracing.

## Method note

The first version of this scenario reported 9 value diffs on three maps.  Those
were not game logic: the new branch in `qvmdiff` had not called `pinSpawn`, so the
port used its placeholder spawn while the oracle used the one `G_PickPlayerStart`
picked, and every trace differed by a constant translation.  Same shape, same
fractions, different coordinates.  Check that a divergence is a *translation*
before believing it is physics — and note the port still has no
`G_PickPlayerStart`, which the harness papers over.
