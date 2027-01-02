//! While a map loads: makes what drawing it takes on the graphics card.  Each
//! way to draw (blending, culling and so on) and each effect needs pipelines,
//! which take some milliseconds each to make; made when they are first used,
//! they stop the game for a moment, the first frame of a map the most.
//!
//! What isn't foreseen here is still made when it's used.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const layers = @import("layers.zig");
const relief = @import("relief.zig");
const states = @import("states.zig");
const still = @import("still.zig");

/// Once everything the map needs is loaded, and after UrtGpu_KeepAlpha, with
/// which what was made is lost
export fn R_PrepareDraws() void {
    if (c.tr.world == null) return;
    const shaders = c.tr.shaders[0..cast(usize, @max(c.tr.numShaders, 0))];
    // (first: with none, what is drawn into may change, and with it all that
    // draws into it)
    c.rhi.PrepareEffects.?(effects(shaders));
    for ([_]bool{ true, false }) |world| c.rhi.PrepareClear.?(states.viewClears(world));
    c.rhi.SetClipPlane.?(null);
    for (shaders) |shader| prepare(shader, false);
    outfits(false);
    // behind a mirror or a portal everything is cut off at its plane, which
    // takes others; a mirror also swaps the sides
    if (mirrors(shaders)) {
        c.rhi.SetClipPlane.?(&[4]f64{ 0, 0, 1, 0 });
        for ([_]bool{ false, true }) |swapped| for (shaders) |shader| {
            if (!onScreen(shader)) prepare(shader, swapped);
        };
        for ([_]bool{ false, true }) |swapped| outfits(swapped);
        c.rhi.SetClipPlane.?(null);
    }
    // and what never changes of the map goes there
    const world = c.tr.world;
    if (world.*.surfaces != null) still.store(world.*.surfaces[0..cast(usize, world.*.numsurfaces)]);
}

/// How hats, beards, glasses and the like are drawn that players wear
/// (models/players/funstuff): the game loads them when someone joins who does,
/// so their shaders aren't there yet
fn outfits(swapped: bool) void {
    var shader = std.mem.zeroes(c.shader_t);
    const solid: c_ulong = c.GLS_DEPTHMASK_TRUE; // (32 bits on Windows)
    for ([_]c_uint{ c.CT_FRONT_SIDED, c.CT_TWO_SIDED }) |cull| for ([_]c_uint{ 0, 1 }) |offset| for ([_]c_ulong{ 0, c.GLS_ATEST_GE_80 }) |cut_out| {
        shader.cullType = cull;
        var d = std.mem.zeroes(c.rhiDraw_t);
        d.cullType = states.cull(&shader, false, swapped);
        d.polygonOffset = offset;
        d.stateBits = solid | cut_out;
        c.rhi.Prepare.?(&d);
    };
}

fn mirrors(shaders: []const [*c]c.shader_t) bool {
    for (shaders) |shader| if (shader.*.sort == c.SS_PORTAL) return true;
    return false;
}

/// Whether it is one of the game's own pictures without smaller copies: those
/// are for the screen
fn onScreen(shader: *const c.shader_t) bool {
    if (shader.lightmapIndex != c.LIGHTMAP_2D or shader.stages[0] == null) return false;
    const first = shader.stages[0].*.bundle[0].image[0];
    return first != null and first.*.mipmap == 0;
}

/// Those that are on, as GPU_EFFECT_*
fn effects(shaders: []const [*c]c.shader_t) c_int {
    var all: c_int = 0;
    const mode = c.r_edgeAA.*.integer;
    if (mode != 0) all |= if (mode == 1) c.GPU_EFFECT_FXAA else c.GPU_EFFECT_SMAA;
    if (0 < c.r_sharpen.*.value) all |= c.GPU_EFFECT_SHARPEN;
    if (0 < c.r_bloom.*.value) all |= c.GPU_EFFECT_BLOOM;
    const sun = c.tr.sunSeen;
    if (0 < c.r_sunShafts.*.value and (sun[0] != 0 or sun[1] != 0 or sun[2] != 0)) all |= c.GPU_EFFECT_SHAFTS;
    if (0 < c.r_ssao.*.value and 0 < c.r_ssaoRadius.*.value) all |= c.GPU_EFFECT_OCCLUSION;
    if (0 < c.r_playerShadows.*.value) all |= c.GPU_EFFECT_SHADOWS;
    if (0 < c.r_softSmoke.*.value) all |= c.GPU_EFFECT_SOFT;
    if (0 < c.r_shine.*.value) for (shaders) |shader| if (0 < shader.*.shine[0]) {
        all |= c.GPU_EFFECT_SHINE;
        break;
    };
    return all;
}

