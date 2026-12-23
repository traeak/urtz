//! Marks on the map (bullet holes, blood, shadows): a polygon of the game,
//! projected onto the walls, curves and models of the map near it and cut to
//! their shape.  Replaces code/renderer/tr_marks.c, which stays in the tree as the
//! reference of marks_test.zig (test/r_marks_ref.c).
const cast = @import("cast").cast;
const c = @import("renderer_c");

const Vec3 = [3]f32;

/// Of the game's polygon, and of what is left of a triangle
const max_verts = 64;
/// Near the mark.  64 in the original: with more, a mark could be missing
const max_surfaces = 1024;

fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// a + b * s
fn along(a: Vec3, s: f32, b: Vec3) Vec3 {
    return .{ a[0] + b[0] * s, a[1] + b[1] * s, a[2] + b[2] * s };
}

// ---- cutting ---------------------------------------------------------------

const Plane = struct { normal: Vec3, dist: f32 };

pub const Polygon = struct {
    n: usize = 0,
    points: [max_verts]Vec3 = undefined,

    /// False if there is no room
    fn append(p: *Polygon, v: Vec3) bool {
        if (p.n == max_verts) return false;
        p.points[p.n] = v;
        p.n += 1;
        return true;
    }
};

const Side = enum { front, back, on };

/// What of a polygon is in front of a plane; nothing if that may have too
/// many corners.
pub fn chop(in: *const Polygon, out: *Polygon, normal: Vec3, dist: f32) void {
    const epsilon = 0.5;
    out.n = 0;
    if (max_verts - 2 <= in.n) return;

    var dists: [max_verts]f32 = undefined;
    var sides: [max_verts]Side = undefined;
    var any_front = false;
    var any_back = false;
    for (in.points[0..in.n], dists[0..in.n], sides[0..in.n]) |p, *d, *side| {
        d.* = dot(p, normal) - dist;
        side.* = if (epsilon < d.*) .front else if (d.* < -epsilon) .back else .on;
        any_front = any_front or side.* == .front;
        any_back = any_back or side.* == .back;
    }
    if (!any_front) return;
    if (!any_back) {
        out.n = in.n;
        @memcpy(out.points[0..in.n], in.points[0..in.n]);
        return;
    }
    for (0..in.n) |i| {
        const p = in.points[i];
        const next = if (i + 1 == in.n) 0 else i + 1;
        if (sides[i] != .back and !out.append(p)) break;
        if (sides[i] == .on or sides[next] == .on or sides[next] == sides[i]) continue;
        // where the edge goes through the plane
        const d = dists[i] - dists[next];
        const part = if (d == 0) 0 else dists[i] / d;
        if (!out.append(along(p, part, sub(in.points[next], p)))) break;
    } else return;
    // (a polygon that isn't convex, from coordinates too large for their
    // precision, can cross the plane more than twice: the C wrote past the
    // end)
    out.n = 0;
}

// ---- the surfaces near -----------------------------------------------------

const Surfaces = struct {
    n: usize = 0,
    list: [max_surfaces][*c]c.surfaceType_t = undefined,
};

fn boxSurfaces(start: *c.mnode_t, mins: *Vec3, maxs: *Vec3, found: *Surfaces, dir: Vec3) void {
    var node = start;
    while (node.contents == c.CONTENTS_NODE) {
        switch (c.BoxOnPlaneSide(mins, maxs, node.plane)) {
            1 => node = node.children[0],
            2 => node = node.children[1],
            else => {
                boxSurfaces(node.children[0], mins, maxs, found, dir);
                node = node.children[1];
            },
        }
    }
    if (node.nummarksurfaces <= 0) return;
    for (node.firstmarksurface[0..cast(usize, node.nummarksurfaces)]) |surf| {
        if (found.n == max_surfaces) break;
        // each once, though it is in several leaves; what takes no marks not
        // at all
        const seen = surf.*.viewCount == c.tr.viewCount;
        surf.*.viewCount = c.tr.viewCount;
        if (seen or !takesMarks(surf, mins, maxs, dir)) continue;
        found.list[found.n] = surf.*.data;
        found.n += 1;
    }
}

