//! Port of the ioq3 position-test / pointcontents path (`cm_trace.c` +
//! `cm_test.c`): determine what contents a swept box (or point) is inside.
//! This backs `pmove`'s `PointContentsFn` (water level, ground detection).
//!
//! Faithful to `CM_TestBoxInBrush` (cm_trace.c:~200), `CM_TestInLeaf` (242),
//! `CM_StoreLeafs` / `CM_BoxLeafnums_r` (cm_test.c), and `CM_PositionTest`
//! (cm_trace.c:410).  The patch position test is delegated to a `ClipMap`
//! hook so this module stays decoupled from `patch.zig`'s internals.

const std = @import("std");
const trace = @import("trace.zig");

pub const Vec3 = [3]f32;
const dot = trace.dot;

/// `BoxOnPlaneSide` (q_math.c:657): 1 = front, 2 = back, 3 = crossing.
pub fn boxOnPlaneSide(emins: Vec3, emaxs: Vec3, p: *const trace.Plane) c_int {
    // fast axial cases
    if (p.type < 3) {
        if (p.dist <= emins[p.type]) return 1;
        if (p.dist >= emaxs[p.type]) return 2;
        return 3;
    }
    // general case
    var dist = [2]f32{ 0, 0 };
    if (p.signbits < 8) {
        for (0..3) |i| {
            const b: usize = @intCast((p.signbits >> @intCast(i)) & 1);
            dist[b] += p.normal[i] * emaxs[i];
            dist[1 - b] += p.normal[i] * emins[i];
        }
    }
    var sides: c_int = 0;
    if (dist[0] >= p.dist) sides = 1;
    if (dist[1] < p.dist) sides |= 2;
    return sides;
}

/// `CM_TestBoxInBrush` (cm_trace.c:~200).  Sets allsolid if the sweep start
/// is inside the brush.
pub fn testBoxInBrush(sw: *trace.BoxSweep, brush: *const trace.Brush) void {
    if (brush.numsides == 0) return;

    // special test for axial bounds
    if (sw.bounds[0][0] > brush.bounds[1][0] or
        sw.bounds[0][1] > brush.bounds[1][1] or
        sw.bounds[0][2] > brush.bounds[1][2] or
        sw.bounds[1][0] < brush.bounds[0][0] or
        sw.bounds[1][1] < brush.bounds[0][1] or
        sw.bounds[1][2] < brush.bounds[0][2]) return;

    const sides = brush.sides orelse return;
    if (sw.sphere.use) {
        // the first six planes are axial, only test the remainder
        var i: c_int = 6;
        while (i < brush.numsides) : (i += 1) {
            const side = &sides[@intCast(i)];
            const plane = side.plane orelse continue;
            const dist = plane.dist + sw.sphere.radius;
            const t = dot(plane.normal, sw.sphere.offset);
            const startp: Vec3 = if (t > 0)
                .{ sw.start[0] - sw.sphere.offset[0], sw.start[1] - sw.sphere.offset[1], sw.start[2] - sw.sphere.offset[2] }
            else
                .{ sw.start[0] + sw.sphere.offset[0], sw.start[1] + sw.sphere.offset[1], sw.start[2] + sw.sphere.offset[2] };
            const d1 = dot(startp, plane.normal) - dist;
            if (d1 > 0) return; // completely in front
        }
    } else {
        var i: c_int = 6;
        while (i < brush.numsides) : (i += 1) {
            const side = &sides[@intCast(i)];
            const plane = side.plane orelse continue;
            const dist = plane.dist - dot(sw.offsets[plane.signbits], plane.normal);
            const d1 = dot(sw.start, plane.normal) - dist;
            if (d1 > 0) return;
        }
    }

    // inside this brush
    sw.startsolid = true;
    sw.allsolid = true;
    sw.fraction = 0;
    sw.trace_contents = brush.contents;
}

