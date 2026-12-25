//! The views of a frame: the matrices, the frustum and what it culls, the
//! list of surfaces to draw and its sorting, and the views in mirrors and
//! portals.  Holds the renderer's state (`tr`, `ri`).  Replaces
//! code/renderer/tr_main.c, which stays in the tree as the reference of
//! main_test.zig (test/r_main_ref.c).
//!
//! The same views and lists as the C, with two faults fixed there too: the
//! list of surfaces doesn't run over its end, and the plane of a triangle
//! without an area has a distance.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const still = @import("still.zig");

const Vec3 = [3]f32;
const Matrix = [16]f32;
const DrawSurf = c.drawSurf_t;
const Entity = c.trRefEntity_t;
const ViewParms = c.viewParms_t;

extern fn sin(x: f64) f64;
extern fn cos(x: f64) f64;
extern fn tan(x: f64) f64;

pub export var tr: c.trGlobals_t = std.mem.zeroes(c.trGlobals_t);
pub export var ri: c.refimport_t = std.mem.zeroes(c.refimport_t);

/// What entities without a surface of their own (sprites, beams) have in the list
var entity_surface: c.surfaceType_t = c.SF_ENTITY;

// ---- numbers ---------------------------------------------------------------

/// C's (int) as x86 does it: what doesn't fit, and NaN, is the lowest int.
fn toInt(x: f64) c_int {
    return if (-2147483649.0 < x and x < 2147483648.0) cast(c_int, x) else std.math.minInt(c_int);
}

inline fn float(n: c_int) f32 {
    return cast(f32, n);
}

inline fn at(n: anytype) usize {
    return cast(usize, n);
}

fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

/// 0 - v, which is never -0
fn negated(v: Vec3) Vec3 {
    return sub(@splat(0), v);
}

fn scaled(v: Vec3, s: f32) Vec3 {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}

/// v + s * dir
fn along(v: Vec3, s: f32, dir: Vec3) Vec3 {
    return .{ v[0] + dir[0] * s, v[1] + dir[1] * s, v[2] + dir[2] * s };
}

// ---- culling ---------------------------------------------------------------

/// Where a box in the current entity's space is to the view
pub export fn R_CullLocalBox(bounds: *const [2]Vec3) c_int {
    if (c.r_nocull.*.integer != 0) return c.CULL_CLIP;

    const Corners = @Vector(8, f32);
    const lo = bounds[0];
    const hi = bounds[1];
    const x: Corners = .{ lo[0], hi[0], lo[0], hi[0], lo[0], hi[0], lo[0], hi[0] };
    const y: Corners = .{ lo[1], lo[1], hi[1], hi[1], lo[1], lo[1], hi[1], hi[1] };
    const z: Corners = .{ lo[2], lo[2], lo[2], lo[2], hi[2], hi[2], hi[2], hi[2] };
    const o = &tr.@"or";
    var world: [3]Corners = undefined;
    for (&world, 0..) |*to, k| {
        to.* = @as(Corners, @splat(o.origin[k])) + @as(Corners, @splat(o.axis[0][k])) * x +
            @as(Corners, @splat(o.axis[1][k])) * y + @as(Corners, @splat(o.axis[2][k])) * z;
    }

    var clipped = false;
    for (&tr.viewParms.frustum) |*plane| {
        const n = plane.normal;
        const dists = world[0] * @as(Corners, @splat(n[0])) + world[1] * @as(Corners, @splat(n[1])) + world[2] * @as(Corners, @splat(n[2]));
        const in_front = @as(Corners, @splat(plane.dist)) < dists;
        if (!@reduce(.Or, in_front)) return c.CULL_OUT;
        if (!@reduce(.And, in_front)) clipped = true;
    }
    return if (clipped) c.CULL_CLIP else c.CULL_IN;
}

pub export fn R_CullLocalPointAndRadius(pt: *const Vec3, radius: f32) c_int {
    const world = pointToWorld(pt.*);
    return R_CullPointAndRadius(&world, radius);
}

