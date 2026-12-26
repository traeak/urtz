//! Native port of the Quake III / Urban Terror player-movement core (`bg_pmove.c`).
//!
//! B-1 slice 1: the collision-free movement math that every pmove mode shares —
//! vector helpers, `PM_CmdScale`, `PM_Accelerate`, `PM_Friction`,
//! `PM_ClipVelocity` — plus `PM_NoclipMove` as the first complete mode.
//!
//! VERIFIED against the UrT 4.3 cgame bytecode: the movement parameters are
//! inlined as IEEE-754 float immediates (not cvars, not BSS reads).  The
//! friction function (`func40667`) carries stopspeed=100, wateraccelerate=4,
//! friction=6, flightfriction=3, spectatorfriction=5; the accelerate/duck/swim
//! constants (10, 8, 0.25, 0.5) appear as immediates in sibling pmove
//! routines.  All match the GPL ioq3 `bg_pmove.c` defaults, so the values in
//! `Params` below are authoritative for UrT 4.3.

const std = @import("std");

pub const Vec3 = [3]f32;

pub const zero3: Vec3 = .{ 0, 0, 0 };

pub fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

pub fn scale(v: Vec3, s: f32) Vec3 {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}

pub fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

pub fn length(v: Vec3) f32 {
    return @sqrt(dot(v, v));
}

/// Normalizes in place, returning the new length (0 if the vector was degenerate,
/// matching the C `VectorNormalize` which zeroes the vector and returns 0).
pub fn normalize(v: *Vec3) f32 {
    const len = length(v.*);
    if (len > 0) {
        const inv = 1.0 / len;
        v[0] *= inv;
        v[1] *= inv;
        v[2] *= inv;
    } else {
        v.* = zero3;
    }
    return len;
}

// ---------------------------------------------------------------------------
// Movement parameters (GPL ioq3 defaults — see file header caveat).
// ---------------------------------------------------------------------------

pub const Params = struct {
    stopspeed: f32 = 100.0,
    /// Ground acceleration.  ioq3 ships 10 here; URT does not.  Pinned from
    /// the oracle's walk passes on firingrange: with 10 the player covers
    /// 6.09 units in the first grounded pass where the oracle covers 3.34,
    /// and the per-pass increment is 1.22 against the oracle's 1.20.  Since
    /// `move_n = move_{n-1} + (accel*dt*wishspeed - friction_drop)*dt` with
    /// the friction drop measured at 30.19 (stopspeed 100, friction 6,
    /// dt 0.05), the oracle's numbers solve to accel ~= 4.96.  5.0 lands
    /// the first pass at 3.36 against 3.34 and is the round value; the
    /// residual is under 1% and shows up in the lateral component, not the
    /// along-track one.
    accelerate: f32 = 5.0,
    air_accelerate: f32 = 1.0,
    water_accelerate: f32 = 4.0,
    fly_accelerate: f32 = 8.0,
    friction: f32 = 4.0,
    /// Friction applied on the ground while PMF_URT_SLIDE (bit 12) is set.
    /// The oracle sets that bit at jump (f28) and keeps it while the jump
    /// arc runs; landing frames on mandolin/ctf accelerate noticeably more
    /// than plain pm_frict allows, so the ground-drop uses this value
    /// instead (0 means "same as friction", i.e. disabled).
    slide_friction: f32 = 0,
    /// Ground PM_Accelerate value while PMF_URT_SLIDE is set (0 = default).
    slide_accel: f32 = 0,
    water_friction: f32 = 1.0,
    flight_friction: f32 = 3.0,
    spectator_friction: f32 = 5.0,
    duck_scale: f32 = 0.25,
    swim_scale: f32 = 0.5,
    /// pm_time assigned when a waterjump launches.  The game layer sets this
    /// from the held weapon's modifier (Q3-lineage: 500 strong for
    /// launchers/grenades, 2000 otherwise).
    waterjump_time: i32 = 2000,
    /// The first pmove after a spawn takes a different probe shape than the
    /// steady-state ones: the second `groundTrace + slide(g=1)` pair is
    /// replaced by a single 64-unit drop straight down from the origin
    /// (`func46527`, trace site `0x217e8`).  Seven traces instead of eight.
    spawn_shape: bool = false,
};

/// Mirrors the subset of `playerState_t` the core math touches.  The real port
/// will read/write the engine's PlayerState (src/net/msg.zig); kept minimal here
/// so the math is testable in isolation.
pub const State = struct {
    /// Number of PM_DEAD thinks executed (URT corpses glide after a
    /// two-frame settle; the oracle's lead probe count follows it).
    dead_thinks: u8 = 0,
    /// Set by any camera glide (CT or RUN phase) whose move trace was
    /// blocked (fraction < 1); gates the next dead think's mid-height
    /// content read.
    dead_contact_last: bool = false,
    /// Latched once the death camera leaves its bedded settle and starts
    /// accumulating velocity down a ledge.  func41848 never re-pins the
    /// camera to the 12 downslope clamp after it has gone airborne — it
    /// keeps integrating gravity+slide.  Reset at kill (with dead_thinks).
    cam_airborne: bool = false,
    velocity: Vec3 = zero3,
    origin: Vec3 = zero3,
    speed: f32 = 320.0,
    gravity: f32 = 800.0,
    pm_flags: i32 = 0,
    pm_type: i32 = 0, // PmType.normal
    waterlevel: i32 = 0,
    watertype: i32 = 0,
    /// Last groundTrace plane normal (for callers such as the death
    /// ejection model).  Updated by pmoveSingle after each groundTrace.
    ground_normal: Vec3 = .{ 0, 0, 1 },
    viewheight: i32 = 26, // DEFAULT_VIEWHEIGHT
    legs_timer: i32 = 0,
    torso_timer: i32 = 0,
    invulnerability: bool = false,
    invul_expand: bool = false,
    ground_entity: i32 = 1023, // ENTITYNUM_NONE == 1023 in q_shared.h
    /// Latched the first time the player actually touches ground.  URT picks its
    /// step-slide probe shape off this, not off "is this the spawn frame": the
    /// initial fall from spawn probes with a 64-unit drop (`func46527`, trace
    /// site `0x217e8`) because the spawn height is unknown, but every airborne
    /// think *after* the player has once stood on something probes with the
    /// thin 8-unit hull (`func56639`) instead.  Verified on the real-collision
    /// oracle: thinks 2/23/24/25 (never grounded) -> DOWN64, thinks 30+ (post
    /// jump) -> THIN, even while falling at vz = -170.
    been_grounded: bool = false,
    /// The horizontal wall normal of the most recent solid probe that clipped
    /// (`func54981` site3 / `0x27a1b`).  URT stores this in `playerState+96/
    /// +100` and reuses it as the sweep direction of the airborne upper-body
    /// stuck-check (`func42838`, the `mins[2]=10` probe): the check sweeps the
    /// raised hull *into* the wall the player is pressed against, `end =
    /// origin - 5*normal`.  Zero when no wall has been hit.
    last_wall_normal: Vec3 = zero3,
    /// Set on the think where the URT wall-jump boost actually fired
    /// (`checkJump` succeeded while `wall_jump` was true).  The game module
    /// reads this to re-link the mover the player pushed off of.
    wall_jumped: bool = false,
    // collision box + trace params (pmove_t fields the slide-move reads)
    mins: Vec3 = .{ -16, -16, -24 },
    maxs: Vec3 = .{ 16, 16, 32 },
    tracemask: i32 = URT_SOLID_MASK,
    client_num: i32 = 0,
    pm_time: i32 = 0,
    // cosmetic: animation + event ring
    bob_cycle: i32 = 0,
    legs_anim: i32 = 0,
    torso_anim: i32 = 0,
    events: [MAX_PS_EVENTS]i32 = .{ 0, 0 },
    event_parms: [MAX_PS_EVENTS]i32 = .{ 0, 0 },
    event_sequence: i32 = 0,
    xyspeed: f32 = 0,
    no_footsteps: bool = false,
    /// Held weapon, a `WP_*` tag from the extracted item table (1 = knife).
    weapon: i32 = 1,
};

/// Mirrors `pml_t` (the per-frame movement locals).
pub const Frame = struct {
    frametime: f32,
    cmd: Cmd,
};

/// Mirrors the movement-relevant fields of `usercmd_t`.
pub const Cmd = struct {
    forwardmove: i8 = 0,
    rightmove: i8 = 0,
    upmove: i8 = 0,
};

// ---------------------------------------------------------------------------
// PM_ClipVelocity  (bg_pmove.c:144)
// ---------------------------------------------------------------------------

/// Removes the component of `in` along `normal`, scaled by `overbounce`.
pub fn clipVelocity(in_v: Vec3, normal: Vec3, overbounce: f32) Vec3 {
    var backoff = dot(in_v, normal);
    if (backoff < 0) {
        backoff *= overbounce;
    } else {
        backoff /= overbounce;
    }
    var out: Vec3 = undefined;
    for (0..3) |i| {
        const change = normal[i] * backoff;
        out[i] = in_v[i] - change;
    }
    return out;
}

// ---------------------------------------------------------------------------
// PM_Accelerate  (bg_pmove.c:239, the q2-style branch)
// ---------------------------------------------------------------------------

/// Adds user-intended acceleration toward `wishdir` at `wishspeed`.
pub fn accelerate(state: *State, wishdir: Vec3, wishspeed: f32, accel: f32, frametime: f32) void {
    const currentspeed = dot(state.velocity, wishdir);
    const addspeed = wishspeed - currentspeed;
    if (addspeed <= 0) return;
    var accelspeed = accel * frametime * wishspeed;
    if (accelspeed > addspeed) accelspeed = addspeed;
    for (0..3) |i| {
        state.velocity[i] += accelspeed * wishdir[i];
    }
}

// ---------------------------------------------------------------------------
// PM_CmdScale  (bg_pmove.c:289)
// ---------------------------------------------------------------------------

/// Scale factor so axial -127..127 inputs don't distort diagonal speed.
pub fn cmdScale(cmd: Cmd, ps_speed: f32) f32 {
    const af = @abs(@as(i32, cmd.forwardmove));
    const ar = @abs(@as(i32, cmd.rightmove));
    const au = @abs(@as(i32, cmd.upmove));
    var max = af;
    if (ar > max) max = ar;
    if (au > max) max = au;
    if (max == 0) return 0;
    const f: f32 = @floatFromInt(af);
    const r: f32 = @floatFromInt(ar);
    const u: f32 = @floatFromInt(au);
    const total = @sqrt(f * f + r * r + u * u);
    const m: f32 = @floatFromInt(max);
    return ps_speed * m / (127.0 * total);
}

// ---------------------------------------------------------------------------
// PM_Friction  (bg_pmove.c:171) — ground + water + flight + spectator
// ---------------------------------------------------------------------------

/// `walking` and `slick`/`knockback` gate ground friction exactly as the C does.
pub fn friction(state: *State, p: Params, frametime: f32, walking: bool, slick: bool, has_knockback: bool, flight_powerup: bool) void {
    var vec = state.velocity;
    if (walking) vec[2] = 0; // ignore slope movement

    const speed = length(vec);
    if (speed < 1) {
        state.velocity[0] = 0;
        state.velocity[1] = 0; // allow sinking underwater
        return;
    }

    var drop: f32 = 0;

    // ground friction
    if (state.waterlevel <= 1) {
        if (walking and !slick and !has_knockback) {
            const control = if (speed < p.stopspeed) p.stopspeed else speed;
            const frict = if (state.pm_flags & PMF_URT_SLIDE != 0 and p.slide_friction > 0)
                p.slide_friction
            else
                p.friction;
            drop += control * frict * frametime;
        }
    }

    // water friction even if just wading
    if (state.waterlevel > 0) {
        drop += speed * p.water_friction * @as(f32, @floatFromInt(state.waterlevel)) * frametime;
    }

    // flying friction
    if (flight_powerup) {
        drop += speed * p.flight_friction * frametime;
    }

    const newspeed = @max(speed - drop, 0) / speed;
    for (0..3) |i| state.velocity[i] *= newspeed;
}

// ---------------------------------------------------------------------------
// PM_NoclipMove  (bg_pmove.c:841) — first complete collision-free mode
// ---------------------------------------------------------------------------

/// The noclip movement mode: friction, accelerate, then integrate position.
/// No trace / collision.  `pml.forward`/`pml.right` are the view basis vectors.
pub fn noclipMove(state: *State, cmd: Cmd, p: Params, frametime: f32, forward: Vec3, right: Vec3) void {
    // friction (extra 1.5x, as in the C)
    var pp = p;
    pp.friction = p.friction * 1.5;
    const speed = length(state.velocity);
    if (speed < 1) {
        state.velocity = zero3;
    } else {
        var drop: f32 = 0;
        const control = if (speed < pp.stopspeed) pp.stopspeed else speed;
        drop += control * pp.friction * frametime;
        const newspeed = @max(speed - drop, 0) / speed;
        for (0..3) |i| state.velocity[i] *= newspeed;
    }

    // accelerate
    const scale_f = cmdScale(cmd, state.speed);
    const fmove: f32 = @floatFromInt(cmd.forwardmove);
    const smove: f32 = @floatFromInt(cmd.rightmove);
    var wishvel = add(scale(forward, fmove), scale(right, smove));
    wishvel[2] += @as(f32, @floatFromInt(cmd.upmove));

    var wishdir = wishvel;
    const wishspeed = normalize(&wishdir) * scale_f;

    accelerate(state, wishdir, wishspeed, p.accelerate, frametime);

    // move
    state.origin = add(state.origin, scale(state.velocity, frametime));
}

// ---------------------------------------------------------------------------
// Jump + air movement  (bg_pmove.c: PM_CheckJump:358, PM_AirMove:600)
// ---------------------------------------------------------------------------

/// `JUMP_VELOCITY` (bg_local.h:29) — verified: float 270.0 appears as an
/// OP_CONST immediate in the cgame jump code.
pub const JUMP_VELOCITY: f32 = 270.0;

/// URT pm_flags bit 12.  The oracle sets it (together with PMF_TIME_LAND
/// and a one-frame 0x2000 animation bit) on every jump, on all four
/// maps' ctf scenarios, and keeps it while the arc runs; the ground
/// friction on the frames after such a jump lands follows
/// `Params.slide_friction`, not pm_frict.
/// pm_flags bit 12 — armed by a jump and left set for the rest of the run.
///
/// NAME CAVEAT, applies to both bits below: code/game/bg_public.h:147-161
/// documents 2048 as `PMF_GRAPPLE_PULL` and 4096 as `PMF_FOLLOW`, which is what
/// a reader looks up first, and it is no help -- URT's pmove sets these bits
/// while a player slides/rides a wall, and the oracle even shows 0x2000
/// (= `PMF_SCOREBOARD`) on a frame where a player is mid-jump on ut4_mandolin.
/// URT's bg_pmove.c is not in this tree (only the QVM and the engine sources
/// are), so these two names are behavioural -- they describe what the recorded
/// oracle does on the frames in question -- and are NOT a claim that URT calls
/// them slide/wall flags in its source.
pub const PMF_URT_SLIDE: i32 = 0x1000;
/// URT pm_flags bit 11.  The oracle sets it on any frame whose slide clips a
/// horizontal wall (`func57714` writes 0x800 at code offset 0x29a19) and keeps
/// it across the frames that carry the wall contact -- on the firingrange `ffa`
/// run it appears on the airborne wall-impact frame, survives the landing frame
///, and is cleared by the first ground frame that acts on it:
///
/// ```text
///  f40 (-0.25,44.00,-250.0)  0x1820   hits the wall, airborne
///  f41 (-0.25,48.25,   0.25)  0x1820   lands
///  f42 ( 40.25,46.50,   0.00)  0x1020   ground frame: swept + cleared
/// ```
///
/// The port captured the wall normal (`State.last_wall_normal`) but never set
/// the flag, so nothing downstream could condition on it.  While it is set the
/// oracle's ground acceleration is the ordinary solved URT value (~5.0, see
/// `Params.accelerate`) rather than the post-jump slide value, and the raised
/// hull gets swept into that wall even on a walking frame.
pub const PMF_URT_WALL: i32 = 0x800;
/// `OVERCLIP` (bg_local.h:34) — verified: float 1.001 appears 13x in cgame.
pub const OVERCLIP: f32 = 1.001;

/// `PMF_*` flags (bg_public.h) relevant to jump/air state.
pub const PMF = struct {
    pub const JUMP_HELD: i32 = 2;
    pub const BACKWARDS_JUMP: i32 = 8;
    pub const BACKWARDS_RUN: i32 = 16;
    pub const RESPAWNED: i32 = 512;
};

/// The `upmove` threshold below which the jump button is not considered held.
pub const UPMOVE_JUMP_THRESHOLD: i8 = 10;

/// URT wall-jump launch speed along the wall normal (func41486 0xa2e9 writes
/// `velocity = normal * 200.0` on the wall-jump branch).
pub const WALL_JUMP_BOOST: f32 = 200.0;

