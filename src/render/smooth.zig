//! Rounder players and weapons (r_smoothModels): the edges of a model's triangles
//! get a new point in the middle, moved out to where the surface would be if it
//! curved as its normals say (the middle of the edge of a "PN triangle").  So one
//! triangle becomes up to four.
//!
//! No cracks: where a model's vertexes are split, for another normal or a seam of
//! the texture, both sides of an edge must get the same new point, or none.  So
//! only an edge bends that two triangles share with the same places and normals in
//! all of the model's frames; hard edges and the open ends of a surface stay
//! straight, and are left whole.
const std = @import("std");
const cast = @import("cast").cast;

pub const Vertex = [4]i16;
const Vec3 = [3]f32;
const gpa = std.heap.c_allocator;

/// Set around what doesn't need it: a player who only casts a shadow
pub var not_now = false;

/// A new vertex, between two old ones
pub const Middle = struct {
    a: u16,
    b: u16,
    /// 0 straight, 1 as round as the normals say
    bend: f32,
    /// how far out at most, for each unit of the edge
    most: f32,
};

/// As much as goes into one batch: old vertexes, and after them new ones
pub const Part = struct {
    old: []const u16,
    middles: []const Middle,
    /// of both
    st: []const [2]f32,
    indexes: []const u16,
};

