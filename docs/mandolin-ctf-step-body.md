# mandolin/ctf divergence — the step-event body spawn

Status: RESOLVED for all four maps — mandolin/ctf is 0/0/0 with only
sub-unit float noise left.  Trigger rule and evidence: see “Resolution”.

## Symptom (tools/sweep.sh)

```text
mandolin/ctf   2 missing, 0 extra, 1 order, 1 value-diff
```

Oracle links a temp entity (`link ent 407`) during CLIENT_THINK #29 (scenario
frame f=28, the first `upmove` frame after the 1100 ms spawn PM_FREEZE) and
unlinks + `TRAP_MEMSET 880` (frees) it ~350 ms later.  The native never
spawns it.  The free-list pop means no `G_LOCATE_GAME_DATA` precedes it;
407 is the CLIENT_BEGIN temp body recycled after its expire-unlink.

## QVM path (extracted/disasm/qagame.qvm.txt)

```text
vmMain CLIENT_THINK
  → func155718  (ClientThink)
      ent = &g_entities[cn];  gentity_t+520 = gclient_t* (ps at client+0,
      ps = code/qcommon/q_shared.h playerState_t: commandTime@0, pm_type@4,
      pm_flags@12, pm_time@16, origin@20, eventSequence@108, events[2]@112..,
      eventParms[2]@120..; gclient_t tail: +464 = lastConsumedEventSequence,
      +4044 = lastBodyTime, +4072 = savedOrigin vec3, +4396 = touchCandidate)
      trap36(G_ENTITY_RESET)(ent->client + 472) each think
      gate: !(ent->s.eFlags & EF_DEAD(1)) && global 0x2081804 == 0
    → func154089  (runs EVERY think, spawns only on f28)
        gate: ps.pm_type != 3 (URT PM_FREEZE == 3? — see probe note)
        gate: client+4324 == 0 ; client+220 & 2 == 0 ; byte client+495
        guard (in func152219): if (client[464] >= ps.eventSequence) return
        then per new event: consume ring, and for the trigger event:
      → func152219
          alloc = func277695(client->ps.origin, teamWord)
      → func277695 = entityAlloc(func277165 free-list) + fields
          (eflags |= 2048, +568 = level.time, +572 = 1)
          + func278138 (set origin) + trap30 G_LINKENTITY
```

## Empirical discriminator (qvmrec QVMREC_PROBE client dumps)

Probe = dump g_entities[0].client (0x18ca0) per frame, frames 27/28/29:

| field            | abbey f27→f28      | mandolin f27→f28        |
|------------------|--------------------|-------------------------|
| eventSequence    | 1 → 2              | 1 → 3                   |
| new events       | 99                 | **6 (EV_STEP_4)**, 99   |
| lastConsumed 464 | 1 → 2              | 1 → 3                   |
| all other gates  | identical (0/100)  | identical               |

URT `event_t` numbering (native `pmove.zig Event`, confirmed by
`code/game/bg_public.h`): 1 footstep, 2 metal, 3 splash, 4 wade, 5 swim,
**6..9 = EV_STEP_4/8/12/16** (absent from the native enum), 10.. fall.

The mandolin player runs into a 4-unit step at f28 (the trace window shows
the step-slide probe `allsolid=1 start=1` at the feet) → pmove pushes
EV_STEP_4 → qagame's per-think body update spawns + links the temp entity.
abbey/firingrange never push a step event → never spawn.  abbey's earlier
EV_STEP_16 (event 9, consumed around f26) did NOT spawn — so either only
EV_STEP_4 (or a subset) triggers, or an additional per-event condition
applied.  Verify during implementation by counting which step events appear
in oracle traces (`events[]` ring is visible only via qvmrec probe; the trap
signature of a spawn is `G_LINKENTITY <fresh ent>` with no preceding
G_LOCATE_GAME_DATA, pc c9594 via LINK_PC_DEBUG).

## Corrections to existing native comments

`qagame_native.zig` pmoveCycleShape's abbey "wall-jump mover re-link" of
hardcoded `g_entities[155]` is a **misattribution**: abbey's `link ent 155`
comes from the *same* allocator (pc 0xc9594) during **CLIENT_BEGIN** as the
round-start temp body, and from `8081a` relinks it twice at spawn.  The
wall_jumped hardcode fires on no current map (no extra links in any sweep),
i.e. it is dead code.  Delete it with the fix, or leave until the step path
is proven.

## Outcome

Implemented (sweep: firingrange/mandolin/abbey/austria, boot+shot+live+move+ctf):

* `wall_jumped` now triggers a real spawn via `spawnStepBody()`:
  free-list-first allocation (min-index pop — QVM `G_AllocEntity` scans
  low-to-high; abbey/move proves it: it reuses 155 while 156/157 are
  also free), `s.number` stamp, link, temp-body expiry.  This *replaces*
  the hardcoded `g_entities[155]` (which matched abbey/move only because
  its free-list head was 155) and abbey/move is now 0/0/0/0 with the
  genuine mechanism.
* expired temp bodies (pending-unlink jobs) return their slot to the
  free list, as `G_FreeEntity` does.

Still open — mandolin/ctf (2 missing, 1 order, 1 value): the oracle
pushes ps events 99+**6** at f28 and spawns the body that same think;
6 matches EV_STEP_4 positionally, but the QVM pushes it far more
sparingly than q3's dz-bucket rule predicts — abbey's stair climb
(dz 0.5..8.5) and mandolin's own grounded 1.4-unit step push **nothing**,
abbey's jump frame pushes (99, 86).  Modeling emission by dz either
over-spawns (extra links) or mis-times (order).  Next step: decode
func154089's event consumption block instruction-by-instruction —
which event values reach the spawn — rather than guessing from q3.

## Resolution (same session)

The rule is **not** event-value-based.  func154089 branches only on the
event *counter* (verified: no event value, nor 6/39/86/93/99, appears as
a constant anywhere in the function).  The full-frame probe across all
four maps × {move, ctf} gives a perfect correlation:

> the body refresh spawns iff `ps.eventSequence` advanced **by 2 or
> more** within one CLIENT_THINK; `gclient_t+464` is re-synced to
> eventSequence every think regardless (that's why one-shot triggers
> never look like pending events on the next think).

adv-2 frames: mandolin/ctf f28 (events 99+6), abbey/move f36 (99+86) —
exactly the two mid-run spawns.  Every adv-1 frame spawns nothing.

Implemented as `state.event_sequence - last_event_seq >= 2` in
pmoveCycleShape.  The native pmove already pushes two events on both of
those frames (jump + land/step), so it fires at the right frames on both
maps; the `wall_jumped` trigger is kept as a co-trigger since it is the
one native-observable that reliably co-occurs.  Result: mandolin/ctf is
0 missing, 0 extra, 0 order — only 4 sub-unit float trace diffs remain,
same class as firingrange/ctf's pre-existing one.

Remaining fidelity item (not blocking): model the oracle's full event
emission (URT ids 32/86/93/99) in pmove; when event parity lands, the
wall_jumped co-trigger can be dropped and the adv>=2 rule stands alone.

