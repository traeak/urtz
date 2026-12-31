//! src/cm/sight.zig: lines past random walls in a random BSP tree against each
//! wall by itself, boxes behind walls, and which walls count.
const std = @import("std");
const cast = @import("cast").cast;
const bsp = @import("bsp");
const load = @import("load.zig");
const sight = @import("sight.zig");
const testing = std.testing;

const vec3 = [3]f32;
const sky = 4;
const nodraw = 0x80;

// ---- the engine, as far as it goes here ----

var script: []const u8 = "";
var script_name = "x.shader".* ++ [_]u8{0};
var script_list = [1]?[*:0]u8{@ptrCast(&script_name)};
export fn FS_ListFiles(_: [*:0]const u8, _: [*:0]const u8, count: *c_int) ?[*]?[*:0]u8 {
    count.* = 1;
    return &script_list;
}
export fn FS_FreeFileList(_: ?[*]?[*:0]u8) void {}
export fn FS_ReadFile(_: [*:0]const u8, buffer: *?*anyopaque) c_int {
    buffer.* = @constCast(script.ptr);
    return cast(c_int, script.len);
}
export fn FS_FreeFile(_: ?*anyopaque) void {}
export fn Com_Error(_: c_int, _: [*:0]const u8, ...) noreturn {
    @panic("Com_Error");
}
export fn Com_DPrintf(_: [*:0]const u8, ...) void {}
export fn Hunk_Alloc(_: c_int, _: c_int) ?*anyopaque {
    return null;
}
export fn Cvar_Get(_: [*:0]const u8, _: [*:0]const u8, _: c_int) ?*anyopaque {
    return null;
}
export fn Com_BlockChecksum(_: ?*const anyopaque, _: c_int) c_uint {
    return 0;
}
export fn CM_ClearLevelPatches() void {}
export fn CM_GeneratePatchCollide(_: c_int, _: c_int, _: [*]vec3) ?*anyopaque {
    return null;
}
export fn CM_FloodAreaConnections() void {}

// ---- a made-up map ----

const Box = struct { low: vec3, high: vec3, flags: [6]c_int = @splat(0), shader: c_int = 0, contents: c_int = 1 };

const Map = struct {
    arena: std.heap.ArenaAllocator,
    cm: load.ClipMap = std.mem.zeroes(load.ClipMap),
    nodes: std.ArrayList(load.Node) = .empty,
    leafs: std.ArrayList(load.Leaf) = .empty,
    lists: std.ArrayList(c_int) = .empty,

    var made: u32 = 0;

    /// `random`: how to divide it; null: a single wall-to-wall leaf
    fn init(m: *Map, boxes: []const Box, random: ?std.Random) !void {
        m.* = .{ .arena = .init(testing.allocator) };
        const a = m.arena.allocator();
        const brushes = try a.alloc(load.Brush, boxes.len);
        for (brushes, boxes) |*brush, box| {
            const sides = try a.alloc(load.BrushSide, 6);
            for (sides, 0..) |*side, i| {
                const plane = try a.create(load.Plane);
                plane.* = std.mem.zeroes(load.Plane);
                const axis = i / 2;
                plane.normal[axis] = if (i % 2 == 0) -1 else 1;
                plane.dist = if (i % 2 == 0) -box.low[axis] else box.high[axis];
                side.* = .{ .plane = plane, .surfaceFlags = box.flags[i], .shaderNum = box.shader };
            }
            brush.* = .{ .shaderNum = box.shader, .contents = box.contents, .bounds = .{ box.low, box.high }, .numsides = 6, .sides = sides.ptr, .checkcount = 0 };
        }
        const shaders = try a.alloc(bsp.Shader, 4);
        for (shaders, [_][]const u8{ "textures/x/wall", "textures/x/fence", "textures/x/glass", "textures/x/none" }) |*s, name| {
            s.* = std.mem.zeroes(bsp.Shader);
            @memcpy(s.shader[0..name.len], name);
        }
        const all = try a.alloc(usize, boxes.len);
        for (all, 0..) |*x, i| x.* = i;
        _ = try m.divide(boxes, all, .{ @splat(-1000), @splat(1000) }, random, if (random == null) 1 else 7);
        made += 1;
        _ = try std.fmt.bufPrint(&m.cm.name, "map{d}", .{made});
        m.cm.numShaders = 4;
        m.cm.shaders = shaders.ptr;
        m.cm.numBrushes = cast(c_int, brushes.len);
        m.cm.brushes = brushes.ptr;
        m.cm.numNodes = cast(c_int, m.nodes.items.len);
        m.cm.nodes = m.nodes.items.ptr;
        m.cm.numLeafs = cast(c_int, m.leafs.items.len);
        m.cm.leafs = m.leafs.items.ptr;
        m.cm.leafbrushes = m.lists.items.ptr;
    }

    fn deinit(m: *Map) void {
        m.arena.deinit();
    }

    fn divide(m: *Map, boxes: []const Box, inside: []const usize, room: [2]vec3, random: ?std.Random, depth: usize) !c_int {
        const a = m.arena.allocator();
        if (depth == 0) {
            const first = m.lists.items.len;
            for (inside) |i| try m.lists.append(a, cast(c_int, i));
            try m.leafs.append(a, .{ .cluster = 0, .area = 0, .firstLeafBrush = cast(c_int, first), .numLeafBrushes = cast(c_int, inside.len), .firstLeafSurface = 0, .numLeafSurfaces = 0 });
            return -cast(c_int, m.leafs.items.len);
        }
        const axis = if (random) |r| r.uintLessThan(usize, 3) else 0;
        const at = if (random) |r| std.math.lerp(room[0][axis], room[1][axis], 0.1 + 0.8 * r.float(f32)) else 0;
        const num = m.nodes.items.len;
        const plane = try a.create(load.Plane);
        plane.* = std.mem.zeroes(load.Plane);
        plane.normal[axis] = 1;
        plane.dist = at;
        try m.nodes.append(a, .{ .plane = plane, .children = undefined });
        for (0..2) |child| {
            var half = room;
            half[child][axis] = at; // 0 is in front
            var list: std.ArrayList(usize) = .empty;
            for (inside) |i| {
                if (if (child == 0) at <= boxes[i].high[axis] else boxes[i].low[axis] <= at) try list.append(a, i);
            }
            const next = try m.divide(boxes, list.items, half, random, depth - 1);
            m.nodes.items[num].children[child] = next;
        }
        return cast(c_int, num);
    }
};

