//! How the light of r_sunShafts comes and goes: not at once with the last bit of
//! sky that goes behind a roof, or with a sun that leaves the view.  The light
//! that was shown is kept, turned with the view and drawn closer to what it
//! should be with each frame (shafts_ease.slang).
const std = @import("std");
const cast = @import("cast").cast;

pub const Camera = struct {
    /// ahead, left and up
    axis: [3][3]f32,
    origin: [3]f32,
    /// milliseconds, the game's
    time: i32,
    /// the part of the window, and how far right and up it goes, one ahead
    view: [4]i32,
    slope: [2]f32,
};

/// What was shown last
pub const Shown = struct {
    camera: Camera,
    /// milliseconds since light last came in; none is left after `gone`
    dark: i32,
};

pub const Step = struct {
    /// how much of the way to go if there is to be more light, or less
    up: f32 = 1,
    down: f32 = 1,
    /// what was shown counts, seen through this: from right, up and ahead now
    /// to what they were
    old: bool = false,
    turn: [3][3]f32 = @splat(@splat(0)),
    slope: [2]f32 = .{ 1, 1 },
};

/// Milliseconds in which about two thirds of a change is made.  Light that
/// goes is slower: that is what catches the eye.
const rise = 100;
const fall = 200;
/// after which less than one step of 255 is left
pub const gone = 7 * fall;

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// Right, up and ahead
fn basis(axis: *const [3][3]f32) [3][3]f32 {
    return .{ .{ -axis[1][0], -axis[1][1], -axis[1][2] }, axis[2], axis[0] };
}

fn share(ms: i32, of: f32) f32 {
    return 1 - @exp(-cast(f32, ms) / of);
}

/// Nobody gets this far by walking or falling: somewhere else, or someone else
fn jumped(from: *const Camera, to: *const Camera, ms: i32) bool {
    var d: [3]f32 = undefined;
    for (&d, from.origin, to.origin) |*x, a, b| x.* = b - a;
    const most = 64 + 2 * cast(f32, ms);
    return !(dot(d, d) <= most * most);
}

/// What to do in this frame and what to remember; `lit`: some light comes in.
/// No step if there is nothing to draw.
pub fn next(last: ?Shown, camera: Camera, lit: bool) struct { ?Step, Shown } {
    const now: Shown = .{ .camera = camera, .dark = if (lit) 0 else gone };
    const all: ?Step = if (lit) .{} else null;
    const was = last orelse return .{ all, now };
    const passed = camera.time -% was.camera.time;
    // (the game's clock may go back a little)
    if (passed < -100 or 500 < passed) return .{ all, now };
    const ms = @max(passed, 0);
    if (!std.mem.eql(i32, &was.camera.view, &camera.view) or jumped(&was.camera, &camera, ms)) return .{ all, now };

    const dark: i32 = if (lit) 0 else @min(was.dark + ms, gone);
    if (dark == gone) return .{ null, now };
    var step: Step = .{ .up = share(ms, rise), .down = share(ms, fall) };
    if (was.dark < gone) {
        step.old = true;
        step.slope = was.camera.slope;
        for (&step.turn, basis(&was.camera.axis)) |*row, to| {
            for (row, basis(&camera.axis)) |*x, from| x.* = dot(to, from);
        }
    }
    return .{ step, .{ .camera = camera, .dark = dark } };
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;
const forward = [3][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };

fn cam(time: i32) Camera {
    return .{ .axis = forward, .origin = .{ 0, 0, 0 }, .time = time, .view = .{ 0, 0, 860, 360 }, .slope = .{ 1.1, 0.46 } };
}

test "light goes over time, however many frames that is, and then is gone" {
    for ([_]i32{ 1, 8, 10, 33, 100 }) |ms| {
        var last: ?Shown = null;
        const first, const lit = next(last, cam(0), true);
        try testing.expect(!first.?.old and first.?.up == 1 and first.?.down == 1);
        last = lit;
        var light: f32 = 1;
        var time: i32 = 0;
        while (time < 200) {
            time += ms;
            const step, last = next(last, cam(time), false);
            try testing.expect(step.?.old);
            light *= 1 - step.?.down;
        }
        try testing.expectApproxEqAbs(@exp(-cast(f32, time) / fall), light, 0.001);
        while (time < 5000) : (time += ms) {
            const step, last = next(last, cam(time + ms), false);
            if (step) |s| light *= 1 - s.down else break;
        }
        try testing.expect(time < gone + 2 * ms);
        try testing.expect(light < 1.0 / 255.0);
        // it comes back slowly too, and not from what was left
        const step, last = next(last, cam(time + 2 * ms), true);
        try testing.expect(!step.?.old and step.?.up < 1);
    }
}

test "somewhere else there is no old light" {
    const lit: Shown = .{ .camera = cam(1000), .dark = 0 };
    var other = cam(1010);
    other.origin = .{ 0, 200, 0 };
    var view = cam(1010);
    view.view[2] = 100;
    var nan = cam(1010);
    nan.origin[1] = std.math.nan(f32);
    for ([_]Camera{ other, view, nan, cam(1501), cam(899), cam(std.math.minInt(i32)) }) |to| {
        for ([_]bool{ true, false }) |on| {
            const step, const now = next(lit, to, on);
            if (on) try testing.expect(!step.?.old and step.?.up == 1) else try testing.expectEqual(null, step);
            try testing.expectEqual(@as(i32, if (on) 0 else gone), now.dark);
        }
    }
    // running, falling, a slow computer and a clock that goes back are not that
    var run = cam(1300);
    run.origin = .{ 300, 0, -200 };
    for ([_]Camera{ run, cam(1500), cam(1000), cam(950) }) |to| {
        const step, _ = next(lit, to, false);
        try testing.expect(step.?.old);
        try testing.expect(0 <= step.?.down and step.?.down < 1);
    }
}

test "what was shown turns with the view" {
    // looking to the left now: what is ahead was at the left
    var now = cam(10);
    now.axis = .{ .{ 0, 1, 0 }, .{ -1, 0, 0 }, .{ 0, 0, 1 } };
    const step, _ = next(.{ .camera = cam(0), .dark = 0 }, now, true);
    const turn = step.?.turn;
    for ([_][2][3]f32{ .{ .{ 0, 0, 1 }, .{ -1, 0, 0 } }, .{ .{ 1, 0, 0 }, .{ 0, 0, 1 } }, .{ .{ 0, 1, 0 }, .{ 0, 1, 0 } } }) |t| {
        for (turn, t[1]) |row, want| try testing.expectApproxEqAbs(want, dot(row, t[0]), 0.0001);
    }
}