pub const Mesh = struct {
    arena: std.heap.ArenaAllocator,
    parts: []const Part,

    /// `frames`: all the frames' vertexes, as many each as `st` has.  A batch takes
    /// less than `max_vertexes` and `max_indexes`.  Null if there is nothing to
    /// bend, or too much
    pub fn init(st: []align(1) const [2]f32, frames: []align(1) const Vertex, triangles: []align(1) const [3]c_int, max_vertexes: usize, max_indexes: usize) !?*Mesh {
        const old = st.len;
        // (a damaged model)
        for (triangles) |t| for (t) |i| if (i < 0 or old <= i) return null;
        if (old == 0 or frames.len < old or std.math.maxInt(u16) <= old) return null;
        const m = try gpa.create(Mesh);
        errdefer gpa.destroy(m);
        m.* = .{ .arena = .init(gpa), .parts = &.{} };
        errdefer m.arena.deinit();
        const keep = m.arena.allocator();

        var temporary: std.heap.ArenaAllocator = .init(gpa);
        defer temporary.deinit();
        const tmp = temporary.allocator();

        const same = try alike(tmp, old, frames);
        // each edge, by what its ends are
        const Edge = struct { uses: u32 = 0, bend: f32 = 1, most: f32 = 1, seen: ?bool = null };
        var edges: std.AutoHashMapUnmanaged([2]u16, Edge) = .empty;
        for (triangles) |t| {
            const face = faceNormal(frames, t);
            for (0..3) |k| {
                const a = index(t[k]);
                const b = index(t[(k + 1) % 3]);
                const e = try edges.getOrPutValue(tmp, sorted(same[a], same[b]), .{});
                e.value_ptr.uses += 1;
                e.value_ptr.most = @min(e.value_ptr.most, width(frames, t, k) * 0.12);
                e.value_ptr.bend = @min(e.value_ptr.bend, roundEnough(face, normalOf(frames[a])), roundEnough(face, normalOf(frames[b])));
            }
        }
        var middles: std.ArrayListUnmanaged(Middle) = .empty;
        var numbers: std.AutoHashMapUnmanaged([2]u16, u16) = .empty;
        const none = std.math.maxInt(u16);
        // each triangle's new points, from `old` on
        const of = try tmp.alloc([3]u16, triangles.len);
        for (triangles, of) |t, *new| for (0..3) |k| {
            const ends = sorted(@intCast(index(t[k])), @intCast(index(t[(k + 1) % 3])));
            const number = try numbers.getOrPut(tmp, ends);
            if (!number.found_existing) {
                number.value_ptr.* = none;
                const edge = edges.getPtr(sorted(same[ends[0]], same[ends[1]])).?;
                const middle: Middle = .{ .a = ends[0], .b = ends[1], .bend = if (edge.uses < 2) 0 else edge.bend, .most = edge.most };
                if (edge.seen == null) edge.seen = isSeen(middle, old, frames);
                if (edge.seen.?) {
                    if (none <= old + middles.items.len) return m.nothing();
                    number.value_ptr.* = @intCast(old + middles.items.len);
                    try middles.append(tmp, middle);
                }
            }
            new[k] = number.value_ptr.*;
        };
        if (middles.items.len == 0) return m.nothing();

        // the batches
        var parts: std.ArrayListUnmanaged(Part) = .empty;
        const place = try tmp.alloc(u16, old + middles.items.len);
        @memset(place, none);
        var vertexes: std.ArrayListUnmanaged(u16) = .empty;
        var indexes: std.ArrayListUnmanaged(u16) = .empty;
        for (triangles, of) |t, new| {
            const six = [6]u16{ @intCast(index(t[0])), @intCast(index(t[1])), @intCast(index(t[2])), new[0], new[1], new[2] };
            var more: usize = 0;
            for (six) |v| more += @intFromBool(v != none and place[v] == none);
            if (max_vertexes <= vertexes.items.len + more or max_indexes <= indexes.items.len + 12) {
                if (vertexes.items.len == 0) return m.nothing();
                try parts.append(keep, try part(keep, st, middles.items, vertexes.items, indexes.items));
                vertexes.clearRetainingCapacity();
                indexes.clearRetainingCapacity();
                @memset(place, none);
            }
            for (six) |v| if (v != none and place[v] == none) {
                place[v] = @intCast(vertexes.items.len);
                try vertexes.append(tmp, v);
            };
            for (pieces(new[0] != none, new[1] != none, new[2] != none)) |k| try indexes.append(tmp, place[six[k]]);
        }
        try parts.append(keep, try part(keep, st, middles.items, vertexes.items, indexes.items));
        m.parts = parts.items;
        return m;
    }

    fn part(keep: std.mem.Allocator, st: []align(1) const [2]f32, all: []const Middle, vertexes: []const u16, indexes: []const u16) !Part {
        const now = try keep.alloc(u16, vertexes.len); // where each goes
        defer keep.free(now);
        var count: usize = 0;
        for (vertexes) |v| count += @intFromBool(v < st.len);
        const old = try keep.alloc(u16, count);
        const middles = try keep.alloc(Middle, vertexes.len - count);
        const both = try keep.alloc([2]f32, vertexes.len);
        var a: usize = 0;
        var b: usize = 0;
        for (vertexes, now) |v, *to| if (v < st.len) {
            old[a] = v;
            both[a] = st[v];
            to.* = @intCast(a);
            a += 1;
        } else {
            const x = all[v - st.len];
            middles[b] = x;
            both[count + b] = .{ (st[x.a][0] + st[x.b][0]) * 0.5, (st[x.a][1] + st[x.b][1]) * 0.5 };
            to.* = @intCast(count + b);
            b += 1;
        };
        const moved = try keep.alloc(u16, indexes.len);
        for (moved, indexes) |*to, i| to.* = now[i];
        return .{ .old = old, .middles = middles, .st = both, .indexes = moved };
    }

    fn nothing(m: *Mesh) ?*Mesh {
        m.deinit();
        return null;
    }

    pub fn deinit(m: *Mesh) void {
        m.arena.deinit();
        gpa.destroy(m);
    }
};

