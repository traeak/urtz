//! What the game wants in a picture: entities, lights and polygons, gathered
//! up to the view that shows them.  A frame may have several (the map, models
//! in menus and in the HUD); each has what was added since the one before.
//! Replaces code/renderer/tr_scene.c, which stays in the tree as the
//! reference of scene_test.zig (test/r_scene_ref.c).  Without what that does
//! for three graphics chips of the nineties: nothing reports them any more.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const commands = @import("commands.zig");

/// How much of the frame's arrays is used
const Used = struct {
    draw_surfs: c_int = 0,
    dlights: c_int = 0,
    entities: c_int = 0,
    polys: c_int = 0,
};
var used: Used = .{};
var used_verts: c_int = 0;
/// Where the next view's begin
var first: Used = .{};

inline fn at(n: c_int) usize {
    return cast(usize, n);
}

fn data() *c.backEndData_t {
    return c.backEndData[at(c.tr.smpFrame)];
}

/// The next frame: with r_smp in the other buffers
pub export fn R_ToggleSmpFrame() void {
    c.tr.smpFrame = if (c.r_smp.*.integer != 0) c.tr.smpFrame ^ 1 else 0;
    const list = &data().commands;
    list.used = 0;
    commands.endList(list);
    used = .{};
    used_verts = 0;
    first = .{};
}

/// Leaves out what was added since the last view
pub export fn RE_ClearScene() void {
    first.dlights = used.dlights;
    first.entities = used.entities;
    first.polys = used.polys;
}

// ---- polygons --------------------------------------------------------------

/// The scene's polygons, into the list of a view
pub export fn R_AddPolygonSurfaces() void {
    const tr = &c.tr;
    tr.currentEntityNum = c.ENTITYNUM_WORLD;
    tr.shiftedEntityNum = tr.currentEntityNum << c.QSORT_ENTITYNUM_SHIFT;
    if (tr.refdef.numPolys <= 0) return;
    for (tr.refdef.polys[0..at(tr.refdef.numPolys)]) |*poly| {
        c.R_AddDrawSurf(@ptrCast(poly), c.R_GetShaderByHandle(poly.hShader), poly.fogIndex, c.qfalse);
    }
}

/// The first fog that a polygon touches; 0 if none
fn fogOf(verts: []const c.polyVert_t) c_int {
    const world = c.tr.world;
    if (world == null or world.*.numfogs <= 1) return 0;
    var mins = verts[0].xyz;
    var maxs = verts[0].xyz;
    for (verts[1..]) |*v| c.AddPointToBounds(&v.xyz, &mins, &maxs);
    for (world.*.fogs[1..at(world.*.numfogs)], 1..) |*fog, i| {
        for (mins, maxs, fog.bounds[0], fog.bounds[1]) |lo, hi, fog_lo, fog_hi| {
            if (!(fog_lo <= hi and lo <= fog_hi)) break;
        } else return cast(c_int, i);
    }
    return 0;
}

/// `num_polys` polygons of `num_verts` corners each
pub export fn RE_AddPolyToScene(shader: c.qhandle_t, num_verts: c_int, verts: [*c]const c.polyVert_t, num_polys: c_int) void {
    if (c.tr.registered == 0) return;
    if (shader == 0) {
        c.ri.Printf.?(c.PRINT_WARNING, "WARNING: RE_AddPolyToScene: NULL poly shader\n");
        return;
    }
    if (num_verts < 1 or num_polys < 1 or verts == null) return;
    const n = at(num_verts);
    for (0..at(num_polys)) |j| {
        if (c.max_polyverts - used_verts < num_verts or c.max_polys <= used.polys) {
            c.ri.Printf.?(c.PRINT_DEVELOPER, "WARNING: RE_AddPolyToScene: r_max_polys or r_max_polyverts reached\n");
            return;
        }
        const to = data().polyVerts[at(used_verts)..][0..n];
        @memcpy(to, verts[n * j ..][0..n]);
        const poly = &data().polys[at(used.polys)];
        poly.surfaceType = c.SF_POLY;
        poly.hShader = shader;
        poly.fogIndex = fogOf(to);
        poly.numVerts = num_verts;
        poly.verts = to.ptr;
        used.polys += 1;
        used_verts += num_verts;
    }
}

// ---- entities and lights ---------------------------------------------------

