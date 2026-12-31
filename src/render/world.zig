//! The surfaces of the map that a view sees, and of its moving parts: the
//! leaves visible from where the camera is, the BSP tree, culling, and which
//! dynamic lights reach what.  Replaces code/renderer/tr_world.c, which stays
//! in the tree as the reference of world_test.zig (test/r_world_ref.c).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const light = @import("light.zig");

const Vec3 = [3]f32;
const Node = c.mnode_t;

fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

// ---- culling a surface -----------------------------------------------------

fn gridIsCulled(grid: *c.srfGridMesh_t) bool {
    if (c.r_nocurves.*.integer != 0) return true;
    const pc = &c.tr.pc;
    const sphere = if (c.tr.currentEntityNum != c.ENTITYNUM_WORLD)
        c.R_CullLocalPointAndRadius(&grid.localOrigin, grid.meshRadius)
    else
        c.R_CullPointAndRadius(&grid.localOrigin, grid.meshRadius);
    switch (sphere) {
        c.CULL_OUT => {
            pc.c_sphere_cull_patch_out += 1;
            return true;
        },
        c.CULL_CLIP => pc.c_sphere_cull_patch_clip += 1,
        else => {
            pc.c_sphere_cull_patch_in += 1;
            return false;
        },
    }
    switch (c.R_CullLocalBox(&grid.meshBounds[0])) {
        c.CULL_OUT => {
            pc.c_box_cull_patch_out += 1;
            return true;
        },
        c.CULL_IN => pc.c_box_cull_patch_in += 1,
        else => pc.c_box_cull_patch_clip += 1,
    }
    return false;
}

/// Faces that face away, and what is out of view
fn isCulled(surf: *const c.msurface_t) bool {
    if (c.r_nocull.*.integer != 0) return false;
    if (surf.face != 0) return facesAway(surf.shader, surf.normal, surf.dist);
    const surface = surf.data;
    switch (surface.*) {
        c.SF_GRID => return gridIsCulled(@ptrCast(@alignCast(surface))),
        c.SF_TRIANGLES => {
            const tris: *c.srfTriangles_t = @ptrCast(@alignCast(surface));
            return c.R_CullLocalBox(&tris.bounds[0]) == c.CULL_OUT;
        },
        c.SF_FACE => {},
        else => return false,
    }
    const plane = &@as(*const c.srfSurfaceFace_t, @ptrCast(@alignCast(surface))).plane;
    return facesAway(surf.shader, plane.normal, plane.dist);
}

fn facesAway(shader: *const c.shader_t, normal: Vec3, dist: f32) bool {
    if (shader.cullType == c.CT_TWO_SIDED or c.r_facePlaneCull.*.integer == 0) return false;
    const d = dot(c.tr.@"or".viewOrigin, normal);
    // not right at the plane: rounding on the way would leave gaps
    return if (shader.cullType == c.CT_FRONT_SIDED) d < dist - 8 else dist + 8 < d;
}

// ---- lights ----------------------------------------------------------------

/// The lights of `bits` that reach the surface
fn surfaceDlights(surf: *c.msurface_t, bits: c_int) c_int {
    const to = light.surfaceLights(surf.data) orelse return 0;
    var left: u32 = @bitCast(bits);
    // the parts of the map that move have them in their own space
    const local = c.tr.currentEntityNum != c.ENTITYNUM_WORLD;
    for (light.dlights(), 0..) |*l, i| {
        const bit = @as(u32, 1) << @intCast(i);
        if (left & bit == 0) continue;
        const origin = if (local) l.transformed else l.origin;
        const reaches = switch (surf.data.*) {
            c.SF_FACE => reaches: {
                const plane = &@as(*const c.srfSurfaceFace_t, @ptrCast(@alignCast(surf.data))).plane;
                const d = dot(origin, plane.normal) - plane.dist;
                break :reaches !(d < -l.radius or l.radius < d);
            },
            c.SF_GRID => reaches: {
                const bounds = &@as(*const c.srfGridMesh_t, @ptrCast(@alignCast(surf.data))).meshBounds;
                break :reaches for (origin, bounds[0], bounds[1]) |x, lo, hi| {
                    if (hi < x - l.radius or x + l.radius < lo) break false;
                } else true;
            },
            else => true,
        };
        if (!reaches) left &= ~bit;
    }
    if (left == 0 and surf.data.* != c.SF_TRIANGLES) c.tr.pc.c_dlightSurfacesCulled += 1;
    if (left != 0) c.tr.pc.c_dlightSurfaces += 1;
    const reach: c_int = @bitCast(left);
    // (a surface of the world can be in several leaves, each with lights of
    // its own)
    light.setLights(surf, if (local) reach else to.* | reach);
    return reach;
}

