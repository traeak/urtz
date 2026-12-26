# The spawn freeze costs control, not the frame — and it is charged by unprocessed command time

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

### Frame indexing: do not count G_GET_USERCMD

Every table above this section indexed frames by counting `G_GET_USERCMD`.  That is not a
frame counter: a frame can contain more than one usercmd read (the spawn settle reads it,
the think reads it), and the run then drifts by ~7 frames by the end of a 27-frame
scenario.  The reliable index is the per-frame cvar sweep — `G_CVAR_UPDATE` fires once per
registered cvar, 131 per frame on these maps:

```text
frame := floor(ordinal(G_CVAR_UPDATE) / 131) + 1
```

Re-indexed, `wpn` on firingrange (current binary):

```text
frame            1    2    3    4  5  6  7  8    9   10   11  12   13  14 ...
oracle traces    0   27   11    2  2  2  2  2    2    2    2   2    4   2 ...
port   traces    0   18    0    0  0  0  0  0    9   11    2   2    4   2 ...
```

Both sides do the doubled settle on frame 2 (the port's 18 is a subset of the oracle's
27 — the oracle also spends 9 traces there continuing the fall).  Then the game resumes
the descent on frame 3 while the port sits out frames 3–8 entirely: its first live think
is frame 9 (`QVMREC_FREEZEDEBUG` agrees — 9 freeze thinks covering ms 0..350, first
`LIVE think` at ms=400, and 18 pmove passes for 18 live thinks, so nothing is being
dropped).  Afterwards both are 2/frame and both show the same 4-trace frame 13, so this
is purely the tail of the freeze.

So the earlier claims in this note that "the freeze releases at frame 8 on both sides"
were wrong, and so was the "recorder may be dropping traps" worry: only 7 step-probe
prints appear against 70 recorded traces, which is probes ⊂ traces, not loss.  Both
were artifacts of the bad index.

### What that leaves as the actual question

The port freezes 8 frames (≈400 ms) longer than the game on this spawn, while `live`,
`move` and `dmg` all match at `pm_time = 1100`.  None of those three can see the
difference: `live` and `dmg` players are grounded, so there is no fall left to continue
and both sides emit nothing; and in `move` the sequence that matched is the walk, which
starts well after the freeze either way.  This is the first scenario in the suite where
the player is still falling when the freeze ends, which is why the number survived.

That points at the freeze being **state-driven, not a constant** — URT holds the player
until the round/session permits movement, and the scenario that advanced the command
clock also changed when that happened.  The next measurement is therefore not in pmove at
all: read `session0` and the round-state configstrings against the freeze window in the
wpn and live oracles, and see which of them differs at frame 3.  The port's constant is a
proxy that happens to be right for three of four scenarios.

## The residual 39, now attributed frame by frame

`G_POINT_CONTENTS` / `G_TRACE` per frame, firingrange `wpn`, corrected frame index (131
`G_CVAR_UPDATE` per frame), current build:

```text
frame   oracle              port
   2    pc=6   trace=27     pc=4   trace=18     ← settle: game descends further, port does not
   3    pc=2   trace=11     pc=0   trace=0      ← game still falling; port already parked
   4    pc=2   trace= 2     pc=0   trace=0
   5    pc=2   trace= 2     pc=0   trace=0
   6    pc=2   trace= 2     pc=2   trace=9      ← port's descent, 3-4 frames late
   7    pc=2   trace= 2     pc=2   trace=11
   8    pc=2   trace= 2     pc=2   trace=2      ← aligned again, stays aligned
```

The freeze itself is right (7 frozen thinks, release on schedule, 27 pmove passes for 7
frozen + 20 live — the control-free frozen frames do run).  What is left is *where the settle
leaves the player*: the port's release-frame settle lands the body, so frames 3–5 are a
parked, grounded frame and `walkMove`'s "standing still horizontally" return emits nothing,
while the game is still descending and probes twice per frame.  The port then reproduces the
same descent shape three to four frames late, and from frame 8 the two sides agree exactly.