pub export fn R_CullPointAndRadius(pt: *const Vec3, radius: f32) c_int {
    if (c.r_nocull.*.integer != 0) return c.CULL_CLIP;
    var clipped = false;
    for (&tr.viewParms.frustum) |*plane| {
        const dist = dot(pt.*, plane.normal) - plane.dist;
        if (dist < -radius) return c.CULL_OUT;
        if (dist <= radius) clipped = true;
    }
    return if (clipped) c.CULL_CLIP else c.CULL_IN;
}

// ---- spaces ----------------------------------------------------------------

/// From the current entity's space
fn normalToWorld(local: Vec3) Vec3 {
    const axis = &tr.@"or".axis;
    var world: Vec3 = undefined;
    for (&world, 0..) |*to, k| to.* = local[0] * axis[0][k] + local[1] * axis[1][k] + local[2] * axis[2][k];
    return world;
}

fn pointToWorld(local: Vec3) Vec3 {
    return add(normalToWorld(local), tr.@"or".origin);
}

pub export fn R_LocalNormalToWorld(local: *const Vec3, world: *Vec3) void {
    world.* = normalToWorld(local.*);
}

pub export fn R_LocalPointToWorld(local: *const Vec3, world: *Vec3) void {
    world.* = pointToWorld(local.*);
}

pub export fn R_TransformModelToClip(src: *const Vec3, model: *const Matrix, projection: *const Matrix, eye: *[4]f32, dst: *[4]f32) void {
    for (eye, 0..) |*to, i| to.* = src[0] * model[i] + src[1] * model[i + 4] + src[2] * model[i + 8] + model[i + 12];
    for (dst, 0..) |*to, i| to.* = eye[0] * projection[i] + eye[1] * projection[i + 4] + eye[2] * projection[i + 8] + eye[3] * projection[i + 12];
}

pub export fn R_TransformClipToWindow(clip: *const [4]f32, view: *const ViewParms, normalized: *[4]f32, window: *[4]f32) void {
    normalized[0] = clip[0] / clip[3];
    normalized[1] = clip[1] / clip[3];
    normalized[2] = (clip[2] + clip[3]) / (2 * clip[3]);

    // whole pixels
    const x = 0.5 * (1 + normalized[0]) * float(view.viewportWidth);
    const y = 0.5 * (1 + normalized[1]) * float(view.viewportHeight);
    window[0] = float(toInt(@as(f64, x) + 0.5));
    window[1] = float(toInt(@as(f64, y) + 0.5));
    window[2] = normalized[2];
}

pub export fn myGlMultMatrix(a: *const Matrix, b: *const Matrix, out: *Matrix) void {
    const Row = @Vector(4, f32);
    const rows = [4]Row{ b[0..4].*, b[4..8].*, b[8..12].*, b[12..16].* };
    var to: [4][4]f32 = undefined;
    for (&to, 0..) |*row, i| {
        const from = a[i * 4 ..][0..4];
        row.* = @as(Row, @splat(from[0])) * rows[0] + @as(Row, @splat(from[1])) * rows[1] +
            @as(Row, @splat(from[2])) * rows[2] + @as(Row, @splat(from[3])) * rows[3];
    }
    out.* = @bitCast(to);
}

/// The space of an entity, for the front end and the back end
pub export fn R_RotateForEntity(ent: *const Entity, view: *const ViewParms, to: *c.orientationr_t) void {
    const e = &ent.e;
    if (e.reType != c.RT_MODEL) {
        to.* = view.world;
        return;
    }
    const o = e.origin;
    const axis = e.axis;
    to.origin = o;
    to.axis = axis;
    const matrix: Matrix = .{
        axis[0][0], axis[0][1], axis[0][2], 0,
        axis[1][0], axis[1][1], axis[1][2], 0,
        axis[2][0], axis[2][1], axis[2][2], 0,
        o[0],       o[1],       o[2],       1,
    };
    myGlMultMatrix(&matrix, &view.world.modelMatrix, &to.modelMatrix);

    // the viewer in the model's space, for fog, specular and environment
    // mapping; axes that aren't of length 1 are made up for
    const delta = sub(view.@"or".origin, o);
    var scale: f32 = 1;
    if (e.nonNormalizedAxes != 0) {
        const length = @sqrt(dot(axis[0], axis[0]));
        scale = if (length == 0) 0 else 1 / length;
    }
    for (&to.viewOrigin, axis) |*x, a| x.* = dot(delta, a) * scale;
}