/// Whether the line goes through the box from outside, and how clearly
fn through(box: Box, from: vec3, to: vec3, more: f64) bool {
    var enter: f64 = 0;
    var leave: f64 = 1;
    for (from, to, box.low, box.high) |a, b, low, high| {
        const d = @as(f64, b) - a;
        const l = @as(f64, low) - more - a;
        const h = @as(f64, high) + more - a;
        if (d == 0) {
            if (0 <= l or h <= 0) return false;
            continue;
        }
        enter = @max(enter, @min(l / d, h / d));
        leave = @min(leave, @max(l / d, h / d));
    }
    return 0 < enter and enter < leave;
}

fn place(r: std.Random, far: f32) vec3 {
    var p: vec3 = undefined;
    for (&p) |*x| x.* = (r.float(f32) * 2 - 1) * far;
    return p;
}

test "a line is blocked just when it goes through a wall" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    var counts: [2]usize = .{ 0, 0 };
    for (0..200) |_| {
        var boxes: [24]Box = undefined;
        for (&boxes) |*box| {
            box.* = .{ .low = place(r, 900), .high = undefined };
            for (&box.high, box.low) |*h, l| h.* = l + 2 + r.float(f32) * r.float(f32) * 500;
        }
        var map: Map = undefined;
        try map.init(&boxes, r);
        defer map.deinit();
        lines: for (0..200) |_| {
            const from = place(r, 950);
            var to = place(r, 950);
            if (r.uintLessThan(u8, 4) == 0) to[r.uintLessThan(usize, 3)] = from[0]; // along an axis now and then
            var want = false;
            for (boxes) |box| {
                const inside = through(box, from, to, -0.01);
                if (inside != through(box, from, to, 0.01)) continue :lines; // too close to say
                want = want or inside;
            }
            counts[@intFromBool(want)] += 1;
            try testing.expectEqual(want, sight.lineBlocked(&map.cm, from, to));
        }
    }
    errdefer std.debug.print("open {d}, blocked {d}\n", .{ counts[0], counts[1] });
    try testing.expect(3000 < counts[0] and 3000 < counts[1]);
}

const wall: Box = .{ .low = .{ 0, -400, -400 }, .high = .{ 16, 400, 400 } };
const eye: vec3 = .{ -300, 0, 0 };
const player = [2]vec3{ .{ 200, -20, -30 }, .{ 240, 20, 40 } };

fn hidden(boxes: []const Box) !bool {
    var map: Map = undefined;
    try map.init(boxes, null);
    defer map.deinit();
    return sight.boxHidden(&map.cm, eye, player[0], player[1], 8);
}