/// Mirrors `PM_CheckJump` (bg_pmove.c:358).  Returns true if a jump was
/// initiated this frame (and mutates `state` accordingly).  Animation/event
/// side effects (LEGS_JUMP, EV_JUMP) are reported via the return flags rather
/// than pushed into the VM event queue here.
pub fn checkJump(state: *State, cmd: *Cmd) JumpResult {
    if (debug_dump) {
        std.debug.print("JUMP? upmove={d} pm_flags=0x{x} gentity={d} respawned={d} held={d}\n", .{
            cmd.upmove,
            state.pm_flags,
            state.ground_entity,
            @intFromBool(state.pm_flags & PMF.RESPAWNED != 0),
            @intFromBool(state.pm_flags & PMF.JUMP_HELD != 0),
        });
    }
    if (state.pm_flags & PMF.RESPAWNED != 0) return .no; // wait for buttons up
    if (cmd.upmove < UPMOVE_JUMP_THRESHOLD) {
        // Release clears the edge latch.  Without this the player can never
        // jump a second time: the oracle's pm_flags at the abbey wall-slide
        // think is 0x1820 (JUMP_HELD clear) while the native's is 0x22
        // (JUMP_HELD stuck on from the first jump), which silently
        // suppresses every later jump press.
        state.pm_flags &= ~PMF.JUMP_HELD;
        return .no;
    }
    if (state.pm_flags & PMF.JUMP_HELD != 0) {
        cmd.upmove = 0; // clear so cmdScale doesn't lower run speed
        if (debug_dump) std.debug.print("JUMP HELD (suppressed)\n", .{});
        return .held;
    }
    if (debug_dump) std.debug.print("JUMP FIRE\n", .{});
    state.pm_flags |= PMF.JUMP_HELD;
    state.ground_entity = ENTITYNUM_NONE; // leave the ground (ioq3 PM_Jump)
    state.velocity[2] = JUMP_VELOCITY;
    state.pm_flags |= PMF_URT_SLIDE;
    addEvent(state, Event.jump);
    const backwards = cmd.forwardmove < 0;
    if (backwards) {
        forceLegsAnim(state, LegsAnim.jumpb);
        state.pm_flags |= PMF.BACKWARDS_JUMP;
    } else {
        forceLegsAnim(state, LegsAnim.jump);
        state.pm_flags &= ~PMF.BACKWARDS_JUMP;
    }
    return .{ .jumped = .{ .backwards = backwards } };
}

pub const JumpStatus = enum { no, held, jumped };
pub const JumpResult = union(JumpStatus) {
    no: void,
    held: void,
    jumped: struct { backwards: bool },
};

/// Trace callback: fills `plane_normal` and `fraction` for a swept box.  The
/// real implementation wires to `CM_BoxTrace` (slice 4); tests pass a
/// no-collision stub.
pub const TraceFn = *const fn (
    results: *TraceResult,
    start: Vec3,
    mins: Vec3,
    maxs: Vec3,
    end: Vec3,
    pass_entity: i32,
    content_mask: i32,
) void;

pub const TraceResult = struct {
    fraction: f32 = 1.0,
    endpos: Vec3 = zero3,
    plane_normal: Vec3 = .{ 0, 0, 1 },
    surface_flags: i32 = 0,
    entity: i32 = 1023, // ENTITYNUM_NONE
    allsolid: bool = false,
    start_solid: bool = false,
};

/// Mirrors the velocity computation of `PM_AirMove` (bg_pmove.c:600).
/// `ground_plane`/`ground_normal` model the steep-plane slide; `trace` is used
/// by the step-slide (collision) which is applied when non-null.  With a
/// no-collision trace this reduces to the pure air acceleration + clip.
pub fn airMove(
    state: *State,
    cmd: Cmd,
    p: Params,
    frametime: f32,
    forward_in: Vec3,
    right_in: Vec3,
    ground_plane: bool,
    ground_normal: Vec3,
    trace: ?TraceFn,
    /// The oracle's jump-from-ground think emits four traces only:
    /// `GND VEL GND slide(g=1)`.  The pre-move probes (`slide(g=1)`,
    /// `slide(g=0)` x2, `thin`) and the never-grounded `DOWN64` all belong
    /// to ordinary airborne thinks, not to the frame that leaves the ground.
    /// The jump branch of `PM_WalkMove` slides directly, so callers that got
    /// here via a jump pass `probes = false`.
    probes: bool,
    /// URT wall-jump: when the player is airborne against a wall and presses
    /// jump, the oracle runs the full probe sequence with the *pre-jump*
    /// velocity (so the `vz<0` stuck-check gate still fires), then launches
    /// with `velocity = normal * 200` on top of the jump, then commits the
    /// slide.  Callers pass true when `last_wall_normal` is set.
    wall_jump: bool,
) void {
    // PM_Friction (air: waterlevel 0, not walking -> only the speed<1 cutoff)
    friction(state, p, frametime, false, false, false, false);

    const scale_f = cmdScale(cmd, state.speed);

    // project moves down to the flat plane
    var fwd = forward_in;
    var right = right_in;
    fwd[2] = 0;
    right[2] = 0;
    _ = normalize(&fwd);
    _ = normalize(&right);

    const fmove: f32 = @floatFromInt(cmd.forwardmove);
    const smove: f32 = @floatFromInt(cmd.rightmove);
    var wishvel = add(scale(fwd, fmove), scale(right, smove));
    wishvel[2] = 0;

    var wishdir = wishvel;
    const wishspeed = normalize(&wishdir) * scale_f;

    // not on ground, so little effect on velocity
    accelerate(state, wishdir, wishspeed, p.air_accelerate, frametime);

    if (debug_dump) {
        std.debug.print("AIR wish=({d:.2},{d:.2}) spd={d:.2} accel={d:.2} -> v=({d:.2},{d:.2},{d:.2})\n", .{
            wishdir[0],        wishdir[1],        wishspeed,         p.air_accelerate,
            state.velocity[0], state.velocity[1], state.velocity[2],
        });
        std.debug.print("YAW fwd=({d:.6},{d:.6}) right=({d:.6},{d:.6}) fmove={d:.1} smove={d:.1} wishdir=({d:.6},{d:.6})\n", .{
            fwd[0], fwd[1], right[0], right[1], fmove, smove, wishdir[0], wishdir[1],
        });
    }

    // slide along a steep ground plane even without a groundentity
    if (ground_plane) {
        state.velocity = clipVelocity(state.velocity, ground_normal, OVERCLIP);
    }

    // URT's step-slide probes sweep along the *view* direction, not the
    // wish direction.  The bytecode reads the horizontal view vector out of
    // the globals at 0x2166c14/0x2166c18 with z forced to 0, so a player
    // looking 21 degrees off +x probes 21 degrees even while strafing.
    if (step_probe_dbg) std.debug.print("FWDIN ({x},{x},{x})\n", .{
        @as(u32, @bitCast(forward_in[0])), @as(u32, @bitCast(forward_in[1])), @as(u32, @bitCast(forward_in[2])),
    });
    var view_dir: Vec3 = .{ forward_in[0], forward_in[1], 0 };
    _ = normalize(&view_dir);

    // PM_StepSlideMove (collision) — applied when a trace callback is wired.
    if (trace) |tf| {
        // URT's step-slide shape, per the decoded bytecode.  The oracle's
        // trace #1 is PM_GroundTrace itself, fired by pmoveSingle before we
        // get here, so this block starts at the gravity=1 probe:
        //
        //   2 slide(g=1)  3 [never-grounded] DOWN64  4-5 slide(g=0)  6 thin  7 sweep
        //
        // The matching `GND slide [DOWN64]` tail is emitted by pmoveSingle
        // after the move, for spawn and steady state alike.
        //
        // DOWN64 and THIN are mutually exclusive and the choice is the
        // been_grounded latch, NOT the spawn-completion flag: the oracle keeps
        // the long-drop shape for every airborne think until the player has
        // touched ground at least once.
        const down64 = probes and (p.spawn_shape or !state.been_grounded);
        if (probes) stepSlideMoveURT(state, tf, view_dir, 1);
        if (down64) longDownTraceURT(state, tf);
        if (probes) stepSlideMoveURT(state, tf, view_dir, 0);
        // The never-grounded pass has no thin probe: the oracle's shape is
        // `GND slide DOWN64 TRIG SOLID VEL ...` with no THIN, so emitting it
        // here puts the native a trace ahead of the oracle for the rest of
        // the run.
        if (probes and !down64) thinProbeURT(state, tf, view_dir);
        // The airborne upper-body stuck-check (`func42838`) fires between
        // the thin probe and the committing slide, sweeping the raised hull
        // into the wall normal captured by the site3 solid probe above.
        if (probes and !down64) stuckCheckURT(state, tf);
        // The wall-jump launch happens AFTER the probes so the stuck-check
        // sees the pre-jump downward velocity (func41486 0xa2e9 writes
        // `velocity = normal * 200.0`).  checkJump sets vz=JUMP_VELOCITY;
        // the boost is added along the wall normal captured earlier.
        if (wall_jump) {
            const n = state.last_wall_normal;
            var jcmd = cmd;
            if (std.meta.activeTag(checkJump(state, &jcmd)) == .jumped) {
                state.velocity[0] += n[0] * WALL_JUMP_BOOST;
                state.velocity[1] += n[1] * WALL_JUMP_BOOST;
                state.wall_jumped = true;
            }
        }
        var impact: f32 = 0;
        if (@as(PmType, @fromBackingInt(@intCast(state.pm_type))) == .dead) {
            // The URT death camera never runs the step-slide probe suite:
            // its move traces are plain slides (the oracle shows only the
            // two 0.25 probes plus one clean f=1.0 move trace per frame).
            _ = slideMove(state, tf, frametime, true, ground_plane, ground_normal, &impact);
        } else urtStepSlideMove(state, tf, frametime, true, ground_plane, ground_normal, &impact);
    }
}

/// `STEPSIZE` (bg_local.h:27) — max step height.
pub const STEPSIZE: f32 = 18.0;

/// Content masks the URT step-slide passes to `trap_Trace`.  Read straight
/// out of the bytecode immediates at `0x27829` and `0x27a07`.
pub const URT_SOLID_MASK: i32 = 33619969; // 0x2010001

/// Debug: print raw bits of the step-slide gravity-branch probe vectors.
pub var step_probe_dbg: bool = false;

/// Experiment knob: clip velocity to the ground plane BEFORE the wishdir
/// acceleration in walkMove (see mandolin/ctf f39 notes in
/// docs/mandolin-ctf-step-body.md).
pub var swap_clip_accel: bool = false;

/// Quantize ps.velocity components to 1/4 units at the end of a pmove
/// frame.  The oracle's stored ps velocity is quarter-exact on EVERY
/// frame of every ctf scenario (128.884 -> 128.75, 9.9144 -> 9.75 on
/// mandolin f39, caught with the ps watchpoint QVMREC_WATCH=101556,24),
/// while f39's move itself uses the unquantized value: origin += v*ft
/// first, quantize on the way into ps.  The port's arithmetic produced
/// quarter values anyway on flat/air frames — which is why this stayed
/// invisible until a slope slide put fractions in x,y,z.
pub var quantize_v: bool = true;
/// PM_DEAD physics shape switch used by the death-cam experiments.
pub var dead_gravity_slide: bool = true; // probes-only dead think; ragdoll+cam sim lives in runFrame

pub fn quantizeVelocity(v: *Vec3) void {
    for (0..3) |i| v[i] = @floor(v[i] / 0.25) * 0.25;
}
pub const URT_TRIGGER_MASK: i32 = 65537; // 0x10001

/// The head probe sits this far above the origin (`playerState+164`, read
/// as a float at `0x2779f`).  Observed 38 on every dump.
pub const URT_HEAD_OFFSET: f32 = 38.0;

/// `PM_GroundTrace`'s step probe: a quarter-unit drop straight down from
/// the origin with the solid mask.  Fires twice per moving think.
pub fn groundTraceURT(state: *State, tf: TraceFn) void {
    const o = state.origin;
    var tr = TraceResult{};
    tf(&tr, o, state.mins, state.maxs, .{ o[0], o[1], o[2] - 0.25 }, state.client_num, URT_SOLID_MASK);
}

/// The spawn-completion's long drop: origin straight down 64 units, solid
/// mask.  Replaces the second ground-probe/slide pair that the steady-state
/// think runs.  Only emitted when `params.spawn_shape` is set.
pub fn longDownTraceURT(state: *State, tf: TraceFn) void {
    const o = state.origin;
    var tr = TraceResult{};
    tf(&tr, o, state.mins, state.maxs, .{ o[0], o[1], o[2] - 64.0 }, state.client_num, URT_SOLID_MASK);
}

/// URT's `PM_StepSlideMove`, translated from `func54981` (code offsets
/// `0x27587..0x27b0a`) in the qagame QVM disassembly.
///
/// The `gravity` argument picks the branch, and the two branches are not
/// symmetric — that asymmetry is what makes the oracle's trace shape look
/// wrong for a Quake 3 slide:
///
///   gravity != 0  jumps straight to the solid-mask probe at feet level
///                 with ten units of reach, and never issues the
///                 trigger-mask probe at all.
///   gravity == 0  issues the trigger-mask probe at head level with one
///                 unit of reach, then falls through to the solid-mask
///                 probe at the origin.
///
/// So one gravity=1 call is one trace, and one gravity=0 call is two.
/// The oracle issues two of the former and one of the latter per think.
pub fn stepSlideMoveURT(
    state: *State,
    tf: TraceFn,
    dir: Vec3,
    gravity: i32,
) void {
    const o = state.origin;
    var tr = TraceResult{};
    if (gravity != 0) {
        const start: Vec3 = .{ o[0], o[1], o[2] - 24.0 };
        const end: Vec3 = .{
            start[0] + dir[0] * 10.0,
            start[1] + dir[1] * 10.0,
            start[2] + dir[2] * 10.0,
        };
        if (step_probe_dbg) std.debug.print("STEPPROBE dir=({x},{x},{x}) start=({x},{x},{x}) end=({x},{x},{x})\n", .{
            @as(u32, @bitCast(dir[0])),   @as(u32, @bitCast(dir[1])),   @as(u32, @bitCast(dir[2])),
            @as(u32, @bitCast(start[0])), @as(u32, @bitCast(start[1])), @as(u32, @bitCast(start[2])),
            @as(u32, @bitCast(end[0])),   @as(u32, @bitCast(end[1])),   @as(u32, @bitCast(end[2])),
        });
        tf(&tr, start, state.mins, state.maxs, end, state.client_num, URT_SOLID_MASK);
        return;
    }
    const hs: Vec3 = .{ o[0], o[1], o[2] + URT_HEAD_OFFSET };
    const hend: Vec3 = .{ hs[0] + dir[0], hs[1] + dir[1], hs[2] + dir[2] };
    // site1 (`0x2783d`): head-level trigger probe, skipping our own client.
    tf(&tr, hs, state.mins, state.maxs, hend, state.client_num, URT_TRIGGER_MASK);
    // site2 (`0x2791b`): the second ladder probe.  Reached only when site1
    // clipped (`fraction < 1.0`), the hit surface is NOT a ladder
    // (`surfaceFlags & 8 == 0`), and it hit a real entity
    // (`entityNum != 0`).  The bytecode's fourth gate, `contents == 0`, is
    // vacuous here: the trace shim never carries contents, so it is always
    // zero.  Same start/end as site1, but passEntity is the entity we just
    // hit, so the probe re-sweeps the head box through that brush.
    if (tr.fraction < 1.0 and (tr.surface_flags & 8) == 0 and tr.entity != 0) {
        var tr2 = TraceResult{};
        tf(&tr2, hs, state.mins, state.maxs, hend, tr.entity, URT_TRIGGER_MASK);
    }
    // site3 (`0x27a1b`): origin-level solid probe, always fires.
    tf(&tr, o, state.mins, state.maxs, .{ o[0] + dir[0], o[1] + dir[1], o[2] + dir[2] }, state.client_num, URT_SOLID_MASK);
}

/// URT's `PM_StepUp`, translated from `func59710` (`0x2a994..0x2adcf`).
///
/// The whole trick is the hull: the step is attempted with `maxs[2]`
/// shortened by the step size (45 -> 27), which is what lets the head
/// clear a ledge it could never walk into upright.  Pinned by dumping the
/// live trace args at `0x2ab1d` rather than inferring them from the
/// listing:
///
///   start (157.32,695.53,35.00)  maxs (15,15,27)   <- raised, shortened
///   end   (157.32,695.53,17.00)                    <- origin with z -= 18
///
/// Note `local92` and `local100` in the disassembly are the *same* vec3:
/// `local100` is `local92[2]`, so `OP_LOCAL 100 ... SUBF 18` is editing
/// the z of the value saved two instructions earlier.  That is what the
/// step-down target is.
///
/// Returns true when the stepped position is adopted.
fn urtStepUp(
    state: *State,
    tf: TraceFn,
    frametime: f32,
    gravity: bool,
    ground_plane: bool,
    ground_normal: Vec3,
    impact: *f32,
    saved_origin: Vec3,
    saved_velocity: Vec3,
    step: f32,
) bool {
    const saved_maxs_z = state.maxs[2];
    state.maxs[2] -= step;
    state.origin = saved_origin;
    state.velocity = saved_velocity;
    state.origin[2] += step;

    // 0x2aa33 -- slide at the raised height with the shortened hull.  This
    // is the oracle's `0x29916 maxs=(15,15,27)` trace, which is why the
    // step-up looks like a plain slide with a squashed box.
    if (slideMove(state, tf, frametime, gravity, ground_plane, ground_normal, impact)) {
        state.pm_flags |= PMF_TIME_LAND;
    }

    // 0x2aa89/0x2aa9f -- snapshot the origin, then drop the snapshot by the
    // step size to get the step-down target.
    var down = state.origin;
    down[2] -= step;
    var tr = TraceResult{};
    tf(&tr, state.origin, state.mins, state.maxs, down, state.client_num, state.tracemask);

    // 0x2ab3e -- either solid flag rejects the step outright.
    if (tr.allsolid or tr.start_solid) {
        state.maxs[2] = saved_maxs_z;
        return false;
    }
    // 0x2ab74 -- the velocity is only re-projected when the step-down
    // actually hit something.  The two immediates at 0x2abf0/0x2ac08 are
    // 1.001 and 0.999001 = 1/1.001, applied as `d < 0 ? d*OVERCLIP :
    // d/OVERCLIP`, which is exactly clipVelocity's convention.
    if (tr.fraction < 1.0) {
        state.velocity = clipVelocity(state.velocity, tr.plane_normal, OVERCLIP);
    }
    state.maxs[2] = saved_maxs_z;
    state.origin = tr.endpos;

    // 0x2ad93 -- a zero-length self-check with the full hull restored: if
    // the box is entangled where we landed, reject the step.  Both the
    // start and the end arg are `Y+20`, which the arg dump confirms.
    var chk = TraceResult{};
    tf(&chk, state.origin, state.mins, state.maxs, state.origin, state.client_num, state.tracemask);
    const accepted = !chk.allsolid and !chk.start_solid;
    if (step_debug) std.debug.print("STEPUP cn={d} step={d:.1} pre_z={d:.4} post_z={d:.4} accepted={d}\n", .{ state.client_num, step, saved_origin[2], state.origin[2], @intFromBool(accepted) });
    return accepted;
}

