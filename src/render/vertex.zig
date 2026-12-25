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
