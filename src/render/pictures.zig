//! Pictures among a map's textures: photographs, posters, signs, doors, crates.
//! The grain of r_textureDetail suits what covers walls and floors, but on a face
//! or on letters it is dirt.  A map doesn't say what a texture shows, but how it's
//! used does: walls repeat theirs, a picture is mostly shown once and whole.
//! A poster is often drawn over its wall, whose grain then shows through it, so
//! the piece of wall behind one goes without as well.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const world = @import("bsp.zig");

/// How far texture coordinates may miss the edges
const slack = 0.02;
/// How much of it a surface shows if it shows it whole
const whole = 0.9;
/// How far a picture may be from the wall it is on
const near = 2;
/// Of a wall, how much a picture on it must cover to matter
const cover = 0.05;

/// What one surface shows of its texture
const Part = struct {
    lo: [2]f32 = @splat(std.math.inf(f32)),
    hi: [2]f32 = @splat(-std.math.inf(f32)),

    fn add(p: *Part, st: [2]f32) void {
        for (st, &p.lo, &p.hi) |v, *lo, *hi| {
            lo.* = @min(lo.*, v);
            hi.* = @max(hi.*, v);
        }
    }

    /// None of it twice
    fn once(p: *const Part) bool {
        for (p.lo, p.hi) |lo, hi| if (!(hi <= @floor(lo + slack) + 1 + slack)) return false;
        return true;
    }

    fn isWhole(p: *const Part) bool {
        for (p.lo, p.hi) |lo, hi| if (!(whole <= hi - lo)) return false;
        return true;
    }
};

/// What a map's surfaces show of one texture
const Use = struct {
    surfaces: u32 = 0,
    wholes: u32 = 0,
    repeats: u32 = 0,

    fn add(u: *Use, p: *const Part) void {
        u.surfaces += 1;
        if (!p.once()) u.repeats += 1;
        if (p.isWhole()) u.wholes += 1;
    }

    /// (a pile of boxes, or two doors side by side, can be one surface)
    fn isPicture(u: *const Use) bool {
        return u.repeats * 5 <= u.surfaces * 2 and u.surfaces <= u.wholes * 2;
    }
};

const Box = struct {
    normal: [3]f32,
    lo: [3]f32 = @splat(std.math.inf(f32)),
    hi: [3]f32 = @splat(-std.math.inf(f32)),

    fn of(face: *const world.SurfaceFace) Box {
        var b: Box = .{ .normal = face.plane.normal };
        for (points(face)) |*p| for (p[0..3], &b.lo, &b.hi) |v, *lo, *hi| {
            lo.* = @min(lo.*, v);
            hi.* = @max(hi.*, v);
        };
        return b;
    }

    /// How much of the wall `b` a picture covers, if it is on it
    fn coveredBy(b: *const Box, pic: *const Box) f32 {
        var facing: usize = 0;
        var same: f32 = 0;
        for (b.normal, pic.normal, 0..) |n, m, i| {
            same += n * m;
            if (@abs(b.normal[facing]) < @abs(n)) facing = i;
        }
        if (same < 0.99) return 0;
        var both: f32 = 1;
        var all: f32 = 1;
        for (0..3) |i| {
            const shared = @min(b.hi[i], pic.hi[i]) - @max(b.lo[i], pic.lo[i]);
            if (i == facing) {
                if (shared < -near) return 0;
                continue;
            }
            if (!(0 < shared)) return 0;
            both *= shared;
            all *= b.hi[i] - b.lo[i];
        }
        return both / all;
    }
};

fn points(face: *const world.SurfaceFace) []const [world.VERTEXSIZE]f32 {
    const all: [*]const [world.VERTEXSIZE]f32 = @ptrCast(&face.points);
    return all[0..cast(usize, @max(face.numPoints, 0))];
}

fn partOf(data: *const c_int) ?Part {
    var p: Part = .{};
    switch (data.*) {
        world.SF.face => for (points(@ptrCast(@alignCast(data)))) |*v| p.add(v[3..5].*),
        world.SF.triangles => {
            const t: *const world.Triangles = @ptrCast(@alignCast(data));
            const verts = t.verts orelse return null;
            for (verts[0..cast(usize, @max(t.numVerts, 0))]) |*v| p.add(v.st);
        },
        world.SF.grid => {
            const g: *const world.GridMesh = @ptrCast(@alignCast(data));
            const verts: [*]const world.DrawVert = @ptrCast(&g.verts);
            for (verts[0..cast(usize, g.width * g.height)]) |*v| p.add(v.st);
        },
        else => return null,
    }
    return p;
}

fn shaderOf(s: *const world.Surface) ?*c.shader_t {
    return @ptrCast(@alignCast(s.shader));
}

