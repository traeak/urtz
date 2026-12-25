# free for all — how the game spawns a player that never joined a team

Status: PORTED.  mandolin, abbey and austria `ffa` are 0 missing / 0 extra /
0 order — trap-for-trap agreement with the oracle across all sixty frames, and
after `5482fbc` their remaining value diffs are at float32 ulp size (austria 2,
mandolin 108 at ~1e-5, abbey 96 at ~1 ulp) rather than trajectory differences.
firingrange is 2 missing / 0 extra / 1 order, down from 11 / 0 / 1 once bit 11
got its writer and the grounded wall sweep was ported; what is left there is a temp entity the game spawns on the two wall-jump thinks
(44 and 52), which the port never spawns.  The sub-centimetre origin step
that dominated the other three maps is closed (`5482fbc`).  Written up at the
end of this file.  Value-diff counts below
are at the FIVE-decimal metric described in “The metric” — the last section —
not the two-decimal one the earlier drafts of this file used.  Everything below was read
off the recorded QVM, not guessed; each rule names the trap sequence that proves
it — except where that section says so, where the reading was later retracted.

## Why nothing showed this before

`boot` is init + connect + begin + **ten** frames.  A live player's first
think is 1100 ms of `PM_FREEZE` after the spawn, and a frozen think emits one
trap: `G_GET_USERCMD`.  Ten frames is inside the freeze (it covers thinks
0..21), so the `boot` oracle emits no collision traps either.  The native
module could therefore be a permanent spectator and still diff green.

The tell, once `ffa` existed — a live free-for-all player in the real engine,
`vm_game 2`, `g_gametype 0`, nobody typing `team`:

```text
0:00 ClientConnect: 0
0:00 ClientUserinfoChanged: 0 n\Toonces\t\0\r\2...      <- team 0 = free
0:01 ClientSpawn: 0                                     <- spawned anyway
0:01 ClientBegin: 0
```

`live` and `move` do exercise a live player, but they join red with a client
command, which is a different code path.  Recorded in `tools/qvmrec` and
`tools/qvmdiff` as scenario `ffa`: gametype 0, no `team` command,
`GAME_CLIENT_USERINFO_CHANGED` between connect and begin (as `SV_DirectConnect`
does), 60 frames, and `pinSpawn` **before** `CLIENT_BEGIN` because free for all
spawns inside that call.

```sh
./zig-out/bin/qvmrec extracted/pk3/vm/qagame.qvm /tmp/oracles/abbey_ffa.jsonl ffa ut4_abbey
URTMAP=maps/ut4_abbey.bsp ./zig-out/bin/qvmdiff /tmp/oracles/abbey_ffa.jsonl /tmp/native.jsonl ut4_abbey ffa
```

Always set `URTMAP` (see the gotcha in `docs/mandolin-ctf-step-body.md`), and
run from the repo root: without the map the native parses no entities at all
and every trap after init shows up as missing.

## Team numbering

The `t` field of `cs[CS_PLAYERS + cn]`, and field 0 of the `session0` cvar,
carry the team as a single digit:

| digit | team | evidence |
|---|---|---|
| `0` | free | `ffa` connect and userinfo change, all four maps |
| `1` | red | `move`, after `team red` (CLIENT_BEGIN writes `t\1`) |
| `2` | blue | `move`, by symmetry with the join path |
| `3` | spectator | `boot` connect; `move` connect too |

`move` is the interesting one: its userinfo already says `\team\red` and the
oracle still writes `\t\3` at connect.  The team is *not* taken from the
userinfo; it is assigned by the mode, then by the join command.  In code:
`Client.team_cs`, `teamCode()`, assigned in `GAME_CLIENT_CONNECT`.

## Mode-conditional writes found in GAME_INIT / G_ClientConnect

| write | gt 8 bomb | gt 7 CTF | gt 0 free for all |
|---|---|---|---|
| `cs[5] = "-1"` (per-round bomb timer) | yes | yes | **no** |
| `cs[1001] = ""` | yes | no | no |
| `g_redTeamList` / `g_blueTeamList` at connect | yes | yes | **neither** |
| `session0 = "<t>,0,0,60000,..."` | `3` | `3` | `0` |

`cs[5] = "0"` is written by every mode; only the `-1` rewrite is conditional.
Gating `cs[5]` on `gametype_num == 8` was tried first and broke `ctf` (one
missing + one order + one value on all four maps) — the rule is `!= 0`.

## Spawn candidates

Per-mode, read off the `G_ENTITIES_IN_BOX` count in `GAME_CLIENT_BEGIN`
(the sweep, plus one clearance query and two trailing clear-checks):

| map | oracle sweep | dm | start | ut_spawn | what free for all uses |
|---|---|---|---|---|---|
| firingrange | 16 | 16 | 0 | 0 | deathmatch |
| abbey | 17 | 17 | 0 | 31, all unmasked | deathmatch |
| austria | 13 | 13 | 0 | 96, masked | deathmatch |
| mandolin | 13 | 0 | 13 | 160, masked | **info_player_start** |

