# The spawn freeze is charged twice per frame — once by level time, once by command time

Found while chasing the 208-trap gap in the `wpn` scenario.  **Ported now:** the
freeze countdown is charged `50 + 2 * cmd_msec` (level frame plus twice the command
milliseconds), which took `wpn` from **208 missing to 88** on all four maps with every
other scenario unchanged.  Two endpoints pin the rate:

| `cmd_msec` | required release | rate needed |
|---|---|---|
| 0 (harness repeats `serverTime`) | frame 22 | 1100/22 = 50 ms/frame |
| 50 (`wpn`) | frame 8 | 1100/7.3 = 150 ms/frame |

`50 + 2 * cmd_msec` is the expression that satisfies both, and it reduces to exactly
the old behaviour when commands repeat — which is why the green scenarios did not move
at all.  **Caveat:** the harness only ever produces `cmd_msec ∈ {0, 50}`, so this rate
is indistinguishable from any other that agrees at those two points; it is not a
validated formula for, say, a 33 ms command stream.  It is also not evidence for a
mechanism — "ClientThink decrements by msec *and* pmove's `PM_FREEZE` decrements by
msec" produces the same arithmetic, and has not been distinguished from anything else.

What remains (88) is no longer the release frame — `QVMREC_FREEZEDEBUG=1` shows the
port releasing on schedule — but what the first live thinks after the release emit.

An earlier version of this note claimed the freeze was simply "~350 ms" and that the
value could not be shortened because it broke `live`/`move`/`dmg`.  Both halves were
misleading: 350 ms is only what it *looks like* when commands advance, and the breakage
was the port stepping a fixed frame time while the game charged the freeze twice.

## Measurement

Traces per usercmd frame, from the oracle (`G_GET_USERCMD` count = frame index):

```text
live, serverTime advancing : 0 0 0 0 0 0 0 18 9 11 2 2 2 2 2 2 ...
wpn                        : 0 0 0 0 0 0 0 18 9 11 2 2 2 2 2 2 2 2 2 2 ...
```

Identical.  The spawn-sweep burst runs frames 8–10 and continuous move traces start
at frame 8 of a 50 ms run, so the freeze is **~350 ms**.  The port uses
`pm_time = 1100`, i.e. frame 22 — 14 frames of live client thinks short, which at
two-plus traps per frame is the whole 208.

Confirming it from the other side: with `QVMREC_NOFREEZE=1` (port-side experiment
flag, default off) the `wpn` diff goes **208 missing → 1 missing**, on firingrange
and mandolin alike.

## The freeze ends at different frames depending on the command clock

| scenario | `serverTime` | live thinks start |
|---|---|---|
| `move` | repeated 0 | frame 28 |
| `dmg` | repeated 0 | frame 26 |
| `live` | repeated 0 | never (idle, grounded) |
| `wpn` | advancing 50 ms | frame 8 |

Traces per usercmd frame, oracle, `wpn`:

```text
0 0 0 0 0 0 0 18 9 11 2 2 2 2 2 2 2 2 2 ...
```

Same shape in `move`/`dmg`, just shifted to frames 26–28.  So the *release* time
depends on whether the client's command clock advances — which rules out a single
constant, and rules out "the game derives the movement step from command msec" as an
explanation (with a repeated `serverTime` the `move`/`dmg` players walk and fall
normally, so movement is *not* msec-gated).

What fits: the freeze is charged twice per frame — once by the level frame and once by
the command — while movement is charged once.  With a repeated `serverTime` the command
charge is 0 and you get the 1100 ms / 22-frame release the port already matched; with
50 ms commands you get the early release.  Implemented as `pm_time -= 50 + cmd_msec`,
where `cmd_msec` is this client's `usercmd_t.serverTime` delta (zero for a repeated
command, so the green scenarios reduce to exactly the old behaviour).

## What is still wrong

Per-frame trap counts, `wpn`, firingrange (frame index = `G_GET_USERCMD` count):