fn takesMarks(surf: *const c.msurface_t, mins: *Vec3, maxs: *Vec3, dir: Vec3) bool {
    const shader = surf.shader;
    if (shader.*.surfaceFlags & (c.SURF_NOIMPACT | c.SURF_NOMARKS) != 0 or shader.*.contentFlags & c.CONTENTS_FOG != 0) return false;
    // they would stay behind
    if (shader.*.isPlant != 0 and 0 < c.r_plantSway.*.value) return false;
    switch (surf.data.*) {
        c.SF_GRID => {
            const g: *c.srfGridMesh_t = @ptrCast(@alignCast(surf.data));
            return near(&g.meshBounds, mins, maxs);
        },
        c.SF_TRIANGLES => {
            // not on leaves and the like, nor on what moves
            const s: *c.srfTriangles_t = @ptrCast(@alignCast(surf.data));
            return shader.*.sort <= c.SS_OPAQUE and shader.*.numDeforms == 0 and near(&s.bounds, mins, maxs);
        },
        c.SF_FACE => {
            // its plane goes through the box, and faces the mark
            const f: *c.srfSurfaceFace_t = @ptrCast(@alignCast(surf.data));
            const side = c.BoxOnPlaneSide(mins, maxs, &f.plane);
            return side != 1 and side != 2 and !(-0.5 < dot(f.plane.normal, dir));
        },
        else => return false,
    }
}

/// A mark goes 32 deep, which its box may not; and what chop() may be off
const margin = 33;

fn near(bounds: *const [2]Vec3, mins: *const Vec3, maxs: *const Vec3) bool {
    for (bounds[0], bounds[1], mins, maxs) |low, high, min, max| if (max + margin < low or high < min - margin) return false;
    return true;
}

// ---- marks -----------------------------------------------------------------

const Marks = struct {
    planes: []const Plane,
    points: []Vec3,
    fragments: []c.markFragment_t,
    num_points: usize = 0,
    num_fragments: usize = 0,

    /// What of a triangle is in the projected polygon.  False when there is
    /// no room for more fragments.
    fn triangle(m: *Marks, corners: [3]Vec3) bool {
        var polygons: [2]Polygon = undefined;
        polygons[0].n = 3;
        polygons[0].points[0..3].* = corners;
        var now: u1 = 0;
        for (m.planes) |p| {
            chop(&polygons[now], &polygons[now ^ 1], p.normal, p.dist);
            now ^= 1;
            if (polygons[now].n == 0) return true;
        }
        const left = polygons[now].points[0..polygons[now].n];
        if (m.points.len - m.num_points < left.len) return true;
        @memcpy(m.points[m.num_points..][0..left.len], left);
        m.fragments[m.num_fragments] = .{ .firstPoint = cast(c_int, m.num_points), .numPoints = cast(c_int, left.len) };
        m.num_points += left.len;
        m.num_fragments += 1;
        return m.num_fragments < m.fragments.len;
    }

    fn grid(m: *Marks, g: *c.srfGridMesh_t, dir: Vec3) bool {
        // Its triangles at full detail, whatever is drawn of it
        const width = cast(usize, g.width);
        const verts: [*]c.drawVert_t = @ptrCast(&g.verts);
        for (1..@max(cast(usize, g.height), 1)) |row| for (1..@max(width, 1)) |column| {
            const v = verts + (row - 1) * width + column - 1;
            // In double, as the C's
            if (!m.curved(.{ &v[0], &v[width], &v[1] }, dir, -0.1)) return false;
            if (!m.curved(.{ &v[1], &v[width], &v[width + 1] }, dir, -0.05)) return false;
        };
        return true;
    }

    fn model(m: *Marks, s: *c.srfTriangles_t, dir: Vec3) bool {
        if (s.numIndexes < 3) return true;
        const verts: [*]c.drawVert_t = @ptrCast(s.verts);
        const indexes: [*]const [3]c_int = @ptrCast(s.indexes);
        for (indexes[0..cast(usize, @divTrunc(s.numIndexes, 3))]) |t| {
            if (!m.curved(.{ &verts[cast(usize, t[0])], &verts[cast(usize, t[1])], &verts[cast(usize, t[2])] }, dir, -0.1)) return false;
        }
        return true;
    }

    fn curved(m: *Marks, verts: [3]*const c.drawVert_t, dir: Vec3, facing: f64) bool {
        var p: [3]Vec3 = undefined;
        for (&p, verts) |*out, v| out.* = lifted(v.xyz, v.normal);
        var normal = cross(sub(p[0], p[1]), sub(p[2], p[1]));
        c.VectorNormalizeFast(&normal);
        return !(dot(normal, dir) < facing) or m.triangle(p);
    }

    fn face(m: *Marks, f: *c.srfSurfaceFace_t) bool {
        const bytes: [*]u8 = @ptrCast(f);
        const indexes: [*]const [3]c_int = @ptrCast(@alignCast(bytes + cast(usize, f.ofsIndices)));
        const points: [*]const [c.VERTEXSIZE]f32 = @ptrCast(&f.points);
        // (whole triangles: a map can have an index or two more, and the C
        // read on after them)
        for (indexes[0..cast(usize, @divTrunc(f.numIndices, 3))]) |corners| {
            var p: [3]Vec3 = undefined;
            for (&p, corners) |*out, i| out.* = lifted(points[cast(usize, i)][0..3].*, f.plane.normal);
            if (!m.triangle(p)) return false;
        }
        return true;
    }
};