/// The first view of this frame.  The lights of an earlier view of it stay,
/// as it is drawn later
var first_view: c_int = 0;
var frame: c_int = -1;

fn addSurface(surf: *c.msurface_t, dlight_bits: c_int) void {
    const of_world = c.tr.currentEntityNum == c.ENTITYNUM_WORLD;
    // once for each view: a surface can be in several leaves
    if (surf.viewCount == c.tr.viewCount) {
        // the lights of this one reach it too
        if (dlight_bits != 0 and of_world) _ = surfaceDlights(surf, dlight_bits);
        return;
    }
    // not the lights of the last frame
    if (of_world and surf.viewCount < first_view) light.setLights(surf, 0);
    surf.viewCount = c.tr.viewCount;
    if (isCulled(surf)) return;
    const lit = dlight_bits != 0 and surfaceDlights(surf, dlight_bits) != 0;
    c.R_AddDrawSurf(surf.data, surf.shader, surf.fogIndex, @intFromBool(lit));
}

/// A door, a lift: in the current entity's space
pub export fn R_AddBrushModelSurfaces(ent: *c.trRefEntity_t) void {
    const bmodel: *c.bmodel_t = c.R_GetModelByHandle(ent.e.hModel).*.bmodel;
    if (c.R_CullLocalBox(&bmodel.bounds[0]) == c.CULL_OUT) return;
    const bits = light.dlightBmodel(bmodel);
    if (0 < bmodel.numSurfaces) for (bmodel.firstSurface[0..cast(usize, bmodel.numSurfaces)]) |*surf| addSurface(surf, bits);
}

// ---- the tree --------------------------------------------------------------

/// The surfaces below a node.  `planes`: the sides of the view it isn't known
/// to be within; `dlight_bits`: the lights that reach it
fn addNode(start: *Node, start_planes: u4, start_bits: u32) void {
    const tr = &c.tr;
    var node = start;
    var planes = start_planes;
    var bits = start_bits;
    while (true) {
        if (node.visframe != tr.visCount) return;
        if (c.r_nocull.*.integer == 0) for (&tr.viewParms.frustum, 0..) |*plane, i| {
            const bit = @as(u4, 1) << @intCast(i);
            if (planes & bit == 0) continue;
            switch (c.BoxOnPlaneSide(&node.mins, &node.maxs, plane)) {
                2 => return,
                1 => planes &= ~bit, // and all below it
                else => {},
            }
        };
        if (node.contents != c.CONTENTS_NODE) break;

        var in_front: u32 = 0;
        var behind: u32 = 0;
        if (bits != 0) for (light.dlights(), 0..) |*l, i| {
            const bit = @as(u32, 1) << @intCast(i);
            if (bits & bit == 0) continue;
            const d = dot(l.origin, node.plane.*.normal) - node.plane.*.dist;
            if (-l.radius < d) in_front |= bit;
            if (d < l.radius) behind |= bit;
        };
        addNode(node.children[0], planes, in_front);
        node = node.children[1];
        bits = behind;
    }

    tr.pc.c_leafs += 1;
    const seen = &tr.viewParms.visBounds;
    for (&seen[0], &seen[1], node.mins, node.maxs) |*lo, *hi, mins, maxs| {
        if (mins < lo.*) lo.* = mins;
        if (hi.* < maxs) hi.* = maxs;
    }
    if (0 < node.nummarksurfaces) for (node.firstmarksurface[0..cast(usize, node.nummarksurfaces)]) |surf| addSurface(surf, @bitCast(bits));
}

