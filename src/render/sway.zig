//! r_plantSway: the maps' trees, bushes, grass and flowers sway in a light
//! wind.
//!
//! Many maps' plants move already, by their shaders (deformVertexes); those
//! are left alone.  Of the others, those are plants whose name says so and
//! whose first picture is cut out by its alpha: grounds with a plant's name
//! begin with a picture that covers all.  Ivy and vines aren't moved, as they
//! would go through their walls.
//!
//! A plant is still where it stands, and moves the more the higher up, as many
//! are pictures of a whole tree with its trunk.  Others are drawn in many
//! pieces, each leaf one: when a map is loaded, findFeet finds what stands
//! under each.  How far a point moves depends on nothing but its place and
//! that foot, which pieces with a point in common share: they stay joined.
//! What is flat ground, has many plants in one, or is fastened to something
//! that isn't a plant above its foot stays still.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");

const words = [_][]const u8{
    "tree",     "leaf",     "leaves",     "plant",  "grass",     "/gras",   "bush",    "fern",    "frond",
    "palm",     "foliage",  "branch",     "flower", "shrub",     "weed",    "hedge",   "nadel",   "reed",
    "tulip",    "rose",     "lilly",      "dafa",   "carnation", "bamboo",  "juniper", "thistle", "vegetation",
    "blaetter", "baumkron", "br_cornpak", "iris",   "fleurs",    "kwiatki",
};
const others = [_][]const u8{
    "street",  "freed",    "flanders", "planter", "powerplant", "bark",  "trunk", "stump", "ivy",     "vine",
    "wall",    "_to_",     "phong",    "mud",     "ground",     "dirt",  "rock",  "light", "glow",    "sky",
    "fence",   "sign",     "decal",    "carpet",  "floor",      "glass", "grate", "wood",  "rosette", "backgrass",
    "treefar", "treeline", "kerze",    "hanging", "lattice",
};

fn has(name: []const u8, list: []const []const u8) bool {
    for (list) |word| if (std.mem.find(u8, name, word) != null) return true;
    return false;
}

/// Whether a shader's name is a plant's, by its last two parts
pub fn isPlant(name: []const u8) bool {
    var buffer: [c.MAX_QPATH]u8 = undefined;
    if (buffer.len < name.len) return false;
    const low = buffer[0..name.len];
    var slashes: usize = 0;
    var from: usize = 0;
    var i = name.len;
    while (0 < i) {
        i -= 1;
        low[i] = if (name[i] == '\\') '/' else std.ascii.toLower(name[i]);
        if (low[i] == '/' and slashes < 2) {
            slashes += 1;
            from = if (slashes == 2) i else 0;
        }
    }
    return has(low[from..], &words) and !has(low[from..], &others);
}

/// units that a plant's top moves to a side at most, for r_plantSway 1
const reach = 2;
/// so high above its foot, or higher
const full_height = 128;
/// where the wind blows to
const wind = [2]f32{ 0.8, 0.6 };

/// How far the wind pushes at a place, of -1 to 1: gusts that pass over the
/// map, and a quicker flutter
fn gust(x: f32, y: f32, time: f32) f32 {
    const way = x * wind[0] + y * wind[1];
    const across = y * wind[0] - x * wind[1];
    return 0.65 * @sin(time * 1.1 - way * 0.011) + 0.35 * @sin(time * 2.7 - way * 0.023 + across * 0.017);
}

/// Whether the batch's surfaces sway
pub inline fn on() bool {
    return c.tess.shader.*.isPlant != 0 and 0 < c.r_plantSway.*.value;
}

/// Moves the batch's vertexes from `first` up to `end`, of a surface
pub fn move(first: usize, end: usize, surface: *const anyopaque) void {
    const foot = feet.get(surface) orelse return;
    const most = @min(c.r_plantSway.*.value, 4) * reach;
    const time = c.backEnd.refdef.floatTime;
    for (c.tess.xyz[first..end]) |*v| {
        const height = std.math.clamp((v[2] - foot) / full_height, 0, 1);
        const by = most * height * @sqrt(height) * gust(v[0], v[1], time);
        v[0] += wind[0] * by;
        v[1] += wind[1] * by;
    }
}

