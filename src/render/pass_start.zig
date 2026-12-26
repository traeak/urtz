//! What a render pass begins with.  Loading what the targets hold is slow, most
//! of all with many samples a pixel: it has to be read, and the card can no
//! longer use its short forms of a cleared target.  So a pass clears what isn't
//! needed any more, instead of drawing over it.
const std = @import("std");

/// The first thing that is drawn, if that is a clear
pub const Clear = struct { colour: ?[4]f32, depth: bool, stencil: bool, view: Rect, scissor: Rect };
pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

pub const Start = struct {
    /// What they are cleared to and whether they are; if not, they are loaded
    colour: ?[4]f32 = null,
    depth: bool = false,
    stencil: bool = false,
    /// The first clear is done by that
    skip: bool = false,

    const black = [4]f32{ 0, 0, 0, 1 };

    /// `fresh`: nothing has been drawn into the targets.  `old`: their
    /// picture is one of the last frame, which has been shown
    pub fn of(fresh: bool, old: bool, first: ?Clear, size: [2]u32) Start {
        var s: Start = .{
            .colour = if (fresh or old) black else null,
            .depth = fresh,
            .stencil = fresh,
        };
        const clear = first orelse return s;
        if (!covers(clear.view, size) or !covers(clear.scissor, size)) return s;
        if (clear.colour) |colour| s.colour = colour;
        if (clear.depth) s.depth = true;
        if (clear.stencil) s.stencil = true;
        s.skip = true;
        return s;
    }
};

fn covers(r: Rect, size: [2]u32) bool {
    return r.x <= 0 and r.y <= 0 and size[0] <= @as(i64, r.x) + r.w and size[1] <= @as(i64, r.y) + r.h;
}

const testing = std.testing;
const whole: Rect = .{ .x = 0, .y = 0, .w = 640, .h = 480 };
const depth_clear: Clear = .{ .colour = null, .depth = true, .stencil = false, .view = whole, .scissor = whole };

test "a frame's first view: nothing is loaded but the stencil, which isn't cleared" {
    try testing.expectEqual(Start{ .colour = Start.black, .depth = true, .skip = true }, Start.of(false, true, depth_clear, .{ 640, 480 }));
}

test "what is drawn later in a frame keeps the picture" {
    try testing.expectEqual(Start{}, Start.of(false, false, null, .{ 640, 480 }));
    // another view over all of it, as after a readback
    try testing.expectEqual(Start{ .depth = true, .skip = true }, Start.of(false, false, depth_clear, .{ 640, 480 }));
}

test "without a clear the depths stay" {
    try testing.expectEqual(Start{ .colour = Start.black }, Start.of(false, true, null, .{ 640, 480 }));
}

test "all is cleared in new targets" {
    const all: Start = .{ .colour = Start.black, .depth = true, .stencil = true };
    try testing.expectEqual(all, Start.of(true, false, null, .{ 640, 480 }));
}

test "a clear with its colour and the stencil" {
    const red = [4]f32{ 1, 0, 0, 1 };
    var clear = depth_clear;
    clear.colour = red;
    clear.stencil = true;
    try testing.expectEqual(Start{ .colour = red, .depth = true, .stencil = true, .skip = true }, Start.of(false, true, clear, .{ 640, 480 }));
    clear.depth = false;
    try testing.expectEqual(Start{ .colour = red, .stencil = true, .skip = true }, Start.of(false, false, clear, .{ 640, 480 }));
}

test "a clear of a part is drawn" {
    for ([_]Rect{
        .{ .x = 1, .y = 0, .w = 640, .h = 480 },  .{ .x = 0, .y = 1, .w = 640, .h = 480 },
        .{ .x = 0, .y = 0, .w = 639, .h = 480 },  .{ .x = 0, .y = 0, .w = 640, .h = 479 },
        .{ .x = -1, .y = 0, .w = 640, .h = 480 }, .{ .x = 0, .y = -1, .w = 640, .h = 480 },
    }) |part| {
        var clear = depth_clear;
        clear.view = part;
        try testing.expectEqual(Start{}, Start.of(false, false, clear, .{ 640, 480 }));
        clear.view = whole;
        clear.scissor = part;
        try testing.expectEqual(Start{}, Start.of(false, false, clear, .{ 640, 480 }));
    }
    var clear = depth_clear;
    clear.view = .{ .x = -5, .y = -5, .w = 700, .h = 700 };
    try testing.expect(Start.of(false, false, clear, .{ 640, 480 }).skip);
}