/// The world's space in the current view: its modelview matrix
pub fn rotateForViewer() void {
    const view = &tr.viewParms.@"or";
    const o = view.origin;
    var matrix: Matrix = undefined;
    for (view.axis, 0..) |a, i| {
        matrix[i] = a[0];
        matrix[i + 4] = a[1];
        matrix[i + 8] = a[2];
        matrix[i + 12] = -o[0] * a[0] + -o[1] * a[1] + -o[2] * a[2];
    }
    matrix[3] = 0;
    matrix[7] = 0;
    matrix[11] = 0;
    matrix[15] = 1;

    const world = &tr.@"or";
    world.* = std.mem.zeroes(c.orientationr_t);
    world.axis = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    world.viewOrigin = o;
    // from looking down X to looking down -Z
    const flip: Matrix = .{
        0,  0, -1, 0,
        -1, 0, 0,  0,
        0,  1, 0,  0,
        0,  0, 0,  1,
    };
    myGlMultMatrix(&matrix, &flip, &world.modelMatrix);
    tr.viewParms.world = world.*;
}

// ---- the projection and the frustum ----------------------------------------

/// To the furthest corner of what is visible of the world
fn farClip() f32 {
    // icons, menus
    if (tr.refdef.rdflags & c.RDF_NOWORLDMODEL != 0) return 2048;
    const bounds = &tr.viewParms.visBounds;
    var furthest: f32 = 0;
    for (0..8) |i| {
        const corner: Vec3 = .{ bounds[(i & 1) ^ 1][0], bounds[(i >> 1 & 1) ^ 1][1], bounds[(i >> 2 & 1) ^ 1][2] };
        const to = sub(corner, tr.viewParms.@"or".origin);
        const distance = dot(to, to);
        if (furthest < distance) furthest = distance;
    }
    return @sqrt(furthest);
}

pub fn setupProjection() void {
    tr.viewParms.zFar = farClip();
    const near = c.r_znear.*.value;
    const far = tr.viewParms.zFar;

    const ymax: f32 = cast(f32, near * tan(@as(f64, tr.refdef.fov_y) * std.math.pi / 360));
    const ymin = -ymax;
    const xmax: f32 = cast(f32, near * tan(@as(f64, tr.refdef.fov_x) * std.math.pi / 360));
    const xmin = -xmax;
    const width = xmax - xmin;
    const height = ymax - ymin;
    const depth = far - near;

    tr.viewParms.projectionMatrix = .{
        2 * near / width,      0,                      0,                       0,
        0,                     2 * near / height,      0,                       0,
        (xmax + xmin) / width, (ymax + ymin) / height, -(far + near) / depth,   -1,
        0,                     0,                      -2 * far * near / depth, 0,
    };
}

/// The four planes around the view, facing in
pub fn setupFrustum() void {
    const view = &tr.viewParms;
    const o = &view.@"or";
    for ([2]f32{ view.fovX, view.fovY }, 0..) |fov, i| {
        const angle: f32 = cast(f32, @as(f64, fov / 180) * std.math.pi * 0.5);
        const s: f32 = cast(f32, sin(angle));
        const co: f32 = cast(f32, cos(angle));
        const ahead = scaled(o.axis[0], s);
        view.frustum[i * 2].normal = along(ahead, co, o.axis[i + 1]);
        view.frustum[i * 2 + 1].normal = along(ahead, -co, o.axis[i + 1]);
    }
    for (&view.frustum) |*plane| {
        plane.type = c.PLANE_NON_AXIAL;
        plane.dist = dot(o.origin, plane.normal);
        c.SetPlaneSignbits(plane);
    }
}

