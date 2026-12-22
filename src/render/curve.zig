//! Curved surfaces, ported from code/renderer/tr_curve.c: a map's patch of
//! control points subdivided into a grid of vertexes for drawing, with the
//! level of detail errors that decide how much of it to draw, and the grid
//! column and row insertion that crack stitching (stitch.zig) uses. Grids
//! are allocated with ri.Malloc, through code/renderer/tr_curve_glue.c, and
//! moved to the hunk once stitched.
//!
//! The same as tr_curve.c: map loading (bsp.zig) now refuses the patch
//! sizes it read past (even ones, or below 3), as collision loading always
//! did, so they never reach here.
const std = @import("std");
const cast = @import("cast").cast;
const bsp = @import("bsp");

pub const DrawVert = bsp.DrawVert;
pub const vec3 = [3]f32;

pub const MAX_PATCH_SIZE = 32;
pub const MAX_GRID_SIZE = 65;
pub const SF_GRID: c_int = 3;

/// srfGridMesh_t: `verts` runs on past its one declared element.
pub const GridMesh = extern struct {
    surfaceType: c_int,
    dlightBits: [2]c_int,
    meshBounds: [2]vec3,
    localOrigin: vec3,
    meshRadius: f32,
    lodOrigin: vec3,
    lodRadius: f32,
    lodFixed: c_int,
    lodStitched: c_int,
    width: c_int,
    height: c_int,
    widthLodError: ?[*]f32,
    heightLodError: ?[*]f32,
    verts: [1]DrawVert,

    pub fn vertsSlice(g: *GridMesh) []DrawVert {
        const p: [*]DrawVert = @ptrCast(&g.verts);
        return p[0..cast(usize, g.width * g.height)];
    }

    /// The bytes of a grid of that many vertexes, as tr_curve.c counts them.
    pub fn size(width: c_int, height: c_int) usize {
        return cast(usize, (@as(i64, width) * height - 1) * @sizeOf(DrawVert) + @sizeOf(GridMesh));
    }
};

const Ctrl = [MAX_GRID_SIZE][MAX_GRID_SIZE]DrawVert;
const ErrorTable = [2][MAX_GRID_SIZE]f32;

extern fn R_CurveMalloc(size: c_int) ?*anyopaque;
extern fn R_CurveFree(p: ?*anyopaque) void;
extern fn R_CurveSubdivisions() f32;
extern fn VectorNormalize(v: *vec3) f32;
extern fn VectorNormalize2(v: *const vec3, out: *vec3) f32;
extern fn ClearBounds(mins: *vec3, maxs: *vec3) void;
extern fn AddPointToBounds(v: *const vec3, mins: *vec3, maxs: *vec3) void;

fn sub(a: vec3, b: vec3) vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn dot(a: vec3, b: vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn lengthSquared(v: vec3) f32 {
    return v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
}

/// VectorLength: the sum in float, its square root in double.
fn length(v: vec3) f32 {
    return cast(f32, @sqrt(@as(f64, lengthSquared(v))));
}

fn cross(v1: vec3, v2: vec3) vec3 {
    return .{
        v1[1] * v2[2] - v1[2] * v2[1],
        v1[2] * v2[0] - v1[0] * v2[2],
        v1[0] * v2[1] - v1[1] * v2[0],
    };
}

fn lerpDrawVert(a: *const DrawVert, b: *const DrawVert) DrawVert {
    var out: DrawVert = undefined;
    for (0..3) |k| out.xyz[k] = 0.5 * (a.xyz[k] + b.xyz[k]);
    for (0..2) |k| out.st[k] = 0.5 * (a.st[k] + b.st[k]);
    for (0..2) |k| out.lightmap[k] = 0.5 * (a.lightmap[k] + b.lightmap[k]);
    for (0..4) |k| out.color[k] = cast(u8, (@as(u16, a.color[k]) + b.color[k]) >> 1);
    // (tr_curve.c left the normal as it was; every normal is made afresh
    // before a grid is kept)
    out.normal = a.normal;
    return out;
}

fn transpose(width: usize, height: usize, ctrl: *Ctrl) void {
    if (height < width) {
        for (0..height) |i| {
            for (i + 1..width) |j| {
                if (j < height) {
                    // swap the value
                    std.mem.swap(DrawVert, &ctrl[j][i], &ctrl[i][j]);
                } else {
                    // just copy
                    ctrl[j][i] = ctrl[i][j];
                }
            }
        }
    } else {
        for (0..width) |i| {
            for (i + 1..height) |j| {
                if (j < width) {
                    std.mem.swap(DrawVert, &ctrl[i][j], &ctrl[j][i]);
                } else {
                    ctrl[i][j] = ctrl[j][i];
                }
            }
        }
    }
}

const neighbors = [8][2]i32{ .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 }, .{ 1, -1 }, .{ 0, -1 }, .{ -1, -1 }, .{ -1, 0 }, .{ -1, 1 } };

