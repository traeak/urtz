# Differential state: native qagame vs the shipped QVM

One table, current oracles, so "how far along is the port" has one answer instead of one
per document. Every number below is `missing / extra / order / value` from
`tools/qvmdiff/main.zig`, logic traps only.

Reproduce (takes about 70 s for all four maps; the oracles live in `$ORACLE_DIR`, default
`/tmp/oracles`):

```sh
zig build qvmrec qvmdiff
ORACLE_DIR=/tmp/oracles REGEN=1 tools/sweep.sh            # records + diffs all four maps
ORACLE_DIR=/tmp/oracles tools/sweep.sh firingrange        # reuse oracles, diff only
```

`REGEN=1` matters more than it looks. The recorder changed how it writes payloads: a
payload containing a newline used to be written raw, so its tail landed on a stray line the
parser dropped. An oracle recorded before that (`oneLine` in `src/game/qvm_engine.zig`) makes
every multi-line payload look truncated *on the oracle side*, inflating each scenario's
value count. `wpn`'s 74 value diffs were purely that artifact; `dmg`'s 21 survived
regeneration and really are velocities.

## The matrix

Recorded 2026-12-27, all oracles in current format. Trailing column counts value diffs that
agree to within 2 f32 ulp — quantization noise rather than divergent logic.

| scenario | firingrange | mandolin | abbey | austria | ulp noise seen |
|---|---|---|---|---|---|
| `boot` | 0/0/0/0 | 0/0/0/0 | 0/0/0/0 | 0/0/0/0 | — |
| `shot` | 0/0/0/0 | 0/0/0/0 | 0/0/0/0 | 0/0/0/0 | — |
| `live` | 0/0/0/0 | 0/0/0/0 | 0/0/0/0 | 0/0/0/0 | — |
| `move` | 0/0/0/0 | 0/0/0/0 | 0/0/0/0 | 0/0/0/0 | 2 (fr, mand) |
| `ctf` | 0/0/0/0 | 0/0/0/**4** | 0/0/0/0 | 0/0/0/**1** | 3 (fr), 2 (abbey) |
| `ffa` | **2**/0/**1**/**3** | 0/0/0/**108** | 0/0/0/**96** | 0/0/0/**2** | 5, 18, **157**, 20 |
| `dmg` | 0/0/**1**/**7** | 0/0/**1**/**4** | **1**/0/**1**/0 | **1**/0/**1**/**1** | 2 (mand), 5 (austria) |
| `wpn` | 0/0/**1**/0 | 0/0/**1**/0 | 0/0/**1**/0 | 0/0/**1**/0 | — |
| `fire` | **0**/0/**1**/**18** | **0**/0/**1**/**18** | **0**/0/**1**/**18** | **0**/0/**1**/**19** | — |

Read it as: four scenarios exact on every map; the spawn/join/freeze path exact in shape and
value (`wpn`); and three real gaps — Free-For-All values, ragdoll velocities, and the weapon
subsystem.

## What each scenario drives

| name | what it does |
|---|---|
| `boot` | connect, no join — module init, configstrings, cvar registration |
| `shot` | connect + `kill`, no join |
| `live` | join, stand still; harness repeats `serverTime`, so command time never advances |
| `move` | join, then forward + right + jump; `serverTime` still fixed |
| `ffa` | `g_gametype 0`, two joins (the FFA spawn path) |
| `ctf` | objective gametype, `team red` |
| `dmg` | join, `kill`, ragdoll: limb entities, `SetBrushModel`, velocity dumps |
| `wpn` | join, `give ut_weapon_m4` refused (`sv_cheats` off), then held attack, `serverTime` advancing |
| `fire` | `g_gametype 0` + `sv_cheats` pre-seeded + `give all` + tapped attack + 120 frames — 30 bullet traces per oracle |

## Open items, ranked by what they are

