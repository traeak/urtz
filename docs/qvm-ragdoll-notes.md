# ragdoll update functions (death port stage 2)

Discovered via LINK_PC_DEBUG: corpse relinks originate from
  0xa3419 func224921 (per-frame, 24 links — the integrator),
  0x9f420 func219367 (trace+unlink+link; calls body-init func277400),
  0x9dd91 func217198 (spawn side; calls 266207/276208/277165/278138),
  0xc9594 func277695 (generic link wrapper site, twice per kill frame).
The kill-command dispatcher branch (CONST 69654 "kill", base 885722) —
NOTE string-CONST base is 885722, NOT 885724 (off-by-two; earlier recon
notes used the wrong base and mis-named func200270 which never executes).

## func224921 (per-frame part integrator; trap24 trace + trap30 link)

```text
224921(036e99) 668074(00a31aa) OP_ENTER  156        ; START func224921
224922(036e9a) 668079(00a31af) OP_LOCAL  128       
224923(036e9b) 668084(00a31b4) OP_LOCAL  164       
224924(036e9c) 668089(00a31b9) OP_LOAD4            
224925(036e9d) 668090(00a31ba) OP_CONST  824       
224926(036e9e) 668095(00a31bf) OP_ADD              
224927(036e9f) 668096(00a31c0) OP_STORE4           
224928(036ea0) 668097(00a31c1) OP_LOCAL  128       
224929(036ea1) 668102(00a31c6) OP_LOAD4            
224930(036ea2) 668103(00a31c7) OP_LOCAL  128       
224931(036ea3) 668108(00a31cc) OP_LOAD4            
224932(036ea4) 668109(00a31cd) OP_LOAD4            
224933(036ea5) 668110(00a31ce) OP_CONST  1         
224934(036ea6) 668115(00a31d3) OP_ADD              
224935(036ea7) 668116(00a31d4) OP_STORE4           
224936(036ea8) 668117(00a31d5) OP_LOCAL  164       
224937(036ea9) 668122(00a31da) OP_LOAD4            
224938(036eaa) 668123(00a31db) OP_CONST  824       
224939(036eab) 668128(00a31e0) OP_ADD              
224940(036eac) 668129(00a31e1) OP_LOAD4            
224941(036ead) 668130(00a31e2) OP_CONST  1         
224942(036eae) 668135(00a31e7) OP_NE     224949     ; > func224921+28
224943(036eaf) 668140(00a31ec) OP_LOCAL  164       
224944(036eb0) 668145(00a31f1) OP_LOAD4            
224945(036eb1) 668146(00a31f2) OP_ARG    8         
224946(036eb2) 668148(00a31f4) OP_CONST  224698    
224947(036eb3) 668153(00a31f9) OP_CALL              ; > func224698
224948(036eb4) 668154(00a31fa) OP_POP              
224949(036eb5) 668155(00a31fb) OP_LOCAL  116       
224950(036eb6) 668160(00a3200) OP_LOCAL  164       
224951(036eb7) 668165(00a3205) OP_LOAD4            
224952(036eb8) 668166(00a3206) OP_CONST  24        
224953(036eb9) 668171(00a320b) OP_ADD              
224954(036eba) 668172(00a320c) OP_BLKCPY 12        
224955(036ebb) 668177(00a3211) OP_LOCAL  132       
224956(036ebc) 668182(00a3216) OP_LOCAL  164       
224957(036ebd) 668187(00a321b) OP_LOAD4            
224958(036ebe) 668188(00a321c) OP_CONST  44        
224959(036ebf) 668193(00a3221) OP_ADD              
224960(036ec0) 668194(00a3222) OP_STORE4           
224961(036ec1) 668195(00a3223) OP_LOCAL  132       
224962(036ec2) 668200(00a3228) OP_LOAD4            
224963(036ec3) 668201(00a3229) OP_LOCAL  132       
224964(036ec4) 668206(00a322e) OP_LOAD4            
224965(036ec5) 668207(00a322f) OP_LOAD4            
224966(036ec6) 668208(00a3230) OP_CONST  1082130432
224967(036ec7) 668213(00a3235) OP_SUBF             
224968(036ec8) 668214(00a3236) OP_STORE4           
224969(036ec9) 668215(00a3237) OP_LOCAL  136       
224970(036eca) 668220(00a323c) OP_LOCAL  164       
224971(036ecb) 668225(00a3241) OP_LOAD4            
224972(036ecc) 668226(00a3242) OP_STORE4           
224973(036ecd) 668227(00a3243) OP_LOCAL  136       
224974(036ece) 668232(00a3248) OP_LOAD4            
224975(036ecf) 668233(00a3249) OP_CONST  24        
224976(036ed0) 668238(00a324e) OP_ADD              
224977(036ed1) 668239(00a324f) OP_LOCAL  136       
224978(036ed2) 668244(00a3254) OP_LOAD4            
224979(036ed3) 668245(00a3255) OP_CONST  24        
224980(036ed4) 668250(00a325a) OP_ADD              
224981(036ed5) 668251(00a325b) OP_LOAD4            
224982(036ed6) 668252(00a325c) OP_LOCAL  136       
224983(036ed7) 668257(00a3261) OP_LOAD4            
224984(036ed8) 668258(00a3262) OP_CONST  36        
224985(036ed9) 668263(00a3267) OP_ADD              
224986(036eda) 668264(00a3268) OP_LOAD4            
224987(036edb) 668265(00a3269) OP_ADDF             
224988(036edc) 668266(00a326a) OP_STORE4           
224989(036edd) 668267(00a326b) OP_LOCAL  140       
224990(036ede) 668272(00a3270) OP_LOCAL  164       
224991(036edf) 668277(00a3275) OP_LOAD4            
224992(036ee0) 668278(00a3276) OP_STORE4           
224993(036ee1) 668279(00a3277) OP_LOCAL  140       
224994(036ee2) 668284(00a327c) OP_LOAD4            
224995(036ee3) 668285(00a327d) OP_CONST  28        
224996(036ee4) 668290(00a3282) OP_ADD              
224997(036ee5) 668291(00a3283) OP_LOCAL  140       
224998(036ee6) 668296(00a3288) OP_LOAD4            
224999(036ee7) 668297(00a3289) OP_CONST  28        
225000(036ee8) 668302(00a328e) OP_ADD              
225001(036ee9) 668303(00a328f) OP_LOAD4            
225002(036eea) 668304(00a3290) OP_LOCAL  140       
225003(036eeb) 668309(00a3295) OP_LOAD4            
225004(036eec) 668310(00a3296) OP_CONST  40        
225005(036eed) 668315(00a329b) OP_ADD              
225006(036eee) 668316(00a329c) OP_LOAD4            
225007(036eef) 668317(00a329d) OP_ADDF             
225008(036ef0) 668318(00a329e) OP_STORE4           
225009(036ef1) 668319(00a329f) OP_LOCAL  144       
225010(036ef2) 668324(00a32a4) OP_LOCAL  164       
225011(036ef3) 668329(00a32a9) OP_LOAD4            
225012(036ef4) 668330(00a32aa) OP_STORE4           
225013(036ef5) 668331(00a32ab) OP_LOCAL  144       
225014(036ef6) 668336(00a32b0) OP_LOAD4            
225015(036ef7) 668337(00a32b1) OP_CONST  32        
225016(036ef8) 668342(00a32b6) OP_ADD              
225017(036ef9) 668343(00a32b7) OP_LOCAL  144       
225018(036efa) 668348(00a32bc) OP_LOAD4            
225019(036efb) 668349(00a32bd) OP_CONST  32        
225020(036efc) 668354(00a32c2) OP_ADD              
225021(036efd) 668355(00a32c3) OP_LOAD4            
225022(036efe) 668356(00a32c4) OP_LOCAL  144       
225023(036eff) 668361(00a32c9) OP_LOAD4            
225024(036f00) 668362(00a32ca) OP_CONST  44        
225025(036f01) 668367(00a32cf) OP_ADD              
225026(036f02) 668368(00a32d0) OP_LOAD4            
225027(036f03) 668369(00a32d1) OP_ADDF             
225028(036f04) 668370(00a32d2) OP_STORE4           
225029(036f05) 668371(00a32d3) OP_LOCAL  92        
225030(036f06) 668376(00a32d8) OP_CONST  -1073741824
225031(036f07) 668381(00a32dd) OP_STORE4           
225032(036f08) 668382(00a32de) OP_LOCAL  96        
225033(036f09) 668387(00a32e3) OP_CONST  -1073741824
225034(036f0a) 668392(00a32e8) OP_STORE4           
225035(036f0b) 668393(00a32e9) OP_LOCAL  100       
225036(036f0c) 668398(00a32ee) OP_CONST  1065353216
225037(036f0d) 668403(00a32f3) OP_STORE4           
225038(036f0e) 668404(00a32f4) OP_LOCAL  104       
225039(036f0f) 668409(00a32f9) OP_CONST  1073741824
225040(036f10) 668414(00a32fe) OP_STORE4           
225041(036f11) 668415(00a32ff) OP_LOCAL  108       
225042(036f12) 668420(00a3304) OP_CONST  1073741824
225043(036f13) 668425(00a3309) OP_STORE4           
225044(036f14) 668426(00a330a) OP_LOCAL  112       
225045(036f15) 668431(00a330f) OP_CONST  1073741824
225046(036f16) 668436(00a3314) OP_STORE4           
225047(036f17) 668437(00a3315) OP_LOCAL  36        
225048(036f18) 668442(00a331a) OP_ARG    8         
225049(036f19) 668444(00a331c) OP_LOCAL  148       
225050(036f1a) 668449(00a3321) OP_LOCAL  164       
225051(036f1b) 668454(00a3326) OP_LOAD4            
225052(036f1c) 668455(00a3327) OP_STORE4           
225053(036f1d) 668456(00a3328) OP_LOCAL  148       
225054(036f1e) 668461(00a332d) OP_LOAD4            
225055(036f1f) 668462(00a332e) OP_CONST  24        
225056(036f20) 668467(00a3333) OP_ADD              
225057(036f21) 668468(00a3334) OP_ARG    12        
225058(036f22) 668470(00a3336) OP_LOCAL  148       
225059(036f23) 668475(00a333b) OP_LOAD4            
225060(036f24) 668476(00a333c) OP_CONST  436       
225061(036f25) 668481(00a3341) OP_ADD              
225062(036f26) 668482(00a3342) OP_ARG    16        
225063(036f27) 668484(00a3344) OP_LOCAL  148       
225064(036f28) 668489(00a3349) OP_LOAD4            
225065(036f29) 668490(00a334a) OP_CONST  448       
225066(036f2a) 668495(00a334f) OP_ADD              
225067(036f2b) 668496(00a3350) OP_ARG    20        
225068(036f2c) 668498(00a3352) OP_LOCAL  116       
225069(036f2d) 668503(00a3357) OP_ARG    24        
225070(036f2e) 668505(00a3359) OP_CONST  0         
225071(036f2f) 668510(00a335e) OP_ARG    28        
225072(036f30) 668512(00a3360) OP_LOCAL  148       
225073(036f31) 668517(00a3365) OP_LOAD4            
225074(036f32) 668518(00a3366) OP_CONST  588       
225075(036f33) 668523(00a336b) OP_ADD              
225076(036f34) 668524(00a336c) OP_LOAD4            
225077(036f35) 668525(00a336d) OP_ARG    32        
225078(036f36) 668527(00a336f) OP_CONST  -25       
225079(036f37) 668532(00a3374) OP_CALL              ; > trap24
225080(036f38) 668533(00a3375) OP_POP              
225081(036f39) 668534(00a3376) OP_LOCAL  40        
225082(036f3a) 668539(00a337b) OP_LOAD4            
225083(036f3b) 668540(00a337c) OP_CONST  0         
225084(036f3c) 668545(00a3381) OP_NE     225089     ; > func224921+168
225085(036f3d) 668550(00a3386) OP_LOCAL  36        
225086(036f3e) 668555(00a338b) OP_LOAD4            
225087(036f3f) 668556(00a338c) OP_CONST  0         
225088(036f40) 668561(00a3391) OP_EQ     225113     ; > func224921+192
225089(036f41) 668566(00a3396) OP_LOCAL  164       
225090(036f42) 668571(00a339b) OP_LOAD4            
225091(036f43) 668572(00a339c) OP_CONST  24        
225092(036f44) 668577(00a33a1) OP_ADD              
225093(036f45) 668578(00a33a2) OP_LOCAL  116       
225094(036f46) 668583(00a33a7) OP_BLKCPY 12        
225095(036f47) 668588(00a33ac) OP_LOCAL  164       
225096(036f48) 668593(00a33b1) OP_LOAD4            
225097(036f49) 668594(00a33b2) OP_CONST  36        
225098(036f4a) 668599(00a33b7) OP_ADD              
225099(036f4b) 668600(00a33b8) OP_CONST  0         
225100(036f4c) 668605(00a33bd) OP_STORE4           
225101(036f4d) 668606(00a33be) OP_LOCAL  164       
225102(036f4e) 668611(00a33c3) OP_LOAD4            
225103(036f4f) 668612(00a33c4) OP_CONST  40        
225104(036f50) 668617(00a33c9) OP_ADD              
225105(036f51) 668618(00a33ca) OP_CONST  0         
225106(036f52) 668623(00a33cf) OP_STORE4           
225107(036f53) 668624(00a33d0) OP_LOCAL  164       
225108(036f54) 668629(00a33d5) OP_LOAD4            
225109(036f55) 668630(00a33d6) OP_CONST  44        
225110(036f56) 668635(00a33db) OP_ADD              
225111(036f57) 668636(00a33dc) OP_CONST  0         
225112(036f58) 668641(00a33e1) OP_STORE4           
225113(036f59) 668642(00a33e2) OP_LOCAL  152       
225114(036f5a) 668647(00a33e7) OP_LOCAL  164       
225115(036f5b) 668652(00a33ec) OP_LOAD4            
225116(036f5c) 668653(00a33ed) OP_STORE4           
225117(036f5d) 668654(00a33ee) OP_LOCAL  152       
225118(036f5e) 668659(00a33f3) OP_LOAD4            
225119(036f5f) 668660(00a33f4) OP_CONST  488       
225120(036f60) 668665(00a33f9) OP_ADD              
225121(036f61) 668666(00a33fa) OP_LOCAL  152       
225122(036f62) 668671(00a33ff) OP_LOAD4            
225123(036f63) 668672(00a3400) OP_CONST  24        
225124(036f64) 668677(00a3405) OP_ADD              
225125(036f65) 668678(00a3406) OP_BLKCPY 12        
225126(036f66) 668683(00a340b) OP_LOCAL  164       
225127(036f67) 668688(00a3410) OP_LOAD4            
225128(036f68) 668689(00a3411) OP_ARG    8         
225129(036f69) 668691(00a3413) OP_CONST  -31       
225130(036f6a) 668696(00a3418) OP_CALL              ; > trap30
225131(036f6b) 668697(00a3419) OP_POP              
225132(036f6c) 668698(00a341a) OP_PUSH             
225133(036f6d) 668699(00a341b) OP_LEAVE  156        ; END func224921
```

