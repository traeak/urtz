//! Hints over the game's view, both off unless asked for.  cl_damageHint: an arc on a ring around the
//! crosshair for each hit, on the side the shot came from (the top is ahead,
//! the bottom behind); it stays on that side of the world as the view turns,
//! and fades.
//!
//! The game sends which way the shot flew with the player's state
//! (damageYaw, 256 to the circle), and 255 with a damagePitch of 255 for
//! damage from nowhere, such as bleeding.  Two hits in a row with the same
//! direction and damage can look like one: damageEvent only counts the hits
//! that made the player cry out.
//!
//! cl_soundHint: marks on two rings outside of that one, white for steps and
//! yellow for shots, on the side they are heard from, with a tick outside
//! for well above and inside for well below.  Only what the mixer plays loud
//! enough to be heard, never one's own, and only to a sixteenth of the circle.
//! 1: enemies' only; 2: teammates' too, so that a mark doesn't tell who is an
//! enemy.  A server decides with sv_soundHints: 0 forbids the marks, 2 has
//! them show everyone for those who use them.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");

const Hit = struct {
    /// where the shot came from, in the map: a unit vector
    from: [2]f32,
    /// 0 to 1
    strength: f32,
    time: c_int,
};

/// What the player's state says of the last damage
const Damage = struct {
    event: c_int = 0,
    yaw: c_int = 0,
    pitch: c_int = 0,
    count: c_int = 0,
};

/// ms a hint is shown, the last part of it fading
const shown = 1500;
const fading = 1000;
/// a hit this close to another's side (a cosine) is shown as the same
const same_side = 0.966;

pub const Hits = struct {
    list: [8]?Hit = @splat(null),
    last: Damage = .{},
    client: c_int = -1,
    time: c_int = 0,

    /// The state of the player whose view it is
    pub fn see(h: *Hits, client: c_int, damage: Damage, time: c_int) void {
        // another player's view, or another match or demo
        if (client != h.client or time < h.time) h.* = .{ .last = damage, .client = client };
        h.time = time;
        for (&h.list) |*slot| if (slot.*) |hit| {
            if (shown <= time -% hit.time) slot.* = null;
        };
        if (std.meta.eql(damage, h.last)) return;
        h.last = damage;
        if (damage.count <= 0 or (damage.yaw == 255 and damage.pitch == 255)) return;
        const flight = cast(f32, damage.yaw) * (std.math.tau / 256.0);
        h.add(.{
            .from = .{ -@cos(flight), -@sin(flight) },
            .strength = 0.4 + 0.6 * @min(cast(f32, damage.count) / 50.0, 1),
            .time = time,
        });
    }

    fn add(h: *Hits, hit: Hit) void {
        var place: usize = 0;
        for (h.list, 0..) |slot, i| {
            const old = slot orelse {
                if (h.list[place] != null) place = i;
                continue;
            };
            if (same_side <= old.from[0] * hit.from[0] + old.from[1] * hit.from[1]) {
                h.list[i] = hit;
                return;
            }
            if (h.list[place]) |oldest| if (old.time < oldest.time) {
                place = i;
            };
        }
        h.list[place] = hit;
    }
};

/// Where `from` is on the ring: right and down on the screen.  `left` is the
/// view's left, which is level even when the view is straight up or down.
fn onRing(from: [2]f32, left: [2]f32) [2]f32 {
    const length = @sqrt(left[0] * left[0] + left[1] * left[1]);
    if (length < 0.001) return .{ 0, -1 };
    const l = [2]f32{ left[0] / length, left[1] / length };
    const ahead = from[0] * l[1] - from[1] * l[0];
    return .{ -(from[0] * l[0] + from[1] * l[1]), -ahead };
}

fn alphaAt(hit: Hit, time: c_int) f32 {
    const rest = cast(f32, shown - (time -% hit.time)) / fading;
    return hit.strength * std.math.clamp(rest, 0, 1);
}

/// The half width (a tangent) and radii of the screen's height
const Arc = struct { half_width: f32, inner: f32, outer: f32 };
const damage_arc: Arc = .{ .half_width = 0.42, .inner = 0.165, .outer = 0.185 };
const sound_rings = [2]f32{ 0.207, 0.237 };