1. **`fire` is shape-clean: 0 missing, 0 extra on all four maps** (from 147/140/140/147 at
   the first firing increment; `docs/weapon-give.md` has the shot block). What closed the
   last five was **unlink is not free**: the game unlinks a shot's impact temporary at
   +300 ms but never reuses that slot inside the recorded run, so it walks the entity
   high-water mark from 122 to 129 — seven `G_LOCATE_GAME_DATA` — while a port that returns
   the expired slot to the free list happily recycles slot 122 fifteen times and never
   extends at all. The visible symptom was exactly that histogram: oracle unlinks 122–124
   twice each and 125–129 once each, port unlinked 122 eleven times and 123 fifteen.
   The remaining `fire` number is 18–19 **value** diffs: the bullet directions. What they are
   took three passes to get right, and two of my intermediate conclusions were wrong, so the
   short version is here and the evidence is in `docs/weapon-give.md`:

   * the oracle's 30 offsets are **symmetric in yaw** (±2°) and **one-sided in pitch** (the aim
     at 10.986328125 down to 6.55, never above);
   * `ps.viewangles` was measured directly — `QVMREC_FIND=696.0` locates `ps` by a known origin
     component and `viewangles[0]` sits at the documented `ps + 152` — and it is **unchanged at
     the end of the run**. So the aim does not move, which killed my "it's the view model, not
     spread" claim, and it also means the `OP_CONST 0 / OP_MULF` RNG site in `func151254` is not
     this rifle's path;
   * 312 draw alignments (singles and all ordered pairs, raw state and `& 32767`, within each
     shot's true stream-ordered 12-draw window) matched nothing: best rms 0.554° against the
     ~1e-4 a real law gives. The window is 12 draws because pmove consumes 4 per frame, which is
     also why every index- and clock-based grouping I tried first was pairing the wrong draws.

   So the target is a per-shot perturbation, symmetric in yaw and bounded above by the aim in
   pitch, whose source draw is not a plain difference of two masked draws. The pitch bound is the
   strongest clue: something like `-random()*scale`, or a direction re-normalised after a
   horizontal kick. Do not "fix" this by removing the port's placeholder spread — with nothing
   behind it, removal makes the aggregate look better and the numbers worse.
 Plus the one shared ordering divergence (item 4).
   The shape of one shot, for reference —
   `G_UNLINKENTITY, G_TRACE, G_LINKENTITY, G_LINKENTITY` after the move's `G_SNAPVECTOR` and
   before the frame's two sweeps, plus the frame's own relink — and the constants (range
   16384, mask `100663297`, eye height 37.875 over `ps.origin`, 200 ms interval keyed on the
   attack *edge*).

   Earlier note here, kept because it is a trap: the shot's trap mix was first read off the
   disassembly profile as `G_POINT_CONTENTS ×2` and `G_SNAPVECTOR` per shot. The trap stream
   says otherwise — the per-shot `POINT_CONTENTS` gap is 2 and `SNAPVECTOR` gap 1, not 30.
   A static instruction mix is not a call sequence.
2. **`dmg` value diffs, now 7 + 4 + 0 + 1 (was 21 + 16 + 1 + 1).** Cause found and fixed:
   the gib ejection's z term divides by 32768 where the QVM divides by **32767** — the RNG's
   own maximum, `1.0f/32767` as a float literal at `func217992` instructions 218160..218170.
   The relative difference in that constant is 3e-5, invisible to a fit; the error shows up as
   `d·100·ΔK`, i.e. ~0.003 at the top of the draw range and ~0.0005 at the bottom, which is why
   one limb looked badly off and another looked fine. Full account, the disassembly excerpt, and
   the reasoning error that delayed it (a bogus "scale error would move the limbs opposite"
   elimination) in `docs/qvm-ragdoll-notes.md`.
   The original narrowing is kept below because the measurement method is the useful part:
   deriving limb velocities from the traces via `end = o + v·0.05`, and proving the RNG streams
   identical by watching data word 21044 under `QVMREC_WATCH`.

   *Original narrowing, for reference:* first divergence on mandolin, oracle record #15771, a limb trace (`mins = maxs = ±15`,
   `mask=1023`, `clip=65537`):

   ```text
   start  (-856.00000,-384.00000,-311.00000)          identical on both sides
   end    oracle (-860.32760,-378.04358,-299.99844)
          port   (-860.32760,-378.04358,-299.99860)   x,y bit-exact; z off by 1.6e-4
   ```

   The trace end is `o + v·0.05`, so dividing the delta out gives the limb velocity:
   oracle `(-86.552, 119.1284, 220.031)` against port `(-86.552, 119.1284, 220.028)`.
   **Both horizontal components match exactly and only `v[2]` differs**, by ~1.5e-5 relative.
   That says two things. (a) The ejection *yaw* is correct — a wrong angle would move x and y
   together. (b) It is not a float-order nit: 1.5e-5 relative at 220 is roughly 200 ulps, far
   more than differing expression order explains and far less than a different angle would
   give. It is a different vertical term.

   Ruled out by reading, not guessing: trig precision. The QVM's `AngleVectors` reaches sin/cos
   through TRAP_SIN/TRAP_COS, and the shim's handlers are `@sin(farg(...))` / `@cos(farg(...))`
   on f32 — precisely what `pmove.angleVectors` calls — so both sides evaluate the same function.

   Next step is the read-what-writes-it route, not another fit: the ejection law is
   `func205330 → func217992 → func217198` (`docs/qvm-ragdoll-notes.md`), so dump the z-term
   arithmetic of the last of those with `tools/qvm_pc.py` and compare it to the port's single
   expression. Fitting a constant until 220.028 becomes 220.031 is exactly the plateau trap this
   project has kept hitting.

   These are real numbers, not format artifacts — they survived oracle regeneration, unlike
   `wpn`'s old 74. The residue is now split into two kinds, in `docs/qvm-ragdoll-notes.md`
   ("The residue after the divisor fix…"): firingrange's 7 and one of mandolin's 4 are **1–2
   float32 ulps** of limb-position drift (hit fractions agree exactly), i.e. arithmetic order,
   worth touching only from inside that integrator; mandolin's other 3 are a genuine difference in
   the **death camera's slide** — its 0.25-unit descent probe reports `f=0.056989` against the
   port's `0.048284`, 0.9%, same sign every time, on the slope only mandolin has. That is the live
   bug in `dmg`.