## Debug tooling built while investigating

* `qvm_engine.link_notify` hook (commit 0583b79): shim reports link/unlink
  entity numbers so `r.linked` mirrors the real engine; BODY_DEBUG now
  truthful.
* interp `trace_call_instr` / `QVMREC_CALL=<entry pc>`: prints
  `CALL <func> from pc=<hex>` for any target function.
* qvmrec `QVMREC_PROBE` in ctf/move: dumps gclient_t/ps fields
  (eventSequence@+108, events[2]@+112, lastConsumedSeq@+464) per frame.

## Rejected hypotheses (don't retry without new evidence)

* "spawn on any ascending step event" — abbey/move has 5 accepted
  ascending steps (dz 0.5..8.5), oracle spawns zero of them.
* "dz-threshold/bucket rule in pmove" — same counterexample from the
  other side; grounded steps never push events in the QVM.
* "gametype (CTF-only) gate" — abbey/move (FFA) spawns at think 37 via
  the wall-jump path; the early spawn bodies (think 2, evseq=0) prove
  event-freshness is not required.
* "refresh timer" — spawn frames differ per map with no periodic
  pattern (think 29 vs 37; other maps never).


## The remaining mandolin/ctf value diffs are physics, not rounding

4 value diffs at f39 (last frame), isolated with per-frame probes
(`NATIVE_PROBE=1` in qvmdiff, `QVMREC_PROBE=1` nprobe lines in qvmrec):
state is identical through f38, then f39's accel gains oracle +50.25 y
vs native +46.75 from the same v=(122.5, 185.75, -183.5).

Visible gap already at f38: oracle `pm_flags=0x1000` (4096), native
0x0/0x2.  In this QVM, 4096/8192 are URT movement/animation-state bits
(the extracted header keeps q3's FOLLOW/SCOREBOARD names but the QVM
disagrees): `func40966` toggles 4096 via a slide-animation state machine
(sets it when clearing fails, clears `& ~4096` on slide end, then picks
an anim 26/30 from a byte at pmove-state+25), and `func54475` — the
spawn-body helper called from func154089 — tests `pm_flags & 8192`.
Neither bit is modeled natively.  Nothing multiplies 4096 into velocity,
so the Δv is a separate f39 accelerate/friction branch difference — its
own task, not part of the spawn work.

## The other two ctf "float-noise" candidates — classification

**firingrange/ctf (1 diff, logic #7995, f35 mid-pmove).**  Not rounding:
the diverging trace's inputs were captured on both sides and are
bit-identical (oracle mid-frame pre-snap v=(189.04651,33.62589) via
`QVMREC_DUMP_FROM=102 QVMREC_DUMP_TO=102`; native `PRESNAP` line
189.046510,33.625885).  All frame-boundary states match for all 40
frames (probe-diffed).  Yet the slide trace dest differs by ~0.01.  The
displacement direction is the view vector (~34°), not velocity, so the
operation is in the trace-direction computation; suspect a single fused/
reassociated float op.  Needs an op-level trace of that expression
(`NATIVE_PROBE` + dump tooling is now in place).

**austria/ctf (1 diff, logic #1984).**  Not float at all: `G_PRINT` of
G_InitGame's startup line — oracle "3 teams with 96 entities", native
"2 teams with 96 entities".  Entity side agrees exactly (96 = 48 red +
48 blue, confirmed identical in abbey 31/2 and mandolin 162/2).  The
counting routine (func2344: scans gentities testing `+532`, `+612`,
`+552 & 1024`, compares `ent+612` strings via func36306, chains
`+728/+732`) yields 3 on austria despite only two team names in the
BSP.  URT's team-registration has a third contribution (flag entities,
a neutral/base team, or an extra registered name) that the red|blue
bitmask model cannot express.  Needs a decode of func2344's control
flow (or probing `ent+612`/`+532`/`+552` per entity at the print moment
in the QVM) before it can be modeled — do not guess.

## austria team-count — fully solved

`QVMREC_TEAMSCAN=1` replays func2344 (G_InitGame's "%i teams with %i
entities" scanner) inside the oracle.  The scan is a union-find-ish
grouping: every entity with `+532 != 0 && +612 (team string) != 0 &&
!(+552 & 1024)` becomes a chain head ("team"), and every later entity
whose team string matches a head joins its chain and gets the 1024
visited bit; the print is `heads` teams with `visited total` entities.
State at func2344 entry (QVMREC_TEAMSCAN): 96 team entities on austria,
all unvisited; strings are only {blue: 48, red: 48}.  Two distinct
names, but the oracle prints THREE heads.

The QVM's own chains (dumped via the +732 prev / +728 next pointers it
leaves behind) show why: head 88 blue = 47 nodes, head 104 red = 48,
head 167 blue = 1.  One blue never joined the blue chain.

`func36306`, the comparator, is a word-at-a-time strcmp: it compares
four bytes at once; equal words fall through to a zero-byte test, and
only *then* advance.  For a string whose length is a multiple of four
("blue") the NUL lives in the FOLLOWING word, so the words-equal test
for the post-terminator bytes runs FIRST — and those bytes are
uninitialised heap.  Head 88's string has tail `00 91 76 01`, entity
167's (a game-spawned entity, allocated separately from the 96) has
tail `00 91 75 01`; the lane-2 byte differs, func36306 returns
nonzero, and "blue" != "blue" for exactly one pair.  That is the third
team.

Consequences:
- The oracle's teams number on austria is a QVM heap-layout artifact,
  not a semantic fact.  abbey/mandolin/firingrange print the honest
  distinct-name count (2/2/0) because no multiple-of-4 team string has
  a split tail word there.
- The native port keeps the distinct-name mask (exact on three maps,
  off by one only on austria/ctf — the single remaining value-diff in
  the sweep).  Replicating it would mean modelling the QVM allocator's
  free-list contents at spawn time, which no engine-visible state
  exposes.
- func36306's overrun is a real QVM bug (word-wise compare testing
  equality BEFORE the terminator check); worth remembering if a
  team/string comparison ever looks heap-sensitive again.

Tooling added with this finding: `QVMREC_TEAMSCAN=1` (print-time
filter replay + chain dump), `enter_instr/enter_fn` + entry snapshot
(`teamScanEntry`), and fixed `trace_call_instr`/`QVMREC_CALL`, which
compared the jump-table BYTE ADDRESS instead of the function index and
had stopped matching entirely (the `; > funcN` labels are function
indices; `ips[N]` is their byte address).

## firingrange #7995 — one-ulp trace-direction artifact

The last firingrange/ctf value diff is G_TRACE #7995: identical start
(449.1966,707.2542,44.6250), but end.y differs by ONE ulp of f32
(oracle 712.844970703125 = 0x44323614, native 712.8449393510818 =
0x44323613).  Root-causing via the QVMREC_ARGPC / STEP_DEBUG probes:

- The probe is the step-slide gravity-branch trace (func161842,
  site 0x27a1c; the block is reached by tail-jump, so an enter-hook on
  its function label never fires — the scan hook instead rides the
  trace syscall pc, QVMREC_SCANTRAP).