/// Thinner to its ends
fn inArc(arc: Arc, x: f32, y: f32, middle: [2]f32, height: f32) bool {
    const along = x * middle[0] + y * middle[1];
    if (along <= 0) return false;
    const across = @abs(x * middle[1] - y * middle[0]) / along;
    if (arc.half_width <= across) return false;
    const end = across / arc.half_width;
    const r = @sqrt(x * x + y * y) / height;
    return arc.inner <= r and r < arc.inner + (arc.outer - arc.inner) * (1 - end * end * 0.8);
}

/// The sounds heard from each side of the map, of each kind
const Sounds = struct {
    const Kind = enum { step, shot };
    const sides = 16;
    const Heard = struct { loud: f32, height: i2, time: c_int };
    const lasts = 600;

    heard: [2][sides]?Heard = @splat(@splat(null)),
    client: c_int = -1,
    time: c_int = 0,

    fn at(s: *Sounds, client: c_int, time: c_int) void {
        if (client != s.client or time < s.time) s.* = .{ .client = client };
        s.time = time;
    }

    /// `from` is relative to the listener
    fn hear(s: *Sounds, kind: Kind, from: [3]f32, loud: f32) void {
        if (loud <= 0) return;
        const flat = @sqrt(from[0] * from[0] + from[1] * from[1]);
        const turn = std.math.atan2(from[1], from[0]) * (cast(f32, sides) / std.math.tau);
        const side = cast(usize, @mod(@round(turn), sides));
        const height: i2 = if (@abs(from[2]) < 80 or @abs(from[2]) < flat * 0.3) 0 else if (from[2] < 0) -1 else 1;
        const slot = &s.heard[@intFromEnum(kind)][side];
        // (the louder of two at once)
        if (slot.*) |old| if (s.time -% old.time < 50 and loud < old.loud) return;
        slot.* = .{ .loud = loud, .height = height, .time = s.time };
    }

    fn sideOf(side: usize) [2]f32 {
        const angle = cast(f32, side) * (std.math.tau / cast(f32, sides));
        return .{ @cos(angle), @sin(angle) };
    }

    fn alpha(h: Heard, time: c_int) f32 {
        const rest = cast(f32, lasts - (time -% h.time)) / lasts;
        return (0.35 + 0.65 * h.loud) * std.math.clamp(rest, 0, 1);
    }
};

/// Whether a player's sounds are shown, by cl_soundHint, the server's
/// sv_soundHints (0 as well if it has none) and whether it is a teammate
fn isShown(wanted: c_int, server: u8, teammate: bool) bool {
    if (wanted <= 0 or server == '0') return false;
    return !teammate or 2 <= wanted or server == '2';
}

/// Whether these teams are one
fn sameTeam(ours: c_int, theirs: c_int) bool {
    return (ours == c.TEAM_RED or ours == c.TEAM_BLUE) and ours == theirs;
}

// ---- in the game -------------------------------------------------------------

var cl_damageHint: [*c]c.cvar_t = null;
var cl_soundHint: [*c]c.cvar_t = null;
extern fn S_HowLoud(entity: c_int, entchannel: c_int, from: *[3]f32) f32;
var hits: Hits = .{};
var sounds: Sounds = .{};
var view_left: [2]f32 = .{ 0, 1 };

pub fn init() void {
    cl_damageHint = c.Cvar_Get("cl_damageHint", "0", c.CVAR_ARCHIVE);
    cl_soundHint = c.Cvar_Get("cl_soundHint", "0", c.CVAR_ARCHIVE);
}

fn configValue(index: c_int, key: [*:0]const u8) [*:0]const u8 {
    const gs = &c.cl.gameState;
    return @ptrCast(c.Info_ValueForKey(@ptrCast(&gs.stringData[cast(usize, gs.stringOffsets[cast(usize, index)])]), key));
}

/// A sound the game has just started.  The game gives players' steps and
/// shots channels of their own.
pub fn started(entity: c_int, channel: c_int) void {
    const kind: Sounds.Kind = switch (channel) {
        c.CHAN_BODY => .step,
        c.CHAN_WEAPON => .shot,
        else => return,
    };
    if (cl_soundHint.*.integer == 0 or entity < 0 or c.MAX_CLIENTS <= entity) return;
    const ps = &c.cl.snap.ps;
    if (entity == ps.clientNum) return;
    const team = configValue(c.CS_PLAYERS + entity, "t")[0];
    const teammate = sameTeam(ps.persistant[c.PERS_TEAM], if (team == 0) -1 else @as(c_int, team) - '0');
    if (!isShown(cl_soundHint.*.integer, configValue(c.CS_SERVERINFO, "sv_soundHints")[0], teammate)) return;
    sounds.at(ps.clientNum, c.cl.serverTime);
    var from: [3]f32 = undefined;
    const loud = S_HowLoud(entity, channel, &from);
    if (0 < loud) sounds.hear(kind, from, loud);
}