/// Handles all the complicated wrapping and degenerate cases.
fn makeMeshNormals(width_u: usize, height_u: usize, ctrl: *Ctrl) void {
    const width: i32 = cast(i32, width_u);
    const height: i32 = cast(i32, height_u);

    var wrap_width = true;
    for (0..height_u) |i| {
        if (1.0 < lengthSquared(sub(ctrl[i][0].xyz, ctrl[i][width_u - 1].xyz))) {
            wrap_width = false;
            break;
        }
    }
    var wrap_height = true;
    for (0..width_u) |i| {
        if (1.0 < lengthSquared(sub(ctrl[0][i].xyz, ctrl[height_u - 1][i].xyz))) {
            wrap_height = false;
            break;
        }
    }

    for (0..width_u) |i| {
        for (0..height_u) |j| {
            const dv = &ctrl[j][i];
            const base = dv.xyz;
            var around: [8]vec3 = undefined;
            var good: [8]bool = @splat(false);
            for (0..8) |k| {
                around[k] = .{ 0, 0, 0 };
                var dist: i32 = 1;
                while (dist <= 3) : (dist += 1) {
                    var x = cast(i32, i) + neighbors[k][0] * dist;
                    var y = cast(i32, j) + neighbors[k][1] * dist;
                    if (wrap_width) {
                        if (x < 0) {
                            x = width - 1 + x;
                        } else if (width <= x) {
                            x = 1 + x - width;
                        }
                    }
                    if (wrap_height) {
                        if (y < 0) {
                            y = height - 1 + y;
                        } else if (height <= y) {
                            y = 1 + y - height;
                        }
                    }
                    if (x < 0 or width <= x or y < 0 or height <= y) break; // edge of patch
                    var temp = sub(ctrl[cast(usize, y)][cast(usize, x)].xyz, base);
                    if (VectorNormalize2(&temp, &temp) == 0) continue; // degenerate edge, get more dist
                    good[k] = true;
                    around[k] = temp;
                    break; // good edge
                }
            }

            var sum: vec3 = .{ 0, 0, 0 };
            for (0..8) |k| {
                if (!good[k] or !good[(k + 1) & 7]) continue; // didn't get two points
                var normal = cross(around[(k + 1) & 7], around[k]);
                if (VectorNormalize2(&normal, &normal) == 0) continue;
                sum = .{ normal[0] + sum[0], normal[1] + sum[1], normal[2] + sum[2] };
            }
            _ = VectorNormalize2(&sum, &dv.normal);
        }
    }
}

fn invertCtrl(width: usize, height: usize, ctrl: *Ctrl) void {
    for (0..height) |i| {
        for (0..width / 2) |j| std.mem.swap(DrawVert, &ctrl[i][j], &ctrl[i][width - 1 - j]);
    }
}

fn invertErrorTable(table: *ErrorTable, width: usize, height: usize) void {
    const copy = table.*;
    for (0..width) |i| table[1][i] = copy[0][i];
    for (0..height) |i| table[0][i] = copy[1][height - 1 - i];
}

/// (Odd sizes: the last of each pair has a neighbour on both sides.)
fn putPointsOnCurve(ctrl: *Ctrl, width: usize, height: usize) void {
    for (0..width) |i| {
        var j: usize = 1;
        while (j < height) : (j += 2) {
            const prev = lerpDrawVert(&ctrl[j][i], &ctrl[j + 1][i]);
            const next = lerpDrawVert(&ctrl[j][i], &ctrl[j - 1][i]);
            ctrl[j][i] = lerpDrawVert(&prev, &next);
        }
    }
    for (0..height) |j| {
        var i: usize = 1;
        while (i < width) : (i += 2) {
            const prev = lerpDrawVert(&ctrl[j][i], &ctrl[j][i + 1]);
            const next = lerpDrawVert(&ctrl[j][i], &ctrl[j][i - 1]);
            ctrl[j][i] = lerpDrawVert(&prev, &next);
        }
    }
}

fn alloc(n: usize) [*]u8 {
    return @ptrCast(R_CurveMalloc(cast(c_int, n)).?);
}