- Matching probes by trace start, oracle and native agree on the probe
  geometry; the yaw differs by ~1e-4 deg, the trace end by 1 ulp.
- Native dir = AngleVectors(cmd yaw) = (0x3f54411d, 0x3f0f1f65), unit
  length.  The oracle's dir = (0x3f544133, 0x3f0f1f9a) with NORM
  1.0000028 — provably not any AngleVectors output (cos/sin pairs are
  unit) and reproducible by no angle float within +-8 ulp of the native
  angle under either sinf or double-sin-then-truncate (checked against
  glibc sinf directly).  It is a systematic +2.8e-6 RELATIVE scaling of
  the whole vector — i.e. the QVM's reach is |d| = 10.000028, not 10.
- So the QVM's step-slide direction carries a small extra component
  (velocity bleed or sway, upstream of the trace), not a trig rounding
  difference.  No engine-visible field (scanned the whole gclient_t and
  gentity for the yaw float: QVMREC_SCANTGT) holds the intermediate;
  it only exists on the operand stack.

Left as the single known value-diff on firingrange/ctf: cosmetic,
1 ulp on one trace of 9303 compared calls, and the direction source has
no deterministically reproducible native model yet.

## mandolin f39 — friction fit, rule still open

The four mandolin/ctf value diffs are the step-slide probes on the two
landing frames (f39/40).  State from QVMREC_PROBE (ctf): the jump at
f28 sets pm_flags 0x3020; 0x2000 is a one-frame bit, 0x1000 (bit 12)
persists through the arc and past landing, and 0x20 (PMF_TIME_LAND) is
cleared the frame the ground trace first hits (f38).  Landing f39:
oracle v=(128.75,236.00,9.75) where native has (127.5,232.5,9.75).

Solving the friction drop backwards (speed 222.1, frametime 0.05): the
oracle lost 41.0 on that frame, the native 44.5 = speed*pm_frict(4.0)*ft
=> effective oracle friction 3.72.  A `PM_SLIDE_FRICT` knob (slide
friction while bit 12 is set, set at jump like the oracle does) with
3.72 cuts ctf's diffs 4 -> 2 (vx and vy want 3.68..3.8 asymmetrically —
the residual is ordering of friction/slide/clip, not the constant).
A `PM_SLIDE_ACCEL` knob has zero effect (wishdir acceleration adds
nothing at speeds above wishspeed).

FRICTION WAS THE WRONG KNOB.  mandolin/move's oracle has the identical
flag timeline yet its landing frame matches plain pm_frict = 4.0, and
applying 3.72 there regresses move 0 -> 7.  The correct discriminator
turned out to be the wishdir ACCELERATION on the slide-flag frames:
`PM_SLIDE_ACCEL` >= 4.5 (tested through 10) reproduces the oracle's
landing vx,vy EXACTLY with standard friction — (128.75, 236.0) where
4.05 gives (127.5, 232.5).  Any value >= 4.5 saturates identically
(the wishdir deficit is fully consumed), which is consistent with a
trailing `PM_Accelerate(wishdir, wishspeed, pm_accelerate=10)` — the
ioq3 PM_StepSlideMove `both` tail the port does not replay.  mandolin/
move is unaffected (its landing frame is accel-insensitive).

Shipped with slide_accel = 10 (the q3 pm_accelerate constant, on the
plateau): mandolin/ctf value diffs 4 -> 2, zero regressions anywhere.

REMOVED AGAIN in 5482fbc — that fit does not survive the five-decimal metric.
Think 42 of ut4_mandolin ffa measures the oracle's added vector as 44.54, which
is the UNCLAMPED `4.05 * 0.05 * 220`, while accel = 10 clamps to
`wishspeed - dot(v, wishdir) = 44.70`.  Disabling the override took austria ffa
from 124 real value diffs to 2 and mandolin ffa's playerState error from 0.0088
to 0.00001; mandolin/ctf went the other way, 2 -> 4.  Note what the evidence
above actually established: because every value >= 4.5 saturates the same clamp,
that frame only ever proved "the add is at least 44.6", never "accel is 10" — a
plateau cannot identify a constant.  The open question on this frame is therefore
narrower than an acceleration value: our `wishspeed` or `dot(v, wishdir)` is a
little low there (or the friction feeding it is), not the multiplier.
See docs/free-for-all-spawn.md, “Residual 2 — CLOSED”.

WHAT REMAINS (2 diffs): landing-frame vz 10.0 vs oracle 9.75 and
origin z off by 0.012 — a settle/snap difference at the commit-slide
endpoint, not velocity magnitude.  A clip-before-accelerate reordering
(PM_SWAP_CLIP_ACCEL) was tried and is destructively wrong (14 diffs,
4 missing traces) — q3's friction->accelerate->clip order stands.
The residual needs the commit-slide endpoint handling in func54981
decoded op-by-op (trace endpos usage, step-up restore bias).

### f39 trace-sequence anatomy (what the residual is NOT)

Oracle f38/f39 around the landing, from the recorded stream:

- f38 commit slide: (-785.88,-284.05,-277.44)->(-779.75,-274.75,-285.61)
  f=1.0 — airborne frame, clean move.
- f38 post-move GND probe: 0.25-unit drop, f=0.6665, plane n=(-0.077,0,0.997)
  — ground first seen; player floats ~0.17 above the slope.
- f39 GND probe (same shape, f=0.6665) -> view-dir slide probe ->
  commit move (-779.75,-274.75,-285.61)->(-773.31,-262.94,-285.12)
  **f=1.0 — the landing frame commits as a CLEAN trace.** There is no
  impact event on f39 at all: the player lands by arriving exactly on
  the slope's float-offset, not by colliding.

Consequences:
- The 0.012 origin-z and 0.25 vz residuals are pure pre-move velocity
  arithmetic (friction -> accelerate -> plane-clip), NOT slide endpoint
  or step-up restore behaviour — nothing collision-shaped happens on
  that frame.
- (delta/0.05) of the oracle commit trace = (128.7, 236.2, 9.91): the
  velocity the oracle moves with equals the printed ps velocity, so no
  post-move settle is involved either.
- The native's step-slide adds (23.6, 43.1, 1.85) to the plane-clipped
  velocity — parallel to the clipped velocity itself (|v| scaled by
  ~1.118), not to wishdir or the slope.  The oracle's clip output plus
  a trailing wishdir-accelerate reaches the same place; the remaining
  0.25 in vz (and hence 0.012 in z) says the port's clip inputs or the
  trailing accelerate see a slightly different wishdir-z.  Next step is
  an op-level replay of the clip/accelerate chain in func161842 with
  QVMREC_ARGPC on each intermediate store — one focused sitting.

### VELOCITY IS QUARTER-QUANTIZED (found with ps watchpoints)