/// Once a map is loaded.  Without memory for it, pictures get their grain
pub fn find(surfaces: []world.Surface) void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena_state.deinit();
    mark(arena_state.allocator(), surfaces, c.R_ShaderWithoutGrain) catch {};
}

fn mark(arena: std.mem.Allocator, surfaces: []world.Surface, without: *const fn ([*c]c.shader_t) callconv(.c) [*c]c.shader_t) !void {
    // (a texture has a shader for each lightmap, by the same name)
    var uses: std.StringHashMapUnmanaged(Use) = .empty;
    var boxes: std.StringHashMapUnmanaged(Use) = .empty;
    for (surfaces) |*s| {
        const shader = shaderOf(s) orelse continue;
        const part = partOf(s.data orelse continue) orelse continue;
        const name = std.mem.sliceTo(&shader.name, 0);
        (try uses.getOrPutValue(arena, name, .{})).value_ptr.add(&part);
        if (family(name)) |box| (try boxes.getOrPutValue(arena, box, .{})).value_ptr.add(&part);
    }

    var decals: std.ArrayListUnmanaged(Box) = .empty;
    for (surfaces) |*s| {
        const shader = shaderOf(s) orelse continue;
        const name = std.mem.sliceTo(&shader.name, 0);
        const use = uses.getPtr(name) orelse continue;
        const box = if (family(name)) |b| boxes.getPtr(b) else null;
        if (!use.isPicture() and !(box != null and box.?.isPicture()) or shader.defaultShader != 0) continue;
        shader.noGrain = 1;
        const data = s.data orelse continue;
        if (shader.polygonOffset != 0 and data.* == world.SF.face) try decals.append(arena, .of(@ptrCast(@alignCast(data))));
    }
    if (decals.items.len == 0) return;

    var plain: std.AutoHashMapUnmanaged(*c.shader_t, *c.shader_t) = .empty;
    for (surfaces) |*s| {
        const shader = shaderOf(s) orelse continue;
        const data = s.data orelse continue;
        if (data.* != world.SF.face or shader.noGrain != 0 or shader.polygonOffset != 0 or shader.isSky != 0) continue;
        const wall: Box = .of(@ptrCast(@alignCast(data)));
        for (decals.items) |*pic| {
            if (wall.coveredBy(pic) < cover) continue;
            const got = try plain.getOrPut(arena, shader);
            if (!got.found_existing) got.value_ptr.* = without(shader);
            s.shader = got.value_ptr.*;
            break;
        }
    }
}

/// The faces of a box go together, by what their names have before this; null for
/// what isn't a box's
fn family(name: []const u8) ?[]const u8 {
    const file = if (std.mem.findScalarLast(u8, name, '/')) |at| at + 1 else 0;
    var end = name.len;
    for ([_][]const u8{ "_front", "_side", "_top", "_back", "_bottom" }) |face| {
        if (std.ascii.findIgnoreCase(name[file..], face)) |at| end = @min(end, file + at);
    }
    return if (end < name.len) name[0..end] else null;
}

const testing = std.testing;

test "a box's faces belong together" {
    try testing.expectEqualStrings("textures/a/fs_box7", family("textures/a/fs_box7_front1").?);
    try testing.expectEqualStrings("textures/a/fs_box7", family("textures/a/fs_box7_TOP1").?);
    try testing.expectEqual(null, family("textures/a/topwall"));
    try testing.expectEqual(null, family("textures/a_side/wall"));
}

fn partBetween(lo: [2]f32, hi: [2]f32) Part {
    var p: Part = .{};
    p.add(lo);
    p.add(hi);
    return p;
}

test "what is shown once and whole is a picture" {
    const cases = [_]struct { []const [2][2]f32, bool }{
        .{ &.{.{ .{ 0, 0 }, .{ 1, 1 } }}, true },
        .{ &.{.{ .{ 3, -1 }, .{ 4, 0 } }}, true }, // further along is the same
        .{ &.{.{ .{ -0.01, 0.01 }, .{ 1.01, 0.99 } }}, true },
        .{ &.{.{ .{ 0, 0 }, .{ 2, 1 } }}, false },
        .{ &.{.{ .{ 0.5, 0 }, .{ 1.5, 1 } }}, false },
        .{ &.{.{ .{ 0, 0 }, .{ 0.5, 0.5 } }}, false }, // a scrap
        .{ &.{ .{ .{ 0, 0 }, .{ 1, 1 } }, .{ .{ 0, 0 }, .{ 0.3, 0.1 } } }, true }, // a crate's edge too
        .{ &.{ .{ .{ 0, 0 }, .{ 1, 1 } }, .{ .{ 0, 0 }, .{ 8, 8 } } }, false },
        .{ &.{ .{ .{ 0, 0 }, .{ 1, 1 } }, .{ .{ 0, 0 }, .{ 1, 3 } }, .{ .{ 0, 0 }, .{ 1, 1 } } }, true }, // boxes on boxes
    };
    for (cases) |case| {
        var use: Use = .{};
        for (case[0]) |p| use.add(&partBetween(p[0], p[1]));
        try testing.expectEqual(case[1], use.isPicture());
    }
    var none: Use = .{};
    none.add(&.{}); // no points
    try testing.expect(!none.isPicture());
}

