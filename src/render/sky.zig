//! The sky: a box of six pictures far away, clouds on a dome above it, and the
//! sun.  Replaces code/renderer/tr_sky.c, which stays in the tree as the
//! reference of sky_test.zig (test/r_sky_ref.c).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");

const Vec3 = [3]f32;
const tess = &c.tess;
const backEnd = &c.backEnd;

/// A side of the box is a grid of squares; only those that are seen are drawn
const squares = 8;
const half = squares / 2;
const points = squares + 1;
const side_count = 6;

fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

// ---- what is seen of the box ------------------------------------------------

/// What is seen of the six sides, from -1 to 1
const Seen = struct {
    min: [side_count][2]f32 = @splat(@splat(9999)),
    max: [side_count][2]f32 = @splat(@splat(-9999)),

    /// The same in points of the grid, 0 to 8; null if there is no square
    fn grid(seen: *const Seen, side: usize) ?Grid {
        var g: Grid = undefined;
        for (&g.min, &g.max, seen.min[side], seen.max[side]) |*to_min, *to_max, min, max| {
            const from = std.math.clamp(@floor(min * half), -half, half);
            const to = std.math.clamp(@ceil(max * half), -half, half);
            if (to <= from) return null;
            to_min.* = cast(usize, from + half);
            to_max.* = cast(usize, to + half);
        }
        return g;
    }
};

const Grid = struct {
    min: [2]usize,
    max: [2]usize,

    /// The points of a row
    fn columns(g: Grid) usize {
        return g.max[0] - g.min[0] + 1;
    }
};

/// One of the axes, 1 to 3, the other way around if it is negative
fn along(v: Vec3, axis: i8) f32 {
    const x = v[@abs(axis) - 1];
    return if (axis < 0) -x else x;
}

/// The polygon is in front of one side of the box
fn addPolygon(seen: *Seen, polygon: []const Vec3) void {
    const to_st = [side_count][3]i8{ .{ -2, 3, 1 }, .{ 2, 3, -1 }, .{ 1, 3, 2 }, .{ -1, 3, -2 }, .{ -2, -1, 3 }, .{ -2, 1, -3 } };
    var sum: Vec3 = @splat(0);
    for (polygon) |v| {
        for (&sum, v) |*to, x| to.* += x;
    }
    const a: Vec3 = .{ @abs(sum[0]), @abs(sum[1]), @abs(sum[2]) };
    const axis: usize = if (a[1] < a[0] and a[2] < a[0]) 0 else if (a[2] < a[1] and a[0] < a[1]) 1 else 2;
    const side = axis * 2 + @intFromBool(sum[axis] < 0);

    const axes = to_st[side];
    for (polygon) |v| {
        const depth = along(v, axes[2]);
        if (@as(f64, depth) < 0.001) continue; // nearly beside the viewer
        for (&seen.min[side], &seen.max[side], axes[0..2]) |*min, *max, st_axis| {
            const x = along(v, st_axis) / depth;
            if (x < min.*) min.* = x;
            if (max.* < x) max.* = x;
        }
    }
}

const clip_max = 64;

/// Cuts a polygon along the edges of the box
fn clipPolygon(seen: *Seen, polygon: []const Vec3, stage: usize) void {
    const planes = [side_count]Vec3{ .{ 1, 1, 0 }, .{ 1, -1, 0 }, .{ 0, -1, 1 }, .{ 0, 1, 1 }, .{ 1, 0, 1 }, .{ -1, 0, 1 } };
    if (clip_max - 2 < polygon.len) {
        c.ri.Error.?(c.ERR_DROP, "ClipSkyPolygon: MAX_CLIP_VERTS");
        unreachable; // Error doesn't return
    }
    if (stage == planes.len) return addPolygon(seen, polygon);

    const epsilon = 0.1;
    const Side = enum { front, back, on };
    var dists: [clip_max]f32 = undefined;
    var sides: [clip_max]Side = undefined;
    var front = false;
    var back = false;
    for (polygon, dists[0..polygon.len], sides[0..polygon.len]) |v, *dist, *side| {
        dist.* = dot(v, planes[stage]);
        side.* = if (epsilon < dist.*) .front else if (dist.* < -epsilon) .back else .on;
        front = front or side.* == .front;
        back = back or side.* == .back;
    }
    if (!front or !back) return clipPolygon(seen, polygon, stage + 1);

    var parts: [2][clip_max]Vec3 = undefined;
    var counts: [2]usize = .{ 0, 0 };
    for (polygon, 0..) |v, i| {
        const next = if (i + 1 < polygon.len) i + 1 else 0;
        for (&parts, &counts, [2]Side{ .back, .front }) |*part, *n, other| {
            if (sides[i] == other) continue;
            part[n.*] = v;
            n.* += 1;
        }
        if (sides[i] == .on or sides[next] == .on or sides[next] == sides[i]) continue;
        const d = dists[i] / (dists[i] - dists[next]);
        var cut: Vec3 = undefined;
        for (&cut, v, polygon[next]) |*to, x, y| to.* = x + d * (y - x);
        for (&parts, &counts) |*part, *n| {
            part[n.*] = cut;
            n.* += 1;
        }
    }
    for (&parts, counts) |*part, n| clipPolygon(seen, part[0..n], stage + 1);
}

