//! Patch LoD crack stitching, ported from code/renderer/tr_stitch.c (which
//! was moved out of tr_bsp.c): grids in one level of detail group that
//! share an edge get the vertexes they miss inserted, and shared vertexes
//! the same LoD error, so no cracks open between them; then the grids move
//! from ri.Malloc to the hunk. Called by map loading (bsp.zig) on its
//! s_worldData.
//!
//! The same as tr_stitch.c, which already had two fixes (also made in
//! tr_bsp.c, the tests' reference): a grid read after it was freed, and
//! the LoD error of a backwards stitch taken from the wrong side.
const std = @import("std");
const cast = @import("cast").cast;
const curve = @import("curve.zig");
const bsp = @import("bsp.zig");

const GridMesh = curve.GridMesh;
const DrawVert = curve.DrawVert;
const MAX_GRID_SIZE = curve.MAX_GRID_SIZE;

extern fn R_BspAlloc(size: c_int) ?*anyopaque;
extern fn R_BspPrint(warning: c_int, msg: [*:0]const u8) void;

fn world() *bsp.World {
    return &bsp.s_worldData;
}

fn surfaces() []bsp.Surface {
    const w = world();
    return w.surfaces.?[0..cast(usize, w.numsurfaces)];
}

/// Surface i's grid, if it is one.
fn gridOf(i: usize) ?*GridMesh {
    const data = surfaces()[i].data.?;
    if (data.* != curve.SF_GRID) return null;
    return @ptrCast(@alignCast(data));
}

/// tr_stitch.c's `fabs(a - b) > .1`: the float difference, in double.
fn far(a: f32, b: f32, limit: f64) bool {
    return limit < @abs(@as(f64, a - b));
}

/// Within .1 on every axis.
fn near(a: *const [3]f32, b: *const [3]f32) bool {
    for (0..3) |k| {
        if (far(a[k], b[k], 0.1)) return false;
    }
    return true;
}

/// Within .01 on every axis (`fabs(a - b) < .01`).
fn same(a: *const [3]f32, b: *const [3]f32) bool {
    for (0..3) |k| {
        if (!(@abs(@as(f64, a[k] - b[k])) < 0.01)) return false;
    }
    return true;
}

/// An edge of a grid: its vertexes at `offset + stride * p`.
const Edge = struct {
    grid: *GridMesh,
    offset: usize,
    stride: usize,
    len: usize,

    fn widthEdge(g: *GridMesh, last: bool) Edge {
        const w: usize = cast(usize, g.width);
        const h: usize = cast(usize, g.height);
        return .{ .grid = g, .offset = if (last) (h - 1) * w else 0, .stride = 1, .len = w };
    }

    fn heightEdge(g: *GridMesh, last: bool) Edge {
        const w: usize = cast(usize, g.width);
        const h: usize = cast(usize, g.height);
        return .{ .grid = g, .offset = if (last) w - 1 else 0, .stride = w, .len = h };
    }

    fn at(e: Edge, p: usize) *const [3]f32 {
        return &e.grid.vertsSlice()[e.offset + e.stride * p].xyz;
    }

    /// R_MergedWidthPoints / R_MergedHeightPoints: two inner points of the
    /// edge within .1 of each other.
    fn merged(e: Edge) bool {
        var i: usize = 1;
        while (i + 1 < e.len) : (i += 1) {
            var j = i + 1;
            while (j + 1 < e.len) : (j += 1) {
                if (near(e.at(i), e.at(j))) return true;
            }
        }
        return false;
    }
};

// ---- LoD errors ---------------------------------------------------------------

/// Gives the inner points of grid2's edges that lie on an inner point of
/// grid1's edge e1 that point's error (from `errors1`); whether any did.
fn shareErrors(e1: Edge, errors1: [*]f32, grid2: *GridMesh) bool {
    var touch = false;
    var k: usize = 1;
    while (k + 1 < e1.len) : (k += 1) {
        for ([_]bool{ false, true }) |m| {
            const e2 = Edge.widthEdge(grid2, m);
            if (e2.merged()) continue;
            var l: usize = 1;
            while (l + 1 < e2.len) : (l += 1) {
                if (!near(e1.at(k), e2.at(l))) continue;
                // ok the points are equal and should have the same lod error
                grid2.widthLodError.?[l] = errors1[k];
                touch = true;
            }
        }
        for ([_]bool{ false, true }) |m| {
            const e2 = Edge.heightEdge(grid2, m);
            if (e2.merged()) continue;
            var l: usize = 1;
            while (l + 1 < e2.len) : (l += 1) {
                if (!near(e1.at(k), e2.at(l))) continue;
                grid2.heightLodError.?[l] = errors1[k];
                touch = true;
            }
        }
    }
    return touch;
}

