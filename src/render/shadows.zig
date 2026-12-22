//! The shadows of entities: volumes counted in the stencil buffer
//! (cg_shadows 2) and flat ones on the ground (cg_shadows 3).  Replaces
//! code/renderer/tr_shadows.c, which stays in the tree as the reference of
//! sky_test.zig (test/r_sky_ref.c).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");

const Vec3 = [3]f32;
const tess = &c.tess;
const backEnd = &c.backEnd;

fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

// ---- volumes ----------------------------------------------------------------

const Edge = struct {
    to: c.glIndex_t,
    /// Its triangle faces the light
    lit: bool,
};

/// The edges from a vertex, for each; more than that are left out
const max_edges = 32;
var edges: [c.SHADER_MAX_VERTEXES][max_edges]Edge = undefined;
var edge_counts: [c.SHADER_MAX_VERTEXES]u8 = undefined;
/// Two triangles for each edge of all triangles
var side_indexes: [c.SHADER_MAX_INDEXES * 6]c.glIndex_t = undefined;

fn edgesOf(vertex: usize) []const Edge {
    return edges[vertex][0..edge_counts[vertex]];
}

fn addEdge(from: c.glIndex_t, to: c.glIndex_t, lit: bool) void {
    const n = &edge_counts[from];
    if (n.* == max_edges) return;
    edges[from][n.*] = .{ .to = to, .lit = lit };
    n.* += 1;
}

/// The other triangle of the edge, if there is one, is in the light too
fn inside(from: usize, to: c.glIndex_t) bool {
    for (edgesOf(to)) |edge| {
        if (edge.to == from and edge.lit) return true;
    }
    return false;
}

/// The sides of the volume: from the outline that the light sees of the batch
/// to the vertexes moved away from the light
fn sides(verts: usize) []const c.glIndex_t {
    const far: c.glIndex_t = cast(c_uint, verts);
    var n: usize = 0;
    for (0..verts) |i| for (edgesOf(i)) |edge| {
        if (!edge.lit or inside(i, edge.to)) continue;
        const a: c.glIndex_t = cast(c_uint, i);
        const b = edge.to;
        side_indexes[n..][0..6].* = .{ a, a + far, b, b, a + far, b + far };
        n += 6;
    };
    return side_indexes[0..n];
}

/// The batch is an entity's that throws a shadow
pub export fn RB_ShadowTessEnd() void {
    // there has to be room for the vertexes once more
    if (c.SHADER_MAX_VERTEXES / 2 <= tess.numVertexes or c.glConfig.stencilBits < 4) return;
    const verts: usize = cast(usize, tess.numVertexes);
    const light = backEnd.currentEntity.*.lightDir;

    for (tess.xyz[0..verts], tess.xyz[verts..][0..verts]) |v, *to| {
        for (to[0..3], v[0..3], light) |*x, from, dir| x.* = from + dir * -512;
    }

    @memset(edge_counts[0..verts], 0);
    var i: usize = 0;
    while (i + 3 <= tess.numIndexes) : (i += 3) {
        const t = tess.indexes[i..][0..3];
        const v1 = tess.xyz[t[0]];
        const v2 = tess.xyz[t[1]];
        const v3 = tess.xyz[t[2]];
        const a: Vec3 = .{ v2[0] - v1[0], v2[1] - v1[1], v2[2] - v1[2] };
        const b: Vec3 = .{ v3[0] - v1[0], v3[1] - v1[1], v3[2] - v1[2] };
        const normal: Vec3 = .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
        const lit = 0 < dot(normal, light);
        addEdge(t[0], t[1], lit);
        addEdge(t[1], t[2], lit);
        addEdge(t[2], t[0], lit);
    }

    const indexes = sides(verts);
    if (indexes.len == 0) return;
    var d = std.mem.zeroes(c.rhiDraw_t);
    d.source = c.RHI_SRC_SHADOW;
    d.stateBits = c.GLS_SRCBLEND_ONE | c.GLS_DSTBLEND_ZERO;
    d.numVertexes = cast(c_int, verts * 2);
    d.numIndexes = cast(c_int, indexes.len);
    d.indexes = indexes.ptr;
    d.xyz = &tess.xyz[0];
    d.xyzStride = @sizeOf([4]f32);
    d.image[0] = c.tr.whiteImage;

    // in at the front, out at the back (rhi.zig swaps them in a mirror)
    d.cullType = c.CT_BACK_SIDED;
    d.stencil = c.RHI_STENCIL_INCR;
    c.rhi.Draw.?(&d);
    d.cullType = c.CT_FRONT_SIDED;
    d.stencil = c.RHI_STENCIL_DECR;
    c.rhi.Draw.?(&d);
}

/// Darkens what is in a volume.  After all of them, as the shadows of the
/// parts of a body would add up
pub export fn RB_ShadowFinish() void {
    if (c.r_shadows.*.integer != 2 or c.glConfig.stencilBits < 4) return;
    const indexes = [6]c.glIndex_t{ 0, 1, 2, 0, 2, 3 };
    const xyz = [4][4]f32{ .{ -100, 100, -10, 0 }, .{ 100, 100, -10, 0 }, .{ 100, -100, -10, 0 }, .{ -100, -100, -10, 0 } };

    c.rhi.SetClipPlane.?(null);
    c.rhi.SetModelView.?(&[16]f32{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    });
    var d = std.mem.zeroes(c.rhiDraw_t);
    d.source = c.RHI_SRC_SHADOW;
    d.stencil = c.RHI_STENCIL_NONZERO;
    d.stateBits = c.GLS_DEPTHMASK_TRUE | c.GLS_SRCBLEND_DST_COLOR | c.GLS_DSTBLEND_ZERO;
    d.cullType = c.CT_TWO_SIDED;
    d.numVertexes = xyz.len;
    d.numIndexes = indexes.len;
    d.indexes = &indexes;
    d.xyz = &xyz[0];
    d.xyzStride = @sizeOf([4]f32);
    d.color = .{ 0.6, 0.6, 0.6, 1 };
    d.image[0] = c.tr.whiteImage;
    c.rhi.Draw.?(&d);
    c.rhi.SetModelView.?(&backEnd.viewParms.world.modelMatrix);
}

// ---- flat ones --------------------------------------------------------------

/// Presses the batch flat on the ground below the entity, away from the light
pub export fn RB_ProjectionShadowDeform() callconv(.c) void {
    const o = &backEnd.@"or";
    const up: Vec3 = .{ o.axis[0][2], o.axis[1][2], o.axis[2][2] };
    const height = o.origin[2] - backEnd.currentEntity.*.e.shadowPlane;
    var light = backEnd.currentEntity.*.lightDir;
    var d = dot(light, up);
    // not too long, and not upwards
    if (@as(f64, d) < 0.5) {
        for (&light, up) |*x, y| x.* = cast(f32, @as(f64, x.*) + (0.5 - @as(f64, d)) * @as(f64, y));
        d = dot(light, up);
    }
    d = cast(f32, 1.0 / @as(f64, d));
    for (&light) |*x| x.* *= d;

    if (tess.numVertexes <= 0) return;
    for (tess.xyz[0..cast(usize, tess.numVertexes)]) |*v| {
        const h = dot(v[0..3].*, up) + height;
        for (v[0..3], light) |*x, dir| x.* -= dir * h;
    }
}