fn createSurfaceGridMesh(width: usize, height: usize, ctrl: *const Ctrl, table: *const ErrorTable) *GridMesh {
    // copy the results out to a grid
    const w: c_int = cast(c_int, width);
    const h: c_int = cast(c_int, height);
    const n = GridMesh.size(w, h);
    const mem = alloc(n);
    @memset(mem[0..n], 0);
    const grid: *GridMesh = @ptrCast(@alignCast(mem));

    const wle: [*]f32 = @ptrCast(@alignCast(alloc(width * 4)));
    @memcpy(wle[0..width], table[0][0..width]);
    grid.widthLodError = wle;
    const hle: [*]f32 = @ptrCast(@alignCast(alloc(height * 4)));
    @memcpy(hle[0..height], table[1][0..height]);
    grid.heightLodError = hle;

    grid.width = w;
    grid.height = h;
    grid.surfaceType = SF_GRID;
    ClearBounds(&grid.meshBounds[0], &grid.meshBounds[1]);
    const verts = grid.vertsSlice();
    for (0..width) |i| {
        for (0..height) |j| {
            verts[j * width + i] = ctrl[j][i];
            AddPointToBounds(&verts[j * width + i].xyz, &grid.meshBounds[0], &grid.meshBounds[1]);
        }
    }

    // compute local origin and bounds
    for (0..3) |k| grid.localOrigin[k] = grid.meshBounds[0][k] + grid.meshBounds[1][k];
    for (0..3) |k| grid.localOrigin[k] = grid.localOrigin[k] * 0.5;
    grid.meshRadius = length(sub(grid.meshBounds[0], grid.localOrigin));

    grid.lodOrigin = grid.localOrigin;
    grid.lodRadius = grid.meshRadius;
    return grid;
}

pub export fn R_FreeSurfaceGridMesh(grid: *GridMesh) callconv(.c) void {
    R_CurveFree(grid.widthLodError);
    R_CurveFree(grid.heightLodError);
    R_CurveFree(grid);
}

/// The control array (186 KB) is kept off the stack (grids are made while
/// a map loads, one at a time).
var ctrl_buf: Ctrl = undefined;

pub export fn R_SubdividePatchToGrid(width_in: c_int, height_in: c_int, points: [*]const DrawVert) callconv(.c) *GridMesh {
    var width: usize = cast(usize, width_in);
    var height: usize = cast(usize, height_in);
    const ctrl = &ctrl_buf;
    var table: ErrorTable = undefined;

    for (0..width) |i| {
        for (0..height) |j| ctrl[j][i] = points[j * width + i];
    }

    for (0..2) |dir| {
        for (0..MAX_GRID_SIZE) |j| table[dir][j] = 0;

        // horizontal subdivisions
        var j: isize = 0;
        while (j + 2 < cast(isize, width)) : (j += 2) {
            const ju: usize = cast(usize, j);
            // check subdivided midpoints against control points
            var max_len: f32 = 0;
            for (0..height) |i| {
                // calculate the point on the curve
                var mid: vec3 = undefined;
                for (0..3) |l| {
                    mid[l] = (ctrl[i][ju].xyz[l] + ctrl[i][ju + 1].xyz[l] * 2 + ctrl[i][ju + 2].xyz[l]) * 0.25;
                }
                // see how far off the line it is
                mid = sub(mid, ctrl[i][ju].xyz);
                var d = sub(ctrl[i][ju + 2].xyz, ctrl[i][ju].xyz);
                _ = VectorNormalize(&d);
                const t = dot(mid, d);
                const projected = vec3{ d[0] * t, d[1] * t, d[2] * t };
                const len = lengthSquared(sub(mid, projected)); // the sqrt later
                if (max_len < len) max_len = len;
            }
            max_len = cast(f32, @sqrt(@as(f64, max_len)));

            // if all the points are on the lines, remove the entire columns
            if (max_len < 0.1) {
                table[dir][ju + 1] = 999;
                continue;
            }
            // see if we want to insert subdivided columns
            if (MAX_GRID_SIZE < width + 2) {
                table[dir][ju + 1] = 1.0 / max_len;
                continue; // can't subdivide any more
            }
            if (max_len <= R_CurveSubdivisions()) {
                table[dir][ju + 1] = 1.0 / max_len;
                continue; // didn't need subdivision
            }

            table[dir][ju + 2] = 1.0 / max_len;

            // insert two columns and replace the peak
            width += 2;
            for (0..height) |i| {
                const prev = lerpDrawVert(&ctrl[i][ju], &ctrl[i][ju + 1]);
                const next = lerpDrawVert(&ctrl[i][ju + 1], &ctrl[i][ju + 2]);
                const mid = lerpDrawVert(&prev, &next);
                var k = width - 1;
                while (ju + 3 < k) : (k -= 1) ctrl[i][k] = ctrl[i][k - 2];
                ctrl[i][ju + 1] = prev;
                ctrl[i][ju + 2] = mid;
                ctrl[i][ju + 3] = next;
            }

            // back up and recheck this set again, it may need more subdivision
            j -= 2;
        }

        transpose(width, height, ctrl);
        std.mem.swap(usize, &width, &height);
    }

    // put all the aproximating points on the curve
    putPointsOnCurve(ctrl, width, height);

    // cull out any rows or columns that are colinear
    var i: usize = 1;
    while (i + 1 < width) : (i += 1) {
        if (table[0][i] != 999) continue;
        for (i + 1..width) |j| {
            for (0..height) |k| ctrl[k][j - 1] = ctrl[k][j];
            table[0][j - 1] = table[0][j];
        }
        width -= 1;
    }
    i = 1;
    while (i + 1 < height) : (i += 1) {
        if (table[1][i] != 999) continue;
        for (i + 1..height) |j| {
            for (0..width) |k| ctrl[j - 1][k] = ctrl[j][k];
            table[1][j - 1] = table[1][j];
        }
        height -= 1;
    }

    // flip for longest tristrips as an optimization
    // the results should be visually identical with or
    // without this step
    if (width < height) {
        transpose(width, height, ctrl);
        invertErrorTable(&table, width, height);
        std.mem.swap(usize, &width, &height);
        invertCtrl(width, height, ctrl);
    }

    // calculate normals
    makeMeshNormals(width, height, ctrl);

    return createSurfaceGridMesh(width, height, ctrl, &table);
}