/// How far marks are from the surface: not at all (-0 becomes 0, as the C's)
fn lifted(point: Vec3, normal: Vec3) Vec3 {
    return along(point, 0, normal);
}

pub export fn R_MarkFragments(num_points: c_int, points: [*c]const Vec3, projection: *const Vec3, max_points: c_int, point_buffer: [*c]f32, max_fragments: c_int, fragment_buffer: [*c]c.markFragment_t) c_int {
    // so that no surface has been seen
    c.tr.viewCount +%= 1;

    // (without points the C read one, and before its planes for fewer than
    // none; without room for a fragment it wrote as many as it found; and
    // without a map it crashed)
    if (num_points < 1 or max_fragments < 1 or c.tr.world == null) return 0;

    var dir: Vec3 = undefined;
    _ = c.VectorNormalize2(projection, &dir);

    var mins: Vec3 = undefined;
    var maxs: Vec3 = undefined;
    c.ClearBounds(&mins, &maxs);
    for (points[0..cast(usize, num_points)]) |p| {
        // and in front of it, for the leaves on that side of the wall
        for ([_]Vec3{ p, add(p, projection.*), along(p, -20, dir) }) |v| c.AddPointToBounds(&v, &mins, &maxs);
    }

    // The sides of the projected polygon, and how near and far it goes
    const polygon = points[0..@min(cast(usize, num_points), max_verts)];
    var planes: [max_verts + 2]Plane = undefined;
    for (polygon, planes[0..polygon.len], 1..) |p, *plane, next| {
        const edge = sub(polygon[if (next == polygon.len) 0 else next], p);
        var normal = cross(edge, sub(p, add(p, projection.*)));
        c.VectorNormalizeFast(&normal);
        plane.* = .{ .normal = normal, .dist = dot(normal, p) };
    }
    const back: Vec3 = .{ -dir[0], -dir[1], -dir[2] };
    planes[polygon.len] = .{ .normal = dir, .dist = dot(dir, polygon[0]) - 32 };
    planes[polygon.len + 1] = .{ .normal = back, .dist = dot(back, polygon[0]) - 20 };

    var found: Surfaces = .{};
    boxSurfaces(c.tr.world.*.nodes, &mins, &maxs, &found, dir);

    const point_room = cast(usize, @max(max_points, 0));
    var marks: Marks = .{
        .planes = planes[0 .. polygon.len + 2],
        .points = if (point_room == 0) &.{} else @as([*]Vec3, @ptrCast(point_buffer))[0..point_room],
        .fragments = fragment_buffer[0..cast(usize, max_fragments)],
    };
    for (found.list[0..found.n]) |surface| {
        const room = switch (surface.*) {
            c.SF_GRID => marks.grid(@ptrCast(@alignCast(surface)), dir),
            c.SF_FACE => marks.face(@ptrCast(@alignCast(surface))),
            c.SF_TRIANGLES => marks.model(@ptrCast(@alignCast(surface)), dir),
            else => true,
        };
        if (!room) break;
    }
    return cast(c_int, marks.num_fragments);
}
