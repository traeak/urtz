//! Curved surfaces (curve.zig) against tr_curve.c,
//! through test/r_curve_ref.c: generated patches are subdivided both ways,
//! then given columns and rows as stitching inserts them, and the grids
//! compared (every vertex, bound, origin, radius and LoD error; NaN by
//! class). CURVE_CASES=n sets the number of patches (3,000).
const std = @import("std");
const cast = @import("cast").cast;
const testing = std.testing;
const curve = @import("curve.zig");

const GridMesh = curve.GridMesh;
const DrawVert = curve.DrawVert;

extern fn c_setup(subdivisions: f32) void;
extern fn c_detail(detail: f32) void;
extern fn c_blocks_out() c_int;
extern fn c_guards_broken() c_int;
extern fn c_subdivide(ref: c_int, width: c_int, height: c_int, points: [*]const DrawVert) *GridMesh;
extern fn c_insert(ref: c_int, column_not_row: c_int, grid: *GridMesh, at: c_int, across: c_int, point: *const [3]f32, loderror: f32) ?*GridMesh;
extern fn c_insert_own(ref: c_int, column_not_row: c_int, grid: *GridMesh, at: c_int, across: c_int, vert: c_int, loderror: f32) ?*GridMesh;
extern fn c_free(ref: c_int, grid: *GridMesh) void;
extern const c_layout: [10]c_int;

test "layouts match tr_local.h's" {
    const G = GridMesh;
    const ours = [_]c_int{
        @sizeOf(DrawVert),     @sizeOf(G),                    @offsetOf(G, "lodOrigin"), @offsetOf(G, "lodFixed"),
        @offsetOf(G, "width"), @offsetOf(G, "widthLodError"), @offsetOf(G, "verts"),     curve.MAX_PATCH_SIZE,
        curve.MAX_GRID_SIZE,   curve.SF_GRID,
    };
    try testing.expectEqualSlices(c_int, &c_layout, &ours);
}

// ---- comparing grids ----------------------------------------------------------

fn sameFloat(a: f32, b: f32) bool {
    if (std.math.isNan(a) and std.math.isNan(b)) return true;
    return @as(u32, @bitCast(a)) == @as(u32, @bitCast(b));
}

fn sameFloats(a: []const f32, b: []const f32) bool {
    for (a, b) |x, y| {
        if (!sameFloat(x, y)) return false;
    }
    return true;
}

fn floatsOf(comptime T: type, v: *const T) []const f32 {
    return @as([*]const f32, @ptrCast(v))[0 .. @sizeOf(T) / 4];
}

const Diff = error{GridsDiffer};

fn compareGrids(c: *GridMesh, z: *GridMesh) !void {
    errdefer std.debug.print("grids C {d}x{d}, Zig {d}x{d}\n", .{ c.width, c.height, z.width, z.height });
    try testing.expectEqual(c.surfaceType, z.surfaceType);
    try testing.expectEqual(c.width, z.width);
    try testing.expectEqual(c.height, z.height);
    try testing.expectEqualSlices(c_int, &c.dlightBits, &z.dlightBits);
    try testing.expectEqual(c.lodFixed, z.lodFixed);
    try testing.expectEqual(c.lodStitched, z.lodStitched);
    if (!sameFloats(floatsOf([2][3]f32, &c.meshBounds), floatsOf([2][3]f32, &z.meshBounds))) return error.GridsDiffer;
    if (!sameFloats(&c.localOrigin, &z.localOrigin)) return error.GridsDiffer;
    if (!sameFloat(c.meshRadius, z.meshRadius)) return error.GridsDiffer;
    if (!sameFloats(&c.lodOrigin, &z.lodOrigin)) return error.GridsDiffer;
    if (!sameFloat(c.lodRadius, z.lodRadius)) return error.GridsDiffer;
    const w: usize = cast(usize, c.width);
    const h: usize = cast(usize, c.height);
    if (!sameFloats(c.widthLodError.?[0..w], z.widthLodError.?[0..w])) return error.GridsDiffer;
    if (!sameFloats(c.heightLodError.?[0..h], z.heightLodError.?[0..h])) return error.GridsDiffer;
    for (c.vertsSlice(), z.vertsSlice(), 0..) |a, b, i| {
        errdefer std.debug.print("vertex {d}: {any} / {any}\n", .{ i, a, b });
        if (!sameFloats(&a.xyz, &b.xyz) or !sameFloats(&a.st, &b.st) or !sameFloats(&a.lightmap, &b.lightmap) or !sameFloats(&a.normal, &b.normal))
            return error.GridsDiffer;
        try testing.expectEqualSlices(u8, &a.color, &b.color);
    }
}