So: free for all sweeps `info_player_deathmatch`, falls back to
`info_player_start`, and **never consults `info_ut_spawn`** — not even abbey's
31 points that carry no `g_gametype` spawnarg at all.  Before this the unmasked
ut_spawns were admitted for every gametype and abbey's sweep came out 34 wide
instead of 20.

Body allocation is free-list-first: `info_ut_bombsite` is freed (`unlink`) in
any mode that cannot plant a bomb, its slot goes back to the pool, and the
round-start body reuses it — which is why the abbey oracle links a body with no
`G_LOCATE_GAME_DATA` before it.  See `allocBody()`; `addTempBody()` goes through
it.

## Spawn orientation

`info_player_deathmatch` and `info_player_start` carry an `angle` spawnarg that
aims the player, exactly like `info_ut_spawn`.  Dropping it puts the wishdir
that many degrees off, and it looks like a physics bug rather than a data bug
because only `sin(yaw)` moves:

```text
map          angle    oracle heading - native heading
mandolin      270            -90.00
austria       180           -180.00
abbey         315            -44.76
firingrange     0              0.00     <- the only map that hid this
```

The body sits 9 units above the spawn origin (firingrange 376,696,24 → 33;
austria 770,1536,-304 → -295), and the URT player hull is `-15,-15,-24` /
`15,15,45`, not QUAKE 3's 32×32×56.

## Two rules that look like timing but are not

**A land delay is not a freeze.** The frozen-think shortcut tested
`pm_time > 0`.  `pm_time` is also parked on landing (`PMF_TIME_LAND`, 250 ms)
and on a waterjump, with `pm_type` left `PM_NORMAL` — so each landing silenced
four thinks instead of running them: 1-trap thinks at 42..45 on firingrange,
mandolin and abbey, where the oracle ran the full movement cycle.  Gate on
`pm_type == PM_FREEZE`.

**The cmd-view lag belongs to the settle, not the gametype.** `ps.viewangles`
either tracks the cmd of the current think or of the previous one:

```text
two pmove passes in the spawn settle  -> view = current cmd   (no lag)
one pmove pass                        -> view = previous cmd   (1 frame late)
```

It was written as `if (isCtf())`, which is a proxy that happens to hold for the
team modes.  Free for all settles on two passes, so it inherited the lag and
moved exactly one cmd step (1° on the test sweep) behind — small, lateral only
(`x` matches to the printed precision), and it compounds: 0.01 at think 23,
2.3 units by think 42, which then changes how many step/slide probes the frame
needs and looks like a probe-count bug.  Now `Client.view_tracks_cmd`, set by
`spawnCompletionFrom` on the branch that actually runs.  `isCtf()` remains the
gate for the *round-start block*, which really is mode-specific.

The round-start `ccprint "4" "<n>" "<name>"` carries the same team digit as the
player configstring, so free for all says `0`, not the red/blue default `1`.

## Scoreboard

| ffa | before | after |
|---|---|---|
| mandolin | 32 missing, 1 order, 103 val | 0 / 0 / 0 order, 128 val |
| abbey | 35 missing, 1 order, 109 val | 0 / 0 / 0 order, 5 val |
| austria | 7 missing, 1 order, 54 val | 0 / 0 / 0 order, 20 val |
| firingrange | 87 missing, 1 order, 152 val | 11 missing, 1 order, 8 val |

The twenty pre-existing scenarios are unchanged (boot/live/move green on all
four maps; ctf/dmg at their known 1-order / 2–3-value residuals).  `ffa` is in
`tools/sweep.sh`'s scenario list, so all of the above is now guarded.

## Open — the ground frame after a wall slide skips the stuck sweep

First divergence on firingrange is think 42.  Think 41 — the frame that hits
the wall — is **byte-identical on all fifteen traces**, and the bodies are at
the same point at the start of 42:

```text
oracle  (505.87,721.95,23.13) -> (506.62,722.62,61.13)  clip=65537   x2  raised hull
oracle  (505.87,721.95,23.13) -> (506.62,722.62,23.13)  clip=33619969
oracle  (505.87,721.95,23.13) -> (507.89,724.29,23.13)              the frame's move
native  (505.87,721.95,23.13) -> (510.87,725.64,23.13)              no raised-hull probes
```

Per-frame playerState (`QVMREC_PROBE=1` on qvmrec, `NATIVE_PROBE=1` on
qvmdiff, scenario `ffa`) shows what goes with those three probes.  Aligned by
frame, `O` = oracle, `N` = native:

```text
 f   origin                velocity              flags          pm_time
 40  O (505.87,719.53,29.63)  (-0.25, 44.00,-250.0)  0x1820   0     <- hits wall
     N (505.87,719.53,29.63)  (-0.25, 44.00,-250.0)  0x1022   0
 41  O (505.87,721.95,23.13)  (-0.25, 48.25,   0.25)  0x1820   250   <- lands
     N (505.87,721.95,23.13)  (-0.25, 48.25,   0.25)  0x1020   200
 42  O (505.87,724.29,23.13)  ( 40.25, 46.50,   0.00)  0x1020   200   groundent 1022
     N (505.87,725.64,23.13)  ( 99.75, 73.75,   0.00)  0x1020   150   groundent 1022
```

Three facts, in order of usefulness:

1. **Bit 11 (0x800).** The oracle sets it on the frame whose slide clips a
   horizontal wall and clears it two frames later.  We never set it at all —
   `pmove.zig:867` records `last_wall_normal` and *documents* bit 11
   (`func57714` at `0x29a19`) but has no writer, and nothing reads it as a
   flag.  We also keep `PMF_JUMP_HELD` (0x2) on that frame where the oracle has
   already dropped it.
2. **The stuck sweep runs on the ground.** At think 42 `groundentity = 1022`:
   the oracle is walking, and it still sweeps the raised hull into the wall it
   clipped last frame.  Our `probes`/`can_wall_jump` arguments are passed only
   from the **air** branch (`src/game/pmove.zig:2078`); a walking frame goes to
   `walkMove` and probes nothing.  That is the missing three traces.
3. **The velocity gap is downstream of 2, not a friction constant.** The oracle
   goes (-0.25,48.25) → (40.25,46.50): `y` barely moves, i.e. friction roughly
   cancels the wishdir push.  We go → (99.75,73.75): `y` gains 25, i.e. we
   accelerate along the wishdir with no opposing term at all.

So the item is: set bit 11 when a slide clips a horizontal wall, let the
*ground* move run the raised-hull sweep while it is set, and clear it on the
oracle's schedule.

Which bytecode site the sweep belongs to **is** pinned, but only after the pc
convention was settled: the interpreter's pc is a **byte offset** into the code
segment, not an instruction index.  Read as an index, `pc=27a1c` lands in
botlib's `Ai_SetupClient` (its `OP_CONST` operands resolve to `'characterfile'`,
`'skill'`, `'aifile'`, `'sex'`, `'gear'`, `'%1.2f'`) — a dead end that looks
plausible.  Read as an offset, and cross-checked against the two sites the port
already cites, it is consistent:

```text
$ python3 tools/qvm_pc.py 27a1c 219e4 1f04d 29a19
pc 0x27a1c  as-offset -> func54981   as-index -> func161842   <- botlib, wrong
pc 0x219e4  as-offset -> func46773   as-index -> func137586
pc 0x1f04d  as-offset -> func42838   as-index -> func127018   <- the stuck check
pc 0x29a19  as-offset -> func57714   as-index -> func169705   <- bit-11 store
```

`func42838` and the `0x29a19` bit-11 store inside `func57714` are exactly the
names `src/game/pmove.zig` already documents, so the offset reading is the right
one and `tools/qvm_pc.py` now carries it (`--tally` sorts a whole `QVMREC_PC`
log by site).

The ground-frame probes at think 42 come from **func54981**, which also issues
that frame's move trace — i.e. the raised-hull sweep and the move are the same
routine (its trace args are `ps+20` origin, `ps+184`/`ps+196` mins/maxs — the
URT variable hull — and `ps+140` content mask).  Its gate is visible at the head
of the function and is a set of `ps->pm_flags` bit tests plus
`trace.fraction >= 1.0f` comparisons:

```text
+0x275a5  if (pm_flags & 0xC)  return            # JUMP_HELD | TIME_WATERJUMP
+0x275c3  if (pm_flags & 0x20) return            # TIME_LAND
+0x2760e  if (!(pm_flags & 0x10)) ...            # TIME_?
+0x27928  if (fraction >= 1.0f) goto skip        # nothing was blocked
+0x2793e  if (!(local & 8)) goto skip
+0x27a1b  CALL   <- the probe seen in the oracle trace
```

## Closed since, and what is actually left

The ground-frame sweep is ported and firingrange's structural residue is down to
two traps.  Three things did it, all measured (see `git log` for `afc6c1e`,
`f91b5ad`, `1d7d7d1`, `5a23235`, `27fd02a`):

* pm_flags bit 11 finally has a writer (`PMF_URT_WALL`, set when the slide clips
  a horizontal plane) and the frame that carries it accelerates with the ordinary
  ground expression `p.friction + 0.05` — not `slide_accel` (10, which the
  never-cleared `PMF_URT_SLIDE` would otherwise pick) and not `Params.accelerate`
  (5.0).  With that, every frame of firingrange/ffa matches the oracle's velocity
  exactly: sum of |Δv| over the run 0.0.