So the fix is the settle's time budget, not the probes: the settle should consume the ~100 ms
that the 66 + 34 split accounts for and hand the remainder of the fall to the per-frame
thinks, instead of finishing it.  Earlier dead ends worth not repeating: adding `velocity[2]`
to the standing-still test changes nothing (the port really is parked in frames 3–5), and
shortening `pm_time` is the wrong knob — the freeze is already on schedule.

## Resolved: the frozen-frame think was a no-op twice over (wpn 39 → 23 → 3)

Two defects in my own "PM_FREEZE costs control, not the frame" implementation, both found by
asking whether the code did what it was written to do rather than whether it was called:

1. **`pmoveSingle` returns immediately for `PM_FREEZE`** (`.freeze, .intermission,
   .spintermission => return`).  Calling it with `pm_type` still 4 ran nothing.  The spawn
   settle site already used the right shape — save `pm_type`/`pm_time`, set 0, run, restore —
   and the new block simply hadn't copied it.  Fix: 39 → 23.
2. **The frozen think was missing its tail.**  Per-frame counts showed `G_REAL_TIME` (one per
   live think) at oracle 1 / port 0 on frames 2–6, i.e. the two entity sweeps, the
   `bot_enable` read and the realtime read were absent.  Fix: factor that tail out of
   `runLiveThink` and call it from the frozen path — but *not* the usercmd read, which would
   have put a second `G_GET_USERCMD` in the frame.  23 → 3.

Frame-by-frame counts now agree exactly through the whole spawn window:

```text
frame   oracle pc/trace/snap      port pc/trace/snap
   2        6 / 27 / 3               6 / 27 / 3
   3        2 / 11 / 1               2 / 11 / 1
   4..9     2 /  2 / 1               2 /  2 / 1
```

Result, all four maps: **wpn 3 / 0 / 1 / 74** (was 208 when this line of work started),
`fire` 156 / 149 / 149 / 156, and every other scenario byte-for-byte at its previous
baseline — boot/shot/live/move 0/0/0/0, ctf 4 (mandolin) and 1 (austria), dmg 21/16/1/1.
`zig build test` green.

The instrument's role here is worth noting: `QVMREC_FREEZEDEBUG` printed a line at the top of
every pmove pass and reported 27 passes for 7 frozen + 20 live thinks, which I read as proof
the frozen frames were working.  They were being *called*; they were returning on the first
line.  An instrument placed before the early return measures dispatch, not work — so the
per-frame trap counts, not the pass count, are what settled it.

## wpn reaches zero shape diffs (3 → 0 missing, 0 extra, all four maps)

Two more defects in the same frozen-think path:

1. **`unprocessed` was computed before the usercmd read**, so the gate for "did a new command
   arrive" used the *previous* frame's command time. The whole frozen-think path ran one
   frame late, and the first post-spawn think — where the oracle does its sweeps and releases
   the body — emitted nothing at all. The charge still uses the top-of-think value (that is
   what pinned the release frame); only the decision uses the freshly read one.
2. **The first think after a spawn has a different tail**: `G_ENTITIES_IN_BOX ×2` then
   `G_UNLINKENTITY` on the player's own gentity, before anything else in the think, and with
   no `bot_enable` + realtime pair. Later frames keep the pair and drop the unlink.

Result: `wpn` = **0 missing, 0 extra** on all four maps (208 → 3 → 0), `fire` 147/140/140/147,
every other scenario still exactly at baseline.

## The trap that this turned up: shape can be perfect while values are wrong

Reading the oracle's frame as `GET_USERCMD EIB EIB UNLINK` → clock → *next frame's* cvar
sweep → probes suggests the think simply stops at the unlink, with the move starting on the
next frame. Implementing that produced **0 missing, 0 extra, 0 order** — a perfect shape
match — and took value diffs from 74 to **1791**. The time is not discarded by the game, it
is *carried*: its next move covers the skipped interval, so dropping the pass desynchronises
every position from there on and the cascade shows up in every later trace and link.

So the remaining 1 order + 74 value diffs are the same thing: the oracle's clock and cvar
block sits between the unlink and the probes, and the frozen interval accumulates into the
next move instead of being simulated one-pass-per-frame. Fix the accumulation, not the trap
order — chasing the order again will buy a perfect shape and a worse port.