/// What the sky's surfaces, which are in the batch, let see of the box
fn look() Seen {
    var seen: Seen = .{};
    const origin = backEnd.viewParms.@"or".origin;
    var i: usize = 0;
    while (i < tess.numIndexes) : (i += 3) {
        var triangle: [3]Vec3 = undefined;
        for (&triangle, tess.indexes[i..][0..3]) |*to, index| {
            const v = tess.xyz[index];
            to.* = .{ v[0] - origin[0], v[1] - origin[1], v[2] - origin[2] };
        }
        clipPolygon(&seen, &triangle, 0);
    }
    return seen;
}

// ---- the box ----------------------------------------------------------------

/// From -1 to 1, for a point of the grid
fn fraction(point: usize) f32 {
    return (cast(f32, point) - half) / half;
}

/// A point of the box, as far as there is still something to see
fn boxPoint(side: usize, s: f32, t: f32) Vec3 {
    const from_st = [side_count][3]i8{ .{ 3, -1, 2 }, .{ -3, 1, 2 }, .{ 1, 3, 2 }, .{ -1, -3, 2 }, .{ -2, -1, 3 }, .{ 2, -1, -3 } };
    const size: f32 = cast(f32, @as(f64, backEnd.viewParms.zFar) / 1.75); // sqrt(3)
    const b: Vec3 = .{ s * size, t * size, size };
    const axes = from_st[side];
    return .{ along(b, axes[0]), along(b, axes[1]), along(b, axes[2]) };
}

fn drawBox(seen: *const Seen, shader: *const c.shader_t) void {
    const pictures = [side_count]usize{ 0, 2, 1, 3, 4, 5 };
    for (pictures, 0..) |picture, side| {
        const g = seen.grid(side) orelse continue;
        const columns = g.columns();

        var xyz: [points * points][4]f32 = undefined;
        var st: [points * points][2]f32 = undefined;
        var indexes: [squares * squares * 6]c.glIndex_t = undefined;
        var verts: usize = 0;
        for (g.min[1]..g.max[1] + 1) |t| for (g.min[0]..g.max[0] + 1) |s| {
            const p = boxPoint(side, fraction(s), fraction(t));
            xyz[verts] = .{ p[0], p[1], p[2], 0 };
            st[verts] = .{ (fraction(s) + 1) * 0.5, 1 - (fraction(t) + 1) * 0.5 };
            verts += 1;
        };
        var n: usize = 0;
        for (0..g.max[1] - g.min[1]) |t| for (0..columns - 1) |s| {
            const a: c.glIndex_t = cast(c_uint, t * columns + s);
            const b: c.glIndex_t = cast(c_uint, (t + 1) * columns + s);
            indexes[n..][0..6].* = .{ a, b, a + 1, a + 1, b, b + 1 };
            n += 6;
        };

        const light = c.tr.identityLight;
        var d = std.mem.zeroes(c.rhiDraw_t);
        d.source = c.RHI_SRC_SKY;
        d.cullType = c.CT_TWO_SIDED;
        d.numVertexes = cast(c_int, verts);
        d.numIndexes = cast(c_int, n);
        d.indexes = &indexes;
        d.xyz = &xyz[0];
        d.xyzStride = @sizeOf([4]f32);
        d.color = .{ light, light, light, 1 };
        d.image[0] = shader.sky.outerbox[picture];
        d.st[0] = &st[0];
        d.stStride[0] = @sizeOf([2]f32);
        c.rhi.Draw.?(&d);
    }
}

// ---- the clouds -------------------------------------------------------------

/// Where the points of the box are on the clouds
var cloud_st: [side_count][points][points][2]f32 = @splat(@splat(@splat(.{ 0, 0 })));

/// For the shader being loaded.  The clouds are on a ball of that height above
/// a world with a radius of 4096
pub export fn R_InitSkyTexCoords(height: f32) void {
    const radius: f32 = 4096;
    // no map has set it yet
    backEnd.viewParms.zFar = 1024;
    for (&cloud_st, 0..) |*rows, side| for (rows, 0..) |*row, t| for (row, 0..) |*st, s| {
        const v = boxPoint(side, fraction(s), fraction(t));
        const x2 = v[0] * v[0];
        const y2 = v[1] * v[1];
        const z2 = v[2] * v[2];
        const h2 = height * height;
        const under_root = z2 * (radius * radius) +
            2 * x2 * radius * height + x2 * h2 +
            2 * y2 * radius * height + y2 * h2 +
            2 * z2 * radius * height + z2 * h2;
        const root: f64 = 2 * @sqrt(@as(f64, under_root));
        const p: f32 = cast(f32, @as(f64, 1 / (2 * dot(v, v))) * (@as(f64, -2 * v[2] * radius) + root));
        var hit: Vec3 = .{ v[0] * p, v[1] * p, v[2] * p + radius };
        _ = c.VectorNormalize(&hit);
        st.* = .{ c.Q_acos(hit[0]), c.Q_acos(hit[1]) };
    };
}

