//! r_supersample: the scene is drawn with more pixels than the window has and
//! averaged down when it is shown or read, or the views of the world with fewer
//! and enlarged.  The renderer and the game count in the window's pixels; this
//! is where those are in what is drawn.
const std = @import("std");
const cast = @import("cast").cast;

pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

pub const Size = struct {
    win: [2]u32,
    scene: [2]u32,

    /// `factor`: the scene's pixels for one of the window, in each
    /// direction: up to 2, as averaging down reads two by two pixels, and from
    /// a quarter on.  No side gets longer than `longest`.
    pub fn of(w: u32, h: u32, factor: f32, longest: u32) Size {
        const win = [2]u32{ @max(w, 1), @max(h, 1) };
        const most = cast(f32, longest) / cast(f32, @max(win[0], win[1]));
        const f = if (1 < factor) @max(@min(factor, 2, most), 1) else if (0 < factor) @max(factor, 0.25) else 1;
        return .{ .win = win, .scene = .{
            @max(cast(u32, @round(cast(f32, win[0]) * f)), 1),
            @max(cast(u32, @round(cast(f32, win[1]) * f)), 1),
        } };
    }

    /// Whether there are fewer pixels than the window has
    pub fn smaller(s: Size) bool {
        return s.scene[0] < s.win[0] or s.scene[1] < s.win[1];
    }

    /// The size of what the effects work with, such as depths: more pixels
    /// than the window's wouldn't be seen, and more than the scene's aren't there
    pub fn mask(s: Size) [2]u32 {
        return .{ @min(s.win[0], s.scene[0]), @min(s.win[1], s.scene[1]) };
    }

    /// A rectangle of the window as GL counts, in a mask, from the top left
    pub fn maskRect(s: Size, r: Rect) Rect {
        return (Size{ .win = s.win, .scene = s.mask() }).rect(r);
    }

    pub fn same(s: Size) bool {
        return s.win[0] == s.scene[0] and s.win[1] == s.scene[1];
    }

    /// Where an edge is in the scene.  Edges are rounded, not widths, so that
    /// rectangles side by side in the window are so in the scene.
    fn edge(s: Size, axis: u1, at: i32) i32 {
        const win: i64 = s.win[axis];
        return cast(i32, @divFloor(2 * @as(i64, at) * s.scene[axis] + win, 2 * win));
    }

    /// A rectangle of the window as GL counts, from the bottom left, in the
    /// scene, from the top left
    pub fn rect(s: Size, r: Rect) Rect {
        const top = cast(i32, s.win[1]) - (r.y + r.h);
        const x0 = s.edge(0, r.x);
        const y0 = s.edge(1, top);
        return .{ .x = x0, .y = y0, .w = s.edge(0, r.x + r.w) - x0, .h = s.edge(1, top + r.h) - y0 };
    }

    /// The scene's pixel at the middle of one of the window, which GL counts
    /// from the bottom left; null when outside
    pub fn pixel(s: Size, x: i32, y: i32) ?[2]i32 {
        const w = cast(i32, s.win[0]);
        const h = cast(i32, s.win[1]);
        if (x < 0 or y < 0 or w <= x or h <= y) return null;
        return .{ s.middle(0, x), s.middle(1, h - 1 - y) };
    }

    fn middle(s: Size, axis: u1, at: i32) i32 {
        return cast(i32, @divFloor((2 * @as(i64, at) + 1) * s.scene[axis], 2 * @as(i64, s.win[axis])));
    }
};

const expectEqual = std.testing.expectEqual;

test "the scene's size" {
    const size = struct {
        fn f(w: u32, h: u32, factor: f32) [2]u32 {
            return Size.of(w, h, factor, 16384).scene;
        }
    }.f;
    try expectEqual([2]u32{ 3440, 1440 }, size(3440, 1440, 1));
    try expectEqual([2]u32{ 5160, 2160 }, size(3440, 1440, 1.5));
    try expectEqual([2]u32{ 6880, 2880 }, size(3440, 1440, 2));
    try expectEqual([2]u32{ 1025, 578 }, size(683, 385, 1.5)); // 1024.5 and 577.5 rounded
    // out of range, and what isn't a number
    for ([_]f32{ 0, -3, std.math.nan(f32), -std.math.inf(f32) }) |f| try expectEqual([2]u32{ 800, 600 }, size(800, 600, f));
    // smaller
    try expectEqual([2]u32{ 1720, 720 }, size(3440, 1440, 0.5));
    try expectEqual([2]u32{ 2305, 965 }, size(3440, 1440, 0.67)); // 2304.8 and 964.8
    try expectEqual([2]u32{ 200, 150 }, size(800, 600, 0.01));
    try expectEqual([2]u32{ 1, 1 }, size(1, 1, 0.25));
    for ([_]f32{ 2.5, 100, std.math.inf(f32) }) |f| try expectEqual([2]u32{ 1600, 1200 }, size(800, 600, f));
    // no longer than what the device can have, and never smaller than the window
    try expectEqual([2]u32{ 16384, 8192 }, size(10240, 5120, 2));
    try expectEqual([2]u32{ 20000, 100 }, size(20000, 100, 2));
    try expectEqual([2]u32{ 1, 1 }, size(0, 0, 1));
}