3. **`ffa` values, 108 / 96 / 2 / 3 with 157 near-ulp diffs on abbey.** Diagnosed rather than
   chased, because the number does not mean what it looks like.
   The near-ulp 157 are coordinate fields at |y| ~ 1400, where one float32 ulp is 1.7e-4: the
   port's `ps.origin.y` differs from the game's by exactly one bit, from the first differing
   frame onwards, and never grows (0.0001, then 0.0002 in 5-decimal print, at pairs 43 → 163).
   `traceAnnClose` in `tools/qvmdiff/main.zig` already excuses those by field magnitude.
   What remains counted is mostly the hit *fraction*: e.g. `f=0.599037` against `0.599115` on
   a trace whose normal is `(0, 0.70711, -0.70711)`. Same start and end to five decimals, and
   the fraction still moves by 7.8e-5 — because the hit is near-grazing along a 45 degree
   slope, a one-bit change in the input coordinate maps into a large-ish change in where along
   the move the surface is met. So the 96 are the amplified tail of the same single bit, not
   96 separate value bugs.
   The fix is float *order* in the move integration (matching the QVM's expression shape in the
   pmove position update), not a wrong constant; nothing else explains a difference that is
   exactly one ulp and then permanent. Given the magnitude, fix it only while already in that
   code. Firingrange's ffa row is different in kind — 2 *missing* traps, and they are one
   event, not two coincidences: the game links **and later unlinks slot 119 a second time**
   (oracle records 13993 and 15732) and the port never emits that pair. Its shape, on a frame
   where the player is moving and has just fallen about 25 units:

   ```text
   ... TRACE (step-up burst) POINT_CONTENTS SNAPVECTOR
   LINKENTITY 119   LINKENTITY 0   ENTITIES_IN_BOX  ENTITIES_IN_BOX   TRAP_ATAN2 ...
   ```

   i.e. a step body: the temp is linked just before the player's relink, then the frame's two
   sweeps. The port's only step-body triggers are the idle one (13 consecutive frames with all
   three move fields zero) and the sixth dead think — both require the player to be *still*,
   which is why it emits the early one (both sides, record 1820) and not this one.

   The candidate rule is "spawn the body on a step-up / landing while moving", but it cannot
   be that broad: `ffa` is exact on mandolin, abbey and austria, so a rule that fired on every
   landing would push extras into those three. Whatever the real trigger is, it happens once
   in ~600 frames on firingrange and not at all on the other three maps in these runs.

   Correction of an earlier note here: I had recorded the firingrange ffa gap as the port
   *allocating* surplus temp entities 121/122 and unlinking the body three times to the game's
   one. That was measured against a pre-firing build and the free-list side has since changed
   (see the `fire` entry: expired shot slots are not returned to the pool). The current
   measurement is the opposite direction — the port is short one link/unlink pair, and has no
   surplus allocations.