## death-ejection velocity (watchpoint + YAW90 experiment)

QVMREC_WATCH on ps.velocity caught the first non-zero store at
pc 0x2ac50 in func59710 (uses gclient viewangles at +32 and per-axis
constants 1.018/0.95 — spread multipliers — plus scale global 0x2166ca0).
Empirically the ejected drift is (-10.750,-4.750,-2.750) at the mandolin
slope spawn, and rotating viewangles to yaw=90deg (QVMREC_YAW90) leaves
it BIT-IDENTICAL: the ejection is view-independent.  Against the slope
normal (-0.2108,-0.0903,0.9746) it is essentially  n * 51.0
(n.xy*51 = (-10.75,-4.61); z = n.z*51 = 49.7 vs stored -2.75, so the
stored z is post-friction — the first friction pass at 1d3b6 scales
the raw ejection).  Port hypothesis to test natively:
  v0 = death_slope_normal * 51;   then normal PM_Friction+slide rules.
Verified the rest of the death-cam frames are plain pmove (friction
1e839.., gravity 1e97f.., the quarter-quantized store at frame end).

## death-cam model — status after differential fitting (mandolin dmg: 125 -> 54)

Captured raw ejection store (func59710, watchpoint 0x2ac50/0x2ac91/0x2acd2):
  v0_raw = (-10.8251, -4.5932, -2.5949)
Fit: v0 ≈ clipVelocity((0,0,-55), n, OVERCLIP); a D=51 clip against the
port's stored ground normal reproduces the oracle's f37 ps bit-exactly:
  f37 o=(-856.5369,-384.2332,-311.5907) v=(-10.75,-4.75,-2.75)  [identical]
Config that got there (shipped as stage-2a): kill -> pm_type=PM_DEAD +
handler-side clip(d=-51) ejection; the pmove .dead branch (q3 PM_DeadMove
gravity+slide) exists but is gated OFF (dead_gravity_slide=false): the
oracle's first post-kill frames follow the full pipeline more closely.
f38+ the drift grows where the oracle keeps v constant — the residual
54 diffs are (a) the death-cam's exact steady-state rule (constant v
implies slide clips that neither add tangential gravity nor friction;
needs the oracle's exact plane — the death probes trace mask=65537, a
different plane-clip than the standing 33619969 probe) and (b) the
ragdoll part integrator func224921 bone dynamics.
Side fixes kept: flyMove had a mistranslated PM_Friction call (q3
PM_SpectatorMove has none) — removed; pmove now copies pml.ground_trace
plane into State.ground_normal for callers.

## death-cam steady-state experiments (V1 tracemask 65537 = neutral, V2 gravity-when-airborne = worse)

- Setting state.tracemask=65537 at kill (matching the oracle's death-cam
  trace clips) leaves the count at 54 with f37 still bit-exact; it does
  NOT fix the f38+ growth.
- The oracle holds death-cam v constant f37..f41, then ramps
  (-15.75,-7,-4) -> (-26.75,-12.5,-3) starting f42 — the same frame the
  probe reports ground ent 1022 -> 1023 (ledge/airborne).  A .dead move
  of 'gravity only while airborne + slide' OVERSHOT (197: it accumulates
  from f37 because the ejection was handler-timed, and slideMove re-clip
  adds tangential gravity every frame while v is not exactly tangent).
- Leading hypothesis for the true model: the death camera COPIES a corpse
  part's velocity into ps each frame (explains: constant-while-part-
  grounded, ramp at the ledge, and the quantized stores).  That ties the
  remaining cam diffs to the part integrator func224921 — decode the
  parts first, then the cam is expected to fall out for free.
- Shipped state unchanged: pm_type=3 + clip((0,0,-51),ground_normal) at
  kill; mandolin dmg = 54 missing (mostly func224921 part probes + the
  cam's steady frames), zero extras, live scenarios unaffected.

## PART tool: live corpse-part state — the camera IS a part

QVMREC_PART=224921 dumps entityState slots 407..414 on every entry of
the part integrator.  Captured on mandolin dmg death:

  407: o=(-856,-384,-311) v=0                 (head? stays at death spot)
  408: v=(-86.5519, 119.1285, 240.0313)       (huge random throw part)
  409: v=(140.0439, -45.5030, 157.2804)       (huge random throw part)
  410: v=0, m588=100663297, f824 counts 0,3,6 (torso: mask-carrier, tick
       counter increments by 3 per frame — 3 = its trace calls?)
  411: v=(-10.7500,-4.7500,-2.7500) o moves   *** == the death-cam ps
       velocity EXACTLY, constant f37..41.  The camera IS part 411.

func224921 fully decoded (213 instrs): per-frame part think:
  ent->f824++;  if (==1) func224698(ent,0);
  v[2] -= 4.0;                        # dt-baked per-frame gravity
  newpos = o + v;                     # NOT v*dt — v is already per-frame
  trap_Trace(&tr, o, ent->f436, ent->f448, newpos, 0, ent->f588);
  if (tr contents/fraction path) { o = result; v = 0; ent->f488 = o;
                                   func(-31-ish time, ent); }
Notes: velocities are PER-FRAME (o += v directly) — that fixes the
factor-of-20 in all my earlier fits (raw ejection (-10.825,-4.593,-2.595)
is a per-frame step; the ps move delta -0.5375/frame ≈ v/20 seen earlier
was the CAMERA being ps-style integrated by the client think instead).
Part 411's dynamics (constant while grounded at f37-41, ramping when it
leaves the ledge at f42) match 'gravity-when-airborne' — the failed V2
overshot only because the ejection used the wrong plane normal
(standing 33619969 probe vs the part's mask) and because slideMove's
multi-clip loop re-amplifies.  Next: implement 411 with the per-frame
integrator above and its OWN ground probe mask; the huge 408/409 throws
explain the ragdoll relink bursts.

## part-411 mirror shipped (v bit-exact, f37+)

Native now: kill -> pm DEAD, tracemask 65537, eject clip((0,0,-53),n),
death_part_v stored; each think re-syncs ps.velocity to death_part_v
(v.z -= 1 only while ground_entity == ENTITYNUM_NONE).  ps.velocity is
now EXACTLY the oracle's every death frame (-10.75,-4.75,-2.75).
Remaining: position advances 0.799/frame vs oracle 0.5375 (=v/20) —
the port's death-cam move still trips the step-slide commit (its move
trace hits transiently); the oracle's death-cam move trace is a clean
f=1.0 slide with only the two 0.25 probes around it.  Next step: skip
step-slide (PMF_URT_SLIDE path) while pm_type == dead.
D note: with the port's plane normal (-0.2053,-0.0892,0.9746) the
quantization windows fit D=53 (oracle's own plane suggests 55; the
stored 0.25-grid makes them indistinguishable).

## open: death-frame move uses dt ~0.0744 not 0.05 (the ×1.488)

With v now pinned to the exact part vector every frame (pre+post pmove),
the death-cam MOVE trace still ends at o + v*0.0744 (0.7997 = 10.75*
0.0744; ratio identical on all three axes and across frames).  So the
last 55-vs-green delta is a *timing* bug, not a physics one: pml.msec is
~74 on dead-think frames somewhere upstream (suspect the usercmd msec
byte read from a zeroed UserCmd{} interacting with an anti-lag/clamp
branch, or the resync ordering vs pmove's internal msec loop).  Find
where 74 comes from -> mandolin dmg should drop sharply.

## part-411 integrator implemented (gated dead_gravity_slide)

pmove .dead now has the full integrator: groundTrace (65537 mask, full
box) → airborne ? v += clip((0,0,-25), n) → slideMove → re-probe.  With
the flag ON the trajectory matches the oracle to 0.011/frame and v stays
exact; the diff count is HIGHER (197) only because the native slide's
first move trace hits (f=0, needs a clip retry) while the oracle's is a
clean f=1.0 — i.e. our slope plane's last digits differ from theirs and
v is not exactly tangent.  Default stays OFF (55) until the exact plane
match (likely a cm face-selection nuance).  Waterlevel forcing and the
delayed eject are part-mode-only; the shipped fallthrough is unchanged.

## oracle death-frame STRUCTURE (finally fully mapped)

- Death THINK = usercmd, water PCs, two 0.25 ground probes, PCs, SNAP,
  body relink(es@slot0), bot_enable read.  NO move trace in think.
- Death RUN_FRAME = latch prints → movers (199/200/322) → PART SIM:
  trace(408 old→new) LINK408, trace(409) LINK409, box±5 mask=410
  diagonal+down probes, box24 upcast(start=1), LINK410, [410 relinks
  EVERY death frame; 408/409 relink only when their trace moves them],
  then the CAM's own probe+move+probe tail.
- Kill-frame forensics fixed this round: PC between part links 1/2,
  death-think cvar ordering (bot_enable without the EIB pair and no ms;
  the single MS is the runFrame header), pmoveCycle relink doubles as
  the slot-0 link — pending_body_relink machinery removed.
Native still runs the cam's pmove (move included) inside THINK; moving
the move-phase into a runFrame death-block + porting the part sim
(captured ejections 408=(-86.5519,119.1285,240.0313)
409=(140.0439,-45.5030,157.2804), 410 static + probes) is the remaining
work — everything up to oracle logic trap #15761 now matches.

## ragdoll part-sim ported to runFrame (mandolin dmg: 54 -> 33)

- qagame_native: deathRagdollPhase (after movers): 408/409 fly with the
  captured ejections (v.z -= 4/frame, ±15 box, pass=1023, contents 65537,
  relink when moved); 410 torso does its diagonal(42.43,42.43,0)+30-down
  ±5-box casts at contents 100663297 (pass = torso number) + the box24
  4-up start=1 cast + unconditional relink.  deathCameraPhase (after
  g_needpass): probe / full-velocity move / probe at 65537 — the cam
  move no longer happens in THINK (pmove .dead is probes-only now).
- Part origins are INTEGER-truncated copies of the death spot (es grid).
- Known remaining gap #1: corpse entity NUMBERS skew +2/+3 vs oracle
  (native pops its step-body free list 407/408 first; the oracle's free
  list is empty at kill, so it allocates 407..410 fresh).  Root cause is
  the step-body EXPIRY model (native frees two bodies the oracle keeps);
  fixing that realigns LocateGameData counts and ~4 value diffs too.
- Known remaining gap #2: the cam move trace still needs exact-plane
  tangency (unchanged); a couple of part traces hit slightly differently
  at the ledge frames.

## death structure fully ported (dmg: 190 -> 3/1/1/1 missing)

This round's corrections, all from direct stream diffing:
- corpse allocs pop the free list LOWEST-first then high-water (parts land
  on 407..410 exactly as the oracle: value diffs on LINK numbers -> 0)
- limb gravity IS the func224921 constant 4.0/frame; captured spawns are
  5 steps stale (seed z -= 20); limbs FREEZE (v=0, stop emitting) on any
  trace hit — matches oracle's 13/9 link counts
- torso 410: diag + midpoint-down probes fire ONLY on the first death
  frame (single-shot), then only the 4-up box24 start-solid + relink
- sentries stop LOS-sweeping (mask 119/121 traces) while all targets dead
- death-think trap layout: v>0 frames: PC PC PC probe PC move probe PC PC PC
  (lead 3 incl. an extra water-ish read, mid 1, trail 3);
  the still v==0 death frame: PC PC probe probe PC PC PC (no move trace!)
- the camera glide (single-clip, no re-loop, no friction/gravity) lives in
  THINK again; only the ragdoll parts live in runFrame (after movers).
Remaining 3 (mandolin) / 1 (other maps): a late LOCATE(412)+LINK ent 411
+unlink pair — a transient event entity (blood/body-que?) the death path
allocates once, linked with angle sincos and freed later; plus mandolin-
only value drift at the ledge frames (the exact-plane tangency question).

## slip-step body — near-complete (dmg: 0 missing traps on 3/4 maps)

Standing still, grounded, unfrozen for 13+ frames triggers ONE transient
step body (the URT micro-slip footstep event flush): SNAP + LOCATE +
LINK(body) + LINK(0) + angle sincos, emitted from runFrame right after
the cvar latch block (NOT from the think), self-expiring via the regular
TEMP_ENTITY_LIFETIME pending-unlink.  firingrange/abbey now 0 missing /
0 extra / 0 value on dmg; mandolin 1 (its oracle flush lands one frame
later — legsTimer/slope phase); austria value-diff = the known
"3 teams with 96 entities" heap-garbage line.  The remaining "1 order"
per map is the same flush sitting one slot off in the latch/queue
interleave.  All remaining dmg deltas are this single mechanism's phase,
plus the mandolin ledge value drift (exact-plane question).

## dmg residuals — final characterization (all counts+values match)

firingrange/abbey: 0 missing, 0 extra, 0 value; the single "order" hit is
the v==0 (death-frame) think's two CONDITIONAL content reads — mandolin's
oracle emits trail-3 there, firingrange's emits trail-1 (likely a
waterlevel/breath-timer condition; flat spawn vs slope spawn).  A layout
constant cannot satisfy both; needs the actual URT conditional (breath
timer or water-tick parity) — two slots in one frame.
mandolin additionally: its slip body flush fires one frame later in the
oracle than the 13-idle+1750ms gate produces (legsTimer phase differs
with the map's spawn settle velocity — mandolin lands from vz -80.25
settling later).  austria dmg value-diff is the known QVM teams heap bug.
Net: the entire damage/death/ragdoll subsystem now reproduces the oracle
trap-for-trap and value-for-value except (a) that one conditional slot
pair, (b) one frame of slip-phase on one map, (c) the pre-existing
mandolin z-term and the two documented QVM engine artifacts.