/// The view the game draws, a frame
pub fn view(axis: *const [3]c.vec3_t) void {
    view_left = axis[1][0..2].*;
}

/// Over the game's view
pub fn draw() void {
    const ps = &c.cl.snap.ps;
    hits.see(ps.clientNum, .{ .event = ps.damageEvent, .yaw = ps.damageYaw, .pitch = ps.damagePitch, .count = ps.damageCount }, c.cl.snap.serverTime);
    if (ps.pm_type == c.PM_INTERMISSION or c.Cvar_VariableIntegerValue("cg_draw2D") == 0) return;
    if (cl_soundHint.*.integer != 0) drawSounds(ps.clientNum);
    if (cl_damageHint.*.integer != 0) for (hits.list) |slot| if (slot) |hit| {
        const color = [4]f32{ 1, 0.1, 0.05, 0.9 * alphaAt(hit, c.cl.serverTime) };
        if (color[3] <= 0) continue;
        c.re.SetColor.?(&color);
        drawArc(damage_arc, onRing(hit.from, view_left));
    };
    c.re.SetColor.?(null);
}

fn drawSounds(client: c_int) void {
    sounds.at(client, c.cl.serverTime);
    for (sounds.heard, sound_rings, [2][3]f32{ .{ 1, 1, 1 }, .{ 1, 0.8, 0.15 } }) |kind, ring, rgb| for (kind, 0..) |slot, side| {
        const h = slot orelse continue;
        const color = rgb ++ [1]f32{0.8 * Sounds.alpha(h, c.cl.serverTime)};
        if (color[3] <= 0) continue;
        c.re.SetColor.?(&color);
        const middle = onRing(Sounds.sideOf(side), view_left);
        drawArc(.{ .half_width = 0.1 + 0.09 * h.loud, .inner = ring, .outer = ring + 0.009 }, middle);
        if (h.height == 0) continue;
        const tick = if (h.height < 0) ring - 0.009 else ring + 0.011;
        drawArc(.{ .half_width = 0.03, .inner = tick, .outer = tick + 0.007 }, middle);
    };
}

/// The pixels an arc can be in, from the middle of the screen: left, top,
/// right, bottom
fn around(arc: Arc, middle: [2]f32, height: f32) [4]i32 {
    const r = arc.outer * height;
    const half = r * arc.half_width + (arc.outer - arc.inner) * height + 1;
    return .{
        cast(i32, @floor(middle[0] * r - half)), cast(i32, @floor(middle[1] * r - half)),
        cast(i32, @ceil(middle[0] * r + half)),  cast(i32, @ceil(middle[1] * r + half)),
    };
}

/// How many pixels high the rows are that arcs are drawn in: a frame's list of
/// things to draw has room for some 5400, the game's and the menus' too
fn rowHeight(height: f32) i32 {
    return @max(1, cast(i32, @round(height / 600)));
}

