//! Draws sv_antiWallhackView (src/server/view.zig): a box around each enemy, in
//! the colour of why the server sends them or doesn't, through walls; and how
//! often each reason was the one.  Only for a game hosted in this program, with
//! cheats: the boxes are the server's own, a client of another has none.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");

extern fn SV_HideViewCounts(kind: c_int, are: *c_int, were: *c_int) c_int;
extern fn SV_HideViewName(kind: c_int) ?[*:0]const u8;
extern fn SV_HideViewMark(num: c_int, at_time: c_int, mins: *[3]f32, maxs: *[3]f32) c_int;

/// The game's view of the world
const View = struct {
    from: [3]f32,
    axis: [3][3]f32,
    /// tangents of half its width and height
    half: [2]f32,
    /// its middle on the screen, and half its size there
    middle: [2]f32,
    size: [2]f32,

    /// Where a point is on the screen; null if it is behind
    fn at(v: *const View, p: [3]f32) ?[2]f32 {
        const d = [3]f32{ p[0] - v.from[0], p[1] - v.from[1], p[2] - v.from[2] };
        const ahead = dot(d, v.axis[0]);
        if (!(1 < ahead)) return null;
        return .{
            v.middle[0] - dot(d, v.axis[1]) / (ahead * v.half[0]) * v.size[0],
            v.middle[1] - dot(d, v.axis[2]) / (ahead * v.half[1]) * v.size[1],
        };
    }

    /// The screen's rectangle (left, top, right, bottom) around a box; null if
    /// some of it is behind, or all of it outside
    fn around(v: *const View, mins: [3]f32, maxs: [3]f32) ?[4]f32 {
        var r: ?[4]f32 = null;
        for (0..8) |corner| {
            var p = mins;
            for (&p, maxs, 0..) |*x, high, axis| if (corner >> @intCast(axis) & 1 != 0) {
                x.* = high;
            };
            const s = v.at(p) orelse return null;
            r = if (r) |q| .{ @min(q[0], s[0]), @min(q[1], s[1]), @max(q[2], s[0]), @max(q[3], s[1]) } else .{ s[0], s[1], s[0], s[1] };
        }
        const q = r.?;
        for (0..2) |i| if (q[i + 2] < v.middle[i] - v.size[i] or v.middle[i] + v.size[i] < q[i]) return null;
        return q;
    }
};

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

var view: ?View = null;

/// The game draws a scene
pub fn scene(fd: *const c.refdef_t) void {
    if (fd.rdflags & c.RDF_NOWORLDMODEL != 0) return; // a model in the HUD
    const size = [2]f32{ cast(f32, fd.width) * 0.5, cast(f32, fd.height) * 0.5 };
    view = .{
        .from = fd.vieworg,
        .axis = fd.viewaxis,
        .half = .{ @tan(std.math.degreesToRadians(fd.fov_x * 0.5)), @tan(std.math.degreesToRadians(fd.fov_y * 0.5)) },
        .middle = .{ cast(f32, fd.x) + size[0], cast(f32, fd.y) + size[1] },
        .size = size,
    };
}

/// of each kind, in the order of the server's Why
const colors = [_][3]f32{
    .{ 1, 1, 1 }, // sent to everyone
    .{ 1, 1, 1 }, // close by
    .{ 0.2, 1, 0.2 }, // in view
    .{ 0.2, 0.9, 1 }, // about to appear
    .{ 0.1, 0.6, 0.1 }, // just seen
    .{ 1, 0.9, 0.1 }, // footsteps
    .{ 1, 0.45, 0.05 }, // other sounds
    .{ 0.85, 0.85, 0.9 }, // hidden
    .{ 0.5, 0.5, 0.55 }, // elsewhere
};
const step = 5;
const sound = 6;
const hidden = 7;

/// Over the game's view
pub fn draw() void {
    if (c.clc.demoplaying != 0) return;
    var is: c_int = 0;
    var was: c_int = 0;
    const mode = SV_HideViewCounts(0, &is, &was);
    if (mode == 0) return;
    if (view) |*v| for (0..c.MAX_CLIENTS) |num| {
        var mins: [3]f32 = undefined;
        var maxs: [3]f32 = undefined;
        const kind = SV_HideViewMark(cast(c_int, num), c.cl.serverTime, &mins, &maxs);
        if (kind < 0 or colors.len <= kind) continue;
        const r = v.around(mins, maxs) orelse continue;
        frame(r, colors[cast(usize, kind)]);
    };
    table(mode);
    c.re.SetColor.?(null);
}

/// A thin frame with a dark edge
fn frame(r: [4]f32, rgb: [3]f32) void {
    const line = @max(@round(cast(f32, c.cls.glconfig.vidHeight) / 480), 1);
    outline(.{ r[0] - line, r[1] - line, r[2] + line, r[3] + line }, line * 3, .{ 0, 0, 0, 0.5 });
    outline(r, line, rgb ++ [1]f32{0.95});
}