// ---- mirrors and portals ---------------------------------------------------

/// A direction in front of the surface as the camera sees it
pub fn mirrorVector(in: Vec3, surface: *const c.orientation_t, camera: *const c.orientation_t) Vec3 {
    var out: Vec3 = @splat(0);
    for (surface.axis, camera.axis) |from, to| out = along(out, dot(in, from), to);
    return out;
}

pub fn mirrorPoint(in: Vec3, surface: *const c.orientation_t, camera: *const c.orientation_t) Vec3 {
    return add(mirrorVector(sub(in, surface.origin), surface, camera), camera.origin);
}

const Plane = struct { normal: Vec3, dist: f32 };

pub fn planeForSurface(surface: ?*const c.surfaceType_t) Plane {
    const none: Plane = .{ .normal = .{ 1, 0, 0 }, .dist = 0 };
    const s = surface orelse return none;
    const corners: [3]*const Vec3 = switch (s.*) {
        c.SF_FACE => {
            const plane = &@as(*const c.srfSurfaceFace_t, @ptrCast(@alignCast(s))).plane;
            return .{ .normal = plane.normal, .dist = plane.dist };
        },
        c.SF_TRIANGLES => corners: {
            const tri: *const c.srfTriangles_t = @ptrCast(@alignCast(s));
            const i = tri.indexes;
            const verts: [*]const c.drawVert_t = tri.verts;
            break :corners .{ &verts[at(i[0])].xyz, &verts[at(i[1])].xyz, &verts[at(i[2])].xyz };
        },
        c.SF_POLY => corners: {
            const poly: *const c.srfPoly_t = @ptrCast(@alignCast(s));
            const verts: [*]const c.polyVert_t = poly.verts;
            break :corners .{ &verts[0].xyz, &verts[1].xyz, &verts[2].xyz };
        },
        else => return none,
    };
    // without an area it sets no distance
    var plane: [4]f32 = @splat(0);
    _ = c.PlaneFromPoints(&plane, corners[0], corners[1], corners[2]);
    return .{ .normal = plane[0..3].*, .dist = plane[3] };
}

const Portal = struct {
    plane: Plane,
    /// The game's entity closest to it, which says where the camera is
    entity: ?*const c.refEntity_t,

    fn of(surf: *const DrawSurf, entity_num: c_int) Portal {
        var original = planeForSurface(surf.surface);
        var plane = original;
        // of an entity that may have moved and turned; only moved, it is
        // what the portal entities are matched with
        if (entity_num != c.ENTITYNUM_WORLD) {
            tr.currentEntityNum = entity_num;
            tr.currentEntity = &tr.refdef.entities[at(entity_num)];
            R_RotateForEntity(tr.currentEntity, &tr.viewParms, &tr.@"or");
            const o = tr.@"or".origin;
            plane.normal = normalToWorld(original.normal);
            plane.dist = original.dist + dot(plane.normal, o);
            original.dist = original.dist + dot(original.normal, o);
        }
        return .{ .plane = plane, .entity = for (0..at(@max(tr.refdef.num_entities, 0))) |i| {
            const e = &tr.refdef.entities[i].e;
            if (e.reType != c.RT_PORTALSURFACE) continue;
            const d = dot(e.origin, original.normal) - original.dist;
            if (64 < d or d < -64) continue;
            break e;
        } else null };
    }

    fn isMirror(portal: Portal) bool {
        const e = portal.entity orelse return false;
        return e.oldorigin[0] == e.origin[0] and e.oldorigin[1] == e.origin[1] and e.oldorigin[2] == e.origin[2];
    }
};

/// Turns the camera around the way it looks
fn turn(camera: *c.orientation_t, degrees: f32) void {
    const from = camera.axis[1];
    c.RotatePointAroundVector(&camera.axis[1], &camera.axis[0], &from, degrees);
    camera.axis[2] = cross(camera.axis[0], camera.axis[1]);
}