/// URT's `PM_StepSlideMove`, translated from `func60091`
/// (`0x2add4..0x2af50`).  Slide; if the slide clips, try to step over the
/// obstacle.  When the step is rejected the blocked post-slide position is
/// restored and `PMF_TIME_LAND` is set, so the player still stops against
/// the wall rather than floating.
fn urtStepSlideMove(
    state: *State,
    tf: TraceFn,
    frametime: f32,
    gravity: bool,
    ground_plane: bool,
    ground_normal: Vec3,
    impact: *f32,
) void {
    const pre_origin = state.origin;
    const pre_velocity = state.velocity;

    if (!slideMove(state, tf, frametime, gravity, ground_plane, ground_normal, impact)) return;

    const post_origin = state.origin;
    const post_velocity = state.velocity;

    if (!urtStepUp(state, tf, frametime, gravity, ground_plane, ground_normal, impact, pre_origin, pre_velocity, STEPSIZE)) {
        state.origin = post_origin;
        state.velocity = post_velocity;
        state.pm_flags |= PMF_TIME_LAND;
    }
}

/// The thin-hull step probe (`func56639`, trace site `0x28d0f`): a 4-unit
/// reach at head height through a flat 8-unit-tall box, trigger mask.
///
/// When that first probe clips (`fraction < 1.0`), the oracle immediately
/// re-probes one hull-height higher with double the reach (site `0x28ea7`).
/// The raised start is `hs[2] += maxs[2] - mins[2]` (the bytecode at
/// `0x28def` adds `local92 - local80`, i.e. the thin hull's own height = 8),
/// and the reach constant at `0x28e1a` is `0x41000000` = 8.0.  Same thin
/// hull, same trigger mask, same pass entity.
pub fn thinProbeURT(state: *State, tf: TraceFn, dir: Vec3) void {
    const o = state.origin;
    const hs: Vec3 = .{ o[0], o[1], o[2] + URT_HEAD_OFFSET };
    const mins: Vec3 = .{ state.mins[0], state.mins[1], -4.0 };
    const maxs: Vec3 = .{ state.maxs[0], state.maxs[1], 4.0 };
    var tr = TraceResult{};
    tf(&tr, hs, mins, maxs, .{ hs[0] + dir[0] * 4.0, hs[1] + dir[1] * 4.0, hs[2] + dir[2] * 4.0 }, state.client_num, URT_TRIGGER_MASK);
    if (tr.fraction < 1.0) {
        const hs2: Vec3 = .{ hs[0], hs[1], hs[2] + (maxs[2] - mins[2]) };
        var tr2 = TraceResult{};
        tf(&tr2, hs2, mins, maxs, .{ hs2[0] + dir[0] * 8.0, hs2[1] + dir[1] * 8.0, hs2[2] + dir[2] * 8.0 }, state.client_num, URT_TRIGGER_MASK);
    }
}

/// `PM_URT_SLIDE`'s grounded wall-ride sweep.  A frame that rides a wall while
/// on the ground probes the next unit along the wish direction before it
/// commits the slide: twice at head height (`origin[2] + URT_HEAD_OFFSET`) with
/// the full player hull on the trigger mask -- the oracle's `clip=65537` pair --
/// then the same unit along the same direction at standing height on the solid
/// mask (`clip=33619969`).  The fractions are not consumed by the port; the
/// traces exist in the oracle's stream, and on firingrange/ffa they are the only
/// frames where the two sides disagree at all (thinks 42..44, three traps each,
/// with every airborne frame matching exactly).
///
/// This is NOT `thinProbeURT`: that one uses the thin 8-unit hull (`mins[2] =
/// -4, maxs[2] = 4`) and a 4/8-unit reach.  The observed pair carries the full
/// `-15,-15,-24 / 15,15,45` hull and a reach of exactly 1.0 unit.
pub fn wallRideProbeURT(state: *State, tf: TraceFn, wishdir: Vec3) void {
    const o = state.origin;
    const hs: Vec3 = .{ o[0], o[1], o[2] + URT_HEAD_OFFSET };
    const ahead = add(hs, scale(wishdir, 1.0));
    var tr = TraceResult{};
    // The two raised traces are NOT the same call: the first passes the client
    // number, the second passes ENTITYNUM_WORLD (1022) -- lines 18458 and 18460
    // of the firingrange oracle, same start, same end, same hull, different
    // passentity.  It reads as a retry that must not be satisfied by the world
    // itself; here both come back identical (`f=0.0007, ent=1022`), so the
    // second result would supersede the first only when the first hit the
    // world.  The standing-height trace goes back to the client number.
    tf(&tr, hs, state.mins, state.maxs, ahead, state.client_num, URT_TRIGGER_MASK);
    tf(&tr, hs, state.mins, state.maxs, ahead, ENTITYNUM_WORLD, URT_TRIGGER_MASK);
    const flat = add(o, scale(wishdir, 1.0));
    tf(&tr, o, state.mins, state.maxs, flat, state.client_num, state.tracemask);
}

/// The airborne upper-body stuck-check (`func42838`, the only `trap_Trace`
/// in that function, site `0x1f04c`).  Sweeps the *raised* hull
/// (`mins[2]` forced to `10.0`, maxs unchanged at `45`) five units *into*
/// the wall the player is pressed against: `end = origin - 5 * normal`,
/// where `normal` is the horizontal wall normal captured by
/// `stepSlideMoveURT`'s site3 solid probe (`playerState+96/+100` in the
/// oracle).  Solid mask.  The fraction result is not consumed on the abbey
/// hits (`f = 0.0001 < 1.0`), so this trace never moves the player — it
/// exists purely to keep the trap-call sequence aligned with the oracle.
///
/// Emitted only while falling slowly (`-512 < vz < 0`) with a wall normal
/// in hand; the entry gate's `pm_flags & 2048` and `ps+440 < 3` are
/// always true in the scenarios observed.
pub fn stuckCheckURT(state: *State, tf: TraceFn) void {
    const vz = state.velocity[2];
    if (!(vz > -512.0 and vz < 0.0)) return;
    const n = state.last_wall_normal;
    if (n[0] == 0 and n[1] == 0) return;
    const o = state.origin;
    const saved_mins_z = state.mins[2];
    state.mins[2] = 10.0;
    var tr = TraceResult{};
    tf(&tr, o, state.mins, state.maxs, .{ o[0] - n[0] * 5.0, o[1] - n[1] * 5.0, o[2] }, state.client_num, URT_SOLID_MASK);
    state.mins[2] = saved_mins_z;
}
const MAX_CLIP_PLANES = 5;

pub fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// Faithful port of `PM_SlideMove` (bg_slidemove.c:45).  Sweeps the player box
/// via `tf`, accumulating clip planes and sliding the velocity parallel to all
/// of them (with crease handling).  Returns true if the velocity was clipped.
fn slideMove(
    state: *State,
    tf: TraceFn,
    frametime: f32,
    gravity: bool,
    ground_plane: bool,
    ground_normal: Vec3,
    out_impact_speed: *f32,
) bool {
    const numbumps = 4;
    var planes: [MAX_CLIP_PLANES]Vec3 = undefined;
    var primal_velocity = state.velocity;
    var clip_vel: Vec3 = undefined;
    var end_clip_vel: Vec3 = undefined;

    var end_velocity = state.velocity;
    if (gravity) {
        end_velocity = state.velocity;
        end_velocity[2] -= state.gravity * frametime;
        state.velocity[2] = (state.velocity[2] + end_velocity[2]) * 0.5;
        primal_velocity[2] = end_velocity[2];
        if (ground_plane) {
            state.velocity = clipVelocity(state.velocity, ground_normal, OVERCLIP);
        }
    }

    var time_left = frametime;

    var numplanes: usize = 0;
    if (ground_plane) {
        planes[0] = ground_normal;
        numplanes = 1;
    }
    // never turn against original velocity
    var ov = state.velocity;
    _ = normalize(&ov);
    planes[numplanes] = ov;
    numplanes += 1;

    var bumpcount: usize = 0;
    // The horizontal wall normal of the first wall this slide clips.  URT
    // records it in `playerState+96/+100` (and sets `pm_flags` bit 11 in
    // `func57714` at `0x29a19`) so the *next* think's airborne stuck-check
    // (`func42838`) can sweep the raised hull back into the same wall.
    var wall_n: Vec3 = zero3;
    while (bumpcount < numbumps) : (bumpcount += 1) {
        const end = add(state.origin, scale(state.velocity, time_left));
        var tr = TraceResult{};
        tf(&tr, state.origin, state.mins, state.maxs, end, state.client_num, state.tracemask);

        if (tr.allsolid) {
            state.velocity[2] = 0;
            return true;
        }
        if (tr.fraction > 0) state.origin = tr.endpos;
        if (tr.fraction == 1) break;

        if (wall_n[0] == 0 and wall_n[1] == 0 and @abs(tr.plane_normal[2]) < 0.5) {
            wall_n = tr.plane_normal;
            // The frame that clips a horizontal wall raises the wall-contact
            // flag; `walkMove` consumes and clears it (PMF_URT_WALL).  It is
            // re-armed by every frame that still clips the wall -- measured,
            // not assumed: gating the store on `ground_entity == ENTITYNUM_NONE`
            // (so only the impact frame arms it) raises the total velocity error
            // over the firingrange `ffa` run from 208 to 647 against the oracle,
            // while re-arming on each clipped frame gives 208 against a baseline
            // of 1089.  The oracle's own bit does clear on the first grounded
            // frame and stays clear, so the *flag* timeline is still not
            // reproduced; what is reproduced is the acceleration it selects.
            state.pm_flags |= PMF_URT_WALL;
        }

        time_left -= time_left * tr.fraction;

        if (numplanes >= MAX_CLIP_PLANES) {
            state.velocity = zero3;
            return true;
        }

        // same plane as before? nudge velocity out along it
        var i: usize = 0;
        while (i < numplanes) : (i += 1) {
            if (dot(tr.plane_normal, planes[i]) > 0.99) {
                state.velocity = add(state.velocity, tr.plane_normal);
                break;
            }
        }
        if (i < numplanes) continue;
        planes[numplanes] = tr.plane_normal;
        numplanes += 1;

        // modify velocity to parallel all clip planes
        i = 0;
        while (i < numplanes) : (i += 1) {
            const into = dot(state.velocity, planes[i]);
            if (into >= 0.1) continue;
            if (-into > out_impact_speed.*) out_impact_speed.* = -into;

            clip_vel = clipVelocity(state.velocity, planes[i], OVERCLIP);
            if (gravity) end_clip_vel = clipVelocity(end_velocity, planes[i], OVERCLIP);

            var j: usize = 0;
            while (j < numplanes) : (j += 1) {
                if (j == i) continue;
                if (dot(clip_vel, planes[j]) >= 0.1) continue;
                clip_vel = clipVelocity(clip_vel, planes[j], OVERCLIP);
                if (gravity) end_clip_vel = clipVelocity(end_clip_vel, planes[j], OVERCLIP);
                if (dot(clip_vel, planes[i]) >= 0) continue;

                // slide along the crease
                var dir = cross(planes[i], planes[j]);
                _ = normalize(&dir);
                const d = dot(dir, state.velocity);
                clip_vel = scale(dir, d);
                if (gravity) {
                    var dir2 = cross(planes[i], planes[j]);
                    _ = normalize(&dir2);
                    const d2 = dot(dir2, end_velocity);
                    end_clip_vel = scale(dir2, d2);
                }

                var k: usize = 0;
                while (k < numplanes) : (k += 1) {
                    if (k == i or k == j) continue;
                    if (dot(clip_vel, planes[k]) >= 0.1) continue;
                    state.velocity = zero3; // triple-plane: stop dead
                    return true;
                }
            }

            state.velocity = clip_vel;
            if (gravity) end_velocity = end_clip_vel;
            break;
        }
    }

    if (gravity) state.velocity = end_velocity;
    if (state.pm_time != 0) state.velocity = primal_velocity;
    // Publish the wall normal for the next think's stuck-check; clear it when
    // this slide touched no vertical wall.
    state.last_wall_normal = wall_n;
    return bumpcount != 0;
}

/// Faithful port of `PM_StepSlideMove` (bg_slidemove.c:244): slide, and if
/// blocked, try stepping up `STEPSIZE` and sliding again, then push back down.
pub fn stepSlideMoveFull(
    state: *State,
    tf: TraceFn,
    frametime: f32,
    gravity: bool,
    ground_plane: bool,
    ground_normal: Vec3,
    out_impact_speed: *f32,
) void {
    const start_o = state.origin;
    const start_v = state.velocity;

    if (!slideMove(state, tf, frametime, gravity, ground_plane, ground_normal, out_impact_speed)) {
        return; // got exactly where we wanted first try
    }

    var down = start_o;
    down[2] -= STEPSIZE;
    var tr = TraceResult{};
    tf(&tr, start_o, state.mins, state.maxs, down, state.client_num, state.tracemask);
    const up: Vec3 = .{ 0, 0, 1 };
    // never step up when you still have up velocity
    if (state.velocity[2] > 0 and (tr.fraction == 1.0 or dot(tr.plane_normal, up) < 0.7)) return;

    var upo = start_o;
    upo[2] += STEPSIZE;
    tf(&tr, start_o, state.mins, state.maxs, upo, state.client_num, state.tracemask);
    if (tr.allsolid) return; // can't step up

    const step_size = tr.endpos[2] - start_o[2];
    state.origin = tr.endpos;
    state.velocity = start_v;
    _ = slideMove(state, tf, frametime, gravity, ground_plane, ground_normal, out_impact_speed);

    // push down the final amount
    var down2 = state.origin;
    down2[2] -= step_size;
    tf(&tr, state.origin, state.mins, state.maxs, down2, state.client_num, state.tracemask);
    if (!tr.allsolid) state.origin = tr.endpos;
    if (tr.fraction < 1.0) state.velocity = clipVelocity(state.velocity, tr.plane_normal, OVERCLIP);
}

// ---------------------------------------------------------------------------
// Ground / walk movement  (bg_pmove.c: PM_WalkMove:691)
// ---------------------------------------------------------------------------

/// `SURF_SLICK` (surfaceflags.h:63) — effects game physics.
pub const SURF_SLICK: i32 = 0x2;

/// Set by the differential harness to dump per-think walk vectors to stderr.
pub var debug_dump: bool = false;
pub var water_debug: bool = false;
pub var step_debug: bool = false;
/// `PMF_TIME_KNOCKBACK` (bg_public.h) — pm_time is an air-accelerate only time.
pub const PMF_TIME_KNOCKBACK: i32 = 64;
/// `PMF_DUCKED` (bg_public.h:149).
pub const PMF_DUCKED: i32 = 1;
/// `PMF_TIME_LAND` (bg_public.h) — pm_time is time before rejump.
pub const PMF_TIME_LAND: i32 = 32;
/// `PMF_TIME_WATERJUMP` (bg_public.h) — pm_time is waterjump.
pub const PMF_TIME_WATERJUMP: i32 = 256;
/// `PMF_INVULEXPAND` (bg_public.h) — invulnerability sphere set to full size.
pub const PMF_INVULEXPAND: i32 = 16384;
/// `PMF_ALL_TIMES` (bg_public.h) — the union of the timed flags.
pub const PMF_ALL_TIMES: i32 = PMF_TIME_WATERJUMP | PMF_TIME_LAND | PMF_TIME_KNOCKBACK;

// ---------------------------------------------------------------------------
// Cosmetic subsystem constants — events, animations, surface step flags.
// Values match the ioq3 `event_t` / `animNumber_t` enums (bg_public.h) and
// `surfaceflags.h` so the ported events stay wire-compatible.
// ---------------------------------------------------------------------------

/// `event_t` values (bg_public.h:352+), counted from EV_NONE = 0.
pub const Event = struct {
    pub const none: i32 = 0;
    pub const footstep: i32 = 1;
    pub const footstep_metal: i32 = 2;
    pub const footsplash: i32 = 3;
    pub const footwade: i32 = 4;
    pub const swim: i32 = 5;
    /// `EV_STEP_4..EV_STEP_16` (bg_public.h) — step-up events.  The
    /// qagame body-update consumes them, but the QVM pmove pushes them far
    /// more rarely than q3's dz-bucket rule suggests (abbey's stair climb
    /// and mandolin's grounded step push none; only mandolin's f28 jump
    /// frame pushes a 6).  Emission is NOT modeled yet — see
    /// docs/mandolin-ctf-step-body.md.
    pub const step_4: i32 = 6;
    pub const step_8: i32 = 7;
    pub const step_12: i32 = 8;
    pub const step_16: i32 = 9;
    pub const fall_short: i32 = 10;
    pub const fall_medium: i32 = 11;
    pub const fall_far: i32 = 12;
    pub const jump_pad: i32 = 13;
    pub const jump: i32 = 14;
    pub const water_touch: i32 = 15;
    pub const water_leave: i32 = 16;
    pub const water_under: i32 = 17;
    pub const water_clear: i32 = 18;
};

/// `animNumber_t` LEGS_* values (bg_public.h:478+), counted from the enum start.
pub const LegsAnim = struct {
    pub const walkcr: i32 = 13;
    pub const walk: i32 = 14;
    pub const run: i32 = 15;
    pub const back: i32 = 16;
    pub const swim: i32 = 17;
    pub const jump: i32 = 18;
    pub const land: i32 = 19;
    pub const jumpb: i32 = 20;
    pub const landb: i32 = 21;
    pub const idle: i32 = 22;
    pub const idlecr: i32 = 23;
    pub const turn: i32 = 24;
    pub const backcr: i32 = 32;
    pub const backwalk: i32 = 33;
};

