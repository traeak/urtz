# PM_StepSlideMove — mechanical translation notes

Reverse-engineered from `extracted/disasm/qagame.qvm.txt` (qagame QVM).
Tooling added to support this:

| Tool | What it gives you |
|---|---|
| `QVMREC_PC=1 ./zig-out/bin/qvmrec ...` | `TRAP <num> pc=<hex>` per trap on stderr |
| `QVMREC_DUMP=1 ./zig-out/bin/qvmrec ...` | pmove/playerState field dump at each trace |
| `trace ... mins=(..) maxs=(..)` in the jsonl | trace hull + result, comparable oracle vs native |

## Function map

| QVM func | Range | Role |
|---|---|---|
| `func53418` | `0x26437`–`0x26ffa` | `pmove()` — dispatcher; tail is `trap42` (SNAPVECTOR) on `X+32` |
| `func46773` | `0x21920`–`0x21e29` | `PM_GroundTrace` — `origin -> origin + (0,0,-0.25)` |
| `func54981` | `0x27587`–`0x27b0a` | **`PM_StepSlideMove`** — 484 instrs, 3 trace sites |
| `func56639` | `0x287c9`– | thin-hull step probe, \|d\| = 4.0 |
| `func57714` | `0x293d9`– | `PM_SlideMove` — the real velocity move |

## Struct layout (established by value, not guessed)

The bytecode chain is `OP_CONST 0x2166ca0; OP_LOAD4; OP_LOAD4`:

```
X = *(0x2166ca0)              pmove_t
  X+0    -> Y                 playerState_t *
  X+28   = 0x2010001          tracemask
  X+184  = (-15,-15,-24)     mins
  X+196  = ( 15, 15, 45)     maxs
  X+224                       trap_Trace fn ptr

Y = *X                        playerState_t
  Y+12                        guard word tested by step-slide entry
  Y+20 = origin               (152.52, 695.83, 32.00 observed)
  Y+32 = velocity             (10.25, -3.50, -40.00 observed)
  Y+140                       passEntityNum
```

`OP_BLOCK_COPY` copies **from r0 (top) into r1 (second)** — verified against
`code/qcommon/vm_interpreted.c:517` (`memmove(&image[desti], &image[srci])`
with `srci = r0`, `desti = r1`) and `src/vm/interp.zig:191`.

## Entry guard

```c
if ((Y[12] & 12) == 0 && (Y[12] & 32) == 0) return;   // 0x2758c..0x275cd
Y[12] &= ~13;                                          // 0x275ce..0x275f4
if ((Y[12] & 16) == 0) return;                         // 0x275f5..0x27618
```

Observed values: **64** at the spawn-completion (neither bit set → step-slide
bails, only GroundTrace fires) and **4192 = 0x1060** in steady state (bit 5
set → step-slide proceeds). This is why the spawn-completion and the moving
thinks have different trace shapes.

## The probe direction

```c
dir = { *0x2166c14, *0x2166c18, 0 };   // horizontal view direction
len = TRAP_SQRT(dot(dir, dir));
if (len != 0.0) { dir *= 1.0 / len; }   // VectorNormalize
```

`dir` is the **yaw** direction flattened to z=0. Confirmed by observation: the
probe angle tracks the scenario's ~1 deg/frame yaw turn (22.0 -> 22.96 ->
23.95 deg across consecutive thinks) while the velocity direction does not.

## gravity selects the probe scale

`gravity` is the function argument (frame offset 152, i.e. `ENTER 144` + arg slot 8).

| Call site | gravity | Probe |
|---|---|---|
| `0x216d7` (from `func46527`, spawn path) | **1** | `end = start + dir * 10.0` |
| `0x26dba` (from `pmove()`) | **0** | `end = start + dir` (unit, \|d\|=1.0) |
| `0x27a9d` (recursive) | **0** | unit |

`gravity != 0` block (`0x276f6`):
```c
start = origin;  start[2] += -24.0;              // feet level
end = start + dir * 10.0;
```
`gravity == 0` block (`0x27770`):
```c
start = origin;  start[2] += (float)X[164];
end = start + dir;
```

## Trace sites inside step-slide

All three use `mins = X+184`, `maxs = X+196`, `fn = X+224`:

| pc | contentMask | passEntityNum | notes |
|---|---|---|---|
| `0x2783d` | `65537` (0x10001) | `Y[140]` | first probe |
| `0x2791b` | `65537` (0x10001) | `local112` | retry with a different passentity |
| `0x27a1b` | `33619969` (0x2010001) | `Y[140]` | solid-layer probe |

Post-trace logic at each site:

```c
if (trace.fraction >= 1.0) goto next;
if ((local104 & 8) == 0) goto next;
Y[12] |= 8;                    // set the step flag
```

The middle site additionally requires `local112 != 0 && local108 == 0` before
re-tracing.

## Tail

```c
// 0x27a43: gravity != 0 -> recursive call with origin lowered by 24
if (gravity != 0) {
    origin = local72;                       // NOTE: local72 is never written
    X[28] = Y[12];                         // hmm — see below
    Y[12] = Y[12] - 24.0f;
    PM_StepSlideMove(0);
    goto end;
}
// 0x27aa5
Y[12] |= 4;
if (gravity == 0) goto end;
if ((Y[12] & 12) == 0) goto end;
func45912(local112);
```

**The `local72` read at `0x27a60` is never written in this function.** It is
dead in our scenarios because the guard at function entry bails whenever
`Y[12]` is 64, so the `gravity != 0` path from `0x216d7` never reaches it.
Do not translate it literally — assert instead.

## Per-think trace sequence (steady state, 8 traces)