fn leafAt(p: Vec3) *Node {
    if (c.tr.world == null) {
        c.ri.Error.?(c.ERR_DROP, "R_PointInLeaf: bad model");
        unreachable; // Error doesn't return
    }
    var node: *Node = c.tr.world.*.nodes;
    while (node.contents == c.CONTENTS_NODE) {
        const d = dot(p, node.plane.*.normal) - node.plane.*.dist;
        node = node.children[if (0 < d) 0 else 1];
    }
    return node;
}

fn hasCluster(vis: [*c]const u8, cluster: c_int) bool {
    return vis[cast(usize, cluster >> 3)] >> @intCast(cluster & 7) & 1 != 0;
}

/// Can one point see the other, doors aside?  For the game
pub export fn R_inPVS(p1: *const Vec3, p2: *const Vec3) c_int {
    const vis = c.CM_ClusterPVS(leafAt(p1.*).cluster);
    const cluster = leafAt(p2.*).cluster;
    // nothing sees into a wall
    if (cluster < 0 or c.tr.world.*.numClusters <= cluster) return c.qfalse;
    return @intFromBool(hasCluster(vis, cluster));
}

/// Marks the leaves that can be seen from the camera's, and the nodes above
/// them, unless they still are
fn markLeaves() void {
    const tr = &c.tr;
    if (c.r_lockpvs.*.integer != 0) return; // to walk around and look at it
    const leaf = leafAt(tr.viewParms.pvsOrigin);
    const show = c.r_showcluster;
    if (tr.viewCluster == leaf.cluster and tr.refdef.areamaskModified == 0 and show.*.modified == 0) return;
    show.*.modified = c.qfalse;
    if (show.*.integer != 0) c.ri.Printf.?(c.PRINT_ALL, "cluster:%i  area:%i\n", leaf.cluster, leaf.area);

    tr.visCount += 1;
    tr.viewCluster = leaf.cluster;
    const world = tr.world;
    const nodes = world.*.nodes[0..cast(usize, world.*.numnodes)];
    if (c.r_novis.*.integer != 0 or tr.viewCluster == -1) {
        for (nodes) |*n| if (n.contents != c.CONTENTS_SOLID) {
            n.visframe = tr.visCount;
        };
        return;
    }
    const vis: [*c]const u8 = if (world.*.vis == null or tr.viewCluster < 0 or world.*.numClusters <= tr.viewCluster)
        world.*.novis
    else
        world.*.vis + cast(usize, tr.viewCluster) * cast(usize, world.*.clusterBytes);

    for (nodes) |*n| {
        if (n.cluster < 0 or world.*.numClusters <= n.cluster or !hasCluster(vis, n.cluster)) continue;
        // behind a closed door
        if (0 <= n.area and tr.refdef.areamask[cast(usize, n.area >> 3)] >> @intCast(n.area & 7) & 1 != 0) continue;
        var up: [*c]Node = n;
        while (up != null and up.*.visframe != tr.visCount) : (up = up.*.parent) up.*.visframe = tr.visCount;
    }
}

pub export fn R_AddWorldSurfaces() void {
    const tr = &c.tr;
    if (c.r_drawworld.*.integer == 0 or tr.refdef.rdflags & c.RDF_NOWORLDMODEL != 0) return;
    tr.currentEntityNum = c.ENTITYNUM_WORLD;
    tr.shiftedEntityNum = tr.currentEntityNum << c.QSORT_ENTITYNUM_SHIFT;
    if (tr.frameCount != frame) {
        frame = tr.frameCount;
        first_view = tr.viewCount;
    }
    markLeaves();

    // the bounds of what is seen, for the far plane
    c.ClearBounds(&tr.viewParms.visBounds[0], &tr.viewParms.visBounds[1]);
    tr.refdef.num_dlights = @min(tr.refdef.num_dlights, c.MAX_DLIGHTS);
    const n = light.dlights().len;
    // all of them, also when every bit is used
    const all: u32 = if (n == 32) 0xffffffff else (@as(u32, 1) << @intCast(n)) - 1;
    addNode(tr.world.*.nodes, 15, all);
}
