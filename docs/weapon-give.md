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

The payload is `print "Cheats are not enabled on this server.\n"` — VM constant
79115, read with `tools/qvm_pc.py --str 79115`.  An earlier note here claimed the
payload "has no closing quote": wrong.  The recorder wrote payloads raw, so the
`\n` the game itself appends pushed the closing quote onto the next line, where the
trace parser dropped it as a stray record — and the port, which was genuinely
missing `\n"`, looked identical.  Both are fixed: the recorder now flattens
escapes onto one record line, and the port sends the real string.  Note the diff
still would not have caught it, because the value walk stops at the first ordering
divergence and this scenario has one; "0 value-diff" only covers pairs up to that
point.  Reading the item first, then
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

The handler's own constants explain it: `give` takes a **category** — `all`,
`ammo`, `weapons`, `items`, `health` — or the item's **internal** name, which is
`ut_weapon_*`, not the display name.  Measured with the inventory instrument:

| give argument | inventory words changed |
|---|---|
| `ut_weapon_m4` / `ut_weapon_mp5k` / `ut_weapon_p90` | 2 (+23 other fields: ammo etc.) |
| `weapons` | 4 |
| `items` | 2 |
| `m4`, `M4`, `COLT`, `G36`, `MP5K` | 0 |

So `give ut_weapon_m4` does grant a rifle; `give m4` and every display name do
nothing.  With that corrected, firing is *still* not reached: 80 frames (4 s) of
held attack, `sv_cheats` on, weapon granted, round forced live — 190 traces, **all**
of them the player hull `(-15,-15,-24)`, zero bullet traces.  So the 42 extra traces
that `serverTime` produced were extra *movement*, not shots.  Remaining unknowns for
firing, in the order worth testing: what `ClientThink` gates on just before the box
queries (`cl->field_4040 == 0`), and whether the attack needs a live-round player
state the scenario never establishes (`session0` only reaches state 1 around frame 24
even with `g_warmup 0`).

**Update:** most of the 208 is not weapon code at all — it is the spawn freeze being
750 ms too long, so the port runs 14 fewer live client thinks per run.  See
`docs/spawn-freeze.md`; the per-frame scan below is the residue (58 with the freeze
skipped, 1 with the freeze removed entirely).

## The per-frame system the port is missing

Of the 208 missing traps, the first divergence is not firing at all.  `ClientThink`
(`func154089`, which also holds the pending-effect drain `func152219` / `func30550`)
calls `func148853` once per frame — 26 calls in 27 frames — guarded by
`cl->field_4040 == 0`.  That function reads `ps.origin` (`cl+20..28`), offsets it by
three fixed globals (`0x7188/0x718c/0x7190`, never written during the run, so they
are constants), and issues **two** `G_ENTITIES_IN_BOX` with content mask 1024 and a
1024-entry result list built on a 4336-byte stack frame.  `func149671` (3 calls)
does the `TRAP_MEMSET` + `G_UNLINKENTITY` that sits alongside it.

Following the scan's own filter narrows what it is *for*.  It walks the entities it
finds, converts each to a `gentity_t` with `num * 880 + 34091368` (the stride again),
and keeps only those whose `gentity_t+540` holds the magic marker
**`-487254211` (`0xe2f5173d`)**.  Eight functions reference that marker and four
store it; two of the four are 30- and 39-instruction accessors with no traps, i.e.
`IsMarked()`-style predicates.  Asking the running game which entities carry it
(`QVMREC_MARKSCAN=1`, which walks the heap at a frame and prints them) answers the
question for this scenario: **none, zero**.  So on firingrange the scan queries and
finds nothing, which is exactly why the port's absence of it shows up as bare
extra queries — 42 `G_ENTITIES_IN_BOX`, 42 `G_TRACE`, 42 `G_POINT_CONTENTS`, no
value divergence at all.  Reproducing it is therefore mostly about emitting the
queries with the right counts and order, not about whatever the marker designates —
though the marker's owner has to turn up eventually, since four functions write it.

Two caveats before porting it: the box `mins`/`maxs` are passed *in* by ClientThink
(so the constants live at that call site, not in `func148853`), and
`cl->field_4040` — the gate — is one of the fields the give path writes, so the
condition is stateful and needs its own measurement.

### Old claim, kept as a caution

Individual `give <weapon>` was earlier reported to do nothing "even though the
item table is full of names (`G36 AK103 LR300 MP5K UMP SR8 PSG-1 BERETTA NEGEV SPAS
GLOCK COLT MAC11 FRF1 BENELLI P90 MAGNUM TOD50` — note there is no `m4`; the M4
class is `LR300`).  `give all` does.  `class` is not a command at all here — the
oracle answers `Unknown command: class`, and the module's string pool contains no
class-system strings — so the class-loadout theory is dead.

## Firing IS reachable — it needed the right gametype AND a *tapped* attack button

Two independent gates, both of which look from the outside exactly like "the game refuses
to shoot":

1. **Gametype / round state.** This scenario joins one team on an objective map, so the
   round never really starts and the fire path is never entered.  Pre-seeding
   `g_gametype 0` (free for all) via `QVMREC_GAMETYPE=0` — a pre-seed, same load-time
   semantics as `sv_cheats` — produced the first bullet traces ever seen: 3 with
   `mins=(0,0,0)` among 152 player-hull traces.  `g_gametype 4` gives zero.
2. **The attack button has to be tapped, not held.** Held from frame 5, the oracle emits 3
   bullet traces across 120 frames.  Toggled per frame (`QVMREC_ATTACKPULSE=1`) it emits
   **30**.  A fire path keyed on the transition is indistinguishable from a refusal.

Measured gap for this much shooting (`give all`, tapped attack, FFA, 120 frames):

| map | oracle bullet traces | port gap |
|---|---|---|
| firingrange | 30 | **156 missing**, 0 extra, 1 order, 18 value |
| mandolin | 30 | **149 missing**, 0 extra, 1 order, 18 value |

