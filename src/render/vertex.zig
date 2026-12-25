//! The vertexes the GPU gets, made from a draw's separate arrays.
const std = @import("std");

pub const Vertex = extern struct {
    pos: [3]f32,
    color: [4]u8,
    st0: [2]f32,
    st1: [2]f32,
};

/// Where a draw's vertexes come from: one every so many bytes
pub const Arrays = struct {
    xyz: [*]const u8,
    xyz_stride: usize,
    /// or one colour for all
    colors: ?[*]const [4]u8,
    color: [4]u8,
    /// not null: the vertex shader lights them by these (q3.slang).  They take
    /// the place of the colour, but for its alpha, and of the second texture's
    /// coordinates, of which there are none then
    normals: ?[*]const [4]f32 = null,
    /// null: 0, 0
    st: [2]?[*]const u8,
    st_stride: [2]usize,
};

const Four = @Vector(4, u32);
const Two = @Vector(2, u32);

inline fn pair(st: [*]const u8, stride: usize, i: usize) Two {
    const p: *align(1) const [2]u32 = @ptrCast(st + i * stride);
    return p.*;
}

/// Each vertex is written once, as a whole and in order, and none is read:
/// `out` may be memory that isn't cached (upload_list.zig)
pub fn fill(out: []Vertex, from: Arrays) void {
    if (from.normals) |normals| {
        if (from.st[0]) |st0| fillNormals(out, from, normals, true, st0) else fillNormals(out, from, normals, false, undefined);
        return;
    }
    // (what doesn't change from vertex to vertex is settled before the loop)
    if (from.colors) |colors| fillColored(out, from, true, colors) else fillColored(out, from, false, undefined);
}

inline fn fillColored(out: []Vertex, from: Arrays, comptime colored: bool, colors: [*]const [4]u8) void {
    if (from.st[0]) |st0| {
        if (from.st[1]) |st1| fillAll(out, from, colored, colors, true, st0, true, st1) else fillAll(out, from, colored, colors, true, st0, false, undefined);
    } else {
        if (from.st[1]) |st1| fillAll(out, from, colored, colors, false, undefined, true, st1) else fillAll(out, from, colored, colors, false, undefined, false, undefined);
    }
}

inline fn fillAll(out: []Vertex, from: Arrays, comptime colored: bool, colors: [*]const [4]u8, comptime has0: bool, st0: [*]const u8, comptime has1: bool, st1: [*]const u8) void {
    const xyz = from.xyz;
    const stride = from.xyz_stride;
    const one: u32 = @bitCast(from.color);
    const none: Two = @splat(0);
    for (out, 0..) |*v, i| {
        const p: *align(1) const [3]u32 = @ptrCast(xyz + i * stride);
        const color: u32 = if (colored) @bitCast(colors[i]) else one;
        const a = if (has0) pair(st0, from.st_stride[0], i) else none;
        const b = if (has1) pair(st1, from.st_stride[1], i) else none;
        const halves: *align(4) [2]Four = @ptrCast(v);
        halves[0] = .{ p[0], p[1], p[2], color };
        halves[1] = .{ a[0], a[1], b[0], b[1] };
    }
}

/// A normal's x and y as they are, and its z in 16 bits
inline fn fillNormals(out: []Vertex, from: Arrays, normals: [*]const [4]f32, comptime has0: bool, st0: [*]const u8) void {
    const xyz = from.xyz;
    const stride = from.xyz_stride;
    const none: Two = @splat(0);
    for (out, 0..) |*v, i| {
        const p: *align(1) const [3]u32 = @ptrCast(xyz + i * stride);
        const n: [2]Two = @bitCast(normals[i]);
        const a = if (has0) pair(st0, from.st_stride[0], i) else none;
        const halves: *align(4) [2]Four = @ptrCast(v);
        halves[0] = .{ p[0], p[1], p[2], normalZ(normals[i][2]) };
        halves[1] = .{ a[0], a[1], n[0][0], n[0][1] };
    }
}

const normal_z_scale = 16383.0;
const normal_z_middle = 32768.0;

/// As the colour: the low byte red, the high one green; and no transparency
inline fn normalZ(z: f32) u32 {
    // (nearly 1 long, but not all that a map has must be)
    const whole: u32 = @intFromFloat(@max(@min(z, 2), -2) * normal_z_scale + (normal_z_middle + 0.5));
    return std.mem.nativeToLittle(u32, 0xff000000 | whole);
}