`QVMREC_WATCH=101556,24` (store4 + block-copy watchpoints on
ps.origin/ps.velocity, added to the interpreter) replayed every write
to client 0's ps during mandolin ctf.  Decisive finding: **the ps
velocity stored at the end of every frame is an exact multiple of 0.25**
— f39's chain ends with stores of 128.8840/236.1340/9.9144 to a
scratch copy, and the writeback into ps holds 128.75/236.0/9.75 (floor
to quarter).  The MOVE itself uses the unquantized value (the commit
trace endpoint = origin + v_unquantized*ft), so the port's order is:
slide/move, then `velocity[i] = floor(v[i]/0.25)*0.25` on the way into
ps.  The port previously matched only because flat-ground and air
arithmetic produced quarter values on its own; the slope slide's
128.884/236.134/9.9144 made the missing quantize visible.  With
`pmove.quantize_v` (default ON) mandolin f39/f40 origin x,y and ps.y
velocity match exactly; the ONLY remaining diff is z: the oracle runs a
"preserve momentum through the landing" block before moving —
clip-to-plane, then normalize, rescale to |v| = 269.2, a vz adjust
(10.1012 -> 9.9144), and a second normalize/rescale — inside
func118891's 0x200c2..0x2072c region, which also calls
trap_PointContents, the xorshift RNG (func36717) and several cvar
gates (0x2182b48, 0x2182c58).  That block is the next decode target;
it is URT's undocumented landing/slide subsystem.

## knockback scenario probe — blocked by an unported subsystem (by design)

Added a `rj` scenario to qvmrec (ctf boot, team red, settle, console
command via QVMREC_GIVE, pitch-down + jump + attack).  Findings:

- URT's `give` command is the BOMB-MODE give (its handler compares
  argv1 against "bomb"/"bombmode" strings) — there is no weapon give
  in URT 4.3's qagame.  Weapons are bought or picked up: no `weapon_*`
  strings, no points cvars, and map BSPs carry no item entities —
  items spawn from the game's internal per-map table.
- No existing scenario ever FIRED a weapon: firingrange/shot has zero
  point-size traces.  The far-away `mask=119/121` traces toward the
  player are some other subsystem, not bot gunfire (native matches
  them, and native certainly contains no bot AI).
- The native port contains pmove's KNOCKBACK gates (friction/air
  -accelerate honoring PMF_TIME_KNOCKBACK) but NO damage subsystem:
  no health decrement, armor/vest, kill, or knockback application.
  Knockback can only be introduced by G_Damage, so the honest next
  milestone for KB coverage is PORTING THE DAMAGE SUBSYSTEM, then a
  rocket-pickup/explosion scenario drives the pmove branches that are
  already modeled.

So `rj` currently serves as a reconnaissance scenario (it exercises
the spawn-settle + jump frames and confirmed all of the above); the
KB physics stays differential-tested only by unit tests until damage
lands.

## damage subsystem — recon notes (next milestone)

Knockback coverage needs G_Damage ported first.  Facts established:

- g_knockback default 800 (registered with the other gameplay cvars in
  the block at func117731; default strings sit adjacent in data:
  "g_knockback", "800").
- No existing oracle ever takes damage: no deaths/kills appear in any
  ctf/live stream through f40, no player weapon fires anywhere, and
  the map trigger_hurts (mandolin entity: dmg 50, spawnflags 4, brush
  submodel *83) carry no origin spawnarg — submodel bounds are not a
  plain BSP lump in v47, so map geometry positions cannot be read
  without full leaf/brush walking.
- Practical driving route for a damage scenario: locate live trigger
  entities by dumping the game's own gentity array at runtime (a
  QVMREC_ENTS-style scan, gentity base 34091368 stride 880 — field
  offsets for currentOrigin/mins/maxs still to pin down against the
  linked-entity traces that pass through them), then steer the player
  into the nearest hurt brush using yaw+forwardmove drives.
- Static route meanwhile: G_Damage can be pinned by following the
  g_knockback cvar handle from its registration into its use site;
  the damage math (armor/vest absorption, knockback velocity,
  PMF_TIME_KNOCKBACK + pm_time set) should then port against qvmrec
  watchpoint captures of ps once any damage source fires.

## damage recon round 2 — the death sequence fires (dmg scenario)

The `dmg` scenario (ctf boot, team red, `kill` console command at f35)
DOES execute the damage subsystem — confirmed facts:

- `kill` is a real dispatcher command (its string block also carries
  `noclip`, `notarget`, `god`, `give`, `setviewpos`, `follow*`…).
  Timing: effect lands ~2 frames after the command; earlier attempts
  (f10) hit while the client was still not fully spawned and were
  silently dropped.
- Inside the CLIENT_COMMAND frame itself the game:
  - spawns and links FOUR corpse entities (407…410) — URT death =
    body-part entities, each via G_LINKENTITY, plus G_LOCATE_GAME_DATA
    (34091368, numEnts=410→411, **stride 880**, ps=101536=0x18CA0,
    size 6336) — this re-proves the entityState-array base and stride
    our GEDUMP/scan tooling uses;
  - sends `scoress 0 0 0 0 1 1 0 0 0 0 0 0 ---` to the victim;
  - sets cs[1007]="5" (death/intermission related) and later relinks
    the corpse ents every frame (ragdoll steps);
  - afterwards the victim's ps slowly DRIFTS with quarter-quantized
    velocity (death-cam following the ragdoll) — no respawn within
    25 frames (wave respawn waits).
- ps during the fall keeps fl=0x0 with ground ent flipping 1022↔1023.

Native port scope now precisely scoped by this stream: G_Damage entry
(suicide variant first), corpse entity spawn+link ×4, scoress string
shape, cs[1007] write, ragdoll entity physics loop, and the later
respawn sequence.  The KB branch rides the same code path once a
weapon-explosion source is reachable (rocket pickup positions remain
the open item; runtime gentity-state scan is the chosen route).

## death port stage 1 results + URTMAP gotcha + what stage 2 needs

- Stage 1 (kill frame) landed; mandolin dmg 190 -> 125 missing traps,
  zero regressions on the 20 green scenarios.
- GOTCHA (burned an hour): running qvmdiff WITHOUT the URTMAP=maps/...
  env var produces a degenerate native (falling spawn, phantom
  divergences, phantom "idle slope probe" mismatch).  Sweep sets it;
  ALWAYS reproduce diffs with URTMAP=maps/ut4_<map>.bsp.
- With URTMAP set the native dmg idle profile matches the oracle
  exactly through the kill frame (static -311.459, pt=0 — the earlier
  "freeze/velocity -80.25" readings were the phantom build).
- Residual 125 traps decompose as: ragdoll per-frame probes
  (box±15 mask=1023 part traces with the death-ejection directions,
  box±5 mask=410 cast 60·forward(death yaw) + 30-down ground probes, box24
  mask=0 clip=100663297 upcast with start=1), conditional part relinks
  (the "diagonal 45°" this line used to state is ut4_mandolin's SPAWN yaw, not a
  constant: firingrange and abbey cast +x, austria casts −y — see 81745f9; the
  fitted value made three maps wrong and mandolin blind to the difference)
  (410 every death frame; 407-409 only when a part moves/collides),
  the death-cam quarter-quantized slope drift, and 1 value-diff.
  G_IN_PVS totals match exactly (2632 both sides) — only intra-frame
  probe ordering interleaves.