// ---- generated patches --------------------------------------------------------

const Mode = enum { smooth, flat, cylinder, tube, degenerate, whole, wild, one_point };

fn oddIn(r: std.Random, lo: usize, hi: usize) usize {
    return lo + 2 * r.uintAtMost(usize, (hi - lo) / 2);
}

fn wildFloat(r: std.Random) f32 {
    return switch (r.uintLessThan(u8, 8)) {
        0 => std.math.nan(f32),
        1 => std.math.inf(f32),
        2 => -std.math.inf(f32),
        3 => 3e38,
        4 => -1e-40,
        5 => 0.1,
        else => (r.float(f32) - 0.5) * 2000,
    };
}

/// A patch of control points, width and height odd, at least 3, with no
/// more points than a map's patch holds.
fn makePatch(r: std.Random, mode: Mode, buf: []DrawVert) struct { w: usize, h: usize } {
    var w = oddIn(r, 3, 33);
    var h = oddIn(r, 3, 33);
    if (r.uintLessThan(u8, 8) == 0) {
        // long and thin, up to MAX_GRID_SIZE on a side
        w = oddIn(r, 33, 65);
        h = oddIn(r, 3, 15);
        if (r.boolean()) std.mem.swap(usize, &w, &h);
    }
    while (curve.MAX_PATCH_SIZE * curve.MAX_PATCH_SIZE < w * h) {
        if (h < w) w -= 2 else h -= 2;
    }
    const base = [3]f32{ (r.float(f32) - 0.5) * 4000, (r.float(f32) - 0.5) * 4000, (r.float(f32) - 0.5) * 1000 };
    const scale = switch (r.uintLessThan(u8, 4)) {
        0 => 0.05,
        1 => 4,
        2 => 64,
        else => r.float(f32) * 200,
    };
    const bend = r.float(f32) * scale * 3;
    const radius = 8 + r.float(f32) * 200;
    for (0..h) |j| {
        for (0..w) |i| {
            var v = std.mem.zeroes(DrawVert);
            const fi: f32 = cast(f32, i);
            const fj: f32 = cast(f32, j);
            switch (mode) {
                .smooth, .whole, .wild, .degenerate => {
                    v.xyz = .{ base[0] + fi * scale, base[1] + fj * scale, base[2] };
                    // bend every second (control) row and column
                    if (i & 1 == 1) v.xyz[2] += bend * (r.float(f32) - 0.3);
                    if (j & 1 == 1) v.xyz[2] += bend * (r.float(f32) - 0.3);
                    for (&v.xyz) |*x| x.* += (r.float(f32) - 0.5) * scale * 0.2;
                },
                .flat => {
                    // a plane, some rows bent
                    v.xyz = .{ base[0] + fi * scale, base[1] + fj * scale, base[2] };
                    if (j % 4 == 1) v.xyz[2] += bend;
                },
                .cylinder, .tube => {
                    // around an axis, the first column the same as the
                    // last (or, for a tube, the first row as the last)
                    const along: f32 = if (mode == .cylinder) fj else fi;
                    const around_n: f32 = cast(f32, (if (mode == .cylinder) w else h) - 1);
                    const at: f32 = if (mode == .cylinder) fi else fj;
                    const a = at / around_n * 2 * std.math.pi;
                    v.xyz = .{ base[0] + radius * @cos(a), base[1] + radius * @sin(a), base[2] + along * scale };
                    if (at == around_n) v.xyz = .{ base[0] + radius, base[1], base[2] + along * scale };
                },
                .one_point => v.xyz = base,
            }
            if (mode == .whole) {
                for (&v.xyz) |*x| x.* = @round(x.*);
            }
            if (mode == .wild and r.uintLessThan(u8, 6) == 0) v.xyz[r.uintLessThan(usize, 3)] = wildFloat(r);
            v.st = .{ r.float(f32) * 4, r.float(f32) * 4 };
            v.lightmap = .{ r.float(f32), r.float(f32) };
            v.normal = .{ r.float(f32), r.float(f32), r.float(f32) };
            v.color = .{ r.int(u8), r.int(u8), r.int(u8), r.int(u8) };
            buf[j * w + i] = v;
        }
    }
    if (mode == .degenerate) {
        // repeat some points into their neighbours
        for (0..w * h / 3) |_| {
            const k = r.uintLessThan(usize, w * h);
            const to = if (r.boolean()) @min(k + 1, w * h - 1) else @min(k + w, w * h - 1);
            buf[to].xyz = buf[k].xyz;
        }
    }
    return .{ .w = w, .h = h };
}