/// A triangle's pieces: of its corners 0 to 2, and 3 to 5, the middles of the edges
/// from 0, 1 and 2 to the next, those that there are
fn pieces(first: bool, second: bool, third: bool) []const u3 {
    return switch (@as(u3, @intFromBool(first)) | @as(u3, @intFromBool(second)) << 1 | @as(u3, @intFromBool(third)) << 2) {
        0b000 => &.{ 0, 1, 2 },
        0b001 => &.{ 0, 3, 2, 3, 1, 2 },
        0b010 => &.{ 1, 4, 0, 4, 2, 0 },
        0b100 => &.{ 2, 5, 1, 5, 0, 1 },
        0b011 => &.{ 3, 1, 4, 0, 3, 4, 0, 4, 2 },
        0b110 => &.{ 4, 2, 5, 1, 4, 5, 1, 5, 0 },
        0b101 => &.{ 5, 0, 3, 2, 5, 3, 2, 3, 1 },
        0b111 => &.{ 0, 3, 5, 3, 1, 4, 5, 4, 2, 3, 4, 5 },
    };
}

/// Whether the middle is out by a hundredth of the edge in any frame
fn isSeen(m: Middle, old: usize, frames: []align(1) const Vertex) bool {
    if (m.bend == 0) return false;
    var f: usize = 0;
    while (f < frames.len) : (f += old) {
        const a = placeOf(frames[f + m.a]);
        const b = placeOf(frames[f + m.b]);
        const p = between(a, normalOf(frames[f + m.a]), b, normalOf(frames[f + m.b]), m.bend, m.most);
        const d: Vec3 = .{ b[0] - a[0], b[1] - a[1], b[2] - a[2] };
        const out: Vec3 = .{ p[0] - (a[0] + b[0]) * 0.5, p[1] - (a[1] + b[1]) * 0.5, p[2] - (a[2] + b[2]) * 0.5 };
        if (0.01 * 0.01 * dot(d, d) < dot(out, out)) return true;
    }
    return false;
}

/// The shading of something round is nearly that of its faces: for a pipe of six
/// sides the cosine between them is 0.87.  For a box with soft shading, which
/// would swell, it is 0.71 or less
fn roundEnough(face: Vec3, normal: Vec3) f32 {
    return std.math.clamp((@abs(dot(face, normal)) - 0.74) / 0.08, 0, 1);
}

/// How wide a triangle is beside its edge `k`, for each unit of that.  In a pipe
/// of eight sides an edge's middle is out by 0.1 of that width, lengthwise and
/// around; more, on a long thin face, is a box's shading again
fn width(frames: []align(1) const Vertex, t: [3]c_int, k: usize) f32 {
    const a = placeOf(frames[index(t[k])]);
    const b = placeOf(frames[index(t[(k + 1) % 3])]);
    const o = placeOf(frames[index(t[(k + 2) % 3])]);
    const u: Vec3 = .{ b[0] - a[0], b[1] - a[1], b[2] - a[2] };
    const v: Vec3 = .{ o[0] - a[0], o[1] - a[1], o[2] - a[2] };
    const n = cross(u, v);
    const length2 = dot(u, u);
    return if (length2 < 1e-6) 0 else @sqrt(dot(n, n)) / length2;
}

fn placeOf(v: Vertex) Vec3 {
    return .{ @floatFromInt(v[0]), @floatFromInt(v[1]), @floatFromInt(v[2]) };
}

fn cross(u: Vec3, v: Vec3) Vec3 {
    return .{ u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0] };
}

/// (of a triangle without an area none: it doesn't bend)
fn faceNormal(frames: []align(1) const Vertex, t: [3]c_int) Vec3 {
    var p: [3]Vec3 = undefined;
    for (&p, t) |*to, i| to.* = placeOf(frames[index(i)]);
    const u: Vec3 = .{ p[1][0] - p[0][0], p[1][1] - p[0][1], p[1][2] - p[0][2] };
    const v: Vec3 = .{ p[2][0] - p[0][0], p[2][1] - p[0][1], p[2][2] - p[0][2] };
    const n = cross(u, v);
    const length = @sqrt(dot(n, n));
    return if (length < 1e-6) @splat(0) else .{ n[0] / length, n[1] / length, n[2] / length };
}