(abbey 149, austria 156.  These fell from 182/175/175/182 when the frozen-frame think was
fixed — see `docs/spawn-freeze.md`, "Resolved: the frozen-frame think was a no-op twice
over".)

This is now a scenario of its own, **`fire`** — `wpn` with those knobs pre-set (cheats,
`g_gametype 0`, `give all`, attack tapped, 120 frames) — so it needs no special environment:

```sh
./zig-out/bin/qvmrec extracted/pk3/vm/qagame.qvm /tmp/oracles/firingrange_fire.jsonl fire ut4_firingrange
URTMAP=maps/ut4_firingrange.bsp ./zig-out/bin/qvmdiff /tmp/oracles/firingrange_fire.jsonl \
    /tmp/fire_port.jsonl ut4_firingrange fire
tools/sweep.sh firingrange        # fire is in the tracked list, annotated expected-red
```

All four maps produce 30 bullet traces in the oracle.  Measured gaps, in the same order:
**firingrange 182, mandolin 175, abbey 175, austria 182** missing, each 0 extra / 1 order /
18-19 value.  Every knob still defaults off for `wpn`, so that scenario is unaffected.

Writing `WP_FireWeapon` against that number is now meaningful: it is reproducible with one
command and it is in the sweep.  ### The per-shot trap signature (the spec for a first increment)

From the frame's `G_GET_USERCMD` to the end of the shot, the oracle does — logic traps
only, lib calls (`TRAP_SIN/COS/SQRT/MEMSET`) dropped because the native side does not
issue them and the diff ignores them:

```text
G_GET_USERCMD G_POINT_CONTENTS G_TRACE G_TRACE G_POINT_CONTENTS G_SNAPVECTOR
G_UNLINKENTITY G_TRACE G_LINKENTITY G_LINKENTITY G_LINKENTITY
```

So ~8 logic traps a shot: a ground/aim probe, the bullet trace (twice — likely the
`trap_Trace` for the shot plus the impact-decal or range-check follow-up), the view snap,
and then one unlink and three links, which is the temp-effect lifecycle around the muzzle
flash and impact.  30 shots × that shape is the 182.

A first increment should reproduce that SHAPE with correct values rather than the whole
weapon state machine.  Doing it the other way round is a trap: the current `fire` number is
18 value diffs only because the value walk stops at the first ordering divergence, so a
naive emission that fills the gaps will make the value count jump without anything being
wrong — read the ordering count first, then the values.

### Measured constants for the shot itself (30 shots, firingrange `fire`)

| quantity | value | how known |
|---|---|---|
| cast range | **16384** (`2^14`) | min observed length is exactly 16384.0; the 16384–16387.5 spread is float error in the un-normalised direction vector, so the range is a constant and the direction is not |
| trace mask | **100663297** = `0x6000001` = `CONTENTS_SOLID │ CONTENTS_MISSILECLIP │ CONTENTS_MOVEABLE` | identical for all 30 shots, i.e. `MASK_SHOT` |
| origin of the cast | the **eye**, not `ps.origin` | start `(376, 696, 61)` while the hull traces in the same frame start at `(376, 696, 23.125)` — a 37.875 offset, the standing view height |
| cadence | every 2–3 frames (100–150 ms), only on frames where the button went down | observed gap sequence `3,2,2,2,2,4,2,2,3,2,2,3,3,2,3,2,2,3,3,2,3,1,2,4,3,2,2,2,2` against a tapped button, so `fireTime` ≈ 100 ms and the tap sets, not the level, start the shot |
| spread | cone of up to **3.07°** off the mean direction | max angular deviation of the 30 unit directions from their mean |
| effect lifecycle | 1 `G_UNLINKENTITY` + 3 `G_LINKENTITY` per shot, one of them the player's own body (ent 0), one a fresh temp entity (118 seen) | per-shot window above |

### The part that will actually cost time

Shape is cheap; **values need the RNG stream**. The spread is drawn per shot, so matching
the oracle's trace endpoints — not just issuing a trace of the right mask and range — means
the port's random sequence must be at the same position as the QVM's on every firing frame.
That is the same class of work that the pmove velocity quantization and gib-vector draws
took, and it is why the fire path should be attempted as its own session: fire timing, the
round-state gate, eye origin, `AngleVectors`, the spread draw, the trace, ammo, and the temp
entity numbers are each independently checkable, but the spread ties them together through
one shared sequence.

### The call chain to a shot (read out of the QVM, not guessed)

Correlating trap ordinals to pcs in a firing run (30 bullet traces, **one** issuing pc):

```text
ClientThink (func154089)
  └─ func151254        attack dispatch — 120 calls, one per frame, in EVERY gametype
       └─ [switch on the weapon number]   ← the gate lives between entry and here
            └─ func289235   WP_FireWeapon     — 30 calls in gt 0, ZERO in gt 1/2/3/4/6
                 └─ func291641  bullet fire   — 30 calls; every bullet trace is pc 0xd35f4
```

The switch reads the weapon number as `*(cl + 112 + ((idx & 1) << 2))` — the client's
**two-slot weapon array** — and **31** is the value whose branch reaches `WP_FireWeapon`
(the other cases branch to their own handlers, so this is a per-weapon dispatch, not a
gametype test).  Before the switch the routine also stores `cl+4140 = 0` and `cl+4328 = 1`
around the call.

Two measurements that narrow where the gate is *not*:

* the give works in CTF too — `QVMREC_CLI0` shows **7 inventory words changed with identical
  values** in gt 0 and gt 3 — so the weapon is held in both;
* `func36717`, the RNG, is called **180 times in gt 0 and 25 in gt 3**.  About five draws per
  shot, so the run reaches the spread code 30 times in FFA and never in CTF.

That RNG count is a useful instrument on its own: "180 draws" says the fire path was entered
for every shot; any implementation that lands near 25 has stopped short of it.  Whole-gclient
word churn also differs (51 words changed in gt 0 vs 37 in gt 3), so the two runs are
diverging in client state well before the bullet.

What is still not known: the exact predicate.  It is inside `func151254` upstream of the
weapon switch, it is not `give`/inventory, and it is not the round `session0` field (gt 3
reaches state 1, gt 0 stays at 0, and only 0 fires).  The way to finish it is branch-level,
not more black-box probing: read the entry block of `func151254` and the guard that precedes
the dispatch, or watch the two weapon-slot words at `cl+112`/`cl+116` per frame in both
gametypes and see which one the CTF run leaves empty.

## CORRECTION: `cl+112/+116` is mostly a *consequence* of firing, not the gate

The section below concluded that firing was blocked because the current-weapon slots were
never filled.  Watching who writes them says otherwise.  A store watchpoint on
`gclient+112` (base 101536, so address 101648) gives **one** writing pc — `func29913`, which
is just a setter (`cl->weapon[(cl+108)&1] = arg`) — and counting its callers:

| caller | what it is | calls, gt 0 | calls, gt 3 |
|---|---|---|---|
| `func54475` | the shot handler (same routine that queues the fire event) | **30** | 0 |
| `func39238` | item/weapon selection | 4 | 0 |

30 of the 34 writes come from the firing path itself, so the slot mirror *tracks* shots.  The
first store (0 → 31, ms=400) lands on the first shot's frame, not before it.  Only the 4
`func39238` calls precede or accompany selection — and those are also zero in gt 3, which is
where the real divergence is.

## The actual divergence point: `func50746`

Counting one level up, bisected by call counts per gametype:

```text
func50746   121 calls in gt 0 AND 121 in gt 3   ← runs every frame in both
   └─ func39238   4 calls in gt 0, 0 in gt 3    ← the branch that selects/equips
        └─ func29913  (the slot setter)
```

So `func50746` executes identically in both gametypes and takes a different branch *inside*
it.  Its guard window before that call reads the **inventory words** — `*(base + 312)` is the
offset this note measured independently from `QVMREC_CLI0`, indexed by `*(base + 144) << 2`,
masked `& 0xFF` — and dispatches on item numbers (it compares against 27 and passes 29):

```text
   v = (cl[144<<2] + cl[312]) & 0xFF
   if (v == 27) goto elsewhere
   *(globals+204) = 0
   func39238(29, ent)          ← selects/equips item 29
```

That shape — scan owned items, pick one — reads like the "select a weapon I actually have"
routine rather than a gametype test, and the gametype dependence must be earlier in
`func50746` than this window.  Where this leaves the work, concretely:

1. Find the branch inside `func50746` that skips the selection block when the gametype is
   round-based.  It is not the inventory (identical in both), not `give`, and not `session0`.
2. Until then, `fire` (FFA only) is the correct scope for weapon work, and the 182/175/175/182
   numbers are the FFA numbers — do not generalise them to other gametypes.

## Superseded conclusion, kept because the reasoning was reasonable

## Where the predicate hunt stands (negative result, so the trail is not misread)

`func50746` runs once per frame in both gametypes and reaches the equipper only in
free-for-all, so the branch is inside it.  Four conditional jumps before the selection block
skip past it; all four test offsets 20 / 64 / 220 off the pointer held at global `0x2166CA0`.

Reading that pointer at runtime kills the obvious reading: it returns **67 103 428 /
67 108 380**, i.e. addresses in the VM stack region (`dataMask+1` = 67 108 864), not a
persistent level struct — and the fields at +20/+64/+220 came back **identical in g_gametype 0
and 3**, so they do not explain the divergence.  A temporary probe that printed those fields
was added and then removed again for exactly that reason: leaving a `LVL +220=…` line in the
harness invites a later reader to treat stack noise as a level field.

What that means for whoever picks this up: black-box probing is exhausted for this question.
`func50746` is ~2 300 instructions and the guard needs an actual CFG/decompile pass — track
which local holds what into the four compares, not the raw operand columns.  Everything else
established here (the call chain, the 182/175/175/182 FFA-only gap, the RNG-draw signature of
180 vs 25, and the shot constants) stands on measurements and does not depend on resolving
this predicate, because `fire` runs in free-for-all.

## The "fire gate" is not about firing — it is about *equipping*

Watching the two weapon-slot words the dispatch switch reads, frame by frame in both
gametypes (`QVMREC_FREEZEWATCH` now prints `cl+112`/`cl+116` next to the spawn fields):

```text
gt=0 (FFA)   f=8    wpn0=0  wpn1=0   c4328=0
             f=9    wpn0=31 wpn1=0   c4328=1     ← weapon 31 equipped
             f=12   wpn0=31 wpn1=31  c4328=1     ← second slot filled too
gt=3 (CTF)   f=8 … f=120:  wpn0=0  wpn1=0  c4328=0, forever
```

In CTF the weapon **is** in the inventory — identical `give` result, 7 words, same values —
but is never *selected* into the client's current-weapon slots.  `func151254`'s switch then
has nothing to dispatch on, `WP_FireWeapon` is never called, and the RNG stays at its 25
draws.  So firing was never gametype-gated: **equipping** is, in the round-start / loadout
step this port has never modelled — and this scenario joins one team, so it never gets a
round to start.

That replaces "find the predicate that blocks firing" with the right question: **what writes
`gclient+112/+116`**, and how it relates to `cl+4328`, which flips 0 → 1 on the first equip
in FFA.  Everything in the next two sections is the search that led here; kept because the
steps are the useful part.

### (Superseded) The fire gate, mapped but not explained

Same `fire` script (one client, `team red`, tapped attack, 120 frames), varying only the
pre-seeded gametype:

| `g_gametype` | bullet traces | port gap | first `session0` field |
|---|---|---|---|
| 0 (free for all) | **30** | 182 / 0 / 1 / 18 | `0` |
| 1 (1v1) | 0 | 27 / 0 / 1 / 1 | `0` |
| 2 | 0 | 27 / 0 / 1 / 1 | — |
| 3 (CTF) | 0 | 34 / 0 / 1 / 1 | `1` |
| 4 | 0 | 43 / 0 / 1 / 1 | — |
| 6 | 0 | 35 / 0 / 1 / 1 | — |

So "round-based gametypes are gated" does not explain it: gametype 1 has no rounds and still
does not fire, and its session state looks the same as the FFA run's.  Nor is session phase
the discriminator — gametype 3 reached session state `1` and gametype 0 stayed at `0`, yet
only `0` fires.  What is measured is only this: with one client on `team red`, the fire path
runs in FFA and nowhere else, and the port's gap in the non-firing gametypes is 27–43 traps,
i.e. it is *not* being asked to fire there either, which is why this is safe to leave as the
`fire` scenario's default.

Before any weapon code is written against a non-FFA gametype, the predicate has to be found
and it is a code-reading job, not a black-box one: find the `WP_WeaponUseAmmo`/`WP_FireWeapon`
call site in the QVM and see what it tests.  The tools for that now exist (`--str` resolves
the operands, `--tally` attributes traps to functions, `QVMREC_CALL` names the callers).

That ~180 is the size of the weapon subsystem for this
much shooting — fire → spread/aim → bullet trace → damage → hit events → the temp-entity
queue — and it is the first honest measurement of it.

## Superseded: why firing appeared unreachable

With cheats on the weapon is given, the attack button is held for 22 frames — and
the oracle emits *no* extra traps: same 42 traces, same 48 links, with and without
the weapon.  Tried `mg`, `m4`, `ak`, `mg42`, `ar`, `shotgun`: byte-identical trap
streams each time, so the name is not the gate.  Also tried `QVMREC_NOWARMUP=1`
(`g_doWarmup 0`, `g_warmup 0`), which does move the session configstring
`session0 = "3,..."` → `"1,..."`, i.e. the round genuinely goes live — still nothing.
Each of those was measured, and each was wrong or incomplete: the class-loadout theory died
when `Unknown command: class` came back (and no class strings exist in the module at all),
and the "wrong weapon name" theory died when `give ut_weapon_m4` was shown to write the
inventory.  The real gates were the gametype and the button edge — both harness-side, and
both in the same family as the `serverTime = 0` usercmd that hid the fire path earlier in
this note.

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

## Structural traps: one suspicion cleared, one real divergence found

Entity links and box queries are *structural* traps, so `qvmdiff` counts them as neither
missing nor extra.  That makes them easy to get wrong silently — twice over, in fact:

**Cleared.** For several turns I carried a claim that in steady state the port linked 4
entities and issued 6 box queries per frame where the game issued 1 and 3.  It was measured
with the discredited `G_GET_USERCMD` frame index and never existed.  Comparing every frame of
`wpn` on firingrange with the corrected index (131 `G_CVAR_UPDATE` per frame): the link sets
differ in **zero frames**, and `G_ENTITIES_IN_BOX` counts differ only on frames 2–6 — the
freeze window, i.e. the known residual, not a second bug.

```text
frame 14: oracle links=[0] eib=3 | port links=[0] eib=3
frame 15: oracle links=[0] eib=3 | port links=[0] eib=3
frame 16: oracle links=[0] eib=3 | port links=[0] eib=3
```

**Real, and still hidden by the same metric.** In FFA, frame 0's init burst allocates too
much:

| | links | temp entities (>100) |
|---|---|---|
| oracle | 35 | 112 113 114 116 117 118 119 120 |
| port | **37** | 112 113 114 116 117 118 119 120 **121 122** |

The objective gametype matches exactly (32 links, identical set), so this is FFA-specific.
The shape says free-list bookkeeping rather than a wrong count: the game recycles 118–120
while the port extends the high-water mark, which is what happens when fewer slots have been
freed by the time those allocations run.  The FFA path is `spawnCompletionFrom`, reached from
the `team_cs == '0'` branch of `G_ClientBegin`.  `fire` will keep reporting `0 extra` while
this is wrong, which is the point of writing it down here rather than trusting the number.

### Free for all: the port unlinks the player body three times where the game unlinks once

Same structural-blind-spot area, frame 0–1 of `fire` (FFA):

| | `G_UNLINKENTITY` in frames 0–1 |
|---|---|
| oracle | `0` |
| port | `0, 0, 0` |

Three surplus unlinks of the player's own slot (after the firing work the histogram reads
oracle 31 / port 34).  They still do not reach the headline — `fire` reports `0 extra` —
because extras stop being counted once the sequence has diverged, so this is visible only in
the per-trap table.