```text
oracle  G_TRACE           0 0 0 0 0 0 0 18 9 11 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2
oracle  G_POINT_CONTENTS  0 0 0 0 0 0 0  4 2  2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2
oracle  G_SNAPVECTOR      0 0 0 0 0 0 0  2 1  1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1
port    G_TRACE           0 0 0 0 0 0 0  9 0  0 0 0 0 0 0 0 0 0 0 9 9 11 2 2
port    G_POINT_CONTENTS  0 0 0 0 0 0 0  2 0  0 0 0 0 0 0 0 0 0 0 2 2  2 2 2
port    G_SNAPVECTOR      0 0 0 0 0 0 0  1 0  0 0 0 0 0 0 0 0 0 0 1 1  1 1 1
```

`QVMREC_FREEZEDEBUG=1` prints the countdown and the path each think takes, and it says
the freeze itself is released on time and `runLiveThink` is being reached — yet those
thinks emit almost nothing until the player lands.  So the residue is the release-frame
burst (oracle 18/9/11 across frames 8-10) versus the port's single 9-trace sweep at
frame 8 followed by silence until the landing burst.  That is where to look next:
the oracle does a full move-trace set on the *first* released think, the port does not.

## Instrument added

`QVMREC_FREEZEDEBUG=1` in `qvmdiff` prints, per think: `pm_type`, `pm_time`,
`cmd_msec`, `cmd_time`, which turn is frozen and which is live.  This is what stopped
the guessing — it showed the release frame was already correct, so the remaining 88 had
a different cause than the one this note started with.

## The superseded experiment (kept, because the reasoning is the useful part)

Setting `pm_time = 350` as a flat constant:

```text
wpn   : 208 missing  →  58 missing        (better)
live  : 0 value-diff → 470 value-diff     (broken)
move  : 0 value-diff → 470 value-diff     (broken)
dmg   : 21 value-diff → 3313               (broken)
```

Trap counts stay identical (`0 missing, 0 extra`); only the values diverge, i.e. the
port's *positions* do.  Reason: the game derives pmove's frametime from the command
(`cmd->serverTime - ps->commandTime`), the port steps a fixed 50 ms.  Under the old
harness every usercmd carried `serverTime = 0`, so the game moved the player nowhere
— and the port, frozen until frame 22, emitted nothing in those frames either.  Two
wrong facts cancelling exactly, which is how a 750 ms error survived every scenario
in the suite.

With a 350 ms freeze the port starts live thinks 14 frames early *and* steps them at
a fixed 50 ms while the game stands still.  Hence: land both together.

## The fix, as one change

1. Compute pmove frametime from `cmd.serverTime - ps.commandTime` (the port already
   parses the usercmd; `readUsercmd` simply drops the first word).
2. Then cut the freeze to ~350 ms and re-baseline every scenario.

Order matters for diagnosis: doing (1) first should be close to a no-op on the
current scenarios (their oracles have `serverTime = 0`, so pmove stops moving — which
will itself show up as value diffs, and *that* is the signal that the msec path is
live), then (2) restores the traces at the right frames.

## Ruled out on the way, all by measurement

For the `wpn` gap, none of these mattered — each was a plausible story until measured:

| suspected cause | test | result |
|---|---|---|
| `give` of a real weapon | `give ut_weapon_m4` vs an invalid name | identical traces |
| held attack button | `QVMREC_NOATTACK=1` | identical traces |
| extra client command ending the freeze | `QVMREC_CMD` = `status` / `frobnicate` / `say hello` / `give knife` in the live scenario | identical traces |
| `sv_cheats` | with and without `QVMREC_CHEATS` | identical traces |
| pmove running twice (`sv_pmoveDual`?) | snapvector count per frame; the cvar does not exist in this module | no such cvar, one pass per frame |

## Harness note this uncovered

Oracle files are tied to the record *encoding*.  After payloads started being
flattened onto one line (`\\n` escapes instead of a raw newline), the previously
recorded oracles began reporting 669–3313 "value diffs" across every scenario,
including `boot`, where no player exists.  Not a regression: re-record the oracles
whenever the recorder's output format changes.