// ---- what stands under each piece --------------------------------------------

/// how high above 0 each of the map's surfaces that sway stands
var feet: std.AutoHashMapUnmanaged(*const anyopaque, f32) = .empty;
const allocator = std.heap.c_allocator;

/// more than a tree's width
const widest = 512;
/// how far to the side the foot of what isn't joined can be
const aside = 200;
/// how far above the foot a plant can be joined to what stays still
const held = 32;

/// A surface of a plant
const Piece = struct {
    data: *const anyopaque,
    mins: [3]f32 = @splat(std.math.inf(f32)),
    maxs: [3]f32 = @splat(-std.math.inf(f32)),
    foot: f32 = 0,
    /// the middle of the one that has the foot
    foot_at: [2]f32 = undefined,
    /// joined to something still, above the foot
    fastened: bool = false,
    /// another it has a point in common with; the last of them has itself
    joined: u32,

    fn add(p: *Piece, xyz: [3]f32) void {
        for (&p.mins, &p.maxs, xyz) |*low, *high, x| {
            low.* = @min(low.*, x);
            high.* = @max(high.*, x);
        }
    }

    /// Whether it is on one that begins lower: they touch, and at least half
    /// of the smaller is over or under the other
    fn isOn(p: *const Piece, low: *const Piece) bool {
        if (!(low.mins[2] < p.mins[2] - 8)) return false;
        if (low.maxs[2] + 1 < p.mins[2]) return false;
        for (0..2) |i| {
            const common = @min(p.maxs[i], low.maxs[i]) - @max(p.mins[i], low.mins[i]);
            const smaller = @min(p.maxs[i] - p.mins[i], low.maxs[i] - low.mins[i]);
            if (common + 1 < smaller / 2) return false;
        }
        return true;
    }

    fn middle(p: *const Piece) [2]f32 {
        return .{ (p.mins[0] + p.maxs[0]) / 2, (p.mins[1] + p.maxs[1]) / 2 };
    }

    /// Whether it is one plant or a part of one, not a lawn or a wood
    fn isOne(p: *const Piece) bool {
        return 1 < p.maxs[2] - p.mins[2] and p.maxs[0] - p.mins[0] < widest and p.maxs[1] - p.mins[1] < widest;
    }

    fn stands(p: *Piece, on_piece: *const Piece) void {
        p.foot = on_piece.foot;
        p.foot_at = on_piece.foot_at;
    }

    fn lower(_: void, a: Piece, b: Piece) bool {
        return a.mins[2] < b.mins[2];
    }
};

fn last(pieces: []Piece, start: u32) u32 {
    var i = start;
    while (pieces[i].joined != i) {
        pieces[i].joined = pieces[pieces[i].joined].joined;
        i = pieces[i].joined;
    }
    return i;
}

/// The surface's points, by its kind: calls `each` for each
fn eachPoint(data: *const c.surfaceType_t, context: anytype, comptime each: fn (@TypeOf(context), [3]f32) error{OutOfMemory}!void) !void {
    switch (data.*) {
        c.SF_FACE => {
            const f: *const c.srfSurfaceFace_t = @ptrCast(@alignCast(data));
            const points: [*]const [c.VERTEXSIZE]f32 = @ptrCast(&f.points);
            for (points[0..cast(usize, @max(f.numPoints, 0))]) |v| try each(context, v[0..3].*);
        },
        c.SF_GRID => {
            const g: *const c.srfGridMesh_t = @ptrCast(@alignCast(data));
            const verts: [*]const c.drawVert_t = @ptrCast(&g.verts);
            for (verts[0..cast(usize, g.width * g.height)]) |v| try each(context, v.xyz);
        },
        c.SF_TRIANGLES => {
            const t: *const c.srfTriangles_t = @ptrCast(@alignCast(data));
            for (t.verts[0..cast(usize, @max(t.numVerts, 0))]) |v| try each(context, v.xyz);
        },
        else => {},
    }
}

