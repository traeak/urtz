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


## Rule 3 — cheats come from the engine, before the module loads

`give` is accepted once `sv_cheats` is 1, but the flag can only arrive the way a
real server delivers it: `+set sv_cheats 1` on the command line, which means the
engine holds the cvar *before* `G_CvarRegister` runs, and `Cvar_RegisterVariable`
lets the engine's value win over the module default.  In the harness that is
`eng.preSeed("sv_cheats", "1")` ahead of `GAME_INIT` (QVMREC_CHEATS=1), on both
sides.  Two ways that look right and are not:

* `setg sv_cheats 1` — game cvars only, writes nothing (Rule 2).
* `eng.setCvar(...)` after `GAME_INIT` — the module already took the default, and
  the write is one `G_CVAR_UPDATE` pass stale, so `give` is still refused.  This
  cost a round of chasing a "the game caches the flag at load" conclusion that was
  never actually tested.

## Rule 4 — the argument count is read between the name and the item

Once accepted, the oracle's `give` goes `G_ARGV`(command) → `G_ARGC` → `G_ARGV`(item).
The port now calls `trapArgc()` and returns early when there is no item argument.
(A `give` with no argument is therefore unverified: the oracle was never observed
taking that path, so the port does the minimal thing rather than a guessed usage line.)

## Verified state

`wpn` is exact — 0 missing, 0 extra, 0 order, 0 value — on firingrange, mandolin,
abbey and austria, **both** with and without `QVMREC_CHEATS`.

## The harness, not the game, was hiding the fire path

Every `usercmd_t` the scenario sent carried `serverTime = 0`.  pmove does not care
— the movement scenarios matched identically either way — but a fire path that
measures elapsed time as `cmd->serverTime - ps->weaponStateTime` can never see a
frame pass.  Advancing it (`cmd.serverTime = f * 50`) took the oracle from 42 to 84
traces and 48 to 69 links.  So the earlier "wpn is exact on all four maps" was true
of the give/argv path and pmove under a *degenerate* usercmd; it never reached
firing, and the diff could not have shown that gap.

### Measured gap (per run, identical on all four maps, cheats on and off)

`208 missing, 0 extra, 1 order, 0 value-diff` — the logic-trap breakdown:

| trap | oracle | port | gap |
|---|---|---|---|
| G_TRACE | 84 | 42 | +42 |
| G_ENTITIES_IN_BOX | 134 | 92 | +42 |
| G_POINT_CONTENTS | 54 | 12 | +42 |
| G_SNAPVECTOR | 27 | 6 | +21 |
| G_LINKENTITY | 61 | 41 | +20 |
| G_REAL_TIME | 26 | 6 | +20 |
| G_CVAR_VARIABLE_INTEGER_VALUE | 57 | 37 | +20 |
| G_UNLINKENTITY | 8 | 7 | +1 |

`wpn` is therefore expected RED (208) in the sweep: it is a gap measurement, not a
pass criterion.  (Lib traps — MEMCPY/SIN/COS/SQRT — are not part of this: the
native side does not issue them, so they are excluded from the logic diff.)

## What `give` actually accepts (measured, not read off a name list)

Inventory changes produce *no traps at all*, so a trap diff cannot say whether a
give worked.  The instrument for it is `QVMREC_CLI0=1`, which dumps client 0's
`gclient_t` as words at two frames; diff those.  Inventory sits at
`cl+312 … cl+324`, four packed words — item bit plus a count in the top byte
(`0x64000000` = 100 rounds).  Results with `sv_cheats` on:

| give argument | inventory words changed |
|---|---|
| `knife` | 1 |
| `ammo` | 4 |
| `all` | 19 |
| `m4`, `M4`, `LR300`, `MP5K`, `G36`, `AK103`, `P90`, `COLT`, `SPAS`, `health`, `vest`, `grenade` | 0 |

So individual `give <weapon>` does not grant weapons in this build even though the
item table is full of them (`G36 AK103 LR300 MP5K UMP SR8 PSG-1 BERETTA NEGEV SPAS
GLOCK COLT MAC11 FRF1 BENELLI P90 MAGNUM TOD50` — note there is no `m4`; the M4
class is `LR300`).  `give all` does.  `class` is not a command at all here — the
oracle answers `Unknown command: class`, and the module's string pool contains no
class-system strings — so the class-loadout theory is dead.

## Firing was not reached before the usercmd fix

With cheats on the weapon is given, the attack button is held for 22 frames — and
the oracle emits *no* extra traps: same 42 traces, same 48 links, with and without
the weapon.  Tried `mg`, `m4`, `ak`, `mg42`, `ar`, `shotgun`: byte-identical trap
streams each time, so the name is not the gate.  Also tried `QVMREC_NOWARMUP=1`
(`g_doWarmup 0`, `g_warmup 0`), which does move the session configstring
`session0 = "3,..."` → `"1,..."`, i.e. the round genuinely goes live — still nothing.
Leading hypothesis is URT's class loadout restriction: `give` of an off-class weapon
is refused silently, and the userinfo in this scenario never picks a class.  The
next step is therefore a class-aware userinfo, not `WP_FireWeapon`.

That experimental config does expose a separate gap worth tracking: with the round
starting, the oracle emits a `G_PRINT` and a `G_CVAR_SET` around the round-start /
shutdown boundary that the port does not (2 missing, 1 order).  Unrelated to weapons.

## Side effect: the gentity stride is now measured

The print helper `func180796` computes an entity number as `(ent - 34091368) / 880`.
That is `ent - g_entities` over a **880-byte `gentity_t`**, which the port notes
elsewhere were unverified.  It is verified now — one division in the bytecode, not
an inference from a size.

## Method note

The first version of this scenario reported 9 value diffs on three maps.  Those
were not game logic: the new branch in `qvmdiff` had not called `pinSpawn`, so the
port used its placeholder spawn while the oracle used the one `G_PickPlayerStart`
picked, and every trace differed by a constant translation.  Same shape, same
fractions, different coordinates.  Check that a divergence is a *translation*
before believing it is physics — and note the port still has no
`G_PickPlayerStart`, which the harness papers over.