/// The surface and the camera of a portal, as two spaces; false without an
/// entity for it: the server may not have sent it yet
pub fn portalOrientations(surf: *const DrawSurf, entity_num: c_int, surface: *c.orientation_t, camera: *c.orientation_t, view: *ViewParms) bool {
    const portal = Portal.of(surf, entity_num);
    const plane = portal.plane;
    surface.axis[0] = plane.normal;
    c.PerpendicularVector(&surface.axis[1], &surface.axis[0]);
    surface.axis[2] = cross(surface.axis[0], surface.axis[1]);

    const e = portal.entity orelse return false;
    view.pvsOrigin = e.oldorigin;
    view.isMirror = @intFromBool(portal.isMirror());
    if (portal.isMirror()) {
        surface.origin = scaled(plane.normal, plane.dist);
        camera.origin = surface.origin;
        camera.axis = .{ negated(surface.axis[0]), surface.axis[1], surface.axis[2] };
        return true;
    }

    // onto the surface, a point to turn around
    surface.origin = along(e.origin, -(dot(e.origin, plane.normal) - plane.dist), surface.axis[0]);
    camera.origin = e.oldorigin;
    camera.axis = .{ negated(e.axis[0]), negated(e.axis[1]), e.axis[2] };
    if (e.oldframe != 0) {
        if (e.frame != 0) {
            // round and round, at this speed
            turn(camera, float(tr.refdef.time) / 1000 * float(e.frame));
        } else {
            // to and fro, around skinNum
            const swing: f32 = cast(f32, sin(float(tr.refdef.time) * 0.003));
            turn(camera, float(e.skinNum) + swing * 4);
        }
    } else if (e.skinNum != 0) {
        turn(camera, float(e.skinNum));
    }
    return true;
}

/// Is a mirror or portal not to be seen?
fn isOffscreen(surf: *const DrawSurf) bool {
    // the batch is the back end's
    if (c.glConfig.smpActive != 0) return false;

    rotateForViewer();
    var shader: [*c]c.shader_t = undefined;
    var entity_num: c_int = undefined;
    var fog_num: c_int = undefined;
    var dlighted: c_int = undefined;
    R_DecomposeSort(surf.sort, &entity_num, &shader, &fog_num, &dlighted);
    c.RB_BeginSurface(shader, fog_num);
    still.never(); // its vertexes are looked at here
    c.rb_surfaceTable[at(surf.surface.*)].?(surf.surface);
    const tess = &c.tess;

    // all of it past one side of the view
    var past_all: u32 = ~@as(u32, 0);
    for (tess.xyz[0..at(@max(tess.numVertexes, 0))]) |*v| {
        var eye: [4]f32 = undefined;
        var clip: [4]f32 = undefined;
        R_TransformModelToClip(v[0..3], &tr.@"or".modelMatrix, &tr.viewParms.projectionMatrix, &eye, &clip);
        var past: u32 = 0;
        for (clip[0..3], 0..) |x, j| {
            if (clip[3] <= x) {
                past |= @as(u32, 1) << @intCast(j * 2);
            } else if (x <= -clip[3]) {
                past |= @as(u32, 2) << @intCast(j * 2);
            }
        }
        past_all &= past;
    }
    if (past_all != 0) return true;

    // facing away, and how far the closest vertex is: not quite the distance
    // of the surface, but good enough for a portal's range
    var shortest: f32 = 100000000;
    var num_triangles = @divTrunc(tess.numIndexes, 3);
    var i: usize = 0;
    while (i < at(@max(tess.numIndexes, 0))) : (i += 3) {
        const index = tess.indexes[i];
        const from = sub(tess.xyz[index][0..3].*, tr.viewParms.@"or".origin);
        const length = dot(from, from);
        if (length < shortest) shortest = length;
        if (0 <= dot(from, tess.normal[index][0..3].*)) num_triangles -= 1;
    }
    if (num_triangles == 0) return true;

    // mirrors don't fade over a distance
    if (Portal.of(surf, entity_num).isMirror()) return false;
    const range = tess.shader.*.portalRange;
    return range * range < shortest;
}

