//! r_relief: the joints of bricks and the grain of wood as if they had depth.
//! fsRelief in shaders/q3.slang draws it, from two pictures:
//!
//!   * name_relief.png beside a texture (name.tga): its normals, heights and how
//!     much light gets into it.  No map has these unless they were made for it;
//!   * where the light of each place of a lightmap comes from, which a map lit
//!     with q3map2 -deluxe has between its lightmaps.
//!
//! What lacks either is drawn as ever.  The pictures are loaded with the map, if
//! r_relief is on by then.
const std = @import("std");
const c = @import("renderer_c");

const Pixel = [4]u8;

/// Whether the second of every two lightmaps says where the first one's light
/// comes from
pub fn directed(entities: []const u8, lightmaps: usize) bool {
    if (lightmaps < 2 or lightmaps % 2 != 0) return false;
    const end = std.mem.findScalar(u8, entities, '}') orelse return false;
    const world = entities[0..end];
    if (std.mem.find(u8, world, "\"deluxeMapping\" \"1\"") != null) return true;
    const key = "\"_q3map2_cmdline\" \"";
    const at = (std.mem.find(u8, world, key) orelse return false) + key.len;
    const line = world[at..][0 .. std.mem.findScalar(u8, world[at..], '"') orelse return false];
    // (each stage's, with "; " between them: the last to light it counts)
    const last = std.mem.findLast(u8, line, "-light") orelse return false;
    return std.mem.find(u8, line[last..], "-deluxe") != null and std.mem.find(u8, line[last..], "-deluxemode 1") == null;
}

/// What of a stage has relief: which of its textures is the map's own
fn unitOf(stage: *const c.shaderStage_t) ?usize {
    for (&stage.bundle, 0..) |*b, unit| {
        if (b.image[0] == null or b.image[0].*.mipmap == 0) continue;
        if (b.isLightmap != 0 or b.isVideoMap != 0 or b.tcGen != c.TCGEN_TEXTURE or 0 < b.numTexMods or 1 < b.numImageAnimations) continue;
        return unit;
    }
    return null;
}

/// Loads those of the textures that this map draws with a lightmap
pub fn load() void {
    if (!(0 < c.r_relief.*.value)) return;
    for (c.tr.shaders[0..@intCast(@max(c.tr.numShaders, 0))]) |shader| {
        if (shader.*.lightmapIndex < 0) continue;
        for (shader.*.stages) |stage| {
            if (stage == null) break;
            const unit = unitOf(stage) orelse continue;
            const image: *c.image_t = stage.*.bundle[unit].image[0];
            if (image.relief != null) continue;
            var buf: [c.MAX_QPATH]u8 = undefined;
            const name = std.mem.sliceTo(&image.imgName, 0);
            const base = name[0 .. std.mem.findScalarLast(u8, name, '.') orelse name.len];
            const own = std.fmt.bufPrintSentinel(&buf, "{s}" ++ ending, .{base}, 0) catch continue;
            if (c.ri.FS_ReadFile.?(own.ptr, null) <= 0) continue;
            image.relief = c.R_FindImageFile(own.ptr, c.qtrue, image.allowPicmip, image.wrapClampMode);
        }
    }
}
pub const ending = "_relief.png";

/// Two textures, multiplied, and nothing seen through them
pub fn takes(d: *const c.rhiDraw_t) bool {
    return d.texEnv1 == c.GL_MODULATE and d.stateBits & (c.GLS_ATEST_BITS | c.GLS_SRCBLEND_BITS | c.GLS_DSTBLEND_BITS) == 0;
}

/// For a draw of a stage of the map
pub fn set(d: *c.rhiDraw_t, stage: *const c.shaderStage_t) void {
    const amount = amountNow() orelse return;
    if (d.map == 0 or d.image[1] == null or !takes(d)) return;
    const unit = unitOf(stage) orelse return;
    const own = d.image[unit].*.relief;
    const from = d.image[1 - unit].*.relief;
    if (own == null or from == null or stage.bundle[1 - unit].isLightmap == 0) return;
    d.reliefImage = .{ own, from };
    d.relief = eye() ++ [1]f32{if (unit == 0) amount else -amount};
}

/// For the light of a dynamic light on the batch: with the coordinates of the
/// texture that has relief
pub fn setLight(d: *c.rhiDraw_t, shader: *const c.shader_t, st: *const [2]f32, stride: c_int) void {
    const amount = amountNow() orelse return;
    if (d.map == 0) return;
    const own = of(shader) orelse return;
    d.reliefImage = .{ own, null };
    d.relief = eye() ++ [1]f32{amount};
    d.st[0] = st;
    d.stStride[0] = stride;
}

/// How the shader's texture rises, if it is known
pub fn of(shader: *const c.shader_t) ?*c.image_t {
    for (shader.stages) |stage| {
        if (stage == null) break;
        const unit = unitOf(stage) orelse continue;
        if (stage.*.bundle[unit].image[0].*.relief) |own| return own;
    }
    return null;
}

fn amountNow() ?f32 {
    const amount = @min(c.r_relief.*.value, 2);
    // (a mirror's plane would have to be cut off)
    if (!(0 < amount) or c.backEnd.viewParms.isPortal != 0) return null;
    return amount;
}

fn eye() [3]f32 {
    return c.backEnd.@"or".viewOrigin;
}

const testing = std.testing;

test "which maps say where the light comes from" {
    const lit = "{\n\"classname\" \"worldspawn\"\n\"_q3map2_cmdline\" \"";
    try testing.expect(directed(lit ++ "-light -fast -samples 4 -deluxe\"\n}\n{\n}", 140));
    try testing.expect(directed(lit ++ "-bsp -meta; -light -deluxemap\"\n}", 2));
    try testing.expect(directed("{\"deluxeMapping\" \"1\"}", 4));
    // not in pairs, not asked for, asked for in a way of its own, or lit again without
    try testing.expect(!directed(lit ++ "-light -deluxe\"\n}", 141));
    try testing.expect(!directed(lit ++ "-light -deluxe\"\n}", 0));
    try testing.expect(!directed(lit ++ "-light -fast\"\n}", 140));
    try testing.expect(!directed(lit ++ "-light -deluxe -deluxemode 1\"\n}", 140));
    try testing.expect(!directed(lit ++ "-light -deluxe; -light -fast\"\n}", 140));
    // another entity's, and what ends early
    try testing.expect(!directed("{\n}\n{\"deluxeMapping\" \"1\"}", 4));
    try testing.expect(!directed(lit, 4));
    try testing.expect(!directed("", 4));
}
