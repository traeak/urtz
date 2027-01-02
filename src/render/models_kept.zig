//! The models that have only one pose, as all weapons do, kept on the graphics
//! card: such a surface is drawn by its indexes alone (r_modelsOnCard).
//!
//! Their vertexes are there as vertex.zig gives them to the card where it works
//! out the light itself: with normals.  So a batch is drawn from there only if
//! all stages of its shader are lit that way and nothing else needs the
//! vertexes; else it is drawn from `tess` as ever.  still.zig keeps the map the
//! same way, and knows where the vertexes of a batch are.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const layers = @import("layers.zig");
const Vertex = @import("vertex.zig").Vertex;

const tess = &c.tess;
const allocator = std.heap.c_allocator;

/// Where the vertexes of a surface begin on the card, by its address
var places: std.AutoHashMapUnmanaged(usize, u32) = .empty;

pub fn placeOf(surface: usize) ?u32 {
    if (places.count() == 0) return null;
    return places.get(surface);
}

/// When models are loaded anew: what is at their addresses changes
pub fn forget() void {
    places.clearRetainingCapacity();
}

/// Whether the GPU can work out this stage's colours: the light on the entity
/// and nothing else, and the place of a second texture free for the normals
pub fn litOnGpu(stage: *const c.shaderStage_t) bool {
    return c.r_modelLight.*.integer != 0 and stage.rgbGen == c.CGEN_LIGHTING_DIFFUSE and
        (stage.alphaGen == c.AGEN_IDENTITY or stage.alphaGen == c.AGEN_SKIP) and
        stage.bundle[1].image[0] == null and
        (tess.fogNum == 0 or stage.adjustColorsForFog == c.ACFF_NONE);
}

/// Whether nothing that draws the batch's shader looks at the vertexes
pub fn allowed() bool {
    const shader = tess.shader;
    if (shader == c.tr.shadowShader or shader.*.entityMergable != 0 or shader.*.numDeforms != 0 or tess.fogNum != 0) return false;
    if (c.r_showtris.*.integer != 0 or c.r_shownormals.*.integer != 0 or c.r_lightmap.*.integer != 0) return false;
    if (shader.*.optimalStageIteratorFunc == &c.RB_StageIteratorVertexLitTexture) return c.r_modelLight.*.integer != 0;
    if (shader.*.optimalStageIteratorFunc != &c.RB_StageIteratorGeneric) return false;

    const stages = shader.*.stages[0..];
    if (stages[0] == null) return false;
    var first: usize = 0;
    // (as shade.zig's drawLayers)
    if (c.r_mergeLayers.*.integer != 0 and layers.are(stages)) {
        if (!litOnGpu(stages[0]) or layers.moved(stages[1]) == null) return false;
        first = layers.count;
    }
    for (stages[first..]) |stage| {
        if (stage == null) break;
        const bundle = &stage.*.bundle[0];
        if (!litOnGpu(stage) or bundle.tcGen != c.TCGEN_TEXTURE or 0 < bundle.numTexMods) return false;
    }
    return true;
}

/// so many at most (64 MB)
const most = 1 << 21;

/// Puts surfaces on the card, in place of what is there.  `source` has next(),
/// which gives each one's address and number of vertexes, and write(), which
/// gives the last one's vertexes.  What there is no memory for is drawn as before
pub fn store(source: anytype) void {
    forget();
    const give = c.rhi.StoreModels orelse return;
    _ = give(0, null);
    if (c.r_modelsOnCard.*.integer == 0) return;
    var verts: std.ArrayList(Vertex) = .empty;
    defer verts.deinit(allocator);
    while (source.next()) |surface| {
        if (surface.verts == 0 or most < verts.items.len + surface.verts) continue;
        const place = verts.items.len;
        const room = verts.addManyAsSlice(allocator, surface.verts) catch break;
        source.write(room);
        places.put(allocator, surface.address, cast(u32, place)) catch break;
    }
    if (verts.items.len == 0) return;
    if (give(cast(c_int, verts.items.len), verts.items.ptr) == 0) return forget();
    const size: f64 = @floatFromInt(verts.items.len * @sizeOf(Vertex));
    c.ri.Printf.?(c.PRINT_ALL, "%d vertexes of models are on the graphics card (%.1f MB)\n", cast(c_int, verts.items.len), size / (1 << 20));
}