/// A vertex's normal: a latitude and a longitude of a byte each
fn normalOf(v: Vertex) Vec3 {
    const bits: u16 = @bitCast(v[3]);
    const lat = @as(f32, @floatFromInt(bits >> 8)) * (std.math.tau / 256.0);
    const lng = @as(f32, @floatFromInt(bits & 0xff)) * (std.math.tau / 256.0);
    return .{ @cos(lat) * @sin(lng), @sin(lat) * @sin(lng), @cos(lng) };
}

fn index(i: c_int) usize {
    return cast(usize, i);
}

fn sorted(a: u16, b: u16) [2]u16 {
    return if (b < a) .{ b, a } else .{ a, b };
}

/// For each vertex the first that has its place and normal in every frame
fn alike(allocator: std.mem.Allocator, old: usize, frames: []align(1) const Vertex) ![]u16 {
    const first = try allocator.alloc(u16, old);
    var by_hash: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(u16)) = .empty;
    const n = if (old == 0) 0 else frames.len / old;
    for (first, 0..) |*to, v| {
        var hash: std.hash.Wyhash = .init(0);
        for (0..n) |f| hash.update(std.mem.asBytes(&frames[f * old + v]));
        const list = try by_hash.getOrPutValue(allocator, hash.final(), .empty);
        to.* = for (list.value_ptr.items) |other| {
            for (0..n) |f| {
                if (!std.meta.eql(@as(Vertex, frames[f * old + v]), @as(Vertex, frames[f * old + other]))) break;
            } else break other;
        } else new: {
            try list.value_ptr.append(allocator, @intCast(v));
            break :new @intCast(v);
        };
    }
    return first;
}

/// Between two vertexes: the same, to the last bit, whichever comes first.
/// `amount`: 0 straight, 1 as round as the normals say; `most`: Middle's
pub fn between(a: Vec3, na: Vec3, b: Vec3, nb: Vec3, amount: f32, most: f32) Vec3 {
    const d: Vec3 = .{ b[0] - a[0], b[1] - a[1], b[2] - a[2] };
    // nothing from normals that face away from each other
    const turn = std.math.clamp(dot(na, nb) * 2, 0, 1);
    const k = 0.125 * amount * turn;
    const out_a = dot(d, na) * k;
    const out_b = -dot(d, nb) * k;
    var out: Vec3 = undefined;
    for (&out, na, nb) |*x, ya, yb| x.* = ya * out_a + yb * out_b;
    const far2 = dot(out, out);
    const limit2 = most * most * dot(d, d);
    const less: f32 = if (limit2 < far2) @sqrt(limit2 / far2) else 1;
    var p: Vec3 = undefined;
    for (&p, a, b, out) |*x, xa, xb, o| x.* = (xa + xb) * 0.5 - o * less;
    return p;
}

fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// How round at a distance (at a field of view of 90 degrees): all near, then
/// less and less, so that nothing jumps where it ends
pub fn amountAt(distance: f32) f32 {
    const near = 250;
    const far = 400;
    return std.math.clamp((far - distance) / (far - near), 0, 1);
}

// ---- the surfaces that were drawn --------------------------------------------

var meshes: std.AutoHashMapUnmanaged(usize, ?*Mesh) = .empty;

/// The surface's, made when it is first asked for
pub fn get(surface: usize, st: []align(1) const [2]f32, frames: []align(1) const Vertex, triangles: []align(1) const [3]c_int, max_vertexes: usize, max_indexes: usize) ?*const Mesh {
    const entry = meshes.getOrPut(gpa, surface) catch return null;
    if (!entry.found_existing)
        entry.value_ptr.* = Mesh.init(st, frames, triangles, max_vertexes, max_indexes) catch null;
    return entry.value_ptr.*;
}

