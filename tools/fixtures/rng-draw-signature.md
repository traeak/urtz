# Golden ordered RNG draw-signature per map (dmg scenario).
# Each line: index<TAB>caller-func-name. The first func205330(func217992-pair) marks the kill gib draws.
# A native weapon/spawn-dispatch port MUST reproduce this exact sequence up to the first gib draw.

## mandolin
1	G_InitGame
2	func243645
3	func243645
4	func243645
5	func243645
6	func243645
7	func243645
8	func243645
9	func243645
10	func243645
11	func243645
12	func243645
13	func243645
14	func243645
15	func243645
16	func243645
17	func243645
18	func243645
19	func243645
20	func243645
21	func243645
22	func269027
23	func276586
24	func269668
25	func207156
26	func205330:gibyaw
27	func217992:gibz
28	func205330:gibyaw
29	func217992:gibz
30	func207156
31	func210182
32	func210182

## abbey
1	G_InitGame
2	func269027
3	func168114
4	func269668
5	func207156
6	func205330:gibyaw
7	func217992:gibz
8	func205330:gibyaw
9	func217992:gibz
10	func207156
11	func210182
12	func210182

## firingrange
1	G_InitGame
2	func243645
3	func243645
4	func168114
5	func168114
6	func276586
7	func276586
8	func276586
9	func276586
10	func276586
11	func276586
12	func276586
13	func276586
14	func276586
15	func276586
16	func276586
17	func276586
18	func276586
19	func276586
20	func276586
21	func276586
22	func276586
23	func276586
24	func276586
25	func276586
26	func207156
27	func205330:gibyaw
28	func217992:gibz
29	func205330:gibyaw
30	func217992:gibz
31	func207156
32	func210182
33	func210182

## austria
1	G_InitGame
2	func269027
3	func168114
4	func269668
5	func207156
6	func205330:gibyaw
7	func217992:gibz
8	func205330:gibyaw
9	func217992:gibz
10	func207156
11	func210182
12	func210182

## pre-kill draw counts (RNG advance needed before gibLimbVector)
- mandolin: 25 pre-kill draws; 32 total (4 kill + 3 post-death)
- abbey: 5 pre-kill draws; 12 total (4 kill + 3 post-death)
- firingrange: 26 pre-kill draws; 33 total (4 kill + 3 post-death)
- austria: 5 pre-kill draws; 12 total (4 kill + 3 post-death)

mand/fir pre-kill dominated by func243645 = UT4 **loadout-spawned weapon items**
(gentity 73..93, runtime-created from gear templates per spawn point — NOT BSP
weapon entities, which these maps lack). abbey/austria use only the 5-draw init set.

## Validation of the gib law against oracle captures
advance(0x87a9, 25) → mand limb1/2 raw = (-86.55,119.13,240.02)/(140.04,-45.50,157.28) ✓
advance(0x87a9, 6)  → abbey limb1/2 raw z = 146.48/145.91 (oracle 146.59/146.02),
                      yaw1=142° with viewYaw≈0, pitch≈11 → xy matches (-116,90.6)/(69.2,-130) ✓
Law confirmed on two maps. The remaining work is producing the pre-kill ADVANCE
count natively: abbey/aus = 6 fixed init consumers (no loadout); mand/fir need the
UT4 gear→weapon-item loadout spawner (func243645 ammo-class randomizer over the
runtime-created gentity block) to reach 25/26 draws.
NOTE: k here counts advances before the first per-limb yaw; the raw calltrace census
undercounts by 1 (a draw inside func205330 precedes the limb loop).

## RNG consumers — port status (pre-kill draws)
The xorshift RNG state is a pure function of the *total draw count* before
the gib, so reproducing byte-exact limb vectors needs the exact count, not
the consumer order.  Per-map pre-kill draw census (from QVMREC_CALLTRACE):