pub export fn RE_AddRefEntityToScene(ent: *const c.refEntity_t) void {
    if (c.tr.registered == 0 or c.ENTITYNUM_WORLD <= used.entities) return;
    if (c.RT_MAX_REF_ENTITY_TYPE <= ent.reType) {
        c.ri.Error.?(c.ERR_DROP, "RE_AddRefEntityToScene: bad reType %i", ent.reType);
        unreachable; // Error doesn't return
    }
    const to = &data().entities[at(used.entities)];
    to.e = ent.*;
    to.lightingCalculated = c.qfalse;
    used.entities += 1;
}

fn addLight(origin: *const [3]f32, radius: f32, color: [3]f32, additive: c_int) void {
    if (c.tr.registered == 0 or c.MAX_DLIGHTS <= used.dlights or radius <= 0) return;
    const to = &data().dlights[at(used.dlights)];
    to.origin = origin.*;
    to.radius = radius;
    to.color = color;
    to.additive = additive;
    used.dlights += 1;
}

pub export fn RE_AddLightToScene(origin: *const [3]f32, radius: f32, r: f32, g: f32, b: f32) void {
    addLight(origin, radius, .{ r, g, b }, c.qfalse);
}

pub export fn RE_AddAdditiveLightToScene(origin: *const [3]f32, radius: f32, r: f32, g: f32, b: f32) void {
    addLight(origin, radius, .{ r, g, b }, c.qtrue);
}

// ---- the picture -----------------------------------------------------------

/// What was added since the last one, as the camera sees it, in its part of
/// the window; with the views in mirrors and portals
pub export fn RE_RenderScene(fd: *const c.refdef_t) void {
    const tr = &c.tr;
    if (tr.registered == 0 or c.r_norefresh.*.integer != 0) return;
    const start = c.ri.Milliseconds.?();
    const no_world = fd.rdflags & c.RDF_NOWORLDMODEL != 0;
    if (tr.world == null and !no_world) {
        c.ri.Error.?(c.ERR_DROP, "R_RenderScene: NULL worldmodel");
        unreachable; // Error doesn't return
    }

    const to = &tr.refdef;
    to.text = fd.text;
    to.x = fd.x;
    to.y = fd.y;
    to.width = fd.width;
    to.height = fd.height;
    to.fov_x = fd.fov_x;
    to.fov_y = fd.fov_y;
    to.vieworg = fd.vieworg;
    to.viewaxis = fd.viewaxis;
    to.time = fd.time;
    to.floatTime = cast(f32, fd.time) * 0.001;
    to.rdflags = fd.rdflags;

    // a door opened or closed: other leaves are visible, also from here
    to.areamaskModified = c.qfalse;
    if (!no_world) {
        to.areamaskModified = @intFromBool(!std.mem.eql(u8, &to.areamask, &fd.areamask));
        to.areamask = fd.areamask;
    }

    const d = data();
    to.numDrawSurfs = first.draw_surfs;
    to.drawSurfs = &d.drawSurfs;
    to.num_entities = used.entities - first.entities;
    to.entities = @as([*]c.trRefEntity_t, &d.entities) + at(first.entities);
    to.num_dlights = used.dlights - first.dlights;
    to.dlights = @as([*]c.dlight_t, &d.dlights) + at(first.dlights);
    to.numPolys = used.polys - first.polys;
    to.polys = d.polys + at(first.polys);
    if (c.r_dynamiclight.*.integer == 0 or c.r_vertexLight.*.integer == 1) to.num_dlights = 0;

    // flares are seen or not in each of a frame's views
    tr.frameSceneNum +%= 1;
    tr.sceneCount +%= 1;

    var view = std.mem.zeroes(c.viewParms_t);
    view.viewportX = to.x;
    view.viewportY = c.glConfig.vidHeight -% (to.y +% to.height); // from the bottom
    view.viewportWidth = to.width;
    view.viewportHeight = to.height;
    view.fovX = to.fov_x;
    view.fovY = to.fov_y;
    view.@"or".origin = fd.vieworg;
    view.@"or".axis = fd.viewaxis;
    view.pvsOrigin = fd.vieworg;
    c.R_RenderView(&view);

    first = used;
    first.draw_surfs = to.numDrawSurfs;
    tr.frontEndMsec +%= c.ri.Milliseconds.?() -% start;
}