/// The models go
pub fn forget() void {
    var it = meshes.valueIterator();
    while (it.next()) |m| if (m.*) |x| x.deinit();
    meshes.clearAndFree(gpa);
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

fn packed_(p: Vec3, n: Vec3) Vertex {
    const length = @sqrt(dot(n, n));
    const turn = 256.0 / std.math.tau;
    const lng: u8 = @truncate(@as(u32, @trunc(std.math.acos(std.math.clamp(n[2] / length, -1, 1)) * turn + 0.5)));
    const lat: u8 = @truncate(@as(u32, @trunc(@mod(std.math.atan2(n[1], n[0]), std.math.tau) * turn + 0.5)));
    var v: Vertex = undefined;
    for (v[0..3], p) |*to, x| to.* = @trunc(@round(x));
    v[3] = @bitCast(@as(u16, lat) << 8 | lng);
    return v;
}

const Model = struct {
    st: std.ArrayListUnmanaged([2]f32) = .empty,
    frames: [2]std.ArrayListUnmanaged(Vertex) = @splat(.empty),
    all: std.ArrayListUnmanaged(Vertex) = .empty,
    triangles: std.ArrayListUnmanaged([3]c_int) = .empty,

    fn deinit(m: *Model) void {
        m.st.deinit(gpa);
        for (&m.frames) |*f| f.deinit(gpa);
        m.all.deinit(gpa);
        m.triangles.deinit(gpa);
    }

    fn vertex(m: *Model, a: Vertex, b: Vertex) !c_int {
        try m.st.append(gpa, .{ @floatFromInt(m.st.items.len), @floatFromInt(m.st.items.len * 3) });
        try m.frames[0].append(gpa, a);
        try m.frames[1].append(gpa, b);
        return @intCast(m.st.items.len - 1);
    }

    fn mesh(m: *Model, max_vertexes: usize, max_indexes: usize) !?*Mesh {
        m.all.clearRetainingCapacity();
        for (&m.frames) |*f| try m.all.appendSlice(gpa, f.items);
        return Mesh.init(m.st.items, m.all.items, m.triangles.items, max_vertexes, max_indexes);
    }
};

/// What surface.zig makes of it
fn placeIn(p: *const Part, frame: []const Vertex, i: u16, amount: f32) Vec3 {
    if (i < p.old.len) return placeOf(frame[p.old[i]]);
    const m = p.middles[i - p.old.len];
    return between(placeOf(frame[m.a]), normalOf(frame[m.a]), placeOf(frame[m.b]), normalOf(frame[m.b]), amount * m.bend, m.most);
}

/// A ball of `round` by `rows` with vertexes split at random, by the texture or
/// by the normal, and in the second frame out of shape
fn ball(r: std.Random, round: usize, rows: usize, split: bool) !Model {
    var m: Model = .{};
    errdefer m.deinit();
    var points: [400][2]Vertex = undefined;
    for (0..rows + 1) |y| for (0..round) |x| {
        const up = std.math.pi * @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(rows));
        const at = std.math.tau * @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(round));
        var n: Vec3 = .{ @sin(up) * @cos(at), @sin(up) * @sin(at), @cos(up) };
        if (y == 0 or y == rows) n = .{ 0, 0, if (y == 0) 1 else -1 };
        const p: Vec3 = .{ n[0] * 1000, n[1] * 1000, n[2] * 1000 };
        // (the poles are one point each)
        const by: f32 = if (y == 0 or y == rows) 1 else 0.7 + 0.6 * r.float(f32);
        points[y * round + x] = .{ packed_(p, n), packed_(.{ p[0] * by, p[1] * by, p[2] }, n) };
    };
    for (0..rows) |y| for (0..round) |x| {
        const a = y * round + x;
        const b = y * round + (x + 1) % round;
        for ([2][3]usize{ .{ a, a + round, b + round }, .{ a, b + round, b } }, 0..) |t, half| {
            if (half == 0 and y == rows - 1 or half == 1 and y == 0) continue;
            var three: [3]c_int = undefined;
            for (&three, t) |*to, i| {
                var v = points[i];
                if (split and r.uintLessThan(u8, 5) == 0) for (&v) |*one| {
                    // (in one of the frames only, too)
                    if (r.boolean()) one[3] = @bitCast(r.int(u16));
                };
                to.* = try m.vertex(v[0], v[1]);
            }
            try m.triangles.append(gpa, three);
        }
    };
    return m;
}

