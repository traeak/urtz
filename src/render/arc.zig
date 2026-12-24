//! An arc on the screen, thinner to its ends, whose edges are smooth: the hints
//! over the game's view (src/client/hints.zig).  A strip of columns from one
//! end to the other, each of four points from the inside out; the outer ones
//! are clear, and half a pixel past the edge, so that the edge fades over a
//! pixel.
const std = @import("std");
const cast = @import("cast").cast;

pub const Arc = struct {
    /// the circle's middle, in pixels
    center: [2]f32,
    /// from there to the middle of the arc: a unit vector
    toward: [2]f32,
    /// half its angle
    half: f32,
    /// its radii at its middle, in pixels
    inner: f32,
    outer: f32,
};

pub const rings = 4;
const most_parts = 32;
pub const most_columns = most_parts + 3;
pub const most_points = most_columns * rings;
pub const most_indexes = (most_columns - 1) * (rings - 1) * 6;
/// how much thinner the ends are
const taper = 0.8;

pub const Point = struct { at: [2]f32, alpha: f32 };

pub fn columns(arc: Arc) usize {
    const length = 2 * arc.half * arc.outer;
    if (!(0 < length)) return 0;
    return cast(usize, std.math.clamp(@ceil(length / 6), 2, most_parts)) + 3;
}

pub fn point(arc: Arc, column: usize, ring: usize) Point {
    // the first and the last column are the ends' clear ones
    const last = columns(arc) - 1;
    const edge = @min(0.5 / arc.outer, arc.half * 0.5);
    const solid = arc.half - edge;
    const angle = if (column == 0)
        -arc.half - edge
    else if (column == last)
        arc.half + edge
    else
        -solid + 2 * solid * cast(f32, column - 1) / cast(f32, last - 2);

    const from_middle = @min(@abs(angle) / arc.half, 1);
    const thick = (arc.outer - arc.inner) * (1 - taper * from_middle * from_middle);
    // (one thinner than a pixel is fainter instead)
    const fade = @min(thick, 1) * 0.5;
    const r = switch (ring) {
        0 => arc.inner - 0.5,
        1 => arc.inner + fade,
        2 => arc.inner + thick - fade,
        else => arc.inner + thick + 0.5,
    };
    const clear = ring == 0 or ring == rings - 1 or column == 0 or column == last;
    const x = @cos(angle) * r;
    const y = @sin(angle) * r;
    return .{
        .at = .{ arc.center[0] + arc.toward[0] * x - arc.toward[1] * y, arc.center[1] + arc.toward[1] * x + arc.toward[0] * y },
        .alpha = if (clear) 0 else @min(thick, 1),
    };
}

/// The two triangles between a column and the next, and a ring and the next,
/// facing as a picture's do
pub fn corners(column: usize, ring: usize) [6]u32 {
    const a = cast(u32, column * rings + ring);
    const next = a + rings;
    return .{ a, a + 1, next + 1, next + 1, next, a };
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

fn example(toward: f32, half: f32, inner: f32, outer: f32) Arc {
    return .{ .center = .{ 100, 100 }, .toward = .{ @cos(toward), @sin(toward) }, .half = half, .inner = inner, .outer = outer };
}

fn cross(a: [2]f32, b: [2]f32, p: [2]f32) f32 {
    return (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]);
}

/// How much of the color the pixel whose middle is p gets
fn cover(arc: Arc, p: [2]f32) f32 {
    var sum: f32 = 0;
    for (0..columns(arc) - 1) |column| for (0..rings - 1) |ring| {
        const six = corners(column, ring);
        for ([_][3]u32{ six[0..3].*, six[3..6].* }) |tri| {
            var v: [3]Point = undefined;
            for (&v, tri) |*x, i| x.* = point(arc, i / rings, i % rings);
            const area = cross(v[0].at, v[1].at, v[2].at);
            if (@abs(area) < 1e-6) continue;
            var inside = true;
            var alpha: f32 = 0;
            for (0..3) |i| {
                const w = cross(v[(i + 1) % 3].at, v[(i + 2) % 3].at, p) / area;
                // (what lies on an edge is one triangle's)
                if (w < 0 or (w == 0 and i == 0)) inside = false;
                alpha += w * v[i].alpha;
            }
            if (inside) sum += alpha;
        }
    };
    return sum;
}

test "every triangle faces as a picture's does, on any side" {
    // a picture's first: 3, 0, 2 of its corners
    try testing.expect(0 < cross(.{ 0, 1 }, .{ 0, 0 }, .{ 1, 1 }));
    for (0..16) |i| for ([_][3]f32{ .{ 0.4, 237, 266 }, .{ 0.19, 111, 116 }, .{ 0.03, 106, 110 }, .{ 0.1, 50, 50.5 } }) |shape| {
        const arc = example(cast(f32, i) * 0.4, shape[0], shape[1], shape[2]);
        try testing.expect(columns(arc) <= most_columns);
        for (0..columns(arc) - 1) |column| for (0..rings - 1) |ring| {
            const six = corners(column, ring);
            for ([_][3]u32{ six[0..3].*, six[3..6].* }) |tri| {
                var v: [3][2]f32 = undefined;
                for (&v, tri) |*x, n| x.* = point(arc, n / rings, n % rings).at;
                try testing.expect(-0.01 < cross(v[0], v[1], v[2]));
            }
        };
    };
}

test "solid inside, clear outside, and in between over a pixel" {
    for ([_]f32{ 0.3, 1.9, 4 }) |toward| {
        const arc = example(toward, 0.4, 60, 70);
        const along = struct {
            fn f(a: Arc, r: f32) [2]f32 {
                // (a little aside: the middle is where two columns meet)
                const x, const y = .{ a.toward[0] - 0.011 * a.toward[1], a.toward[1] + 0.011 * a.toward[0] };
                return .{ a.center[0] + x * r, a.center[1] + y * r };
            }
        }.f;
        for ([_]f32{ 61.2, 65, 68.8 }) |r| try testing.expectApproxEqAbs(@as(f32, 1), cover(arc, along(arc, r)), 0.02);
        for ([_]f32{ 0, 58.5, 71.5, 90, -65 }) |r| try testing.expectApproxEqAbs(@as(f32, 0), cover(arc, along(arc, r)), 0.02);
        // half at the edge itself, on both sides
        for ([_]f32{ 60, 70 }) |r| try testing.expectApproxEqAbs(@as(f32, 0.5), cover(arc, along(arc, r)), 0.1);
        // nowhere is a pixel painted twice
        for (0..200) |y| for (0..200) |x| {
            const got = cover(arc, .{ cast(f32, x) + 0.513, cast(f32, y) + 0.487 });
            try testing.expect(got <= 1.02);
        };
    }
}

test "one thinner than a pixel is faint, not gone" {
    const arc = example(0, 0.4, 60, 60.4);
    try testing.expectApproxEqAbs(@as(f32, 0.4), point(arc, columns(arc) / 2, 1).alpha, 0.02);
}

test "nothing of no width" {
    try testing.expectEqual(0, columns(example(0, 0, 60, 70)));
    try testing.expectEqual(0, columns(example(0, std.math.nan(f32), 60, 70)));
}