/// The batch becomes the clouds, for the stages of the shader.  Nothing is
/// drawn below the viewer
fn cloudBatch(seen: *const Seen) void {
    tess.numIndexes = 0;
    tess.numVertexes = 0;
    if (tess.shader.*.sky.cloudHeight == 0 or tess.xstages[0] == null) return;

    const origin = backEnd.viewParms.@"or".origin;
    for (0..side_count - 1) |side| {
        const g = seen.grid(side) orelse continue;
        const first: usize = cast(usize, tess.numVertexes);
        var v = first;
        for (g.min[1]..g.max[1] + 1) |t| for (g.min[0]..g.max[0] + 1) |s| {
            const p = boxPoint(side, fraction(s), fraction(t));
            tess.xyz[v][0..3].* = .{ p[0] + origin[0], p[1] + origin[1], p[2] + origin[2] };
            tess.texCoords[v][0] = cloud_st[side][t][s];
            v += 1;
        };
        tess.numVertexes = cast(c_int, v);

        const columns = g.columns();
        for (0..g.max[1] - g.min[1]) |t| for (0..columns - 1) |s| {
            const a: c.glIndex_t = cast(c_uint, first + t * columns + s);
            const b: c.glIndex_t = cast(c_uint, first + (t + 1) * columns + s);
            tess.indexes[cast(usize, tess.numIndexes)..][0..6].* = .{ a, b, a + 1, b, b + 1, a + 1 };
            tess.numIndexes += 6;
        };
    }
}

// ---- the sky and the sun ----------------------------------------------------

/// The matrix with the viewer as its origin
fn aroundViewer(matrix: *const [16]f32) void {
    const o = backEnd.viewParms.@"or".origin;
    const translate: [16]f32 = .{
        1,    0,    0,    0,
        0,    1,    0,    0,
        0,    0,    1,    0,
        o[0], o[1], o[2], 1,
    };
    var modelview: [16]f32 = undefined;
    c.myGlMultMatrix(&translate, matrix, &modelview);
    c.rhi.SetModelView.?(&modelview);
}

/// Draws the batch of a sky shader
pub export fn RB_StageIteratorSky() callconv(.c) void {
    if (c.r_fastsky.*.integer != 0) return;
    const seen = look();

    // behind everything; with r_showsky in front, to see how much there is
    const depth: f32 = if (c.r_showsky.*.integer != 0) 0 else 1;
    c.rhi.SetDepthRange.?(depth, depth);

    const shader = tess.shader;
    const first = shader.*.sky.outerbox[0];
    if (first != null and first != c.tr.defaultImage) {
        aroundViewer(&backEnd.@"or".modelMatrix);
        drawBox(&seen, shader);
        c.rhi.SetModelView.?(&backEnd.@"or".modelMatrix);
    }

    cloudBatch(&seen);
    c.RB_StageIteratorGeneric();

    c.rhi.SetDepthRange.?(0, 1);
    backEnd.skyRenderedThisView = c.qtrue; // there can be a sun
}

/// Not used, as in the C: the back end doesn't ask for it
pub export fn RB_DrawSun() void {
    if (backEnd.skyRenderedThisView == 0 or c.r_drawSun.*.integer == 0) return;
    aroundViewer(&backEnd.viewParms.world.modelMatrix);

    const dist: f32 = cast(f32, @as(f64, backEnd.viewParms.zFar) / 1.75); // sqrt(3)
    const size: f32 = cast(f32, @as(f64, dist) * 0.4);
    const sun = c.tr.sunDirection;
    var a: Vec3 = undefined;
    c.PerpendicularVector(&a, &sun);
    const b: Vec3 = .{ sun[1] * a[2] - sun[2] * a[1], sun[2] * a[0] - sun[0] * a[2], sun[0] * a[1] - sun[1] * a[0] };

    c.rhi.SetDepthRange.?(1, 1);
    c.RB_BeginSurface(c.tr.sunShader, tess.fogNum);
    const corners = [4][2]f32{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 } };
    for (tess.xyz[0..4], tess.texCoords[0..4], corners) |*xyz, *st, corner| {
        for (xyz[0..3], sun, a, b) |*to, o, x, y| {
            const along_a = x * size;
            const along_b = y * size;
            const p = if (corner[1] == 0) o * dist - along_a else o * dist + along_a;
            to.* = if (corner[0] == 0) p - along_b else p + along_b;
        }
        st[0] = corner;
    }
    tess.vertexColors[0..4].* = @splat(@splat(255));
    tess.indexes[0..6].* = .{ 0, 1, 2, 0, 2, 3 };
    tess.numVertexes = 4;
    tess.numIndexes = 6;
    c.RB_EndSurface();

    c.rhi.SetDepthRange.?(0, 1);
    c.rhi.SetModelView.?(&backEnd.viewParms.world.modelMatrix);
}