- Stage 2 = decode the ragdoll update loop (callees of func200270:
  func200716 among them; it consumes death state -> part velocities).
  Death-cam drift starts at (-10.75,-4.75,-2.75) — same magnitude
  class as the part ejection vectors, likely the same source.

## The frame today (post-slide_accel, five-decimal metric) — 4 value diffs, one cause

mandolin/ctf is 0 missing / 0 extra / 0 order / **4 value-diff**, and all four come
from ONE frame's velocity.  The other two pairs are downstream: the sentry LOS
casts (#16624/#16625) trace toward the player's origin truncated to integers, so a
0.18-unit position error moves the target from -262.944 to -263.124 and changes
their -262/-263 endpoints — an echo, not a separate bug.

Read off the move trace (f=1.0000, so end-start is v·dt):

```text
oracle v = (128.884, 236.134,  9.915)   |v| = 269.2
port   v = (127.501, 232.537,  9.997)   |v| = 265.4
our stages this think: friction -> (98.0, 148.6, -146.8), wishdir = (0.40, 0.92),
wishspeed = 220, accel = p.friction + 0.05 = 4.05, ground normal (-0.077, 0, 0.997)
```

Solving the accelerate step backwards from the oracle's velocity, the vector it
added measures **≈48.0**.  Ours was clamped: `accelspeed = min(4.05·0.05·220 = 44.55,
wishspeed - dot(v, wishdir) = 220 - 175.9 = 44.1) = 44.1`.  So the oracle's add
exceeds both the unclamped 4.05 value *and* our clamp — which means one of
`wishspeed` or `dot(v, wishdir)` is different on this frame, not the multiplier
(and note the multiplier cannot be read from this frame at all while the clamp
binds: any value ≥ 4.5 saturates identically).  With wishspeed = 220 held fixed,
`dot` would have to be ~172 instead of 175.9, i.e. a wishdir rotated ~6 deg.

Tested and rejected since:

- `PM_SWAP_CLIP_ACCEL` (clip before accelerate) — byte-identical, and destructive
  elsewhere (documented above).
- Building the wish vector from the flat forward/right, skipping the projection of
  both basis vectors into the ground plane: mandolin/ctf goes 4 -> 19 value diffs
  plus a missing trap and an ordering divergence, and *nothing else changes* — so
  the projection is real and needed here (the frame's ground normal is tilted
  (-0.077, 0, 0.997)), it just is not quite the oracle's.
- A different `accel` constant — see the plateau note above.

## Death camera: the velocity is smoothed toward a ~30 target, and we think too long

Attributing the oracle's camera traces (mandolin `dmg`, contents 65537, player hull
`-15,-15,-24 / 15,15,45`) and dividing each move delta by the 0.05 step gives the camera's
velocity per think directly:

```text
 think   |v|      increment   ratio
    0    12.000                    ← starts at exactly 12
    1    17.475      5.474
    2    21.255      3.780         0.69
    3    23.879      2.624         0.69
    4    26.025      2.146         0.82
    5    27.548      1.524         0.71
    6    28.804      1.255         0.82
    7    29.693      0.890         0.71
```

The increments shrink by ≈ 0.7 each think, i.e. **exponential smoothing toward a target of
about 30 units/s with a per-think factor ≈ 0.3** (`v += 0.3·(T − v)`), starting from exactly
**12**.  Solving for the implied target per step under that model gives |T| = 30.0–31.8 with a
direction that drifts slowly (T_x −26.9 → −28.2), which is also what the 55° direction swing
looks like: the target vector itself rotates, so a constant-target fit is close but not exact.
Either way the port's current law — extending a carried vector, i.e. linear growth — is the
wrong *form*, which is why it never saturated.

Two things to fix, and the second is not the velocity law at all:

* **Trace count.**  The oracle emits 74 `mask=0 clip=65537` camera traces plus one
  `mask=1022 clip=65537`; the port emits 90 of the former and none of the latter.  The
  per-think pattern is confirmed identical (down-probe 0.25, move, down-probe 0.25 at the
  new position).  An earlier reading here said the port therefore ran the camera phase five or
  six thinks too many; that is **wrong** — see the ledger correction further down: probes match
  at 48 each and the torso family matches at 24 thinks, so the excess move-shaped traces come
  from the dead client's pmove, which also traces with `hull 24 / clip=65537`.
* **The one `mask=1022` trace** — a camera-family hull-24/65537 trace that passes
  `ENTITYNUM_WORLD`, emitted exactly once.  The port never passes the world on a camera
  trace, and the wall-ride probe already shows the game using exactly this pair (probe
  against the entity, then against the world), so the camera very likely does the same on
  one specific frame.

### The ramp is not a smoothing law — the camera looks like it is *sliding*

The port already carries a watchpoint-derived law for this velocity (see `handleCommand`'s
kill branch, watchpoint on `0x18cc0`): every dead think the camera's velocity is **recomputed**
as the unit downslope direction of the current ground plane scaled to **exactly 12** —

```c
t = clip((0,0,-12), n);  v = t/|t| * 12;
```

That explains the measured start of exactly 12.000 immediately.  But it cannot explain the rest:
a law that renormalises to 12 every think cannot produce 17.5, 21.3, 23.9 … 29.7.  So between
"recompute to 12 from the plane" and "trace from the position" there is an **acceleration along
the surface**, and its signature is exactly what a slide does: a monotone ramp to a terminal
speed (here ≈29–30) with increments shrinking geometrically, and a direction that tracks the
ground normal as the slider crosses the surface — which is the 3.5°→1.9°/think rotation, and
why a fixed-target exponential fit only works on some windows.

In other words this is very likely the **same slide machinery** (`slideMove`, slide friction and
acceleration, the terminal-speed behaviour) that was ported for wall-riding this session, not a
camera-specific velocity model.  That is a much better lead than the fit: the constants are
already constrained by the wall-ride work — e.g. the ground accel measured there was
`friction + 0.05` and the terminal speed follows from friction, so the ≈30 saturation is a
prediction to check against those numbers rather than a free parameter.  Check whether the
camera's per-think speed obeys `v_next = v + dt·(accel − friction·v)` with the *slide*
parameters before inventing anything camera-local.

Ledger correction, too: the excess traces are **not** the camera phase running too many thinks.
The probe traces match exactly on both sides (48 each = 2/think), and the torso family matches
at 24, so the death phase is 24 thinks in both.  The mismatch is in *move*-shaped traces
(oracle 27, port 42) under `hull 24 / clip=65537`, a shape the dead client's **pmove** also
emits — `state.tracemask = 65537` is set for the dead client, so our extra move traces come
from pmove paths (slide/ground/wall-ride probes) that the oracle's dead-client pmove does not
run.  Counting by shape family rather than by name is what separated these: the earlier
"five to six thinks too many" reading in this document was wrong.

Also still open on the shape ledger: `-15,-15,-24 / 15,15,45 / mask=0 clip=33619969` is
oracle 39, port 38 — one missing, unrelated to the camera (that family is the torso checks).