/// `ANIM_TOGGLEBIT` (bg_public.h:546) — toggled each time an anim starts.
pub const ANIM_TOGGLEBIT: i32 = 128;
/// `TIMER_LAND` (bg_local.h:31) — legs timer after a landing.
pub const TIMER_LAND: i32 = 130;
/// `SURF_NODAMAGE` (surfaceflags.h:62) — bounce pads: no fall damage/crunch.
pub const SURF_NODAMAGE: i32 = 0x1;
/// `SURF_METALSTEPS` (surfaceflags.h:74) — clanking footsteps.
pub const SURF_METALSTEPS: i32 = 0x1000;
/// `SURF_NOSTEPS` (surfaceflags.h:75) — suppress footstep sounds.
pub const SURF_NOSTEPS: i32 = 0x2000;
/// `MAX_PS_EVENTS` (q_shared.h) — the per-frame event ring size.
pub const MAX_PS_EVENTS: usize = 2;

/// The ground-trace state the walk mode reads.
pub const GroundInfo = struct {
    plane_normal: Vec3 = .{ 0, 0, 1 },
    surface_flags: i32 = 0,
};

pub const WalkOutcome = enum { jumped, water, walked };

/// Mirrors `PM_WalkMove` (bg_pmove.c:691).  The swimming and water-jump
/// branches delegate to `PM_WaterMove` (not yet ported — slice 5); they return
/// `.water` so the caller can route accordingly.  With a flat ground plane and
/// no trace this is the pure ground-acceleration / slope-clip math.
pub fn walkMove(
    state: *State,
    cmd: *Cmd,
    p: Params,
    frametime: f32,
    forward_in: Vec3,
    right_in: Vec3,
    ground: GroundInfo,
    trace: ?TraceFn,
) WalkOutcome {
    const slick = ground.surface_flags & SURF_SLICK != 0;
    const knockback = state.pm_flags & PMF_TIME_KNOCKBACK != 0;
    // Wall contact recorded by the previous frame's slide (PMF_URT_WALL).
    const wall = state.pm_flags & PMF_URT_WALL != 0;

    // begin swimming
    if (state.waterlevel > 2 and dot(forward_in, ground.plane_normal) > 0) {
        return .water; // PM_WaterMove: slice 5
    }

    // Riding a wall on the ground: the unit-ahead sweep comes between the
    // ground probe (the caller's) and everything the ground frame does next.
    // It sits BEFORE `checkJump` because the oracle issues it on the jump frame
    // too -- firingrange think 44 leaves the ground with vz=230 and still has
    // the three probes at the head of its trace list, which is the whole
    // residue (5 missing traps) once the velocity is exact.
    //
    // It reaches along the view direction alone -- NOT the wish vector.  On
    // think 42 the cmd is forward 127 / right 40 at a 42 deg yaw: the mixed
    // wish vector points at 24.5 deg, the oracle's sweep ends at 41.8 deg, i.e.
    // the forward vector by itself.
    if (wall and trace != null) {
        var flat_fwd = forward_in;
        flat_fwd[2] = 0;
        _ = normalize(&flat_fwd);
        wallRideProbeURT(state, trace.?, flat_fwd);
    }

    // jumped away
    if (std.meta.activeTag(checkJump(state, cmd)) == .jumped) {
        if (state.waterlevel > 1) return .water;
        airMove(state, cmd.*, p, frametime, forward_in, right_in, false, ground.plane_normal, trace, false, false);
        return .jumped;
    }

    friction(state, p, frametime, true, slick, knockback, false);
    if (step_debug) std.debug.print("FRIC v=({d:.4},{d:.4},{d:.4}) pm_time={d} fl=0x{x}\n", .{ state.velocity[0], state.velocity[1], state.velocity[2], state.pm_time, state.pm_flags });

    const scale_f = cmdScale(cmd.*, state.speed);

    // project forward/right onto the flat plane, then onto the ground plane
    var fwd = forward_in;
    var right = right_in;
    fwd[2] = 0;
    right[2] = 0;
    fwd = clipVelocity(fwd, ground.plane_normal, OVERCLIP);
    right = clipVelocity(right, ground.plane_normal, OVERCLIP);
    _ = normalize(&fwd);
    _ = normalize(&right);

    const fmove: f32 = @floatFromInt(cmd.forwardmove);
    const smove: f32 = @floatFromInt(cmd.rightmove);
    const wishvel = add(scale(fwd, fmove), scale(right, smove));
    // NOTE: wishvel[2] is NOT zeroed — slopes keep vertical wish velocity.

    var wishdir = wishvel;
    var wishspeed = normalize(&wishdir) * scale_f;

    if (debug_dump) {
        const pre = state.velocity;
        std.debug.print("WALK yaw={d:.2} fwd=({d:.2},{d:.2}) rgt=({d:.2},{d:.2}) wd=({d:.2},{d:.2}) ws={d:.1} v_in=({d:.1},{d:.1}) v_in_ang={d:.1}\n", .{
            std.math.atan2(forward_in[1], forward_in[0]) * 57.29578,
            fwd[0],
            fwd[1],
            right[0],
            right[1],
            wishdir[0],
            wishdir[1],
            wishspeed,
            pre[0],
            pre[1],
            std.math.atan2(pre[1], pre[0]) * 57.29578,
        });
    }
    if (state.pm_flags & PMF_DUCKED != 0) {
        const cap = state.speed * p.duck_scale;
        if (wishspeed > cap) wishspeed = cap;
    }

    // clamp speed when wading / walking on the bottom
    if (state.waterlevel > 0) {
        const water_scale = @as(f32, @floatFromInt(state.waterlevel)) / 3.0;
        const ws = 1.0 - (1.0 - p.swim_scale) * water_scale;
        const cap = state.speed * ws;
        if (wishspeed > cap) wishspeed = cap;
    }

    // hit players temporarily lose full control
    // Landing-frame ordering experiment (mandolin/ctf f39): with a big
    // vz, clip-then-accelerate moves velocity into the plane BEFORE the
    // wishdir projection, which is exactly where the oracle's landing
    // frame differs.  On steady ground frames vz is already planar so
    // the swap is arithmetically invisible there.
    if (swap_clip_accel) state.velocity = clipVelocity(state.velocity, ground.plane_normal, OVERCLIP);
    // A wall-contact frame accelerates as an ORDINARY ground frame, not as a
    // slide frame.  Frame 42 of firingrange/ffa is the clean measurement: both
    // sides enter it identically at v=(-0.25,48.25,0.25), post-friction
    // v=(-0.1464,28.2503,0.1464), wishdir=(0.911,0.415), and the oracle leaves
    // it at (40.25,46.50).  Its gain along wishdir is 44.3 against our 54.8
    // when this branch took `p.accelerate` = 5.0 -- a ratio of 0.808, which is
    // 4.05/5.0 to three digits, and 4.05 is the `p.friction + 0.05` every
    // ordinary ground frame here already used.  Substituting that expression
    // predicts an end point of (40.3,46.6).
    //
    // UPDATE: the `PMF_URT_SLIDE -> slide_accel` leg below is now disabled at
    // the source (`slide_accel_override = 0` in qagame_native.zig), because
    // think 42 of ut4_mandolin ffa measured it directly: the oracle's added
    // vector there is 44.54 long, which is exactly the UNCLAMPED
    // `4.05 * 0.05 * 220`, while our 10 clamps to `wishspeed - currentspeed =
    // 44.70`.  A grounded frame does not accelerate at the slide rate at all,
    // so the `wall` test and this leg now both resolve to `p.friction + 0.05`;
    // the wall flag still matters for the probe sweep in `walkMove`, which is
    // where it earns its keep.  Both legs are kept because the override is a
    // knob, not a constant -- if it is ever raised again, this is the ordering
    // it needs.
    const accel = if (slick or knockback) p.air_accelerate else if (state.waterlevel > 0) p.accelerate else if (wall) p.friction + 0.05 else if (state.pm_flags & PMF_URT_SLIDE != 0 and p.slide_accel > 0) p.slide_accel else p.friction + 0.05;
    accelerate(state, wishdir, wishspeed, accel, frametime);

    // slick/knockback pulls you down; otherwise don't reset z for slopes
    if (slick or knockback) {
        state.velocity[2] -= state.gravity * frametime;
    }

    const vel = length(state.velocity);

    // slide along the ground plane
    if (!swap_clip_accel) state.velocity = clipVelocity(state.velocity, ground.plane_normal, OVERCLIP);
    const clipped = state.velocity;

    // don't decrease velocity going up/down a slope: renormalize to `vel`
    _ = normalize(&state.velocity);
    state.velocity = scale(state.velocity, vel);

    if (step_debug) std.debug.print("SLOPE vel_pre={d:.4} clip=({d:.3},{d:.3},{d:.3}) final=({d:.3},{d:.3},{d:.3}) n=({d:.3},{d:.3},{d:.3}) accel={d:.3} ws={d:.1}\n", .{
        vel,
        clipped[0],
        clipped[1],
        clipped[2],
        state.velocity[0],
        state.velocity[1],
        state.velocity[2],
        ground.plane_normal[0],
        ground.plane_normal[1],
        ground.plane_normal[2],
        accel,
        wishspeed,
    });

    // Standing still means nothing to do — but "still" has to include the vertical
    // axis.  The wpn oracle's idle frames (no forwardmove at all) still emit
    // `G_POINT_CONTENTS, G_TRACE, G_TRACE, G_POINT_CONTENTS, G_SNAPVECTOR` every
    // frame, and those two traces are the same 0.25-unit down probes a walking
    // frame issues around its move trace — i.e. a grounded player that is settling
    // vertically has a frame to slide, and skipping the whole block because vx and
    // vy happen to be zero silently drops both probes.  A truly parked player
    // (vz = 0 too) stays silent, which is what the live and dmg oracles show.
    // standing still horizontally -> nothing to do
    if (state.velocity[0] == 0 and state.velocity[1] == 0) return .walked;
    // (Also tested adding velocity[2]: the wpn idle frames did not change at all, so
    //  the port is not reaching this line on those frames — see docs/spawn-freeze.md.)

    // The ground frame that ran with the wall flag set is the one that clears
    // it: the oracle's timeline is set-on-clip and consumed on the next ground
    // frame, so a wall frame cannot keep the reduced acceleration indefinitely.
    if (wall) state.pm_flags &= ~PMF_URT_WALL;

    if (trace) |tf| {
        var impact: f32 = 0;
        // URT's walk step-up is the same `PM_StepSlideMove` decision layer
        // (`func60091`) the air path uses, NOT the GPL `PM_StepSlideMove`
        // with its down-then-up probe at the unraised origin.  The oracle's
        // walk trace shape is `pre-slide, raised slide (shortened hull),
        // step-down (shortened), self-check (full hull)` — exactly
        // `urtStepSlideMove`/`urtStepUp`.  `stepSlideMoveFull` emits a
        // `DOWN -18 / UP +18` pair the oracle never issues while walking.
        urtStepSlideMove(state, tf, frametime, false, true, ground.plane_normal, &impact);
    }
    return .walked;
}

// ---------------------------------------------------------------------------
// Water movement + top-level dispatcher  (bg_pmove.c: PM_WaterMove:470,
// PmoveSingle:1835)
// ---------------------------------------------------------------------------

/// `pmtype_t` (bg_public.h:131).
pub const PmType = enum(i32) {
    normal = 0,
    noclip = 1,
    spectator = 2,
    dead = 3,
    freeze = 4,
    intermission = 5,
    spintermission = 6,
};

/// `AngleVectors` (q_shared.h): viewangles (pitch,yaw,roll in degrees) to the
/// forward/right/up basis.
pub fn angleVectors(angles: Vec3, forward: *Vec3, right: *Vec3, up: *Vec3) void {
    const deg_to_rad = std.math.pi / 180.0;
    if (step_probe_dbg) std.debug.print("ANGVEC in=({x},{x},{x})\n", .{
        @as(u32, @bitCast(angles[0])), @as(u32, @bitCast(angles[1])), @as(u32, @bitCast(angles[2])),
    });
    const pitch = angles[0] * deg_to_rad;
    const yaw = angles[1] * deg_to_rad;
    const roll = angles[2] * deg_to_rad;
    const sp = @sin(pitch);
    const cp = @cos(pitch);
    const sr = @sin(roll);
    const cr = @cos(roll);
    const sy = @sin(yaw);
    const cy = @cos(yaw);
    forward.* = .{ cp * cy, cp * sy, -sp };
    // `right` is the ioq3 convention: at yaw 0 (looking down +x) the
    // player's right hand points at -y, not +y.  The port had this exactly
    // negated, which was invisible until a scenario actually strafed --
    // every earlier test only asserted `forward`.
    right.* = .{ -sr * sp * cy + cr * sy, -sr * sp * sy - cr * cy, -sr * cp };
    up.* = .{ cr * sp * cy + -sr * -sy, cr * sp * sy + -sr * cy, cr * cp };
}

/// Mirrors `PM_WaterMove` (bg_pmove.c:470).  The water-jump check is omitted
/// (needs `pointcontents`; returns false here).  Models sinking, swim
/// acceleration, the swim-speed clamp, and the under-water slope slide.
pub fn waterMove(
    state: *State,
    cmd: Cmd,
    p: Params,
    frametime: f32,
    forward: Vec3,
    right: Vec3,
    ground_plane: bool,
    ground_normal: Vec3,
    trace: ?TraceFn,
) void {
    friction(state, p, frametime, false, false, false, false);

    const scale_f = cmdScale(cmd, state.speed);

    var wishvel: Vec3 = undefined;
    if (scale_f == 0) {
        wishvel = .{ 0, 0, -60 }; // sink towards bottom
    } else {
        const fmove: f32 = @floatFromInt(cmd.forwardmove);
        const smove: f32 = @floatFromInt(cmd.rightmove);
        wishvel = add(scale(forward, scale_f * fmove), scale(right, scale_f * smove));
        wishvel[2] += scale_f * @as(f32, @floatFromInt(cmd.upmove));
    }

    var wishdir = wishvel;
    var wishspeed = normalize(&wishdir);

    const cap = state.speed * p.swim_scale;
    if (wishspeed > cap) wishspeed = cap;

    accelerate(state, wishdir, wishspeed, p.water_accelerate, frametime);

    // make sure we can go up slopes easily under water
    if (ground_plane and dot(state.velocity, ground_normal) < 0) {
        const vel = length(state.velocity);
        state.velocity = clipVelocity(state.velocity, ground_normal, OVERCLIP);
        _ = normalize(&state.velocity);
        state.velocity = scale(state.velocity, vel);
    }

    if (trace) |tf| {
        var impact: f32 = 0;
        _ = slideMove(state, tf, frametime, false, ground_plane, ground_normal, &impact);
    }
}

// ---------------------------------------------------------------------------
// Auxiliary systems: ground trace, water level, duck, timers
// (bg_pmove.c: PM_GroundTraceMissed:1068, PM_GroundTrace:1106,
//  PM_SetWaterLevel:1204, PM_CheckDuck:1248, PM_DropTimers:1761)
// ---------------------------------------------------------------------------

/// `MIN_WALK_NORMAL` (bg_local.h:25) — can't walk on very steep slopes.
pub const MIN_WALK_NORMAL: f32 = 0.7;
/// `PLAYER_WIDTH` (bg_public.h:49).
pub const PLAYER_WIDTH: f32 = 15;
/// `MINS_Z` (bg_public.h:50).
pub const MINS_Z: f32 = -24;
/// `DEFAULT_HEIGHT` / `CROUCH_HEIGHT` / `DEAD_HEIGHT` (bg_public.h:51-55).
/// The standing height is URT's, not ioq3's: the oracle traces the player
/// box as (-15,-15,-24)-(15,15,45), a 69-unit-tall hull, read straight
/// off `pmove_t+184/+196` with QVMREC_DUMP=1.  The port had Quake 3's 32.
pub const DEFAULT_HEIGHT: f32 = 45;
pub const CROUCH_HEIGHT: f32 = 16;
pub const DEAD_HEIGHT: f32 = -8;
/// view heights (bg_public.h:52-56).
pub const DEFAULT_VIEWHEIGHT: i32 = 26;
pub const CROUCH_VIEWHEIGHT: i32 = 12;
pub const DEAD_VIEWHEIGHT: i32 = -16;
/// `INVUL_RADIUS` (bg_public.h:57).
pub const INVUL_RADIUS: f32 = 42;
/// `CONTENTS_*` (surfaceflags.h).
pub const CONTENTS_SOLID: i32 = 1;
pub const CONTENTS_LAVA: i32 = 8;
pub const CONTENTS_SLIME: i32 = 16;
pub const CONTENTS_WATER: i32 = 32;
/// `MASK_WATER` (bg_public.h:671).
pub const MASK_WATER: i32 = CONTENTS_WATER | CONTENTS_LAVA | CONTENTS_SLIME;
/// `ENTITYNUM_NONE` (q_shared.h).
pub const ENTITYNUM_NONE: i32 = 1023;
/// q_shared.h — the world entity slot.  Used as a passentity value by the
/// grounded wall-ride probes (`wallRideProbeURT`); see the note there.
pub const ENTITYNUM_WORLD: i32 = 1022;

/// `pointcontents` callback — returns the contents bitmask at a world point.
pub const PointContentsFn = *const fn (point: Vec3, pass_entity: i32) i32;

/// Mirrors `pml_t` — the per-frame movement locals shared across the aux
/// systems and the move modes.
pub const Pml = struct {
    msec: i32 = 0,
    frametime: f32 = 0,
    ground_trace: TraceResult = .{},
    ground_plane: bool = false,
    walking: bool = false,
    previous_velocity: Vec3 = zero3,
    impact_speed: f32 = 0,
    // cosmetic: saved pre-move state for water/landing events
    previous_waterlevel: i32 = 0,
    previous_origin: Vec3 = zero3,
};

// ---------------------------------------------------------------------------
// Cosmetic subsystem — events + legs animation (bg_pmove.c:53-1460).
// ---------------------------------------------------------------------------

