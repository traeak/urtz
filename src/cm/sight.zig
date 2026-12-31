//! Whether a player can be seen past the map's walls, for sv_antiWallhack
//! (src/server/hide.zig).
//!
//! Only walls that hide what is behind them for certain count: solid brushes
//! that light doesn't pass (surfaceparm trans), seen from a side that is
//! drawn, and without a texture that may have holes or be glass, which the
//! maps' shader scripts say.  Curved surfaces, doors and models never hide
//! anyone.  Where it isn't clear, a player counts as seen.
const std = @import("std");
const cast = @import("cast").cast;
const load = @import("load.zig");

extern fn FS_ReadFile(qpath: [*:0]const u8, buffer: *?*anyopaque) c_int;
extern fn FS_FreeFile(buffer: ?*anyopaque) void;
extern fn FS_ListFiles(directory: [*:0]const u8, extension: [*:0]const u8, count: *c_int) ?[*]?[*:0]u8;
extern fn FS_FreeFileList(list: ?[*]?[*:0]u8) void;

const vec3 = [3]f32;
const gpa = std.heap.c_allocator;

const contents_solid = 1;
const contents_translucent = 0x20000000;
const surf_sky = 0x4;
const surf_nodraw = 0x80;

fn dot(a: vec3, b: vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn between(a: vec3, b: vec3, t: f32) vec3 {
    var p: vec3 = undefined;
    for (&p, a, b) |*x, from, to| x.* = from + (to - from) * t;
    return p;
}

// ---- which textures can be seen through --------------------------------------

/// Reads a shader script's words; "" at its end.
const Words = struct {
    text: []const u8,
    at: usize = 0,

    fn next(w: *Words) []const u8 {
        const t = w.text;
        while (w.at < t.len) {
            if (t[w.at] <= ' ') {
                w.at += 1;
            } else if (std.mem.startsWith(u8, t[w.at..], "//")) {
                w.at = std.mem.findScalarPos(u8, t, w.at, '\n') orelse t.len;
            } else if (std.mem.startsWith(u8, t[w.at..], "/*")) {
                w.at = if (std.mem.findPos(u8, t, w.at + 2, "*/")) |end| end + 2 else t.len;
            } else break;
        }
        if (t.len <= w.at) return "";
        const start = w.at;
        if (t[start] == '"') {
            const end = std.mem.findScalarPos(u8, t, start + 1, '"') orelse t.len;
            w.at = @min(end + 1, t.len);
            return t[start + 1 .. end];
        }
        w.at += 1;
        if (t[start] != '{' and t[start] != '}') {
            while (w.at < t.len and ' ' < t[w.at] and t[w.at] != '{' and t[w.at] != '}') w.at += 1;
        }
        return t[start..w.at];
    }
};

fn is(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// The rest of a shader after its first {: whether what is behind it may show.
fn mayShow(words: *Words) bool {
    var depth: usize = 1;
    var stages: usize = 0;
    var shows = false;
    while (depth != 0) {
        const word = words.next();
        if (word.len == 0) return true; // it isn't whole
        if (is(word, "{")) {
            depth += 1;
            if (depth == 2) stages += 1;
        } else if (is(word, "}")) {
            depth -= 1;
        } else if (is(word, "alphaFunc") or is(word, "deformVertexes") or is(word, "portal")) {
            shows = true;
        } else if (stages == 1 and is(word, "blendFunc")) {
            // what the first stage is mixed with is what was there before
            const from = words.next();
            if (!is(from, "GL_ONE") or !is(words.next(), "GL_ZERO")) shows = true;
        }
    }
    return shows or stages == 0;
}

/// Marks those of the map's textures that a script says may be seen through.
/// Which of two scripts for one texture is used doesn't matter: either is enough.
pub fn scanScript(text: []const u8, map: *const load.ClipMap, through: []bool) void {
    var words: Words = .{ .text = text };
    while (true) {
        const name = words.next();
        if (name.len == 0) return;
        if (is(name, "{") or is(name, "}")) continue;
        const after = words.at;
        if (!is(words.next(), "{")) {
            words.at = after; // not a shader's name, then
            continue;
        }
        if (!mayShow(&words)) continue;
        for (through, map.shaders.?[0..through.len]) |*t, *shader| {
            if (is(std.mem.sliceTo(&shader.shader, 0), name)) t.* = true;
        }
    }
}

// ---- the walls that hide -----------------------------------------------------

/// Whether each brush of the map hides what is behind it
var hiding: []bool = &.{};
/// the map `hiding` is about
var known: struct { name: [64]u8 = @splat(0), brushes: ?*const anyopaque = null } = .{};
/// what blocked lately, the last first: one of these blocks the next line too,
/// more often than not.  Between two players it is mostly still the same wall
/// as in the last snapshot, so each viewer has their own for each other.
var lately: *Lately = &anyone;
const Lately = [6]u32;
var anyone: Lately = @splat(0);
var pairs: [players][players]Lately = @splat(@splat(@splat(0)));
const players = 64;

fn remember(wall: usize) void {
    const brush = cast(u32, wall);
    var i: usize = 0;
    while (i < lately.len - 1 and lately[i] != brush) i += 1;
    while (0 < i) : (i -= 1) lately[i] = lately[i - 1];
    lately[0] = brush;
}

fn hides(brush: *const load.Brush, through: []const bool) bool {
    if (brush.contents & contents_solid == 0 or brush.contents & contents_translucent != 0) return false;
    if (brush.numsides < 4) return false;
    for (brush.sides.?[0..cast(usize, brush.numsides)]) |side| {
        if (side.surfaceFlags & surf_sky != 0) return false;
        if (side.surfaceFlags & surf_nodraw != 0) continue;
        if (side.shaderNum < 0 or cast(c_int, through.len) <= side.shaderNum) return false;
        if (through[cast(usize, side.shaderNum)]) return false;
    }
    return true;
}

fn scanScripts(map: *const load.ClipMap, through: []bool) void {
    var count: c_int = 0;
    const files = FS_ListFiles("scripts", ".shader", &count) orelse return;
    defer FS_FreeFileList(files);
    for (files[0..cast(usize, @max(count, 0))]) |file| {
        var path: [128]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&path, "scripts/{s}", .{std.mem.sliceTo(file orelse continue, 0)}, 0) catch continue;
        var data: ?*anyopaque = null;
        const len = FS_ReadFile(name.ptr, &data);
        if (data == null) continue;
        defer FS_FreeFile(data);
        if (0 < len) scanScript(@as([*]const u8, @ptrCast(data.?))[0..cast(usize, len)], map, through);
    }
}

/// A side of a wall that hides, with its plane at hand
const Side = struct { normal: vec3, dist: f32, drawn: bool };
var all_sides: []Side = &.{};

const Wall = struct {
    first: u32 = 0,
    count: u32 = 0,

    fn sides(wall: Wall) []const Side {
        return all_sides[wall.first..][0..wall.count];
    }
};
/// for each brush; one that doesn't hide has no sides here
var walls: []Wall = &.{};

/// Puts the sides of the walls that hide next to each other
fn pack(map: *const load.ClipMap) bool {
    gpa.free(walls);
    walls = &.{};
    gpa.free(all_sides);
    all_sides = &.{};
    var count: usize = 0;
    const brushes = map.brushes.?[0..hiding.len];
    for (brushes, hiding) |*brush, h| {
        if (h) count += cast(usize, brush.numsides);
    }
    all_sides = gpa.alloc(Side, count) catch return false;
    walls = gpa.alloc(Wall, hiding.len) catch return false;
    var at: usize = 0;
    for (walls, brushes, hiding) |*wall, *brush, h| {
        wall.* = .{};
        if (!h) continue;
        wall.* = .{ .first = cast(u32, at), .count = cast(u32, brush.numsides) };
        for (brush.sides.?[0..wall.count]) |side| {
            const plane = side.plane.?;
            all_sides[at] = .{ .normal = plane.normal, .dist = plane.dist, .drawn = side.surfaceFlags & surf_nodraw == 0 };
            at += 1;
        }
    }
    return true;
}

/// Finds the walls of a new map that hide.  False: there is no telling.
fn ready(map: *const load.ClipMap) bool {
    if (map.numBrushes <= 0 or map.numNodes <= 0 or map.numShaders <= 0) return false;
    const count = cast(usize, map.numBrushes);
    if (known.brushes == @as(?*const anyopaque, map.brushes) and hiding.len == count and std.mem.eql(u8, &known.name, &map.name)) return true;

    gpa.free(hiding);
    hiding = &.{};
    const through = gpa.alloc(bool, cast(usize, map.numShaders)) catch return false;
    defer gpa.free(through);
    @memset(through, false);
    scanScripts(map, through);
    hiding = gpa.alloc(bool, count) catch return false;
    for (hiding, map.brushes.?[0..count]) |*h, *brush| h.* = hides(brush, through);
    if (!pack(map)) {
        gpa.free(hiding);
        hiding = &.{};
        return false;
    }
    known = .{ .name = map.name, .brushes = map.brushes };
    anyone = @splat(0);
    pairs = @splat(@splat(@splat(0)));
    return true;
}

// ---- lines -------------------------------------------------------------------

/// Whether the line goes into the wall by a side that is drawn, from outside.
fn blocks(wall: Wall, from: vec3, to: vec3) bool {
    var enter: f32 = 0;
    var leave: f32 = 1;
    var drawn = false;
    for (wall.sides()) |side| {
        const d1 = dot(from, side.normal) - side.dist;
        const d2 = dot(to, side.normal) - side.dist;
        if (0 < d1 and 0 <= d2) return false;
        if (d1 <= 0 and d2 <= 0) continue;
        const f = d1 / (d1 - d2);
        if (d2 < d1) {
            if (enter < f) {
                enter = f;
                drawn = side.drawn;
            }
        } else leave = @min(leave, f);
    }
    return enter + 0.00001 < leave and drawn; // (not drawn if it starts inside)
}

const Line = struct {
    map: *const load.ClipMap,
    from: vec3,
    to: vec3,

    fn blockedIn(line: *const Line, start: c_int, a: vec3, b: vec3) bool {
        const map = line.map;
        var num = start;
        var from = a;
        while (0 <= num) {
            const node = &map.nodes.?[cast(usize, num)];
            const plane = node.plane.?;
            const d1 = dot(from, plane.normal) - plane.dist;
            const d2 = dot(b, plane.normal) - plane.dist;
            const pad = 0.125;
            if (pad <= d1 and pad <= d2) {
                num = node.children[0];
            } else if (d1 < -pad and d2 < -pad) {
                num = node.children[1];
            } else {
                // the side it starts on, then the other, each a little over the plane
                const first: usize = @intFromBool(d1 < d2);
                const length = @abs(d1 - d2);
                if (length < 2 * pad) {
                    if (line.blockedIn(node.children[first], from, b)) return true;
                } else {
                    const middle = std.math.clamp(@abs(d1) / length, 0, 1);
                    const over = pad / length;
                    if (line.blockedIn(node.children[first], from, between(from, b, @min(middle + over, 1)))) return true;
                    from = between(from, b, @max(middle - over, 0));
                }
                num = node.children[1 - first];
            }
        }
        const leaf = &map.leafs.?[cast(usize, -1 - num)];
        if (leaf.numLeafBrushes <= 0) return false;
        for (map.leafbrushes.?[cast(usize, leaf.firstLeafBrush)..][0..cast(usize, leaf.numLeafBrushes)]) |n| {
            const i = cast(usize, n);
            if (hiding.len <= i or !hiding[i]) continue;
            if (blocks(walls[i], line.from, line.to)) {
                remember(i);
                return true;
            }
        }
        return false;
    }
};

fn blocked(map: *const load.ClipMap, from: vec3, to: vec3) bool {
    for (lately, 0..) |i, n| {
        if (hiding.len <= i or !hiding[i] or !blocks(walls[i], from, to)) continue;
        if (n != 0) remember(i);
        return true;
    }
    const line: Line = .{ .map = map, .from = from, .to = to };
    return line.blockedIn(0, from, to);
}

/// Whether this one wall hides all of the box: what is behind something convex
/// is convex too, so the box's corners say it.  All sides that face the eye
/// have to be drawn, as a line between those to the corners may use any.
fn covers(wall: Wall, eye: vec3, mins: vec3, maxs: vec3) bool {
    for (wall.sides()) |side| {
        if (!side.drawn and 0 < dot(eye, side.normal) - side.dist) return false;
    }
    const a = mins;
    const b = maxs;
    return @reduce(.And, Places.blocksEach(wall, eye, .{
        .{ a[0], a[0], a[0], a[0], b[0], b[0], b[0], b[0] },
        .{ a[1], a[1], b[1], b[1], a[1], a[1], b[1], b[1] },
        .{ a[2], b[2], a[2], b[2], a[2], b[2], a[2], b[2] },
    }));
}

/// Whether a wall that hides is between two places
pub fn lineBlocked(map: *const load.ClipMap, from: vec3, to: vec3) bool {
    return ready(map) and blocked(map, from, to);
}

/// Places that lines from one eye go to.  A wall that blocks one of the lines
/// blocks many of them, and is tried against all at once.
const Places = struct {
    at: [3][most]f32 = undefined,
    count: usize = 0,

    const N = 8;
    const V = @Vector(N, f32);
    const most = (steps_max + 1) * (steps_max + 1) + N;

    var all: Places = .{};

    fn add(places: *Places, p: vec3) void {
        for (&places.at, p) |*list, x| list[places.count] = x;
        places.count += 1;
    }

    /// Leaves out those whose lines this wall blocks, as blocks() has it.
    fn without(places: *Places, wall: Wall, eye: vec3) void {
        const count = places.count;
        if (count == 0) return;
        // (whole vectors: the last place again)
        for (&places.at) |*list| @memset(list[count..][0..N], list[count - 1]);
        var kept: usize = 0;
        var i: usize = 0;
        while (i < count) : (i += N) {
            const to = [3]V{ places.at[0][i..][0..N].*, places.at[1][i..][0..N].*, places.at[2][i..][0..N].* };
            const stopped: [N]bool = blocksEach(wall, eye, to);
            for (0..@min(N, count - i)) |n| {
                if (stopped[n]) continue;
                for (&places.at) |*list| list[kept] = list[i + n];
                kept += 1;
            }
        }
        places.count = kept;
    }

    fn blocksEach(wall: Wall, from: vec3, to: [3]V) @Vector(N, bool) {
        const none: V = @splat(0);
        var enter: V = @splat(0);
        var leave: V = @splat(1);
        var drawn: @Vector(N, bool) = @splat(false);
        var past: @Vector(N, bool) = @splat(false);
        for (wall.sides()) |side| {
            const d1 = dot(from, side.normal) - side.dist;
            const n0: V = @splat(side.normal[0]);
            const n1: V = @splat(side.normal[1]);
            const n2: V = @splat(side.normal[2]);
            const d2 = to[0] * n0 + to[1] * n1 + to[2] * n2 - @as(V, @splat(side.dist));
            const d: V = @splat(d1);
            const f = d / (d - d2);
            if (0 < d1) {
                past = past | (none <= d2);
                if (@reduce(.And, past)) return @splat(false);
                const later = enter < f;
                enter = @select(f32, later, f, enter);
                drawn = @select(bool, later, @as(@Vector(N, bool), @splat(side.drawn)), drawn);
            } else {
                leave = @select(f32, none < d2, @min(leave, f), leave);
            }
        }
        return ~past & drawn & (enter + @as(V, @splat(0.00001)) < leave);
    }

    /// Whether the lines to all of them are blocked.  Forgets them.
    fn hidden(places: *Places, map: *const load.ClipMap, eye: vec3) bool {
        defer places.count = 0;
        // the wall that blocked the last line, before anything is looked for
        places.without(walls[lately[0]], eye);
        while (0 < places.count) {
            if (!blocked(map, eye, .{ places.at[0][0], places.at[1][0], places.at[2][0] })) return false;
            places.count -= 1;
            for (&places.at) |*list| list[0] = list[places.count];
            places.without(walls[lately[0]], eye);
        }
        return true;
    }
};

/// Whether nothing in the box can be seen from `eye`: lines to places all
/// over it, as it looks from there, are all blocked.  They are at most
/// `spacing` apart.
pub fn boxHidden(map: *const load.ClipMap, eye: vec3, mins: vec3, maxs: vec3, spacing: f32) bool {
    if (!ready(map)) return false;
    const middle = between(mins, maxs, 0.5);
    if (!blocked(map, eye, middle)) return false;
    if (covers(walls[lately[0]], eye, mins, maxs)) return true; // far quicker than what follows

    const to = [2]f32{ middle[0] - eye[0], middle[1] - eye[1] };
    const away = @sqrt(to[0] * to[0] + to[1] * to[1]);
    const ahead: [2]f32 = if (1 < away) .{ to[0] / away, to[1] / away } else .{ 1, 0 };
    const side = [2]f32{ -ahead[1], ahead[0] };
    const half = [2]f32{ (maxs[0] - mins[0]) / 2, (maxs[1] - mins[1]) / 2 };
    // how far the box goes to the side and ahead
    const wide = @abs(side[0]) * half[0] + @abs(side[1]) * half[1];
    const deep = @abs(ahead[0]) * half[0] + @abs(ahead[1]) * half[1];
    const high = maxs[2] - mins[2];

    const places = &Places.all;
    const columns = steps(2 * wide, spacing);
    const rows = steps(high, spacing);
    // the outermost first: a player comes into view by an edge
    for ([_]usize{ 0, columns }) |column| for (0..rows + 1) |row| {
        const s = across(column, columns, wide);
        places.add(.{ middle[0] + side[0] * s, middle[1] + side[1] * s, mins[2] + high * part(row, rows) });
    };
    if (!places.hidden(map, eye)) return false;
    for (1..columns) |column| for (0..rows + 1) |row| {
        const s = across(column, columns, wide);
        places.add(.{ middle[0] + side[0] * s, middle[1] + side[1] * s, mins[2] + high * part(row, rows) });
    };
    if (!places.hidden(map, eye)) return false;
    // from high above or far below, its top or bottom too
    if (0.3 * away < @abs(middle[2] - eye[2])) {
        const z = if (middle[2] < eye[2]) maxs[2] else mins[2];
        const lengths = steps(2 * deep, spacing);
        for (0..columns + 1) |column| for (0..lengths + 1) |along| {
            const s = across(column, columns, wide);
            const l = across(along, lengths, deep);
            places.add(.{ middle[0] + side[0] * s + ahead[0] * l, middle[1] + side[1] * s + ahead[1] * l, z });
        };
        if (!places.hidden(map, eye)) return false;
    }
    return true;
}

const steps_max = 64;

fn steps(length: f32, spacing: f32) usize {
    return cast(usize, @ceil(std.math.clamp(length / spacing, 1, steps_max)));
}

fn part(i: usize, n: usize) f32 {
    return cast(f32, i) / cast(f32, n);
}

fn across(i: usize, n: usize, half: f32) f32 {
    return half * (2 * part(i, n) - 1);
}

// ---- for the server ----------------------------------------------------------

/// Whose sight of whom is asked about from here on.  It changes no answers,
/// but how soon they are found.
export fn CM_SightBetween(viewer: c_int, other: c_int) void {
    const there = 0 <= viewer and viewer < players and 0 <= other and other < players;
    lately = if (there) &pairs[cast(usize, viewer)][cast(usize, other)] else &anyone;
}

export fn CM_SightLineBlocked(from: *const vec3, to: *const vec3) c_int {
    return @intFromBool(lineBlocked(&load.cm, from.*, to.*));
}

export fn CM_SightBoxHidden(eye: *const vec3, mins: *const vec3, maxs: *const vec3, spacing: f32) c_int {
    return @intFromBool(boxHidden(&load.cm, eye.*, mins.*, maxs.*, spacing));
}