comptime {
    std.debug.assert(@sizeOf(Vertex) == 2 * @sizeOf(Four));
}

test "every vertex gets what its arrays have" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    var data: [6][64 * 8]u32 = undefined;
    for (0..400) |_| {
        // (any bits: also those of NaNs)
        for (&data) |*d| for (d) |*x| {
            x.* = r.int(u32);
        };
        const n = r.uintAtMost(usize, 60);
        const xyz_stride: usize = ([_]usize{ 12, 16, 20 })[r.uintLessThan(usize, 3)];
        const strides = [2]usize{ ([_]usize{ 0, 8, 16 })[r.uintLessThan(usize, 3)], ([_]usize{ 0, 8, 16 })[r.uintLessThan(usize, 3)] };
        const from: Arrays = .{
            .xyz = @ptrCast(&data[0]),
            .xyz_stride = xyz_stride,
            .colors = if (r.boolean()) @ptrCast(&data[1]) else null,
            .color = @bitCast(r.int(u32)),
            .st = .{ if (r.boolean()) @ptrCast(&data[2]) else null, if (r.boolean()) @ptrCast(&data[3]) else null },
            .st_stride = strides,
        };
        var out: [64]Vertex = undefined;
        const all: *[64][8]u32 = @ptrCast(&out);
        const guard: [8]u32 = @splat(0x5A5A5A5A);
        all[n] = guard;
        fill(out[0..n], from);
        for (all[0..n], 0..) |got, i| {
            const color: u32 = if (from.colors) |cols| @bitCast(cols[i]) else @bitCast(from.color);
            try std.testing.expectEqualSlices(u32, data[0][i * xyz_stride / 4 ..][0..3], got[0..3]);
            try std.testing.expectEqual(color, got[3]);
            for (0..2) |k| {
                const want: [2]u32 = if (from.st[k] != null) data[2 + k][i * strides[k] / 4 ..][0..2].* else .{ 0, 0 };
                try std.testing.expectEqualSlices(u32, &want, got[4 + 2 * k ..][0..2]);
            }
        }
        try std.testing.expectEqual(guard, all[n]);
    }
}

test "a normal takes the place of the colour and of the second coordinates" {
    var random = std.Random.DefaultPrng.init(4);
    const r = random.random();
    var normals: [64][4]f32 = undefined;
    var xyz: [64][4]f32 = undefined;
    var st: [64][2]f32 = undefined;
    for (0..200) |round| {
        for (&normals, &xyz, &st) |*n, *p, *s| {
            for (n) |*x| x.* = r.float(f32) * 2.02 - 1.01;
            for (p) |*x| x.* = r.float(f32) * 999;
            for (s) |*x| x.* = r.float(f32) * 9;
        }
        normals[3][2] = 1;
        normals[4][2] = -1;
        normals[5][2] = 77; // isn't one, but nothing breaks
        normals[6][2] = std.math.nan(f32);
        var out: [64]Vertex = undefined;
        const n = 10 + r.uintAtMost(usize, 50);
        const guard: Vertex = .{ .pos = .{ 1, 2, 3 }, .color = .{ 4, 5, 6, 7 }, .st0 = .{ 8, 9 }, .st1 = .{ 10, 11 } };
        out[n] = guard;
        const has0 = round % 3 != 0;
        fill(out[0..n], .{
            .xyz = @ptrCast(&xyz),
            .xyz_stride = 16,
            .colors = null,
            .color = .{ 1, 2, 3, 4 },
            .normals = &normals,
            .st = .{ if (has0) @ptrCast(&st) else null, null },
            .st_stride = .{ 8, 0 },
        });
        for (out[0..n], 0..) |v, i| {
            try std.testing.expectEqual(xyz[i][0..3].*, v.pos);
            try std.testing.expectEqual(if (has0) st[i] else [2]f32{ 0, 0 }, v.st0);
            try std.testing.expectEqual(normals[i][0..2].*, v.st1);
            try std.testing.expectEqual(255, v.color[3]);
            if (i == 5 or i == 6) continue;
            // as in q3.slang
            const z = (@as(f32, @floatFromInt(v.color[0])) + @as(f32, @floatFromInt(v.color[1])) * 256 - normal_z_middle) / normal_z_scale;
            try std.testing.expectApproxEqAbs(normals[i][2], z, 0.00004);
        }
        try std.testing.expectEqual(guard, out[n]);
    }
}
