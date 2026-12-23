//! src/render/sway.zig (r_plantSway): which names are plants, and how the
//! batch's vertexes move.
const std = @import("std");
const testing = std.testing;
const c = @import("renderer_c");
const sway = @import("sway.zig");

export var tess: c.shaderCommands_t = undefined;
export var backEnd: c.backEndState_t = undefined;
var amount: c.cvar_t = undefined;
export var r_plantSway: [*c]c.cvar_t = &amount;
var shader: c.shader_t = undefined;

test "plants by their names" {
    for ([_][]const u8{
        "models/mapobjects/gr_trees/tree6",
        "models/mapobjects/defcon_tree/tree",
        "models/mapobjects/nateleaf1/tree2",
        "models/mapobjects/gr_trees/nadel",
        "models/mapobjects/oak/oakblaetter2",
        "models\\mapobjects\\multiplant\\palmfrond",
        "models/mapobjects/nature/thistle",
        "textures/del_tohunga/leaves",
        "Textures/Sweetnutz/SN_Flowers",
        "textures/simpsons/gras",
        "textures/aadel_facade/reed1a",
        "leaf",
    }) |name| if (!sway.isPlant(name)) {
        std.debug.print("{s}\n", .{name});
        return error.NotAPlant;
    };
    for ([_][]const u8{
        "textures/masheen/street_1k",
        "models/mapobjects/corpse/spine",
        "models/mapobjects/gr_trees/kerzerot",
        "textures/ntrnsc/fern_hanging",
        "textures/ntrnsc/ntr_latticeplant",
        "textures/eagle/sw_freedom_ut",
        "textures/simpsons-plants/flanders01",
        "textures/null_twist/grass_mud_phong",
        "textures/coldwar/tree_bark_to_snow",
        "models/mapobjects/palm3/palmbark",
        "textures/sweetnutz/sn_ivy",
        "textures/9blake/vine1",
        "textures/null_beach/tree_ivy_shader",
        "textures/crossing/sw_fence",
        // only what a plant pack is in
        "textures/foliage/pack/stone1",
        "models\\foliage\\pack\\stone1",
        "",
        "/",
        "textures/leaf/leaf/leaf/leaf/leaf/leaf/leaf/leaf/leaf/leaf/leaf/leaf",
    }) |name| if (sway.isPlant(name)) {
        std.debug.print("{s}\n", .{name});
        return error.APlant;
    };
}

/// Points of a map's triangles, and the surface
const Plant = struct {
    head: c.srfTriangles_t,
    verts: [8]c.drawVert_t,

    fn init(p: *Plant, points: []const [3]f32) void {
        p.verts = std.mem.zeroes([8]c.drawVert_t);
        for (p.verts[0..points.len], points) |*v, xyz| v.xyz = xyz;
        p.head = std.mem.zeroes(c.srfTriangles_t);
        p.head.surfaceType = c.SF_TRIANGLES;
        p.head.verts = &p.verts;
        p.head.numVerts = @intCast(points.len);
    }
};
var plants: [6]Plant = undefined;
var surfaces: [6]c.msurface_t = undefined;

/// A map of a leaf for each list of points
fn load(pieces: []const []const [3]f32) void {
    shader = std.mem.zeroes(c.shader_t);
    shader.isPlant = 1;
    for (pieces, plants[0..pieces.len], surfaces[0..pieces.len]) |points, *p, *s| {
        p.init(points);
        s.* = std.mem.zeroes(c.msurface_t);
        s.shader = &shader;
        s.data = &p.head.surfaceType;
    }
    sway.findFeet(surfaces[0..pieces.len]);
}

fn start(by: f32, time: f32) void {
    tess = std.mem.zeroes(c.shaderCommands_t);
    backEnd = std.mem.zeroes(c.backEndState_t);
    tess.shader = &shader;
    amount = std.mem.zeroes(c.cvar_t);
    amount.value = by;
    backEnd.refdef.floatTime = time;
}

/// How far a point of a piece goes
fn shift(piece: usize, xyz: [3]f32) [2]f32 {
    tess.xyz[0] = .{ xyz[0], xyz[1], xyz[2], 0 };
    sway.move(0, 1, &plants[piece].head);
    return .{ tess.xyz[0][0] - xyz[0], tess.xyz[0][1] - xyz[1] };
}