/// `CM_TestInLeaf` (cm_trace.c:242) — test the sweep against all brushes and
/// patches in the leaf.
pub fn testInLeaf(map: *const trace.ClipMap, sw: *trace.BoxSweep, leaf: *const trace.Leaf) void {
    if (map.leafbrushes) |leafbrushes| {
        if (map.brushes) |brushes| {
            var k: c_int = 0;
            while (k < leaf.numLeafBrushes) : (k += 1) {
                const brushnum = leafbrushes[@intCast(leaf.firstLeafBrush + k)];
                const b = &brushes[@intCast(brushnum)];
                if (b.checkcount == map.checkcount) continue;
                b.checkcount = map.checkcount;
                if (b.contents & sw.contents == 0) continue;
                testBoxInBrush(sw, b);
                if (sw.allsolid) return;
            }
        }
    }

    if (map.patch_pos_test) |ppt| {
        if (map.leafsurfaces) |leafsurfaces| {
            if (map.surfaces) |surfaces| {
                const contents_arr = map.surface_contents;
                var k: c_int = 0;
                while (k < leaf.numLeafSurfaces) : (k += 1) {
                    const surfidx = leafsurfaces[@intCast(leaf.firstLeafSurface + k)];
                    const surf = surfaces[@intCast(surfidx)] orelse continue;
                    // contents mask (the C reads patch->contents)
                    if (contents_arr) |ca| {
                        if (ca[@intCast(surfidx)] & sw.contents == 0) continue;
                    }
                    if (ppt(sw, surf)) {
                        sw.startsolid = true;
                        sw.allsolid = true;
                        sw.fraction = 0;
                        if (contents_arr) |ca| sw.trace_contents = ca[@intCast(surfidx)];
                        return;
                    }
                }
            }
        }
    }
}

/// Leaf-list accumulator (the C's `leafList_t`).
const LeafList = struct {
    map: *const trace.ClipMap,
    count: usize = 0,
    maxcount: usize,
    list: []c_int,
    bounds: [2]Vec3,
    last_leaf: c_int = 0,
    overflowed: bool = false,
};

/// `CM_StoreLeafs` (cm_test.c).
fn storeLeafs(ll: *LeafList, nodenum: c_int) void {
    const leaf_num: c_int = -1 - nodenum;
    const leafs = ll.map.leafs orelse return;
    if (leafs[@intCast(leaf_num)].cluster != -1) ll.last_leaf = leaf_num;
    if (ll.count >= ll.maxcount) {
        ll.overflowed = true;
        return;
    }
    ll.list[ll.count] = leaf_num;
    ll.count += 1;
}

/// `CM_BoxLeafnums_r` (cm_test.c).
fn boxLeafnumsR(ll: *LeafList, nodenum: c_int) void {
    var num = nodenum;
    while (true) {
        if (num < 0) {
            storeLeafs(ll, num);
            return;
        }
        const nodes = ll.map.nodes orelse return;
        const node = &nodes[@intCast(num)];
        const plane = node.plane orelse return;
        const s = boxOnPlaneSide(ll.bounds[0], ll.bounds[1], plane);
        if (s == 1) {
            num = node.children[0];
        } else if (s == 2) {
            num = node.children[1];
        } else {
            boxLeafnumsR(ll, node.children[0]);
            num = node.children[1];
        }
    }
}

/// `CM_PositionTest` (cm_trace.c:410) — gather the leafs the sweep's box
/// touches, then test contents in each.  Returns the combined contents mask
/// (0 if empty space).
pub fn positionTest(map: *trace.ClipMap, sw: *trace.BoxSweep) i32 {
    var leafs: [1024]c_int = undefined;
    var ll = LeafList{
        .map = map,
        .maxcount = leafs.len,
        .list = &leafs,
        .bounds = sw.bounds,
    };

    map.checkcount += 1;
    if (map.numNodes == 0) return 0;
    boxLeafnumsR(&ll, 0);

    map.checkcount += 1;
    var contents: i32 = 0;
    for (0..ll.count) |i| {
        const leafs_arr = map.leafs orelse break;
        testInLeaf(map, sw, &leafs_arr[@intCast(leafs[i])]);
        contents |= sw.trace_contents;
        if (sw.allsolid) return contents;
    }
    return contents;
}

