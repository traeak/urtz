//! Route files for a map as it stands.  Some maps have walls for some game types
//! only (func_wall and others with a "gametype"), but a route file has them all or
//! none, so in other game types bots think that ways are shut which are open.
//! A file for just those walls that are missing now has their numbers in its
//! name, hashed: maps/ut4_sanc_walls_1a2b3c4d.aas.  Without one it's the map's own.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");

/// The next "..." in a map's entities, or { or }; null at the end or if it's broken
fn next(text: *[]const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, text.*, " \t\r\n");
    if (t.len == 0) return null;
    var end: usize = 1;
    if (t[0] == '"') {
        end = std.mem.findScalarPos(u8, t, 1, '"') orelse return null;
        text.* = t[end + 1 ..];
        return t[1..end];
    }
    if (t[0] != '{' and t[0] != '}') return null;
    text.* = t[end..];
    return t[0..end];
}

pub const Missing = struct {
    count: u32 = 0,
    hash: std.hash.Fnv1a_32 = .init(),

    fn add(m: *Missing, model: u32) void {
        var buf: [16]u8 = undefined;
        m.hash.update(std.fmt.bufPrint(&buf, "{d} ", .{model}) catch unreachable);
        m.count += 1;
    }
};

/// Of the walls that a map has for some game types, those that aren't there, in
/// the map's order.  `there` says of a model of the map's whether something has it
pub fn missing(all: []const u8, there: *const fn (u32) bool) Missing {
    var m: Missing = .{};
    var rest = all;
    while (next(&rest)) |open| {
        if (open.len == 0 or open[0] != '{') break;
        var wall = false;
        var for_some = false;
        var model: ?u32 = null;
        while (next(&rest)) |key| {
            if (key.len == 1 and key[0] == '}') break;
            const value = next(&rest) orelse return m;
            if (std.ascii.eqlIgnoreCase(key, "classname")) wall = std.mem.startsWith(u8, value, "func_");
            if (std.ascii.eqlIgnoreCase(key, "gametype")) for_some = true;
            if (std.ascii.eqlIgnoreCase(key, "model") and 1 < value.len and value[0] == '*')
                model = std.fmt.parseInt(u32, value[1..], 10) catch null;
        }
        if (wall and for_some) if (model) |n| if (!there(n)) m.add(n);
    }
    return m;
}

fn inGame(model: u32) bool {
    var i: c_int = 0;
    while (i < c.sv.num_entities) : (i += 1) {
        const ent: *const c.sharedEntity_t = c.SV_GentityNum(i);
        if (ent.r.linked != 0 and ent.r.bmodel != 0 and ent.s.modelindex == model) return true;
    }
    return false;
}

/// (the tests' game has no walls)
pub var entities: *const fn () callconv(.c) [*c]u8 = c.CM_EntityString;

var name: [c.MAX_QPATH]u8 = undefined;

/// What the bot library is to load instead of `map`; the game has spawned by then
pub fn forMap(map: [*c]u8) [*c]u8 {
    if (map == null) return map;
    const text = entities();
    if (text == null) return map;
    const m = missing(std.mem.span(@as([*:0]const u8, @ptrCast(text))), inGame);
    if (m.count == 0) return map;
    var path: [c.MAX_QPATH]u8 = undefined;
    const of = std.mem.span(@as([*:0]const u8, @ptrCast(map)));
    var hash = m.hash;
    const file = std.fmt.bufPrintSentinel(&path, "maps/{s}_walls_{x:0>8}.aas", .{ of, hash.final() }, 0) catch return map;
    if (c.FS_ReadFile(file.ptr, null) <= 0) {
        c.Com_DPrintf("%d walls of %s are missing in this game type, but there is no %s for the bots\n", cast(c_int, m.count), map, file.ptr);
        return map;
    }
    const base = file["maps/".len .. file.len - ".aas".len];
    @memcpy(name[0..base.len], base);
    name[base.len] = 0;
    return &name;
}

const testing = std.testing;

test "the walls a game type lacks" {
    const none = struct {
        fn there(_: u32) bool {
            return false;
        }
    }.there;
    const second = struct {
        fn there(n: u32) bool {
            return n == 2;
        }
    }.there;
    const map =
        \\{
        \\"classname" "worldspawn"
        \\"gametype" "4"
        \\}
        \\{ "model" "*1" "classname" "func_wall" "gametype" "4" }
        \\{ "classname" "func_door" "model" "*3" }
        \\{ "GameType" "78" "classname" "func_wall" "model" "*2" }
        \\{ "classname" "trigger_hurt" "gametype" "4" "model" "*4" }
        \\{ "classname" "func_wall" "gametype" "4" }
        \\{ "classname" "func_wall" "gametype" "4" "model" "*x" }
    ;
    const both = missing(map, none);
    const one = missing(map, second);
    try testing.expectEqual(2, both.count);
    try testing.expectEqual(1, one.count);
    // (what bots-tools' builder has for them)
    var a = both.hash;
    var b = one.hash;
    try testing.expectEqual(std.hash.Fnv1a_32.hash("1 2 "), a.final());
    try testing.expectEqual(std.hash.Fnv1a_32.hash("1 "), b.final());
    // cut off anywhere: no more than what was whole
    for (0..map.len) |n| try testing.expect(missing(map[0..n], none).count <= 2);
}