/// Draws what is seen in a mirror or through a portal, if it is to be seen
pub fn mirrorViewBySurface(surf: *const DrawSurf, entity_num: c_int) bool {
    if (tr.viewParms.isPortal != 0) {
        ri.Printf.?(c.PRINT_DEVELOPER, "WARNING: recursive mirror/portal found\n");
        return false;
    }
    if (c.r_noportals.*.integer != 0 or c.r_fastsky.*.integer == 1) return false;
    if (isOffscreen(surf)) return false;

    const old = tr.viewParms;
    var new = old;
    new.isPortal = c.qtrue;
    var surface: c.orientation_t = undefined;
    var camera: c.orientation_t = undefined;
    if (!portalOrientations(surf, entity_num, &surface, &camera, &new)) return false;

    new.@"or".origin = mirrorPoint(old.@"or".origin, &surface, &camera);
    for (&new.@"or".axis, old.@"or".axis) |*to, from| to.* = mirrorVector(from, &surface, &camera);
    new.portalPlane.normal = negated(camera.axis[0]);
    new.portalPlane.dist = dot(camera.origin, new.portalPlane.normal);

    R_RenderView(&new);
    tr.viewParms = old;
    return true;
}

// ---- the list of surfaces --------------------------------------------------

pub export fn R_AddDrawSurf(surface: *c.surfaceType_t, shader: *const c.shader_t, fog_index: c_int, dlight_map: c_int) void {
    // what doesn't fit isn't drawn; the list is of all views of the frame
    if (c.MAX_DRAWSURFS <= tr.refdef.numDrawSurfs) return;
    const bits = std.math.shl(c_int, shader.sortedIndex, c.QSORT_SHADERNUM_SHIFT) | tr.shiftedEntityNum |
        std.math.shl(c_int, fog_index, c.QSORT_FOGNUM_SHIFT) | dlight_map;
    tr.refdef.drawSurfs[at(tr.refdef.numDrawSurfs)] = .{ .sort = @bitCast(bits), .surface = surface };
    tr.refdef.numDrawSurfs += 1;
}

pub export fn R_DecomposeSort(sort: c_uint, entity_num: *c_int, shader: *[*c]c.shader_t, fog_num: *c_int, dlight_map: *c_int) void {
    fog_num.* = cast(c_int, sort >> c.QSORT_FOGNUM_SHIFT & 31);
    shader.* = tr.sortedShaders[sort >> c.QSORT_SHADERNUM_SHIFT & (c.MAX_SHADERS - 1)];
    entity_num.* = cast(c_int, sort >> c.QSORT_ENTITYNUM_SHIFT & 1023);
    dlight_map.* = cast(c_int, sort & 3);
}

var sort_scratch: [c.MAX_DRAWSURFS]DrawSurf = undefined;

/// By the sort value, a byte at a time from the lowest; what is equal stays
/// in its order
pub fn radixSort(surfs: []DrawSurf) void {
    if (surfs.len < 2) return;
    var counts: [4][256]u32 = @splat(@splat(0));
    for (surfs) |*s| {
        const bytes: [4]u8 = .{ @truncate(s.sort), @truncate(s.sort >> 8), @truncate(s.sort >> 16), @truncate(s.sort >> 24) };
        inline for (0..4) |i| counts[i][bytes[i]] += 1;
    }
    var from = surfs;
    var to: []DrawSurf = sort_scratch[0..surfs.len];
    for (&counts, 0..) |*count, i| {
        const shift: u5 = @intCast(i * 8);
        // the same in all of them
        if (count[from[0].sort >> shift & 255] == surfs.len) continue;
        var next: u32 = 0;
        for (count) |*n| {
            const first = next;
            next += n.*;
            n.* = first;
        }
        for (from) |s| {
            const place = &count[s.sort >> shift & 255];
            to[place.*] = s;
            place.* += 1;
        }
        std.mem.swap([]DrawSurf, &from, &to);
    }
    if (from.ptr != surfs.ptr) @memcpy(surfs, from);
}