test "a closed model stays closed, whatever its vertexes are and however it moves" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    var bent: usize = 0;
    var straight: usize = 0;
    for (0..200) |_| {
        var model = try ball(r, 4 + r.uintLessThan(usize, 12), 3 + r.uintLessThan(usize, 12), r.boolean());
        defer model.deinit();
        const max_vertexes = 20 + r.uintLessThan(usize, 1000);
        const m = (try model.mesh(max_vertexes, 6000)) orelse continue;
        defer m.deinit();
        for (&model.frames) |*frame| for ([_]f32{ 0.3, 1 }) |amount| {
            // each edge is there as often in one direction as in the other
            var edges: std.AutoHashMapUnmanaged([6]u32, i32) = .empty;
            defer edges.deinit(gpa);
            for (m.parts) |*p| {
                try testing.expect(p.st.len < max_vertexes and p.indexes.len < 6000);
                try testing.expectEqual(p.st.len, p.old.len + p.middles.len);
                bent += p.middles.len;
                straight += p.old.len;
                var i: usize = 0;
                while (i < p.indexes.len) : (i += 3) for (0..3) |k| {
                    // (0 and -0 are one place)
                    const a: Vec3 = placeIn(p, frame.items, p.indexes[i + k], amount);
                    const b: Vec3 = placeIn(p, frame.items, p.indexes[i + (k + 1) % 3], amount);
                    const from: [3]u32 = @bitCast(@as(@Vector(3, f32), a) + @as(@Vector(3, f32), @splat(0)));
                    const to: [3]u32 = @bitCast(@as(@Vector(3, f32), b) + @as(@Vector(3, f32), @splat(0)));
                    const forward = std.mem.order(u32, &from, &to) == .lt;
                    const e = try edges.getOrPutValue(gpa, if (forward) from ++ to else to ++ from, 0);
                    e.value_ptr.* += if (forward) 1 else -1;
                };
            }
            var it = edges.valueIterator();
            while (it.next()) |n| try testing.expectEqual(0, n.*);
        };
    }
    try testing.expect(10000 < bent and 10000 < straight);
}

test "a pipe gets rounder, and no wider than round" {
    var model: Model = .{};
    defer model.deinit();
    const sides = 8;
    for (0..sides) |i| {
        var four: [4]c_int = undefined;
        for (&four, [4][2]usize{ .{ i, 0 }, .{ i + 1, 0 }, .{ i + 1, 1 }, .{ i, 1 } }) |*to, x| {
            const at = std.math.tau * @as(f32, @floatFromInt(x[0] % sides)) / sides;
            const v = packed_(.{ @cos(at) * 1000, @sin(at) * 1000, @floatFromInt(x[1] * 900) }, .{ @cos(at), @sin(at), 0 });
            to.* = try model.vertex(v, v);
        }
        try model.triangles.append(gpa, .{ four[0], four[1], four[2] });
        try model.triangles.append(gpa, .{ four[0], four[2], four[3] });
    }
    const m = (try model.mesh(1000, 6000)).?;
    defer m.deinit();
    try testing.expectEqual(1, m.parts.len);
    const p = &m.parts[0];
    // the sides' diagonals bend; the ends are open, and what is along the pipe is straight
    try testing.expectEqual(sides, p.middles.len);
    try testing.expectEqual(sides * 4 * 3, p.indexes.len);
    for (0..p.middles.len) |i| {
        const at = placeIn(p, model.frames[0].items, @intCast(p.old.len + i), 1);
        const radius = @sqrt(at[0] * at[0] + at[1] * at[1]);
        // 924 without, 1000 if it were round
        try testing.expect(950 < radius and radius <= 1001);
        const mid = p.middles[i];
        for (0..2) |k| try testing.expectEqual((model.st.items[mid.a][k] + model.st.items[mid.b][k]) / 2, p.st[p.old.len + i][k]);
    }
    for (p.old, p.st[0..p.old.len]) |v, st| try testing.expectEqual(model.st.items[v], st);
}

