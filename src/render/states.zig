//! With which states a shader and a view are drawn, where the drawing
//! (shade.zig, backend.zig) and what is made for it while a map loads
//! (prepare.zig) have to agree.
const c = @import("renderer_c");

/// What a view starts with cleared, as GL_*_BUFFER_BITs.  `world`: one of the map
pub fn viewClears(world: bool) c_int {
    var bits: c_int = c.GL_DEPTH_BUFFER_BIT;
    if (c.r_shadows.*.integer == 2) bits |= c.GL_STENCIL_BUFFER_BIT;
    if (c.r_fastsky.*.integer != 0 and world) bits |= c.GL_COLOR_BUFFER_BIT;
    return bits;
}

/// Which sides aren't drawn (CT_*).  `flat`: as a 2D picture; `swapped`:
/// RF_SWAPCULL
pub fn cull(shader: *const c.shader_t, flat: bool, swapped: bool) c_int {
    if (flat) return c.CT_TWO_SIDED; // 2D is never culled
    const own: c_int = @bitCast(shader.cullType);
    if (!swapped or c.CT_TWO_SIDED <= own) return own;
    return if (own == c.CT_FRONT_SIDED) c.CT_BACK_SIDED else c.CT_FRONT_SIDED;
}

/// Whether dynamic lights shine on it; not with one of the surface flags `not_lit`
pub fn takesLights(shader: *const c.shader_t, not_lit: c_int) bool {
    return shader.sort <= c.SS_OPAQUE and shader.surfaceFlags & not_lit == 0;
}

/// Those that no dynamic light shines on, with RB_StageIteratorGeneric
pub const generic_not_lit = c.SURF_NODLIGHT | c.SURF_SKY;

/// How a dynamic light's is drawn: only where the surface itself was drawn, as
/// alpha tested ones have holes
pub fn light(additive: bool) c_ulong {
    const source: c_ulong = if (additive) c.GLS_SRCBLEND_ONE else c.GLS_SRCBLEND_DST_COLOR;
    return source | c.GLS_DSTBLEND_ONE | c.GLS_DEPTHFUNC_EQUAL;
}

/// How its fog is
pub fn fog(shader: *const c.shader_t) c_ulong {
    const blend: c_ulong = c.GLS_SRCBLEND_SRC_ALPHA | c.GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
    return if (shader.fogPass == c.FP_EQUAL) blend | c.GLS_DEPTHFUNC_EQUAL else blend;
}
