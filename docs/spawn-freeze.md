# The spawn freeze is charged twice per frame — once by level time, once by command time

Found while chasing the 208-trap gap in the `wpn` scenario.  **Ported now:** the
freeze countdown is charged `50 + 2 * cmd_msec` (level frame plus twice the command
milliseconds), and `cmd_msec` is only refreshed when the command time actually changes.
Together those took `wpn` from **208 missing to 78**, and a third rule — the spawn
settle runs the move shape twice when the command clock advances, which is the same
66 ms-chunk split CTF and FFA already modelled — took it to **73**, again with every
other scenario unchanged (boot/shot/live/move/ctf 0/0/0/0, dmg 21/16/1/1, austria ctf 1).

The second half of that is `readUsercmd` being reached twice in a frozen frame — the
freeze path and `runPmove` both call it.  The second read of the *same* command
computes a zero delta and overwrote the first read's, halving the charge.  Refresh
`cmd_msec` only when `serverTime` differs from the stored value and the charge is
correct again: 88 → 78.  Two endpoints pin the rate:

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

What remains is two specific things, both visible in the per-frame table below.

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

(Counts per usercmd frame; `G_MILLISECONDS`, `G_CVAR_UPDATE` and the configstring /
broadcast noise omitted.)

```text
frame   oracle                                            port
   8    TRAC=18 POIN=4 SNAP=2 LINK=3 ENTI=3               TRAC=9  POIN=2 SNAP=1 LINK=3 ENTI=3
   9    TRAC=9  POIN=2 SNAP=1 LINK=1 ENTI=3               LINK=10 ENTI=4
  10    TRAC=11 POIN=2 SNAP=1 LINK=1 ENTI=3               LINK=3  ENTI=4
  11..15 TRAC=2 POIN=2 SNAP=1 LINK=1 ENTI=3               LINK=3  ENTI=4
  16                                                      TRAC=9  POIN=2 SNAP=1 LINK=4 ENTI=6
  17                                                      TRAC=11 POIN=2 SNAP=1 LINK=4 ENTI=6
  18+   TRAC=2  POIN=2 SNAP=1 LINK=1 ENTI=3               TRAC=2  POIN=2 SNAP=1 LINK=4 ENTI=6
```

### Leads 1 and 2: both closed

**Lead 1 (doubled settle) — confirmed and ported.**  With it, frame 8 matches the oracle
exactly: `TRAC=18 POIN=4 SNAP=2 LINK=3 ENTI=3` on both sides.  The rule turned out to be
the same one the port already encoded for CTF/FFA: pmove consumes the command's elapsed
time in chunks of at most 66 ms, so a 100 ms command settles as 66 + 34 — two passes.
CTF/FFA simply happen to always receive such a command; on the objective gametype it
appears only when the client's command clock advances, so the branch is now keyed on
that rather than on gametype.

**Lead 2 (freeze too long) — not a freeze problem at all.**  `QVMREC_FREEZEDEBUG=1` after
the `cmd_msec` fix shows the countdown hitting zero at ms=350 and the first live think at
ms=400 — frame 8, the same frame the game releases.  The charge is correct.

### Remaining: live thinks that simulate nothing (frames 9–15)

```text
   9    TRAC=9  POIN=2 SNAP=1 LINK=1 ENTI=3               LINK=10 ENTI=4
  10    TRAC=11 POIN=2 SNAP=1 LINK=1 ENTI=3               LINK=3  ENTI=4
  11..15 TRAC=2 POIN=2 SNAP=1 LINK=1 ENTI=3               LINK=3  ENTI=4
  16                                                      TRAC=11 POIN=2 SNAP=1 LINK=4 ENTI=6
```

`runLiveThink` *is* being called on those frames (the debug print says so) and
`pmoveCycle` has no early return for a live player — yet the sim emits no collision
traps at all until frame 16.  So the port is simulating a state in which no trace is
needed while the game traces: the player is falling from the spawn and q3's
`PM_AirMove` → `PM_SlideMove` traces unconditionally, even for a zero-length move.  The proximate cause is in `walkMove`:

```c
    // standing still horizontally -> nothing to do
    if (state.velocity[0] == 0 and state.velocity[1] == 0) return .walked;
```

An idle player with no horizontal velocity never reaches `urtStepSlideMove`, so a
stationary live think emits zero collision traps — which is exactly what `live` and
`dmg` show, and why this looked right for so long.  But in `wpn` the *same* idle,
grounded player emits `POIN=2 TRAC=2 SNAP=1` every frame on both sides of the release,
and it keeps doing so for twenty frames.  So the game traces a standing player when the
command clock advances and does not when the command is a repeat.

The tempting fix is to drive the pass from `cmd_msec` instead of a fixed 50 ms —
`pmovePassMsec(cn, shape, cmd_msec)` — which would make `live`/`move`/`dmg` emit nothing
while idle (matching them) and `wpn` emit the probe pair (matching it).  **It is not
obviously right and was not tried blind:** in `move` the player *walks* across the map on
a repeated `serverTime`, so the game's movement step is demonstrably not zero when
`msec == 0`.  "The step is a fixed frame time, but the ground probes are skipped when no
time has passed" is a strange pair of rules, which is a hint that the per-frame pair in
`wpn` belongs to something the advancing clock enables elsewhere (a wall/floor recheck,
the `been_grounded`-style bookkeeping, or a state the settle left behind) rather than to
`msec` directly.

### Measured since: it is a descent-timing split, and the physics is already exact

Player z at each frame, firingrange `wpn` — oracle and port produce the **same values**
(33.00000 → 28.99320 → 23.98070 → 23.12500), so gravity, quantization and the landing are
all right.  Only which frame they land on differs:

```text
frame          8      9      10     11   12 ... 16     17     18 ...
oracle z     33.00  28.99  23.98  23.13 23.13     23.13  23.13  23.13
oracle trc     18      9     11      2    2        2      2      2
port   z     33.00     —      —      —    —       28.99  23.98  23.13
port   trc     18      0      0      0    0         9     11      2
```

So the game spends ~100 ms of fall on the release frame (33 → 29 is exactly
`0.5 · 800 · 0.1²` = 4 units ✓) and then continues the descent as two ordinary live
thinks of 50 ms each (29 → 24 is `80·0.05 + 400·0.05²` = 5.0 ✓).  The port's release-frame
settle runs the fall to completion, parks the player with `velocity = 0`, emits nothing on
the following frames — and then re-runs the *identical* fall eight frames later, at the
round-start respawn, which is where its 9/11 pair shows up.

Precise counts, current binary: **port 70 traces, oracle 84**, same 18-trace release
frame, identical descent values.  The port's descent simply resumes eight frames late
(16, 17) instead of 9, 10.

One contradiction left, and it is the next lead: `QVMREC_STEPDEBUG=1` (now wired in
`qvmdiff`) prints the step probes, and it shows probes *running* at ms=400 and ms=450 —
yet the recorded stream holds no `G_TRACE` at those frames, and resumes only at the
round-start respawn.  So either those passes belong to a window whose traps the recorder
does not capture, or they are a different pass than the ones the oracle runs there.  That
is a small, checkable question, and it sits in front of the descent-split fix rather than
behind it.

Consequences for the fix: the doubled settle is right (undoing it gives 78 and a 9-trace
release frame instead of 18), but the settle should consume ~100 ms and hand the rest of
the descent back to the per-frame thinks, rather than finishing it.  Two negative results
worth keeping so nobody retries them: adding `velocity[2]` to `walkMove`'s
"standing still" test changes nothing (the port really is parked on those frames), and
driving the pass time from `cmd_msec` contradicts `move`, where the player crosses the map
on a repeated `serverTime`.

### Lead 3 — steady state links (unrelated, still open)  From frame 18 both sides run 2 traces / 2 point-contents /
1 snapvector per frame, but the port links 4 entities and queries 6 boxes where the game
links 1 and queries 3.  Extra links and box queries are *structural* traps, so qvmdiff
does not count them as `extra` — they are invisible in the headline number and will still
be wrong after the gap closes.  Worth its own look, because three extra links per frame is
three entities the port believes exist.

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