/// A grid with a column inserted before `column`, its vertex in `row` at
/// `point`; null if that would be too wide. The old grid is freed.
pub export fn R_GridInsertColumn(grid: *GridMesh, column: c_int, row: c_int, point_in: *const vec3, loderror: f32) callconv(.c) ?*GridMesh {
    // (the point may lie in the grid, which is freed below)
    const point = point_in.*;
    const old_w: usize = cast(usize, grid.width);
    const width = old_w + 1;
    if (MAX_GRID_SIZE < width) return null;
    const height: usize = cast(usize, grid.height);
    const ctrl = &ctrl_buf;
    var table: ErrorTable = undefined;
    const verts = grid.vertsSlice();

    var oldwidth: usize = 0;
    for (0..width) |i| {
        if (i == cast(usize, column)) {
            //insert new column
            for (0..height) |j| {
                ctrl[j][i] = lerpDrawVert(&verts[j * old_w + i - 1], &verts[j * old_w + i]);
                if (j == cast(usize, row)) ctrl[j][i].xyz = point;
            }
            table[0][i] = loderror;
            continue;
        }
        table[0][i] = grid.widthLodError.?[oldwidth];
        for (0..height) |j| ctrl[j][i] = verts[j * old_w + oldwidth];
        oldwidth += 1;
    }
    for (0..height) |j| table[1][j] = grid.heightLodError.?[j];
    // calculate normals
    makeMeshNormals(width, height, ctrl);

    const lod_origin = grid.lodOrigin;
    const lod_radius = grid.lodRadius;
    // free the old grid
    R_FreeSurfaceGridMesh(grid);
    // create a new grid
    const new = createSurfaceGridMesh(width, height, ctrl, &table);
    new.lodRadius = lod_radius;
    new.lodOrigin = lod_origin;
    return new;
}

/// A grid with a row inserted before `row`, its vertex in `column` at
/// `point`; null if that would be too high. The old grid is freed.
pub export fn R_GridInsertRow(grid: *GridMesh, row: c_int, column: c_int, point_in: *const vec3, loderror: f32) callconv(.c) ?*GridMesh {
    const point = point_in.*;
    const width: usize = cast(usize, grid.width);
    const old_h: usize = cast(usize, grid.height);
    const height = old_h + 1;
    if (MAX_GRID_SIZE < height) return null;
    const ctrl = &ctrl_buf;
    var table: ErrorTable = undefined;
    const verts = grid.vertsSlice();

    var oldheight: usize = 0;
    for (0..height) |i| {
        if (i == cast(usize, row)) {
            //insert new row
            for (0..width) |j| {
                ctrl[i][j] = lerpDrawVert(&verts[(i - 1) * width + j], &verts[i * width + j]);
                if (j == cast(usize, column)) ctrl[i][j].xyz = point;
            }
            table[1][i] = loderror;
            continue;
        }
        table[1][i] = grid.heightLodError.?[oldheight];
        for (0..width) |j| ctrl[i][j] = verts[oldheight * width + j];
        oldheight += 1;
    }
    for (0..width) |j| table[0][j] = grid.widthLodError.?[j];
    // calculate normals
    makeMeshNormals(width, height, ctrl);

    const lod_origin = grid.lodOrigin;
    const lod_radius = grid.lodRadius;
    R_FreeSurfaceGridMesh(grid);
    const new = createSurfaceGridMesh(width, height, ctrl, &table);
    new.lodRadius = lod_radius;
    new.lodOrigin = lod_origin;
    return new;
}