/// Convenience: point contents at `point` (zero-size box).  Mirrors the
/// engine's `CM_PointContents`.
pub fn pointContents(map: *trace.ClipMap, point: Vec3, contents_mask: i32) i32 {
    var sw = trace.BoxSweep{};
    sw.contents = contents_mask;
    sw.start = point;
    sw.end = point;
    sw.is_point = true;
    sw.bounds = .{ point, point };
    return positionTest(map, &sw);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const CONTENTS_SOLID: i32 = 1;
const CONTENTS_WATER: i32 = 32;

/// A synthetic map: leaf 0 holds a water brush (x∈[0,100]) and a solid brush
/// (x∈[200,300]); the root node splits at x=150.
fn synthPosMap(brushes: []trace.Brush, leaf_arr: []const trace.Leaf, leafbrushes: []const c_int, nodes: []const trace.Node) trace.ClipMap {
    return .{
        .numNodes = 1,
        .nodes = nodes.ptr,
        .numLeafs = 2,
        .leafs = leaf_arr.ptr,
        .numLeafBrushes = 2,
        .leafbrushes = leafbrushes.ptr,
        .numBrushes = 2,
        .brushes = brushes.ptr,
    };
}

test "pointContents: water brush returns CONTENTS_WATER" {
    var wsides: [6]trace.BrushSide = undefined;
    var wplanes: [6]trace.Plane = undefined;
    var water = trace.makeBoxBrush(.{ 0, -100, -100 }, .{ 100, 100, 100 }, &wsides, &wplanes);
    water.contents = CONTENTS_WATER;
    var ssides: [6]trace.BrushSide = undefined;
    var splanes: [6]trace.Plane = undefined;
    var solid = trace.makeBoxBrush(.{ 200, -100, -100 }, .{ 300, 100, 100 }, &ssides, &splanes);
    solid.contents = CONTENTS_SOLID;
    var brushes = [2]trace.Brush{ water, solid };
    // front of plane (x>150) = leaf 0 = solid brush (index 1);
    // back (x<150) = leaf 1 = water brush (index 0)
    const leaf_arr = [2]trace.Leaf{
        .{ .cluster = 0, .area = 0, .firstLeafBrush = 1, .numLeafBrushes = 1, .firstLeafSurface = 0, .numLeafSurfaces = 0 },
        .{ .cluster = 0, .area = 0, .firstLeafBrush = 0, .numLeafBrushes = 1, .firstLeafSurface = 0, .numLeafSurfaces = 0 },
    };
    const leafbrushes = [2]c_int{ 0, 1 };
    const node_plane = trace.Plane{ .normal = .{ 1, 0, 0 }, .dist = 150, .type = 0, .signbits = 0, .pad = .{ 0, 0 } };
    const nodes = [1]trace.Node{.{ .plane = &node_plane, .children = .{ -1, -2 } }};
    var map = synthPosMap(&brushes, &leaf_arr, &leafbrushes, &nodes);

    // point inside the water brush
    const c = pointContents(&map, .{ 50, 0, 0 }, -1);
    try testing.expectEqual(CONTENTS_WATER, c);

    // point inside the solid brush
    const c2 = pointContents(&map, .{ 250, 0, 0 }, -1);
    try testing.expectEqual(CONTENTS_SOLID, c2);

    // point in empty space (x=150 is the split, outside both brushes)
    const c3 = pointContents(&map, .{ 150, 0, 0 }, -1);
    try testing.expectEqual(@as(i32, 0), c3);
}

test "boxOnPlaneSide: front/back/cross" {
    const plane = trace.Plane{ .normal = .{ 1, 0, 0 }, .dist = 100, .type = 0, .signbits = 0, .pad = .{ 0, 0 } };
    // box entirely in front (x > 100)
    try testing.expectEqual(@as(c_int, 1), boxOnPlaneSide(.{ 200, 0, 0 }, .{ 300, 1, 1 }, &plane));
    // box entirely behind (x < 100)
    try testing.expectEqual(@as(c_int, 2), boxOnPlaneSide(.{ 0, 0, 0 }, .{ 50, 1, 1 }, &plane));
    // box crossing the plane
    try testing.expectEqual(@as(c_int, 3), boxOnPlaneSide(.{ 50, 0, 0 }, .{ 150, 1, 1 }, &plane));
}