/// Sorts a view's surfaces and has them drawn, after the view in the first
/// mirror or portal among them
pub fn sortDrawSurfs(surfs: [*]DrawSurf, num: c_int) void {
    radixSort(surfs[0..at(@max(num, 0))]);
    for (surfs[0..at(@max(num, 0))]) |*surf| {
        var shader: [*c]c.shader_t = undefined;
        var entity_num: c_int = undefined;
        var fog_num: c_int = undefined;
        var dlighted: c_int = undefined;
        R_DecomposeSort(surf.sort, &entity_num, &shader, &fog_num, &dlighted);
        if (c.SS_PORTAL < shader.*.sort) break;
        if (shader.*.sort == c.SS_BAD) ri.Error.?(c.ERR_DROP, "Shader '%s'with sort == SS_BAD", &shader.*.name);
        // one that can't be seen: there may be another
        if (mirrorViewBySurface(surf, entity_num)) {
            // to see just what is in the mirror
            if (c.r_portalOnly.*.integer != 0) return;
            break; // only one at a time
        }
    }
    // also without surfaces, for hyperspace
    c.R_AddDrawSurfCmd(surfs, num);
}

// ---- entities --------------------------------------------------------------

/// The fog a sprite is in
pub fn spriteFogNum(e: *const c.refEntity_t) c_int {
    if (tr.refdef.rdflags & c.RDF_NOWORLDMODEL != 0) return 0;
    const world = tr.world;
    var i: c_int = 1;
    while (i < world.*.numfogs) : (i += 1) {
        const bounds = &world.*.fogs[at(i)].bounds;
        for (e.origin, bounds[0], bounds[1]) |x, lo, hi| {
            if (hi <= x - e.radius or x + e.radius <= lo) break;
        } else return i;
    }
    return 0;
}

fn addEntity(ent: *Entity) void {
    const e = &ent.e;
    const in_portal = tr.viewParms.isPortal != 0;
    // the player's weapon is moved about for their own eyes: a mirror shows
    // the one their body holds
    if (e.renderfx & c.RF_FIRST_PERSON != 0 and in_portal) return;
    // and what is for others' eyes; not models, which may cast a shadow
    const hidden = e.renderfx & c.RF_THIRD_PERSON != 0 and !in_portal;

    switch (e.reType) {
        c.RT_PORTALSURFACE => {},
        // not culled
        c.RT_SPRITE, c.RT_BEAM, c.RT_LIGHTNING, c.RT_RAIL_CORE, c.RT_RAIL_RINGS => if (!hidden) {
            const shader = c.R_GetShaderByHandle(e.customShader);
            R_AddDrawSurf(&entity_surface, shader, spriteFogNum(e), 0);
        },
        c.RT_MODEL => {
            // for culling
            R_RotateForEntity(ent, &tr.viewParms, &tr.@"or");
            tr.currentModel = c.R_GetModelByHandle(e.hModel);
            if (tr.currentModel == null) return R_AddDrawSurf(&entity_surface, tr.defaultShader, 0, 0);
            switch (tr.currentModel.*.type) {
                c.MOD_MESH => c.R_AddMD3Surfaces(ent),
                c.MOD_BRUSH => c.R_AddBrushModelSurfaces(ent),
                c.MOD_BAD => if (!hidden) { // the axes
                    _ = c.R_GetShaderByHandle(e.customShader); // warns of a bad one
                    R_AddDrawSurf(&entity_surface, tr.defaultShader, 0, 0);
                },
                else => ri.Error.?(c.ERR_DROP, "R_AddEntitySurfaces: Bad modeltype"),
            }
        },
        else => ri.Error.?(c.ERR_DROP, "R_AddEntitySurfaces: Bad reType"),
    }
}