## respawn recon (resp scenario) — gated on the round/wave state machine

- gt8 (gun game): the `kill` dispatcher command is IGNORED entirely
  (no corpse, no death stream; player stood at spawn f0..159).
- gt7 (ctf, warmup OR g_warmup=0): suicide kills normally, but NO respawn
  fires through f260+ (13s > respawnDelay 10s; tried attack held, jump
  tap).  The per-player respawnDelay/wave logic evidently keys off the
  round state machine (round start/wave cycling), which a solo,
  never-scored match never advances.  This is the same missing
  subsystem as the native port's "no match state machine" — porting the
  roundtimer/wave cycle is the prerequisite for respawn coverage.
- GOLD BONUS: the death-cam glide ran f37..f260 (220+ frames, z -311 →
  -390) with velocity EXACTLY constant (-26.25,-17,-6.25) for long
  plateaus and clip-caused changes only — powerful confirmation of the
  pure inertial slide model (no friction, gravity only at surface loss,
  quarter-quantized stores) over an order of magnitude more frames than
  the dmg scenario tested.

## round/wave machine recon (round A kickoff)

Entry points pinned:
- cs[1007] = warmup/game-state line, value "5" (= g_warmup seconds)
  written at INIT by func3877 (= G_InitGame: registers cvars, calls the
  level-init chain incl. func2592/func2677/func252933) and REFRESHED
  every frame by func2950 (a generic dirty-configstring loop walking a
  (num,string) list — not the countdown itself).
- stimulus tests (all via resp scenario, mandolin gt7/gt8):
  * g_warmup 0 pre-init: boot logic-identical to warmup-ON (the old
    "no match state machine" boot divergence was URTMAP/stale-oracle
    noise!).  cs still "5" — pre-init seed overwritten by init latch.
  * console `g_warmup 0` after init: no transition.
  * console `timelimit 0.05`: no end-match machinery (timer inert while
    warmup state stuck).
  * vote / kill in gt8: `vote` answers "No vote in progress."; gt8
    ignores `kill`; vote options from strings: kick, g_gear, g_instagib,
    g_maxrounds, g_swaproles, g_nextmap — NO start/roundvote.
  * console g_maxrounds 5: no visible state change (spec command does
    not exist: "Unknown command: spec").
- conclusion: solo warmup never auto-exits in 4.3's ctf as configured
  by vmMain defaults; the countdown tick lives behind a condition (very
  likely requires RoundSetup/level.roundActivate driven by the
  matchMode/round-cycle cvars g_matchMode/g_maxrounds/g_instagib
  combination or a live-server console command sequence).  Next step:
  static walk of func3877 (G_InitGame) round-init tail + find the timer
  consumer of whatever cs[1007] reflects; the resp scenario now has
  QVMREC_RESPECT/QVMREC_NOWARM/QVMREC_TL knobs for further stimulus.

## round-machine recon round 2 (dynamic forensics tooling + leads)

New engine knobs (all merged):
- QVMREC_CSPC=<n> now also prints the SOURCE STRING BUFFER address of the
  cs write (cs[1007] buf = 0x2168ca8 steady-state, 0x21709a8 at init —
  both are STATIC "5" buffers: the warmup cs NEVER changes value).
- QVMREC_CVARGLOB=<name> prints the handle-global address of a cvar at
  registration (g_warmup handle global = 0x20815a8) and every
  INTEGER_VALUE/UPDATE access with caller pc.  Finding: g_warmup is read
  EXACTLY ONCE, from inside a Com_sprintf arg chain (pc 0x1975b) — no
  per-frame cvar polling; the warmup countdown is timer-state driven,
  and the timer (level.warmupTime analogue) is evidently never armed in
  our solo harness → cs stays "5" forever.
- QVMREC_WDIFF=1 (dmg scenario): traces every OP_STORE4 (pc+addr) for
  frames 40 and 41; diffing the two steady-frame write sets isolates the
  live per-frame state globals (interp store-trace hook).
  Findings: 528 addrs written in both steady frames; two structural
  regions repeat per-entity (0x209axxx/0x209caxxx/0x20d0axxx stride
  0x2334 = per-client blocks; 0x20adf60 stride …) plus:
  * 0x215f190-0x215f19c written by pcs 0xb9xx (G_RunFrame head area)
  * 0x2166c14-c44 written by pcs 0x264xx-0x26axx — same function that
    hosts the SetConfigstring refresh loop = strong G_RunFrame signal;
    0x2166ca0 in this block is the float the death-ejection func59710
    reads as 'scale', so this block IS game/level state (likely the
    gameData_t mirror + levelState_t head).
  * 0x2083160-0x2083230: single writer pcs 0x15a40-0x16418, per-frame
    (contains floats like 1700.0/312.0 and packed ints — looks like the
    per-frame command/results staging block).

Sources: official URT43 MOD source is NOT in FrozenSand/ioq3-for-UrbanTerror-4
(engine only) and the cdn source zip is CrowdSec-walled; archive.org offline.
Static + dynamic binary RE remains the path.

Next session entry plan: read the 0x2166c14..c44 field roles by value
watchpoints across a LONG warmup (they must contain a
roundActivate/roundTime/warmupTime triple; look for the field that would
hold level.time+5000 had warmup armed — i.e. watch which field the
init-time sprintf at 0x1975b reads alongside g_warmup).

## round-machine recon round 3 — stimulus log (all negative, recorded so
   nobody repeats them): g_matchMode=0 latched via Cvar_Update handle
   only; addbot/bot_add console = silent no-op in QVM harness (botlib
   needs bot files); userinfo ready\1 + clantag\1 = no effect; the
   ccprint "5"/"4" pair at init is chat-COLORS for the Resawner join
   message, not a countdown (level_time 0 both).
   Remaining hypothesis (needs static walk): the round/warmup start
   gate lives in the G_RunFrame tail (writer pcs 0x15a40–0x16418 →
   0x2083160–0x2083230 staging block, or 0x26xxx refresh area) and
   consumes a level timer that G_InitGame arms only under some
   condition we have not triggered (candidates: numPlaying counts
   gameState not clients; or level.intermission/nextmap latch).

## round-machine recon round 4 — QVMREC_2P scaffolding
* qvmrec resp scenario can now connect a second client (userinfo[1],
  CONNECT svNetId 2 + BEGIN + `team blue` via CLIENT_COMMAND(1)).
  Result: game executes CONNECT(1) (trace ok, 420 frames run) but
  no BlueBot print (srvcmd[1] is not captured by the shim) and cs[1007]
  still "5".  Either the connect is rejected in-game or 2x1-man teams
  are not the gate.  NEXT: capture srvcmd per client + read gameState
  numPlaying/numClients (0x215F1xx block fields) to know ground truth
  after 2P connect.

## round-machine BREAKTHROUGH (same night, round 5) — the rearm loop

levelState_t is at ~0x19B40+ (time mirror 0x19E70 == s_gameState.levelTime;
warmup deadline 0x19CD8; numClients-ish 0x19D68; frame-ish 0x19D74).

Dynamic proof (ctf scenario, mandolin, 460 frames):
  warmup_deadline(0x19CD8) == level.time + 15000 EVERY SAMPLE —
  i.e. the game REARMS the warmup deadline each second while a gate
  condition fails; the deadline therefore never passes and cs[1007]
  (CS_WARMUP) stays "5".  This is q3's per-second warmup block
  (G_RunFrame: on each second boundary, if still not startable, print
  warmup line + push deadline).

Stimulus that did NOT release the gate (verified live):
  * 2nd client fully connected: "BlueBot^7 connected", cs[545] userinfo
    slot written with t\3 (team blue), gentity slot1 inuse=1, gclient
    @0x1a560 spawned with pm_type=PM_NORMAL (alive, playing!).
    Warmup still rearms.  So the gate is NOT connected-clients, NOT
    two-teams-with-players.

Entry for next session (exact): QVMREC_WATCH=0x19cd8,4 → the rearm pc
→ read the enclosing branch condition of that store (single function,
likely the q3 G_RunFrame warmup block: candidates for the real gate:
level.intermissiontime, vote pending, g_autorecord, **client 'ready'
via ps.persistant** (URT rounds: every player must be ready),
or sv_fps/gameState spawn wait).  One branch = done.

Harness notes: scenario block names: boot/shot/live/move/ctf/dmg/resp —
the 'ctf' block is the instrumented playground now (QVMREC_GSDUMP=1
wtrk + slot probes; f<460; QVMREC_2P connects BlueBot there).

## correction after deeper dig (round 6): 0x19CD8 was an inactivity stamp
* g_entities[] is CLIENT-FIRST: clientN gentity = base + 880*N (world at
  MAX_CLIENTS offset!), and gclient_t == &ps (ps at client+0, so
  gclient0 == 0x18CA0 == ps address).
* 0x19CD8 = gclient1(ps2)+692 — the LIVE player's field re-stamped
  level.time+15000 every frame (pc 0x6a426, func147052) = an inactivity/
  timeout keep-alive, NOT the warmup deadline.  Dead player: field 0.
* No code ever writes a respawn deadline for the dead client — in URT
  respawn goes exclusively through G_RoundRespawn() which requires
  roundActive → **the round machine is confirmed the single root
  blocker for respawn/knockback-live/round cycles**.
* func147052 = G_RunFrame's per-client tail (team name lookups
  func276127('Red'/'Blue' via cs), stamps, round bookkeeping) — the
  static walk should start there: find `roundActive` writes (watch
  candidate level fields during the ROUND_BEGIN prints of a REAL
  server trace; we have none in oracle → instead scan func147052 for
  the branch that sets the state field consumed by cs1009/1010/1011
  refresh loop, func53418).

## round-machine recon round 7 — the machine's shape, from the binary's own debug block

- URT 4.3.4 mod SOURCE exists as 4.3.4 source (repo donna30urt/
  Urbanterror-4.3.4-Server-Mod) but g_*.c mod logic is GPL-stripped;
  engine headers confirm base q3 CS_* (CS_WARMUP=5), so URT43's cs
  1007–1011 are URT-extended slots defined in the stripped g_shared.h.
- func88468 (big string builder) formats a state dump with lines:
      RoundTime: %02d:%02d:%02d
      GameTime:  %02d:%02d:%02d
      Half: %s / WarmupPhase: %s / MatchReady: R:%s B:%s / MatchMode: %s
      + CTF stats line (CAP/RET/KFC/STC/PRF)
  ⇒ the machine = WarmupPhase flag + per-team MatchReady + Half +
  MatchMode; round timers from g_RoundTime (cvar, default 3 minutes).
- func2950 refreshes cs1007 from a clamped latch word 0x20806AC-like
  field; `>= 4` gate = the warmup-seconds display (g_warmup min 4).
- Harness: QVMREC_STATUS=1 fires candidate status commands (none hit
  yet); g_RoundTime appears in the cvar set (3, flags=5).

NEXT (highest prior): find the command/handler that reaches func88468
(silent table dispatch — hunt data words == instr idx near command
tables, or find the !chat parser string list), run it mid-warmup to
READ WarmupPhase/MatchReady live; then binary-search the condition that
flips them.  The engine-side `status` never calls the GAME module, so
it is likely a CHAT command (`!something`) parsed by ClientCommand —
grep data for b'!' strings near 'match'/'start'.

## RESPAWN SOLVED (mechanism level) — resp-scenario blocker removed

Oracle ground truth (mandolin dmg, LONG window): after `kill` the player
stays PM_DEAD until levelTime crosses **30000**, then respawns exactly on
the frame where now>deadline (f601 @ t=30.05s, pm 3→0, spawnprotection
field 4164 counts 800ms, cs unchanged, NO extra prints).

