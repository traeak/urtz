//! While a map loads: makes what drawing it takes on the graphics card.  Each
//! way to draw (blending, culling and so on) and each effect needs pipelines,
//! which take some milliseconds each to make; made when they are first used,
//! they stop the game for a moment, the first frame of a map the most.
//!
//! What isn't foreseen here is still made when it's used.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const states = @import("states.zig");
const still = @import("still.zig");

/// Once everything the map needs is loaded, and after UrtGpu_KeepAlpha, with
/// which what was made is lost
export fn R_PrepareDraws() void {
    if (c.tr.world == null) return;
    const shaders = c.tr.shaders[0..cast(usize, @max(c.tr.numShaders, 0))];
    for ([_]bool{ true, false }) |world| c.rhi.PrepareClear.?(states.viewClears(world));
    c.rhi.PrepareEffects.?(effects(shaders));
    for (shaders) |shader| prepare(shader);
    // and what never changes of the map goes there
    const world = c.tr.world;
    if (world.*.surfaces != null) still.store(world.*.surfaces[0..cast(usize, world.*.numsurfaces)]);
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
fn prepare(shader: *const c.shader_t) void {
    if (shader.isSky != 0 and shader.sky.outerbox[0] != null) {
        var d = std.mem.zeroes(c.rhiDraw_t);
        d.cullType = c.CT_TWO_SIDED;
        c.rhi.Prepare.?(&d);
    }
    const first = if (shader.stages[0] == null) null else shader.stages[0].*.bundle[0].image[0];
    if (first == null) return;
    // the game's own pictures: those without smaller copies are for the screen,
    // the others smoke, marks and the like
    const own = shader.lightmapIndex == c.LIGHTMAP_2D;
    if (own and first.*.mipmap == 0) return stages(shader, true, false);
    stages(shader, false, false);
    // smoke is seen from both sides; marks on walls are not smoke
    const smoke = own and shader.cullType == c.CT_TWO_SIDED and shader.polygonOffset == 0;
    if (smoke and 0 < c.r_softSmoke.*.value) stages(shader, false, true);
}

fn stages(shader: *const c.shader_t, flat: bool, fades: bool) void {
    var d = std.mem.zeroes(c.rhiDraw_t);
    d.cullType = states.cull(shader, flat, false);
    d.soft = if (fades) 1 else 0;
    const lightmapped = shader.optimalStageIteratorFunc == &c.RB_StageIteratorLightmappedMultitexture;
    const generic = !lightmapped and shader.optimalStageIteratorFunc != &c.RB_StageIteratorVertexLitTexture;
    if (generic) d.polygonOffset = shader.polygonOffset;
    if (lightmapped) {
        d.stateBits = c.GLS_DEFAULT;
        c.rhi.Prepare.?(&d);
    } else for (shader.stages) |stage| {
        if (stage == null) break;
        d.stateBits = stage.*.stateBits;
        c.rhi.Prepare.?(&d);
        if (!generic) break;
    }
    if (flat) return;
    if (!fades and states.takesLights(shader, if (generic) states.generic_not_lit else 0)) {
        d.stateBits = states.light(false);
        c.rhi.Prepare.?(&d);
    }
    // (the first is for what is in none)
    if (1 < c.tr.world.*.numfogs and shader.fogPass != 0) {
        d.stateBits = states.fog(shader);
        c.rhi.Prepare.?(&d);
    }
}
