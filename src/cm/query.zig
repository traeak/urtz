//! Leaf, contents, PVS and area queries on the collision map, replacing
//! code/qcommon/cm_test.c: the leaf a point is in, the leaves and brushes a
//! box touches, the contents at a point, a cluster's PVS row, and the area
//! flood that area portals open and close.
//!
//! The results are cm_test.c's, bit for bit: the same float arithmetic in
//! the same order (SURFACE_CLIP_EPSILON is a double in C, so the bounds
//! tests are done in f64), and the same errors with their messages.  It
//! reads `cm` as src/cm/load.zig builds it, relying on the checks made
//! there (node tree, leaf brush ranges, clusters and areas in range); like
//! the C, it does not check them again.  src/cm/boxtrace.zig uses
//! CM_StoreLeafs, CM_BoxLeafnums_r and the bounds tests, and cm_patch.c
//! reaches the bounds tests through cm_local.h.
//!
//! One change: with no cm_noAreas cvar yet (no map was ever loaded) the
//! area queries read it as 0 rather than dereferencing NULL.
const load = @import("load.zig");
const near = @import("near.zig");
const cast = @import("cast").cast;

const vec3 = [3]f32;

const ERR_DROP = 1;
const BOX_MODEL_HANDLE = 255;
/// A double in cm_local.h, so the bounds tests are computed in double.
const SURFACE_CLIP_EPSILON: f64 = 0.125;

const cm = &load.cm;

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
// code/qcommon/q_math.c
extern fn BoxOnPlaneSide(emins: *const vec3, emaxs: *const vec3, p: *const load.Plane) c_int;
extern fn AngleVectors(angles: *const vec3, forward: *vec3, right: *vec3, up: *vec3) void;

/// leafList_t (cm_local.h).
pub const LeafList = extern struct {
    count: c_int,
    maxcount: c_int,
    overflowed: c_int,
    list: ?[*]c_int,
    bounds: [2]vec3,
    /// For overflows where each leaf can't be stored individually.
    lastLeaf: c_int,
    storeLeafs: *const fn (ll: *LeafList, nodenum: c_int) callconv(.c) void,
};

/// cvar_t (q_shared.h), for cm_noAreas.
pub const Cvar = extern struct {
    name: ?[*:0]u8,
    string: ?[*:0]u8,
    resetString: ?[*:0]u8,
    latchedString: ?[*:0]u8,
    flags: c_int,
    modified: c_int,
    modificationCount: c_int,
    value: f32,
    integer: c_int,
    next: ?*Cvar,
    hashNext: ?*Cvar,
};

/// A cvar's integer value; 0 before the cvar exists.
pub fn cvarInteger(cvar: ?*anyopaque) c_int {
    const v: *const Cvar = @ptrCast(@alignCast(cvar orelse return 0));
    return v.integer;
}

fn noAreas() bool {
    return cvarInteger(load.cm_noAreas) != 0;
}