const Joiner = struct {
    pieces: []Piece,
    i: u32 = 0,
    /// who has a point, to an eighth of a unit
    points: std.AutoHashMapUnmanaged([3]i32, u32) = .empty,

    fn keyOf(xyz: [3]f32) [3]i32 {
        var key: [3]i32 = undefined;
        for (&key, xyz) |*k, x| k.* = cast(i32, @round(std.math.clamp(x, -1e6, 1e6) * 8));
        return key;
    }

    /// for each point of what isn't a plant
    fn fasten(j: *Joiner, xyz: [3]f32) error{OutOfMemory}!void {
        const i = j.points.get(keyOf(xyz)) orelse return;
        const p = &j.pieces[last(j.pieces, i)];
        if (p.foot + held < xyz[2]) p.fastened = true;
    }

    fn point(j: *Joiner, xyz: [3]f32) error{OutOfMemory}!void {
        const got = try j.points.getOrPut(allocator, keyOf(xyz));
        if (!got.found_existing) {
            got.value_ptr.* = j.i;
            return;
        }
        j.pieces[last(j.pieces, j.i)].joined = last(j.pieces, got.value_ptr.*);
    }
};

/// Finds what each plant of the map stands on: once, when it's loaded
pub fn findFeet(surfaces: []const c.msurface_t) void {
    feet.clearRetainingCapacity();
    // without memory they stay still
    find(surfaces) catch feet.clearRetainingCapacity();
}

/// Null for what isn't a plant, or not one
fn pieceOf(s: c.msurface_t) !?Piece {
    if (s.shader == null or s.shader.*.isPlant == 0) return null;
    var p: Piece = .{ .data = s.data, .joined = 0 };
    try eachPoint(s.data, &p, struct {
        fn add(to: *Piece, xyz: [3]f32) error{OutOfMemory}!void {
            to.add(xyz);
        }
    }.add);
    return if (p.isOne()) p else null;
}

fn find(surfaces: []const c.msurface_t) !void {
    var list: std.ArrayListUnmanaged(Piece) = .empty;
    defer list.deinit(allocator);
    for (surfaces) |s| {
        if (try pieceOf(s)) |p| try list.append(allocator, p);
    }
    const pieces = list.items;
    std.mem.sortUnstable(Piece, pieces, {}, Piece.lower);
    for (pieces, 0..) |*p, i| {
        p.foot = p.mins[2];
        p.foot_at = p.middle();
        p.joined = cast(u32, i);
    }

    var joiner: Joiner = .{ .pieces = pieces };
    defer joiner.points.deinit(allocator);
    for (pieces, 0..) |p, i| {
        joiner.i = cast(u32, i);
        try eachPoint(@ptrCast(@alignCast(p.data)), &joiner, Joiner.point);
    }

    // until nothing changes, which is soon: a foot goes from piece to piece
    for (0..32) |_| {
        var changed = false;
        // the joined have the lowest one's
        for (0..pieces.len) |i| {
            const to = &pieces[last(pieces, cast(u32, i))];
            if (pieces[i].foot < to.foot) to.stands(&pieces[i]);
        }
        for (0..pieces.len) |i| {
            const from = &pieces[last(pieces, cast(u32, i))];
            if (from.foot < pieces[i].foot) changed = true;
            pieces[i].stands(from);
        }
        for (pieces, 0..) |*p, i| for (pieces[0..i]) |*low| {
            const at = p.middle();
            if (low.foot < p.foot and p.isOn(low) and std.math.hypot(at[0] - low.foot_at[0], at[1] - low.foot_at[1]) < aside) {
                p.stands(low);
                changed = true;
            }
        };
        if (!changed) break;
    }

    // what is fastened, and all that is joined to it, stays still
    if (pieces.len == 0) return;
    for (surfaces) |s| {
        if (try pieceOf(s) == null) try eachPoint(s.data, &joiner, Joiner.fasten);
    }

    try feet.ensureTotalCapacity(allocator, cast(u32, pieces.len));
    for (pieces, 0..) |p, i| {
        if (!pieces[last(pieces, cast(u32, i))].fastened) feet.putAssumeCapacity(p.data, p.foot);
    }
}