```
1  0x27a1c  27a1c  |d|=10.0   solid mask 0x2010001
2  0x219e4  GroundTrace        origin -> origin - 0.25 z
3  0x27a1c          |d|=10.0   solid mask
4  0x2783e          |d|= 1.0   trigger mask 0x10001, at origin+38 z
5  0x27a1c          |d|= 1.0   solid mask, at origin
6  0x28d0f          |d|= 4.0   THIN hull (-4..4 z), at origin+38 z
7  0x29916          PM_SlideMove, real velocity
8  0x219e4  GroundTrace
```

## Open questions before translating

1. **`Y+12` identity — RESOLVED as `pm_flags`.** The guard only makes sense
   against the `PMF_*` bits (`code/game/bg_public.h:148-163`):

   | bit | name | use in step-slide |
   |---|---|---|
   | 12 | `PMF_JUMP_HELD(2) \| PMF_BACKWARDS_JUMP(8)` | entry: required with 32 |
   | 13 | `&= ~13` clears `PMF_DUCKED(1)` + bits 2,3 | entry cleanup |
   | 16 | `PMF_BACKWARDS_RUN` | entry: must be **clear** |
   | 32 | `PMF_TIME_LAND` | entry: the bit that lets steady state through |
   | 8 | `PMF_BACKWARDS_JUMP` | set after a clipped probe |
   | 4 | unnamed in this header | set in the tail |

   Observed: **64** (`PMF_TIME_KNOCKBACK`) at the spawn-completion — neither
   12 nor 32 set, so step-slide bails and only `PM_GroundTrace` fires.
   **4192 = 0x1060** (`PMF_FOLLOW|PMF_TIME_KNOCKBACK|PMF_TIME_LAND`) in
   steady state — bit 5 set, so step-slide proceeds.

   Note this means URT's `pmove_t` puts `pm_flags` at +12, not +8 as in
   ioq3. `Y+8` reads 0 in both dumps. The native's `State.pm_flags` maps
   to `Y+12`.
2. **`local104`, `local108`, `local112` — RESOLVED as unreachable in the
   current scenarios.** All three are read but never written anywhere in
   `func54981` (checked every `OP_LOCAL` in `0x27587..0x27b0a`; no
   `OP_STORE4` follows, and no `OP_BLOCK_COPY` range covers 104..112).
   They are gated behind `trace.fraction < 1.0` — and every trace in the
   firingrange move scenario returns `f=1.0000`, so the `GEF` at each site
   jumps past them entirely. Translate the `f >= 1.0` path now and assert
   `unreachable` on the clipped path until a scenario exercises it.
3. **`X+164`** — read as a float offset in the `gravity == 0` block.
   Unknown field.
4. **`0x2166c14` / `0x2166c18`** — written from ~20 sites; need to confirm
   they are refreshed per-frame from viewangles before step-slide runs.

## Current differential

```
firingrange boot   0 missing, 0 extra, 0 value-diff
firingrange shot   0 missing, 0 extra, 0 value-diff
mandolin   boot   0 missing, 0 extra, 0 value-diff
firingrange live  5 missing, 0 extra, 3 value-diff
mandolin   live   5 missing, 0 extra, 3 value-diff
firingrange move 87 missing, 0 extra, 4 value-diff
```

Native emits 60 of the oracle's 153 move traces. Tests: 47 pass.

## RESOLVED: local104 / local108 / local112 are trace_t fields

The blocker was that these three locals are read but never written inside
`func54981`.  They are written by the `trap_Trace` call itself: the
destination is `local60` (`OP_LOCAL 60 / OP_ARG 8` at `0x277dc`), and
`trace_t` (`code/qcommon/q_shared.h:867`) is 56 bytes:

| offset | local | field |
|---|---|---|
| 0  | 60 | allsolid |
| 4  | 64 | startsolid |
| 8  | 68 | **fraction** |
| 12–20 | 72,76,80 | endpos |
| 24–32 | 84,88,92 | plane.normal |
| 36 | 96 | plane.dist |
| 40 | 100 | plane.type |
| 41 | — | plane.signbits |
| 44 | **104** | **surfaceFlags** |
| 48 | **108** | **contents** |
| 52 | **112** | **entityNum** |

`fraction` at `local68` confirms the base (`0x2783f: LOCAL 68; LOAD4;
CONST 1.0; GEF`), and the shim writes exactly 56 bytes
(`vmargs.block(..., args[1], 56)`).

## What the clipped path actually does: SURF_LADDER

`SURF_LADDER = 0x8` (`code/qcommon/surfaceflags.h:65`).  So the guard

```c
if (trace.fraction >= 1.0) skip;
if ((trace.surfaceFlags & 8) == 0) skip;
pm->flags |= 8;
```

is **ladder detection**: a clipped trace whose surface is flagged ladder
sets `PMF_BACKWARDS_JUMP` (8).  The three sites differ only in mask:

- `0x2783d` (site1, trigger mask 0x10001) — ladder probe at head level
- `0x2791b` (site2, trigger mask, `passent = trace.entityNum`) — the
  second ladder probe, gated on `contents == 0 && surfaceFlags != 0`
- `0x27a1b` (site3, solid mask 0x2010001) — the move probe; on a
  ladder hit with gravity != 0 it recurses with gravity = 0

## OP_STORE4 direction (corrected reading)

`interp.zig:172`: `st32(image, mask, r1, r0)` where `r0 = stack[sp]`
(top) and `r1 = stack[sp-1]`.  So **the address is `r1` (deeper), the
value is `r0` (top)**.  This is why `0x27865..0x27877` stores the
*address* `Y+12` into `local136`, and the following
`LOCAL 136; LOAD4; LOAD4` chain dereferences it to reach `pm_flags`.