/// `PM_AddEvent` / `BG_AddPredictableEventToPlayerstate` (bg_misc.c): push an
/// event onto the per-frame ring buffer.
pub fn addEvent(state: *State, new_event: i32) void {
    const mask: i32 = @intCast(MAX_PS_EVENTS - 1);
    const idx: usize = @intCast(state.event_sequence & mask);
    state.events[idx] = new_event;
    state.event_parms[idx] = 0;
    state.event_sequence += 1;
}

/// `PM_StartLegsAnim` (bg_pmove.c:100).
fn startLegsAnim(state: *State, anim: i32) void {
    if (state.pm_type >= 3) return; // PM_DEAD and above
    if (state.legs_timer > 0) return; // a high priority animation is running
    state.legs_anim = ((state.legs_anim & ANIM_TOGGLEBIT) ^ ANIM_TOGGLEBIT) | anim;
}

/// `PM_ContinueLegsAnim` (bg_pmove.c:111).
pub fn continueLegsAnim(state: *State, anim: i32) void {
    if ((state.legs_anim & ~ANIM_TOGGLEBIT) == anim) return;
    if (state.legs_timer > 0) return;
    startLegsAnim(state, anim);
}

/// `PM_ForceLegsAnim` (bg_pmove.c:131).
pub fn forceLegsAnim(state: *State, anim: i32) void {
    state.legs_timer = 0;
    startLegsAnim(state, anim);
}

/// `PM_FootstepForSurface` (bg_pmove.c:906): event number for the ground surface.
pub fn footstepForSurface(surface_flags: i32) i32 {
    if (surface_flags & SURF_NOSTEPS != 0) return 0;
    if (surface_flags & SURF_METALSTEPS != 0) return Event.footstep_metal;
    return Event.footstep;
}

/// `PM_CrashLand` (bg_pmove.c:923) — check for hard landings that generate
/// sound events.  Uses the quadratic solve for the exact landing velocity.
pub fn crashLand(state: *State, pml: *Pml) void {
    // decide which landing animation to use
    if (state.pm_flags & PMF.BACKWARDS_JUMP != 0) {
        forceLegsAnim(state, LegsAnim.landb);
    } else {
        forceLegsAnim(state, LegsAnim.land);
    }
    state.legs_timer = TIMER_LAND;

    // calculate the exact velocity on landing
    const dist = state.origin[2] - pml.previous_origin[2];
    const vel = pml.previous_velocity[2];
    const acc = -state.gravity;

    const a = acc / 2;
    const b = vel;
    const c = -dist;

    const den = b * b - 4 * a * c;
    if (den < 0) return;
    const t = (-b - @sqrt(den)) / (2 * a);

    var delta = vel + t * acc;
    delta = delta * delta * 0.0001;

    // ducking while falling doubles damage
    if (state.pm_flags & PMF_DUCKED != 0) delta *= 2;

    // never take falling damage if completely underwater
    if (state.waterlevel == 3) return;
    // reduce falling damage if there is standing water
    if (state.waterlevel == 2) delta *= 0.25;
    if (state.waterlevel == 1) delta *= 0.5;
    if (delta < 1) return;

    // SURF_NODAMAGE is used for bounce pads: no damage/crunch sound
    if (pml.ground_trace.surface_flags & SURF_NODAMAGE == 0) {
        if (delta > 60) {
            addEvent(state, Event.fall_far);
        } else if (delta > 40) {
            // pain grunt: don't play if dead (health tracked in stats; assume alive)
            addEvent(state, Event.fall_medium);
        } else if (delta > 7) {
            addEvent(state, Event.fall_short);
        } else {
            addEvent(state, footstepForSurface(pml.ground_trace.surface_flags));
        }
    }

    // start footstep cycle over
    state.bob_cycle = 0;
}

/// `PM_Footsteps` (bg_pmove.c:1321) — the cyclic walking/running footstep,
/// splash, and swim events plus the legs animation selection.
pub fn footsteps(state: *State, pml: *Pml, cmd: Cmd) void {
    // calculate speed and cycle for all cyclic walking effects
    state.xyspeed = @sqrt(state.velocity[0] * state.velocity[0] + state.velocity[1] * state.velocity[1]);

    if (state.ground_entity == ENTITYNUM_NONE) {
        if (state.invulnerability) continueLegsAnim(state, LegsAnim.idlecr);
        // airborne leaves position in cycle intact, but doesn't advance
        if (state.waterlevel > 1) continueLegsAnim(state, LegsAnim.swim);
        return;
    }

    // if not trying to move
    if (cmd.forwardmove == 0 and cmd.rightmove == 0) {
        if (state.xyspeed < 5) {
            state.bob_cycle = 0; // start at beginning of cycle again
            if (state.pm_flags & PMF_DUCKED != 0) {
                continueLegsAnim(state, LegsAnim.idlecr);
            } else {
                continueLegsAnim(state, LegsAnim.idle);
            }
        }
        return;
    }

    var footstep = false;
    var bobmove: f32 = 0;

    if (state.pm_flags & PMF_DUCKED != 0) {
        bobmove = 0.5; // ducked characters bob much faster
        if (state.pm_flags & PMF.BACKWARDS_RUN != 0) {
            continueLegsAnim(state, LegsAnim.backcr);
        } else {
            continueLegsAnim(state, LegsAnim.walkcr);
        }
        // ducked characters never play footsteps
    } else {
        // BUTTON_WALKING not modeled: always run
        bobmove = 0.4; // faster speeds bob faster
        if (state.pm_flags & PMF.BACKWARDS_RUN != 0) {
            continueLegsAnim(state, LegsAnim.back);
        } else {
            continueLegsAnim(state, LegsAnim.run);
        }
        footstep = true;
    }

    // check for footstep / splash sounds
    const old = state.bob_cycle;
    const advanced: i32 = @intFromFloat(@as(f32, @floatFromInt(old)) + bobmove * @as(f32, @floatFromInt(pml.msec)));
    state.bob_cycle = advanced & 255;

    // if we just crossed a cycle boundary, play an appropriate footstep event
    if (((old + 64) ^ (state.bob_cycle + 64)) & 128 != 0) {
        if (state.waterlevel == 0) {
            // on ground will only play sounds if running
            if (footstep and !state.no_footsteps) {
                addEvent(state, footstepForSurface(pml.ground_trace.surface_flags));
            }
        } else if (state.waterlevel == 1) {
            addEvent(state, Event.footsplash); // splashing
        } else if (state.waterlevel == 2) {
            addEvent(state, Event.swim); // wading / swimming at surface
        }
        // waterlevel == 3: no sound when completely underwater
    }
}

/// `PM_WaterEvents` (bg_pmove.c:1428) — generate sound events for entering
/// and leaving water.
pub fn waterEvents(state: *State, pml: *Pml) void {
    // if just entered a water volume, play a sound
    if (pml.previous_waterlevel == 0 and state.waterlevel != 0) addEvent(state, Event.water_touch);
    // if just completely exited a water volume, play a sound
    if (pml.previous_waterlevel != 0 and state.waterlevel == 0) addEvent(state, Event.water_leave);
    // check for head just going under water
    if (pml.previous_waterlevel != 3 and state.waterlevel == 3) addEvent(state, Event.water_under);
    // check for head just coming out of water
    if (pml.previous_waterlevel == 3 and state.waterlevel != 3) addEvent(state, Event.water_clear);
}

/// `PM_GroundTraceMissed` (bg_pmove.c:1068) — transition into freefall.
pub fn groundTraceMissed(state: *State, pml: *Pml, cmd: Cmd, tf: TraceFn) void {
    if (state.ground_entity != ENTITYNUM_NONE) {
        var point = state.origin;
        point[2] -= 64;
        var tr = TraceResult{};
        tf(&tr, state.origin, state.mins, state.maxs, point, state.client_num, state.tracemask);
        if (tr.fraction == 1.0) {
            if (cmd.forwardmove >= 0) state.pm_flags &= ~PMF.BACKWARDS_JUMP else state.pm_flags |= PMF.BACKWARDS_JUMP;
        }
    }
    state.ground_entity = ENTITYNUM_NONE;
    pml.ground_plane = false;
    pml.walking = false;
}

/// `PM_GroundTrace` (bg_pmove.c:1106).  `PM_CorrectAllSolid` and
/// `PM_CrashLand` (landing damage) are omitted — the allsolid case simply
/// leaves the prior ground state, and landing timers are not set.
pub fn groundTrace(state: *State, pml: *Pml, cmd: Cmd, tf: TraceFn) void {
    var point = state.origin;
    point[2] -= 0.25;
    var tr = TraceResult{};
    tf(&tr, state.origin, state.mins, state.maxs, point, state.client_num, state.tracemask);
    pml.ground_trace = tr;

    if (tr.allsolid) return; // simplified: leave prior state

    if (tr.fraction == 1.0) {
        groundTraceMissed(state, pml, cmd, tf);
        return;
    }

    // getting thrown off the ground
    if (state.velocity[2] > 0 and dot(state.velocity, tr.plane_normal) > 10) {
        if (cmd.forwardmove >= 0) state.pm_flags &= ~PMF.BACKWARDS_JUMP else state.pm_flags |= PMF.BACKWARDS_JUMP;
        state.ground_entity = ENTITYNUM_NONE;
        pml.ground_plane = false;
        pml.walking = false;
        return;
    }

    // too steep to walk on
    if (tr.plane_normal[2] < MIN_WALK_NORMAL) {
        state.ground_entity = ENTITYNUM_NONE;
        pml.ground_plane = true;
        pml.walking = false;
        return;
    }

    pml.ground_plane = true;
    pml.walking = true;

    // hitting solid ground ends a waterjump
    if (state.pm_flags & PMF_TIME_WATERJUMP != 0) {
        state.pm_flags &= ~(PMF_TIME_WATERJUMP | PMF_TIME_LAND);
        state.pm_time = 0;
    }

    if (state.ground_entity == ENTITYNUM_NONE and pml.previous_velocity[2] < -200) {
        state.pm_flags |= PMF_TIME_LAND;
        state.pm_time = 250;
    }

    // just hit the ground: crash-land events + landing animation
    if (state.ground_entity == ENTITYNUM_NONE) {
        crashLand(state, pml);
    }

    state.ground_entity = tr.entity;
    state.been_grounded = true;
}

/// `PM_SetWaterLevel` (bg_pmove.c:1204).
pub fn setWaterLevel(state: *State, pc: PointContentsFn) void {
    state.waterlevel = 0;
    state.watertype = 0;

    var point = state.origin;
    point[2] = state.origin[2] + MINS_Z + 1;
    var cont = pc(point, state.client_num);
    if (water_debug) std.debug.print("WATER feet=({d:.4},{d:.4},{d:.4}) cont={d} origin_z={d:.4}\n", .{ point[0], point[1], point[2], cont, state.origin[2] });

    if (cont & MASK_WATER != 0) {
        const sample2 = @as(f32, @floatFromInt(state.viewheight)) - MINS_Z;
        const sample1 = sample2 / 2;
        state.watertype = cont;
        state.waterlevel = 1;
        point[2] = state.origin[2] + MINS_Z + sample1;
        cont = pc(point, state.client_num);
        if (cont & MASK_WATER != 0) {
            state.waterlevel = 2;
            point[2] = state.origin[2] + MINS_Z + sample2;
            cont = pc(point, state.client_num);
            if (cont & MASK_WATER != 0) state.waterlevel = 3;
        }
    }
}

/// `PM_CheckWaterJump` — leap from chest-deep water onto a low ledge ahead.
/// Returns true when the jump was launched.  Q3-lineage conditions: chest-
/// deep water (waterlevel 2), jump pressed (upmove > 10), swimming toward
/// the shore (forwardmove > 0), not already jumping, water at the take-off
/// spot 3 units ahead, a solid ledge within 5 units ahead, and at least 24
/// units of headroom above the ledge impact.
pub fn checkWaterJump(
    state: *State,
    cmd: Cmd,
    forward: Vec3,
    p: Params,
    tf: TraceFn,
    pc: PointContentsFn,
) bool {
    if (state.waterlevel != 2) return false;
    if (cmd.upmove <= 10) return false;
    if (cmd.forwardmove <= 0) return false;
    if (state.pm_flags & PMF_TIME_WATERJUMP != 0) return false;

    // Flat forward — pitch must not push the launch into the floor/ceiling.
    var ff: Vec3 = .{ forward[0], forward[1], 0 };
    if (normalize(&ff) < 0.001) return false;

    // Take-off spot just ahead of the player.
    const point: Vec3 = .{
        state.origin[0] + 3 * ff[0],
        state.origin[1] + 3 * ff[1],
        state.origin[2],
    };

    // Water must be present at the take-off spot's feet.
    const foot: Vec3 = .{ point[0], point[1], point[2] + MINS_Z + 1 };
    if (pc(foot, state.client_num) & MASK_WATER == 0) return false;

    // A solid ledge within 5 units ahead — otherwise it is open water.
    var wall = TraceResult{};
    const wall_end: Vec3 = .{ point[0] + 5 * ff[0], point[1] + 5 * ff[1], point[2] };
    tf(&wall, point, state.mins, state.maxs, wall_end, state.client_num, CONTENTS_SOLID);
    if (wall.fraction >= 1.0) return false;

    // Headroom: the bbox must be able to rise 24 units from the impact.
    var up = TraceResult{};
    const up_end: Vec3 = .{ wall.endpos[0], wall.endpos[1], wall.endpos[2] + 24 };
    tf(&up, wall.endpos, state.mins, state.maxs, up_end, state.client_num, CONTENTS_SOLID);
    if (up.fraction < 1.0) return false;

    // Launch: 250 u/s flat forward + 250 u/s up.
    state.velocity[0] = ff[0] * 250;
    state.velocity[1] = ff[1] * 250;
    state.velocity[2] = 250;
    state.pm_flags |= PMF_TIME_WATERJUMP;
    state.pm_time = p.waterjump_time;
    return true;
}

/// `PM_WaterJump` — the airborne arc after a waterjump launch: gravity plus
/// bounce-slide, no user control.  Hitting solid ground clears the flag in
/// `groundTrace`; the timer is the backstop via `dropTimers`.
fn waterJumpMove(state: *State, tf: TraceFn, frametime: f32) void {
    var impact_speed: f32 = 0;
    _ = slideMove(state, tf, frametime, true, false, zero3, &impact_speed);
}

/// `PM_CheckDuck` (bg_pmove.c:1248) — sets mins/maxs/viewheight.
pub fn checkDuck(state: *State, cmd: Cmd, tf: TraceFn) void {
    if (state.invulnerability) {
        if (state.invul_expand) {
            state.mins = .{ -INVUL_RADIUS, -INVUL_RADIUS, -INVUL_RADIUS };
            state.maxs = .{ INVUL_RADIUS, INVUL_RADIUS, INVUL_RADIUS };
        } else {
            state.mins = .{ -PLAYER_WIDTH, -PLAYER_WIDTH, MINS_Z };
            state.maxs = .{ PLAYER_WIDTH, PLAYER_WIDTH, 16 };
        }
        state.pm_flags |= PMF_DUCKED;
        state.viewheight = CROUCH_VIEWHEIGHT;
        return;
    }
    state.pm_flags &= ~PMF_INVULEXPAND;

    state.mins[0] = -PLAYER_WIDTH;
    state.mins[1] = -PLAYER_WIDTH;
    state.maxs[0] = PLAYER_WIDTH;
    state.maxs[1] = PLAYER_WIDTH;
    state.mins[2] = MINS_Z;

    if (@as(PmType, @fromBackingInt(@intCast(state.pm_type))) == .dead) {
        // URT keeps the FULL player box for the death camera — its
        // traces report maxs.z=45, not q3's DEAD_HEIGHT(-8).  Only the
        // viewheight follows the dead body, and the trace mask switches
        // to the death-cam contents clip (SOLID|MIST).
        state.viewheight = DEAD_VIEWHEIGHT;
        state.tracemask = 65537;
        return;
    }

    if (cmd.upmove < 0) {
        state.pm_flags |= PMF_DUCKED; // duck
    } else if (state.pm_flags & PMF_DUCKED != 0) {
        // try to stand up
        state.maxs[2] = DEFAULT_HEIGHT;
        var tr = TraceResult{};
        tf(&tr, state.origin, state.mins, state.maxs, state.origin, state.client_num, state.tracemask);
        if (!tr.allsolid) state.pm_flags &= ~PMF_DUCKED;
    }

    if (state.pm_flags & PMF_DUCKED != 0) {
        state.maxs[2] = CROUCH_HEIGHT;
        state.viewheight = CROUCH_VIEWHEIGHT;
    } else {
        state.maxs[2] = DEFAULT_HEIGHT;
        state.viewheight = DEFAULT_VIEWHEIGHT;
    }
}

/// `PM_DropTimers` (bg_pmove.c:1761).
pub fn dropTimers(state: *State, msec: i32) void {
    if (state.pm_time != 0) {
        if (msec >= state.pm_time) {
            state.pm_flags &= ~PMF_ALL_TIMES;
            state.pm_time = 0;
        } else {
            state.pm_time -= msec;
        }
    }
    if (state.legs_timer > 0) {
        state.legs_timer -= msec;
        if (state.legs_timer < 0) state.legs_timer = 0;
    }
    if (state.torso_timer > 0) {
        state.torso_timer -= msec;
        if (state.torso_timer < 0) state.torso_timer = 0;
    }
}

/// The per-frame movement context.  Unlike the earlier hand-fed version, the
/// ground/water state is now computed inside `pmoveSingle` via the trace and
/// pointcontents callbacks, so a single call is end-to-end runnable.
pub const Context = struct {
    state: *State,
    cmd: *Cmd,
    params: Params,
    msec: i32,
    viewangles: Vec3,
    flight_powerup: bool,
    trace: TraceFn,
    pointcontents: PointContentsFn,
};