/// DotProduct, in its order.
fn dot(a: vec3, b: vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn idx(i: c_int) usize {
    return cast(usize, i);
}

// ---- leaves -------------------------------------------------------------------

pub export fn CM_PointLeafnum_r(p: *const vec3, start: c_int) c_int {
    var num = start;
    if (near.get()) |n| {
        while (0 <= num) {
            const node = &n.nodes[idx(num)];
            const d = if (node.type < 3) p[node.type] - node.dist else dot(node.normal, p.*) - node.dist;
            num = node.children[@intFromBool(d < 0)];
        }
    } else while (0 <= num) {
        const node = &cm.nodes.?[idx(num)];
        const plane = node.plane.?;
        const d = if (plane.type < 3) p[plane.type] - plane.dist else dot(plane.normal, p.*) - plane.dist;
        num = if (d < 0) node.children[1] else node.children[0];
    }
    load.c_pointcontents +%= 1; // optimize counter
    return -1 - num;
}

pub export fn CM_PointLeafnum(p: *const vec3) c_int {
    if (cm.numNodes == 0) return 0; // map not loaded
    return CM_PointLeafnum_r(p, 0);
}

pub export fn CM_StoreLeafs(ll: *LeafList, nodenum: c_int) void {
    const leafNum = -1 - nodenum;
    // Store the lastLeaf even if the list is overflowed.
    if (cm.leafs.?[idx(leafNum)].cluster != -1) ll.lastLeaf = leafNum;
    if (ll.maxcount <= ll.count) {
        ll.overflowed = 1;
        return;
    }
    ll.list.?[idx(ll.count)] = leafNum;
    ll.count += 1;
}

pub export fn CM_StoreBrushes(ll: *LeafList, nodenum: c_int) void {
    const leaf = &cm.leafs.?[idx(-1 - nodenum)];
    const list: [*]*load.Brush = @ptrCast(@alignCast(ll.list.?));
    var k: c_int = 0;
    while (k < leaf.numLeafBrushes) : (k += 1) {
        const b = &cm.brushes.?[idx(cm.leafbrushes.?[idx(leaf.firstLeafBrush + k)])];
        if (b.checkcount == cm.checkcount) continue; // already checked this brush in another leaf
        b.checkcount = cm.checkcount;
        const touches = for (0..3) |i| {
            if (ll.bounds[1][i] <= b.bounds[0][i] or b.bounds[1][i] <= ll.bounds[0][i]) break false;
        } else true;
        if (!touches) continue;
        if (ll.maxcount <= ll.count) {
            ll.overflowed = 1;
            return;
        }
        list[idx(ll.count)] = b;
        ll.count += 1;
    }
}

/// Hands every leaf the box of `ll` touches, below node `start`, to
/// ll.storeLeafs.
pub export fn CM_BoxLeafnums_r(ll: *LeafList, start: c_int) void {
    var nodenum = start;
    while (true) {
        if (nodenum < 0) {
            ll.storeLeafs(ll, nodenum);
            return;
        }
        if (near.get()) |n| {
            // (BoxOnPlaneSide's answer for most of them)
            const node = &n.nodes[idx(nodenum)];
            if (node.type < 3) {
                if (node.dist <= ll.bounds[0][node.type]) {
                    nodenum = node.children[0];
                } else if (ll.bounds[1][node.type] <= node.dist) {
                    nodenum = node.children[1];
                } else {
                    CM_BoxLeafnums_r(ll, node.children[0]);
                    nodenum = node.children[1];
                }
                continue;
            }
        }
        const node = &cm.nodes.?[idx(nodenum)];
        switch (BoxOnPlaneSide(&ll.bounds[0], &ll.bounds[1], node.plane.?)) {
            1 => nodenum = node.children[0],
            2 => nodenum = node.children[1],
            else => {
                // Go down both.
                CM_BoxLeafnums_r(ll, node.children[0]);
                nodenum = node.children[1];
            },
        }
    }
}

fn boxList(mins: *const vec3, maxs: *const vec3, list: [*]c_int, listsize: c_int, store: @FieldType(LeafList, "storeLeafs")) LeafList {
    cm.checkcount +%= 1;
    var ll: LeafList = .{
        .count = 0,
        .maxcount = listsize,
        .overflowed = 0,
        .list = list,
        .bounds = .{ mins.*, maxs.* },
        .lastLeaf = 0,
        .storeLeafs = store,
    };
    CM_BoxLeafnums_r(&ll, 0);
    return ll;
}

pub export fn CM_BoxLeafnums(mins: *const vec3, maxs: *const vec3, list: [*]c_int, listsize: c_int, lastLeaf: *c_int) c_int {
    const ll = boxList(mins, maxs, list, listsize, &CM_StoreLeafs);
    lastLeaf.* = ll.lastLeaf;
    return ll.count;
}

pub export fn CM_BoxBrushes(mins: *const vec3, maxs: *const vec3, list: [*]*load.Brush, listsize: c_int) c_int {
    return boxList(mins, maxs, @ptrCast(list), listsize, &CM_StoreBrushes).count;
}

// ---- contents -----------------------------------------------------------------

pub export fn CM_PointContents(p: *const vec3, model: c_int) c_int {
    if (cm.numNodes == 0) return 0; // map not loaded
    const leaf: *const load.Leaf = if (model != 0)
        &load.CM_ClipHandleToModel(model).leaf
    else
        &cm.leafs.?[idx(CM_PointLeafnum_r(p, 0))];

    var contents: c_int = 0;
    if (near.get()) |n| if (n.listOf(leaf)) |list| {
        const limits: near.Limits = .of(p.*, p.*);
        for (list) |*e| {
            if (!limits.apart(e) and n.inside(&n.brushes[e.brush], p.*)) contents |= e.contents;
        }
        return contents;
    };
    var k: c_int = 0;
    while (k < leaf.numLeafBrushes) : (k += 1) {
        const b = &cm.brushes.?[idx(cm.leafbrushes.?[idx(leaf.firstLeafBrush + k)])];
        if (CM_BoundsIntersectPoint(&b.bounds[0], &b.bounds[1], p) == 0) continue;
        // Is the point in the brush?
        var i: c_int = 0;
        while (i < b.numsides) : (i += 1) {
            const plane = b.sides.?[idx(i)].plane.?;
            if (plane.dist < dot(p.*, plane.normal)) break;
        }
        if (i == b.numsides) contents |= b.contents;
    }
    return contents;
}

/// CM_PointContents for a model moved to `origin` and turned by `angles`.
pub export fn CM_TransformedPointContents(p: *const vec3, model: c_int, origin: *const vec3, angles: *const vec3) c_int {
    // Subtract the origin offset.
    var p_l: vec3 = .{ p[0] - origin[0], p[1] - origin[1], p[2] - origin[2] };
    // Rotate into the model's frame of reference.
    if (model != BOX_MODEL_HANDLE and (angles[0] != 0 or angles[1] != 0 or angles[2] != 0)) {
        var forward: vec3 = undefined;
        var right: vec3 = undefined;
        var up: vec3 = undefined;
        AngleVectors(angles, &forward, &right, &up);
        const temp = p_l;
        p_l[0] = dot(temp, forward);
        p_l[1] = -dot(temp, right);
        p_l[2] = dot(temp, up);
    }
    return CM_PointContents(&p_l, model);
}

// ---- PVS ----------------------------------------------------------------------

pub export fn CM_ClusterPVS(cluster: c_int) ?[*]u8 {
    if (cluster < 0 or cm.numClusters <= cluster or cm.vised == 0) return cm.visibility;
    return cm.visibility.? + idx(cluster) * idx(cm.clusterBytes);
}

// ---- area portals -------------------------------------------------------------

pub export fn CM_FloodArea_r(areaNum: c_int, floodnum: c_int) void {
    const area = &cm.areas.?[idx(areaNum)];
    if (area.floodvalid == cm.floodvalid) {
        if (area.floodnum == floodnum) return;
        Com_Error(ERR_DROP, "FloodArea_r: reflooded");
    }
    area.floodnum = floodnum;
    area.floodvalid = cm.floodvalid;
    const n = idx(cm.numAreas);
    const con = cm.areaPortals.? + idx(areaNum) * n;
    for (0..n) |i| {
        if (0 < con[i]) CM_FloodArea_r(cast(c_int, i), floodnum);
    }
}

pub export fn CM_FloodAreaConnections() void {
    // All current floods are now invalid.
    cm.floodvalid +%= 1;
    var floodnum: c_int = 0;
    for (0..idx(cm.numAreas)) |i| {
        if (cm.areas.?[i].floodvalid == cm.floodvalid) continue; // already flooded into
        floodnum += 1;
        CM_FloodArea_r(cast(c_int, i), floodnum);
    }
}

pub export fn CM_AdjustAreaPortalState(area1: c_int, area2: c_int, open: c_int) void {
    if (area1 < 0 or area2 < 0) return;
    if (cm.numAreas <= area1 or cm.numAreas <= area2) Com_Error(ERR_DROP, "CM_ChangeAreaPortalState: bad area number");
    const n = idx(cm.numAreas);
    const p = cm.areaPortals.?;
    const ab = idx(area1) * n + idx(area2);
    const ba = idx(area2) * n + idx(area1);
    if (open != 0) {
        p[ab] +%= 1;
        p[ba] +%= 1;
    } else {
        p[ab] -%= 1;
        p[ba] -%= 1;
        if (p[ba] < 0) Com_Error(ERR_DROP, "CM_AdjustAreaPortalState: negative reference count");
    }
    CM_FloodAreaConnections();
}

pub export fn CM_AreasConnected(area1: c_int, area2: c_int) c_int {
    if (noAreas()) return 1;
    if (area1 < 0 or area2 < 0) return 0;
    if (cm.numAreas <= area1 or cm.numAreas <= area2) Com_Error(ERR_DROP, "area >= cm.numAreas");
    return @intFromBool(cm.areas.?[idx(area1)].floodnum == cm.areas.?[idx(area2)].floodnum);
}

/// ORs in the bits of every area in the same flood as `area` (all of
/// them for -1), for culling entities from snapshots; returns the number
/// of bytes the bits take.
pub export fn CM_WriteAreaBits(buffer: [*]u8, area: c_int) c_int {
    const bytes = (cm.numAreas + 7) >> 3;
    if (noAreas() or area == -1) {
        // For debugging, send everything.
        @memset(buffer[0..idx(bytes)], 255);
    } else {
        const floodnum = cm.areas.?[idx(area)].floodnum;
        for (0..idx(cm.numAreas)) |i| {
            if (cm.areas.?[i].floodnum == floodnum) buffer[i >> 3] |= @as(u8, 1) << @intCast(i & 7);
        }
    }
    return bytes;
}

// ---- bounds -------------------------------------------------------------------

pub export fn CM_BoundsIntersect(mins: *const vec3, maxs: *const vec3, mins2: *const vec3, maxs2: *const vec3) c_int {
    for (0..3) |i| {
        if (@as(f64, maxs[i]) < @as(f64, mins2[i]) - SURFACE_CLIP_EPSILON) return 0;
    }
    for (0..3) |i| {
        if (@as(f64, maxs2[i]) + SURFACE_CLIP_EPSILON < @as(f64, mins[i])) return 0;
    }
    return 1;
}

pub export fn CM_BoundsIntersectPoint(mins: *const vec3, maxs: *const vec3, point: *const vec3) c_int {
    for (0..3) |i| {
        if (@as(f64, maxs[i]) < @as(f64, point[i]) - SURFACE_CLIP_EPSILON) return 0;
    }
    for (0..3) |i| {
        if (@as(f64, point[i]) + SURFACE_CLIP_EPSILON < @as(f64, mins[i])) return 0;
    }
    return 1;
}
