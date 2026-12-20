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

---

# PM_StepUp / PM_StepSlideMove — the step-up branch (decoded this pass)

The clipped step-up path was previously noted as "cannot be translated until
fraction < 1.0".  Real collision now exercises it, and it is the single
shared cause behind every remaining value-diff:

  firingrange/move 2 · mandolin/move 16 · abbey/move 16 · austria/move 16
  CTF: abbey 22 · mandolin 5 · austria 23 · firingrange 31

Two functions, neither previously identified:

| function    | range               | role |
|-------------|---------------------|------|
| `func60091` | `0x2add4`–`0x2af50` | `PM_StepSlideMove` — the decision layer |
| `func59710` | `0x2a994`–`0x2adcf` | `PM_StepUp` — the attempt, given a step size |

## OP_BLOCK_COPY direction (settled, by call-site shape)

`@memmove(image[dest], image[src])` with `dest = r1` (deeper), `src = r0`
(top).  Confirmed independently at `0x2add9`, where the caller saves the
origin:

```
LOCAL 24  ->  [ &local24 ]
CONST 2166ca0; LOAD4; LOAD4; CONST 20; ADD  ->  [ &local24, Y+20 ]
BLKCPY 12  ->  copy FROM Y+20 (r0) INTO &local24 (r1)
```

Top of stack is the source.  This is the opposite of what an earlier pass
assumed, which is why the entry BLKCPYs in `func59710` read as "sets the
origin from nowhere" — they are *restoring* it.

## func60091 — PM_StepSlideMove

```c
save origin -> local24            // 0x2add9
save vel    -> local36            // 0x2adf0
if (PM_SlideMove(local92) == 0)  // 0x2ae14  func57714
    return 1;                     // 0x2ae2b   free move, nothing to step

save origin -> local52            // 0x2ae3b   post-slide position
save vel    -> local64            // 0x2ae52

if (PM_StepUp(local92, &local24, &local36, 18) != 0) {   // 0x2ae90
    origin   = local52;           // 0x2aea2   adopt the stepped result
    velocity = local64;           // 0x2aeb9
    pm_flags |= 32;               // 0x2aed0   PMF_TIME_LAND
    if (origin.z - arg <= 0.25)   // 0x2aef7   1073741824 = 0.25f
        *(X+48) = (int)(*(X+28) - arg);   // 0x2af22
    return 1;
}
return 0;
```

`18` is passed as a literal argument at `0x2ae7f` — STEPSIZE is a
parameter of the step helper, not a constant buried inside it.

## func59710 — PM_StepUp

```c
local104 = 1;
pm->maxs[2] -= 18.0;            // 0x2a9b6   45 -> 27  (the shortened hull)
pm->origin   = *saved_origin;    // 0x2a9ca   restore the PRE-move origin
pm->velocity = *saved_vel;      // 0x2a9e2   restore the PRE-move velocity
pm->origin[2] += 18.0;          // 0x2a9fa   raise by the step
blocked = PM_SlideMove(...);     // 0x2aa33
if (blocked == 0) {
    local104 = 0;
    pm_flags |= 32;              // 0x2aa63
    ... trace site 0x2ab1d  (solid mask, raised) ...
    d = dot(velocity, plane_normal);          // 0x2ab91
    d *= (d >= 0) ? 1.001 : 0.999001;       // OVERCLIP and its reciprocal
    velocity -= plane_normal * d;            // 0x2ac22..0x2acd1  x, y, z
    ... trace site 0x2ad93  (step-down, shortened hull) ...
}
pm->maxs[2] += 18.0;            // 0x2ab3e   restore the hull
return ...;
```

## Empirical confirmation (firingrange `move`, traces 33–36)

Dumped live from the interpreter with `QVMREC_DUMP=1 QVMREC_DUMP_FROM=33
QVMREC_DUMP_TO=36`, so these are read values, not inferred ones:

```
dump0  origin=(155.1844,695.5867,24.0000)  vel=(42.6991,-1.1934,-140.0000)
       trace ->(157.32,695.53,17.00) maxs=45  f=0.1250  end=(155.45,695.58,23.13)
dump1  origin=(155.4512,695.5793,23.1250)  vel=(42.6991,-1.1934,   0.1400)
       trace ->(157.32,695.53,23.13) maxs=45  f=1.0000
dump2  origin=(155.1844,695.5867,42.0000)  vel=(42.6991,-1.1934,-140.0000)   <- restored + raised
       trace ->(157.32,695.53,35.00) maxs=27  f=1.0000
dump3  origin=(157.3193,695.5270,35.0000)  vel=(42.6991,-1.1934,-160.0000)
       trace ->(157.32,695.53,17.00) maxs=27  f=0.6597  end=(157.32,695.53,23.13)
```

`dump2` is the signature of the decode being right: the x/y are back to
the pre-move values (24.00 z, not the 23.125 the slide reached) and the
z is exactly `24 + 18 = 42`, with the original velocity restored.  The
`maxs[2] = 27` in dumps 2 and 3 is the shortened hull from
`pm->maxs[2] -= 18`.

## Still to resolve before implementing

1. **`local92`** — passed unchanged as arg0 to both `PM_SlideMove` calls
   and to `PM_StepUp`.  Its producer in `func60091` is not obvious; it is
   read, not written, at `0x2ae0c`.  Likely the gravity flag or a
   pass-entity, but unconfirmed.
2. **The adoption test.**  `func59710` returns 0 or 1 from several exits
   (`0x2ab69`, `0x2adb9`, `0x2adc9`).  Which one fires on a successful
   step, and whether there is a "stepped further than the plain slide"
   comparison, is not yet pinned.  On this firingrange case both paths land
   on the same `z=23.13`, so the trace alone cannot discriminate — it
   needs a case where they differ.