/// All the ways this shader is likely to be drawn, as shade.zig and sky.zig do
fn prepare(shader: *const c.shader_t, swapped: bool) void {
    if (shader.isSky != 0 and shader.sky.outerbox[0] != null) {
        var d = std.mem.zeroes(c.rhiDraw_t);
        d.cullType = c.CT_TWO_SIDED;
        c.rhi.Prepare.?(&d);
    }
    const first = if (shader.stages[0] == null) null else shader.stages[0].*.bundle[0].image[0];
    if (first == null) return;
    if (onScreen(shader)) return stages(shader, true, false, swapped);
    // the game's other pictures are smoke, marks and the like
    const own = shader.lightmapIndex == c.LIGHTMAP_2D;
    stages(shader, false, false, swapped);
    // smoke is seen from both sides; marks on walls are not smoke
    const smoke = own and shader.cullType == c.CT_TWO_SIDED and shader.polygonOffset == 0;
    if (smoke and 0 < c.r_softSmoke.*.value) stages(shader, false, true, swapped);
}

fn stages(shader: *const c.shader_t, flat: bool, fades: bool, swapped: bool) void {
    var d = std.mem.zeroes(c.rhiDraw_t);
    d.cullType = states.cull(shader, flat, swapped);
    d.soft = if (fades) 1 else 0;
    const lightmapped = shader.optimalStageIteratorFunc == &c.RB_StageIteratorLightmappedMultitexture;
    const generic = !lightmapped and shader.optimalStageIteratorFunc != &c.RB_StageIteratorVertexLitTexture;
    if (generic) d.polygonOffset = shader.polygonOffset;
    // (what fades is not; nor are doors, but those have no such shaders)
    const merged = generic and !fades and c.r_mergeLayers.*.integer != 0 and layers.are(&shader.stages);
    const rises = 0 < c.r_relief.*.value and relief.of(shader) != null;
    if (lightmapped) {
        d.stateBits = c.GLS_DEFAULT;
        d.texEnv1 = c.GL_MODULATE;
        make(&d);
        if (rises) risen(&d);
    } else for (&shader.stages, 0..) |stage, i| {
        if (stage == null) break;
        if (merged and i < layers.count) {
            if (0 < i) continue;
            d.stateBits = stage.*.stateBits;
            d.image[1] = shader.stages[1].*.bundle[0].image[0];
            d.texEnv1 = c.RHI_ENV_LAYERS;
            c.rhi.Prepare.?(&d);
            continue;
        }
        d.stateBits = stage.*.stateBits;
        // (a second texture that isn't multiplied has another shader)
        d.image[1] = if (generic) stage.*.bundle[1].image[0] else null;
        d.texEnv1 = if (d.image[1] != null) shader.multitextureEnv else 0;
        make(&d);
        if (rises and d.image[1] != null and relief.takes(&d)) risen(&d);
        if (!generic) break;
    }
    d.image[1] = null;
    if (flat) return;
    if (!fades and states.takesLights(shader, if (generic) states.generic_not_lit else 0)) {
        d.stateBits = states.light(false);
        d.light[3] = @floatFromInt(@intFromBool(c.r_dlightMode.*.integer != 0)); // (as shade.zig chooses)
        c.rhi.Prepare.?(&d);
        if (rises and d.light[3] != 0) risen(&d);
        d.light[3] = 0;
    }
    // (the first is for what is in none)
    if (1 < c.tr.world.*.numfogs and shader.fogPass != 0) {
        d.stateBits = states.fog(shader);
        c.rhi.Prepare.?(&d);
    }
}

/// With the depth of r_relief
fn risen(d: *c.rhiDraw_t) void {
    d.relief[3] = 1;
    c.rhi.Prepare.?(d);
    d.relief[3] = 0;
}

/// And with the grain of r_textureDetail, which some of the map gets
fn make(d: *c.rhiDraw_t) void {
    c.rhi.Prepare.?(d);
    if (!(0 < c.r_textureDetail.*.value) or d.stateBits & c.GLS_ATEST_BITS != 0 or 0 < d.soft) return;
    d.detail = 1;
    c.rhi.Prepare.?(d);
    d.detail = 0;
}