test "which walls hide a player" {
    script = "";
    try testing.expect(!try hidden(&.{.{ .low = .{ 0, 500, 0 }, .high = .{ 9, 509, 9 } }}));
    try testing.expect(try hidden(&.{wall}));

    var other = wall;
    other.contents = 1 | 0x20000000; // light passes
    try testing.expect(!try hidden(&.{other}));
    other.contents = 0x10000; // a clip brush
    try testing.expect(!try hidden(&.{other}));
    other = wall;
    other.flags = @splat(nodraw);
    try testing.expect(!try hidden(&.{other}));
    other.flags[0] = 0; // drawn on the viewer's side
    try testing.expect(try hidden(&.{other}));
    other.flags = @splat(0);
    other.flags[0] = nodraw; // on the others only
    try testing.expect(!try hidden(&.{other}));
    other.flags = @splat(0);
    other.flags[1] = sky;
    try testing.expect(!try hidden(&.{other}));
    // from inside
    try testing.expect(!try hidden(&.{.{ .low = .{ -350, -400, -400 }, .high = .{ 16, 400, 400 } }}));
}

test "textures with holes, by their scripts" {
    const Case = struct { []const u8, bool };
    for ([_]Case{
        .{ "textures/x/fence { { map a.tga\n alphaFunc GE128 } }", false },
        .{ "TEXTURES/X/FENCE\n{\n{\nmap a.tga\nALPHAFUNC GE128\n}\n}", false },
        .{ "textures/x/fence { { map a.tga\n blendFunc add } }", false },
        .{ "textures/x/fence { { map a.tga\n blendFunc GL_ONE GL_ONE } }", false },
        .{ "textures/x/fence { surfaceparm trans }", false }, // draws nothing
        .{ "textures/x/fence { { map a.tga", false }, // cut off
        .{ "textures/x/fence { portal { map a.tga } }", false },
        .{ "a{{map b}} // textures/x/none {\n /* { */ textures/x/fence { { map a.tga\n blendFunc add } }", false },
        // two scripts for it: either is enough
        .{ "textures/x/fence { { map a } } textures/x/fence { { map a.tga\n blendFunc add } }", false },
        // walls
        .{ "", true },
        .{ "textures/x/fence { { map a.tga } }", true },
        .{ "textures/x/fence { { map a.tga\n blendFunc GL_ONE GL_ZERO } }", true },
        .{ "textures/x/fence { { map $lightmap } { map a.tga\n blendFunc filter } }", true },
        .{ "textures/x/fence2 { { map a.tga\n blendFunc add } }", true },
        .{ "textures/x/glass { { map a.tga\n blendFunc add } }", true },
        .{ "textures/x/fence { { map a.tga } } // { alphaFunc GE128 }", true },
    }) |case| {
        script = case[0];
        var fence = wall;
        fence.shader = 1;
        testing.expectEqual(case[1], try hidden(&.{fence})) catch |e| {
            std.debug.print("{s}\n", .{case[0]});
            return e;
        };
    }
    script = "";
}

test "any part of a player that shows is enough" {
    const low = wall.low;
    const high = wall.high;
    // two walls with a gap between them, moved across what there is to see
    var gap: f32 = -200;
    while (gap <= 200) : (gap += 1) {
        const a: Box = .{ .low = low, .high = .{ high[0], gap, high[2] } };
        const b: Box = .{ .low = .{ low[0], gap + 8, low[2] }, .high = high };
        // the player's box is seen through the wall between these
        const nearer = 300.0 / 540.0;
        const farther = 316.0 / 500.0;
        const shows = -20 * nearer + 1 < gap + 8 and gap < 20 * nearer - 1;
        const cant = gap + 8 < -20 * farther - 1 or 20 * farther + 1 < gap;
        const got = try hidden(&.{ a, b });
        if (shows) try testing.expect(!got);
        if (cant) try testing.expect(got);
    }
    // over the top: from above, just the player's top shows
    var top: f32 = -100;
    while (top <= 100) : (top += 1) {
        const got = try hidden(&.{.{ .low = low, .high = .{ high[0], high[1], top } }});
        if (top < 40 * 300.0 / 500.0 - 1) try testing.expect(!got);
        if (40 * 316.0 / 500.0 + 1 < top) try testing.expect(got);
    }
}

test "one wall that hides all of a player, but for a side that isn't drawn" {
    // a wall whose near side is drawn and whose top isn't, seen from above it:
    // lines to the player's lower parts go in by the near side, others by the top
    const from: vec3 = .{ -300, 0, 300 };
    var low = wall;
    low.high = .{ 200, 400, 100 };
    for ([_]c_int{ 0, nodraw }) |flags| {
        low.flags[5] = flags;
        var map: Map = undefined;
        try map.init(&.{low}, null);
        defer map.deinit();
        try testing.expectEqual(flags == 0, sight.boxHidden(&map.cm, from, .{ 210, -20, -90 }, .{ 250, 20, -20 }, 8));
    }
}