* The sweep is `wallRideProbeURT`: two head-height traces (`origin[2] +
  URT_HEAD_OFFSET`, full player hull, `clip=65537`) then one at standing height
  on the solid mask, reaching exactly 1.0 unit along the **forward** vector — not
  the wish vector (at `forward 127 / right 40` and a 42 deg cmd yaw the wish
  vector points 17 deg off).  The two raised traces differ from each other: the
  first passes the client number, the second `ENTITYNUM_WORLD` (1022).
* It runs at the head of `walkMove`, ahead of `checkJump`, because the oracle
  issues it on the jump think too.

The disassembly sketch above is **wrong** and kept only as a record of the
misreading: the branches listed as `return` are block skips (func+23, +50, +168,
…), so none of them is the probe gate.  The gate was found from the traces, not
from that listing.

### Residual 1 — firingrange: a temp entity spawned on two jump thinks (2 traps, 1 order)

This is **not a relink**.  Attributing the traps to bytecode (see "naming a trap's
author" below) shows the oracle calls a temp-entity spawner:

```text
oracle:  link 118, 119 @spawn → unlink both @7 → link 118 @44 → unlink @50 → link 119 @52 → unlink @58
port:    link 118, 119 @spawn → unlink both @7 → ................................ link 118 @52 → unlink @58
```

The link at think 44 and the one at 52 are both issued from **func277695**, a
spawner: it allocates through func277165, writes small integers into the `gentity_t` fields
`+536` and `+540` (not the entityState's modelindex — see the dump below; the names
are unavailable, `code/game/g_local.h` is not in this tree), copies the global at
`0x215f194` into `+568`, sets `+572 = 1`, copies a
12-byte vec3 in, **truncates each component to an integer** (`CVFI`/`CVIF` — which
is why the spawned origins are whole numbers), calls the origin setter
(func278138) and then `trap_LinkEntity`.  Because it recycles the free-list slots
freed at think 7, it *looked* like a relink of entities 118 and 119 — and because
the slot was already located, no `G_LOCATE_GAME_DATA` precedes it, which is what
made it look like a bare relink in the first place.

Its caller is **func152219**, invoked from **func154089** — the same function that
issues the ordinary per-frame player relink the port already models (that one comes
from pc 0x6fe77 in func154089, the spawner's link from 0xc9594 in func277695).  The
argument is `ent+520`.  The gate leading to it, in func154089 around offsets
0x6fb5b–0x6fc65, tests in order:

* a call to func54475 with a 12-byte copy of `ps+20` (the origin) — a position test;
* global `0x2161084 & 1`;
* global `0x2082f24 != 10`, which skips the whole block when equal;
* `ent+104 & 16`, plus two more bit tests before the call.

Correlating with the traces: thinks 44 and 52 are the only jumps (upmove at
`f % 8 == 4`) taken while wedged against the wall at `x = 505.87` (7 blocked traces;
the other maps' jump thinks have 0–2), and `PMF_URT_WALL` is set at 44 but **clear
at 52** — so the game's own test is geometric (consistent with func54475 taking the
origin), not the pmove flag.  The remaining unknown is what the spawned entity
*is*: the model index it writes and the gate's exact sense still need reading, and
the second jump's link is unexplained by any state the port currently tracks.

Dumping the linked entity's memory (`QVMREC_LINKES=118,119`) identifies it outright.
The first int is `r.s.number` (118 and 119 respectively — the recorder already reads
that word to print the link line), and the second is `r.s.eType`.  The player's own
link dumps `eType = 1` = `ET_PLAYER`, so the field is eType and the mapping is right;
the temp entities carry **eType 71 and 107**, which is over the top of the 13-entry
`entityType_t` unless you read the header's own note:

```c
ET_EVENTS     // any of the EV_* events can be added freestanding
              // by setting eType to ET_EVENTS + eventNum
```

`ET_EVENTS` is 13 in this header, which would make them events 58 and 94.  The spawner's
own arguments settle it: calibrating the spawner calls shows `eType = arg + 19` (52 → 71
and 88 → 107), so **URT's `ET_EVENTS` is 19, not this header's 13**, and the events are
**52 and 88**.  Another sign this checkout's public headers trail the shipped QVM.  And
`func277695` is
therefore Q3's `G_TempEntity(vec3_t origin, int event)`: allocate, `eType = ET_EVENTS +
event`, copy a position, leave solid/contents/model zero, link.  Everything about it
that looked strange is now explained — the near-empty state (a freestanding event has
no state to carry), the whole-unit position (`G_TempEntity` callers snap their
positions), the immediate unlink (the event is consumed once), and the recycled slot.
It also says what the port must do on those two frames: link a temp entity carrying
`13 + event` at the truncated origin.

Reading func152219 itself changes the shape of the problem again.  It is called from two
places (`pc 0x6fc66` in func154089 and `pc 0x70c81` in func156173) — and it runs
**every frame**, not just the two interesting ones; on ordinary frames its guard returns
immediately.  Lifting it against the port's own struct mirror (offsets confirmed empirically,
see [`docs/qvm-forensics.md`](qvm-forensics.md)), with `e` = its first argument:

```text
if (*(e+464) >= *(e+108)) return          // r.absmin.x >= s.origin2.y — both 0 normally
slot  = *(e+464) & 1
entry = *( *(e+112) + 4*slot )            // *(s.origin2.z) treated as an array base
val   = *(e+128);  *(e+128) = 0           // s.angles2.x, consumed
te    = func277695(e+20, entry)           // s.pos.trDuration-ish address + entry
func30550(e, te, 1)
...
*(e+128) = val                            // restored at the tail
te[+140] = *(e+140)                       // s.otherEntityNum copied
te[+424] |= 2048                          // r.sv_flags
te[+428] = *(e+140)                       // r.single_client = e->s.otherEntityNum
```

The tail is unambiguous and informative: it flags the spawned entity with
`sv_flags |= 2048` and sets `single_client`, i.e. a **single-client-visible temp entity**.
But the head does not survive contact with the layout: reading `origin2.z` as an array
base, or `pos.trDuration` as an origin, is nonsense.  So either the argument is not the
player's gentity, or the field arithmetic is being done on a *different* struct than the
one these offsets belong to — which is exactly what the earlier section of this document
got wrong before it is corrected.  The argument's real type is now pinned: it is a **global struct at `0x18ca0`**, not a
gentity (`QVMREC_WPC=0x6dda5` → `ps+68 = 18ca0`; note the pc is the store offset **plus
one**).  With that, both guard operands are constant — `+108` is rewritten to 40 every
frame and `+464` — a count walked `0 → 12` by **func30550**, the enqueue func152219 itself calls, and
  the port has no counterpart for — is written after all (an earlier "never written" here came
  from a `head`-truncated grep, and is withdrawn).  Every store in func152219's body executes
  exactly twice, so the guard does gate it.  The open question is now precise: **twelve
  enqueues, two drains**
and the two-frame selectivity lives in the **spawner's own early-out** on the entry array
at `*(e+112) + 4*slot`.  The chain is now mapped end to end:

| stage | who | what |
|---|---|---|
| produce | func29913 (called from func54475 ×6, func39238 ×3, func45887 ×2, func42838 ×1) | append an entry; 12 appends total |
| queue | struct at `0x18ca0` | produced index `+108`, consumed index `+464`, capacity 40 at `+104`, entries at `+112` |
| drain | func152219, from func154089 / func156173 | `if (consumed >= produced) return;` — ran exactly twice |
| spawn | func277695 | `eType = id + 19`, gentity writes at `+536/+540/+568/+572`, origin truncated with `CVFI/CVIF`, `sv_flags |= 2048`, `single_client = e->s.otherEntityNum`, link |
| consume | func30550 | advances the consumed index (12 advances) |

The `produced > consumed` guard was confirmed by dereferencing the two offsets at function
entry on all 100 entries: exactly two had `produced = consumed + 1`, `(11,12)` and `(4,5)` —
the two links.  So the rule the port is missing is *emission*: reproduce what makes the four
producer sites append, above all **func54475**, which appends event 93 six times with a
parm stepping 2,4,6,8,10,12 and takes a 12-byte copy of the origin as its argument.  That is
a 505-instruction state machine with three append sites and no trap calls, i.e. a real
porting task now rather than an unknown mechanism — and the events it queues (93, 99, 86, 39)
are *not* the ids the two drains emitted (52 and 88), so entries carry more per-entry data
than the queued event id, which the drain reads out of the entry struct at `*(e+112)`.

**Why two of twelve, settled.**  Stamping the clock (`interp.frame_ms`, now mirrored from the
engine at every `G_MILLISECONDS`, and printed by `QVMREC_CALL`/`QVMREC_WPC`) puts pushes and
drains in one ordered, frame-numbered stream:

```text
ms=1250  push 39   (func45887)                         single  → no drain
ms=1400  push 99   (func39238)                         single  → no drain
ms=2050  push 39   (func45887)                         single  → no drain
ms=2200  push 99   (func39238)
         push 93   (func54475)               two in one frame → DRAIN, ms=2200 = think 44
ms=2250…2450  push 93 ×5                          one per frame → no drain
ms=2600  push 99   (func39238)
         push 86   (func42838)             two in one frame → DRAIN, ms=2600 = think 52
```

So the rule is **throughput, not a predicate**: the fast path (`func30550`, called twice per
frame, 104 calls, incrementing the consumed index only when something is pending) absorbs one
entry per frame, and only a *surplus* — a second effect queued in the same frame — survives to
be emitted as a temp entity by the drainer.  Every single-push frame drains nothing; both
two-push frames do, and those are thinks 44 and 52, the oracle's two missing links exactly.

That also explains the wall-jump correlation that was pursued for so long without being it:
the second push in both frames came from **func39238 pushing event 99**, which fires three
times in the run (ms 1400, 2200, 2600) and coincided with another effect twice.  Think 28's
version of that effect was alone in its frame, so nothing was linked — which is why "jump
while wedged against the wall" tracked the links without causing them.

What the port still needs is the *data* half, not the rule: entries carry an emitted event id
that differs from the queued one (queued 39/86/93/99, emitted 52 and 88 on the two drains),
and reading it needs the entry layout at `*(e+112)`.

Lifting the site that produced all six func54475 pushes (byte offset `0x27473`; the trace
reports `0x27474`, so **the pc+1 convention applies to `OP_CALL` too** — another apparent
"no such instruction" trap), with `c = arg0`:

```text
*( *(c + 240) ) |= 16                             // a flag set through a pointer field
if (*(c + 48) == 0) goto skip
func29913(93, *(c + 48), **(c))                   // event 93, parm, and a deref
skip:
```

The pushed parm is `*(c+48)` and the guard is that same field being nonzero, which is
*exactly* the 2, 4, 6, 8, 10, 12 sequence observed in the args: a counter stepped by two, so
`*(c+48)` is a running step/stride counter and event 93 is emitted once per increment.  The
other two sites in the same function sit at `0x274bc` and `0x2757f`.

What `c+48` and `c+240` are cannot be resolved in this checkout: the port has no `gclient_t`
mirror (only ad-hoc notes like `gclient_t+464`, `+4136`), and `code/game/g_local.h` is
absent, so the field names are unavailable in both directions.  The port therefore cannot
yet decide *when* to push; what it now knows precisely is that the emission is one call with
`(event 93, counter, deref)`, gated on that counter, next to a flag-set through `c+240`.  Following the stores that *do* write those ids: `pc 0x9fc9a` in
**func220026** does `*(obj+184) = func60317(x)` five times (five entities, at spawn), and
`func60317` is a six-instruction getter, i.e. the id is **read from a configuration
table**, not a literal; `func277125` writes 88 into the entity built at spawn.  So the
whole chain is table-driven, and the ids 52 and 88 are rows in a game-side table whose
meaning (which client-visible effect each one is) still requires URT's own headers.

So the **event number is data carried on the player entity** (`ent+128`), and reaching
it consumes it; the think does not decide "did I jump against a wall" at all, it only
flushes whatever was queued.  That is why the gate in func154089 looked geometric
(a copy of the origin goes to func54475) and why no pmove flag predicts it: the port is
not missing a predicate on the frame, it is missing the *producer* that writes 58 at
think 44 and 94 at think 52 into the player's pending-event field.  Finding that writer
is the remaining work, and it is now a search for one store rather than a guess at a
condition.

Measured layout for that search, from the interpreter (`OP_CONST 34091368` in
func174399, plus the recorder's link dumps): `g_entities` is at **0x2083168** and the
player is **index 0** — the drainer's argument is that address every frame.  (The
880-byte stride used by the old `break_probe` hack is *not* confirmed: entity-ish
addresses written by func220026, e.g. `0x2092630`, are not a whole number of 880s past
the base, so treat that stride as unverified.)  The pointer
`trap_LinkEntity` receives is the gentity itself (word +0 = number, +4 = eType,
+8 = eFlags).  func174399 creates both temp entities at spawn and touches `g_entities[0]`
directly; it contains no string literals at all, only bss and struct accesses, so it
cannot be named from its own text.  Note the drainer's base is *not* a gentity: a watch
over all 880 entities' fields for stores of 52/88/71/107 turns up only the spawner's own
eType writes (pc 0xc8e5f, 0xc94ed).

Two consequences.  First, this is not two unrelated effects: there are **four spawner
calls in the whole ffa run** — two at spawn and one at each of thinks 44 and 52 — and
all four carry the *same two* argument values, 52 and 88.  So the port's missing links
are the **re-emission of the two temp entities created at spawn**, re-positioned to the
player's truncated origin, not two novel effects.  Second, the
event *numbers* are as far as this checkout can go: `code/` is the engine/base tree
(its `entityEvent_t` ends at `EV_TAUNT_PATROL = 82`, and it has one `urt` mention and no
`g_local.h`), so URT's own event names — what the client does for 58 and 94 — are not
obtainable here.  Getting them needs URT's `bg_public.h`, or running the engine with
the QVM and reading the eType the client is handed (see the death-camera note in
`docs/mandolin-ctf-step-body.md` for that setup).

See also [`docs/qvm-forensics.md`](qvm-forensics.md): segment math for reading a QVM's
own strings, the watchpoint's hex-vs-decimal trap, which offsets were measured versus
assumed, and the dead ends already ruled out.

### Naming a trap's author

`QVMREC_PC=1` writes `TRAP <num> pc=<hex>` for every trap and `QVMREC_CALL=<index>`
writes `CALL <index> from pc=<hex>`, but **both live in the interpreter**
(`src/vm/interp.zig:381`), so they are silent under the default build, which runs
the QVM through the JIT.  Build the recorder without it:

```sh
zig build qvmrec -Dqvm-jit=false
QVMREC_PC=1    ./zig-out/bin/qvmrec extracted/pk3/vm/qagame.qvm /tmp/o.jsonl ffa ut4_firingrange 2>/tmp/pc.log
QVMREC_CALL=277695 ./zig-out/bin/qvmrec ... 2>/tmp/call.log   # who calls a given function
python3 tools/qvm_pc.py 0xc9594                              # pc -> funcN
```

Two cautions learned using it: the pc log also contains libc traps (`TRAP 106`,
`TRAP_SQRT`) that the oracle's jsonl does not record, so it does **not** align with
the oracle by line number or by its raw counter — match on a local signature of
trap numbers, or use `QVMREC_CALL` to avoid needing alignment at all.  And rebuild
with the JIT afterwards: `-Dqvm-jit=false` is ~an order of magnitude slower.

### Residual 2 — CLOSED: the origin step was the fitted `slide_accel`

The cause was `slide_accel_override = 10` in `qagame_native.zig`, an adjustment
justified by "landing frames on mandolin/ctf accelerate noticeably more than plain
pm_frict allows" — fitted while the metric could not see below 0.01.  Think 42 of
ut4_mandolin ffa is a landing frame and answers it arithmetically: post-friction
v = (34.4000, -177.0000, 0.2000), wishdir = (0.4148, -0.9098), wishspeed = 220,
and the oracle's `f=1.0000` move trace gives its velocity as
(52.8800, -217.5380, 0.0000), so what it added measures **44.54 = the unclamped
4.05 · 0.05 · 220**.  Ours at 10 is clamped to `220 - dot(v, wishdir) = 44.70`.
That 0.16 per frame was the whole residual.  Disabling the override cut austria ffa
from 124 real value diffs to 2 and mandolin's playerState error from 0.0088 to
0.00001 (~0.1 ulp), at a cost of two diffs on mandolin/ctf — the one scenario the
fit was tuned for.  See `5482fbc`.

What follows is kept as the record of how it was chased, including the parts that
turned out to be dead ends.

`ps.origin` and `ps.velocity` agree through think 41; from think 42 on the origin
picks up a fixed offset along the direction of travel and then freezes.  The
`Δv = 0` row below must be read with the quantization caveat further down — it is
not evidence that the physics matched:

```text
think    41      42       43      44      45      46
Δorigin  0.00000 0.00570  0.00880 0.00880 0.00900 0.00880   (we are AHEAD, anti-parallel to Δo)
Δv       0.00000 0.00000  0.00000 0.00000 0.00000 0.00000   (six decimals, but see below)
```

Velocity being untouched while the origin moves looked like `slideMove`'s
`if (state.pm_time != 0) state.velocity = primal_velocity` masking a clip-path
difference — and partly it is, but the stronger reason is that **`ps.velocity` is
quantized**: every value in the mandolin run is a multiple of 0.25 (43.0,
-221.25, 0.25, 52.75, -217.75, 61.25, -214.5, 74.25), so comparing ps velocities
can never resolve anything below a quarter unit.  Reading the *move* velocity off
the trace endpoints instead (think 42, `f=1.0000`, so `end - start` is exactly
`v * dt`) gives the real numbers:

```text
                         move velocity                 |v|      vs primal 224.048
oracle   ( 52.8800, -217.5380, 0.0000)   223.873        -0.078 %
port     ( 52.9324, -217.6520, 0.0040)   223.996        -0.023 %
ps.velocity, both sides   ( 52.75, -217.75, 0.0)  ← quantized, identical
```

So on the first grounded think after a landing the two sides run at speeds that
differ by 0.05 %, which the ps stream cannot show.  The direction agrees to
0.005 deg, so this is a magnitude question in the ground-clip path: the oracle
lets the ground clip keep its magnitude loss, the port restores most of it with
the "don't decrease velocity going up/down a slope" renormalize.

That specific knob was tested: skipping the renormalize leaves the mandolin
value-diff count unchanged (130 against 130 at matched precision), so it is not
the whole story — but the test is weak while the metric only sees 0.25 units.
The next attempt should compare the *trace endpoints* directly, not the diff
count.

To do that: `src/game/qvm_engine.zig:688` formats every trace line at two
decimals for both the recorder and the differ; raising those `{d:.2}` to `{d:.5}`
and re-recording exposes `v * dt` at full precision (that is where the numbers
above come from).  It must be done on both sides at once and the oracles
re-recorded, since the checked-in comparison, and every count in this file, is at
two decimals.

Three explanations were tested and are dead, do not re-try them:

1. *Engine clip end-position math* (`src/cm/boxtrace.zig`).  No: that think's move
   trace is `f=1.0000`, so `endpos` is the requested end verbatim on both sides,
   and `SURFACE_CLIP_EPSILON` is faithful (0.125, f64 as C evaluates it).
2. *Committing the step-up path's origin.*  No: rejecting the step when it does not
   end higher leaves the think-42 offset untouched and adds a fresh 0.00316 error
   from think 23 plus a velocity change later.  Reverted.
3. *pm_time phase* (the port dropped timers at the tail of the frame, so the landing
   think subtracted its own 50 ms).  Fixed by `27fd02a` and pm_time now matches
   exactly — but the origin offset is unchanged, so it is a separate cause.

The widened trace-argument print answers the question that used to be open: the
differing value is written during think 42 itself, by the move — not carried in
from think 41.

## The metric: five decimals, with ulp noise counted separately

Until now the recorder printed trace arguments with two decimals and `qvmdiff`
compares annotations as *text*, so "0 value-diff" only ever meant "agree within
0.01" — which is why the ut4_mandolin offset (0.0088) hid behind a clean-looking
velocity column for so long.  `qvm_engine.zig:688` now prints five decimals and
six for `f`, and the differ classifies a trace field that differs by at most two
float32 ulp **at its own magnitude** as noise, reporting it on a separate line
instead of folding it in.

The ulp part matters: coordinates here are thousands of units out, and one ulp at
y = 1409 is 1.22e-4.  Re-recording all 28 oracles at the new width showed that
most of ut4_abbey's newly visible differences were exactly that — 158 of its 255
are one or two bits of float32, 97 are not.

| scenario | at 0.01 | at 1e-5 (real) | ulp noise |
|---|---|---|---|
| boot, shot | 0 | 0 | 0 |
| live (all four maps) | 0 | **0** | 0 |
| move (firingrange, mandolin) | 0 | **0** | 2 each |
| move (abbey, austria) | 0 | 0 | 0 |
| ctf firingrange / abbey / austria | 1 / 0 / 1 | 0 / 0 / 1 | 3 / 2 / 0 |
| ctf mandolin | 2 | 2 | 0 |
| ffa firingrange | 2 miss, 1 order, 2 | 2 miss, 1 order, 3 | 5 |
| ffa mandolin | 128 | 108 (all ~1e-5) | 18 |
| ffa abbey | 5 | 96 (~1 ulp) | 157 |
| ffa austria | 20 | **2** | 20 |
| dmg firingrange / mandolin | 3 / 2 | **22 / 16** | 0 / 2 |
| dmg abbey / austria | 0 / 3 | 1 / 3 | 0 / 5 |

(The ffa column above is measured before `5482fbc`; that commit is what took
austria from 124 to 2 and mandolin's playerState error from 0.0088 to 0.00001,
and it is described under “Residual 2 — closed”.)

Two things to read off that table.  Good news: `live` and `move` — the walking,
wall-hugging scenarios — are now shown to agree to within two float32 ulp of the
reference at five decimals, which is a much stronger statement than the 0/0/0/0
they used to get.  Bad news: the `dmg` death-camera runs were substantially
looser than the old metric revealed (firingrange 3 → 22, mandolin 2 → 16).

Any cached oracle predating this change must be re-recorded (`REGEN=1
tools/sweep.sh`); comparing a five-decimal native run against a two-decimal
oracle shows every trace as different.

### Residual 2b — how a single bug wore three map-sized costumes

Measuring every map's per-think `ps` at six decimals:

| map | first Δorigin | size there | worst Δorigin | worst Δv |
|---|---|---|---|---|
| abbey | think 27 | 0.00002 | 0.00030 (~2.5 ulp) | 0.00000 |
| mandolin | think 42 | 0.00570 | 0.0874 | 0.00000 (quantized) |
| austria | think 42 | 0.00049 | 0.0572 | 0.75000 (think 58) |

Think 42 is the first grounded think after the jump-36 landing on both mandolin
and austria, which is where the 0.05 % speed difference of Residual 2 first shows
up — so this is ONE bug with per-map amplification, not three map-specific ones.
Austria is the loudest (it grows into a real 0.75 velocity difference 16 thinks
later); abbey barely moves (2.5 ulp, so most of its "real" count of 97 is the
cutoff being at 2) and is effectively clean.

The two-decimal metric put abbey at 5 and austria at 20 value diffs, both of
which under-described what is actually happening on those maps.

## Reproducing

```sh
# the two timelines, side by side (six decimals since 27fd02a)
QVMREC_PROBE=1  ./zig-out/bin/qvmrec  extracted/pk3/vm/qagame.qvm /tmp/o.jsonl ffa ut4_mandolin
URTMAP=maps/ut4_mandolin.bsp NATIVE_PROBE=1 \
  ./zig-out/bin/qvmdiff /tmp/oracles/mandolin_ffa.jsonl /tmp/n.jsonl ut4_mandolin ffa
```