pub fn addEntitySurfaces() void {
    if (c.r_drawentities.*.integer == 0) return;
    const entities: [*]Entity = tr.refdef.entities;
    tr.currentEntityNum = 0;
    while (tr.currentEntityNum < tr.refdef.num_entities) : (tr.currentEntityNum += 1) {
        const ent = &entities[at(tr.currentEntityNum)];
        tr.currentEntity = ent;
        ent.needDlights = c.qfalse;
        // where the sort value has it
        tr.shiftedEntityNum = tr.currentEntityNum << c.QSORT_ENTITYNUM_SHIFT;
        addEntity(ent);
    }
}

// ---- r_debugSurface --------------------------------------------------------

const max_debug_points = 256;

/// A polygon, and the outline of the side that isn't culled
pub fn debugPolygon(color: c_int, num_points: c_int, points: [*c]f32) callconv(.c) void {
    if (num_points < 3) return;
    const n: usize = @min(at(num_points), max_debug_points);
    const p: [*]const Vec3 = @ptrCast(points);

    var indexes: [max_debug_points - 2][3]c.glIndex_t = undefined;
    for (indexes[0 .. n - 2], 0..) |*tri, i| tri.* = .{ 0, cast(c_uint, i + 1), cast(c_uint, i + 2) };
    const state = c.GLS_DEPTHMASK_TRUE | c.GLS_SRCBLEND_ONE | c.GLS_DSTBLEND_ONE;
    var d = std.mem.zeroes(c.rhiDraw_t);
    d.source = c.RHI_SRC_DEBUG;
    d.stateBits = state;
    d.cullType = c.CT_FRONT_SIDED;
    d.numVertexes = cast(c_int, n);
    d.numIndexes = cast(c_int, (n - 2) * 3);
    d.indexes = &indexes[0];
    d.xyz = points;
    d.xyzStride = @sizeOf(Vec3);
    d.color = .{ float(color & 1), float(color >> 1 & 1), float(color >> 2 & 1), 1 };
    d.image[0] = tr.whiteImage;
    c.rhi.Draw.?(&d);

    const normal = cross(sub(p[1], p[0]), sub(p[2], p[0]));
    if (0 <= dot(normal, sub(c.backEnd.viewParms.@"or".origin, p[0]))) return;
    var lines: [max_debug_points][2][4]f32 = undefined;
    for (lines[0..n], 0..) |*line, i| line.* = .{ p[i] ++ [1]f32{0}, p[(i + 1) % n] ++ [1]f32{0} };
    const white = [4]f32{ 1, 1, 1, 1 };
    c.rhi.SetDepthRange.?(0, 0);
    c.RB_DrawDebugLines(cast(c_int, n), &lines[0][0], &white, state);
    c.rhi.SetDepthRange.?(0, 1);
}

fn debugGraphics() void {
    if (c.r_debugSurface.*.integer == 0) return;
    // the render thread can't call back
    c.R_SyncRenderThread();
    ri.CM_DrawDebugSurface.?(&debugPolygon);
}

// ---- a view ----------------------------------------------------------------

/// What the camera sees, or a mirror or a portal's camera
pub export fn R_RenderView(parms: *const ViewParms) void {
    if (parms.viewportWidth <= 0 or parms.viewportHeight <= 0) return;
    tr.viewCount += 2; // as it always was
    tr.viewParms = parms.*;
    tr.viewParms.frameSceneNum = tr.frameSceneNum;
    tr.viewParms.frameCount = tr.frameCount;
    const first = tr.refdef.numDrawSurfs;

    rotateForViewer();
    setupFrustum();
    c.R_AddWorldSurfaces();
    c.R_AddPolygonSurfaces();
    // the far plane is where the world ends; before the entities, whose
    // level of detail goes by the projection
    setupProjection();
    addEntitySurfaces();

    sortDrawSurfs(tr.refdef.drawSurfs + at(first), tr.refdef.numDrawSurfs - first);
    debugGraphics();
}