test "off, or not a plant" {
    load(&.{});
    start(0, 1);
    try testing.expect(!sway.on());
    start(-1, 1);
    try testing.expect(!sway.on());
    start(1, 1);
    try testing.expect(sway.on());
    shader.isPlant = 0;
    try testing.expect(!sway.on());
    // nor has it a foot: it stays
    var other: Plant = undefined;
    other.init(&.{.{ 0, 0, 0 }});
    tess.xyz[0] = .{ 1, 2, 300, 0 };
    sway.move(0, 1, &other.head);
    try testing.expectEqual([4]f32{ 1, 2, 300, 0 }, tess.xyz[0]);
}

test "still at the foot, more higher up, never far, never up or down" {
    load(&.{&.{ .{ 500, -700, 40 }, .{ 500, -700, 340 } }});
    var most: f32 = 0;
    var time: f32 = 0;
    while (time < 60) : (time += 0.1) {
        start(1, time);
        const heights = [_]f32{ 0, 16, 32, 128.0 / 4.0, 128, 300 };
        for (heights, tess.xyz[1..][0..heights.len]) |h, *v| v.* = .{ 500, -700, 40 + h, 7 };
        tess.xyz[0] = .{ 1, 2, 300, 4 };
        tess.xyz[7] = .{ 1, 2, 300, 4 };
        sway.move(1, 7, &plants[0].head);
        // no others
        try testing.expectEqual([4]f32{ 1, 2, 300, 4 }, tess.xyz[0]);
        try testing.expectEqual([4]f32{ 1, 2, 300, 4 }, tess.xyz[7]);
        try testing.expectEqual([4]f32{ 500, -700, 40, 7 }, tess.xyz[1]);
        var before: f32 = 0;
        for (heights, tess.xyz[1..][0..heights.len]) |h, v| {
            const far = std.math.hypot(v[0] - 500, v[1] + 700);
            try testing.expect(before <= far + 0.001);
            try testing.expect(far <= 2.001);
            try testing.expectEqual(40 + h, v[2]);
            before = far;
        }
        // a quarter up an eighth as far
        try testing.expectApproxEqAbs((tess.xyz[5][0] - 500) / 8, tess.xyz[4][0] - 500, 0.001);
        most = @max(most, before);
        // everything above the full height moves together
        try testing.expectEqual(tess.xyz[5][0], tess.xyz[6][0]);
    }
    try testing.expect(1.5 < most);
}

test "steady: a little later or further is a little different" {
    load(&.{&.{ .{ 100, 100, 0 }, .{ 101, 100, 200 } }});
    for (0..200) |i| {
        const t = @as(f32, @floatFromInt(i)) * 0.37;
        start(2, t);
        const a = shift(0, .{ 100, 100, 200 });
        const b = shift(0, .{ 101, 100, 200 });
        try testing.expect(@abs(b[0] - a[0]) < 0.1);
        start(2, t + 0.01);
        try testing.expect(@abs(shift(0, .{ 100, 100, 200 })[0] - a[0]) < 0.08);
    }
}

test "not beyond 4" {
    load(&.{&.{ .{ 0, 0, 0 }, .{ 0, 0, 500 } }});
    for (0..100) |i| {
        start(1000, @as(f32, @floatFromInt(i)) * 0.3);
        const s = shift(0, .{ 0, 0, 500 });
        try testing.expect(std.math.hypot(s[0], s[1]) <= 8.001);
    }
}

fn stands(piece: usize, foot: f32) !void {
    start(1, 1.4);
    try testing.expectEqual([2]f32{ 0, 0 }, shift(piece, .{ 0, 0, foot }));
    try testing.expect(shift(piece, .{ 0, 0, foot + 20 })[0] != 0);
}

test "the pieces of a plant stand on the same foot" {
    load(&.{
        // a leaf at the top, joined to a stem by a point; one that is only
        // over that leaf; one beside, that nothing stands under; and the stem
        &.{ .{ 0, 0, 200 }, .{ 40, 0, 210 }, .{ 40, 40, 205 } },
        &.{ .{ 0, 0, 209 }, .{ 40, 0, 230 }, .{ 40, 40, 230 } },
        &.{ .{ 300, 0, 200 }, .{ 340, 0, 230 }, .{ 340, 40, 230 } },
        &.{ .{ 0, 0, 0 }, .{ 3, 0, 0 }, .{ 0, 0, 200 } },
        // too high above the others
        &.{ .{ 0, 0, 300 }, .{ 40, 0, 330 }, .{ 40, 40, 330 } },
    });
    try stands(0, 0);
    try stands(1, 0);
    try stands(2, 200);
    try stands(3, 0);
    try stands(4, 300);
    // the point in common goes the same way in both
    start(1, 1.4);
    try testing.expectEqual(shift(0, .{ 0, 0, 200 }), shift(3, .{ 0, 0, 200 }));
}