/// Mirrors the core of `PmoveSingle` (bg_pmove.c:1835): clears results,
/// derives the frame time, computes water level / duck box / ground trace, then
/// routes to the movement mode and drops timers.  Cosmetic subsystems
/// (animation, footsteps, weapon, water events) remain out of scope.
pub fn pmoveSingle(ctx: Context) void {
    const st = ctx.state;
    var pml = Pml{};

    // clear results
    st.waterlevel = 0;
    st.watertype = 0;

    // make sure walking button is clear if running (proxy no-footstep cheat)
    if (@abs(@as(i32, ctx.cmd.forwardmove)) > 64 or @abs(@as(i32, ctx.cmd.rightmove)) > 64) {
        // BUTTON_WALKING cleared — not modeled here beyond the guard.
    }

    // determine the time
    pml.msec = @max(1, @min(200, ctx.msec));
    pml.frametime = @as(f32, @floatFromInt(pml.msec)) * 0.001;
    pml.previous_velocity = st.velocity;
    pml.previous_origin = st.origin;

    if (debug_dump) {
        const v = st.velocity;
        std.debug.print("PM pm_type={d} walk={d} v=({d:.1},{d:.1},{d:.1}) ang={d:.1} yaw={d:.1}\n", .{
            st.pm_type,                            @intFromBool(false),          v[0], v[1], v[2],
            std.math.atan2(v[1], v[0]) * 57.29578, ctx.viewangles[1] * 57.29578,
        });
    }

    var forward: Vec3 = undefined;
    var right: Vec3 = undefined;
    var up: Vec3 = undefined;
    angleVectors(ctx.viewangles, &forward, &right, &up);
    if (debug_dump) {
        std.debug.print("PMYAW viewangles[1]={d:.6} rad fwd=({d:.6},{d:.6}) right=({d:.6},{d:.6})\n", .{
            ctx.viewangles[1], forward[0], forward[1], right[0], right[1],
        });
    }

    // PM_DEAD and above: no user movement input
    if (@as(PmType, @fromBackingInt(@intCast(st.pm_type))) == .dead or st.pm_type > @backingInt(PmType.dead)) {
        ctx.cmd.forwardmove = 0;
        ctx.cmd.rightmove = 0;
        ctx.cmd.upmove = 0;
    }

    switch (@as(PmType, @fromBackingInt(@intCast(st.pm_type)))) {
        .spectator => {
            flyMove(st, ctx.cmd.*, ctx.params, pml.frametime, forward, right, ctx.trace);
            dropTimers(st, pml.msec);
            return;
        },
        .noclip => {
            noclipMove(st, ctx.cmd.*, ctx.params, pml.frametime, forward, right);
            dropTimers(st, pml.msec);
            return;
        },
        .freeze, .intermission, .spintermission => return,
        .dead => {
            // EXPERIMENT (reverted): q3 PM_DeadMove shape — kept for
            // reference; the differential runs showed the oracle's
            // death-cam behaves closer to the full normal pipeline for
            // the first frames.  Falls through via .normal below.
            // No gravity: the URT death camera GLIDES inertially — slide
            // clipping alone steers it (oracle keeps the ejection velocity
            // constant frame after frame; adding gravity would grow the
            // tangential by g*dt*sin(theta) each tick).
            if (dead_gravity_slide) {
                // The death camera's THINK phase is probes only — the
                // slide (and the part-gravity velocity model) moved to
                // qagame_native.deathCameraPhase in the run frame, per
                // the oracle's RUN_FRAME trace layout.
                // Death-think trap layout (oracle): PC PC PC probe PC move
                // probe PC — three content probes, a 0.25 ground probe,
                // another content read, the single glide trace, the post-
                // move ground probe and a final content read.
                {
                    // Lead content reads = 1 + (on a slope) + (sliding).
                    // Measured across all four dmg oracles: flat maps stay
                    // at 1 every dead think; mandolin (sloped spawn) shows
                    // 2 while the corpse is settled-but-not-sliding
                    // (CT#36/37) and 3 from the slide's first frame (CT#38+).
                    const slope = @abs(st.ground_normal[0]) > 1e-6 or @abs(st.ground_normal[1]) > 1e-6;
                    // On a slope the corpse camera keeps the mid-height
                    // read (+1) from its third dead think on (mandolin
                    // CT#36/37 lead 2, CT#38+ lead 3); flat maps never
                    // grow past the single foot read (all dmg oracles).
                    st.dead_thinks +%= 1;
                    const gliding = slope and st.dead_thinks >= 2;
                    const lead: usize = 1 + @as(usize, @intFromBool(slope)) + @as(usize, @intFromBool(gliding));

                    var h: usize = 0;
                    while (h < lead) : (h += 1) {
                        var pt = st.origin;
                        pt[2] = st.origin[2] + @as(f32, @floatFromInt(@as(i32, @intCast(h)))) * 16 - 23;
                        _ = ctx.pointcontents(pt, st.client_num);
                    }
                }
                st.waterlevel = 0;
                st.watertype = 0;
                groundTrace(st, &pml, ctx.cmd.*, ctx.trace);
                st.ground_normal = pml.ground_trace.plane_normal;
                // Dead-camera velocity law (watchpoint-proven, frame
                // stamped): starting with the THIRD dead think (oracle
                // CT#38; the first two thinks run no chain) the QVM
                // recomputes ps.velocity from THIS think's ground plane
                // as the unit downslope direction scaled to 12/s:
                //     t = clip((0,0,-12), n);  v = t/|t| * 12
                // Flat planes clip to the zero vector (firingrange
                // camera snaps v=0 every think).  Recomputed fresh —
                // nothing carries across thinks.
                if (st.dead_thinks >= 2) {
                    const n = pml.ground_trace.plane_normal;
                    const dote = -12.0 * n[2] * 1.001;
                    const t: [3]f32 = .{ -n[0] * dote, -n[1] * dote, -12.0 - n[2] * dote };
                    const m = @sqrt(t[0] * t[0] + t[1] * t[1] + t[2] * t[2]);
                    if (m < 1.0) {
                        // Flat plane: the clip leaves only the +0.012
                        // overClip residue — not a slide direction.  The
                        // oracle's camera rests inert (snaps v=0, no glide
                        // traces, no mid read on all three flat maps).
                        st.velocity = zero3;
                    } else if (!st.cam_airborne and (st.dead_thinks == 2 or pml.ground_trace.fraction <= 0.05)) {
                        // Bedded against the plane: the camera is pinned
                        // to the plane-constrained speed of exactly 12.
                        st.velocity = [3]f32{ t[0] * (12.0 / m), t[1] * (12.0 / m), t[2] * (12.0 / m) };
                    } else {
                        // Clear of the surface (fraction > 0.05 — the SAME
                        // threshold that switches the mid waterlevel read
                        // off at CT#43): the step accumulates.
                        //
                        // This is the port's weakest death-camera law and the
                        // note here used to claim the growth "decays via the
                        // glide's plane clips", which is false — measured
                        // camera |v| per think on ut4_mandolin:
                        //
                        //   oracle  12.0 12.0 17.5 21.3 23.9 26.0 27.6 28.8
                        //           29.7 ... settling at ~28.5-29.1 from think
                        //           48 on; increments 5.5, 3.8, 2.6, 2.1 (ratio
                        //           ~0.7 per think, i.e. a saturating speed)
                        //   port    12.0 12.0 17.4 23.1 28.7 34.3 39.9 45.6
                        //           ... growing linearly by ~5.6/think to 83 by
                        //           think 59 (+32 % by think 45)
                        //
                        // Both agree exactly through think 41 (|v| = 12.0 on
                        // every dead think, so the downslope pinning law is
                        // right) and start apart at think 42-43.  The extra
                        // speed is what drives the camera into geometry the
                        // oracle glides past (18 trace-shape deltas on this
                        // map's dmg run).
                        //
                        // Tested and rejected as the mechanism: clipping the
                        // summed velocity back into this think's plane.  It is
                        // arithmetically inert here — `t` is already in the
                        // plane and `v` nearly so, so the clip removes nothing
                        // — and on the one think where it does bite it lets the
                        // camera leave the surface entirely (|v| = 1280), which
                        // trades 18 shape deltas for 2 missing traps and 35
                        // value diffs.  The oracle's saturation is a property of
                        // how that velocity is rebuilt each think (its direction
                        // also swings ~55 deg across the same window, x from
                        // -21 to -17 while y goes -9.5 to -23.5, which a
                        // carried-over-and-extended vector does not do), not of
                        // a clip after the fact.
                        // The QVM dead think adds the clipped gravity
                        // step T3 TWICE per think (its pmove pump runs the
                        // gravity pass on the cmd stamp twice — the sync
                        // double-call seen on death frames):
                        // CT#44 v = unit(T3)·12 + 2·T3 = (-15.55,-6.75,
                        // -3.82) matches the oracle glide step (-0.78,
                        // -0.34,-0.19)/0.05 to 0.03.  The glide's plane
                        // clips bound the growth (no artificial drag).
                        st.velocity = [3]f32{
                            st.velocity[0] + 2 * t[0],
                            st.velocity[1] + 2 * t[1],
                            st.velocity[2] + 2 * t[2],
                        };
                        st.cam_airborne = true;
                    }
                }
                // The mid-height water recheck fires while the camera
                // both has a live glide vector AND its ground trace is
                // bedded into the surface (fraction <= 0.05): mandolin
                // CT#38..42 (f = 0.0000..0.0429, probes) vs CT#43+
                // (f = 0.0537+ as the slide steepens, silent).
                // The mid read fires only when the camera actually SLIDES
                // (horizontal component nonzero — on a flat plane the clip
                // leaves only the +0.012 overClip residue, which the oracle
                // never probes), AND the hull is bedded (fraction <= 0.05).
                const v_slide = st.velocity[0] != 0 or st.velocity[1] != 0;
                if (v_slide and pml.ground_trace.fraction <= 0.05) {
                    var pt = st.origin;
                    pt[2] -= 7;
                    _ = ctx.pointcontents(pt, st.client_num);
                }
                // PM_SlideMove loop (never when v == 0: the death frame
                // emits no move trace).  Trace the full step; on a hit,
                // advance to the impact, clip v to the plane and RE-TRACE
                // the remaining time (q3's 4-plane loop) — the oracle's
                // extra glide traces at CT#43+ (the ledge run) are exactly
                // these re-traces.  While the hull rides the plane
                // parallel (fraction 1) the loop is a single trace.
                const speed2 = st.velocity[0] * st.velocity[0] + st.velocity[1] * st.velocity[1] + st.velocity[2] * st.velocity[2];
                if (speed2 > 0) {
                    var o = st.origin;
                    var ft = pml.frametime;
                    var hit = false;
                    var si: usize = 0;
                    while (si < 4) : (si += 1) {
                        var mv = TraceResult{};
                        const end = [3]f32{ o[0] + st.velocity[0] * ft, o[1] + st.velocity[1] * ft, o[2] + st.velocity[2] * ft };
                        ctx.trace(&mv, o, st.mins, st.maxs, end, st.client_num, st.tracemask);
                        if (mv.fraction >= 1.0) {
                            o = end;
                            break;
                        }
                        if (mv.allsolid or mv.start_solid) {
                            st.velocity = zero3;
                            break;
                        }
                        hit = true;
                        // A zero-fraction hit means the hull is already touching the
                        // surface it hit: endpos == start, the clip is the only real
                        // effect, and re-tracing from the same place with the same
                        // remaining time emits the identical trace again (up to four
                        // times per think, then again next think — the stall the
                        // oracle never shows).  q3's PM_SlideMove breaks on this case
                        // rather than looping.
                        if (mv.fraction <= 0.0) {
                            st.velocity = clipVelocity(st.velocity, mv.plane_normal, OVERCLIP);
                            break;
                        }
                        o = mv.endpos;
                        st.velocity = clipVelocity(st.velocity, mv.plane_normal, OVERCLIP);
                        ft -= ft * mv.fraction;
                    }
                    st.dead_contact_last = hit;
                    st.origin = o;
                }
                groundTrace(st, &pml, ctx.cmd.*, ctx.trace);
                st.ground_normal = pml.ground_trace.plane_normal;
                {
                    // Trailing waterlevel reads: the foot probe always
                    // runs; on flat ground the pair is skipped (the foot
                    // read already sees the same contents as the body —
                    // the three flat dmg oracles end every dead think with
                    // exactly ONE content read), while a sloped corpse bed
                    // reads all three (mandolin).
                    const slope_now = @abs(st.ground_normal[0]) > 1e-6 or @abs(st.ground_normal[1]) > 1e-6;
                    const ntrail: usize = if (slope_now) 3 else 1;
                    const offs = [3]f32{ -23, -7, 9 };
                    var ti: usize = 0;
                    while (ti < ntrail) : (ti += 1) {
                        var pt = st.origin;
                        pt[2] += offs[ti];
                        _ = ctx.pointcontents(pt, st.client_num);
                    }
                }
                return;
            }
        },
        .normal => {},
    }

    // Drop the interference timers BEFORE the ground trace, as `PM_DropTimers`
    // sits at the head of the reference's frame (bg_pmove is not in this tree,
    // but the recorded pm_time sequence pins the order): the oracle shows
    // pm_time 250 on the landing think itself, then 200, 150, 100, 50, 0 on the
    // five thinks after it (ut4_mandolin ffa f41..f46).  With the drop at the
    // tail -- as this function had it -- the landing think sets 250 and
    // immediately subtracts its own 50, so every frame of the run carries 200
    // where the oracle carries 250.  Origin/velocity are unaffected on frames
    // where `pm_time != 0` replaces velocity with primal_velocity, which is why
    // the offset hid behind bit-exact velocities for so long.
    //
    // Placed after the mode switch so the spectator and noclip branches keep
    // their single drop rather than dropping twice.
    dropTimers(st, pml.msec);

    // set watertype and waterlevel
    setWaterLevel(st, ctx.pointcontents);
    if (dead_gravity_slide and
        @as(PmType, @fromBackingInt(@intCast(st.pm_type))) == .dead)
    {
        // The part-411 integrator must not take the water path (the
        // death-cam mask makes the content probes report submerged).
        st.waterlevel = 0;
        st.watertype = 0;
    }
    pml.previous_waterlevel = st.waterlevel;

    // set mins, maxs, viewheight
    checkDuck(st, ctx.cmd.*, ctx.trace);

    // set groundentity / groundPlane / walking
    groundTrace(st, &pml, ctx.cmd.*, ctx.trace);
    st.ground_normal = pml.ground_trace.plane_normal;

    // check for water jump — launched here so the velocity takes effect this frame
    _ = checkWaterJump(st, ctx.cmd.*, forward, ctx.params, ctx.trace, ctx.pointcontents);

    // mode selection by powerup / water / ground state
    if (debug_dump) {
        std.debug.print("DISPATCH walking={d} waterlevel={d} upmove={d} ground_entity={d} pm_flags=0x{x} v=({d:.1},{d:.1},{d:.1})\n", .{
            @intFromBool(pml.walking),
            st.waterlevel,
            ctx.cmd.upmove,
            st.ground_entity,
            st.pm_flags,
            st.velocity[0],
            st.velocity[1],
            st.velocity[2],
        });
    }
    if (ctx.flight_powerup) {
        flyMove(st, ctx.cmd.*, ctx.params, pml.frametime, forward, right, ctx.trace);
    } else if (st.pm_flags & PMF_TIME_WATERJUMP != 0) {
        waterJumpMove(st, ctx.trace, pml.frametime);
    } else if (st.waterlevel > 1) {
        waterMove(st, ctx.cmd.*, ctx.params, pml.frametime, forward, right, pml.ground_plane, pml.ground_trace.plane_normal, ctx.trace);
    } else if (pml.walking) {
        _ = walkMove(st, ctx.cmd, ctx.params, pml.frametime, forward, right, .{ .plane_normal = pml.ground_trace.plane_normal, .surface_flags = pml.ground_trace.surface_flags }, ctx.trace);
    } else {
        const n = st.last_wall_normal;
        const can_wall_jump = n[0] != 0 or n[1] != 0;
        airMove(st, ctx.cmd.*, ctx.params, pml.frametime, forward, right, pml.ground_plane, pml.ground_trace.plane_normal, ctx.trace, true, can_wall_jump);
    }

    // post-move: refresh ground + water, drop timers
    groundTrace(st, &pml, ctx.cmd.*, ctx.trace);
    st.ground_normal = pml.ground_trace.plane_normal;
    // The oracle re-settles after the move in *both* shapes: the steady
    // think is `GND slide TRIG SOLID THIN VEL GND slide` and the spawn
    // completion is `GND slide DOWN64 TRIG SOLID VEL GND slide DOWN64`.
    // The trailing feet-probe + step-slide mirror the pre-move pair so the
    // body is pressed against the map both before and after it moves.
    if (!pml.walking) {
        var settle_dir: Vec3 = .{ forward[0], forward[1], 0 };
        _ = normalize(&settle_dir);
        stepSlideMoveURT(st, ctx.trace, settle_dir, 1);
        // Re-read the latch rather than reusing airMove's copy: the post-move
        // groundTrace above may have just landed the player, and the oracle's
        // landing think (t25) drops the trailing DOWN64 for exactly that
        // reason, while t23/t24 (still falling) keep it.
        if (ctx.params.spawn_shape or !st.been_grounded) longDownTraceURT(st, ctx.trace);
    }
    setWaterLevel(st, ctx.pointcontents);

    // cosmetic: footstep cycle + water enter/leave events
    footsteps(st, &pml, ctx.cmd.*);
    waterEvents(st, &pml);
}