/// A row at a time, so that nothing is drawn twice
fn drawArc(arc: Arc, middle: [2]f32) void {
    const height = cast(f32, c.cls.glconfig.vidHeight);
    const mid_x = cast(f32, c.cls.glconfig.vidWidth) * 0.5;
    const left, const top, const right, const bottom = around(arc, middle, height);
    var row = top;
    const high = rowHeight(height);
    while (row < bottom) : (row += high) {
        const y = cast(f32, row) + 0.5 * cast(f32, high);
        var from: ?i32 = null;
        var col = left;
        while (col <= right) : (col += 1) {
            if (inArc(arc, cast(f32, col) + 0.5, y, middle, height)) {
                if (from == null) from = col;
            } else if (from) |f| {
                c.re.DrawStretchPic.?(@floor(mid_x) + cast(f32, f), @floor(height * 0.5) + cast(f32, row), cast(f32, col - f), cast(f32, high), 0, 0, 0, 0, c.cls.whiteShader);
                from = null;
            }
        }
    }
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

fn degrees(v: [2]f32) f32 {
    return @mod(std.math.atan2(v[1], v[0]) * std.math.deg_per_rad, 360);
}

test "hits of a real match point at who fired them" {
    // damageYaw, and the bearing from the player to the one who fired
    for ([_][2]f32{ .{ 239, 157 }, .{ 192, 88 }, .{ 195, 95 }, .{ 98, 322 }, .{ 121, 352 } }) |row| {
        var h: Hits = .{};
        h.see(5, .{}, 1000);
        h.see(5, .{ .event = 1, .yaw = cast(c_int, row[0]), .pitch = 1, .count = 44 }, 1047);
        const off = @mod(degrees(h.list[0].?.from) - row[1] + 540, 360) - 180;
        try testing.expect(@abs(off) < 6);
    }
}

test "the side on the screen" {
    // looking along +x, the left is +y
    const left = [2]f32{ 0, 1 };
    for ([_][2][2]f32{
        .{ .{ 1, 0 }, .{ 0, -1 } }, // ahead: the top
        .{ .{ -1, 0 }, .{ 0, 1 } }, // behind: the bottom
        .{ .{ 0, 1 }, .{ -1, 0 } }, // left
        .{ .{ 0, -1 }, .{ 1, 0 } }, // right
    }) |pair| {
        const at = onRing(pair[0], left);
        for (at, pair[1]) |a, b| try testing.expectApproxEqAbs(b, a, 0.001);
    }
    // turned to the left, to +y, what was ahead is on the right
    try testing.expectApproxEqAbs(@as(f32, 1), onRing(.{ 1, 0 }, .{ -1, 0 })[0], 0.001);
}

test "which changes are hits" {
    var h: Hits = .{};
    const count = struct {
        fn of(hs: *const Hits) usize {
            var n: usize = 0;
            for (hs.list) |slot| n += @intFromBool(slot != null);
            return n;
        }
    }.of;
    // what a player's state had when first seen is old
    h.see(5, .{ .event = 1, .yaw = 10, .pitch = 1, .count = 20 }, 1000);
    try testing.expectEqual(0, count(&h));
    // damageEvent stays the same when hits follow each other
    h.see(5, .{ .event = 1, .yaw = 100, .pitch = 1, .count = 20 }, 1050);
    try testing.expectEqual(1, count(&h));
    // bleeding, and the zeros of a new life
    h.see(5, .{ .event = 2, .yaw = 255, .pitch = 255, .count = 1 }, 1100);
    h.see(5, .{}, 1150);
    try testing.expectEqual(1, count(&h));
    // the same side again: one hint, renewed; another side: two
    h.see(5, .{ .event = 1, .yaw = 103, .pitch = 1, .count = 50 }, 1200);
    try testing.expectEqual(1, count(&h));
    try testing.expectEqual(1200, h.list[0].?.time);
    h.see(5, .{ .event = 1, .yaw = 200, .pitch = 1, .count = 50 }, 1250);
    try testing.expectEqual(2, count(&h));
    // they end
    h.see(5, h.last, 1200 + shown);
    try testing.expectEqual(1, count(&h));
    try testing.expect(alphaAt(h.list[1].?, 1250 + shown - 10) < 0.02);
    // more sides than there is room for: the oldest goes
    for (0..12) |i| h.see(5, .{ .event = 1, .yaw = cast(c_int, i * 20), .pitch = 1, .count = 9 }, cast(c_int, 3000 + i));
    try testing.expectEqual(8, count(&h));
    for (h.list) |slot| try testing.expect(3004 <= slot.?.time);
    // another player's view
    h.see(6, .{ .event = 3, .yaw = 50, .pitch = 1, .count = 30 }, 3100);
    try testing.expectEqual(0, count(&h));
}

test "the arc" {
    const up = [2]f32{ 0, -1 };
    const inA = struct {
        fn f(x: f32, y: f32, m: [2]f32, h: f32) bool {
            return inArc(damage_arc, x, y, m, h);
        }
    }.f;
    try testing.expect(inA(0, -0.17 * 1000, up, 1000));
    try testing.expect(!inA(0, 0.17 * 1000, up, 1000));
    try testing.expect(!inA(0, -0.1 * 1000, up, 1000));
    try testing.expect(!inA(100, -0.14 * 1000, up, 1000));
}

test "nothing of an arc is outside of the pixels looked at" {
    for ([_]Arc{ damage_arc, .{ .half_width = 0.19, .inner = 0.237, .outer = 0.246 }, .{ .half_width = 0.03, .inner = 0.198, .outer = 0.205 } }) |arc| for (0..32) |i| {
        const angle = cast(f32, i) * (std.math.tau / 32.0) + 0.02;
        const middle = [2]f32{ @cos(angle), @sin(angle) };
        const left, const top, const right, const bottom = around(arc, middle, 480);
        var found: usize = 0;
        var y: i32 = -125;
        while (y < 125) : (y += 1) {
            var x: i32 = -125;
            while (x < 125) : (x += 1) {
                if (!inArc(arc, cast(f32, x) + 0.5, cast(f32, y) + 0.5, middle, 480)) continue;
                found += 1;
                try testing.expect(left <= x and x < right and top <= y and y < bottom);
            }
        }
        try testing.expect(0 < found);
    };
}

test "with every hint there can be, a frame has room for the rest" {
    for ([_]f32{ 480, 720, 1080, 1440, 2160 }) |height| {
        var pieces: usize = 0;
        for (0..8 + 2 * 16 * 2) |i| {
            const arc: Arc = if (i < 8) damage_arc else if (i < 40)
                .{ .half_width = 0.19, .inner = sound_rings[i % 2], .outer = sound_rings[i % 2] + 0.009 }
            else
                .{ .half_width = 0.03, .inner = 0.248, .outer = 0.255 };
            const angle = cast(f32, i) * 2.4;
            const middle = [2]f32{ @cos(angle), @sin(angle) };
            const left, const top, const right, const bottom = around(arc, middle, height);
            const high = rowHeight(height);
            var y = top;
            while (y < bottom) : (y += high) {
                var inside = false;
                var x = left;
                while (x <= right) : (x += 1) {
                    const in = inArc(arc, cast(f32, x) + 0.5, cast(f32, y) + 0.5 * cast(f32, high), middle, height);
                    pieces += @intFromBool(in and !inside);
                    inside = in;
                }
            }
        }
        std.debug.print("hints: at most {d} pieces at {d}\n", .{ pieces, height });
        try testing.expect(pieces < 3000);
    }
}

test "the sounds' sides" {
    var s: Sounds = .{};
    s.at(5, 1000);
    s.hear(.step, .{ 500, 20, 0 }, 0.5); // a little left of ahead: ahead
    s.hear(.shot, .{ 0, -500, 0 }, 0.9);
    s.hear(.shot, .{ -500, 0, 0 }, 0); // too quiet
    s.hear(.step, .{ 0, 100, 200 }, 0.5); // upstairs
    s.hear(.step, .{ -100, -100, -200 }, 0.5); // downstairs
    s.hear(.step, .{ 1000, 0, 100 }, 0.4); // hardly higher, and quieter
    const steps, const shots = s.heard;
    try testing.expectEqual(0.5, steps[0].?.loud);
    try testing.expectEqual(0, steps[0].?.height);
    try testing.expectEqual(1, steps[4].?.height);
    try testing.expectEqual(-1, steps[10].?.height);
    try testing.expect(shots[12] != null and shots[8] == null and shots[0] == null);
    try testing.expectApproxEqAbs(@as(f32, -1), Sounds.sideOf(12)[1], 0.001);
    try testing.expect(Sounds.alpha(shots[12].?, 1300) < Sounds.alpha(shots[12].?, 1000));
    try testing.expectEqual(0, Sounds.alpha(shots[12].?, 1600));
    s.at(6, 1100); // another player's ears
    try testing.expect(s.heard[1][12] == null);
}

test "whose sounds are shown" {
    // a server without the setting (0), and one that leaves it to the player
    for ([_]u8{ 0, '1' }) |server| {
        try testing.expect(isShown(1, server, false) and !isShown(1, server, true));
        try testing.expect(isShown(2, server, false) and isShown(2, server, true));
    }
    try testing.expect(isShown(1, '2', true) and isShown(1, '2', false));
    for ([_]bool{ false, true }) |teammate| {
        for ([_]c_int{ 0, 1, 2 }) |wanted| try testing.expect(!isShown(wanted, '0', teammate));
        // off is off, whatever the server says
        for ([_]u8{ 0, '0', '1', '2' }) |server| try testing.expect(!isShown(0, server, teammate));
    }
}

test "teammates" {
    try testing.expect(sameTeam(c.TEAM_RED, c.TEAM_RED) and sameTeam(c.TEAM_BLUE, c.TEAM_BLUE));
    try testing.expect(!sameTeam(c.TEAM_RED, c.TEAM_BLUE));
    try testing.expect(!sameTeam(c.TEAM_FREE, c.TEAM_FREE)); // everyone for themselves
    try testing.expect(!sameTeam(c.TEAM_SPECTATOR, c.TEAM_SPECTATOR));
}