test "joined at an edge alone, and foot after foot" {
    load(&.{
        // a stem, a leaf over it, and one that begins higher at that one's end
        &.{ .{ 0, 0, 0 }, .{ 4, 4, 100 } },
        &.{ .{ 0, 0, 90 }, .{ 40, 0, 120 }, .{ 40, 40, 120 } },
        &.{ .{ 40, 0, 120 }, .{ 40, 40, 120 }, .{ 90, 20, 160 } },
        // on that, and joined to that again
        &.{ .{ 60, 10, 140 }, .{ 90, 30, 170 } },
        &.{ .{ 90, 30, 170 }, .{ 150, 80, 200 } },
    });
    for (0..5) |i| try stands(i, 0);
}

test "plants beside each other on a slope each have their own" {
    load(&.{
        &.{ .{ 0, 0, 0 }, .{ 40, 40, 30 } },
        &.{ .{ 5, 5, 6 }, .{ 45, 45, 36 } },
    });
    try stands(0, 0);
    try stands(1, 6);
    load(&.{
        &.{ .{ 0, 0, 0 }, .{ 40, 40, 30 } },
        &.{ .{ 30, 0, 12 }, .{ 70, 40, 42 } },
        &.{ .{ 60, 0, 24 }, .{ 100, 40, 54 } },
    });
    try stands(0, 0);
    try stands(1, 12);
    try stands(2, 24);
}

test "a lawn, a wood in one piece and what is fastened stay still" {
    load(&.{
        &.{ .{ 0, 0, 100 }, .{ 100, 0, 100 }, .{ 0, 100, 100.5 } },
        &.{ .{ 0, 0, 0 }, .{ 600, 0, 0 }, .{ 0, 100, 300 } },
        &.{ .{ 0, 0, 0 }, .{ 100, 0, 0 }, .{ 0, 600, 300 } },
        // joined to a wall above the foot; and to this
        &.{ .{ 2000, 0, 0 }, .{ 2040, 0, 100 } },
        &.{ .{ 2000, 0, 0 }, .{ 1960, 0, 100 } },
        // on the ground
        &.{ .{ 3000, 0, 0 }, .{ 3040, 0, 100 } },
    });
    var still = std.mem.zeroes(c.shader_t);
    var wall: [2]Plant = undefined;
    wall[0].init(&.{.{ 2040, 0, 100 }});
    wall[1].init(&.{.{ 3000, 0, 0 }});
    var all: [8]c.msurface_t = undefined;
    @memcpy(all[0..6], &surfaces);
    for (all[6..], &wall) |*s, *w| s.* = .{ .viewCount = 0, .shader = &still, .fogIndex = 0, .data = &w.head.surfaceType };
    sway.findFeet(&all);
    start(1, 1.4);
    for (0..5) |i| try testing.expectEqual([2]f32{ 0, 0 }, shift(i, .{ 0, 0, 190 }));
    try testing.expect(shift(5, .{ 0, 0, 90 })[0] != 0);
}

test "so does what is joined to a wood in one piece" {
    load(&.{
        &.{ .{ 0, 0, 0 }, .{ 600, 0, 0 }, .{ 0, 0, 300 } },
        &.{ .{ 0, 0, 0 }, .{ 0, 0, 300 }, .{ -100, 0, 300 } },
    });
    start(1, 1.4);
    for (0..2) |i| try testing.expectEqual([2]f32{ 0, 0 }, shift(i, .{ 0, 0, 190 }));
}

test "a foot isn't handed on along a slope" {
    load(&.{
        &.{ .{ 0, 0, 0 }, .{ 100, 40, 40 } },
        &.{ .{ 40, 0, 30 }, .{ 140, 40, 70 } },
        &.{ .{ 80, 0, 60 }, .{ 280, 40, 100 } },
        &.{ .{ 180, 0, 90 }, .{ 380, 40, 130 } },
        &.{ .{ 280, 0, 120 }, .{ 480, 40, 160 } },
    });
    for ([_]f32{ 0, 0, 0, 90, 90 }, 0..) |foot, i| try stands(i, foot);
}

test "only plants, and nothing of the map before" {
    load(&.{&.{ .{ 0, 0, 0 }, .{ 0, 0, 100 } }});
    try stands(0, 0);
    shader.isPlant = 0;
    sway.findFeet(surfaces[0..1]);
    start(1, 1.4);
    try testing.expectEqual([2]f32{ 0, 0 }, shift(0, .{ 0, 0, 90 }));
}