/// Same LoD group: exactly the same radius and origin.
fn sameGroup(a: *const GridMesh, b: *const GridMesh) bool {
    if (a.lodRadius != b.lodRadius) return false;
    for (0..3) |k| {
        if (a.lodOrigin[k] != b.lodOrigin[k]) return false;
    }
    return true;
}

/// NOTE: never sync LoD through grid edges with merged points!
fn fixSharedVertexLodErrorR(start: usize, grid1: *GridMesh) void {
    var j = start;
    while (j < surfaces().len) : (j += 1) {
        const grid2 = gridOf(j) orelse continue;
        // if the LOD errors are already fixed for this patch
        if (grid2.lodFixed == 2) continue;
        // grids in the same LOD group should have the exact same lod
        // radius and origin
        if (!sameGroup(grid1, grid2)) continue;

        var touch = false;
        for ([_]bool{ false, true }) |n| {
            const e1 = Edge.widthEdge(grid1, n);
            if (e1.merged()) continue;
            if (shareErrors(e1, grid1.widthLodError.?, grid2)) touch = true;
        }
        for ([_]bool{ false, true }) |n| {
            const e1 = Edge.heightEdge(grid1, n);
            if (e1.merged()) continue;
            if (shareErrors(e1, grid1.heightLodError.?, grid2)) touch = true;
        }
        if (touch) {
            grid2.lodFixed = 2;
            fixSharedVertexLodErrorR(start, grid2);
            //NOTE: this would be correct but makes things really slow
            //grid2->lodFixed = 1;
        }
    }
}

/// This function assumes that all patches in one group are nicely stitched
/// together for the highest LoD. If this is not the case this function
/// will still do its job but won't fix the highest LoD cracks.
pub fn fixSharedVertexLodError() void {
    for (0..surfaces().len) |i| {
        const grid1 = gridOf(i) orelse continue;
        if (grid1.lodFixed != 0) continue;
        grid1.lodFixed = 2;
        // recursively fix other patches in the same LOD group
        fixSharedVertexLodErrorR(i + 1, grid1);
    }
}

// ---- stitching ----------------------------------------------------------------

/// Looks along grid2's edges for two neighbours matching grid1's points a
/// and b (with grid1's point `mid` missing between them in grid2); inserts
/// it, with `lod` as its error, and stores the new grid. Whether it did.
fn stitchInto(grid2num: usize, a: *const [3]f32, b: *const [3]f32, mid: *const [3]f32, lod: f32) bool {
    var grid2 = gridOf(grid2num).?;
    for ([_]bool{ false, true }) |m| {
        if (MAX_GRID_SIZE <= grid2.width) break;
        const e2 = Edge.widthEdge(grid2, m);
        var l: usize = 0;
        while (l + 1 < e2.len) : (l += 1) {
            if (!near(a, e2.at(l))) continue;
            if (!near(b, e2.at(l + 1))) continue;
            if (same(e2.at(l), e2.at(l + 1))) continue;
            // insert column into grid2 right after after column l
            const row: c_int = if (m) grid2.height - 1 else 0;
            grid2 = curve.R_GridInsertColumn(grid2, cast(c_int, l + 1), row, mid, lod).?;
            grid2.lodStitched = 0;
            surfaces()[grid2num].data = &grid2.surfaceType;
            return true;
        }
    }
    for ([_]bool{ false, true }) |m| {
        if (MAX_GRID_SIZE <= grid2.height) break;
        const e2 = Edge.heightEdge(grid2, m);
        var l: usize = 0;
        while (l + 1 < e2.len) : (l += 1) {
            if (!near(a, e2.at(l))) continue;
            if (!near(b, e2.at(l + 1))) continue;
            if (same(e2.at(l), e2.at(l + 1))) continue;
            // insert row into grid2 right after after row l
            const column: c_int = if (m) grid2.width - 1 else 0;
            grid2 = curve.R_GridInsertRow(grid2, cast(c_int, l + 1), column, mid, lod).?;
            grid2.lodStitched = 0;
            surfaces()[grid2num].data = &grid2.surfaceType;
            return true;
        }
    }
    return false;
}

