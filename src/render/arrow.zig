//! An arrow by the screen's border that points to a side: where a hit came from
//! (src/client/hints.zig).  Sides are the screen's own, as in glow.zig: straight
//! left is the middle of the left border, and between the left and the top is
//! towards the corner, however wide the screen is.  A triangle whose edges fade over a
//! pixel: three solid points half a pixel inside of its corners, and three
//! clear ones as far outside.
const std = @import("std");

/// of the screen's height: from tip to base, along the base, and from the
/// border to its middle, which is past the score at the top
const length = 0.07;
const width = 0.085;
const inset = 0.15;

pub const most_points = 6;
pub const Point = struct { at: [2]f32, alpha: f32 };

/// The triangles, facing as a picture's do
pub const corners = [_]u32{
    0, 1, 2,
    0, 3, 4,
    4, 1, 0,
    1, 4, 5,
    5, 2, 1,
    2, 5, 3,
    3, 0, 2,
};

/// Its middle, for `toward` (a unit vector, right and down): on an oval, as the
/// game has the map, the health and the players in the corners
fn middle(toward: [2]f32, size: [2]f32) [2]f32 {
    var p: [2]f32 = undefined;
    for (&p, toward, size) |*to, x, whole| to.* = whole * 0.5 + x * (whole * 0.5 - inset * size[1]);
    return p;
}

pub fn points(toward: [2]f32, size: [2]f32) [most_points]Point {
    const at = middle(toward, size);
    const ahead = length * 0.5 * size[1];
    const aside = width * 0.5 * size[1];
    var tips: [3][2]f32 = undefined;
    // the tip, and the base's ends as a clock goes
    for (&tips, [3][2]f32{ .{ ahead, 0 }, .{ -ahead, aside }, .{ -ahead, -aside } }) |*p, d| p.* = .{
        at[0] + toward[0] * d[0] - toward[1] * d[1],
        at[1] + toward[1] * d[0] + toward[0] * d[1],
    };
    var out: [most_points]Point = undefined;
    for (0..3) |i| {
        // outwards from the edges before and after the corner
        const a = outwards(tips[(i + 2) % 3], tips[i]);
        const b = outwards(tips[i], tips[(i + 1) % 3]);
        const k = 0.5 / (1 + a[0] * b[0] + a[1] * b[1]);
        const d = [2]f32{ (a[0] + b[0]) * k, (a[1] + b[1]) * k };
        out[i] = .{ .at = .{ tips[i][0] - d[0], tips[i][1] - d[1] }, .alpha = 1 };
        out[i + 3] = .{ .at = .{ tips[i][0] + d[0], tips[i][1] + d[1] }, .alpha = 0 };
    }
    return out;
}

fn outwards(from: [2]f32, to: [2]f32) [2]f32 {
    const d = [2]f32{ to[0] - from[0], to[1] - from[1] };
    const long = @sqrt(d[0] * d[0] + d[1] * d[1]);
    return .{ d[1] / long, -d[0] / long };
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;
const wide = [2]f32{ 3440, 1440 };

fn cross(a: [2]f32, b: [2]f32, p: [2]f32) f32 {
    return (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]);
}

test "by the middle of a side, or towards the corner, and pointing there" {
    for ([_]struct { [2]f32, [2]f32 }{
        .{ .{ 0, -1 }, .{ 1720, 0 } },
        .{ .{ 1, 0 }, .{ 3440, 720 } },
        .{ .{ 0, 1 }, .{ 1720, 1440 } },
        .{ .{ -1, 0 }, .{ 0, 720 } },
        .{ .{ -std.math.sqrt1_2, -std.math.sqrt1_2 }, .{ 656, 364 } },
    }) |case| {
        const toward, const place = case;
        const p = points(toward, wide);
        const at = middle(toward, wide);
        try testing.expect(@abs(at[0] - place[0]) < 220 and @abs(at[1] - place[1]) < 220);
        // the tip is the farthest that way, and the base is square to it
        const along = struct {
            fn f(t: [2]f32, q: [2]f32) f32 {
                return t[0] * q[0] + t[1] * q[1];
            }
        }.f;
        try testing.expect(along(toward, p[1].at) + 80 < along(toward, p[0].at));
        try testing.expectApproxEqAbs(along(toward, p[1].at), along(toward, p[2].at), 0.01);
    }
}

test "on the screen, facing one way, solid inside and clear at its edge" {
    for ([_][2]f32{ wide, .{ 640, 480 }, .{ 480, 640 } }) |size| for (0..48) |i| {
        const angle = cast(f32, i) * 0.131;
        const p = points(.{ @cos(angle), @sin(angle) }, size);
        for (p, 0..) |q, n| {
            for (q.at, size) |x, whole| try testing.expect(0 <= x and x <= whole);
            try testing.expectEqual(@as(f32, if (n < 3) 1 else 0), q.alpha);
        }
        var n: usize = 0;
        while (n < corners.len) : (n += 3) {
            try testing.expect(0 < cross(p[corners[n]].at, p[corners[n + 1]].at, p[corners[n + 2]].at));
        }
        // the edge fades over a pixel
        for (0..3) |a| {
            const b = (a + 1) % 3;
            const long = std.math.hypot(p[a + 3].at[0] - p[b + 3].at[0], p[a + 3].at[1] - p[b + 3].at[1]);
            try testing.expectApproxEqAbs(1, @abs(cross(p[a + 3].at, p[b + 3].at, p[a].at)) / long, 0.01);
        }
    };
}

const cast = @import("cast").cast;