| consumer (func)       | mand | abbey | firing | austria | predicate |
|-----------------------|-----:|------:|-------:|--------:|-----------|
| func_breakable 243645 |   20 |     0 |      2 |       0 | PORTED — health>11 && type<=4 && type!=2 (verified) |
| G_InitGame      3877  |    1 |     1 |      1 |       1 | +1 always (initGame) — TODO |
| func207156      96dc0 |    1 |     1 |      1 |       1 | +1 always (kill path) — TODO |
| func269027      c32f1 |    1 |     1 |      0 |       1 | hypothesised: bombsite/CTF present — TODO |
| func269668      c3da7 |    1 |     1 |      0 |       1 | hypothesised: bombsite/CTF present — TODO |
| func168114      79a2a |    0 |     1 |      2 |       1 | unknown (no gentity local; array pass) — TODO |
| func276586      c88bc |    1 |     0 |     20 |       0 | hypothesised: misc_portal_* (fir 10+10=20); mand=1 exception unexplained — TODO |
| **total pre-kill**    | **25**| **5**| **26** |   **5** |           |

func276586/func168114 hold their cursor in non-local arrays (no gentity in
locals 0..168), so they iterate a subsystem list, not BSP entities — need
their QVM functions read to get the exact predicate.  NOTE: on dmg-chain the
dmg scenario already diverges with ~3075 extra traps *before* the limb
comparison, so the RNG/limb path is not yet sweep-measurable on that branch;
it must be validated via the RNG-state checkpoints (QVMREC_RNGCKPT) until the
extra-trap divergence is resolved.

Native checkpoint target (state after GAME_INIT spawn, QVMREC_RNGCKPT f=0):
  mandolin e12594da  abbey/austria 11d5b8f4  firingrange e5e2a668
Native currently reaches (breakable-only): mand 1b74fdf7, fir 2b5e22e6,
abbey/austria 87a9.  Remaining gap = the 5 TODO consumers above.

## Remaining two consumers — entry-count == draw-count (this session)
Instrumented func168114 and func276586 with entry call-counts:
  func168114 (79a2a): ENTERED 1/2/1/0  (mand=0, abb=1, fir=2, aus=1) — draws once
    per entry. Caller chain func6717→func168114, gated on a func276433 hash
    lookup; arg is an entity index (not a pointer). Processes
    info_player_deathmatch spawns but only 1/2/1 qualify (predicate not a
    plain count — a bounds/box check via func167638 over a registered-entity
    list).  Sole blocker for abbey/austria (each needs just this +1).
  func276586 (c88bc): ENTERED 1/0/20/0 (mand, abb, fir, aus) — draws once per
    entry. Iterates a global entity-pointer table (local28). fir=20 EXACTLY
    = misc_portal_camera(10)+misc_portal_surface(10). abb/aus have no portals
    → 0 ✓. mand has 0 portals but 1 entry — one non-portal entity routes here
    (unidentified; table entry not exposed as a plain local at the draw site).

Native clean-subset already reproduces the QVM spawn-phase RNG state
bit-exactly at frame-0 on mandolin/abbey/austria (see commits). Full pre-kill
match needs the two consumers above; each is a bounded-but-deep RE of an
internal spawn/portal table (entity-registration order dependent), not a
BSP-derivable count for the mand/abb edge entries.

## func168114 — fully traced provenance (this session)
func168114 is the **random deathmatch spawn-point selection**. Call chain:
    func175123 (SpawnBody / spawn selection, 1549 ops)
      └─ if (ent->+3096 == 3)   // spawnType == deathmatch-random
           func168657            // thin wrapper, copies two vectors to globals
             └─ func6717
                  └─ if (func276433(hash 0x82C2D8F2) != NULL)  // deathmatch spawn lookup hit
                       func168114  -> draws random() to pick the spawn point
func168114 draws once per entry; entries == the number of deathmatch-random
spawn selections the scenario performs (mand=0 spawns via info_player_start so
the spawnType/lookup gate fails; abb/aus=1; fir=2).

So func168114's count is an EMERGENT runtime output of the spawn/respawn flow
(gametype 7 here; per-spawn +3096==3 gate + the deathmatch lookup), NOT a
static BSP-entity count. Native currently spawns deterministically
(chosenSpawn(), no RNG) so it never runs this path — that's the entire gap.

To reproduce natively: port func175123's deathmatch-random spawn selection
enough to fire the same number of rngDraw() calls per scenario (once per
random deathmatch pick). This is a real chunk of the respawn subsystem; the
1-vs-2 fir/abbey difference is decided by that selection loop, not the map.