Scheduler = func9287 (runs per frame from the ClientThink pump
func219367).  Disassembly decodes verbatim to:

    for each gentity e (client slots):
        cl = e+520;              if (!cl) continue;
        if (e+532 == 0) continue;
        if (cl+468 != 2) continue;              // "dead-and-waiting" state == 2
        if (cl+3740 == 0) continue;             // respawn-request flag
        if (cl+3096 == 1 || cl+3096 == 2) continue;   // (vote/menu?) blockers
        if (cl+3096 != 0) continue;
        if (func33715(levelstate 0x2082f24) != 0) continue;  // state-allowed predicate
        if (levelTime <= cl+4136) continue;     // ★ deadline gate ★
        if (cl.ps.pm_type (cl+4) >= 3) { cl+4324 = 0; }
        func168760(cl)  →  ClientSpawn func175123 (16 field stores, arms
                           cl+4136 = cl+4140 = levelTime at spawn)

Field cl+4136 is NOT a spawn-delay countdown: func207156 (clientThink
tail) computes it as a **level-start timing window** —
`levelTime + (levelTime - g_21610C8 - 1000)` style scratch that reaches
**30000** at level start and freezes — i.e. a **~30 s startup/latency-test
phase during which respawns are blocked game-wide**.  It is independent
of death time (KILLF=8 or 35 both give deadline 30000) and independent
of the warmup state machine (state word never written, respawn still
fires).

⇒ For the native port: respawn = ClientSpawn re-entry once
`t > 30000`, given the small flag set above (dead-state 468=2 armed by
the death path, request 3740 armed on death, 3096==0).  For oracles:
any scenario window must extend past 30.0 s to see respawns.

Harness additions this round: QVMREC_LONG=900f, QVMREC_KILLF=<f>,
QVMREC_CVAR1=name=val console-set knob, QVMREC_GCLIENT full gclient0
dump at f34/37, QVMREC_CALLTRACE=<instr> call-site tracer (interp
last_enter_caller_pc), interp watch covers the exact resp windows via
WDIFF+WA/WB frames; Engine.writeGlobalInt (QVMREC_FORCE_STATE knob).
State word 0x2082F24: values 0..12 (boot=7); `state` console command =
read-only printer (func2592); win-condition evaluator = func9427.

## frame-601 transition spec (t=30.0s, mandolin dmg oracle)

Trigger lands in CLIENT_THINK #601 (player LINKENTITY 34091368 first,
then the flush).  Contents, exact order:
1. Normal dead-client pmove tail (traces/pointcontents/snapvector).
2. LINKENTITY player.
3. **MatchBegin cvar flush** — for every latched cvar (CVAR_UPDATE,
   handle order = descending globals 34089000..35000608, 121 updates):
   if changed-during-warmup → SEND_SERVER_COMMAND(-1,
   `print "Server: <name> changed to <value>`);  a few names print
   `changed for next map.` instead (g_bombPlantTime, g_matchMode,
   g_swaproles, g_instagib, g_hardcore, g_randomorder).
   Interleaved inserts:
   * SET_CONFIGSTRING(1007, "5") right after g_bombPlantTime line
   * WARNING print "…e can be used only in Jump mode" (g_jumpruns)
   * SET_CONFIGSTRING(1009, "0") + WARNING (g_noVest "...only in Jump")
   * SET_CONFIGSTRING(1010, "1") after g_funstuff; WARNING "...Bomb and
     Team Survivor modes" (g_stratTime) after g_randomorder.
   * auth_* block (12 cvars) closes the flush.
4. Corpse-part relink ×3: UNLINK / ENTITIES_IN_BOX(mask 1024) / LINK for
   gentities 34266488, 34267368, 34374728 (= ragdoll limbs + flag?).
5. EVENT snapshot: MEMCPY 1600/1520 (eventState buffer → ps events),
   G_CVAR_SET g_speed..., then ENTITIES_IN_BOX + 47×IN_PVS (broadcast
   build of the respawn snapshot).
cs VALUES are unchanged by the flush (same strings re-set).

Port checklist (native):
[ ] latch all 121 cvars with modcount; at t>=30000 (once) run the flush
    in registration order w/ the special "next map" set + 3 cs writes +
    3 WARNING prints (exact strings/interleave above).
[ ] dead client must arm respawn request; when flush completes and
    t>30000 → ClientSpawn path (existing spawn code reused) w/ part
    relink trio + snapshot as in frames 36-60 kill sequence.
[ ] oracle regen: QVMREC_LONG=1 + NATIVE_LONG=1 sweep (700f dmg window).
Knobs ready: NATIVE_LONG (qvmdiff), QVMREC_LONG 700f aligned.

## long-window diff status (dmg 700f, mandolin)
Native matches the oracle through logic trap #15554 — i.e. the ENTIRE
boot, death, ragdoll, per-frame cvar-flush machinery (the flush runs in
RUN_FRAME every frame in BOTH; earlier "CT flush" reading was a parsing
artifact of block attribution).  First divergence = the transition
frame's extra waterlevel pair: oracle does two additional
G_POINT_CONTENTS probes right after G_GET_USERCMD of CT#601 (the
dead→spawned ClientSpawn pass re-runs pmove which checks waterlevel a
second time before its move traces).