The companion claim made above, that the port allocates two surplus temp entities (121/122),
is **superseded**: once expired shot temporaries stopped being handed back to the free list
(`fire` reached 0 missing / 0 extra), the allocation counts match on every map.  What survives
of that observation is the three surplus ent-0 unlinks, still unexplained.

A trial explanation was tested and rejected: that `team red` is a no-op in free for all, with
CLIENT_BEGIN's FFA branch doing the only real spawn.  Making it a no-op took `ffa` from
`2 missing / 1 order / 3 value` to **2959 value diffs** and `fire` from 182 to 203 missing, so
both spawns are genuine and the surplus is recycling, not duplication.  The negative result is
recorded at the site in `handleCommand` so the same explanation is not tried twice.

Note also: four of the `ffa` oracles on disk predated the record-encoding change and were
reporting 2959 phantom value diffs for the same reason `boot` once reported 669.  All four
maps' `ffa` oracles have been re-recorded and match the long-standing baseline exactly
(firingrange 2/0/1/3, mandolin 108, abbey 96, austria 2).

### The surplus entities, located to one branch (not yet fixed)

Ordering the structural events (`link`/`unlink`/`locate`/configstring) through the FFA init
burst, both sides agree for the first 114 events — through entity 120 — and then:

```text
oracle:  L118 LOC L119 LOC L120  cs cs cs cs cs cs  L0
port  :  L118 LOC L119 LOC L120  cs cs cs  L0  cs  L0  LOC L121 LOC L122  L120
```

So the second join (`team red`, which in FFA arrives *after* CLIENT_BEGIN already spawned the
player) is where the port diverges.  The game answers it with six configstring writes and a
single relink of the existing body.  The port runs a full spawn again: an extra unlink, a
second relink, two fresh allocations (`LOC L121`, `LOC L122`) and a relink of 120 — the
surplus temp entities and the surplus unlinks, both from one place.  (The two fresh
allocations no longer reproduce: after the `free_slot` fix in the firing work, expired
temporary slots stay out of the pool and both sides allocate the same slots.  The surplus
unlinks do still reproduce.)

**This reading was tested the next turn and is WRONG.**  Implementing "a join while already
spawned does not re-spawn" made `fire` go from 182 missing to **203**, and those 21 are logic
traps (userinfo reads, server commands, pmove shape) — the game does run its own second
spawn sequence.  (`ffa` stayed exact at 2/0/1/3, so the guard was harmless there rather than
right, which is exactly how such a mistake survives a partial check.)

What is left of the observation is bookkeeping only, and all of it structural: inside that
sequence the port unlinks the player body three times to the game's one, and writes cs[21],
cs[24], cs[544] and cs[1004] twice.  (The third item that used to be in this list — the port
allocating temp entities 121/122 where the game stopped at 120 — was measured before the
firing work and no longer reproduces; see the correction in `docs/differential-state.md`
item 3.)  A previous paragraph of mine described those configstrings as ones the oracle "lacks";
counting over frames 0–1 shows both sides write them at frame 0 — the port writes them
**twice**.  Multiplicity, not presence: another place where a diff of sets instead of a diff
of sequences flatters a wrong conclusion.

So the surplus is not a logic bug and cannot be removed by skipping the join.  It is entity
numbering and release timing, and it does not move any headline number — which is the reason
to fix it on its own merits, not to chase a score.

Both candidate fixes have now been tried and rejected, with the numbers recorded at the site
in `handleCommand`.  Any further attempt must be checked against `fire` **and** `ffa` **and**
`ctf`/`live`/`move`, because a guard that is harmless on three of them can still be wrong on
the fourth — twice now a change looked fine until the scenario that exposed it was included.

## First firing increment: `fire` 147/140/140/147 → 6 on all four maps

What a shot looks like in the trap stream — one of 30 identical frames on `ut4_firingrange`,
logic traps only:

```text
GET_USERCMD POINT_CONTENTS TRACE TRACE POINT_CONTENTS SNAPVECTOR
UNLINKENTITY TRACE LINKENTITY LINKENTITY LINKENTITY
ENTITIES_IN_BOX ENTITIES_IN_BOX CVAR_VARIABLE_INTEGER_VALUE REAL_TIME ...
```

The block the port did not have is `UNLINKENTITY TRACE LINKENTITY LINKENTITY LINKENTITY`,
placed after the move (which ends at `SNAPVECTOR`) and before the frame's two entity sweeps.
Reading it: the game **unlinks the shooter** so a point sweep starting at the eye does not
begin inside the player's own `CONTENTS_BODY` box, sweeps, relinks the shooter, links one
temp entity at the impact point, and the third `LINKENTITY` is the frame's ordinary player
relink. That last point is worth the emphasis — three links per shot frame, **two** of them
contributed by the shot: relinking the shooter twice put the port 28 links ahead over 28
shots while `missing` stayed at 9, because the flat metric does not count extras once the
sequence has diverged.

What is implemented in `fireWeapon`:

* `usercmd_t.buttons` decoded, on **new commands only** — re-decoding on a repeated read
  copies the current value into `prev_buttons` and destroys the press edge. The path is
  keyed on the press *edge*: held button gives 3 shots in 120 frames, tapped gives 30.
* Gate: weapon present (`give` sets `state.weapon`; with `sv_cheats` off nothing does, so
  the `wpn` scenario stays silent) and `cmd_time_last - last_fire_time >= 200` ms. That
  interval is measured, not derived: the harness presses attack once per 100 ms and the game
  fires on every second press. This port's weapon table carries only speed and water-jump
  modifiers, so there is no attack interval to read yet.
