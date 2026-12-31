//! Most of the game's weapons, and parts of its players, have three stages: the
//! texture lit by the light on the entity, a reflection added to that, and the
//! same texture again over both, as opaque as its alpha says: so the alpha is
//! how dull it is.  The graphics card can work that out at once, from two
//! textures, instead of drawing each triangle three times.
const cast = @import("cast").cast;
const c = @import("renderer_c");

pub const count = 3;

/// Whether these are the first stages of a shader
pub fn are(stages: []const [*c]c.shaderStage_t) bool {
    if (stages.len < count) return false;
    for (stages[0..count]) |s| if (s == null) return false;
    const under = stages[0];
    const shine = stages[1];
    const over = stages[2];
    // (that of the first is mostly the last's too, which tells most others apart)
    if (over.*.stateBits != c.GLS_SRCBLEND_SRC_ALPHA | c.GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA) return false;
    if (shine.*.stateBits != c.GLS_SRCBLEND_ONE | c.GLS_DSTBLEND_ONE or under.*.stateBits != c.GLS_DEPTHMASK_TRUE) return false;
    for (stages[0..count]) |s| {
        if (s.*.rgbGen != c.CGEN_LIGHTING_DIFFUSE or (s.*.alphaGen != c.AGEN_IDENTITY and s.*.alphaGen != c.AGEN_SKIP)) return false;
        const first = &s.*.bundle[0];
        if (s.*.bundle[1].image[0] != null or first.image[0] == null) return false;
        if (1 < first.numImageAnimations or first.isVideoMap != 0) return false;
    }
    for ([_][*c]c.shaderStage_t{ under, over }) |s| {
        if (s.*.bundle[0].tcGen != c.TCGEN_TEXTURE or 0 < s.*.bundle[0].numTexMods) return false;
    }
    return under.*.bundle[0].image[0] == over.*.bundle[0].image[0] and shine.*.bundle[0].tcGen == c.TCGEN_ENVIRONMENT_MAPPED;
}

/// How far the reflection is moved, if that is all that is done to it: then the
/// graphics card can work out its place, too
pub fn moved(shine: *const c.shaderStage_t) ?[2]f32 {
    const bundle = &shine.bundle[0];
    if (bundle.numTexMods <= 0) return .{ 0, 0 };
    if (1 < bundle.numTexMods or bundle.texMods[0].type != c.TMOD_ENTITY_TRANSLATE) return null;
    return c.backEnd.currentEntity.*.e.shaderTexCoord;
}