var copy: c.shader_t = std.mem.zeroes(c.shader_t);

fn copied(like: [*c]c.shader_t) callconv(.c) [*c]c.shader_t {
    copy = like.*;
    copy.noGrain = 1;
    return &copy;
}

test "a map's posters, and the pieces of wall behind them" {
    const Piece = extern struct { face: world.SurfaceFace, more: [3][world.VERTEXSIZE]f32 };
    var shaders: [4]c.shader_t = @splat(std.mem.zeroes(c.shader_t));
    for (&shaders, [_][]const u8{ "wall", "poster", "box_front1", "box_top1" }) |*s, name| {
        for (name, s.name[0..name.len]) |ch, *to| to.* = @bitCast(ch);
    }
    shaders[1].polygonOffset = 1;
    // where in y and z, how often the texture, and whose
    const want = [_]struct { [2]f32, [2]f32, f32, usize }{
        .{ .{ 0, 0 }, .{ 100, 100 }, 4, 0 },
        .{ .{ 100, 0 }, .{ 200, 100 }, 4, 0 },
        .{ .{ 120, 20 }, .{ 160, 80 }, 1, 1 },
        .{ .{ 300, 0 }, .{ 340, 40 }, 1, 2 },
        .{ .{ 400, 0 }, .{ 440, 40 }, 1, 2 },
        .{ .{ 500, 0 }, .{ 580, 80 }, 2, 3 }, // by itself like a wall's
    };
    var pieces: [want.len]Piece = undefined;
    var surfaces: [want.len]world.Surface = undefined;
    for (want, &pieces, &surfaces) |w, *p, *s| {
        p.* = std.mem.zeroes(Piece);
        p.face.surfaceType = world.SF.face;
        p.face.plane.normal = .{ 1, 0, 0 };
        p.face.numPoints = 4;
        const all: [*][world.VERTEXSIZE]f32 = @ptrCast(&p.face.points);
        for (0..4) |i| {
            const right: f32 = @floatFromInt(i & 1);
            const up: f32 = @floatFromInt(i >> 1);
            all[i][0..5].* = .{ 0, w[0][0] + right * (w[1][0] - w[0][0]), w[0][1] + up * (w[1][1] - w[0][1]), right * w[2], up * w[2] };
        }
        s.* = .{ .viewCount = 0, .shader = &shaders[w[3]], .fogIndex = 0, .data = &p.face.surfaceType };
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try mark(arena.allocator(), &surfaces, copied);
    try testing.expectEqual(0, shaders[0].noGrain);
    for (shaders[1..]) |*s| try testing.expectEqual(1, s.noGrain);
    try testing.expect(surfaces[0].shader == @as(*anyopaque, &shaders[0]));
    try testing.expect(surfaces[1].shader == @as(*anyopaque, &copy));
    try testing.expect(surfaces[2].shader == @as(*anyopaque, &shaders[1]));
}

test "a wall is behind a picture if that lies on it and covers some of it" {
    const wall: Box = .{ .normal = .{ 1, 0, 0 }, .lo = .{ 0, 0, 0 }, .hi = .{ 0, 100, 100 } };
    const cases = [_]struct { Box, f32 }{
        .{ .{ .normal = .{ 1, 0, 0 }, .lo = .{ 0, 10, 10 }, .hi = .{ 0, 60, 30 } }, 0.1 },
        .{ .{ .normal = .{ 1, 0, 0 }, .lo = .{ 1, 90, 0 }, .hi = .{ 1, 190, 100 } }, 0.1 }, // over its edge
        .{ .{ .normal = .{ 1, 0, 0 }, .lo = .{ 9, 10, 10 }, .hi = .{ 9, 60, 30 } }, 0 }, // in front
        .{ .{ .normal = .{ -1, 0, 0 }, .lo = .{ 0, 10, 10 }, .hi = .{ 0, 60, 30 } }, 0 }, // its back
        .{ .{ .normal = .{ 1, 0, 0 }, .lo = .{ 0, 100, 10 }, .hi = .{ 0, 160, 30 } }, 0 }, // beside
        .{ .{ .normal = .{ 0, 1, 0 }, .lo = .{ 0, 10, 10 }, .hi = .{ 50, 10, 30 } }, 0 },
    };
    for (cases) |case| try testing.expectApproxEqAbs(case[1], wall.coveredBy(&case[0]), 0.0001);
}
