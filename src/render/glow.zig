//! A glow along the screen's border, on one side: where a hit came from
//! (src/client/hints.zig).  A frame of columns around the border, each of a few
//! points from the border inwards, fading that way and away from the side.
//! Sides are the screen's own: straight left is the whole left border, and
//! between the left and the top is the corner, however wide the screen is.
const std = @import("std");
const cast = @import("cast").cast;

/// how far in it reaches, of the screen's height
pub const depth = 0.17;
const per_side = 14;
pub const columns = 4 * per_side + 1;
/// how bright each ring is, and how far in
const fades = [_][2]f32{ .{ 1, 0 }, .{ 0.62, 0.2 }, .{ 0.3, 0.45 }, .{ 0.09, 0.72 }, .{ 0, 1 } };
pub const rings: comptime_int = fades.len;
pub const most_points = columns * rings;
pub const most_indexes = (columns - 1) * (rings - 1) * 6;

pub const Point = struct { at: [2]f32, alpha: f32 };

/// Around the border from the top left, as a clock goes: -1 to 1 each way
fn border(column: usize) [2]f32 {
    const along = 2 * cast(f32, column % per_side) / per_side - 1;
    return switch (column / per_side % 4) {
        0 => .{ along, -1 },
        1 => .{ 1, along },
        2 => .{ -along, 1 },
        else => .{ -1, -along },
    };
}

/// How bright the glow for `toward` (a unit vector, right and down) is there
fn bright(toward: [2]f32, at: [2]f32) f32 {
    const near = (at[0] * toward[0] + at[1] * toward[1]) / @sqrt(at[0] * at[0] + at[1] * at[1]);
    const x = std.math.clamp((near - 0.4) / 0.6, 0, 1);
    return x * x * (3 - 2 * x);
}

pub fn point(toward: [2]f32, size: [2]f32, column: usize, ring: usize) Point {
    const at = border(column);
    const alpha, const in = fades[ring];
    var p: [2]f32 = undefined;
    for (&p, at, size) |*to, x, whole| to.* = whole * 0.5 + x * (whole * 0.5 - in * depth * size[1]);
    return .{ .at = p, .alpha = alpha * bright(toward, at) };
}

/// Whether there is anything to see between a column and the next
pub fn seen(toward: [2]f32, column: usize) bool {
    return 0 < bright(toward, border(column)) or 0 < bright(toward, border(column + 1));
}

/// The two triangles between a column and the next, and a ring and the next,
/// facing as a picture's do
pub fn corners(column: usize, ring: usize) [6]u32 {
    const a = cast(u32, column * rings + ring);
    const next = a + rings;
    return .{ a, next, next + 1, next + 1, a + 1, a };
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;
const wide = [2]f32{ 3440, 1440 };

/// The alpha of the frame's outermost ring closest to a place on the border
fn alphaNear(toward: [2]f32, place: [2]f32) f32 {
    var best: f32 = 1e9;
    var alpha: f32 = 0;
    for (0..columns) |column| {
        const p = point(toward, wide, column, 0);
        const d = @abs(p.at[0] - place[0]) + @abs(p.at[1] - place[1]);
        if (d < best) {
            best = d;
            alpha = p.alpha;
        }
    }
    return alpha;
}

test "a side's border glows, and the others don't" {
    const middles = [4][2]f32{ .{ 1720, 0 }, .{ 3440, 720 }, .{ 1720, 1440 }, .{ 0, 720 } };
    for ([4][2]f32{ .{ 0, -1 }, .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 } }, 0..) |toward, side| for (middles, 0..) |place, i| {
        try testing.expectApproxEqAbs(@as(f32, if (i == side) 1 else 0), alphaNear(toward, place), 0.001);
    };
    // from ahead on the left: the corner most, both its sides some
    const slant = [2]f32{ -std.math.sqrt1_2, -std.math.sqrt1_2 };
    try testing.expect(0.99 < alphaNear(slant, .{ 0, 0 }));
    try testing.expectApproxEqAbs(alphaNear(slant, middles[0]), alphaNear(slant, middles[3]), 0.001);
    try testing.expect(0.1 < alphaNear(slant, middles[0]) and alphaNear(slant, middles[0]) < 0.9);
    try testing.expectEqual(0, alphaNear(slant, .{ 3440, 1440 }));
}

test "the frame is closed, on the screen, clear inside, and faces one way" {
    for ([_][2]f32{ wide, .{ 640, 480 } }) |size| for (0..24) |i| {
        const angle = cast(f32, i) * 0.27;
        const toward = [2]f32{ @cos(angle), @sin(angle) };
        for (0..rings) |ring| {
            const a, const b = .{ point(toward, size, 0, ring), point(toward, size, columns - 1, ring) };
            try testing.expectEqual(a, b);
        }
        for (0..columns) |column| {
            for (0..rings) |ring| {
                const p = point(toward, size, column, ring);
                for (p.at, size) |x, whole| try testing.expect(-0.01 <= x and x <= whole + 0.01);
                try testing.expect(0 <= p.alpha and p.alpha <= 1);
            }
            try testing.expectEqual(0, point(toward, size, column, rings - 1).alpha);
        }
        for (0..columns - 1) |column| for (0..rings - 1) |ring| {
            const six = corners(column, ring);
            for ([_][3]u32{ six[0..3].*, six[3..6].* }) |tri| {
                var v: [3]Point = undefined;
                for (&v, tri) |*x, n| x.* = point(toward, size, n / rings, n % rings);
                const area = (v[1].at[0] - v[0].at[0]) * (v[2].at[1] - v[0].at[1]) - (v[1].at[1] - v[0].at[1]) * (v[2].at[0] - v[0].at[0]);
                try testing.expect(0 < area);
                // nothing that glows is left out
                if (!seen(toward, column)) for (v) |x| try testing.expectEqual(0, x.alpha);
            }
        };
    };
}