/// `PM_FlyMove` (bg_pmove.c:559) — spectator / flight-powerup free movement.
pub fn flyMove(
    state: *State,
    cmd: Cmd,
    p: Params,
    frametime: f32,
    forward: Vec3,
    right: Vec3,
    trace: ?TraceFn,
) void {
    // NOTE: q3 PM_SpectatorMove performs NO friction — pure accelerate +
    // clip + slide (verified against the URT death-cam: constant drift
    // velocity under PM_SPECTATOR).
    const scale_f = cmdScale(cmd, state.speed);
    const fmove: f32 = @floatFromInt(cmd.forwardmove);
    const smove: f32 = @floatFromInt(cmd.rightmove);
    var wishvel = add(scale(forward, fmove), scale(right, smove));
    wishvel[2] += @as(f32, @floatFromInt(cmd.upmove));
    var wishdir = wishvel;
    const wishspeed = normalize(&wishdir) * scale_f;
    accelerate(state, wishdir, wishspeed, p.accelerate, frametime);
    if (trace) |tf| {
        var impact: f32 = 0;
        _ = slideMove(state, tf, frametime, false, false, zero3, &impact);
    }
}

// ---------------------------------------------------------------------------
// Tests — golden values computed from the GPL formulas.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "vector helpers" {
    try testing.expectEqual(@as(f32, 14.0), dot(.{ 1, 2, 3 }, .{ 4, 5, 0 }));
    try testing.expectApproxEqAbs(@as(f32, 5.0), length(.{ 3, 4, 0 }), 1e-6);
    var v: Vec3 = .{ 0, 3, 4 };
    try testing.expectApproxEqAbs(@as(f32, 5.0), normalize(&v), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.6), v[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.8), v[2], 1e-6);
    var z: Vec3 = .{ 0, 0, 0 };
    try testing.expectEqual(@as(f32, 0), normalize(&z));
    try testing.expectEqualSlices(f32, &zero3, &z);
}

test "cmdScale straight ahead full" {
    // forwardmove=127, speed=320 -> 320*127/(127*127) = 320/127
    const s = cmdScale(.{ .forwardmove = 127 }, 320);
    try testing.expectApproxEqAbs(@as(f32, 320.0 / 127.0), s, 1e-5);
}

test "cmdScale diagonal no sqrt2 distortion" {
    // forward=127 right=127: max=127 total=127*sqrt2 -> scale = 320/(127*sqrt2)
    const s = cmdScale(.{ .forwardmove = 127, .rightmove = 127 }, 320);
    try testing.expectApproxEqAbs(@as(f32, 320.0 / (127.0 * std.math.sqrt2)), s, 1e-5);
}

test "cmdScale zero input" {
    try testing.expectEqual(@as(f32, 0), cmdScale(.{}, 320));
}

test "accelerate from rest" {
    var st = State{ .velocity = zero3 };
    // wishdir=(1,0,0) wishspeed=100 accel=10 frametime=0.05 -> accelspeed=50
    accelerate(&st, .{ 1, 0, 0 }, 100, 10, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 50.0), st.velocity[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.0), st.velocity[1], 1e-6);
}

test "accelerate clamps at wishspeed" {
    var st = State{ .velocity = .{ 90, 0, 0 } };
    // currentspeed=90 addspeed=10 accelspeed=50 -> clamped to 10 -> vel=100
    accelerate(&st, .{ 1, 0, 0 }, 100, 10, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 100.0), st.velocity[0], 1e-4);
}

test "accelerate no-op when already faster" {
    var st = State{ .velocity = .{ 150, 0, 0 } };
    accelerate(&st, .{ 1, 0, 0 }, 100, 10, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 150.0), st.velocity[0], 1e-6);
}

test "clipVelocity into wall" {
    // in=(100,0,0) normal=(1,0,0) overbounce=2: backoff=100>0 -> /2=50 -> out=(50,0,0)
    const out = clipVelocity(.{ 100, 0, 0 }, .{ 1, 0, 0 }, 2);
    try testing.expectApproxEqAbs(@as(f32, 50.0), out[0], 1e-5);
}

test "clipVelocity away from wall (negative backoff)" {
    // in=(-100,0,0) normal=(1,0,0): backoff=-100<0 -> *2=-200 -> out=(100,0,0)
    const out = clipVelocity(.{ -100, 0, 0 }, .{ 1, 0, 0 }, 2);
    try testing.expectApproxEqAbs(@as(f32, 100.0), out[0], 1e-5);
}

test "friction stops slow player" {
    var st = State{ .velocity = .{ 0.5, 0, 0 }, .waterlevel = 0 };
    friction(&st, .{}, 0.05, true, false, false, false);
    try testing.expectEqual(@as(f32, 0), st.velocity[0]);
    try testing.expectEqual(@as(f32, 0), st.velocity[1]);
}

test "friction ground slows moving player" {
    var st = State{ .velocity = .{ 100, 0, 0 }, .waterlevel = 0 };
    // speed=100 control=100 drop=100*4*0.05=20 newspeed=(100-20)/100=0.8 -> 80
    friction(&st, .{}, 0.05, true, false, false, false);
    try testing.expectApproxEqAbs(@as(f32, 80.0), st.velocity[0], 1e-4);
}

test "UrT 4.3 movement constants verified from cgame bytecode" {
    // These exact float bit patterns were found as OP_CONST immediates in the
    // cgame pmove functions (func40667 + siblings).  If UrT had retuned any,
    // the GPL value would be absent and a different immediate present.
    const p = Params{};
    try testing.expectEqual(@as(f32, 100.0), p.stopspeed);
    // The pm_accelerate cvar is 5.0 (global 0x52c4), but the grounded
    // walk never uses it directly: the bytecode feeds PM_Accelerate
    // `pm_friction + 0.05` (func43626: local76 = [52d8] + 0.05), i.e.
    // 4.05, whenever wishspeed <= the speed cvar.  walkMove reproduces
    // that coupling; this field keeps the raw cvar value.
    try testing.expectEqual(@as(f32, 5.0), p.accelerate);
    try testing.expectEqual(@as(f32, 1.0), p.air_accelerate);
    try testing.expectEqual(@as(f32, 4.0), p.water_accelerate);
    try testing.expectEqual(@as(f32, 8.0), p.fly_accelerate);
    // The GPL default is 6.0, but the running qagame caches pm_friction as
    // 4.0 (global 0x52d8 = 4.0 at every grounded think), and the oracle's
    // walk loses exactly 20.0 units/frame (100 * 4 * 0.05), not 30.
    try testing.expectEqual(@as(f32, 4.0), p.friction);
    try testing.expectEqual(@as(f32, 1.0), p.water_friction);
    try testing.expectEqual(@as(f32, 3.0), p.flight_friction);
    try testing.expectEqual(@as(f32, 5.0), p.spectator_friction);
    try testing.expectEqual(@as(f32, 0.25), p.duck_scale);
    try testing.expectEqual(@as(f32, 0.5), p.swim_scale);
}

test "noclip move integrates position" {
    var st = State{ .velocity = zero3, .origin = zero3, .speed = 320 };
    const fwd: Vec3 = .{ 1, 0, 0 };
    const right: Vec3 = .{ 0, 1, 0 };
    // one frame of full forward: accel 10*0.05*320=160 but wishspeed=320*... let's just check it moves +x
    noclipMove(&st, .{ .forwardmove = 127 }, .{}, 0.05, fwd, right);
    try testing.expect(st.velocity[0] > 0);
    try testing.expect(st.origin[0] > 0);
    try testing.expectApproxEqAbs(@as(f32, 0), st.velocity[1], 1e-6);
}

test "checkJump sets vertical velocity and flags" {
    var st = State{ .velocity = .{ 10, 0, 0 }, .pm_flags = 0 };
    var cmd = Cmd{ .upmove = 127, .forwardmove = 50 };
    const r = checkJump(&st, &cmd);
    try testing.expect(std.meta.activeTag(r) == .jumped);
    try testing.expectEqual(JUMP_VELOCITY, st.velocity[2]);
    try testing.expectEqual(ENTITYNUM_NONE, st.ground_entity);
    try testing.expect(st.pm_flags & PMF.JUMP_HELD != 0);
    try testing.expect(st.pm_flags & PMF.BACKWARDS_JUMP == 0); // forwardmove >= 0
}

test "checkJump backwards when forwardmove negative" {
    var st = State{};
    var cmd = Cmd{ .upmove = 127, .forwardmove = -50 };
    const r = checkJump(&st, &cmd);
    try testing.expect(std.meta.activeTag(r) == .jumped);
    try testing.expect(st.pm_flags & PMF.BACKWARDS_JUMP != 0);
}

test "checkJump requires upmove >= 10" {
    var st = State{};
    var cmd = Cmd{ .upmove = 9 };
    try testing.expect(std.meta.activeTag(checkJump(&st, &cmd)) == .no);
    try testing.expectEqual(@as(f32, 0), st.velocity[2]);
}

test "checkJump held blocks re-jump and clears upmove" {
    var st = State{ .pm_flags = PMF.JUMP_HELD };
    var cmd = Cmd{ .upmove = 127 };
    try testing.expect(std.meta.activeTag(checkJump(&st, &cmd)) == .held);
    try testing.expectEqual(@as(i8, 0), cmd.upmove);
}

test "checkJump suppressed while respawned" {
    var st = State{ .pm_flags = PMF.RESPAWNED };
    var cmd = Cmd{ .upmove = 127 };
    try testing.expect(std.meta.activeTag(checkJump(&st, &cmd)) == .no);
}

test "airMove accelerates horizontally from rest" {
    var st = State{ .velocity = .{ 0, 0, 100 }, .speed = 320 };
    const fwd: Vec3 = .{ 1, 0, 0 };
    const right: Vec3 = .{ 0, 1, 0 };
    // air_accelerate=1, wishspeed=320*... small accel; z velocity untouched
    airMove(&st, .{ .forwardmove = 127 }, .{}, 0.05, fwd, right, false, zero3, null, true, false);
    try testing.expect(st.velocity[0] > 0);
    try testing.expectApproxEqAbs(@as(f32, 100.0), st.velocity[2], 1e-4); // no gravity applied here
}

test "airMove clips velocity against steep ground plane" {
    var st = State{ .velocity = .{ 100, 0, -50 }, .speed = 320 };
    const fwd: Vec3 = .{ 1, 0, 0 };
    const right: Vec3 = .{ 0, 1, 0 };
    // normal = (0,0,1): clip removes z component scaled by OVERCLIP
    airMove(&st, .{}, .{}, 0.05, fwd, right, true, .{ 0, 0, 1 }, null, true, false);
    // backoff = dot((100,0,-50),(0,0,1)) = -50 < 0 -> *1.001 = -50.05 -> out z = -50 - (-50.05) = 0.05
    try testing.expectApproxEqAbs(@as(f32, 0.05), st.velocity[2], 1e-4);
}

test "walkMove flat ground accelerates forward" {
    var st = State{ .velocity = zero3, .speed = 320, .waterlevel = 0 };
    var cmd = Cmd{ .forwardmove = 127 };
    const fwd: Vec3 = .{ 1, 0, 0 };
    const right: Vec3 = .{ 0, 1, 0 };
    const out = walkMove(&st, &cmd, .{}, 0.05, fwd, right, .{}, null);
    try testing.expect(out == .walked);
    try testing.expect(st.velocity[0] > 0);
    try testing.expectApproxEqAbs(@as(f32, 0), st.velocity[2], 1e-4);
}

test "walkMove jumps when upmove held" {
    var st = State{ .velocity = .{ 50, 0, 0 }, .speed = 320, .waterlevel = 0 };
    var cmd = Cmd{ .forwardmove = 127, .upmove = 127 };
    const fwd: Vec3 = .{ 1, 0, 0 };
    const right: Vec3 = .{ 0, 1, 0 };
    const out = walkMove(&st, &cmd, .{}, 0.05, fwd, right, .{}, null);
    try testing.expect(out == .jumped);
    try testing.expectEqual(JUMP_VELOCITY, st.velocity[2]);
}

test "walkMove ducks clamp wishspeed" {
    var st = State{ .velocity = zero3, .speed = 320, .pm_flags = PMF_DUCKED };
    var cmd = Cmd{ .forwardmove = 127 };
    const fwd: Vec3 = .{ 1, 0, 0 };
    const right: Vec3 = .{ 0, 1, 0 };
    _ = walkMove(&st, &cmd, .{}, 0.05, fwd, right, .{}, null);
    // ducked wishspeed capped at speed*duckScale = 320*0.25 = 80
    try testing.expect(st.velocity[0] > 0);
    try testing.expect(st.velocity[0] <= 80.0 + 1e-3);
}

test "walkMove slick surface uses air accel (slower than normal)" {
    const fwd: Vec3 = .{ 1, 0, 0 };
    const right: Vec3 = .{ 0, 1, 0 };
    // normal ground: accelerate=10 -> big forward gain
    var a = State{ .velocity = .{ 10, 0, 0 }, .speed = 320, .gravity = 800 };
    var acmd = Cmd{ .forwardmove = 127 };
    _ = walkMove(&a, &acmd, .{}, 0.05, fwd, right, .{}, null);
    // slick: air_accelerate=1 -> small forward gain
    var b = State{ .velocity = .{ 10, 0, 0 }, .speed = 320, .gravity = 800 };
    var bcmd = Cmd{ .forwardmove = 127 };
    const ground = GroundInfo{ .plane_normal = .{ 0, 0, 1 }, .surface_flags = SURF_SLICK };
    _ = walkMove(&b, &bcmd, .{}, 0.05, fwd, right, ground, null);
    try testing.expect(a.velocity[0] > b.velocity[0]); // normal accelerates faster
    // slick: 10 + 1*0.05*320 = 26 horiz, then -40 z, clip to plane, renormalize
    // back to the pre-clip magnitude sqrt(26^2+40^2) = 47.71.
    try testing.expectApproxEqAbs(@as(f32, 47.71), b.velocity[0], 0.05);
}

test "walkMove swimming branch returns water" {
    var st = State{ .waterlevel = 3 };
    var cmd = Cmd{ .forwardmove = 127 };
    const fwd: Vec3 = .{ 0, 0, 1 }; // forward dot normal(0,0,1) > 0
    const right: Vec3 = .{ 0, 1, 0 };
    const out = walkMove(&st, &cmd, .{}, 0.05, fwd, right, .{}, null);
    try testing.expect(out == .water);
}

test "walkMove standing still does not move" {
    var st = State{ .velocity = zero3, .speed = 320 };
    var cmd = Cmd{};
    const out = walkMove(&st, &cmd, .{}, 0.05, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{}, null);
    try testing.expect(out == .walked);
    try testing.expectEqual(@as(f32, 0), st.velocity[0]);
    try testing.expectEqual(@as(f32, 0), st.velocity[1]);
}

// --- synthetic trace for testing: a wall at x = 50 (normal -x) ---
fn wallTrace(res: *TraceResult, start: Vec3, _: Vec3, _: Vec3, end: Vec3, _: i32, _: i32) void {
    const wall_x: f32 = 50.0;
    if (end[0] >= wall_x and start[0] < wall_x) {
        const span = end[0] - start[0];
        res.fraction = (wall_x - start[0]) / span;
        res.endpos = .{ wall_x, start[1] + (end[1] - start[1]) * res.fraction, start[2] + (end[2] - start[2]) * res.fraction };
        res.plane_normal = .{ -1, 0, 0 };
    } else {
        res.fraction = 1.0;
        res.endpos = end;
    }
}

test "slideMove stops at wall and clips x velocity" {
    var st = State{ .origin = .{ 40, 0, 0 }, .velocity = .{ 300, 0, 0 } };
    var impact: f32 = 0;
    const clipped = slideMove(&st, wallTrace, 0.05, false, false, zero3, &impact);
    try testing.expect(clipped); // hit the wall
    try testing.expectApproxEqAbs(@as(f32, 0), st.velocity[0], 1e-2); // x velocity removed by clip
    try testing.expectApproxEqAbs(@as(f32, 50.0), st.origin[0], 1e-2); // stopped at wall
}

test "slideMove slides along wall keeping y velocity" {
    var st = State{ .origin = .{ 40, 0, 0 }, .velocity = .{ 300, 50, 0 } };
    var impact: f32 = 0;
    _ = slideMove(&st, wallTrace, 0.05, false, false, zero3, &impact);
    // x clipped to ~0, y preserved
    try testing.expectApproxEqAbs(@as(f32, 0), st.velocity[0], 1.0);
    try testing.expect(st.velocity[1] > 40); // y mostly intact
}

test "stepSlideMoveFull no trace passes through open space" {
    var st = State{ .origin = .{ 0, 0, 0 }, .velocity = .{ 10, 0, 0 } };
    var impact: f32 = 0;
    // openTrace never collides
    const openTrace = struct {
        fn f(res: *TraceResult, _: Vec3, _: Vec3, _: Vec3, end: Vec3, _: i32, _: i32) void {
            res.fraction = 1.0;
            res.endpos = end;
        }
    }.f;
    stepSlideMoveFull(&st, openTrace, 0.05, false, false, zero3, &impact);
    try testing.expectApproxEqAbs(@as(f32, 0.5), st.origin[0], 1e-4); // 10*0.05
}

test "angleVectors forward at zero angles is +x" {
    var f: Vec3 = undefined;
    var r: Vec3 = undefined;
    var u: Vec3 = undefined;
    angleVectors(.{ 0, 0, 0 }, &f, &r, &u);
    try testing.expectApproxEqAbs(@as(f32, 1), f[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), f[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), f[2], 1e-6);
}

test "angleVectors pitch up gives -z forward" {
    var f: Vec3 = undefined;
    var r: Vec3 = undefined;
    var u: Vec3 = undefined;
    angleVectors(.{ 90, 0, 0 }, &f, &r, &u);
    try testing.expectApproxEqAbs(@as(f32, -1), f[2], 1e-6); // looking straight up
}

test "angleVectors right at zero angles is -y" {
    var f: Vec3 = undefined;
    var r: Vec3 = undefined;
    var u: Vec3 = undefined;
    angleVectors(.{ 0, 0, 0 }, &f, &r, &u);
    try testing.expectApproxEqAbs(@as(f32, 0), r[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -1), r[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), r[2], 1e-6);
}

test "angleVectors right is perpendicular to forward" {
    var f: Vec3 = undefined;
    var r: Vec3 = undefined;
    var u: Vec3 = undefined;
    angleVectors(.{ 37.5, -112.25, 11.0 }, &f, &r, &u);
    try testing.expectApproxEqAbs(@as(f32, 0), f[0] * r[0] + f[1] * r[1] + f[2] * r[2], 1e-5);
}