test "without supersampling, nothing but the direction of the rows changes" {
    const s = Size.of(800, 600, 1, 16384);
    try std.testing.expect(s.same());
    try std.testing.expect(!Size.of(800, 600, 1.5, 16384).same());
    try std.testing.expect(!Size.of(1, 3, 1.2, 16384).same()); // 1 x 4
    try std.testing.expect(!Size.of(3, 1, 1.2, 16384).same());
    try expectEqual(Rect{ .x = 10, .y = 540, .w = 30, .h = 40 }, s.rect(.{ .x = 10, .y = 20, .w = 30, .h = 40 }));
    try expectEqual(Rect{ .x = -5, .y = -7, .w = 900, .h = 700 }, s.rect(.{ .x = -5, .y = -93, .w = 900, .h = 700 }));
    try expectEqual([2]i32{ 3, 599 }, s.pixel(3, 0).?);
    try expectEqual([2]i32{ 799, 0 }, s.pixel(799, 599).?);
}

test "what the effects work with" {
    const bigger = Size.of(800, 600, 1.5, 16384);
    const small = Size.of(800, 600, 0.5, 16384);
    try std.testing.expect(!bigger.smaller() and small.smaller() and !Size.of(800, 600, 1, 16384).smaller());
    try expectEqual([2]u32{ 800, 600 }, bigger.mask());
    try expectEqual([2]u32{ 400, 300 }, small.mask());
    const r: Rect = .{ .x = 10, .y = 20, .w = 30, .h = 40 };
    try expectEqual(Rect{ .x = 10, .y = 540, .w = 30, .h = 40 }, bigger.maskRect(r));
    try expectEqual(Rect{ .x = 5, .y = 270, .w = 15, .h = 20 }, small.maskRect(r));
    try expectEqual(small.rect(r), small.maskRect(r));
}

test "rectangles and pixels, at random sizes" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..20000) |_| {
        const w = r.intRangeAtMost(u32, 1, 4000);
        const h = r.intRangeAtMost(u32, 1, 3000);
        const s = Size.of(w, h, 0.25 + 1.75 * r.float(f32), 16384);
        const iw = cast(i32, w);
        const ih = cast(i32, h);
        // the whole window is the whole scene
        try expectEqual(Rect{ .x = 0, .y = 0, .w = cast(i32, s.scene[0]), .h = cast(i32, s.scene[1]) }, s.rect(.{ .x = 0, .y = 0, .w = iw, .h = ih }));
        // two halves meet, and none is off by more than half a pixel
        const x = r.intRangeAtMost(i32, 0, iw);
        const y = r.intRangeAtMost(i32, 0, ih);
        const a = s.rect(.{ .x = 0, .y = 0, .w = x, .h = y });
        const b = s.rect(.{ .x = x, .y = y, .w = iw - x, .h = ih - y });
        try expectEqual(a.x + a.w, b.x);
        try expectEqual(b.y + b.h, a.y);
        try expectEqual(cast(i32, s.scene[0]), b.x + b.w);
        try expectEqual(0, b.y);
        try expectEqual(cast(i32, s.scene[1]), a.y + a.h);
        const fx = cast(f64, s.scene[0]) / cast(f64, w);
        const fy = cast(f64, s.scene[1]) / cast(f64, h);
        try std.testing.expect(@abs(cast(f64, b.x) - cast(f64, x) * fx) <= 0.5001);
        try std.testing.expect(@abs(cast(f64, a.y) - cast(f64, ih - y) * fy) <= 0.5001);
        // a pixel's place is inside of it
        const px = r.intRangeLessThan(i32, 0, iw);
        const py = r.intRangeLessThan(i32, 0, ih);
        const p = s.pixel(px, py).?;
        const mx = (cast(f64, px) + 0.5) * fx;
        const my = (cast(f64, ih - 1 - py) + 0.5) * fy;
        try std.testing.expect(cast(f64, p[0]) <= mx + 0.001 and mx - 0.001 <= cast(f64, p[0] + 1));
        try std.testing.expect(cast(f64, p[1]) <= my + 0.001 and my - 0.001 <= cast(f64, p[1] + 1));
        for ([_][2]i32{ .{ -1, 0 }, .{ 0, -1 }, .{ iw, 0 }, .{ 0, ih } }) |o| try expectEqual(null, s.pixel(o[0], o[1]));
    }
}