### What the measurement does and does not pin

The camera's **move** trace is issued from exactly one place: `pc 0x29916`, in **func57714**,
which issues 27 traces in the mandolin `dmg` run — the same count as the camera's 27 move
traces, one per think.  func57714 is 498 instructions and **calls nothing**, so the whole
velocity update is self-contained arithmetic plus the trace: it is liftable op by op
without following a call graph, which was the blocker named in the summary.

Fitting the exponential model `v += k·(T − v)` is **window sensitive**, and that is the
honest status:

| window | k | implied T | max per-think error |
|---|---|---|---|
| initial ramp (thinks 0–7) | ≈0.30 | \|T\| ≈ 30.0–31.8, direction drifting | magnitude matches within ~0.4 |
| steady stretch (thinks 16–26, all f=1.0) | ≈0.08 | (-10.14, -30.95, -5.31), \|T\| = 32.9 | **0.154 units/s** over 10 thinks |
| a different window on the same data | 0.595 | \|T\| = 28.9 | residual spread 21.8 — a bad fit |

So the *form* is right in the sense that the velocity relaxes toward a fixed target vector of
magnitude ≈ 33 from a start of exactly 12 — but **k is not one constant across the run**, which
means something in the real update is piecewise (collision response, a phase change after the
`f=0.2509` block at think 12, or a target that is itself recomputed).  Cross-map confirmation
is not available: firingrange, abbey and austria `dmg` produce only 3–4 camera move traces each,
far too few to fit.  Nothing was implemented from this, deliberately: fitting k per window and
calling it a law is exactly the plateau mistake recorded in `free-for-all-spawn.md`.

Solid, non-fit facts to build on: the camera starts at speed exactly **12**; it saturates near
**28–29** with an almost constant step magnitude (\|d\| ≈ 1.41–1.44 per think, i.e. 28–29 units/s)
while its **direction rotates** about 3.5°/think decaying to ~1.9°/think; the port instead
extends a carried vector, grows linearly, drives start-solid and then repeats the identical
blocked trace (four consecutive `f=0.0000` at the tail of its run), and emits 42 move traces
where the oracle emits 27.

### The camera drive, in Q3's accelerate form

Fitting the increments of the measured speed against the speed itself gives a straight line,
`inc = A − F·v`, which is exactly Q3's accelerate: `v += (wishdir·W − v)·(accel·dt)` with
`A = accel·W·dt` and `F = accel·dt`, terminal speed `W`.

```text
all 7 ramp points   A = 8.552  F = 0.2686  terminal = 31.84   max residual 0.218
first 3 ramp points A = 9.171  F = 0.3082  terminal = 29.76   residuals 0.002, 0.006, 0.003
```