* Sweep: point hull (`mins = maxs = 0`), `mask = MASK_SHOT = 100663297`, 16384 units from
  `ps.origin + 37.875`. Both constants measured: the longest observed displacement over the
  30 shots is 16326, and origin z 23.125 against trace start z 61.000.
* Impact entity: taken from the existing spawn free-list, so a recycled slot costs no
  `G_LOCATE_GAME_DATA` and a new high-water slot does — the same rule `spawnEntities` uses.
  Released on the **next** think, not inside the shot frame: no `unlink ent <temp>` appears
  between the shot's links and that frame's end.
* Firing also happens on the frozen frames. Two of the game's 30 shots land inside the spawn
  freeze, where the press edges occur before the release think; adding the call there took
  `fire` from 9 missing to 6 and brought both sides to 30 bullet traces.

Not modelled, deliberately, and each one is why the remaining numbers are what they are:

* **Spread law.** Only the envelope is measured (largest deflection from aim over 30 shots:
  3.07°). The mapping is two draws shaped to that envelope. Trace *endpoints* will not match
  until the random stream sits at the same position as the QVM's on each firing frame; that
  is the whole of the remaining 18–19 value diffs.
* **Damage, ammo, and hit effects.** The port does not read the trace result into anything.
* **Free-list initial state.** The game allocates 6 more new slots than the port over the run
  (`G_LOCATE_GAME_DATA` 67 vs 61): the pools start in different states, so a shot recycles a
  slot here that the game had not freed yet. Same root as the FFA surplus-entity note; that
  is where it gets fixed, not here.
* 20 surplus `G_ENTITIES_IN_BOX` and a handful of surplus srvcmd/configstring/userinfo calls
  predate this change and are visible only in the per-trap table, not in the headline number.

## Unlink is not free: `fire` reaches 0 missing / 0 extra

The last five shape diffs were `G_LOCATE_GAME_DATA`, and the cause was an assumption about
`G_FreeEntity`. The port released a shot's impact temporary by unlinking it and pushing the
slot back onto the spawn free list. That is what `G_FreeEntity` does, and the oracle's
`unlink ent N` followed by `TRAP_MEMSET N 0 880` looked like exactly that.

But compare *which entities get unlinked* over the run, oracle against port:

| slot | oracle unlinks | port unlinks |
|---|---|---|
| 118 / 119 / 121 (spawn-phase temps: step bodies, bombsites) | 7 / 7 / 5 | 2 / 1 / 1 |
| 122 … 124 | 2 each | 11 / 15 / 4 |
| 125 … 129 | 1 each | 0 |

The game allocates 122 through 129 as *fresh high-water slots* — hence the seven locates —
and unlinks each once or twice. The port, handing expired slots back, recycles 122 and 123
relentlessly and never needs a new slot. So within this trace a shot temporary's slot leaves
the pool for good: unlink happens, free does not. Meanwhile slots 118/119/121 *are* recycled
by the game, which is why the other temporaries keep `free_slot = true`.

`addPendingUnlinkAt` therefore takes a `free_slot` flag; `fireWeapon` passes `false`. Whether
URT frees the bullet effect later (round restart is the obvious candidate) is outside the
recorded window; nothing in it reuses the slot, so neither does the port.

Zig footnote: this started as a defaulted parameter, and Zig has no default function
arguments — struct fields have defaults, parameters don't — so all six call sites name the
flag explicitly.

## `fire`'s remaining value diffs are not spread — the offsets don't have the right shape

Re-measured instead of assumed. All 30 bullet traces (`|displacement| > 1000`) on
`ut4_firingrange fire`, angles derived from `end − start`; the scenario never turns, so these
offsets are the whole angular difference between the two sides:

```text
shot 0    yaw +0.00000   pitch 10.98633      <-- exactly the spawn view pitch, zero offset
shot 1    yaw +0.27563   pitch 10.96714
shot 2    yaw +0.14729   pitch 10.87705
shot 4    yaw -0.45401   pitch  9.89627
  ...
max |yaw|   2.0412            pitch range 6.5487 .. 10.9863
```

Three structural facts, and the port's placeholder formula has none of them:

1. **Yaw is symmetric** about zero (−1.94 … +2.04) and grows with shot index.
2. **Pitch is one-sided**: it starts at exactly the spawn pitch `10.986328125` — offset *zero*,
   not random — and only ever decreases, to 6.55. A symmetric random spread cannot produce a
   distribution that is bounded on one side and pinned to the aim at the first sample.
3. The port's own offsets are symmetric in *both* axes (±3.07 in yaw and ±3.07 in pitch),
   stepped by 0.10233 because they come from `(draw % 61 − 30) · 3.07/30` — a placeholder built
   to match the envelope I measured earlier. That envelope was mostly the view pitch moving, not
   spread, so the fit inherited the wrong shape.

Supporting measurement: this scenario burns **6 draws per shot** (180 draws / 30 shots, and the
`QVMREC_WATCH=21044` histogram shows a steady 8-then-4 pattern per 200 ms bucket), so the RNG is
definitely in the loop — but the first thing I found it doing in the fire path is nothing:

```text
func151254, instr 151376..151384
   OP_CONST 32767 / OP_BAND / OP_CVIF      (float)(random() & 32767)
   OP_CONST 0     / OP_MULF                * 0.0          <-- zeroed
   OP_CONST 1114636288 / OP_ADDF           + 60.0
   OP_CVFI / OP_STORE4                    → 60
   ... 0.6 stored nearby; the second site is the same shape with +30.0 and 0.3
```

A draw scaled by a value that is zero in this config — the shape of a spread factor taken from a
cvar, multiplied out. **Caveat, deliberately not glossed:** I have not established that this is
the branch the scenario's rifle actually takes. `func151254`'s identity as the attack dispatcher
came from a trap-to-function pc tally, and a 903-instruction `func291641` (the bullet path) makes
**zero** RNG calls, which is itself either evidence that the spread happens upstream or evidence
that my function attribution is off. Do not remove the port's spread term on the strength of this
paragraph alone.

So the next step is not RNG alignment — it is the **shooter's view angles per firing frame**.
The one-sided pitch starting at exactly the spawn value and decaying toward the command's zero
looks like URT's delta-angle model of the view (the same effect the ragdoll notes worked around
by hardcoding `10.986328125` for the gib). Measure `ps.viewangles[0]` across the firing frames —
`func217992` reads it at `client->ps + 152`, so a watch on that word through the fire run gives
the ground truth the port's `viewangles` must reproduce; then re-check the bullet directions with
the port's spread term zeroed, because if this config really has no random spread, the yaw
residual after the view fix is the actual spread and should be measured fresh, not inherited
from the 3.07° envelope.

## Draw-pairing search: negative, and why the arithmetic mis-led me twice

Follow-up to the section above: rather than infer the spread from the offset *distribution*
(30 samples cannot distinguish uniform from triangular — the mean/max ratios came out 0.370 and
0.395, between the 0.50 and ~0.33 those two forms predict), I tried to pair the game's actual
draws with its actual offsets, which would leave no free parameters at all. It did not resolve,
and the reasons are worth recording.

**What was searched.** Draws recovered from `QVMREC_WATCH=21044` (the RNG state word, read from
`func36717`; a draw completes on the store at pc `0x1a8d3`, value masked `& 32767`) — 180 of them
across the `fire` run. Offsets: yaw directly from each bullet's `end − start`; pitch after
removing the linear drift measured in the previous section (`dpitch = −0.10993·i − 0.27999`,
residuals symmetric −1.63/+1.71, 16 positive vs 14 negative). 2,920 fits over group sizes 3–7,
start offsets 0–44, and every ordered pair of draws inside a group — plus single-draw fits later.

**Result:** best rms 0.580° against the ~1e-4 a real law would give. No alignment explains the
offsets as a difference of two masked draws.

**Two counting errors that made the search look more thorough than it was.**

1. I announced "6 draws per shot" from 180 ÷ 30, silently assuming every draw belongs to a shot.
   The histogram in the same file already said otherwise — buckets of 3 and 21 draws at the
   start of the run. With ~24 initialisation draws, the remainder is 156 ÷ 30 = **5.2**, so
   there is no fixed per-shot group to index in the first place, and a "group of 6" can only be
   an approximation that drifts out of phase.
2. When I did try larger groups, the loop bounds `range(0, len(raw) − grp*n + 1)` went negative
   for every group ≥ 7 and produced **zero candidates without any error** — the run printed
   `0 fits tested` and then threw on `best[0]`. A scan whose candidate list can silently be empty
   reports "no signal found" in exactly the same words as "the search worked and found nothing."
   Assert the candidate count is nonzero before interpreting the best fit.

**What would settle it.** Align by time rather than by index. The `W` lines carry the mirrored
level clock, and shots happen on known frames (`level_time = f·50` with `f` even), so the draws
whose `ms` falls in a shot's frame can be selected per shot without assuming any fixed group
size — that also exposes which of the ~5.2 draws per shot belong to other consumers, which is
what broke the index alignment. Until that is done, treat the earlier `* 0.0` observation in
`func151254` as the strongest evidence about this config's spread — and the port's symmetric
±3.07° placeholder as unjustified in both sign structure and magnitude, since nothing measured
here supports it.