fn outline(r: [4]f32, line: f32, color: [4]f32) void {
    c.re.SetColor.?(&color);
    fill(r[0], r[1], r[2] - r[0], line);
    fill(r[0], r[3] - line, r[2] - r[0], line);
    fill(r[0], r[1] + line, line, r[3] - r[1] - 2 * line);
    fill(r[2] - line, r[1] + line, line, r[3] - r[1] - 2 * line);
}

fn fill(x: f32, y: f32, w: f32, h: f32) void {
    if (w <= 0 or h <= 0) return;
    c.re.DrawStretchPic.?(x, y, w, h, 0, 0, 0, 0, c.cls.whiteShader);
}

fn table(mode: c_int) void {
    var are: [colors.len]c_int = @splat(0);
    var were: [colors.len]c_int = @splat(0);
    var all: c_int = 0;
    for (&are, &were, 0..) |*a, *w, i| {
        _ = SV_HideViewCounts(cast(c_int, i), a, w);
        all += w.*;
    }
    const height = @max(@round(cast(f32, c.cls.glconfig.vidHeight) / 45), 12);
    const x = height;
    var y = @round(cast(f32, c.cls.glconfig.vidHeight) * 0.38); // under the map
    var buf: [80]u8 = undefined;
    text(x, y, height, .{ 1, 1, 1 }, if (mode == 2) "enemies, now and so far" else "sv_antiWallhack is off: it would be");
    for (are, were, colors, 0..) |a, w, color, i| {
        if (w == 0) continue;
        y += height;
        const label = SV_HideViewName(cast(c_int, i)) orelse continue;
        text(x, y, height, color, std.fmt.bufPrint(&buf, "{d:>2} {d:>5.1}% {s}", .{ cast(u32, a), percent(w, all), label }) catch continue);
    }
    const loud = were[step] + were[sound];
    if (loud + were[hidden] == 0) return;
    y += height * 1.5;
    text(x, y, height, .{ 1, 1, 1 }, std.fmt.bufPrint(&buf, "behind walls: {d:.1}% sent for a sound", .{percent(loud, loud + were[hidden])}) catch return);
}

fn percent(part: c_int, all: c_int) f32 {
    return if (all == 0) 0 else 100 * cast(f32, part) / cast(f32, all);
}

fn text(x: f32, y: f32, height: f32, rgb: [3]f32, string: []const u8) void {
    const shadow = @max(@round(height / 16), 1);
    for ([_]f32{ shadow, 0 }, [_][4]f32{ .{ 0, 0, 0, 1 }, rgb ++ [1]f32{1} }) |off, color| {
        c.re.SetColor.?(&color);
        for (string, 0..) |char, i| {
            if (char == ' ') continue;
            const s = cast(f32, char & 15) / 16;
            const t = cast(f32, char >> 4) / 16;
            c.re.DrawStretchPic.?(x + off + cast(f32, i) * height * 0.5, y + off, height * 0.5, height, s, t, s + 0.0625, t + 0.0625, c.cls.charSetShader);
        }
    }
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

/// From the origin along +x, 90 degrees wide, on a screen of 800x400
const ahead_view: View = .{
    .from = .{ 0, 0, 0 },
    .axis = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    .half = .{ 1, 0.5 },
    .middle = .{ 400, 200 },
    .size = .{ 400, 200 },
};

test "where a point is on the screen" {
    const v = ahead_view;
    try testing.expectEqual([2]f32{ 400, 200 }, v.at(.{ 100, 0, 0 }).?);
    try testing.expectEqual([2]f32{ 0, 200 }, v.at(.{ 100, 100, 0 }).?); // +y is left
    try testing.expectEqual([2]f32{ 400, 0 }, v.at(.{ 100, 0, 50 }).?); // up
    try testing.expectEqual(null, v.at(.{ -100, 0, 0 }));
}

test "the rectangle around a box" {
    const v = ahead_view;
    // the near side, at 90, is the larger
    const r = v.around(.{ 90, -9, -9 }, .{ 110, 9, 9 }).?;
    for (r, [4]f32{ 360, 160, 440, 240 }) |a, b| try testing.expectApproxEqAbs(b, a, 0.01);
    try testing.expectEqual(null, v.around(.{ -10, -9, -9 }, .{ 110, 9, 9 })); // the viewer is in it
    try testing.expectEqual(null, v.around(.{ 90, 200, -9 }, .{ 110, 220, 9 })); // outside, to the left
    try testing.expect(v.around(.{ 90, 80, -9 }, .{ 110, 200, 9 }) != null); // partly
    try testing.expectEqual(null, v.around(.{ 90, -220, -9 }, .{ 110, -200, 9 })); // to the right
    try testing.expect(v.around(.{ 90, -200, -9 }, .{ 110, -80, 9 }) != null);
}