Taking `accel = 6.0` (Q3's default friction) and `dt = 0.05`: `F = accel·dt = 0.30` ✓ and
`A = 6·30·0.05 = 9.0` ✓ and `W = A/F = 30` ✓.  **Three independently fitted numbers land on one
parameter set** — wishspeed 30, accel 6, dt 0.05 — which is not the plateau situation the
`slide_accel` note in `free-for-all-spawn.md` warns about: here the ratios, not just the bound,
agree.  Recomputing the implied drive vector per think, `T = v + Δv/0.3`, gives |T| = 30.00,
30.07, 30.00, 31.03, 31.10 during the ramp and 28.4–29.4 in the rotating stretch — a drive of
magnitude ≈ 30 whose *direction* turns think to think, which is the downslope direction of the
current ground plane.

So the law to implement is the ordinary accelerate toward `downslope(ground_normal) · 30` with
accel 6, and the two behaviours that looked like separate mysteries both follow from it: the
speed saturates because accelerate is self-limiting, and the direction swings because the
downslope vector is re-derived from a plane that changes as the camera moves over it.

Two cautions for whoever writes it.  First, **it is not unconditional**: on thinks 1–4 the drive
equals the velocity exactly (no change at all, |v| pinned at 12.000), which is what a frame with
the slide path *not* taken looks like — so the accelerate must sit where the oracle's slide flag
gates it, not on every dead think.  Second, the port currently produces this velocity through
the dead client's ordinary pmove (`dead_gravity_slide` in pmove.zig, `pm_type == .dead`), so the
change belongs in that path; bolting a formula onto `deathCameraPhase` would double-count the
update pmove already performs.  Not implemented here for that reason.

Finally, a flag on the existing note in `handleCommand`'s kill branch: it attributes a
watchpoint hit at **`0x18cc0`** to "the dead camera's velocity recomputed every dead think,
scaled to exactly 12".  The struct at `0x18ca0` is now known to be the **pending-effect queue**
(capacity 40 at +104, produced at +108, consumed at +464, entries at +112), and `0x18cc0` is
`+32` inside it, one of its hottest fields (425 writes in the run).  That does not prove the note
wrong — but it was written before the struct's identity was known, and "the camera's velocity"
is now an assumption rather than a measurement, so re-verify it before treating 12 as the
camera's per-think target rather than its initial speed.

### Tried it: the drive is a *relaxation*, not q3's clamped accelerate — and my "over-determined
### fit" argument from the previous section was wrong

Implementing what the section above concluded falsified it.  In `pmoveSingle`'s
`pm_type == .dead` branch (not `airMove`, and **not** `deathCameraPhase`, which is unreferenced
dead code — see the annotation there), the old law is an unbounded accumulation:

```c
v += 2·t;          // t = clip((0,0,−12), n)  →  |v| grows by |2t| ≈ 5.6 every think, to 83 by think 59
```

Substituting **q3's `AccelerateMovement`** with accel 6, wishspeed 30 — the parameter set the
previous section derived — did fire and *did* saturate, but in **two thinks**: 12 → 21 → 30.
That is what its form dictates: `accelspeed = min(accel·dt·W, W − dot(v,ŵ))` is a **constant**
9.0 per think until the clamp bites, whereas the oracle's increments shrink *proportionally*
(5.47, 3.78, 2.62, 2.15, 1.52, 1.26, 0.89).  The correct form is the relaxation

```c
v += k·(W·ŵ − v);          // ŵ = unit downslope of this think's ground plane
```

which with k = 0.308 tracks the oracle almost think for think:

```text
think     1     2     3     4     5     6     7     8
port    12.07 12.07 12.07 12.07 17.69 21.63 24.36 26.33
oracle  12.00 12.00 12.00 12.00 17.48 21.26 23.88 26.03
port    27.70 28.62 28.99 …saturating ≈29–30
oracle  27.55 28.80 29.69
```

and it collapses the trace-shape deltas from **18 to 3**, because the camera no longer runs
into geometry it used to overshoot into.

What it does **not** do is improve the primary metric.  Scanning the two constants on mandolin
`dmg` (score = missing·10 + order + value + shape):

| law | missing | order | value | shape | score |
|---|---|---|---|---|---|
| baseline `v += 2·t` (linear) | 0 | 1 | **16** | 18 | 35 |
| q3 accelerate, accel 6, W 30 | 3 | 1 | 25 | 3 | 59 |
| relaxation k 0.308, W 30 | 3 | 1 | 25 | 3 | 59 |
| relaxation k 0.308, W 32 | 0 | 1 | 21 | 9 | 31 |
| relaxation k 0.308, W 36 | 3 | 1 | 25 | 3 | 59 |
| relaxation k 0.42, W 30 | 0 | 1 | 35 | 6 | 42 |

Best variant beats baseline on the *composite* (31 vs 35) but loses on value diffs (21 vs 16),
so it was reverted rather than kept: picking W = 32 because it scores best on one map is exactly
the constant-scanning this repository already warns about, and the three maps other than
mandolin were untouched by every variant — no evidence the constants generalise.  Also note the
`missing 3` rows: the camera's speed conditions some later trap emission, so a wrong constant
costs actual calls, not just numbers.

**The lesson about the fit itself.**  `A = accel·W·dt`, `F = accel·dt` and `terminal = A/F = W`
are *algebraically dependent*, so "three independent quantities landing on one parameter set"
proved nothing — and on the first three ramp points the clamp form and the relaxation form are
both linear and agree to 0.01, which is why the fit could not tell them apart.  Distinguishing
them requires the later points, where they diverge (constant add vs proportional decay).  The
form was settled by **running it**, in one build, after a whole turn of arithmetic could not.

Next step is still the op-by-op lift of **func57714**, which owns this velocity: it will give the
relaxation factor and the drive magnitude as *facts*, and the shape-delta collapse above says
that once those are exact, the value diffs and the three missing traps should follow.

### func57714 is not a camera routine — it is pmove

Reading its 24 distinct constants and the globals it touches corrects the framing of the last
two sections.  Its literal constants are only **0.5, 1.0, 1.001 and 0.999** — no 12, no 30, no
0.3, no 6 — and the 1.001/0.999 pair is an asymmetric plane-normal scaling:

```c
if (nz >= 0.0) nz *= 1.001;      // 0x29517..0x29538
else           nz *= 0.999;      // 0x2953f..0x29550
```

which is where the port's own `n[2] * 1.001` came from.  Everything else it uses arrives through
**globals in bg_pmove's own state block** (0x2166c30…0x2166cb0), whose values, read by
watchpoint, identify the block outright:

| global | written by | value seen | meaning |
|---|---|---|---|
| `0x2166ca0` | pc 0x26448 (func46773 = pmove) | 0x3ff… stack addresses | pointer to the live pmove state |
| `0x2166c38` | pc 0x26865 | 0.0500 (and 0.0660, 0.0340) | **frametime** |
| `0x2166c34` | pc 0x26acf | 1.0000, 0.9817, 0.9528 | a per-think scale |
| `0x2166c9c` | pc 0x26d7a | 1, 2, 3 | iteration counter |
| `0x2166c80` | **pc 0x29d0e, inside func57714, once** | 25.7302 | a computed speed |

Combined with a 344-byte frame (pml_t plus locals), the ground trace, the 0.25 probes and the
four-plane slide loop with `+184/+196/+224` trace arguments, func57714 is **the URT pmove routine
itself** — the same function our port models as `pmoveSingle`.  So:

* the "27 traces = 27 camera thinks" count match was right about *which* function issues them,
  but wrong to imply a camera-specific routine: the camera's glide is ordinary pmove with
  `pm_type == PM_DEAD`, exactly as the port implements it;
* the relaxation factor and drive magnitude are therefore **not literals in this function** —
  they are computed from pml state (frametime 0.05 is confirmed a global), so finding them means
  lifting the slide path inside it, not scanning for a constant;
* and the earlier `(accel, wishspeed)` pairs I fitted are properties of that slide code, which is
  why no single pair survived a change of window.

~~`0x2166c80` is the one promising lead~~ — **withdrawn after reading it**.  Lifting the code
around the write (the watchpoint prints pc+1, so the store is at `0x29d0d`, not `0x29d0e`) shows a
running maximum, not a velocity:

```c
if (local220 < 0.1)  goto skip;                   // CONST 1036831949 = 0.1 at 0x171231
if (-local220 <= *(float *)0x2166c80) goto skip;  // monotone max
*(float *)0x2166c80 = -local220;                  // the single 25.73 write
```

So the value is `max(−local220)` over the run, and its resemblance to the camera's 28.8-30
saturation was coincidence — a single extreme of an unrelated tracked quantity.  The lesson is
the same one repeated all session: a number in the right *range* is not evidence, and reading
what writes the variable is cheap enough that it should always precede reasoning from its value.

func57714 (pmove) therefore offers **no literal constant** for the camera drive at all: the
quantity is computed from pml state, and finding its law means lifting the slide path inside
pmove proper — the four-plane loop at `0x298b9..0x29916` and the code feeding `local220` — rather
than any further watching of scalars.

### Tooling: `QVMREC_CVARGLOB=*`

The cvar→global-address dump used to require knowing the cvar name.  It now accepts `*` to map
all 131 registered cvars at once, which is how the globals above were excluded as cvar caches
(no cvar handle lies within 512 bytes of any of them) rather than assumed.

## The camera's real defect: it gets embedded after a hit and never recovers

Putting the oracle's and the port's camera move traces side by side, per think, with the velocity
that produced each (the relaxation variant k=0.22, W=30 — chosen because it lost the 3 missing
traps, so the sequences align without gaps):

```text
 think  oracle |v|   f        oracle v(x,y)     |  port |v|   f        port v(x,y)
    1     12.00  1.0000      -10.70  -4.70      |   12.00  1.0000      -10.70  -4.70
    5     12.00  1.0000      -10.70  -4.70      |   12.00  1.0000      -10.70  -4.70
    6     17.48  1.0000      -15.60  -6.90      |   16.01  1.0000      -14.30  -6.30
    9     26.02  1.0000      -23.20 -10.20      |   23.72  1.0000      -21.10  -9.40
   10     27.55  1.0000      -24.60 -10.80      |   25.26  0.7979      -22.50 -10.00   ← port hits here
   11     28.80  1.0000      -25.70 -11.40      |    5.10  1.0000       -4.50  -2.00   ← port velocity collapses
   12     29.69  0.2509      -26.40 -11.80      |   26.32  0.0000      -23.50 -10.40   ← oracle hits here
   13     22.05  1.0000      -19.90  -9.30      |   26.32  1.0000      -23.50 -10.40
   16     29.01  1.0000      -25.40 -13.80      |    9.60  1.0000       -8.70  -4.00
   19     28.49  1.0000      -22.20 -17.60      |   25.49  0.0000      -17.20 -18.50
   22     28.68  1.0000      -19.60 -20.60      |   25.49  0.0000      -17.20 -18.50
```

Two distinct things are wrong, and only one of them is the velocity law:

1. **The drive is a bit too weak/strong depending on the constant** (17.48 vs 16.01 at think 6 for
   k=0.22; k=0.308 overshot the other way) — a constants problem, still needing func57714's slide
   path to resolve exactly.
2. **After a blocked move the port loses its velocity and then sits start-solid**, repeating
   identical `f=0.0000` traces (thinks 19-22), while the oracle clips into the plane, drops from
   29.69 to 22.05 for one think, and is back at ~29 by the next.  This is a *structural* bug in
   the hit handling, and it is what produces the extra move traces (37 vs 27), the 13 shape
   deltas, and the divergence in value diffs — not the velocity constant.

Note the shape of the port's failure: `f=0.0000` means the trace reported all-solid/start-solid at
the camera's own position, i.e. the hull is *inside* geometry, and the code responds by re-tracing
from the same spot with the same velocity.  The oracle's camera never reports start-solid: after
the same kind of contact it reports a real plane (`norm=(-0.205,-0.089,0.975)`, `ent=1022`) at a
fraction between 0 and 1, advances, and continues.  So the port advances *into* the surface rather
than stopping at the impact point, or fails to back off after clipping — the slide loop's
"advance to impact, clip, re-trace the remainder" step is the suspect (it is the loop that emits
the re-traces).

That is where the next attempt should go, and it is checkable without any new constants: after a
hit, does the port's position equal the trace's `endpos` at the impact, and does the next think
start from there or from a point further along?  The oracle's `f=0.056989` / `0.059807` probes on
the same plane right after its hit are the reference.

## Fixed: the camera no longer re-traces a zero-fraction hit (mandolin/dmg shape deltas 18 → 4)

The dead-think slide loop treated every sub-1.0 fraction alike: `o = mv.endpos`, clip the
velocity, `ft -= ft * fraction`.  At `fraction == 0` the hull is already touching, so `endpos`
equals the start and the remaining time does not shrink — the next iteration traces the identical
move from the identical spot, and q3's four-iteration guard just emits four copies, next think
again.  That was the `f=0.0000` tail the oracle never shows.  Breaking on `fraction <= 0` after
the clip — q3's own behaviour — gives:

| scenario | before | after |
|---|---|---|
| mandolin/dmg | 0 missing, 1 order, 16 value, **18 shape** | 0 missing, 1 order, 16 value, **4 shape** |
| firingrange, abbey, austria dmg | unchanged | unchanged |
| other 24 scenarios | unchanged | unchanged |

No constant was introduced or tuned: it removes traces that were *literally duplicates* of the
one before them, which is why every other map is bit-identical afterwards.

## The last camera shape delta, identified: a passentity disambiguation

Remaining on mandolin/dmg: oracle `mask=0 clip=65537` 74 vs port 76, and oracle
`mask=1022 clip=65537` 1 vs port 0.  Splitting by trace role rather than by shape:

```text
oracle:  26 moves passing self + 1 move passing ENTITYNUM_WORLD + 48 down-probes
port:    28 moves passing self                                + 48 down-probes
```

The oracle's odd one is at oracle line 43485-43489, one think where the camera sits at
`z = -329.924` and the move reports `f=0.000000`:

```text
  trace (-866.473,-388.636,-329.924)->(-865.486,-388.793,-329.924)  mask=0    clip=65537
  trace (-866.473,-388.636,-329.924)->(-865.486,-388.793,-329.924)  mask=1022 clip=65537   ← same move, world excluded instead of self
  trace (-866.473,-388.636,-313.924)->(-865.486,-388.793,-313.924)  mask=0    clip=65537
```

Two byte-identical traces differing **only** in the passentity: first excluding the player
entity, then excluding `ENTITYNUM_WORLD` — the usual way to tell "the world brush stopped me"
apart from "a brush model stopped me".  It happens exactly once in the run, on the blocked think.
So the port needs, on a zero-fraction camera hit, a second probe of the same move passing the
world instead of self — and one of our 28 self-passing moves is spurious in its place.  This is
the same entity/world pair the wall-ride probe already uses, which is a hint the two paths share
the QVM routine.  (The other outstanding shape delta, `clip=33619969` at 39 vs 38, is the torso
family, unrelated to the camera.)

## firingrange/dmg's "21 value diffs" are one limb's initial vz, off by 0.00140

The diffs are not the camera and not scattered: they are a single limb's `±15 / mask=1023 /
clip=65537` sweeps, and only the **z** of start and end differs (x and y match to the printed
digit).  Dividing the position deltas by the 0.05 step recovers the flight velocity exactly:

```text
think    oracle vz    native vz    delta
   1      166.2668     166.2654    +0.00140
   2      126.2670     126.2656    +0.00140
   3       86.2668      86.2654    +0.00140
   4       46.2668      46.2656    +0.00120
```

Constant −40 per think in both (gravity `800·dt` ✓), identical in both series, so the **only**
real difference is the initial vz: 166.2668 vs 166.2654.  Everything downstream — 21 counted
value diffs, growing position drift — is that one number propagated.

Two things the arithmetic rules out, which is the useful part:

* **It is not the RNG.** The port's law is
  `v = forward·150` with `v[2] += (r2/32768 − 0.5)·100 + 220`, whose z-quantum is
  `100/32768 = 0.00305`.  The discrepancy is 0.00140 — less than half a quantum — and x,y match,
  which means the yaw draw (an earlier draw from the same stream) is identical, so the stream
  position matches.  No draw could produce this.
* **It is not angle quantization.** The equivalent pitch error is 5.45e-4 deg (9.5e-6 rad),
  ten times finer than the `ANGLE2SHORT` quantum of 0.00549 deg.

But note the sharper conclusion: solving for the RNG integer gives **14697.44 for the oracle and
14696.98 for the port — neither is an integer**, so the port's expression for the z term does not
describe the QVM's at all, rather than being one term off.  The `+220`, the `·100`, the `−0.5`, or
an extra term is wrong in shape, and the 0.0014 is a residue of that rather than an isolated
rounding.  Worth remembering that this law was one of the "matched exactly" ones — it reproduces
the *first* limb trace well enough to have been accepted, and the mismatch only shows at the 4th
decimal, accumulated.

And one map-specific suspicion worth recording, because it is the kind of thing that passes on
one map and fails on another: `qagame_native.zig:2675` builds the gib's view input as
`{ 10.986328125, viewangles[1], viewangles[2] }` — the **pitch is hardcoded**, with a comment
saying native computes the spawn view as 0 so the true value is supplied by hand.  If the death
pitch is not exactly short-2000 on every map, mandolin matching while firingrange is off by
0.00140 is precisely the signature.  Checked and *not* confirmed, though: the pitch that would
close the gap is 10.986873 deg = short 2000.099, not an integer short, so the discrepancy is not
simply a wrong short angle — either the pitch source is a float that varies (view height, bob, or
the delta-angle sum) or the z expression is wrong as above.  Resolving it needs the QVM's own
value, not another fit.

Next probe, concrete: the limb velocity is written by func205330 → func217992, so a watchpoint on
that store (or `QVMREC_WPC` on a store inside func217992, at offset+1) gives the QVM's exact vz
and the operands that built it — which settles the term's shape in one run.  Not attempted here
because it needs the gentity offset the vector is written to, and `g_local.h` is not in this tree.