3. **`*(X+48)` write at `0x2af22`** — offset 48 in `pmove_t`, set to
   `(int)(*(X+28) - arg)`.  Unknown field; `X+28` is the tracemask, so
   this is not obviously meaningful and needs a value dump to identify.

Items 1 and 2 are the blockers.  Both are answerable with a targeted
interpreter dump at those pcs on a map where the stepped and unstepped
paths diverge — abbey `move` (74 missing traces) is the likely place to
see it.

---

## func42838 — the airborne upper-body stuck-check (abbey `move` blocker)

The last remaining abbey `move` divergence is a single `trap_Trace` the
native never issues.  It is the *only* trace in `func42838` (one
`OP_ARG 32` contentMask site, pc `0x1f03d`, call at `0x1f04c`); every
other `OP_CALL` in the function goes to a helper or `trap106` (sqrt).

### Trace shape (decoded from the abbey oracle, two occurrences)

```
start = origin
end   = origin - 5.0 * (ps+96, ps+100, 0)     # const 0x40A00000 = 5.0
mins  = (X+184) with mins[2] temporarily forced to 10.0  # 0x41200000
maxs  = (X+196) = (15,15,45)
passEntity = ps+140 (client num)
contentMask = X+28 = URT_SOLID_MASK (0x2010001)
```

`ps+96 / ps+100` is the horizontal **wall normal** of the surface the
player is pressed against (observed `(-1, 0)` on both abbey hits, matching
the trace's `norm=(-1.00,0.00,0.00)`).  The sweep goes *into* the wall
(`end = origin - 5*normal`), and `f=0.0001` confirms the upper body
(`z ∈ [10,45]`) is embedded.  `mins[2]` is saved to `local188` at
`0x1efbc` and restored at `0x1f05a` immediately after the call, so the
hull mod is local to this one trace.

### Entry gate (all must hold to reach the trace)

| pc | condition | meaning |
|----|-----------|---------|
| `0x1eeb0` | `(ps+12 & 2048) != 0` | pm_flags bit 11 (always set in abbey move: `0x1800`/`0x1820`) |
| `0x1eed5` | `ps+40 < 0` | vz falling |
| `0x1eef8` | `ps+40 > -512` | vz not too fast |
| `0x1ef1d` | `ps+440 < global[0x207cbb4]` | stuck-counter below threshold (observed `0 < 3`) |

Plus the **call-site** gate.  `func42838` has three callers; on the abbey
`move` case the trace comes from the **`PM_WalkMove`** site (`func43626`,
pc `0x1f7c7`), gated on `*(X+212) <= 1` (observed `0`).  The two
`pmove`-level sites (`0x26c8a` needs `X+232 == 2`; `0x26f9d` needs
`Y+220 & 1024 != 0` and `global[0x2166c40] != 0`) are *not* taken here
— all read `0`/`1` in the dump — so the stuck-check is a walk-time probe,
not an air-time one.  (The player's `vz = -10` at the hit is the small
negative velocity of stepping down off the ledge, not a jump.)

### Why it does not change the player's position

After the call, `0x1f061` tests `local140 >= 1.0` (the trace fraction).
On the abbey hits `f = 0.0001 < 1.0`, so the "stuck, push out" branch at
`0x1f07b` is *not* taken and control falls through to the same path the
native already runs.  That is why the native's position matches the oracle
despite never issuing the trace — the divergence is purely the one-trace
ordering shift (`8 value-diff` = the cascade of every later call being
compared against the wrong oracle line).

### Port cost (why it is still open)

Replicating the trace requires modelling state the native `State` does not
currently carry:

1. `ps+96/100` — last horizontal wall normal (capture from the probe
   trace results in `walkMove`/`urtStepSlideMove`).
2. `X+212` — the `PM_WalkMove` call-site counter/flag gating the call
   (observed `0`; producer not yet identified).
3. `ps+440` — a stuck/air counter (semantics unknown; observed `0`/`1`).
4. `global[0x207cbb4]` — the counter's threshold (observed `3`, so
   `ps+440 < 3` is effectively always true here).
5. `pm_flags` bit 11 — always set in this scenario, but its setter is
   unidentified.

Items 2–5 are bare globals/offsets with no obvious producer in the
disassembly; each needs a value dump across thinks to pin its identity
before a faithful gate can be written.  A wrong gate fires the trace in
the wrong thinks and *adds* diffs rather than removing them, so this is a
deliberate stop rather than an oversight.

### Where it would slot in the native

In `walkMove`, the stuck-check runs *after* the step-slide probes and
*before* the committing slide — i.e. between the thin-probe tail of
`urtStepSlideMove`'s pre-slide and the raised slide.  Concretely, emit it
just before the `urtStepSlideMove(...)` call at the end of `walkMove`,
gated on `X+212 <= 1` and `-512 < vz < 0`:

```zig
if (probes and !down64) thinProbeURT(state, tf, view_dir);
// >>> func42838 stuck-check goes here (gated on the six fields above) <<<
var impact: f32 = 0;
urtStepSlideMove(state, tf, frametime, true, ground_plane, ground_normal, &impact);
```

The trace itself is a one-liner once the wall normal is in hand:

```zig
var saved = state.mins;
state.mins[2] = 10.0;
tf(&tr, state.origin, state.mins, state.maxs,
   sub(state.origin, scale(.{ wall_n[0], wall_n[1], 0 }, 5.0)),
   state.client_num, URT_SOLID_MASK);
state.mins = saved;
```