## Why the alignment cannot be done with the current instrumentation

The time-based retry was the right idea and failed for a measurable reason. The `W` watch lines
carry the interpreter's mirrored `frame_ms`, and I assumed those values step with the level
clock (`f·50`). They do not. The distinct stamps across the `fire` run are

```text
-1, 0, 150, 400, 550, 650, 800, 900, 1000, 1200, 1350, 1450, 1600, 1700, 1800, 2000, 2150,
2250, 2400, 2500, 2600, 2800, 2950, 3050, 3200, 3400, 3600, 3750, 3850, 4000, 4100, 4200
```

with successive gaps of 150, 100, 150, 100, 100, 200 in a repeating 800 ms cycle. So the stamp
records *where in the frame the draw happened*, not the frame itself, and a frame boundary
cannot be recovered from it. The attempt to fit "the 4 draws of each shot's frame" evaluated
**zero** candidates — every alignment was rejected by its own consistency check, which is the
outcome the assert was added to surface.

What the retry did establish, independently of alignment: in steady state there are **exactly 4
draws per frame regardless of whether that frame contains a shot** (28 frames show the count 4;
the exceptions are the init burst of 20 at ms 150 and event bursts of 12/24 at ms 650/3750/3850).
So the RNG is being consumed by a per-frame system, and the shot's own draws — if it takes any —
are interleaved inside that. The per-shot index grouping I tried first was therefore never going
to work, and neither was any grouping by clock until the clock is per-record.

**The harness change that would make this tractable:** emit the RNG writes into the trace itself
rather than to stderr, so they share a stream order with the traps — one synthetic record per
draw, carrying the state value. With ordering shared, "which draws precede this shot's
`G_TRACE`" becomes a lookup instead of an inference, and the pairing test that failed twice
becomes decidable. `QVMREC_WATCH` already prints the right payload (`W ms= pc= addr= old ->
new`); it only needs to go through the recorder's writer, and `qvmdiff` must ignore such records
when aligning (the same way it already ignores `TRAP_MEMCPY`/`TRAP_SQRT` as structural).

Until that exists, the honest position on `fire`'s 18–19 value diffs is: the offsets are real,
their shape is drift-plus-symmetric-jitter, the port's ±3.07° placeholder is unsupported, the
game's draws are recoverable but not attributable — and nothing here justifies editing the
weapon code.

## Stream-ordered RNG records, and the definitive negative

### The harness change (reusable)

`QVMREC_WATCH=<addr>` prints to stderr, which cannot be tied to a position in the trap stream.
`QVMREC_RNGTRACE=1` now additionally writes each watched store into the record file as a
`TRAP_RNGDRAW` record annotated `rng ms=… pc=… addr=… old -> new masked=…`, via
`interp.watch_sink` — so the writes share ordering with the traps that issued them. `qvmdiff`
lists `TRAP_RNGDRAW` as structural, and that was verified rather than assumed: a `fire` oracle
recorded with the flag on diffs identically to the normal one (0 missing / 0 extra / 1 order /
18 value, both).

With ordering available, the shot windows became measurable: **12 draws precede each shot**
steady-state (86 before the first, 36 before the third — init and event bursts), which also
explains why every index- and clock-based grouping failed earlier.

### The negative, this time with the right data

Fitted each shot's yaw offset, and its pitch offset after removing the linear drift, against the
draws in its own window — singles and all ordered pairs, raw 32-bit state and `& 32767` masked:
**312 alignments evaluated**. Best rms 0.554° where a true law gives ~1e-4.

So, on the fire path in this config, the bullet's angular offsets are produced by no single draw
and no difference of two draws anywhere in the preceding window. Read together with the
`OP_CONST 0 / OP_MULF` scaling found in `func151254`, the conclusion is that **this weapon takes no
random spread here at all**, and the offsets are the shooter's actual view angles:

* **pitch** — consistent with that: after removing a linear drift of −0.10993°/shot the residual
  has zero correlation with shot index (0.000) and is symmetric (−1.63/+1.71, 16/14 sign split),
  i.e. the drift model fits and there is nothing left needing a random term.
* **yaw** — ±2°, with corr(|yaw|, i) = +0.32 (weak growth) and corr(yaw, i) = +0.14 (no trend).

That yaw is the open question, and it points somewhere specific: ioq3's `pmove()` does
`VectorCopy(pm.cmd->angles, pm.ps->viewangles)`, and the harness sends zero angles throughout
`fire`, so a *port-shaped* model of the view would put every bullet on exactly the spawn
direction. The game does not — it holds the spawn pitch (10.986328125 at shot 0, the short-angle
2000) and relaxes it, and it swings ±2° in yaw. That is URT's delta-angle view model, the same
thing the ragdoll notes had to work around by hardcoding the pitch for the gib, and now it is the
thing standing between `fire` and value parity.

Consequently: do **not** delete the port's ±3.07° spread term as a follow-up to this. With no
view model behind it, removing it would put every port bullet on a constant direction against an
oracle that spans 4° in yaw and 4.4° in pitch — fewer traps differing, worse numbers. The order
is: read URT's view-angle update in `extracted/disasm/qagame.qvm.txt` (start from the
`delta_angles` consumers in pmove), implement it, then re-derive whether any spread term remains
at all from the residuals that are left.

## Reading the shot site: what it confirms, and where the open question actually lives

Dumped `func291641` (903 instructions) around the shot's `G_TRACE` (offset `0xd35f3`, the pc all
30 shots were observed at). The call itself is unambiguous:

```text
0d35d6  LOCAL 156 / LOAD4      ARG8  = trace result struct
0d35de  LOCAL 152 / LOAD4      ...
0d35e7  CONST 100663297        ARG32 = MASK_SHOT, as an immediate  ← the measured value, confirmed
0d35ee  CONST -25              CALL trap24 (G_TRACE)
```

and earlier in the same function, the shooter is unlinked exactly as the port models it:

```text
0d32e6  LOCAL 152 / LOAD4  ARG8 = ent ; CONST -32  CALL trap31 (G_UNLINKENTITY)
```

Useful structure, so it is written down: the `LOCAL 152/156/160/164` slots are **pointer** locals
(they are `LOAD4`-ed before `OP_ARG`, and `LOCAL 108 + 520 / + 424` field arithmetic around them
is gentity access), so the start and end vectors are *built elsewhere* and passed by address.
`local108` is the actor's gentity; `+520` is the client back-pointer used for the `ps` reads.

**What this does not answer** is the one open question — where the bullet's direction comes from.
Neither the view angles nor any random term appears inside the window around the trace: the
direction arrives already assembled through those pointer locals. Combined with the 312-alignment
negative above, `fire`'s residual value diffs are therefore owned by whatever computes the shooter's
aim (URT's delta-angle view model), not by anything in the weapon routine — so the next step is not
more reading of `func291641`.

Two candidate routes, recorded so the next attempt does not re-derive them:

1. **Disassembly, done properly.** Read all 903 instructions of `func291641` in order and track
   which local holds what into the two vector pointers, then follow the producer of those buffers
   (a caller or a helper reached via `local108 + 520`). A windowed grep — which is all this turn
   could be — cannot do that, because the relevant stores to those buffers are elsewhere.
2. **Runtime.** Locate `client->ps` and watch `ps + 152` (viewangles) across the firing frames,
   which needs the gclient array base, **not** the gentity base — see
   `docs/qvm-forensics.md`, "Watchpoint addressing": `34091368` is `g_entities`, whose
   `r.currentOrigin` is not the same struct as `client->ps`, and the trap-visible/`OP_CONST`
   address conventions differ.

Until one of those lands, the port's `fire` state is: shape exact (0 missing / 0 extra, 30/30
shots), 18–19 value diffs, all attributable to the aim direction — with the spread term left in
place on purpose, for the reason recorded above.

## Correction: the aim does NOT move, so the offsets are a real, asymmetric spread

The paragraph above is wrong, and the tool built to settle it said so. `QVMREC_FIND=<float>`
(`VM_LocateAndDump` in `src/vm/interp.zig`) scans the data segment for a value known to be
present and dumps its neighbourhood aligned to the hit, so `696.0` — the firingrange player's
`origin.y`, constant all run — locates `ps`:

```text
HIT addr=18cb8 (101560)          ← origin.y; origin base = 0x18cb4 = ps + 20
     -4:   43bc0000      376.00000     origin.x
     +0:   442e0000      696.00000     origin.y
     +4:   41b90000      23.12500      origin.z
    +24:        320   (int 800)        gravity-ish int field
   +128:   412fc800      10.98633      ← ps.viewangles[0], i.e. ps+152 ✓ the documented offset
   +136:           0                   ps.viewangles[1] (yaw) — zero, as the cmd says
```

**Measured at the END of the `fire` run, `ps.viewangles[0]` is still exactly 10.986328125 and
`viewangles[1]` is 0.** So the shooter's aim never moves, and the bullet offsets — pitch from
10.986 down to 6.55, yaw ±2 — are applied to the *bullet*, not inherited from the view. Two
consequences, and both undo something I wrote earlier:

* "the offsets ARE the shooter's view angles" — false. The view is constant.
* "this weapon takes no random spread in this config" — also false, because something must
  produce a one-sided 4.4° pitch offset per shot. The `OP_CONST 0 / OP_MULF` site I found in
  `func151254` is therefore not the path this rifle takes, which is exactly the caveat I
  attached to it and then leaned on anyway.

What survives: the 312-alignment negative (no single draw, and no difference of two draws inside
each shot's 12-draw window, matches the offsets), the asymmetry (yaw symmetric, pitch bounded
above by the aim and drifting downward), and the fact that `ps+152` is a *measured* offset now
rather than a remembered one. So the shape to look for is a per-shot perturbation that is
symmetric in yaw and one-sided in pitch — a spread that is biased, or a spread plus a
recoil/kick term — with the draw it consumes not being a plain difference of two masked draws.
The pitch bound (never above the aim) is the strongest single clue: an offset that can only be
negative is one computed as something like `−random()·scale`, or as the vertical component of a
direction re-normalised after a horizontal kick.

`QVMREC_FIND` is worth reusing for any layout question: it takes the value, not the address, so
it cannot be invalidated by a wrong offset, and the alignment fix in the dump (offsets taken
modulo the hit — otherwise the print straddles two fields and shows the top half of 376.0 as
`0x43bc`, a mystery integer) makes the struct legible in one pass.

## Next: find the writer of the bullet's end point, without guessing functions

`func291641` passes the trace its vectors **by address**, so reading the function's window shows
consumers, not the producer. The producer can be found by measurement instead:

1. `QVMREC_WPC=<pc of a store inside the shot block>` (e.g. `0xd3538`, or the `OP_ARG 28` load at
   `0xd35e4`) dumps the frame's locals — among them the pointer locals 152/156/160/164, which
   carry the ent pointer and the two vector buffers' addresses.
2. Feed one of those buffer addresses to `QVMREC_WATCH=<addr>,12` — every `OP_STORE4` into the
   buffer is then printed with its pc, and `tools/qvm_pc.py <pc>` names the function that writes
   the bullet's end point.

That converts "which routine perturbs the shot direction" from a reading exercise into a lookup,
and unlike the offset guesses it cannot be invalidated by a mis-remembered struct layout: the
address comes out of the running VM.

### Where the RNG actually is, and what the fits have excluded

Reachability from the disassembly index, three levels deep, with `func36717` as the target:

```text
func289235 (WP_FireWeapon, the caller)  →  RNG reachable via func285840, func290493
func291641 (the bullet routine)         →  RNG reachable via func211239   (after the trace)
func151254 (attack dispatch)            →  func211239, func216477, func285840, func290493
```

So the shot does have random numbers in its neighbourhood — drawn by **WP_FireWeapon**, not by the
bullet routine, and `func285840`/`func290493` are the producers. My earlier statement that there is
"no random spread in this config" was based on `func291641`'s own call tree being RNG-free, which is
the one function that does not do the drawing; the claim is withdrawn. The pre-trace helpers that
really are RNG-free (`func144082`, `func144493`, and below them `func63746` with its 180.0/360.0
constants — plain angle normalisation) are direction plumbing, not spread.

Everything the offsets are **not**, with counts, so this is not re-litigated:

| form tested | alignments | best rms |
|---|---|---|
| single draw (raw, masked) | 48 | 0.554° |
| difference of two draws, look-back 24, raw and masked | 2,272 | 0.554° |
| product of two draws | 528 | 0.444° |

A real law gives ~1e-4, so none of these is it. Two supporting negatives from the same pass: no
float anywhere in the aim range is stored within ±400 bytes of the player's origin (`QVMREC_FIND`),
and `QVMREC_DUMPCLIENT=1200` over the whole `gclient_t` shows 56 non-zero words out of 1200 with no
small-angle float at all — no accumulating kick, no cached spread.

Why a linear-in-draws fit may be unfixable by better constants: the distribution shape says the
value is not uniform in a draw. mean|yaw|/max|yaw| = 0.755/2.041 = **0.37**, close to the ~0.33 a
*difference of two independent draws* (triangular) predicts and far from uniform's 0.5 — yet every
pair-difference alignment failed. The shape that fits both facts is a pair whose members are far
apart in the stream: one draw cached (at weapon raise, or the previous frame) combined with a
per-shot draw. A 24-draw look-back covers about two shot intervals, so for later shots an early
cached draw is outside every window I fit.

That roam-the-whole-stream test was run: 8,256 fits, **nothing under 0.35°**. So the fitting
approach is exhausted, and reading the two named producers is what happened next.

### The random form the QVM actually uses (found by reading, not fitting)

`func290493` (1,148 instructions, 10 RNG calls) opens its spread-style arithmetic like this:

```text
290995 OP_LOCAL 132 / OP_CONST 36717 / OP_CALL      local132 = random();
290999 OP_LOCAL 136 / OP_CONST 36717 / OP_CALL      local136 = random();
291003 OP_LOCAL 28
       LOCAL 132 / LOAD4 / CONST 32767 / BAND / CVIF        (float)(d1 & 32767)
       CONST 939524352 / MULF                        * 3.0518510e-05   == 1.0f/32767
       CONST 1056964608 / SUBF                       - 0.5f
       LOCAL 136 / LOAD4 / CONST 32767 / BAND / CVIF        (float)(d2 & 32767)
       CONST 939524352 / MULF                        * 1.0f/32767
       CONST 1056964608 / SUBF                       - 0.5f
       ADDF                                          (u1 - 0.5) + (u2 - 0.5)
       STORE4
291024 OP_LOCAL 140 / CALL func36717                 local140 = random();   ← next axis
```

That is q3's `crandom()` in its sum-of-two-draws form: **two independent draws, each scaled by
`1/32767` and centred on −0.5, added** — triangular on [−1, +1]. It also settles the divisor question
for this site: `1.0f/32767`, the same value the gib z term used, so the two are consistent.

This matches the measured distribution at last (mean|yaw|/max|yaw| = 0.37 ≈ the 0.33 a triangular
law predicts, not uniform's 0.5), and it explains why my earlier fits could not work: I fitted
*differences* of two draws (also triangular, but the wrong linear combination) and *products*, never
this sum.

### ...and it still does not line up, for a reason that is now concrete

Refitting with the exact `crandom` expression over look-back windows improved the best rms from
0.444° to 0.321° — better, still three orders of magnitude from a true law's ~1e-4. Restricting the
window to *between the last `G_GET_USERCMD` and the shot's trace* (which should be the shot's own
draws) gave 0.659°, and those windows contain 12 draws each, not the 2 or 4 this function consumes.

So the draws are identified in form but not yet in position. Two candidate explanations were tested
and one died immediately:

- *"vectors move by `OP_BLOCK_COPY`, which the store trace does not instrument"* — **wrong**: this
  QVM contains **zero** `OP_BLOCK_COPY` instructions (`grep -c` over the whole listing), so lcc
  lowered every `VectorCopy` to plain `store4` pairs and the trace should see them.
- *the frame I traced simply had no shot in it* — **this was the actual reason, and the follow-up
  claim built on it was wrong.** `QVMREC_ST=42` had no shot; I then concluded from a
  `QVMREC_ST=4-14` run that "frames 4–14 contain no shot either", which was false: I was grepping
  for the literal `MASK_SHOT`, while the engine records `mask=100663297`. Shots are on frames 8, 11,
  13, 16, … — inside the window I had just declared empty. The tracer was never the problem.

A range window was added for exactly this (`QVMREC_ST=4-14`, 805k store records) and it produced a
second, blunter negative: **no shot happens in frames 4–14 at all**, and the correlation is not
possible from the current output because the trap log goes to the JSONL while `WS` lines go to
stdout, so the store trace carries no frame marker. That is the first thing to fix: emit a `FRAME <n>`
line whenever the trace window is entered, then pick the frame that brackets the first shot.

So the next step, in order: (1) frame marker in the store trace; (2) run the window over the frame
that actually contains a shot; (3) find the `store4` sites that write the trace's argument buffer — the destination that later appears as `G_TRACE`'s start/end names the pc
that fills the shot's vectors, and the function containing it is where the spread law lives. From
there the two `crandom()` draws feeding that shot can be read off the stream in order, and the scale
constant comes out of `func290493`'s float pool (0.4, 0.5, 0.6, 0.75, 0.8, 0.9, 1.25, 2.0 — plausible
per-weapon spread multipliers).

### Cracked open: the spread is rejection-sampled inside a disc

The frame-marker work paid off immediately. Shots are on **frames 8, 11, 13, 16, 18, 20, 24 …**, so
frames 4–14 did contain shots and my earlier "no shot in frames 4–14" was another bad grep — the
engine prints `mask=100663297`, not the literal `MASK_SHOT` I was searching for. With a correct
window, `func290493` turns out to hold the trace range itself (`16384.0`), `0.017453` (DEG2RAD), and
ten RNG calls, and its own pc range covers the stores that write the trace argument buffer
(`0x3fffcd8/cdc/ce0` got 16459.727 / 696.0 / −3061.377). So `func290493` **is** the spread function;
`func291641` merely consumes the vector.

The control flow that defeated every fit (ix 291053..291080):

