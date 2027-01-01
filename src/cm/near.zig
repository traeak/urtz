//! The collision map once more, for the traces and point tests to go
//! through quickly: what they look at together lies together.
//!
//! In `cm` (load.zig, laid out as cm_local.h) a node, and each side of a
//! brush, points to a plane somewhere else, and a leaf's brushes are found
//! through a list of numbers.  Nearly every step waits for memory.  Here a node
//! has its plane, a leaf's list the boxes of its brushes, and a brush its
//! planes, four at a time.  The answers are the same, bit for bit: the same
//! sums in the same order.
//!
//! Made from a map that is loaded and checked.  Without one (`get` is null: no
//! memory, a brush with fewer than no sides, or `cm` put together by hand, as
//! src/game/worldtrace.zig does)
//! `cm` is used as it is.
const std = @import("std");
const cast = @import("cast").cast;
const load = @import("load.zig");

const vec3 = [3]f32;
pub const V4 = @Vector(4, f32);
const B4 = @Vector(4, bool);
const gpa = std.heap.c_allocator;
const epsilon: f64 = 0.125;

pub const Node = extern struct {
    normal: vec3,
    dist: f32,
    children: [2]c_int,
    type: u32,
    signbits: u32,
};

/// A brush in a leaf's list
pub const Entry = extern struct {
    mins: vec3,
    contents: c_int,
    maxs: vec3,
    brush: u32,
};

pub const Brush = struct {
    /// the cm.checkcount of the last trace that came by
    seen: c_int,
    /// of its planes, in `fours`
    first: u32,
    numsides: u32,
};

/// The planes of four sides
pub const Four = struct {
    normal: [3]V4,
    dist: V4,
    /// which of them there are
    there: B4,
};

/// A leaf's curved surfaces, in `patches`
pub const Range = struct { first: u32, count: u32 };

pub const Near = struct {
    /// cm.nodes of the map it was made from
    of: ?[*]load.Node,
    nodes: []align(32) Node,
    /// as cm.leafbrushes, but for the box model's
    entries: []align(32) Entry,
    brushes: []Brush,
    fours: []Four,
    /// by leaf
    curves: []Range,
    patches: []*load.Patch,

    /// A leaf's brushes; null for a model's, which aren't here (the box model's
    /// changes all the time)
    pub fn listOf(n: *const Near, leaf: *const load.Leaf) ?[]const Entry {
        if (leaf.numLeafBrushes <= 0) return &.{};
        const first = cast(usize, leaf.firstLeafBrush);
        const count = cast(usize, leaf.numLeafBrushes);
        if (n.entries.len < first + count) return null;
        return n.entries[first..][0..count];
    }

    pub fn foursOf(n: *const Near, brush: *const Brush) []const Four {
        return n.fours[brush.first..][0 .. (brush.numsides + 3) / 4];
    }

    /// CM_PointContents' test: whether the point is behind all the brush's planes
    pub fn inside(n: *const Near, brush: *const Brush, p: vec3) bool {
        for (n.foursOf(brush)) |*four| {
            if (@reduce(.Or, four.there & (four.dist < dot4(p, &four.normal)))) return false;
        }
        return true;
    }
};

var near: ?Near = null;

/// What belongs to the map loaded now
pub inline fn get() ?*const Near {
    const n = if (near) |*x| x else return null;
    return if (n.of == load.cm.nodes) n else null;
}

pub fn clear() void {
    const n = near orelse return;
    near = null;
    gpa.free(n.nodes);
    gpa.free(n.entries);
    gpa.free(n.brushes);
    gpa.free(n.fours);
    gpa.free(n.curves);
    gpa.free(n.patches);
}

/// CM_LoadMap has loaded a map
pub fn make() void {
    clear();
    near = build() catch null;
}