test "a player far below or above" {
    // a floor with a hole through which only the far half of the top shows
    const from: vec3 = .{ 0, 0, 1000 };
    const floors = [_]Box{
        .{ .low = .{ -900, -900, 480 }, .high = .{ 4, 900, 500 } },
        .{ .low = .{ 40, -900, 480 }, .high = .{ 900, 900, 500 } },
    };
    var map: Map = undefined;
    try map.init(&floors, null);
    defer map.deinit();
    try testing.expect(!sight.boxHidden(&map.cm, from, .{ -30, -20, -60 }, .{ 30, 20, 0 }, 8));
    try testing.expect(sight.boxHidden(&map.cm, from, .{ -300, -20, -60 }, .{ -240, 20, 0 }, 8));
}

/// boxHidden() as it was at first, a line at a time
fn hiddenByLines(map: *const load.ClipMap, from: vec3, mins: vec3, maxs: vec3, spacing: f32) bool {
    var middle: vec3 = undefined;
    for (&middle, mins, maxs) |*m, low, high| m.* = low + (high - low) * 0.5;
    const to = [2]f32{ middle[0] - from[0], middle[1] - from[1] };
    const away = @sqrt(to[0] * to[0] + to[1] * to[1]);
    const ahead: [2]f32 = if (1 < away) .{ to[0] / away, to[1] / away } else .{ 1, 0 };
    const side = [2]f32{ -ahead[1], ahead[0] };
    const half = [2]f32{ (maxs[0] - mins[0]) / 2, (maxs[1] - mins[1]) / 2 };
    const wide = @abs(side[0]) * half[0] + @abs(side[1]) * half[1];
    const deep = @abs(ahead[0]) * half[0] + @abs(ahead[1]) * half[1];
    const columns = steps(2 * wide, spacing);
    const rows = steps(maxs[2] - mins[2], spacing);
    if (!sight.lineBlocked(map, from, middle)) return false;
    for (0..columns + 1) |column| for (0..rows + 1) |row| {
        const s = wide * (2 * share(column, columns) - 1);
        if (!sight.lineBlocked(map, from, .{ middle[0] + side[0] * s, middle[1] + side[1] * s, mins[2] + (maxs[2] - mins[2]) * share(row, rows) })) return false;
    };
    if (0.3 * away < @abs(middle[2] - from[2])) {
        const lengths = steps(2 * deep, spacing);
        for (0..columns + 1) |column| for (0..lengths + 1) |along| {
            const s = wide * (2 * share(column, columns) - 1);
            const l = deep * (2 * share(along, lengths) - 1);
            if (!sight.lineBlocked(map, from, .{ middle[0] + side[0] * s + ahead[0] * l, middle[1] + side[1] * s + ahead[1] * l, if (middle[2] < from[2]) maxs[2] else mins[2] })) return false;
        };
    }
    return true;
}

fn steps(length: f32, spacing: f32) usize {
    return cast(usize, @ceil(std.math.clamp(length / spacing, 1, 64)));
}

fn share(i: usize, n: usize) f32 {
    return cast(f32, i) / cast(f32, n);
}

test "a wall against many lines at once says what a line at a time does" {
    var prng: std.Random.DefaultPrng = .init(20261231);
    const r = prng.random();
    var hid: usize = 0;
    var seen: usize = 0;
    for (0..60) |_| {
        var boxes: [40]Box = undefined;
        for (&boxes) |*box| {
            const middle = place(r, 500);
            const flat = r.uintLessThan(usize, 3);
            for (0..3) |axis| {
                const half = if (axis == flat) 8 + 16 * r.float(f32) else 60 + 240 * r.float(f32);
                box.low[axis] = middle[axis] - half;
                box.high[axis] = middle[axis] + half;
            }
            box.* = .{ .low = box.low, .high = box.high };
            if (r.uintLessThan(u32, 4) == 0) box.flags[r.uintLessThan(usize, 6)] = nodraw;
        }
        var map: Map = undefined;
        try map.init(&boxes, r);
        defer map.deinit();
        for (0..400) |_| {
            const from = place(r, 900);
            const at = place(r, 900);
            var mins = at;
            var maxs = at;
            for (&mins, &maxs) |*low, *high| {
                low.* -= 5 + 40 * r.float(f32);
                high.* += 5 + 40 * r.float(f32);
            }
            const spacing: f32 = if (r.boolean()) 8 else 16;
            const answer = sight.boxHidden(&map.cm, from, mins, maxs, spacing);
            if (hiddenByLines(&map.cm, from, mins, maxs, spacing) != answer) {
                // (one wall may cover all of the box, but not all of the
                // lines, which go a little past its corners)
                try testing.expect(answer);
                try testing.expect(for (0..boxes.len) |i| {
                    var one: Map = undefined;
                    try one.init(boxes[i..][0..1], null);
                    defer one.deinit();
                    if (sight.boxHidden(&one.cm, from, mins, maxs, spacing)) break true;
                } else false);
            }
            if (answer) hid += 1 else seen += 1;
        }
    }
    try testing.expect(1000 < hid and 1000 < seen);
}