```c
local28 = cr(d1, d2);            /* two draws: (d&32767)/32767 - 0.5, summed  */
local32 = cr(d3, d4);            /* four draws per attempt                     */
local128 = local28*local28 + local32*local32;
if (local128 >= 1.0f)                  goto retry;   /* outside the unit disc */
if (local40 * 0.15f <= local128)       goto accept;  /* inner cut-out          */
retry: goto <redraw>;                                 /* variable draw count   */
```

**A rejection loop.** The number of draws a shot consumes is data-dependent, which is precisely why
"draw at stream offset k" fits could never work — no fixed index exists. (It also explains the 12
draws per shot window: three attempts, last one accepted.)

Verified against the live locals on frame 8 rather than inferred — the stores immediately after each
`random()` call, keyed by instruction index:

```text
ix 290999  local132 = 0x4b79 = 19321        ix 291003  local136 = 0x2440 = 9280
ix 291024  local28  = -0.127140   ← cr(19321, 9280) computes -0.127140   EXACT
ix 291028  local140 = 0x2c47 = 11335        ix 291032  local144 = 0x24a8 = 9384
ix 291053  local32  = -0.367687   ← cr(11335, 9384) computes -0.367687   EXACT
ix 291066  local128 =  0.151358   ← x²+y²     computes  0.151358         EXACT
ix 291489  trace end x = 16459.726562  (also 696.0, −3061.376709 at 291508/291527)
```

To make this cheap across a whole run, the store sink now takes a pc window
(`QVMREC_PCRANGE=861692-864971`, plus `QVMREC_ST=all`): 8.8 M records become the few hundred that
belong to the spread function, and every shot's `(x, y, r²)` comes out of one recording. All 30 shots
paired successfully.

### What the numbers say now, and what is still missing

| frame | local28 (x) | local32 (y) | r² | yaw_off | pitch_off | yaw_off / x |
|---|---|---|---|---|---|---|
| 8 | −0.127140 | −0.367687 | 0.151 | 0.00000 | −0.00000 | 0 |
| 11 | −0.578204 | −0.415113 | 0.507 | +0.27563 | −0.01919 | −0.477 |
| 16 | +0.538316 | −0.403424 | 0.453 | −0.44041 | −0.31598 | −0.818 |
| 32 | +0.577685 | +0.578661 | 0.669 | −0.81311 | −2.19229 | −1.408 |
| 56 | +0.928617 | +0.099307 | 0.872 | −1.93638 | −2.44943 | −2.085 |
| 80 | −0.643666 | +0.138127 | 0.433 | +2.04120 | −4.06499 | −3.171 |
| 84 | +0.170141 | −0.544939 | 0.326 | −0.60083 | −2.15594 | −3.531 |

First-order law is clear: **yaw_off ≈ −1.80 · local28** (rms 0.32° against a ±2° spread), sign
consistent throughout — `local28` is the yaw term, `local32` the pitch term.

But `yaw_off / x` is **not** constant: it walks monotonically −0.48 → −3.53 over the burst, and
`pitch_off` likewise drifts from 0 to −4.4 and then partly resets (frame 68: −4.44, frame 72: −1.99).
The spread sample is stationary; the *multiplier* is not. That is an accumulating state — recoil/kick
— scaled by the same sample, and it is the last thing between here and the exact law. It also refines
the earlier claim that "aim is constant": the stored `ps.viewangles` is constant, but the direction
the trace uses is not, so reading the view told me nothing about the perturbation. That is the third
time this investigation confused "the field I can read" with "the field the game uses".

### The residual hunt, and the correlation that fooled me

With `QVMREC_PCRANGE` the whole run costs 2,164 store records instead of 8.8 million, and all 30
shots yield their spread sample plus every other local the function writes. Fitting the offsets:

```text
yaw_off   = -0.18525 - 1.82839*local28 + 0.00649*shot_index + 0.27658*r2   rms 0.3115°
pitch_off = -0.80154 - 1.93080*local32 - 0.09830*shot_index + 0.37463*r2   rms 0.2874°
```

Better than one term, nowhere near exact — a real law lands at ~1e-4, so something is still missing.

The residual after the one-term law correlates with several locals at |r| = 0.95–0.99, all of them
monotone in shot index, and I wrote that off as the accumulating recoil state. That was wrong, and
reading the disassembly says why. Those locals are **weapon-table reads with a skill multiplier**:

```text
ix 290666/290685  local48 = *(float*)(wpnTable + local64*52 + local36*432 + 4244 + 40)
                         = 19000.0, and 17100.0 after × 0.8999999761581421   (17100 = 19000*0.9)
ix 290794         local88  = local48 * 3.3333334e-05   = 19000/30000 = 0.63333   (observed exactly)
ix 290807         local112 = *(gclient+520+216) * 3.3333334e-05
ix 290687/290696  clamp against 30000.0                                        (the /30000 above)
```

My first explanation of the monotone pattern — that the slots are simply unwritten on early shots and
my extractor defaulted them to 0.0 — was **tested and rejected**: the coverage check reports `n = 30`
for every one of them, so they really are written on every shot and really do go 0 → 19000 → 17100.
(The fix was still worth making: a 0-filled series correlating with a counter is not evidence, and it
happened to be wrong here rather than right.)

What they actually are is per-weapon-table state: a `for (i = 0; i < WP_NUM_WEAPONS; i++)` loop whose
last write depends on which weapons the player holds, plus the ×0.9 skill factor and the /30000
normalisation. So the |r| = 0.95 correlation with the **pitch** residual is a coincidence of timing
(inventory changes mid-run), not a mechanism, and it says nothing about an accumulator. Note the
asymmetry that matters: yaw's residual is 0.32° while pitch's is 2.29° — seven times larger than the
sample's own contribution, so the pitch law is not merely mis-scaled, it is missing an additive term
that walks 0 → −4.4° over the burst. The kick hypothesis is still open; these slots do not support it.

Also visible in this function, which constrains what the law can be:

```text
ix 290556  BLKCPY 12  from (local216 + 520 + 32)   ← a vec3 copied out of the client
ix 290565  local72 = 0.01745329238474369           (DEG2RAD)
ix 290569  local60 = 16384.0                       (the trace range)
ix 290571  local56 = f(wpnTable + …*52 + …*432 + 4244 + 16)   ← per-weapon field, stride 52
ix 291264  trap103(…, -104)   /  ix 291274  trap104(…, -105)
```

So the aim vector enters as a 12-byte copy, the range and DEG2RAD are locals, and the *scale* comes
from a per-weapon table field at `+16` (with a sibling at `+40` clamped to 30000 and scaled ×0.9 by
skill). The yaw coefficient I measured, −1.83°/unit-of-sample, should decompose into that table field
times DEG2RAD — checking that identity is the cheapest way to close the remaining 0.31°.

### The block-copy sink, and the aim-vector hypothesis dying

Added `blk_sink` to `src/vm/interp.zig` (dst/src/len plus the first three source words, same pc window
as the store sink, streamed into the recording). It produced exactly 30 records — one per shot — and
answered the question immediately, in the negative:

```text
shot frame  8: BLKCPY src=0x18cc0 len=12 as_f=0.000000, 0.000000, 0.000000
shot frame 11: BLKCPY src=0x18cc0 len=12 as_f=0.000000, 0.000000, 0.000000
shot frame 13: BLKCPY src=0x18cc0 len=12 as_f=0.000000, 0.000000, 0.000000
```

`0x18cc0` is `gclient(0x18ca0) + 32`, i.e. the field right after the `playerState_t` origin at `+20` —
a `deltaOrigin`-style vector, and it is **zero on every shot** because the player is standing still.
So the 12-byte copy is not the aim; the view angles enter as scalar reads (`client+152` is the pitch,
which is where `QVMREC_FIND` put `10.986328125`). Hypothesis retired.

The same run gave the two things actually worth having:

1. **The retry loop is visible.** Frame 13 shows three `local28/local32` pairs before its trace
   (-0.043336/-0.005707, then -0.003815/-0.094089, then the accepted -0.227424/-0.499100), while
   frames 8 and 11 accept on the first attempt. That is the 12-draws-per-shot observation explained:
   three attempts, last one used, and any fixed stream offset is meaningless — confirming the earlier
   conclusion by direct observation instead of inference.
2. **The traced pitch really does move**, even though `ps.viewangles` does not: 10.98633 (frame 8),
   10.96714 (frame 11), 10.87705 (frame 13). So the perturbation is applied to the direction used for
   the trace, and the pitch component accumulates.

### Where the law stands

Combining the fits with the observed accumulation:

```text
yaw_off   ≈ -1.828 · local28          (+0.0065 per shot, +0.277·r²)   residual 0.31°
pitch_off ≈ -1.931 · local32 - 0.0983 per shot                        residual 0.29°
```

Both residuals are now ~0.3° on a ±2° spread, and the remaining candidate explanation is that the
game perturbs *angles* and then converts to a vector with `AngleVectors`, while I fit the *angles of
the resulting vector*. That transform is nonlinear — `yaw = atan2(d_y, d_x)`, `pitch =
atan2(-d_z, hypot(d_x,d_y))` — so a linear fit in angle space leaves exactly this kind of residue,
growing with the sample magnitude. ### That test, run, and it says no

Fit the perturbation in the **tangent plane** instead — `dir = normalize(v0 + right·S·x + up·T·y)`,
least squares over all 30 shots' measured unit directions (90 equations, 2 unknowns):