fn build() !Near {
    const cm = &load.cm;
    if (cm.numNodes == 0) return error.NoMap;

    const nodes = try gpa.alignedAlloc(Node, .@"32", cast(usize, cm.numNodes));
    errdefer gpa.free(nodes);
    for (nodes, cm.nodes.?) |*to, *from| {
        const p = from.plane.?;
        to.* = .{ .normal = p.normal, .dist = p.dist, .children = from.children, .type = p.type, .signbits = p.signbits };
    }

    const entries = try gpa.alignedAlloc(Entry, .@"32", cast(usize, cm.numLeafBrushes));
    errdefer gpa.free(entries);
    for (entries, cm.leafbrushes.?) |*to, num| {
        const b = &cm.brushes.?[cast(usize, num)];
        to.* = .{ .mins = b.bounds[0], .maxs = b.bounds[1], .contents = b.contents, .brush = cast(u32, num) };
    }

    const all = cm.brushes.?[0..cast(usize, cm.numBrushes)];
    const brushes = try gpa.alloc(Brush, all.len);
    errdefer gpa.free(brushes);
    var total: usize = 0;
    for (all) |*b| {
        if (b.numsides < 0) return error.Damaged; // the loader lets it pass
        total += (cast(usize, b.numsides) + 3) / 4;
    }
    const fours = try gpa.alloc(Four, total);
    errdefer gpa.free(fours);
    var at: usize = 0;
    for (brushes, all) |*to, *b| {
        const sides = cast(usize, b.numsides);
        to.* = .{ .seen = 0, .first = cast(u32, at), .numsides = cast(u32, sides) };
        const some = fours[at..][0 .. (sides + 3) / 4];
        pack(some, b.sides.?[0..sides]);
        at += some.len;
    }

    const leafs = cm.leafs.?[0..cast(usize, cm.numLeafs)];
    const curves = try gpa.alloc(Range, leafs.len);
    errdefer gpa.free(curves);
    total = 0;
    for (leafs, curves) |*leaf, *r| {
        r.* = .{ .first = cast(u32, total), .count = 0 };
        for (surfacesOf(leaf)) |s| r.count += @intFromBool(cm.surfaces.?[cast(usize, s)] != null);
        total += r.count;
    }
    const patches = try gpa.alloc(*load.Patch, total);
    errdefer gpa.free(patches);
    at = 0;
    for (leafs) |*leaf| for (surfacesOf(leaf)) |s| {
        const patch = cm.surfaces.?[cast(usize, s)] orelse continue;
        patches[at] = patch;
        at += 1;
    };
    return .{ .of = cm.nodes, .nodes = nodes, .entries = entries, .brushes = brushes, .fours = fours, .curves = curves, .patches = patches };
}

/// A brush's planes, four at a time
pub fn pack(out: []Four, sides: []const load.BrushSide) void {
    for (out, 0..) |*four, group| {
        var n: [3][4]f32 = @splat(@splat(0));
        var dist: [4]f32 = @splat(0);
        var there: [4]bool = @splat(false);
        const some = sides[group * 4 ..];
        for (some[0..@min(4, some.len)], 0..) |*side, k| {
            const p = side.plane.?;
            for (0..3) |j| n[j][k] = p.normal[j];
            dist[k] = p.dist;
            there[k] = true;
        }
        four.* = .{ .normal = .{ n[0], n[1], n[2] }, .dist = dist, .there = there };
    }
}

fn surfacesOf(leaf: *const load.Leaf) []const c_int {
    if (leaf.numLeafSurfaces <= 0) return &.{};
    return load.cm.leafsurfaces.?[cast(usize, leaf.firstLeafSurface)..][0..cast(usize, leaf.numLeafSurfaces)];
}

/// CM_BoundsIntersect, which adds an epsilon in double, for one box against
/// many: no float lies between these limits and the sums in double.
pub const Limits = struct {
    /// a box that begins above this, or ends below `low`, is apart
    high: V4,
    low: V4,

    pub fn of(mins: vec3, maxs: vec3) Limits {
        var high: [4]f32 = @splat(0);
        var low: [4]f32 = @splat(0);
        for (0..3) |i| {
            high[i] = down(@as(f64, maxs[i]) + epsilon);
            low[i] = -down(-(@as(f64, mins[i]) - epsilon));
        }
        return .{ .high = high, .low = low };
    }

    pub inline fn apart(l: *const Limits, e: *const Entry) bool {
        const all: *align(4) const [8]f32 = @ptrCast(e);
        const above = l.high < @as(V4, all[0..4].*);
        const below = @as(V4, all[4..8].*) < l.low;
        // (the fourth of each isn't a coordinate)
        return @reduce(.Or, @as(@Vector(3, bool), @shuffle(bool, above, undefined, [3]i32{ 0, 1, 2 }))) or
            @reduce(.Or, @as(@Vector(3, bool), @shuffle(bool, below, undefined, [3]i32{ 0, 1, 2 })));
    }
};

/// The greatest float not above x
fn down(x: f64) f32 {
    const f: f32 = @floatCast(x);
    return if (x < @as(f64, f)) std.math.nextAfter(f32, f, -std.math.inf(f32)) else f;
}

/// q_shared.h's DotProduct for four: the same sums in the same order
pub inline fn dot4(p: vec3, n: *const [3]V4) V4 {
    return @as(V4, @splat(p[0])) * n[0] + @as(V4, @splat(p[1])) * n[1] + @as(V4, @splat(p[2])) * n[2];
}