test "a box with soft shading and a flat sheet stay as they are" {
    for ([_]bool{ true, false }) |box| {
        var model: Model = .{};
        defer model.deinit();
        var corners: [8]c_int = undefined;
        for (&corners, 0..) |*to, i| {
            const s: Vec3 = .{ if (i & 1 != 0) 1 else -1, if (i & 2 != 0) 1 else -1, if (i & 4 != 0) 1 else -1 };
            const v = packed_(.{ s[0] * 300, s[1] * 300, if (box) s[2] * 300 else 0 }, if (box) s else .{ 0, 0, 1 });
            to.* = try model.vertex(v, v);
        }
        for ([_][4]u8{ .{ 0, 2, 3, 1 }, .{ 4, 5, 7, 6 }, .{ 0, 1, 5, 4 }, .{ 2, 6, 7, 3 }, .{ 0, 4, 6, 2 }, .{ 1, 3, 7, 5 } }) |q| {
            try model.triangles.append(gpa, .{ corners[q[0]], corners[q[1]], corners[q[2]] });
            try model.triangles.append(gpa, .{ corners[q[0]], corners[q[2]], corners[q[3]] });
        }
        try testing.expectEqual(null, try model.mesh(1000, 6000));
    }
}

test "a triangle's pieces cover it once, facing the same way" {
    const at = [6][2]f32{ .{ 0, 0 }, .{ 4, 0 }, .{ 0, 4 }, .{ 2, 0 }, .{ 2, 2 }, .{ 0, 2 } };
    for (0..8) |bits| {
        const has = [3]bool{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
        const list = pieces(has[0], has[1], has[2]);
        try testing.expectEqual((1 + @popCount(bits)) * 3, list.len);
        var area: f32 = 0;
        var i: usize = 0;
        while (i < list.len) : (i += 3) {
            const a = at[list[i]];
            const b = at[list[i + 1]];
            const d = at[list[i + 2]];
            const twice = (b[0] - a[0]) * (d[1] - a[1]) - (b[1] - a[1]) * (d[0] - a[0]);
            try testing.expect(0 < twice);
            area += twice;
        }
        try testing.expectEqual(16, area);
        for (list) |k| try testing.expect(k < 3 or has[k - 3]);
    }
}

test "a damaged model stays as it is" {
    var prng: std.Random.DefaultPrng = .init(3);
    for ([_]c_int{ -1, std.math.minInt(c_int), 100000, std.math.maxInt(c_int) }) |bad| {
        var model = try ball(prng.random(), 8, 6, false);
        defer model.deinit();
        model.triangles.items[5][1] = bad;
        try testing.expectEqual(null, try model.mesh(1000, 6000));
        model.triangles.items[5][1] = @intCast(model.st.items.len);
        try testing.expectEqual(null, try model.mesh(1000, 6000));
    }
}

test "too small a batch, and nothing at all" {
    var prng: std.Random.DefaultPrng = .init(2);
    var model = try ball(prng.random(), 8, 6, false);
    defer model.deinit();
    try testing.expectEqual(null, try model.mesh(3, 6000));
    try testing.expectEqual(null, try Mesh.init(&.{}, &.{}, &.{}, 1000, 6000));
}

test "less with the distance, without a jump" {
    try testing.expectEqual(1, amountAt(0));
    try testing.expectEqual(1, amountAt(250));
    try testing.expectEqual(0.5, amountAt(325));
    try testing.expectEqual(0, amountAt(400));
    try testing.expectEqual(0, amountAt(5000));
}