```text
vector-space fit:  S = -0.030944 (1.773°)   T = +0.013847 (0.793°)
   residual as an angle: rms 2.247°   max 4.137°
per-axis angle-space fit (previous section): rms 0.31°
```

Seven times worse, so the coupled vector model has the wrong shape: the result is much closer to
*angles* being perturbed additively than to a fixed tangent-plane kick. The per-axis law with its
per-shot additive term remains the best description:

```text
yaw_off   ≈ -1.828·x + 0.0065·k + 0.277·r²      residual ≈ 0.31°
pitch_off ≈ -1.931·y - 0.0983·k                 residual ≈ 0.29°
```

One more thing I had glossed over: **the ray length is not exactly 16384.** Measured across the 30
shots it spans 16384.0017 to 16435.5109, so `local60 = 16384.0` is an input and the magnitude gets
adjusted by up to 0.3 %. The measured direction is `(end − start)/L`, so an unmodelled length term
contaminates every fit that treats the endpoint as lying on a unit ray — a plausible contributor to
the 0.3° floor, and the next thing to nail: what scales the length, and where the extra ~51 units
come from. Still unmodelled, then: the per-shot additive drift (a genuine accumulator, not yet
identified) and this length adjustment.

## The law implemented, and a tooling trap that produced two false measurements

The rejection-sampling law, the fitted coefficients and the non-normalisation are now in
`fireWeapon()`, replacing the placeholder that mapped `rngDraw() % 61` into a cone and then scaled a
**normalised** direction (which made every port endpoint exactly 16384 long — provably wrong).

Verification showed the port's requested endpoints now span 16384.6525 … 16392.7466 against the
oracle's 16384.0017 … 16435.5109. The shape matches and the shortfall is quantitative in exactly the
predicted way: the oracle's `|pert|` reaches the accumulated ~4.4° of unmodelled kick, while the
port's stays at the ≤1.9° the sampled term alone produces.

**The value-diff count did not move: 18/18/18/19, unchanged.** That is expected, not a failure of
the change. Two endpoints agree only if the two shots used the same sample, and the port's draw
stream is not the QVM's — the samples are drawn from an independent sequence, so per-shot they differ
regardless of how correct the law is. Implementing the law was necessary (it fixes the length term,
which no amount of stream alignment can fix) but matching endpoints needs the shared RNG state
aligned shot-for-shot, which is the remaining blocker. The three constants that encode law-vs-fitting
status are marked in the source: the coefficients are fitted, `spread_inner` (0.075) is a value
inside a measured window rather than a read of `local40`.

### Two self-inflicted measurement errors, both worth remembering

1. **A Zig `for (&arr, 0..) |d, i|` assigns to a copy.** I wrote the direction build that way, so
   `dir` was never written, read back as stale stack that happened to look like `fwd`, and the
   endpoint stayed at 16384 — which I first interpreted as "the samples must be ~0". Needs `|*d, i|`
   and `d.* =`. Caught only by printing the actual values, not by the compiler, which accepted it.
2. **`zig build` does not build `qvmdiff`.** After fixing (1) I ran plain `zig build`, then measured
   with `./zig-out/bin/qvmdiff`, i.e. a **stale binary**, and concluded a second time that nothing
   changed. `zig build qvmdiff qvmrec` is what the measurement needs. So "I rebuilt and re-measured"
   was false both times, and the number that looked like a stubborn null result was just an old
   executable.

Both are the same failure mode as the session's earlier `MASK_SHOT` grep: the measurement apparatus
silently reports the old world. Before believing a null result from a rebuild, check that the binary
changed — `ls -l zig-out/bin/` mtime is enough.

## The RNG stream, finally pinned

The `fire` recording with `QVMREC_RNGTRACE=1` gives the RNG state word (data `0x5234`) old→new for
every write, which settles several things that had been guesses:

- **The law the port implements is correct.** Grouping the writes by pc gives exactly three sites,
  each executed 180 times, and each fits all 30 sampled transitions perfectly:
  `pc 0x1a86f  x ^= x << 5`, `pc 0x1a8a1  x ^= x << 21`, `pc 0x1a8d3  x ^= x >> 27`.
- **There is a fourth site**: `pc 0x1a832` writes the state **twice** before the first `rand()`, and
  the game's seed constant is **`0x1337`** (4919, the classic q3 value), stored before *any* trap
  call. So the game's stream is: seed `0x1337` → two `0x1a832` writes → `rand()` bodies.
- **The port's seed is wrong.** `RNG_RESEED = 0x87a9` was an empirical stand-in; generating from it
  reproduces **0 of 180** oracle draws. Generating from `0x503c` — the state observed entering
  `rand()` #0, i.e. after the two `0x1a832` writes — reproduces **180/180 full 32-bit states**.
- **Draws per shot is 4, not 12.** Each `rand()` writes the state three times, so a trace that
  records state writes over-counts by 3×: the "12 draws per shot window" is 4 draws, one disc
  attempt. The per-shot real indices are 25, 29, 41, 45, 49, … i.e. 4 per shot, with one shot at 12
  (the three-attempt frame 13). All 30 shots' draw quadruples were located in the deduplicated
  stream.
- **The count still disagrees.** With the real seed the oracle had consumed **24** `rand()`s before
  the first shot's sample; this port consumes **26** (3 init sites + 2 breakables + 20 portals +
  spawn select + ...). Gating the func6717 draw on `dm_spawn_count == 0` brings it to 25 — closer,
  but it is not evidence of *which* consumer over-draws, so it was reverted rather than committed:
  an unproven adjustment that happens to reduce a discrepancy is exactly how the wrong `0x87a9` seed
  survived this long.

Why the seed fix is not landed even though it is proven: the death-gib limb test hard-codes
"25 pre-kill draws from seed `0x87a9`", and with the real seed that count is wrong, so landing the
seed turns the suite red — and re-tuning the count to make it green again would be fitting a number
rather than deriving it. The right sequence is:

1. record mandolin `dmg` with `QVMREC_RNGTRACE=1`, deduplicate the state writes by the three `rand()`
   pcs, and read off the real pre-kill draw index the same way as above;
2. land `RNG_RESEED = 0x503c` (or better, model the two `0x1a832` writes and start from `0x1337`) with
   that derived count in the test;
3. then re-count the pre-shot consumers on firingrange (24 is the target) — the 2-vs-1 breakable count
   and the 20 portals are the two candidates, and both were previously "verified" against the wrong
   seed, so neither is trustworthy;
4. only then are the port's spread samples comparable to the oracle's, which is what `fire`'s 18–19
   value diffs need. Until step 2 the samples differ for every shot, which is why the count has not
   moved despite the law now being correct.

### Environment note, since it bit the session

`/tmp` is a 32 GB tmpfs and hit 100 %, which surfaced as `ENOSPC` on a script write — and one
truncated heredoc nearly produced a half-written doc edit. The holder is `/tmp/claude-1000` at 31 GB,
not this session's files: my largest artifact was a 209 MB trace, since deleted, and analysis output
moved to `~/scratch/`. Left in place because removing another tool's scratch directory is not my call.

Until then `fire` stays as measured: shape exact, 18–19 value diffs, placeholder spread untouched —
but the mechanism, the sample distribution, the retry loop and the sign convention are now known
rather than guessed.

### Harness fixes found on the way

`QVMREC_WB`/`QVMREC_WA`/`QVMREC_WDIFF` (the store trace) live inside the **`dmg` scenario branch**
of `tools/qvmrec/main.zig`, so setting them on a firing run yields nothing at all — `QVMREC_WB=42`
alone printed zero `WS` lines, which is indistinguishable from "no stores happened". `QVMREC_ST=<frame>`
now enables the trace for exactly one frame of the firing loop (72,897 records on frame 42). Both
that knob and `QVMREC_DUMPCLIENT` were verified to produce output before being relied on.

The same inspection confirmed, independently of `QVMREC_FIND`: `client = readGlobalInt(34091368 +
520)` gives the gclient base, and the player's origin appears both at `client + 20` (the
`playerState_t` copy the probes use) and at `client + 4072` inside `gclient_t` — which is why an
offset found by one method can look wrong to the other, and why both were checked here.

**Not yet working, so it is recorded rather than presented as done.** Two attempts at step 1
produced zero dumps: `QVMREC_WPC=0xd3538` (the listing's byte offset) and `QVMREC_WPC=291854`
(its instruction index). The interpret loop advances `pc` by 1, or 4 for instructions with an
operand — so `pc` there is an **index**, which should have made the second attempt right. The
likely explanation is that the store I chose (`0d3538`, the `29.0` field writes) sits in a branch
this weapon does not take, so no pc value would ever match; the `G_TRACE` at `0xd35f3` is the
instruction known to execute, but `watch_pc_dump` only fires inside the `store4` case, so a call
pc cannot trigger it. Resolve it by taking a real store from a path proven to run: log the shot's
trap pc (`QVMREC_PC=1`) and choose the nearest preceding `OP_STORE4` to *that* pc. (Also ruled
out on the way: `interp` and `harness.interp` in qvmrec are the same module — `const interp =
harness.interp` — so this is not the two-copies bug that silently disabled my first
`QVMREC_RNGTRACE` attempt.)'