test "waterMove sinks when no input" {
    var st = State{ .velocity = zero3, .speed = 320, .waterlevel = 2 };
    // scale 0 -> wishvel (0,0,-60), accelerate toward it with wateraccelerate=4
    waterMove(&st, .{}, .{}, 0.05, .{ 1, 0, 0 }, .{ 0, 1, 0 }, false, zero3, null);
    try testing.expect(st.velocity[2] < 0); // sinking
}

test "waterMove clamps to swim speed" {
    var st = State{ .velocity = zero3, .speed = 320, .waterlevel = 2 };
    const cmd = Cmd{ .forwardmove = 127, .upmove = 127 };
    // many frames to reach steady state
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        waterMove(&st, cmd, .{}, 0.05, .{ 1, 0, 0 }, .{ 0, 1, 0 }, false, zero3, null);
    }
    const sp = length(st.velocity);
    try testing.expect(sp <= 320 * 0.5 + 1.0); // swim_scale cap
}

// --- synthetic world for dispatcher tests ---
fn floorTrace(res: *TraceResult, start: Vec3, _: Vec3, _: Vec3, end: Vec3, _: i32, _: i32) void {
    // floor plane at z = 0, normal +z
    if (start[2] > 0 and end[2] <= 0) {
        res.fraction = start[2] / (start[2] - end[2]);
        res.endpos = .{ end[0], end[1], 0 };
        res.plane_normal = .{ 0, 0, 1 };
    } else {
        res.fraction = 1.0;
        res.endpos = end;
    }
}
fn waterContents(_: Vec3, _: i32) i32 {
    return CONTENTS_WATER;
}
fn dryContents(_: Vec3, _: i32) i32 {
    return 0;
}

test "pmoveSingle routes normal+walking to walkMove" {
    var st = State{ .velocity = zero3, .origin = .{ 0, 0, 0.1 }, .speed = 320, .pm_type = 0 };
    var cmd = Cmd{ .forwardmove = 127 };
    pmoveSingle(.{
        .state = &st,
        .cmd = &cmd,
        .params = .{},
        .msec = 50,
        .viewangles = .{ 0, 0, 0 },
        .flight_powerup = false,
        .trace = floorTrace,
        .pointcontents = dryContents,
    });
    try testing.expect(st.velocity[0] > 0); // walked forward
}

test "pmoveSingle routes waterlevel>1 to waterMove" {
    var st = State{ .velocity = zero3, .origin = .{ 0, 0, 10 }, .speed = 320, .pm_type = 0 };
    var cmd = Cmd{};
    pmoveSingle(.{
        .state = &st,
        .cmd = &cmd,
        .params = .{},
        .msec = 50,
        .viewangles = .{ 0, 0, 0 },
        .flight_powerup = false,
        .trace = floorTrace,
        .pointcontents = waterContents,
    });
    try testing.expect(st.waterlevel > 1); // water detected
    try testing.expect(st.velocity[2] < 0); // sinking in water
}

test "pmoveSingle freeze halts all movement" {
    var st = State{ .velocity = .{ 100, 0, 0 }, .pm_type = @backingInt(PmType.freeze) };
    var cmd = Cmd{ .forwardmove = 127 };
    pmoveSingle(.{
        .state = &st,
        .cmd = &cmd,
        .params = .{},
        .msec = 50,
        .viewangles = .{ 0, 0, 0 },
        .flight_powerup = false,
        .trace = floorTrace,
        .pointcontents = dryContents,
    });
    try testing.expectEqual(@as(f32, 100), st.velocity[0]); // unchanged
}

test "pmoveSingle dead zeroes input" {
    var st = State{ .velocity = zero3, .origin = .{ 0, 0, 0.1 }, .speed = 320, .pm_type = @backingInt(PmType.dead) };
    var cmd = Cmd{ .forwardmove = 127, .rightmove = 127, .upmove = 127 };
    pmoveSingle(.{
        .state = &st,
        .cmd = &cmd,
        .params = .{},
        .msec = 50,
        .viewangles = .{ 0, 0, 0 },
        .flight_powerup = false,
        .trace = floorTrace,
        .pointcontents = dryContents,
    });
    try testing.expectEqual(@as(i8, 0), cmd.forwardmove);
    try testing.expectEqual(@as(i8, 0), cmd.rightmove);
    try testing.expectEqual(@as(i8, 0), cmd.upmove);
}

test "checkDuck sets crouch box on duck input" {
    var st = State{ .origin = .{ 0, 0, 1 }, .viewheight = DEFAULT_VIEWHEIGHT };
    const cmd = Cmd{ .upmove = -127 };
    checkDuck(&st, cmd, floorTrace);
    try testing.expect(st.pm_flags & PMF_DUCKED != 0);
    try testing.expectEqual(CROUCH_VIEWHEIGHT, st.viewheight);
    try testing.expectEqual(CROUCH_HEIGHT, st.maxs[2]);
}

test "setWaterLevel detects full submersion" {
    var st = State{ .origin = .{ 0, 0, 100 }, .viewheight = DEFAULT_VIEWHEIGHT };
    setWaterLevel(&st, waterContents);
    try testing.expectEqual(@as(i32, 3), st.waterlevel);
    try testing.expect(st.watertype & CONTENTS_WATER != 0);
}

test "groundTrace sets walking on flat floor" {
    var st = State{ .origin = .{ 0, 0, 0.1 }, .velocity = zero3 };
    var pml = Pml{};
    groundTrace(&st, &pml, .{}, floorTrace);
    try testing.expect(pml.ground_plane);
    try testing.expect(pml.walking);
    try testing.expectEqual(@as(i32, 1023), st.ground_entity); // floor entityNum default
}

// ---------------------------------------------------------------------------
// Cosmetic subsystem tests
// ---------------------------------------------------------------------------

/// Count how many of the last N events equal `ev`.
fn lastEvent(st: *const State) i32 {
    if (st.event_sequence == 0) return -1;
    const mask: i32 = @intCast(MAX_PS_EVENTS - 1);
    const idx: usize = @intCast((st.event_sequence - 1) & mask);
    return st.events[idx];
}

test "checkJump emits EV_JUMP and forces LEGS_JUMP" {
    var st = State{ .origin = .{ 0, 0, 10 }, .ground_entity = 0 };
    var cmd = Cmd{ .upmove = 127, .forwardmove = 50 };
    const r = checkJump(&st, &cmd);
    try testing.expectEqual(JumpStatus.jumped, std.meta.activeTag(r));
    try testing.expectEqual(Event.jump, lastEvent(&st));
    try testing.expectEqual(LegsAnim.jump, st.legs_anim & ~ANIM_TOGGLEBIT);
}

test "checkJump backwards forces LEGS_JUMPB" {
    var st = State{ .origin = .{ 0, 0, 10 }, .ground_entity = 0 };
    var cmd = Cmd{ .upmove = 127, .forwardmove = -50 };
    _ = checkJump(&st, &cmd);
    try testing.expectEqual(LegsAnim.jumpb, st.legs_anim & ~ANIM_TOGGLEBIT);
    try testing.expect(st.pm_flags & PMF.BACKWARDS_JUMP != 0);
}

test "crashLand: short fall emits EV_FALL_SHORT" {
    var st = State{ .origin = .{ 0, 0, 0 }, .gravity = 800, .waterlevel = 0 };
    var pml = Pml{ .previous_origin = .{ 0, 0, 30 }, .previous_velocity = .{ 0, 0, -220 } };
    // delta = vel^2*0.0001 with the quadratic solve; -220 m/s → ~4.8 → short
    crashLand(&st, &pml);
    try testing.expectEqual(Event.fall_short, lastEvent(&st));
    try testing.expectEqual(LegsAnim.land, st.legs_anim & ~ANIM_TOGGLEBIT);
    try testing.expectEqual(TIMER_LAND, st.legs_timer);
}

test "crashLand: far fall emits EV_FALL_FAR" {
    var st = State{ .origin = .{ 0, 0, 0 }, .gravity = 800, .waterlevel = 0 };
    var pml = Pml{ .previous_origin = .{ 0, 0, 200 }, .previous_velocity = .{ 0, 0, -600 } };
    crashLand(&st, &pml);
    try testing.expectEqual(Event.fall_far, lastEvent(&st));
}

test "crashLand: fully underwater suppresses fall event" {
    var st = State{ .origin = .{ 0, 0, 0 }, .gravity = 800, .waterlevel = 3 };
    var pml = Pml{ .previous_origin = .{ 0, 0, 200 }, .previous_velocity = .{ 0, 0, -600 } };
    crashLand(&st, &pml);
    // no fall event (waterlevel 3 returns before the event block)
    try testing.expectEqual(@as(i32, -1), lastEvent(&st));
}

test "footsteps: running on ground emits a footstep on cycle boundary" {
    var st = State{ .origin = .{ 0, 0, 1 }, .ground_entity = 0, .waterlevel = 0 };
    st.velocity = .{ 320, 0, 0 };
    var pml = Pml{ .msec = 100, .ground_trace = .{ .surface_flags = 0 } };
    const cmd = Cmd{ .forwardmove = 127 };
    // run enough frames to cross a bobCycle boundary (bobmove 0.4 * 100 = 40/frame)
    var emitted = false;
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const before = st.event_sequence;
        footsteps(&st, &pml, cmd);
        if (st.event_sequence > before) emitted = true;
    }
    try testing.expect(emitted);
    try testing.expectEqual(Event.footstep, lastEvent(&st));
}

test "footsteps: airborne does not advance cycle or emit" {
    var st = State{ .origin = .{ 0, 0, 100 }, .ground_entity = ENTITYNUM_NONE, .waterlevel = 0 };
    st.velocity = .{ 320, 0, 0 };
    var pml = Pml{ .msec = 100 };
    const before_cycle = st.bob_cycle;
    footsteps(&st, &pml, .{ .forwardmove = 127 });
    try testing.expectEqual(before_cycle, st.bob_cycle);
    try testing.expectEqual(@as(i32, 0), st.event_sequence);
}

test "waterEvents: entering water emits TOUCH then UNDER" {
    var st = State{ .waterlevel = 0 };
    var pml = Pml{ .previous_waterlevel = 0 };
    // enter shallow
    st.waterlevel = 1;
    waterEvents(&st, &pml);
    try testing.expectEqual(Event.water_touch, lastEvent(&st));
    // go fully under
    pml.previous_waterlevel = 1;
    st.waterlevel = 3;
    waterEvents(&st, &pml);
    try testing.expectEqual(Event.water_under, lastEvent(&st));
    // come back out
    pml.previous_waterlevel = 3;
    st.waterlevel = 1;
    waterEvents(&st, &pml);
    try testing.expectEqual(Event.water_clear, lastEvent(&st));
    // leave entirely
    pml.previous_waterlevel = 1;
    st.waterlevel = 0;
    waterEvents(&st, &pml);
    try testing.expectEqual(Event.water_leave, lastEvent(&st));
}

test "footstepForSurface: metal and nosteps" {
    try testing.expectEqual(Event.footstep_metal, footstepForSurface(SURF_METALSTEPS));
    try testing.expectEqual(@as(i32, 0), footstepForSurface(SURF_NOSTEPS));
    try testing.expectEqual(Event.footstep, footstepForSurface(0));
}

// ---------------------------------------------------------------------------
// Waterjump tests — scripted wall/headroom/water fakes.
// ---------------------------------------------------------------------------

var wj_wall_fraction: f32 = 0.5;
var wj_head_fraction: f32 = 1.0;
var wj_water_at_foot: i32 = CONTENTS_WATER;

fn wjLerp(a: Vec3, b: Vec3, t: f32) Vec3 {
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t };
}

fn wjTrace(res: *TraceResult, start: Vec3, _: Vec3, _: Vec3, end: Vec3, _: i32, _: i32) void {
    res.* = .{ .fraction = 1.0, .endpos = end };
    if (@abs(end[2] - start[2]) < 0.001) {
        // horizontal sweep — the ledge ahead
        res.fraction = wj_wall_fraction;
        res.endpos = wjLerp(start, end, wj_wall_fraction);
        res.plane_normal = .{ -1, 0, 0 };
    } else if (end[2] > start[2]) {
        // upward sweep — headroom above the ledge
        res.fraction = wj_head_fraction;
        res.endpos = wjLerp(start, end, wj_head_fraction);
        res.plane_normal = .{ 0, 0, -1 };
    }
}

fn wjContents(point: Vec3, _: i32) i32 {
    // Water surface at z = 2: feet/mid samples are water, head is dry —
    // exactly the chest-deep (waterlevel 2) geometry a waterjump needs.
    if (point[2] <= 2) return wj_water_at_foot;
    return 0;
}

fn wjSetup() void {
    wj_wall_fraction = 0.5;
    wj_head_fraction = 1.0;
    wj_water_at_foot = CONTENTS_WATER;
}

test "waterjump launches from chest-deep water at a low ledge" {
    wjSetup();
    var st = State{};
    st.waterlevel = 2;
    const cmd = Cmd{ .forwardmove = 50, .upmove = 12 };
    const launched = checkWaterJump(&st, cmd, .{ 1, 0, 0 }, Params{}, wjTrace, wjContents);
    try testing.expect(launched);
    try testing.expectApproxEqAbs(@as(f32, 250), st.velocity[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 250), st.velocity[2], 0.001);
    try testing.expect(st.pm_flags & PMF_TIME_WATERJUMP != 0);
    try testing.expectEqual(@as(i32, 2000), st.pm_time);
}

test "waterjump honors the params waterjump_time (weapon strength)" {
    wjSetup();
    var st = State{};
    st.waterlevel = 2;
    var p = Params{};
    p.waterjump_time = 500; // launcher-grade hop
    const cmd = Cmd{ .forwardmove = 50, .upmove = 12 };
    try testing.expect(checkWaterJump(&st, cmd, .{ 1, 0, 0 }, p, wjTrace, wjContents));
    try testing.expectEqual(@as(i32, 500), st.pm_time);
}

test "waterjump refused: open water (no ledge ahead)" {
    wjSetup();
    wj_wall_fraction = 1.0;
    var st = State{};
    st.waterlevel = 2;
    const cmd = Cmd{ .forwardmove = 50, .upmove = 12 };
    try testing.expect(!checkWaterJump(&st, cmd, .{ 1, 0, 0 }, Params{}, wjTrace, wjContents));
    try testing.expect(st.pm_flags & PMF_TIME_WATERJUMP == 0);
}

test "waterjump refused: ceiling above the ledge" {
    wjSetup();
    wj_head_fraction = 0.5;
    var st = State{};
    st.waterlevel = 2;
    const cmd = Cmd{ .forwardmove = 50, .upmove = 12 };
    try testing.expect(!checkWaterJump(&st, cmd, .{ 1, 0, 0 }, Params{}, wjTrace, wjContents));
}

test "waterjump refused: no water at the take-off spot" {
    wjSetup();
    wj_water_at_foot = CONTENTS_SOLID;
    var st = State{};
    st.waterlevel = 2;
    const cmd = Cmd{ .forwardmove = 50, .upmove = 12 };
    try testing.expect(!checkWaterJump(&st, cmd, .{ 1, 0, 0 }, Params{}, wjTrace, wjContents));
}

test "waterjump refused: wrong waterlevel, button, or already jumping" {
    wjSetup();
    var st = State{};
    const cmd = Cmd{ .forwardmove = 50, .upmove = 12 };
    st.waterlevel = 1;
    try testing.expect(!checkWaterJump(&st, cmd, .{ 1, 0, 0 }, Params{}, wjTrace, wjContents));
    st.waterlevel = 3;
    try testing.expect(!checkWaterJump(&st, cmd, .{ 1, 0, 0 }, Params{}, wjTrace, wjContents));
    st.waterlevel = 2;
    // jump button barely tapped
    try testing.expect(!checkWaterJump(&st, .{ .forwardmove = 50, .upmove = 10 }, .{ 1, 0, 0 }, Params{}, wjTrace, wjContents));
    // treading water, not swimming at the shore
    try testing.expect(!checkWaterJump(&st, .{ .forwardmove = 0, .upmove = 12 }, .{ 1, 0, 0 }, Params{}, wjTrace, wjContents));
    // already mid-jump
    st.pm_flags |= PMF_TIME_WATERJUMP;
    try testing.expect(!checkWaterJump(&st, cmd, .{ 1, 0, 0 }, Params{}, wjTrace, wjContents));
}

test "pmoveSingle routes a launched waterjump through the arc" {
    wjSetup();
    var st = State{};
    st.waterlevel = 2;
    st.origin = .{ 0, 0, 0 };
    var cmd = Cmd{ .forwardmove = 50, .upmove = 12 };
    // One frame: checkWaterJump inside pmoveSingle launches, then the
    // waterjump arc runs with gravity (no waterMove swim).
    pmoveSingle(.{
        .state = &st,
        .cmd = &cmd,
        .params = Params{},
        .msec = 50,
        .viewangles = .{ 0, 0, 0 },
        .flight_powerup = false,
        .trace = wjTrace,
        .pointcontents = wjContents,
    });
    try testing.expect(st.pm_flags & PMF_TIME_WATERJUMP != 0);
    // Launched upward and forward; gravity ate a little of the vertical.
    try testing.expect(st.velocity[0] > 200);
    try testing.expect(st.velocity[2] < 250);
    try testing.expect(st.origin[2] > 0);
    try testing.expect(st.origin[0] > 0);
}

test "waterjump arc decelerates vertically under gravity" {
    wjSetup();
    var st = State{};
    st.pm_flags |= PMF_TIME_WATERJUMP;
    st.pm_time = 2000;
    st.velocity = .{ 250, 0, 250 };
    var impact: f32 = 0;
    const before = st.velocity[2];
    _ = slideMove(&st, wjTrace, 0.05, true, false, zero3, &impact);
    try testing.expect(st.velocity[2] < before);
}