4. **One ordering divergence in `wpn`, `ffa`, `dmg`, `fire`.** All four share it: the game's
   clock read plus the frame's cvar block sits between the first-think unlink and that think's
   probes. Do not fix it by dropping the move — see "The trap that this turned up" in
   `docs/spawn-freeze.md`: doing so gives a perfect 0/0/0 and takes `wpn`'s value diffs from
   74 to 1791.
5. **`G_PickPlayerStart` is not ported at all.** The harness pins the oracle's choice on every
   map, so spawn positions agree by construction, not by implementation. This hides real
   divergence and must be ported before spawn-related numbers can be trusted.
6. **Not started: cgame (760k of QVM) and ui.** There is no client-side oracle yet — the
   harness compares *server* trap streams — so a client differential has to be built first.

## What the headline does not show

`missing` / `extra` are computed against the aligned prefix: once the one shared ordering
divergence is hit, positional extras are no longer counted. So `0 missing, 0 extra` means
"nothing missing before the first reordering", not "identical multisets". Counting trap types
over the whole files shows what the number hides — `dmg`, port against oracle:

| map | G_POINT_CONTENTS | G_TRACE | G_LINKENTITY | headline |
|---|---|---|---|---|
| firingrange | 83 vs 83 | 157 vs 157 | **123 vs 122** | 0 missing / 0 extra |
| mandolin | **232 vs 215** | 235 vs 235 | 388 vs 388 | 0 missing / 0 extra |
| abbey | **83 vs 84** | 145 vs 145 | **112 vs 111** | 1 missing / 0 extra |
| austria | **83 vs 84** | 148 vs 148 | **104 vs 103** | 1 missing / 0 extra |

All of it sits in the death/ragdoll machinery. Two concrete leads:

* **abbey, austria** — one `G_POINT_CONTENTS` the game issues and the port does not, inside
  the gib loop, between linking one limb and tracing the next (oracle abbey record 11907, at
  the corpse origin `(-2000, 976, -7)`):
  `LINK limb156 → POINT_CONTENTS → TRACE → LINK limb157`. The per-trap table also shows the
  port linking and unlinking one entity (155) three times where the game does it twice.
* **mandolin** — the port issues 17 more point-contents probes than the game, one per frame
  across the whole ragdoll window (frames 40–55: oracle 6 / port 7, oracle 7 / port 8, and
  12 vs 14 on frame 49), with `0 missing` reported. It is not in `deathRagdollPhase` — the
  parts probe only once, when they come to rest. It is inside the move: frame 45 side by side,

  ```text
  oracle: ... GET_USERCMD PC PC PC TRACE TRACE TRACE TRACE PC PC PC SNAPVECTOR LINK ...
  port  : ... GET_USERCMD PC PC PC TRACE     PC     TRACE TRACE TRACE PC PC PC SNAPVECTOR LINK ...
  ```

  i.e. the port inserts one contents read between the first and second of four contiguous
  traces. Everything else on those frames matches — same four traces, same three probes before
  and after, same snap and relink — so the fix is whichever branch in the step/slide path runs
  a contents read after a hit, and why the game skips it here (the geometry is slope-ish on
  mandolin; the other three maps do not show this). Same subsystem as mandolin's 16 `dmg`
  value diffs, and the cheaper signal to chase, because the count does not move when the
  sequence shifts.  The value side of that pair has since been narrowed to the limb's vertical
  ejection term; see item 2, which is where the follow-up belongs rather than in the gate.

Use the per-type table for anything in this subsystem; the headline is only trustworthy for
scenario-level shape.

## Trust notes

* A number is only comparable to another number recorded by the same recorder version. When
  in doubt, `REGEN=1`.
* `missing`/`extra`/`order` are shape; `value` is argument agreement at matched call indices,
  computed *after* the shape diverges, so it shifts for reasons unrelated to the call being
  compared. Fix shape before reading values.
* **The environment used for the diff must match the one used to record the oracle.** The
  knobs (`QVMREC_CHEATS`, `QVMREC_GAMETYPE`, `QVMREC_ATTACKPULSE`, `QVMREC_WPN`) are read by
  both sides, and mismatching them produces a phantom bug rather than an obvious error:
  running the port with `QVMREC_CHEATS=1` against the cheats-*off* `wpn` oracle made the port
  accept `give`, fire a bullet at a game that had refused, and report `1 missing` with an
  extra entity, three traces and three links. That reads like a real defect. It was the
  harness. Two of the three "regressions" I chased today were this.
* The metric prints floats to 5 decimals (6 for one field); two ulp at that magnitude is
  visible in the output, which is why the near-ulp column above exists.