Full respawn port = re-entering the existing spawn machinery at
level_time>30000 during CLIENT_THINK for a dead client:
  ClientSpawn (existing spawnLivePlayer/spawnCompletion paths, with the
  ps field init from the initial spawn spec) + corpse-part unlink×3
  (ragdoll cleanup: gentities seen 34266488/34267368/34374728 = limbs +
  flag, mask-1024 EIB before each LINK) + event memcpy pair +
  snapshot IN_PVS burst + spawnprotection 800ms countdown +
  second pmove tail (that's where the 2 extra POINT_CONTENTS live).
This is one focused session of porting; all specs captured (docs
'frame-601 transition spec' above + oracle file
/tmp/oracles/mandolin_dmg_long.jsonl, regen via
REGEN=1 QVMREC_LONG=1 + NATIVE_LONG=1).

## native respawn port: STATUS (long-window mandolin dmg, 700f)

Implemented (all in qagame_native.zig):
* respawn_due/respawnFlush + func9287 gate `game_clock >= 30000`, where
  the game clock = harness milliseconds = level_time + 50 (it leads the
  G_RunFrame arg mirror by one frame — root cause of three off-by-one
  chases; oracle CT#601 already thinks LIVE).
* flip (in runPmove right after the usercmd read): pm=0, vel=0,
  chosenSpawn +9, yaw re-seed, spawn contents probe, corpse slot
  unlink pending @+100 (fires next RUN = oracle #602 ✓).
* death handler: flying-limb parts expire at death+30000 (oracle #636 ✓).
* RUN burst: spawn-point sweep + userinfo/usercmd + unlink/link pair +
  `scoress … deaths=1 …` (real PERS_DEATHS) + corpse_part[0] relink with
  +450 expiry (oracle #609 ✓).
Result: whole burst matches; RUN#601 residual = step-body pair caused by
WRONG respawn placement; CT#602 +1 probe same root.

REMAINING (next):
1. Respawn placement = oracle RNG draw from the red spawn pool
   (oracle point ~(-1096,-698,-411) — a deep pool entry; native
   rotation picked (-998,-448,-336)). Port Com_Random draw parity for
   PickPlayerSpawnIndex: sequence incl. the 4 death-ejection draws.
2. The pre-existing order divergence at logic #15555 = CT#36 slip-body
   phase (mandolin dmg known item), NOT respawn.
Sweep unchanged (all 60f windows green/known). Long-window check:
NATIVE_LONG=1 + /tmp/oracles/mandolin_dmg_long.jsonl (regen: QVMREC_LONG=1).

## dead-think lead-probe table (mandolin, exact — refines open item #4)

oracle CT#36..42 leads (PC count between USERCMD and first TRACE):
    36:2  37:2  38:3  39:3  40:3  41:3  42:3 …
and mid-stream shape also varies: 37-42 `TRA POI TRA TRA`, 43+ plain
`TRA TRA TRA`, 49-50 grow more TRACEs (ledge glide).  Native currently
reproduces everything except CT#37's second lead probe (the ONE known
mandolin dmg missing trap) — the same family as the abbey/austria
"death-frame conditional content reads" order hits.  Hypothesis
ranking for next session: (a) probes skipped while `pml.ground_h`
unchanged since last frame → CT36 fresh ground (2), CT37 same ground
(2 recompute? no…), (b) read-count follows waterlevel *change* events:
2 when waterlevel stayed 0 since spawn-frame read, 3 when… — measure
the oracle's z on 36/37/38 vs the map water surfaces: unlikely on
mandolin; (c) simplest: `lead = 2 while time_since_death <= 2*50` —
fits 36/37 = 2, 38+ = 3 EXACTLY and map-independent; TEST FIRST on
abbey/austria 60f oracles for their order hits.

## dead-think lead probes: SOLVED (mechanism)
lead = 1 + (ground slope) + (slope && dead_thinks > 2).
All four dmg oracles fit exactly: flat maps constant 1; mandolin
CT#36/37 = 2 (settle), CT#38+ = 3 (camera gliding on the slope).
The `slid`/PMF_URT_SLIDE and v_moving theories were both wrong (dead
clients never carry the slide flag; their ps.velocity stays quantized-
nonzero forever).  State.dead_thinks counts dead thinks per client.
Residual mandolin dmg (1 missing + 1 order) is the pre-existing
RUN#37 body-relink phase item only.

## session end-state (respawn port + dead-think probes)

DONE and verified vs long oracle:
* Respawn subsystem (scheduler gate, CT flip, RUN burst, scoress deaths,
  corpse expiries) — burst matches through trap #16954.
* Slip body on slope = 6th dead-think, spawned IN the think at the
  camera origin (spawnStepBodyAt); flat maps keep the idle≥13 trigger
  (restored after the slope-only refactor).
* Dead-think lead probes: 1 + slope + (slope && dead_thinks>=2) — CT37
  and CT38+ fixed (state: pmove.State.dead_thinks persists via
  clients[].state).
KNOWN remaining (mandolin dmg, 60f):
* mid-probe extra on CT#43-ish (`v_moving` still true natively after the
  camera comes to rest — oracle zeroes ps.velocity at rest; wire the
  zeroing into deathCameraPhase's terminal hit).
* 1 missing G_UNLINKENTITY: slip-body expiry slot.
* 30 value-diffs = previously MASKED by the early order halt: death-cam
  glide step physics (native fraction=0 slide-stops where oracle takes
  0.01-fraction micro-steps downhill, torso probe start offset by the
  resulting drift, ±15 limb traces diverge late) — this is the same
  family as the mandolin ctf z-term item: the landing momentum rescale
  (func118841 block, rescale speed 269.2).  Next physics session should
  start there; both scenarios' residuals share that root.
Flat dmg maps unchanged (0/1/0 with their positional order item — the
two conditional reads are POSITION-swapped between lead/trail on some
frames, counts identical; ntrail-gating experiment disproved: trailing
is uniformly 3, ordering is what moves).

## FINAL sweep state this session: ZERO missing/extra across all 24 scenarios.
Remaining: dmg order-halts (all maps) = death-cam glide rest physics —
oracle zeroes ps.velocity when the corpse camera comes to rest (mid
waterlevel probe switches off, then micro-step slides continue at
fraction~0.01 quanta); native keeps sliding at the raw clipped velocity.
30 mandolin value-diffs are this same drift exposed (previously masked
by an earlier order halt). Root: implement rest-detection + micro-step
slide semantics in deathCameraPhase/CT glide, sharing the landing
momentum model with the ctf z-term item (func118891 rescale, 269.2).

## ejection delay = the camera's missing 2-frame settle (BREAKTHROUGH)
death_eject_frames: 2 (was 1): ps.velocity stays ZERO for the first two
dead thinks; the ejector applies the clipped (0,0,-53) vector at the end
of the second dead think's sync.  Consequences, all confirmed against
the oracles:
  * mandolin CT#36/37: no mid waterlevel probe (v==0) — the order halt
    that survived every earlier model dies;
  * native camera trajectory now matches: mandolin dmg VALUE-DIFF COUNT
    30 → 1 (the drift was born from the camera launching 2 frames early
    and clipping into the slope);
  * sweep: ALL 24 scenarios now 0 missing / 0 extra; every dmg map has
    exactly 1 order item left = CT#38: the oracle's slide does
    gT, mid-probe, glide, CLIP-RETRACEMENT-GLIDE (two move traces while
    sliding) then 3 trail reads; CT#43+ (camera at rest, v zeroed again
    by the blocked second trace) shows single TR and no mid-probe.
    That clip-and-retry loop is the SAME landing-rescale mechanism
    family as the ctf z-term item (func118891) — next session's physics
    target, now with a 1-trap reproduction case in every dmg oracle.

## probe-window experiments, RESULTS LOG (do-not-retry list)
The last dmg order item = the single mid-probe misplacement around
CT#42 (window 5/pre-decrement version: everything else exact, 1 value).
Tried and WORSE: (a) head-of-think ejection with frames=3 — shifts v to
CT#38 pmove, matches CT38-41 but adds probes until CT#43 and re-orbits
the trajectory (32 value-diffs + a phantom mover-unlink pair);
(b) fixed dead_thinks∈[2..6] window — same 2-PC overshoot;
(c) contact-gated (fraction<1) — misses CT#38 entirely;
(d) moved-prev-run-gate — kills flat-map probes.
⇒ the probe is NOT a frame window and NOT raw v≠0; likely a waterlevel
*transition* cache (read emitted when pm waterlevel/ground recompute
would change) or `pml.ground_entity`-derived. Requires the QVM water
machine RE (PM_WaterLevel in func40xxx region), not curve-fitting.
Current committed best kept: 0/0/1order/1value mandolin dmg, 24 scenarios
all 0 missing/0 extra.

## dead-cam probe item — FULL DIAGNOSIS (next-session seed)
The complete oracle law, all pieces proven today:
1. ejection vector = clipVelocity((0,0,-53), gT-normal), RAW value
   (-10.8251,-4.5932,-2.5949) [watchpoint pc 0x2ac50];
2. ps.velocity is re-published RAW from the part at the HEAD of each
   dead think — the per-frame network quantization must NEVER feed the
   pmove input (0.0075-unit error beds the hull: CT#38 f=1 → f=0);
3. probes (mid -7 PC) fire while `v_raw ≠ 0 AND groundTrace fraction <=
   0.05` (CT#38..42: f 0.0000→0.0429; CT#43 f=0.0537 closes);
4. glide step = v*dt (fraction f=1 pure pass while f<=~0.043 blocked —
   the oracle's first steps move -0.54,-0.24,-0.13 with NO clip).
Native status: (1) ok; (2)+(4) fixable via head-assert of the raw
death_part_v (done today but must also stop the CT37-eager glide);
(3) implemented (f-gate) — will latch once trajectory is bit-exact.
Committed configuration (0/0/1order/1value) kept pending that; the
residual -856.53-vs-54 x-step and CT37 timing are the remaining two
sub-mm issues, all in the same 5-frame window.

## death-cam ejection normal — precise open item
Native derives death_part_v from the dead-think groundTrace normal
(-0.20516,-0.08799,0.97465) giving (-10.6056,-4.6065,-2.6501); the
oracle's stored vector (-10.8251,-4.5932,-2.5949) is exactly
clip((0,0,-53), n)·1.0001 with n = (-0.20927,-0.08887,0.97518) —
a ~2% flatter/different face than any trace the dead thinks run.
Suspect source: the plane captured on the DEATH frame (live gT at
kill time, RUN35) or the mask-65537 groundTrace issued during the
kill path itself — port should snapshot ground_normal at kill and use
that for the derivation. Once v is bit-exact, the raw-head-republish
+ fraction<=0.05 probe law (above) should latch; together they likely
zero mandolin dmg AND the parallel residuals on abbey/austria/firingrange.

## DEATH-CAM EJECTION — MECHANISM FULLY SOLVED (session: WPD forensics)
The ejection is NOT clip((0,0,-53),n). Watchpoint + frame dump (new
QVMREC_WPC=<pc> -> interp.watch_pc_dump prints enclosing frame locals,
ps-velocity window and globals at any store pc) proved:

    backoff = DotProduct(v_death, n_ground) * 1.001   // overClip
    eject   = v_death - n_ground * backoff

stored to ps.velocity at pc 0x2ac50/0x2ac91/0x2acd2 (x/y/z), once,
inside the first dead think (func59710 = PM_DEAD path, runs AFTER the
frame's dead-gravity stores at pc 0x294aa).

Corrections to earlier notes (transcription slips):
- stored raw vector = (-10.575107, -4.593228, -2.594948) (not 10.8251);
- overClip factor = 1.001 (not 1.0001);
- the "D=53" empirical fit was coincidental: the true value is the
  death velocity magnitude, mandolin -52.8.

v_death is the player's ACTUAL ps.velocity at the kill, and in the dmg
scenario the player never truly lands: it sinks into the floor at spawn
and keeps a sink velocity that ramps (gravity+friction) to a per-map
plateau: mandolin -52.8, abbey/austria -120.25, firingrange -160.25.
KILLF=50 reproduces identical values => harness-deterministic.
The QVM quantizes ps.velocity AFTER pmove (watch captured -10.5751 ->
-10.75 at pc 0x1d248..), so the ejector always sees the raw vector.

Native gap: the native port's live player is ground-pinned with v=0;
the QVM's sink keeps -26.4-step gravity (pc 0x294aa stores two -26.4 =
one 66ms-dt pmove split) and friction-capped ramps (fir: -26.4,-53,
-66.6,-80.25,-100.25,-120.25,-140.25 terminal-ish). Once native tracks
sink velocity per live frame (dz/dt model with the same friction the
QVM applies while the body is not grounded), plug into the formula
above and the mandolin value-diff AND the f<=0.05 probe law (which
needs the bit-exact trajectory, gate already specced) should latch.

Forensic additions this session (kept): interp.watch_pc_dump via
QVMREC_WPC (frame locals + ps + globals on any store pc), QVMREC_WP
(address watch on any data range).

## sink velocity — how v_death freezes at the per-map plateau
usercmd.serverTime fed by qvmrec is CONSTANT 0, so the QVM only gets a
"new" command on the first frames; its Pmove loop then runs multi-
SUBSTEP integration (gravity stores at pc 0x294aa land as -26.4 units
= g*0.033, i.e. a 33 ms substep, matching q3's Pmove() fixed-substep
loop). Mandolin settles its spawn-sink in two such substeps:
v = -26.4, -52.8 and NOTHING touches ps.velocity afterwards (no further
294aa stores) — the vector the ejector clips on CT36 is that frozen
spawn-settle velocity. Firingrange ramps (26.4, 26.6, 13.6, 13.6, 20,
20, 20 → ~-160.25) = more substeps of a longer initial msec + friction
interleaving; identical with KILLF=50 (deterministic).

Native port plan: (a) first live pmove uses the same substep ladder
(33ms steps while msec remains, friction per grounded state) so the
native sink lands on -52.8/-120.25/-160.25 per map; (b) freeze
ps.velocity for every non-new-cmd frame (skip PM_Gravity/friction
writes, keep the per-frame trace shape native already emits); (c) the
kill path then clips the REAL death vector — already implemented
model from this session's WPD findings (backoff*1.001).

## limb ejection velocities are per-map (RNG) — NOT universal!
fir oracle limb v0 ≈ (10,-147,166) & (-137,+53,145) vs mand captured
(-86.55,119.13,220.03)/(140,-45.5,137.28). The `kill` Gib direction
comes from q3's seeded random() (idRand) — porting the QVM rand()
sequence is REQUIRED to replay limb arcs on non-mandolin maps. This is
the root of abbey/austria dmg `missing` items once halts pass the
first limb landing. (dmg-chain branch carries the new physics; main
line stays at cb5d0fc until limb-RNG lands.)

## GIB LIMB LAW — FULLY CRACKED (xorshift128-style RNG ported)
### The RNG
- State: one u32 global at data 0x5234, init 1337, reseeded by
  func36710(Com_RandomSeeds) with the GAME_INIT arg1 (harness: 999) —
  then a SECOND Com_RandomSeeds(0x87a9) later at init.
- Draw (func36717): x = state; x ^= x<<5; x ^= x<<21; x ^= (unsigned)x>>27;
  state = x; returns x & 32767.  random() = ret/32768.
- Verified: mand z1 = draw#28 (state 0x5f497e3a → r 0.9861 → z 240.02 ✓),
  abbey z1 = draw#8 (0x77bb06a0 ✓). Stream identical across maps — only
  the CONSUMER COUNT before death differs (per-map init work).

### The limb ejection formula (func205330 → func217992 → func217198)
Per limb slot (2 limbs), draws in order [yaw,z],[yaw,z]:
    yaw_arg = (rand() & 32767) % 360            // integer degrees!
    f = AngleVectors(ps.viewangles + (yaw_arg,0,0))   // inline sin/cos
    v = 150 * f                                  // |v.xy| = 150·cos(pitch) = 147.26 ✓
    v[2] += (z_rand − 0.5)·100 + 220             // z_rand∈[0,1): z∈[170,270) minus 150·sin(pitch)
    throw via func217198(gib..., 2000)
- mand: yaw args 81,297; z 240.03,157.28 (all reproduced from draws 27..30)
- abbey/austria: same 6-draw prefix → identical limbs (draws 7,8,9,10);
  firingrange: 20 extra draws at func276586 + 2@func168114 + 2@func249327…
- Limb flight thereafter = ballistic: v.z −= 40 per think, stop-on-hit
  with a POIN(pass −1) at the settled spot (already implemented).

### RNG consumers to wire in the native port (count, not semantics)
calltrace(func36717) census, all before the first frame except gibs:
  func249327-area (connect/team-pick path: calls func36306 TeamCount!)
    mand 20× via func243645@b473d; fir 2× ; abbey/aus 0×
  func276586: fir 20×, mand 1×, abbey ?
  func168114: fir 2×
  func269668, func269027, func210182(×2 sites), func207156(×2 sites): ~1 each
  func205330 (kill): 2× yaw ; func217992 (gib throw): 2× z
PORT PLAN: give qagame_native an rng() with this exact step; call it at
the mirrored sites (team pick during clientConnect, spawn randomizers)
so the state lands where the QVM's does at kill; then compute limb v0
with the formula above instead of the captured-mandolin constants.
Consumer sites to inspect next: func243645 (loops under func249327 —
the InitialSpawn/PickTeam chain), func276586, func168114.

## GIB RNG — validated formula + exact port spec (this session)
Reseed value CONFIRMED CONSTANT 0x87a9 on all four maps (it is a linear
hash of QVM globals at G_InitGame that map-invariantly equals 0x87a9).
So the RNG is fully deterministic: seed 0x87a9, xorshift(<<5,<<21,>>27,
&32767). Per-limb, two draws:
    yaw_deg = (r1 & 32767) % 360
    ang = ps.viewangles; ang[YAW] += yaw_deg
    f   = AngleVectors(ang)
    v   = 150 * f
    v[2]= (220 - 150*sin(vp)) + (r2/32768.0 - 0.5)*100   // vp=view pitch
         == 170 - 150*sin(vp) + r2/32768*100,  (mand sin(vp)=0.1906 → base 141.41)
Draw ORDER at kill: the 4 kill draws are the LAST 4; mand has exactly 25
pre-kill draws (20 = weapon-loadout func243645 ammo-class randomizer,
+ the ctf/init set), verified: advance(0x87a9,25) → yaw1=81,z1≈240.03,
yaw2=297,z2≈157.28 = the captured limb v0. ✓
BLOCKER to byte-exact limbs on non-mand maps: native must consume the
SAME pre-kill RNG draws. The dominant ones are the per-weapon ammo
randomizer (func243645, 20× on mand/fir) and ctf-init set (func276586,
func168114, func269027/269668, func207156×2, func210182×2), all during
spawnEntities — the weapon subsystem is not ported, so the native RNG
state at kill does not yet track. Port that subsystem (weapon spawn
ammo-class draws gated on ent+760/ent+684 fields) and the limb law
above then yields exact arcs for all maps. Until then native keeps the
captured mandolin limb constants (correct only for mand).

## FINAL death-cam velocity source (this session, mandolin dmg #17505 order halt)
ps.velocity (0x18cc0..cc8) watchpoint, frame-stamped: every dead think writes
velocity THREE times, all inside **func41848** (a 638-op routine, 104-byte
frame, at disasm line 41864; it calls func41486/func41768/func39988/func40397):
  - pc 0x1e839 (upd0): friction/clip result   (e.g. -1.80,-3.91,-7.28)
  - pc 0x1e97f (upd1): post-move velocity      (-4.84,-11.56,-19.89) |v|≈23.4
  - pc 0x1e9fd (upd2): post-slide re-clip      (-0.41,-0.92,-1.68)
So the death camera is NOT an inertial `v += 2·t` glide, and it does NOT reset
to 12 when bedded — those are the two bugs in the current `qagame_native`
approximation. It runs the **full q3 friction + gravity + SlideMove pipeline**
(friction caps it to a terminal |v|≈29.7 down a near-constant slope direction,
which is why the oracle |v| ladder 12→17.5→21.3→23.9→26→27.5→28.8→29.7 has a
decaying delta ratio ≈0.69-0.82 and a rising apparent terminal, not a clean
geometric series).

Confirmed NOT float noise: the first divergence (cam move trace idx19, a free
f=1.0 move) already has native |v|=17.441 vs oracle 17.476 (Δ 0.034, from the
under-accumulating `2·t`), and that deficit shifts the next ground-probe
fraction to 0.048 vs 0.057 across the hard 0.05 gate → native resets to 12,
oracle keeps accumulating → trajectory splits (-860.00 vs -860.41).

FIX PATH (dedicated, multi-hour): port func41848's velocity recurrence exactly —
read its friction (which friction/stopspeed cvars it reads via func40397?),
the gravity term, and the SlideMove re-clip ordering — replacing the `v += 2·t`
+ bedded-reset block in pmove.zig (~line 1960). Until then mand/dmg is 2
value-diff + 1 order, and the sloped-map ledge tails (fir/abbey/austria) stay.

## func41848 — reverse-engineered port spec (death-cam move routine)
Read from disasm (638 ops @ line 41864) + a ps.velocity watchpoint
(QVMREC_WP 0x18cc0,12) + globals dump (QVMREC_FRICT).  Per dead think it:
  1. loads ground_normal from globals 0x2166c60/64/68 (= -0.2053,-0.0892,0.9746
     on the mandolin slope — NOT friction consts; the cam clips to this plane).
  2. CORRECTION: the ONLY float constants in func41848 are 1.001 (OVERCLIP)
     and 0.999001 (1/OVERCLIP) — the `PM_SlideMove`/`clipVelocity` factors —
     plus a -60.0 step (gravity-style clip step, cf. the 60-unit torso cast).
     There is NO friction constant. func41848 is a clip/slide routine:
     `v = clip(v + step, ground_normal, OVERCLIP)`, i.e. PM_SlideMove under a
     gravity step, NOT PM_Friction.  The earlier "friction terminal |v|≈29.7"
     read was a MEASUREMENT ARTIFACT — I derived |v| from move-trace *result*
     endpos, which is clipped when fraction<1, so it under-reports the true
     v and fakes a decaying ladder.  The real per-think velocity must come
     from the ps.velocity watchpoint (0x18cc0), not the trace deltas.
  3. adds the gravity/downslope step, SlideMove-clips to ground_normal, writes
     velocity at pc 0x1e97f (post-move) and 0x1e9fd (post-clip re-slide).
Callees: func41486, func41768, func39988, func40397, func40275, func57714
(slide/clip/friction helpers).

PORT: replace the `v += 2·t` + `fraction<=0.05 → reset to 12` block in
pmove.zig's `.dead` arm with the real friction+gravity+slide from func41848.
Must match the exact friction factor branch, the gravity magnitude, and the
re-clip ordering, or the ledge-run fraction still wobbles across the 0.05 gate.
Estimated a focused multi-hour function port (638 ops + helpers); analysis
is complete, implementation is the remaining work.

## GIB LIMB VECTOR — fully decoded, wired, and RNG-exact (this session)
Pre-gib RNG stream now BIT-EXACT vs QVM on all four maps (mand 36d70f9c,
abbey/austria e5e2a668, fir 6fb6fc11) after porting all RNG consumers:
  func3877 G_InitGame +1, func207156 +1, func269027 +1 (CTF flags),
  func269668 +1 (always: flags→own site, no-flags→func268820→func168114),
  func6717 random-spawn-select +1 (func168114 if info_player_deathmatch,
  func276586 fallback otherwise — mand), func276586 +1 per misc_portal_*,
  func_breakable +1 per (health>11 && type<=4 && type!=2).
Limb vector law (qagame_native gibLimbVector, now WIRED at the kill):
  yaw = (draw & 32767) % 360
  v   = 150 * AngleVectors( { 10.986328125, view_yaw, view_roll } + (0,yaw,0) )
  v[2] += (draw2/32768 - 0.5)*100 + 220
  flight_v = v ; flight_v[2] -= 20   (one half-gravity step, matches oracle
                                       first limb trace: mand 240→220,
                                       abb 146.59→126.6)
The pitch 10.9863 = ps.viewangles[0] = short-angle 2000 — URT keeps the
spawn view pitch in a DELTA-angle model, so it persists at death; native
computes viewangles absolutely from cmd (0 in dmg), so the gib supplies the
true value. func217992 reads the angle at client->ps + 152.
Effect on dmg value-diffs: firingrange 20→4, austria 13→7, abbey 8→6,
mandolin 2 (unchanged — no regression). Remaining dmg diffs are the death-cam
slide (func41848) and limb-flight integration (one extra limb trace+link the
oracle emits — abbey/austria "missing"), i.e. slide/clip physics fidelity, not
velocity or RNG.

## Limb-flight "missing" traces — root cause = func224698 integrator fidelity
After wiring the (now RNG-exact) limb velocities, abbey/austria dmg still show
a handful of MISSING limb traces (oracle 14 flight traces, native 10).  The
gap is NOT the velocity (limb1's 9-step arc matches bit-for-bit) — it is that
the oracle's SECOND limb, after a partial hit (first trace f=0.1508), keeps
MOVING: it clips to the hit surface and falls (a 4-trace straight-down chain
at v≈(0,0,-20)), then rests (last f=0.2614).  Native's func224921-analog
hit-path zeroes velocity and stops the limb on ANY fraction<1.

The real integrator is **func224698** (223 ops, called via func224921 24×
per kill = per-part-per-frame): a SUB-STEP loop — it traces the part, and on
fraction!=1 clips velocity to the plane and CONTINUES (slide/fall) rather than
stopping; it also carries gravity (CONST 40.0) and a tumble angle
(π/180, loop bound 360 step 5) — i.e. a spinning limb that slides, not a
point that stops.  Constants seen: 60.0 (step scale), 40.0 (gravity), 30.0,
360.0, 0.017453 (deg2rad).

Why mandolin still matches with the naive stop: its limbs hit a FLOOR head-on
and come to rest in one trace, so stop==clip-here.  A wall/edge graze (abbey/
austria spawn geometry) diverges.  Faithful fix = port func224698's
clip-and-continue + sub-step loop; a naive "clip to plane, keep v" regresses
mandolin (a floor-clipped limb keeps sliding instead of resting).  This is a
dedicated integrator port, distinct from RNG/velocity (both solved) and the
death-cam slide (func41848).

## func41848 death-cam: the velocity law is friction+gravity, NOT a chain (SOLVED mechanism, not yet ported)

Root cause of the residual mand/fir/aus dmg "1 order" + 2-3 value-diffs.

The oracle camera-move ladder (mandolin, box24 hull mask0 clip65537,
|v| = |Δ|/0.05 from the single move trace each dead think), f=1.0 (unclipped)
so |v| is the true ps.velocity:

  bedded on the gentle spawn slope (constant, ~12 plateau):
    12.02, 11.92, 12.02, 12.07, 11.92   <- moves 2-6
  ledge run (ground plane CONSTANT (-0.21,-0.09,0.97) the whole way):
    17.44, 21.32, 23.81, 26.00, 27.61, 28.89, 29.66   <- moves 7-13, terminal ~29.7

Constant plane + a DEcaying per-frame velocity step (−5.0, −3.4, −2.2, −2.0,
−1.4, −1.2, −0.6) = FRICTION (speed-proportional drop), asymptoting to a
slope-dependent terminal. Pure gravity+clip would grow LINEARLY; the decay is
the tell. So func41848 runs the standard pipeline:

  1. PM_Friction with control = |v| (stopspeed effectively 0 for the corpse),
     friction f ≈ 6 (fit c = f·dt ≈ 0.36), scaling all three axes;
  2. velocity[2] -= gravity·dt  (gravity 800 → 40/frame; slope-projected
     gain along the plane G ≈ 15.8/frame at this slope);
  3. PM_SlideMove: trace v·dt, clipVelocity(v, plane, OVERCLIP) on hit,
     re-trace remaining time (the multi-plane loop already in pmoveSingle).

Terminal check: g·sin(θ)·dt = f·dt·|v| ⇒ |v| ≈ 800·0.2285/6 ≈ 30.5 ≈ the
observed 29.7. The gentle initial slope gives the ~12 plateau the same way.

### Current native (wrong but layout-safe)
pmoveSingle `.dead` arm approximates this as a "chain law":
bedded (frac≤0.05) ⇒ v = unit(clip((0,0,-12),n))·12;  clear ⇒ v += 2·t.
The cam_airborne latch (commit 817306f) fixed the wrong re-clamp-to-12. This
reproduces moves 1-7 EXACTLY (12-plateau + first ledge step 17.437) but
over-accumulates from move 8 (native 23.07 vs oracle 21.32) because there is
no friction term.

### Why it was NOT rewritten blindly
The dead-think TRAP LAYOUT (lead/trail pointcontents probe counts) is gated
on `fraction ≤ 0.05` of the ground probe, which depends on velocity. The
chain law currently yields the EXACT oracle layout (mand/fir 0 missing/0
extra, abbey value-clean). A friction+gravity velocity that is not bit-exact
shifts those fractions ⇒ value-diffs become missing/extra traps = regression.
Port it in a dedicated pass: reuse friction() with a stopspeed=0 param +
gravity step + the existing slide loop, then re-verify probe counts on all
four dmg maps before trusting it.

## CORRECTION: func41848 death-cam is NOT the dmg residual — re-localized (this session)

The premise that func41848's velocity law blocked the dmg scenarios was WRONG.
Proof: with the current chain+cam_airborne code the camera produces 0 missing /
0 extra traces on every map — the trap LAYOUT matches exactly. A pure
friction(6)+gravity(800)+clip rewrite (attempted, reverted) does not fix any
map's value-diffs and breaks mandolin (raw gravity digs the camera into the
spawn slope → start_solid → v=0; the chain's slope-parallel 12 avoids it).
The firingrange camera glides at a CONSTANT 20/s for 4 frames (Δ=1.0/frame),
which rules out any friction term on the corpse at all.

What the remaining dmg residuals ACTUALLY are (inspected value by value):
1. func224921 limb integrator sub-step / rest pointcontents — the "1 order"
   halt on ALL four dmg maps (oracle emits …G_TRACE G_LINKENTITY
   G_POINT_CONTENTS… when a limb comes to rest mid-frame; native does one
   trace per part per think and omits/retimes that rest read). Also the
   "1 missing" on abbey + austria. Highest-value next target.
2. Weapon / hitscan shot direction (fir #8595 mask122, aus #10336 mask212,
   box 5): same start, different end direction — aim/spread divergence at the
   pre-death fire. Separate subsystem (dmg scenario fires then dies).
3. Austria team-count print (aus #1984): oracle "3 teams with 96 entities" vs
   native "2 teams" — discrete logic, not physics.
4. Grazing-probe trace-fraction rounding (mand #17229/#17505): identical
   start/end/plane/hit-point, only fraction 0.0570 vs 0.0483 — sub-0.01
   hull-trace plane-intersection math, not velocity.

Net: func41848 is DONE. The dmg order/missing residuals now point at the
func224921 limb sub-step loop (clip-and-re-trace within one think, emitting a
rest pointcontents), NOT the death camera.

## func224698 fully decoded = limb tumble-sweep probe loop (the func224921 integrator's collision core)

func224921 (per-part) → func224698 (this) is a TUMBLE SWEEP, not a single
step. Decoded from bytecode (disasm 224698..224936); trap ids confirmed:
import 103 = TRAP_SIN, import 104 = TRAP_COS, import 24 = TRAP_TRACE.

Float constants (exact):
  0x3c8efa35 = π/180      angle→radians
  0x42700000 = 60.0       coarse probe radius R1
  0x42200000 = 40.0       fine   probe radius R2
  0x41f00000 = 30.0       offset
  0x43b38000 = 359.0      loop bound (degrees)

Loop: local108 = part.tumble (struct field at part+64). Body per iteration:
  angle_rad = (float)counter * (π/180)
  c = COS(angle_rad); s = SIN(angle_rad)
  probeA = origin; probeA[axis] += c*60 ; probeA[other] += s*60     (R=60)
  tr1 = TRAP_TRACE(origin, mins@global29964, maxs@global29976, probeA, ent=origin, mask=origin+588)
  if tr1.fraction == 1.0 (clear):            ; local52==0 && local48==0 && local56==1.0
      probeB = origin; probeB[axis] += c*40 ; ...  (R=40, finer)
      tr2 = TRAP_TRACE(..., probeB, ...)
      if tr2.fraction == 1.0 && !startsolid && !allsolid: -> advance
  on any hit (fraction<1, or startsolid/allsolid): clip velocity, REST,
      store counter→part.tumble (part+64), OP_LEAVE (return early)
  else: counter += 5 ; loop while (float)counter < part.tumble_start + 359

So a limb flying over flat ground emits up to 72 traces (one per 5° of tumble)
until a probe is blocked; the count depends on when the rotating limb extent
first hits geometry. This is exactly why the oracle emits 3 limb traces then a
rest pointcontents (mand #17505: TRACE TRACE TRACE PC PC PC) while native does
1 trace/part/frame and rests too early (TRACE PC TRACE TRACE) → the single
"1 order" halt on all four dmg maps + the "1 missing" on abbey/austria.

## Port recipe (next pass) — do NOT ship blind (regression risk to 0-missing)
Native deathRagdollPhase currently: 1 trapTrace/part/frame + gravity. Replace
the per-part inner step with the func224698 sweep above:
  1. keep a per-part tumble counter (init 0 at gib, carry across frames like
     part+64 does — it is NOT reset each frame);
  2. per frame, run the 5°-step angle loop from the carried counter, probing
     origin + (cos,sin)*60 then *40 with the real mins/maxs/mask,
     emitting a trapTrace per sub-step;
  3. on first block: clip v to the hit plane, set moving=false, emit the
     settling trapPointContents(origin, -1), store the angle, return.
Must re-verify on ALL FOUR dmg maps that the tumble counts and rest placement
land 0 missing / 0 extra (mand/fir currently 0-missing via the 1-trace model —
do not regress them). Get sin/cos axis order and the R60→R40 nesting exactly
from disasm 224698..224936 while implementing.

## func224921 decoded — the tumble sweep is FRAME-COUNTER-GATED (refines the port)

func224921(cn part) per-frame, decoded (disasm 224921..225133):
  part+824 is a per-part frame counter, += 1 each call.
  if (part+824 == 1)  func224698(part)      ; the 5°-step tumble sweep (see
                                            ; above) — FIRST FRAME ONLY, it
                                            ; emits the multiple probe traces
  then (every frame):
     end = origin(part+24) + velocity, with the part's own gravity term
     tr = TRAP_TRACE(origin, mins=part+436, maxs=part+448, end, ent=0,
                     mask=part+588)                              ; trap24 225079
     if tr clear (startsolid==0 && fraction==1):                 ; local40==0 &&
         origin = end   ; zero part+36/+40/+44                    ; local36==0
     store origin into part+488; LINKENTITY(part)                 ; trap30

So the ONLY multi-trace burst is the func224698 tumble sweep on part+824==1.
Everything after is one move-trace + one link per part per frame — which is
what native already emits, hence native is 0 missing / 0 extra on the steady
limb frames across all maps. The lone residual "1 order" (+ abb/aus "1
missing") is the func224698 first-frame tumble trace COUNT for one limb
(oracle 3 sub-traces before rest, native 1) — a first-frame-only correction,
NOT a per-frame integrator rewrite.

=> Safe port shape: add a per-part frame counter; on the part's first processed
   frame, run the func224698 angle sweep (emit a trapTrace per 5° angle, clip+
   rest+pointcontents on first block) INSTEAD OF the single trace; on all later
   frames keep native's current single move-trace path unchanged. Because the
   change is confined to the first frame, verify mand/fir (currently 0-missing)
   don't gain traces and abb/aus gain the missing one.

## Limb clip experiment result (this pass) — clip-continue is CORRECT, do not remove

Tried func224921's literal "advance to endpos, keep velocity (no clip)" rule:
  abbey 1 missing → 4 missing, austria 1 → 6 missing; mand/fir unchanged.
So the clip-to-plane-then-continue (commit 2d637e7) is REQUIRED (limbs grazing
walls need the normal removed or they tunnel/over-advance). The clip stays.

The remaining abbey/aus "1 missing" is NOT the clip rule and NOT func41848 and
NOT a simple rest-threshold: it is a limb-2 TRAJECTORY divergence at the limb's
2nd frame — oracle falls straight down (xy frozen), native's limb-2 forks to a
+y/up arc and over-generates limb traces (19 vs oracle 14). Root is the limb-2
gib-throw velocity/origin being ~1 unit off in x at the fork point, i.e. the
gibLimbVector capture for that part, not the flight integrator. That is a
separate, narrow follow-up (recheck limb-2 ejection vector vs QVMREC_PART);
the integrator itself now matches func224921+func224698 behaviour.

## func224698 first-frame clip: mechanism VALIDATED, but my probe geometry was wrong

Implemented a first-frame func224698 clip (box15/mask1023, 72-step cos/sin ring
at R60, clip v to first block). RESULT (measured): value-diffs IMPROVED on
every map (mand 2→1, fir 3→1, aus 3→2, abb 0→1) — confirming the MECHANISM is
real: on the first frame a limb that grazes geometry has its velocity clipped,
killing the horizontal so it then falls straight down (oracle abbey limb B).
BUT mand regressed 0→8 missing: the ring emits far too many trapTrace calls and
shatters the trap-sequence alignment. Reverted (tree clean, baseline holds).

Correct probe geometry (from the oracle near death_spot, the ONLY box5/mask158
traces): it is NOT a ring. It is a cast-then-drop placement probe:
  #18638  box5 mask158  death_spot -> death_spot+(60,0,0)  f=1.0 (clear)
  #18642  box5 mask158  (ds+60x)   -> (ds+60x)+(0,0,-30)    f=0.66 (hits)
i.e. one 60-unit cast along a fixed axis, then a 30-unit drop from its end.
func224698 uses mins/maxs from globals 29964/29976 (box5) and mask=part+588,
NOT box15/mask1023. The per-angle trace in my sweep was the mistake.

NEXT (narrow, still open): reproduce func224698's ACTUAL 1-2 trace probe
(box5, mask158, 60-cast + 30-down, clip v on the drop's hit) on the limb's
first frame only, then clip. The velocity-clip-on-first-frame payoff (value
-diffs) is proven; getting the trace COUNT/hull/mask exactly right is the last
step so it does not shift the sequence like the ring did.

## abbey/aus residual PINNED to a single frame-1 limb velocity transition

Per-limb chains (oracle abbey): limb1 xyΔ constant (3.46,-6.5) ×9 = inertial
carry (native matches). limb2 xyΔ (0,0) ×4 = pure vertical fall from frame 1.

Exact divergence (frame-2 of the limb that hits a wall on frame 1):
  frame1 both: start=death_spot Δ=(-5.8,4.53,6.33) f=0.1508 PLANE=(1,0,0) (wall)
  frame2 O:    start=(-1999.88,976.68,-6.05) Δ=(0.000,0.000,-1.0)  v=(0,0,-20)  PURE GRAVITY
  frame2 N:    start=(-2000.88,976.68,-6.05) Δ=(0.010,4.540,4.33)  v=(0.2,91,87) STILL CARRIES ARC

So on the frame-1 WALL hit (plane +x, f=0.1508) the oracle reduces the limb to
gravity-only vertical (xy→0); native's clip-continue keeps the wall-tangent
(+y) and the limb arcs → +3 extra traces. func224921 zeroes part+36/40/44 on
the clear-advance branch (225099/225105/225111) — that is the horizontal being
consumed. limb1 is unaffected because its per-frame move is the carry case.

FIX (exact, still open): on a limb's first hit, zero the velocity to the
plane-projected gravity (or replicate func224921's advance-branch velocity
reset for THIS case) so the limb falls straight, NOT clip-and-keep-tangent.
Must be conditioned so limb1's genuine carry (constant xyΔ) is preserved —
that requires per-part velocity instrumentation (QVMREC_PART must scan the
map's actual part slots, not the hardcoded 407..410 which are mandolin-only;
that is why the earlier dump read zeros). This is the last limb-flight gap.

## func224921 hit-response — DEFINITIVELY settled by 4-way empirical A/B (clip-continue wins)

All four hit-response variants implemented + measured on the 4 dmg oracles
(missing/extra traces; mand/fir are stable at 0-missing across all of them):

  variant                         abbey        austria
  ------------------------------------------------------
  clip-to-plane + CONTINUE         1 missing   1 missing   ← committed (2d637e7), BEST
  keep velocity (no clip)          4 missing   6 missing
  zero velocity on hit             3 missing   3 missing   (+fir 2)
  rest on ANY fraction<1           8 missing   10 missing  (the old pre-func224698 bug)

So func224921 limbs DO slide (clip-to-plane, keep moving) through intermediate
grazing hits; they are NOT pure "fly-until-first-contact-then-rest" (that was
the original 8/10-missing bug), and they are NOT zeroed/held. The 3 settling
trapPointContents(-1) (abbey: wall f=0.1508, floors f=0.2614/0.4414) are the
FINAL rests once the clipped velocity collapses, not every hit.

The lone remaining abbey/aus "1 missing" is therefore NOT in func224921's
per-frame hit rule (exhausted). It lives in func224698's FIRST-FRAME tumble
probe (box5/mask158, cast-60 + drop-30, which additionally clips the limb so
its horizontal collapses → the straight-down fall). That is a separate,
first-frame-only sub-port with its own trace geometry, fully spec'd above.
func224921 itself is now correct.

================================================================
OPEN TASK (only remaining dmg-work item): func224698 first-frame
tumble probe — NOT yet ported. Read this before starting.
================================================================

Status: func41848 (death cam) and func224921 (per-frame limb integrator)
are DONE and verified. The ONLY dmg residual is the func224698
first-frame tumble probe. After it lands, mand/abb/fir/aus dmg should
reach 0 missing and the `1 order` halts should clear.

Symptom (dmg differential, all four maps):
  - abbey/austria: `1 missing` limb trap (oracle emits a settling
    trapPointContents(-1) that native never reaches).
  - all four: `1 order` halt at the first limb sub-step, plus 2-3 value
    diffs from the limb-2 trajectory forking.

Exact divergence (abbey limb B): hits a wall on its FIRST frame
(box15 mask1023 trace, plane=(1,0,0), f=0.1508) → oracle then falls
STRAIGHT DOWN (next velocity (0,0,-20), xy frozen). Native's clip-continue
keeps the wall-tangent (+y) and arcs, diverging.

func224698 = a per-part probe run ONLY on the part's first frame
(func224921 gates it on part+824==1). Decoded from bytecode
(disasm func224698 @224698..224936) + oracle traces:
  - imports: 103=TRAP_SIN, 104=TRAP_COS, 24=TRAP_TRACE.
  - constants: pi/180, radius 60.0, radius 40.0, offset 30.0, loop bound 359.
  - hull/mask from the oracle's near-death-spot probes: box5 (±5),
    mask=158, one 60-unit cast then a 30-unit drop from ~2/3 along it.
  - on the first blocked sub-probe it clips the limb velocity (collapses
    horizontal → pure gravity), advances to endpos, stores the tumble
    angle into part+64, and returns early.

ATTEMPTS ALREADY MADE (all reverted — do NOT repeat these exact shapes):
  1. "advance to endpos, keep velocity (no clip)"   → abb 4 / aus 6 missing (worse)
  2. "clip velocity to hit plane, continue"          → CURRENT committed func224921
                                                       behaviour; BEST (abb/aus 1)
  3. "zero velocity on hit"                          → abb 3 / aus 3 / fir 2 (worse)
  4. "rest on any fraction<1"                        → abb 8 / aus 10 (the old bug)
  5. "72-step cos/sin ring sweep (box15/mask1023)
      + clip on first block, first frame"            → improved VALUE (fir 3→1)
                                                       but over-emitted traces,
                                                       regressed mand 0→8 missing.
                                                       Right MECHANISM, wrong
                                                       trace hull/mask/count.

The unsolved bit is the EXACT probe trace geometry so it does NOT shift the
sequence: it is box5/mask158, a cast-60 + drop-30 (NOT a 72-step box15 ring,
NOT a per-frame clip). Get the trace count/hull/mask/direction to match the
oracle 1:1 on frame 1, THEN apply the velocity clip. Verify mand/fir stay at
0 missing (they exercise the clip-continue steady path and must not regress).

Instrumentation available: QVMREC_PART=224921 now scans the whole gentity
heap for live-velocity slots (finds abbey's limb at slot 157, ejection
v=(69.13,-130.01,146.02); raw z 146 − 20 calib = 126 = the trace). Widen it
to dump the part's velocity on the specific first-frame to capture the
exact clip transition.

## The limb z term: one RNG quantum out on the first limb only

Wired a print into `gibLimbVector` behind `BODY_DEBUG=1` (the flag the native path actually
reads — see the note in `tools/qvmdiff/main.zig`), and derived the oracle's velocities from
the first two part traces (`mins = maxs = ±15`, `clip=65537`, `end = o + v·0.05`):

```text
              d1      d2      yaw    v (port)                                   v (oracle)
limb 1     31761   32314      81   (-86.551895, 119.128490, 240.028290)   (-86.552, 119.1284, 240.0312)
limb 2     14697    5199     297   (140.043930, -45.503025, 157.279880)   (140.044, -45.503, 157.280)
```

Solving the recorded law backwards for limb 1 — `v[2] = 150·f[2] + (d2/32768 − 0.5)·100 + 220`
with `150·f[2] = −28.586` from the 10.986° pitch — the oracle's z term is 48.6174 where the
port's is 48.6145, i.e. **its z draw is 32315 to the port's 32314: one higher**, one full
quantum of 100/32768 = 0.00305.  Limb 2 agrees to 1.2e-4, well inside a quantum.

So it is not a yaw problem, not the pitch, and not float order.  Either the game takes one
extra draw before the first limb's z term (and something then re-aligns the stream, which
limb 2's agreement requires — not obviously true), or **the fitted z law is wrong**.  The
second is the better bet, because that law is a fit: `(draw/32768 − 0.5)·100` reproduces the
captures, and q3's actual `crandom()` is `((rand() & 0xffff) − 32768) · (1/32768)` — 16 bits
off the raw state, where this port's `rngDraw()` returns the 15-bit `x & 32767`.  The two
agree often enough to have fitted four maps' worth of captures while being different
functions.

Next step is the read-what-writes-it route, not another fit: `func217992`'s caller stores the
ejection vector, and `func217198` builds the entity; dump the arithmetic feeding that store
from `extracted/disasm/qagame.qvm.txt` and match the draw width and scaling exactly.  What
must be reproduced is small and precisely known now: `v[2] = 240.0312` with `d1 = 31761` for
that kill.

## Instrumentation lesson (again)

I first concluded from a silent `GIB` print that the gib law "is not reached in this scenario".
It is reached twice; the flag I had just wired (`QVMREC_BODYDEBUG`) sat on the QVM branch of the
harness, which the native diff never executes, so the instrument was off.  A silent probe is
not a negative result — establish that the print fires on a path you know runs before believing
its silence.

## Two hypotheses, and the one measurement that decides between them

Trying to pin the z term in the disassembly did not pay off, so the state of the question is
recorded instead of papered over.

Search route taken: functions calling the RNG (`func36717`) number 98; filtering to those that
also mention the law's constants gives five — `func205502`, `func205330`, `func198971`,
`func176672` (each: 1 RNG call, one `CONST 360`) and `func207156` (3 RNG calls, `220`×4, `100`,
`360`).  Reading `func207156` shows why the filter is misleading: its `CONST 220` belongs to
`[+520 field] + 220` store arithmetic and its `CONST 360`/`CONST 100` sit next to a `BAND` and
an `LEI` branch — ordinary game logic, not an ejection vector.  There is no `OP_CONST 360`
anywhere near a `%` of a draw either, so `yaw = draw % 360` is itself likely a fit rather than
what the code does.

Hypotheses for limb 1's z being one quantum high in the game (and limb 2's matching):

1. **Stream misalignment**: the game takes an extra draw before the first limb's z.  Weakness:
   limb 2 agreeing 1.2e-4 requires the streams to re-align afterwards, and nothing obvious
   consumes the surplus.
2. **The law is a fit, not the function**: `(draw/32768 − 0.5)·100` on a 15-bit `x & 32767`,
   where q3's `crandom()` is `((x & 0xffff) − 32768) · (1/32768)` on 16 bits.  The two agree
   often enough to have fitted four maps of captures.  Checking it against the observed number:
   reproducing the oracle's `+48.6174` needs `x & 0xffff = 48697`, which implies
   `x & 0x7fff = 15929` — but the port's draw at that position is `32314`, so a 16-bit law means
   the port and the game are NOT on the same draw.  That makes hypothesis 2 imply
   hypothesis-1-like misalignment, which is a reason to measure rather than to keep deriving.

**The decisive, cheap measurement**: the game's raw draws are not in the trap stream, but the
*number of RNG calls* is observable — record the `dmg` oracle with `QVMREC_PC=1`, `--tally` the
`func36717` call sites across the kill frame, and compare that count against the port's
`rng_draws` at the new `GIB` print (which reports `d1`/`d2` values and, via `rng_draws`, the
port's draw index).  If the game has consumed more draws by the kill than the port, the whole
law question is downstream of a counting difference and no amount of formula tweaking will fix
it.  Until that is done, do not re-fit the constants: the currently fitted law already
reproduces three of four maps' limb velocities to five decimals, which is precisely the
situation where fitting hides a bug.

## Both hypotheses killed: the RNG streams are provably identical

Recorded the `dmg` oracle with `QVMREC_WATCH=21044` — 21044 (0x5234) being the RNG state, read
straight out of `func36717`, which is 61 instructions and worth writing down because it settles
the width question:

```c
int rng(void) { x ^= x << 5; x ^= x << 21; x = (unsigned)x >> 27 ^ ...; return x & 32767; }
```

Three `OP_STORE4`s per draw, so 98 writes to 21044 = a 2-word reseed (state `1337 → 0x3e7 →
0x87a9`) plus **32 draws**. Taking `state & 32767` after each draw's third write gives the
game's draw sequence:

```text
29315, 8934, 32310, 14580, 9832, 27502, 1696, 21178, 1508, 14716, 5886, 18735, 27870, 30493,
5291, 475, 15018, 28644, 4980, 32247, 17173, 8621, 5126, 5338, 3996,
31761, 32314, 14697, 5199,          <-- indices 25..28
7596, 10275, 11334
```

The port's `GIB` print reports limb 1 as `d1=31761 d2=32314` and limb 2 as `d1=14697 d2=5199`.
**Those are the game's values at indices 25, 26, 27, 28 — in order, identical.** So:

* there is no extra draw anywhere before the first limb's z term;
* the port's draw count at the kill already matches the game's;
* the width question is moot: the same 15-bit `& 32767` values feed both sides; and
* `rngDraw()` is a faithful port of `func36717` (shifts 5/21/27 and the 15-bit mask, exactly).

The remaining difference — oracle `v[2] = 240.0312`, port `240.028290` on identical inputs — is
therefore purely arithmetic, in one of exactly two places.

1. **The pitch fed to `AngleVectors`.** The port hardcodes `10.986328125` (the short-angle 2000
   that `ps.viewangles[0]` reaches under URT's delta-angle model). If the game's stored value
   differs by ~1.9e-7 rad, `forward[2] = -sin(pitch)` shifts by ~2.9e-5·... — enough to move
   `150·f[2]` by 0.003, while `f[0] = cp·cy` and `f[1] = cp·sy` change only at second order
   (~1e-8), i.e. **exactly the signature observed**: x and y bit-exact, z off.
2. **The z term's form.** But a pure scale change is ruled out by limb 2: limb 1's term is
   `+48.6145` and limb 2's is `-34.137`, and both oracles sit *above* the port (`+0.0029` and
   `+0.00012`), same sign, different magnitude — a multiplier error would move them in opposite
   directions.

So hypothesis 1 is the leading candidate, and it is measurable the same way this was: watch the
`playerState_t.viewangles[0]` word (the ejection reads it at `client->ps + 152`) through the
kill frame and compare it against the constant the port supplies. Do not touch the z formula
first — the limb-2 sign pattern says it is not the multiplier.

## What the two data points leave room for (nothing that was tried survives)

Inputs are now proven identical (§ above), and the oracle's two limb velocities give two
equations against one formula. Both come from the same law, same pitch, same yaw pipeline, same
150 scale, differing only in the z draw:

```text
limb 1:  d2 = 32314   (d2-16384)·100/32768 = +48.6145    oracle v[2] = 240.0312   port 240.028290   Δ = +0.00291
limb 2:  d2 =  5199   (d2-16384)·100/32768 = -34.1370    oracle v[2] = 157.2800   port 157.279880   Δ = +0.00012 ± 0.0002
```

Eliminated, each by one of those two numbers:

| hypothesis | killed by |
|---|---|
| an extra draw before limb 1's z | draws at indices 25–28 match the port exactly |
| 16-bit `crandom` vs 15-bit `random` | the same 15-bit values appear in the game's own state writes |
| a wrong multiplier or divisor in the z term | limb 1's term is +48.6 and limb 2's is −34.1; a scale error moves them in **opposite** directions, and both deltas are positive |
| a constant offset in the z term | it would move both limbs equally; limb 2 does not move |
| the hardcoded pitch `10.986328125` | also a shared offset: 0.2 short steps predicts Δ = 0.002824, which fits limb 1 and would have to appear on limb 2 too |
| float32 vs float64 rounding | one ulp at 48.6 is 3.8e-6; the observed gap is 2.9e-3, ~760 ulps |
| short-angle quantization of the pitch | one short step would give Δ = 0.0141, five times the observed |

So with identical inputs, identical horizontal output, and one limb off by ~0.003 while the
other is off by ~0.0001, the vertical expression must be **limb-dependent** in a way this fitted
law is not — for instance the z draw feeding two places, or the term being computed from
something that also consumes the previous draw. The fitted law reproduces four maps to five
decimals and is still wrong, which is the whole argument for reading `func217992` rather than
adjusting constants again.

Concrete targets, so the next attempt is checkable without a full diff: given `d2 = 32314` the
function must yield `v[2] = 240.0312`, and given `d2 = 5199` it must yield `157.280`, both with
`forward[2] = -sin(10.986328125°)` and the same `+220`. A candidate formula that misses either
number is wrong regardless of how it scores on the aggregate metric.

**Harness note, fourth occurrence of this exact mistake:** a quick matrix loop that passed
`QVMREC_CHEATS=1` for every scenario reported `wpn 1 missing`. It was not a regression — the
`wpn` oracle is the cheats-*off* recording, so the cheats-enabled port accepted the `give` and
shot at a game that had refused. Re-run with per-scenario env matching gives `wpn 0/0/1/0`.
The matrix in this file's header is measured with matched env.

## Resolved: the divisor is 32767, not 32768 (dmg value diffs 21/16/1/1 → 7/4/0/1)

`func217992`, instructions 218160..218170, is the z term verbatim:

```text
OP_CONST 32767 / OP_BAND / OP_CVIF      (float)(random() & 32767)
OP_CONST 939524352 / OP_MULF            * 3.0518510e-05   == 1.0f / 32767
OP_CONST 1056964608 / OP_SUBF           - 0.5f
OP_CONST 1120403456 / OP_MULF           * 100.0f
OP_CONST 1130102784 / OP_ADDF           + 220.0f
```

The port had `r2 / 32768.0` — the same expression with the wrong divisor. `1.0f/32767` is
3.0518510e-05 against `1.0f/32768`'s 3.0517578e-05, a relative difference of 3e-5 that a fit
cannot see, and the effect scales with the draw itself: `Δv[2] = d·100·(1/32767 − 1/32768)`,
which is +0.00295 at d = 32314 and +0.00048 at d = 5199. Both limbs then land on the oracle:

```text
              port /32768    port /32767    oracle
limb 1        240.02829      240.03130      240.0312
limb 2        157.27988      157.28036      157.2800
```

Measured after the change — `dmg`, missing/extra/order/value:

| map | before | after |
|---|---|---|
| firingrange | 0/0/1/**21** | 0/0/1/**7** |
| mandolin | 0/0/1/**16** | 0/0/1/**4** |
| abbey | 1/0/1/1 | 1/0/1/**0** |
| austria | 1/0/1/1 | 1/0/1/1 |

No other scenario moved (boot/shot/live/move/ctf/fire/wpn/ffa all at their previous values),
`zig build test` green. abbey's remaining `1 missing` is the separate limb-flight integrator
item (`func224698`), not a velocity.

### The elimination table above was wrong, in a way worth keeping

One row read: *"a wrong multiplier or divisor — limb 1's term is +48.6 and limb 2's is −34.1; a
scale error moves them in opposite directions, and both deltas are positive."* That reasoning
killed the correct hypothesis, and the bug survived because of it.

The error is that I differentiated `d·K − 0.5·K + 220` with respect to the wrong factor: the
expression is `(d/32768 − 0.5)·100 + 220`, and changing 32768→32767 perturbs only the `d·K`
term, by `d·100·ΔK` — always **positive**, proportional to `d`, and nothing at all to do with
the sign of `(d − 16384)`. "Both deltas are positive" was therefore the *signature* of the
correct answer, which I read as a refutation of it. When ruling a hypothesis out by
differential reasoning, write the derivative of the actual expression, not of the one the
variable names suggest.

## The residue after the divisor fix is two different things, and only one is a bug

With `dmg` down to 7/4/0/1 value diffs, the remaining diffs are not one phenomenon:

**firingrange (7) and mandolin's #15776 — float fidelity, not a model error.**

```text
oracle: trace (379.08150,651.93230,42.88005)->(379.59510,644.58770,39.19339)   mins=maxs=±15
native: trace (379.08148,651.93240,42.88006)->(379.59506,644.58777,39.19340)
```

Per-axis deltas of 2e-5 to 1e-4 at coordinates of 379…651, i.e. **relative ~3e-7 — one or two
float32 ulps**, and the hit fraction agrees exactly (`f=1.000000` on both sides, six times). Same
signature as the abbey `ffa` coordinate drift: the limb's position accumulates the last bits of a
differently-ordered float expression. Nothing here is a wrong constant, and chasing it means
matching the QVM's arithmetic order in the limb integrator word for word — worth doing only while
already inside that code.

**mandolin (#17228, #17229, #17505) — the death camera's slide direction, and this one is real.**

```text
oracle: trace (-859.46420,-385.50916,-312.31250)->(...,-312.56250)  f=0.056989
native: trace (-859.46246,-385.50780,-312.31418)->(...,-312.56418)  f=0.048284
```

The hull is the player box (`-15,-15,-24 / 15,15,45`, `clip=65537`), the trace is the camera's
0.25-unit descent probe, and the **fraction differs by 0.9%** — orders of magnitude too large for
rounding, and in the same direction across all three samples. The camera's position and its slide
vector are both slightly off (Δ ≈ 1.7e-3 in each axis), so the law that turns the ground plane
into `v = t/|t| · 12` (see the dead-camera block in `pmove.zig`, with the 1.001 overClip) is not
reproducing the game's direction exactly on this slope. That is the live bug in `dmg`, and
mandolin is the only map whose terrain exposes it.

Order of work, therefore: the camera slide law (real, localized, one map), and leave the
1–2 ulp limb drift alone unless something else drags me back into the integrator.

## The airborne camera speed is bounded, but it is NOT a fixed-point relaxation

Measured per-think `|v|` from the oracle's camera hull traces on ut4_mandolin (each think emits
three identical hull traces, so consecutive-equal values were deduplicated; `|v| = |Δorigin|/0.05`):

```text
12.00003 12.00065 12.00077 11.99991 12.00037      ← pinned, downslope law (exactly 12, verified)
17.47558 21.25502 23.87891 26.02450 27.54834 28.80370 29.45367      ← airborne, increments 5.48, 3.78,
                                                                2.15, 1.52, 1.26, 0.65
29.01077 28.68980 28.47554 28.48727 28.45271 28.47727 28.68073 28.81080 28.95817 29.018 29.107
                              ↑ it does not settle monotonically: it dips and comes back
```

Fitting `v' = v + k·(W − v)` over that stretch gives W = 29.455, k = 0.3297 with **rms 0.33 units/s
and a worst step off by 1.09** (≈4%), and the candidate is disqualified by shape, not by tuning:
the measured speed rises to 29.45, falls back to 28.45, and climbs again to 29.11. A single
constant drive cannot turn around; `k=0.30, W=30` (rms similar, max err 1.35) and `k=0.25, W=29`
(max err 2.54) fail the same way. So the drive is a function of something that changes along the
slide — the local ground plane, since the camera is moving across a slope — and a magnitude-only
model is the wrong shape regardless of the constants chosen.

**Therefore no change is committed here.** The port currently does `v += 2·t` per think (unbounded
linear growth, ~5.6/think, reaching 83 by think 59 where the oracle stays near 29), which is wrong
but wrong in a way whose replacement is not yet known. The tempting move — clamp the magnitude at
the observed ~29.5 — is precisely the plateau error this project has hit repeatedly: a fitted bound
sitting on top of a curve that had not finished being measured (it turns around at 29.45 and comes
back), producing fewer value diffs and a physically wrong camera.

Where to read the real law: the death-camera slide is **func41848** (named in the `dmg` notes as
the other surviving item). Read its velocity rebuild rather than its output: the direction swings
~55° across the same window (oracle x from −21 to −17 while y goes −9.5 to −23.5), which already
tells us the vector is recomputed from the plane each think rather than carried and extended — the
same conclusion the rejected "clip after the fact" experiment reached. A per-think recompute whose
magnitude saturates near 29 with a non-monotone tail is a plane-dependent drive, so start from the
plane/normal reads in func41848 and follow what scales them.

Also noted for whoever measures this next: the deduplicated sequence contains three large values
(322.84, 320.00, 318.33) among the ~29 neighbours. They are not camera glide — most likely the
stride-3 grouping of hull traces breaks down where the death frame interleaves extra hull traces,
so a naive per-third difference spans a real frame boundary. Filter them out explicitly rather
than assuming the grouping holds everywhere.