/// R_StitchPatches: one stitch of grid2 to grid1, if any is missing.
fn stitchPatches(grid1num: usize, grid2num: usize) bool {
    const grid1 = gridOf(grid1num).?;
    // grid1's edges forwards, then backwards: width edges, then height
    // edges, each from its first row or column, then its last
    for ([_]bool{ false, true }) |backwards| {
        for ([_]bool{ false, true }) |by_height| {
            const errors = if (by_height) grid1.heightLodError.? else grid1.widthLodError.?;
            for ([_]bool{ false, true }) |n| {
                const e1 = if (by_height) Edge.heightEdge(grid1, n) else Edge.widthEdge(grid1, n);
                if (e1.merged()) continue;
                if (!backwards) {
                    var k: usize = 0;
                    while (k + 2 < e1.len) : (k += 2) {
                        if (stitchInto(grid2num, e1.at(k), e1.at(k + 2), e1.at(k + 1), errors[k + 1])) return true;
                    }
                } else {
                    var k: usize = e1.len - 1;
                    while (1 < k) : (k -= 2) {
                        if (stitchInto(grid2num, e1.at(k), e1.at(k - 2), e1.at(k - 1), errors[k - 1])) return true;
                    }
                }
            }
        }
    }
    return false;
}

/// This function will try to stitch patches in the same LoD group together
/// for the highest LoD. Only single missing vertice cracks will be fixed.
fn tryStitchingPatch(grid1num: usize) c_int {
    var numstitches: c_int = 0;
    for (0..surfaces().len) |j| {
        // (read again each time: stitching a patch to itself, as a
        // cylinder's seam does, replaces and frees it)
        const grid1 = gridOf(grid1num).?;
        const grid2 = gridOf(j) orelse continue;
        if (!sameGroup(grid1, grid2)) continue;
        while (stitchPatches(grid1num, j)) numstitches += 1;
    }
    return numstitches;
}

pub fn stitchAllPatches() void {
    var numstitches: c_int = 0;
    var stitched = true;
    while (stitched) {
        stitched = false;
        for (0..surfaces().len) |i| {
            const grid1 = gridOf(i) orelse continue;
            if (grid1.lodStitched != 0) continue;
            grid1.lodStitched = 1;
            stitched = true;
            numstitches += tryStitchingPatch(i);
        }
    }
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&buf, "stitched {d} LoD cracks\n", .{numstitches}, 0) catch unreachable;
    R_BspPrint(0, msg.ptr);
}

fn hunk(n: usize) [*]u8 {
    return @ptrCast(R_BspAlloc(cast(c_int, n)).?);
}

pub fn movePatchSurfacesToHunk() void {
    for (0..surfaces().len) |i| {
        const grid = gridOf(i) orelse continue;
        const w: usize = cast(usize, grid.width);
        const h: usize = cast(usize, grid.height);
        const n = GridMesh.size(grid.width, grid.height);
        const mem = hunk(n);
        @memcpy(mem[0..n], @as([*]const u8, @ptrCast(grid))[0..n]);
        const hunkgrid: *GridMesh = @ptrCast(@alignCast(mem));

        const wle: [*]f32 = @ptrCast(@alignCast(hunk(w * 4)));
        @memcpy(wle[0..w], grid.widthLodError.?[0..w]);
        hunkgrid.widthLodError = wle;
        const hle: [*]f32 = @ptrCast(@alignCast(hunk(h * 4)));
        @memcpy(hle[0..h], grid.heightLodError.?[0..h]);
        hunkgrid.heightLodError = hle;

        curve.R_FreeSurfaceGridMesh(grid);
        surfaces()[i].data = &hunkgrid.surfaceType;
    }
}