fn cases() usize {
    const v = std.c.getenv("CURVE_CASES") orelse return 3000;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch 3000;
}

test "generated patches subdivide and take inserts as tr_curve.c" {
    var prng: std.Random.DefaultPrng = .init(23);
    const r = prng.random();
    var points: [curve.MAX_PATCH_SIZE * curve.MAX_PATCH_SIZE]DrawVert = undefined;
    const Seen = struct { grids: usize = 0, full: usize = 0, culled: usize = 0, flipped: usize = 0, columns: usize = 0, rows: usize = 0, refused: usize = 0, own: usize = 0 };
    var seen: Seen = .{};
    const modes = std.enums.values(Mode);
    for (0..cases()) |n| {
        const mode = modes[n % modes.len];
        c_detail(([_]f32{ 1, 1, 2, 4, 3.5, 0, -1, 100, std.math.nan(f32) })[r.uintLessThan(usize, 9)]);
        c_setup(switch (r.uintLessThan(u8, 6)) {
            0 => 1,
            1 => 0.5,
            2 => 16,
            3 => 64,
            4 => r.float(f32) * 20,
            else => 4,
        });
        const size = makePatch(r, mode, &points);
        errdefer std.debug.print("case {d} ({s}, {d}x{d})\n", .{ n, @tagName(mode), size.w, size.h });
        var c = c_subdivide(1, cast(c_int, size.w), cast(c_int, size.h), &points);
        var z = c_subdivide(0, cast(c_int, size.w), cast(c_int, size.h), &points);
        try compareGrids(c, z);
        seen.grids += 1;
        if (c.width == curve.MAX_GRID_SIZE or c.height == curve.MAX_GRID_SIZE) seen.full += 1;
        if (c.width < size.w and c.height < size.h) seen.culled += 1;
        if (size.h < size.w and size.w <= c.height) seen.flipped += 1;

        // inserts, as stitching makes them, until one is refused
        for (0..r.uintAtMost(usize, 12)) |_| {
            const column = r.boolean();
            const along: c_int = if (column) c.width else c.height;
            const across_n: c_int = if (column) c.height else c.width;
            const at = r.intRangeLessThan(c_int, 1, along);
            const across = if (r.boolean()) (if (r.boolean()) 0 else across_n - 1) else r.intRangeLessThan(c_int, 0, across_n);
            const err = if (r.uintLessThan(u8, 8) == 0) wildFloat(r) else r.float(f32) * 2;
            var c2: ?*GridMesh = undefined;
            var z2: ?*GridMesh = undefined;
            if (r.uintLessThan(u8, 4) == 0) {
                const vert = r.intRangeLessThan(c_int, 0, c.width * c.height);
                c2 = c_insert_own(1, @intFromBool(column), c, at, across, vert, err);
                z2 = c_insert_own(0, @intFromBool(column), z, at, across, vert, err);
                seen.own += 1;
            } else {
                const p: [3]f32 = if (mode == .wild) .{ wildFloat(r), wildFloat(r), wildFloat(r) } else c.vertsSlice()[r.uintLessThan(usize, cast(usize, c.width * c.height))].xyz;
                c2 = c_insert(1, @intFromBool(column), c, at, across, &p, err);
                z2 = c_insert(0, @intFromBool(column), z, at, across, &p, err);
            }
            try testing.expectEqual(c2 == null, z2 == null);
            if (c2 == null) {
                seen.refused += 1;
                break;
            }
            c = c2.?;
            z = z2.?;
            try compareGrids(c, z);
            if (column) seen.columns += 1 else seen.rows += 1;
        }
        c_free(1, c);
        c_free(0, z);
    }
    try testing.expectEqual(@as(c_int, 0), c_blocks_out());
    try testing.expectEqual(@as(c_int, 0), c_guards_broken());
    std.debug.print("curve: {any}\n", .{seen});
    inline for (@typeInfo(Seen).@"struct".field_names) |name| try testing.expect(0 < @field(seen, name));
}
