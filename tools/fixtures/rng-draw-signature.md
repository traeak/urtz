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
