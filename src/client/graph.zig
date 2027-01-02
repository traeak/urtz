//! cl_graph: how long the last frames took (1), how the server's updates come in (2), or both (3), in a
//! corner of the game's view (cl_graphCorner), as large as cl_graphSize says.  Above the game's
//! own speed meter how fast the player is (cl_graphSpeed).
//!
//! A bar of the upper one is a frame, from the end of the one before to its own end, as fpslog.zig has
//! it, and is made of four parts that add up to it, all of the main thread's time:
//!  - the game: what isn't one of the others (also the server of a game played alone, and the sound)
//!  - the picture: the scene and the frame's end, without the waiting in them
//!  - the card: waiting for the graphics card or the screen, wherever that was
//!  - the limit: waiting for com_maxfps
//! What the second thread (r_gpuThread) does isn't in it, since it is at the same time; only the waiting
//! for it is, as the card's.
//!
//! A bar of the lower ones is an update of the server (a snapshot), or one that never came or couldn't be
//! used: a gap in their numbers.  They show its ping, and how much later it came than the quickest of
//! those shown, going by the server's time in it.  An update waits until the game looks for packets, which
//! a slow frame keeps it from; so it only counts as late from when they were last looked for and it
//! wasn't there.  The ping has that waiting in it, as the game's own has.
//!
//! The speed is that of the player in each of those updates, which may be someone who is watched, and as
//! the game's own cg_speedo has it: along the ground, without what is up or down.  What the game
//! predicts in between isn't known here.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");

const ms = std.time.ns_per_ms;

/// The last so many
fn Ring(comptime T: type, comptime size: usize) type {
    return struct {
        const Self = @This();
        list: [size]T = undefined,
        len: usize = 0,
        next: usize = 0,

        fn add(r: *Self, one: T) void {
            r.list[r.next] = one;
            r.next = (r.next + 1) % size;
            r.len = @min(r.len + 1, size);
        }

        /// 0 is the newest
        fn ago(r: *const Self, i: usize) *const T {
            return &r.list[(r.next + size - 1 - i) % size];
        }
    };
}

// ---- frames ----------------------------------------------------------------------

const Part = enum { game, picture, card, limit };
const Parts = std.EnumArray(Part, u64);

/// What is known of a frame, in nanoseconds: `waited` and `scene_waited` are of a clock that only runs
/// while the main thread waits for the card
const Marks = struct {
    /// when the one before ended, when the waiting for com_maxfps did, and now
    last: u64,
    due: u64,
    now: u64,
    /// waited for the card before that, and after
    before: u64,
    after: u64,
    /// drawing since then, and the waiting for the card in it
    drawing: u64,
    drawing_waited: u64,
};

fn split(m: Marks) Parts {
    const all = m.now -| m.last;
    // (nothing is longer than the frame, whatever the marks say)
    const over = std.math.clamp(m.due, m.last, @max(m.last, m.now));
    const limit = (over - m.last) -| m.before;
    const card = @min(m.before + m.after, all - limit);
    const picture = @min(m.drawing -| m.drawing_waited, all - limit - card);
    return .init(.{ .game = all - limit - card - picture, .picture = picture, .card = card, .limit = limit });
}

fn total(p: Parts) u64 {
    var sum: u64 = 0;
    for (p.values) |v| sum += v;
    return sum;
}

const shown_frames = 240;
const Frames = Ring(Parts, shown_frames);

const Summary = struct { fps: f64 = 0, worst: f64 = 0 };

fn summary(list: *const Frames) Summary {
    var sum: u64 = 0;
    var worst: u64 = 0;
    for (0..list.len) |i| {
        const all = total(list.ago(i).*);
        sum += all;
        worst = @max(worst, all);
    }
    if (sum == 0) return .{};
    return .{ .fps = 1000 * ms * cast(f64, list.len) / cast(f64, sum), .worst = cast(f64, worst) / ms };
}

/// What a row of bars goes up to, in ms: the limit is at two fifths of it, or lower if
/// frames take so much longer than that as to be cut off
fn topFor(line: f64, s: Summary) f64 {
    var top = 2.5 * line;
    while (0 < s.fps and top < 1.25 * 1000 / s.fps) top *= 2;
    return top;
}

// ---- the server's updates --------------------------------------------------------

const Update = struct {
    /// it never came
    lost: bool = false,
    /// the server held it back, for this player's `rate`
    held: bool = false,
    /// -1: not known
    ping: c_int = -1,
    /// when it was read, less the server's time in it, in microseconds
    offset: i64 = 0,
    /// the same, had it come as soon as they were last looked for
    soonest: i64 = 0,

    fn late(u: *const Update, quickest: i64) f64 {
        return cast(f64, @max(0, u.soonest - quickest)) / 1000;
    }
};

const shown_updates = 120;

const Connection = struct {
    updates: Ring(Update, shown_updates) = .{},
    number: c_int = 0,
    time: c_int = 0,

    /// An update that can be used was read at `now`, and wasn't there at `before` (in microseconds)
    fn came(x: *Connection, number: c_int, time: c_int, before: i64, now: i64, ping: c_int, held: bool) void {
        const gap = number -% x.number;
        // another server or match, or much was missed (loading, say): not what the connection does
        if (x.updates.len == 0 or time < x.time or gap <= 0 or shown_updates < gap) {
            x.updates = .{};
        } else {
            for (1..cast(usize, gap)) |_| x.updates.add(.{ .lost = true });
        }
        x.number = number;
        x.time = time;
        const sent = @as(i64, time) * 1000;
        x.updates.add(.{ .held = held, .ping = ping, .offset = now - sent, .soonest = @min(before, now) - sent });
    }

    const Counts = struct { lost: f64 = 0, latest: f64 = 0, held: bool = false, quickest: i64 = 0, ping: c_int = -1 };

    fn counts(x: *const Connection) Counts {
        var n: Counts = .{ .quickest = std.math.maxInt(i64) };
        var slowest: Update = .{ .soonest = std.math.minInt(i64) };
        var lost: usize = 0;
        var i = x.updates.len;
        while (i != 0) {
            i -= 1;
            const u = x.updates.ago(i);
            if (u.lost) {
                lost += 1;
                continue;
            }
            n.held = n.held or u.held;
            n.quickest = @min(n.quickest, u.offset);
            if (slowest.soonest < u.soonest) slowest = u.*;
            n.ping = u.ping;
        }
        if (x.updates.len == lost) return .{};
        n.lost = 100 * cast(f64, lost) / cast(f64, x.updates.len);
        n.latest = slowest.late(n.quickest);
        return n;
    }
};

// ---- how fast the player is ------------------------------------------------------

const Speed = struct {
    /// the update never came
    lost: bool = false,
    /// in units a second
    value: f64 = 0,
    in_air: bool = false,
};

const Speeds = struct {
    updates: Ring(Speed, shown_updates) = .{},
    number: c_int = 0,
    time: c_int = 0,
    who: c_int = 0,

    fn came(x: *Speeds, number: c_int, time: c_int, who: c_int, velocity: [3]f32, in_air: bool) void {
        const gap = number -% x.number;
        if (x.updates.len == 0 or time < x.time or who != x.who or gap <= 0 or shown_updates < gap) {
            x.updates = .{};
        } else {
            for (1..cast(usize, gap)) |_| x.updates.add(.{ .lost = true });
        }
        x.number = number;
        x.time = time;
        x.who = who;
        x.updates.add(.{ .value = std.math.hypot(@as(f64, velocity[0]), @as(f64, velocity[1])), .in_air = in_air });
    }

    /// (the newest is never a lost one)
    fn now(x: *const Speeds) f64 {
        return if (x.updates.len == 0) 0 else x.updates.ago(0).value;
    }

    fn highest(x: *const Speeds) f64 {
        var most: f64 = 0;
        for (0..x.updates.len) |i| most = @max(most, x.updates.ago(i).value);
        return most;
    }
};

/// What the bars go up to: in steps, so that it doesn't change all the time
fn topSpeed(highest: f64) f64 {
    return @max(500, 250 * @ceil(highest / 250));
}

/// What cg_speedo says it in, with the game's own numbers
const Unit = struct { name: []const u8, each: f64, digits: u8 };

fn unitOf(speedo: c_int) Unit {
    return switch (speedo) {
        2 => .{ .name = "kph", .each = 0.0914077, .digits = 1 },
        3 => .{ .name = "mph", .each = 0.0568182, .digits = 1 },
        else => .{ .name = "ups", .each = 1, .digits = 0 },
    };
}

// ---- bars ------------------------------------------------------------------------

/// How high `v` is in a row of `height` pixels for `top`, at most all of it
fn high(v: f64, top: f64, height: c_int) c_int {
    return cast(c_int, @round(std.math.clamp(v / top, 0, 1) * cast(f64, height)));
}

const Bar = struct { from: c_int = 0, to: c_int = 0 };

/// Bars of one colour side by side, each `width` pixels: those that are alike are drawn as one
const Bars = struct {
    left: c_int,
    bottom: c_int,
    width: c_int,
    began: c_int = 0,
    bar: Bar = .{},

    fn put(b: *Bars, column: c_int, bar: Bar, put_box: anytype) void {
        if (std.meta.eql(bar, b.bar)) return;
        b.finish(column, put_box);
        b.began = column;
        b.bar = bar;
    }

    fn finish(b: *Bars, column: c_int, put_box: anytype) void {
        if (b.bar.from < b.bar.to and b.began < column)
            put_box(b.left + b.began * b.width, b.bottom - b.bar.to, (column - b.began) * b.width, b.bar.to - b.bar.from);
        b.bar = .{};
    }
};

// ---- in the game -----------------------------------------------------------------

extern fn SDL_GetTicksNS() u64;
/// (src/render/gpu.zig)
extern fn UrtGpu_Waited() u64;
/// (src/platform/video.zig) the window has no focus, or can't be seen
extern var plat_idle: c_int;
/// (src/qcommon/net_ip.zig)
extern var net_when_empty: ?*const fn () callconv(.c) void;

var cl_graph: [*c]c.cvar_t = null;
var cl_graphCorner: [*c]c.cvar_t = null;
var cl_graphSize: [*c]c.cvar_t = null;
var cl_graphSpeed: [*c]c.cvar_t = null;

var frames: Frames = .{};
var connection: Connection = .{};
var speeds: Speeds = .{};
/// of the frame that goes on; `last` 0: the one before doesn't count
var marks: Marks = std.mem.zeroes(Marks);
/// what UrtGpu_Waited said when the last one ended, and when this one was due
var waited_last: u64 = 0;
var waited_due: u64 = 0;
var said: Summary = .{};
var said_at: u64 = 0;

pub fn init() void {
    cl_graph = c.Cvar_Get("cl_graph", "0", c.CVAR_ARCHIVE);
    cl_graphCorner = c.Cvar_Get("cl_graphCorner", "1", c.CVAR_ARCHIVE);
    cl_graphSize = c.Cvar_Get("cl_graphSize", "1", c.CVAR_ARCHIVE);
    cl_graphSpeed = c.Cvar_Get("cl_graphSpeed", "0", c.CVAR_ARCHIVE);
    net_when_empty = noPackets;
}

fn shows(which: c_int) bool {
    return cl_graph != null and cl_graph.*.integer & which != 0;
}

fn showsSpeed() bool {
    return cl_graphSpeed != null and cl_graphSpeed.*.integer != 0;
}

const graph_frames = 1;
const graph_connection = 2;

/// Com_Frame has waited for com_maxfps
pub fn due() void {
    if (!shows(graph_frames)) return;
    marks.due = SDL_GetTicksNS();
    waited_due = UrtGpu_Waited();
    marks.drawing = 0;
    marks.drawing_waited = 0;
}

const Drawing = struct { start: u64 = 0, waited: u64 = 0 };

/// Around what draws the picture
pub fn drawingStarts() Drawing {
    if (!shows(graph_frames)) return .{};
    return .{ .start = SDL_GetTicksNS(), .waited = UrtGpu_Waited() };
}

pub fn drawingEnds(d: Drawing) void {
    if (d.start == 0) return;
    marks.drawing += SDL_GetTicksNS() - d.start;
    marks.drawing_waited += UrtGpu_Waited() - d.waited;
}

/// The end of each of the client's frames
pub fn frame() void {
    const played = c.cls.state == c.CA_ACTIVE and c.cl_paused.*.integer == 0;
    if (!played or !shows(graph_connection)) connection = .{};
    if (!played or !showsSpeed()) speeds = .{};
    if (!shows(graph_frames)) {
        frames = .{};
        marks.last = 0;
        return;
    }
    const now = SDL_GetTicksNS();
    const waited = UrtGpu_Waited();
    // (the one after a frame that isn't played would have that in it)
    const counts = played and plat_idle == 0;
    defer {
        marks.last = if (counts) now else 0;
        waited_last = waited;
    }
    if (!counts or marks.last == 0 or marks.due < marks.last) return;
    marks.now = now;
    marks.before = waited_due -| waited_last;
    marks.after = waited -| waited_due;
    frames.add(split(marks));
}

/// when there were no packets last, in microseconds
var looked: i64 = 0;

fn micros() i64 {
    return cast(i64, SDL_GetTicksNS() / 1000);
}

fn noPackets() callconv(.c) void {
    if (shows(graph_connection)) looked = micros();
}

/// A new snapshot, as it is read
pub fn update(snap: *const c.clSnapshot_t) void {
    if (showsSpeed())
        speeds.came(snap.messageNum, snap.serverTime, snap.ps.clientNum, snap.ps.velocity, snap.ps.groundEntityNum == c.ENTITYNUM_NONE);
    if (!shows(graph_connection) or c.clc.demoplaying != 0) return;
    // (someone else's state has their ping, near enough to mislead)
    const own = snap.ps.clientNum == c.clc.clientNum and snap.ping < 999;
    connection.came(snap.messageNum, snap.serverTime, looked, micros(), if (own) snap.ping else -1, snap.snapFlags & c.SNAPFLAG_RATE_DELAYED != 0);
}

// The colours can be told apart without red or green, too, on the panel over anything
const colours: std.EnumArray(Part, [4]f32) = .init(.{
    .game = rgb(0x338ced),
    .picture = rgb(0xe76624),
    .card = rgb(0x00a888),
    .limit = .{ 0.35, 0.35, 0.35, 1 },
});
const colour_ping = rgb(0x338ced);
const colour_late = rgb(0x9887ef);
const colour_lost = rgb(0xeb6263);
const colour_ground = rgb(0x338ced);
const colour_air = rgb(0xe76624);
const colour_line = [4]f32{ 0.9, 0.9, 0.9, 0.6 };
const colour_cut = [4]f32{ 1, 1, 1, 1 };
const colour_text = [4]f32{ 0.94, 0.94, 0.94, 1 };
const panel = [4]f32{ 0, 0, 0, 0.8 };

fn rgb(comptime hex: u24) [4]f32 {
    return .{ @as(f32, hex >> 16) / 255.0, @as(f32, (hex >> 8) & 255) / 255.0, @as(f32, hex & 255) / 255.0, 1 };
}

fn box(x: c_int, y: c_int, w: c_int, h: c_int) void {
    c.re.DrawStretchPic.?(cast(f32, x), cast(f32, y), cast(f32, w), cast(f32, h), 0, 0, 0, 0, c.cls.whiteShader);
}

fn colour(rgba: *const [4]f32) void {
    c.re.SetColor.?(rgba);
}

const letter_wide = 8;
const letter_high = 16;

fn text(unit: c_int, x: c_int, y: c_int, s: []const u8) void {
    const w = cast(f32, unit * letter_wide);
    for (s, 0..) |ch, i| if (ch != ' ') {
        const s0 = cast(f32, ch & 15) / 16;
        const t0 = cast(f32, ch >> 4) / 16;
        c.re.DrawStretchPic.?(cast(f32, x) + cast(f32, i) * w, cast(f32, y), w, cast(f32, unit * letter_high), s0, t0, s0 + 0.0625, t0 + 0.0625, c.cls.charSetShader);
    };
}

fn print(unit: c_int, x: c_int, y: c_int, comptime fmt: []const u8, args: anytype) void {
    var buf: [64]u8 = undefined;
    text(unit, x, y, std.fmt.bufPrint(&buf, fmt, args) catch return);
}

/// Where a text begins that ends where the bars do
fn endsRight(s: []const u8) c_int {
    return wide - letter_wide * cast(c_int, s.len);
}

// in units, which are whole pixels
const edge = 4;
const wide = shown_frames;
const row_frames = 40;
const row_ping = 24;
const row_late = 16;
const tall_frames = 2 * letter_high + row_frames + 2 * edge;
const tall_connection = 2 * letter_high + row_ping + row_late + 2 * edge;
const row_speed = 40;
const tall_speed = 2 * letter_high + row_speed + 2 * edge;
/// what the connection's rows go up to, in ms
const top_ping = 200;
const top_late = 50;

const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

/// The game's own "Netgraph", which isn't always in the same place: its picture, and where
/// that was drawn in this frame
var netgraph: struct { shader: c.qhandle_t = 0, drawn: ?Rect = null } = .{};

/// The game has loaded a picture
pub fn loaded(name: [*:0]const u8, shader: c.qhandle_t) void {
    if (std.ascii.eqlIgnoreCase(std.mem.span(name), "lagometer")) netgraph.shader = shader;
}

/// The game draws one, in pixels
pub fn drawn(x: f32, y: f32, w: f32, h: f32, shader: c.qhandle_t) void {
    if (shader == netgraph.shader and shader != 0) netgraph.drawn = .{ .x = x, .y = y, .w = w, .h = h };
}

/// At the right of the screen: below the netgraph (above it if there is no room), or without
/// one below where the flags' state is, for a panel of w * h
fn atRight(width: c_int, height: c_int, w: c_int, h: c_int, gap: c_int, other: ?Rect) [2]c_int {
    const o = other orelse return .{ @divTrunc(width * 634, 640) - w, @divTrunc(height * 79, 480) + gap };
    const over = cast(c_int, @floor(std.math.clamp(o.y, 0, 32768)));
    const under = cast(c_int, @ceil(std.math.clamp(o.y + o.h, 0, 32768)));
    const right = cast(c_int, @round(std.math.clamp(o.x + o.w, 0, 32768)));
    const top = if (under + gap + h <= height) under + gap else over - gap - h;
    return .{ std.math.clamp(right - w, 0, @max(0, width - w)), std.math.clamp(top, 0, @max(0, height - h)) };
}

/// Above the game's own speed meter, which the game writes up to 551 of 640 across, on a line
/// 448 of 480 down, or lower without its bar for the acceleration or its weapon info
fn aboveMeter(width: c_int, height: c_int, w: c_int, h: c_int, accelero: c_int, weapon_info: c_int) [2]c_int {
    const line = @as(c_int, 448) + (if (accelero <= 1) @as(c_int, 11) else 0) + (if (weapon_info == 0) @as(c_int, 14) else 0);
    const letters = 12; // with some room
    return .{ @max(0, @divTrunc(width * 551, 640) - w), @max(0, @divTrunc(height * (line - letters), 480) - h) };
}

/// How many pixels a unit is: one for each 1440 of the screen's height, times the size asked for
fn unitFor(height: c_int, size: f32) c_int {
    const wanted = @round(std.math.clamp(size, 0, 8) * cast(f32, height) / 1440);
    return @max(1, cast(c_int, wanted));
}

/// Over the game's view
pub fn draw() void {
    defer netgraph.drawn = null;
    const with_frames = shows(graph_frames);
    const with_connection = shows(graph_connection) and c.clc.demoplaying == 0;
    const with_speed = showsSpeed();
    if (!with_frames and !with_connection and !with_speed) return;
    if (c.Cvar_VariableValue("cg_draw2D") == 0) return;
    const g = &c.cls.glconfig;
    const u = unitFor(g.vidHeight, cl_graphSize.*.value);
    const w = (wide + 2 * edge) * u;
    const above_connection: c_int = if (with_frames) tall_frames else 0;
    const h = (above_connection + (if (with_connection) @as(c_int, tall_connection) else 0)) * u;
    const corner = cl_graphCorner.*.integer;
    const spot: [2]c_int = if (corner == 1) atRight(g.vidWidth, g.vidHeight, w, h, 2 * u, netgraph.drawn) else .{
        if (corner & 1 != 0) g.vidWidth - w else 0,
        if (corner & 2 != 0) g.vidHeight - h else 0,
    };
    const left, const top = spot;
    const x = left + edge * u;
    const lower = top + above_connection * u;
    const speed_left, const speed_top = aboveMeter(g.vidWidth, g.vidHeight, w, tall_speed * u, c.Cvar_VariableIntegerValue("cg_accelero"), c.Cvar_VariableIntegerValue("cg_hudWeaponInfo"));
    const speed_x = speed_left + edge * u;
    const speed_y = speed_top + edge * u;

    // all the boxes first, and then the letters: that is two draws
    colour(&panel);
    if (h != 0) box(left, top, w, h);
    if (with_speed) box(speed_left, speed_top, w, tall_speed * u);
    if (with_frames) drawFrames(u, x, top + edge * u);
    const n = connection.counts();
    if (with_connection) drawUpdates(u, x, lower + edge * u, n.quickest);
    const highest = speeds.highest();
    if (with_speed) drawSpeeds(u, speed_x, speed_y, topSpeed(highest));

    colour(&colour_text);
    if (with_frames) {
        const now = SDL_GetTicksNS();
        // (not so often that it can't be read)
        if (said_at +| 500 * ms <= now) {
            said = summary(&frames);
            said_at = now;
        }
        const y = top + edge * u;
        print(u, x, y, "{d:.0} fps  worst {d:.1} ms", .{ said.fps, said.worst });
        print(u, x + 184 * u, y, "top {d:.0}", .{topFor(limitMs(), summary(&frames))});
        for (std.enums.values(Part), legend) |part, at| text(u, x + (at + 9) * u, y + (letter_high + row_frames) * u, @tagName(part));
    }
    if (with_connection) {
        const y = lower + edge * u;
        if (n.ping < 0) print(u, x, y, "ping -   lost {d:.1}%", .{n.lost}) else print(u, x, y, "ping {d}   lost {d:.1}%", .{ cast(u32, n.ping), n.lost });
        print(u, x, y + (letter_high + row_ping) * u, "late up to {d:.0} ms{s}", .{ n.latest, if (n.held) "   rate low" else "" });
    }
    if (with_speed) {
        const unit = unitOf(c.Cvar_VariableIntegerValue("cg_speedo"));
        print(u, speed_x, speed_y, "{d:.[3]} {s}  most {d:.[3]}", .{ speeds.now() * unit.each, unit.name, highest * unit.each, unit.digits });
        var buf: [32]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "top {d:.0}", .{topSpeed(highest) * unit.each})) |s| text(u, speed_x + endsRight(s) * u, speed_y, s) else |_| {}
        text(u, speed_x + 9 * u, speed_y + (letter_high + row_speed) * u, "on the ground");
        text(u, speed_x + (air_legend + 9) * u, speed_y + (letter_high + row_speed) * u, "in the air");
    }
    c.re.SetColor.?(null);
}

/// where the names of the parts are
const legend = [_]c_int{ 0, 53, 130, 183 };

/// What com_maxfps allows a frame: whole milliseconds, as Com_Frame has it; without a limit, 60 a second
fn limitMs() f64 {
    const maxfps = c.Cvar_VariableIntegerValue("com_maxfps");
    return if (0 < maxfps) cast(f64, @max(1, @divTrunc(1000, maxfps))) else 1000.0 / 60.0;
}

fn drawFrames(u: c_int, x: c_int, y: c_int) void {
    const line = limitMs();
    const height = row_frames * u;
    const most = topFor(line, summary(&frames)) * ms;
    const bottom = y + letter_high * u + height;
    for (std.enums.values(Part), 0..) |part, k| {
        colour(colours.getPtrConst(part));
        box(x + legend[k] * u, bottom + 5 * u, 6 * u, 6 * u);
        var bars: Bars = .{ .left = x, .bottom = bottom, .width = u };
        for (0..frames.len) |i| {
            const parts = frames.ago(frames.len - 1 - i);
            var below: u64 = 0;
            for (parts.values[0..k]) |v| below += v;
            const bar: Bar = .{ .from = high(cast(f64, below), most, height), .to = high(cast(f64, below + parts.values[k]), most, height) };
            bars.put(cast(c_int, shown_frames - frames.len + i), bar, box);
        }
        bars.finish(shown_frames, box);
    }
    colour(&colour_cut);
    for (0..frames.len) |i| if (most < cast(f64, total(frames.ago(i).*))) box(x + cast(c_int, shown_frames - 1 - i) * u, bottom - height, u, 2 * u);
    colour(&colour_line);
    box(x, bottom - high(line * ms, most, height), wide * u, 1);
}

fn drawUpdates(u: c_int, x: c_int, y: c_int, quickest: i64) void {
    const width = @divExact(wide, shown_updates) * u;
    const ping_bottom = y + (letter_high + row_ping) * u;
    const late_bottom = ping_bottom + (letter_high + row_late) * u;
    const updates = &connection.updates;
    const first = shown_updates - updates.len;
    for (0..3) |what| {
        colour(switch (what) {
            0 => &colour_ping,
            1 => &colour_late,
            else => &colour_lost,
        });
        const height: c_int = if (what == 1) row_late * u else row_ping * u;
        var bars: Bars = .{ .left = x, .bottom = if (what == 1) late_bottom else ping_bottom, .width = width };
        for (0..updates.len) |i| {
            const one = updates.ago(updates.len - 1 - i);
            const to = switch (what) {
                0 => if (one.lost or one.ping < 0) 0 else @max(1, high(cast(f64, one.ping), top_ping, height)),
                1 => if (one.lost) 0 else high(one.late(quickest), top_late, height),
                // all the way up, with a gap where the others are
                else => if (one.lost) height else 0,
            };
            bars.put(cast(c_int, first + i), .{ .from = if (what == 2 and to != 0) @divTrunc(height, 2) else 0, .to = to }, box);
        }
        bars.finish(shown_updates, box);
    }
    colour(&colour_cut);
    for (0..updates.len) |i| {
        const one = updates.ago(i);
        if (one.lost) continue;
        const at = x + cast(c_int, shown_updates - 1 - i) * width;
        if (top_ping < one.ping) box(at, ping_bottom - row_ping * u, width, 2 * u);
        if (top_late < one.late(quickest)) box(at, late_bottom - row_late * u, width, 2 * u);
    }
}

const air_legend = 130;

fn drawSpeeds(u: c_int, x: c_int, y: c_int, most: f64) void {
    const width = @divExact(wide, shown_updates) * u;
    const height = row_speed * u;
    const bottom = y + letter_high * u + height;
    const updates = &speeds.updates;
    for ([_]bool{ false, true }) |in_air| {
        colour(if (in_air) &colour_air else &colour_ground);
        box(x + (if (in_air) @as(c_int, air_legend) else 0) * u, bottom + 5 * u, 6 * u, 6 * u);
        var bars: Bars = .{ .left = x, .bottom = bottom, .width = width };
        for (0..updates.len) |i| {
            const one = updates.ago(updates.len - 1 - i);
            const to = if (one.lost or one.in_air != in_air) 0 else high(one.value, most, height);
            bars.put(cast(c_int, shown_updates - updates.len + i), .{ .to = to }, box);
        }
        bars.finish(shown_updates, box);
    }
}

// ---- tests -----------------------------------------------------------------------

const testing = std.testing;

test "the parts add up to the frame" {
    // 8 ms: 4 of waiting for the limit, 1 of them for the card; then 1 more for the card, in the
    // drawing of 2, and 2 of the game
    const p = split(.{ .last = 100 * ms, .due = 104 * ms, .now = 108 * ms, .before = 1 * ms, .after = 1 * ms, .drawing = 2 * ms, .drawing_waited = 1 * ms });
    try testing.expectEqual(Parts.init(.{ .game = 2 * ms, .picture = 1 * ms, .card = 2 * ms, .limit = 3 * ms }), p);
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    for (0..20000) |_| {
        // whatever the marks are
        const m: Marks = .{
            .last = r.uintLessThan(u64, 50),
            .due = r.uintLessThan(u64, 100),
            .now = r.uintLessThan(u64, 100),
            .before = r.uintLessThan(u64, 60),
            .after = r.uintLessThan(u64, 60),
            .drawing = r.uintLessThan(u64, 60),
            .drawing_waited = r.uintLessThan(u64, 60),
        };
        try testing.expectEqual(m.now -| m.last, total(split(m)));
    }
}

test "the last frames, and the worst of them only" {
    var f: Frames = .{};
    try testing.expectEqual(0, summary(&f).fps);
    const of = struct {
        fn of(n: u64) Parts {
            return .init(.{ .game = n * ms, .picture = 0, .card = 0, .limit = 0 });
        }
    }.of;
    f.add(of(90));
    for (0..shown_frames - 1) |_| f.add(of(10));
    try testing.expectEqual(90, summary(&f).worst);
    f.add(of(20));
    try testing.expectEqual(shown_frames, f.len);
    try testing.expectEqual(20, summary(&f).worst);
    try testing.expectEqual(20 * ms, total(f.ago(0).*));
    try testing.expectApproxEqAbs(1000.0 * 240.0 / (239.0 * 10 + 20), summary(&f).fps, 0.001);
}

test "the size goes with the screen's" {
    for ([_]struct { c_int, f32, c_int }{ .{ 1440, 1, 1 }, .{ 1440, 2, 2 }, .{ 1440, 3, 3 }, .{ 2160, 1, 2 }, .{ 720, 1, 1 }, .{ 720, 0, 1 }, .{ 1440, -5, 1 }, .{ 1440, 1000, 8 } }) |one|
        try testing.expectEqual(one[2], unitFor(one[0], one[1]));
}

test "below the netgraph, wherever it is" {
    try testing.expectEqual([2]c_int{ 3407 - 248, 239 }, atRight(3440, 1440, 248, 160, 2, null));
    try testing.expectEqual([2]c_int{ 3408 - 248, 383 }, atRight(3440, 1440, 248, 160, 2, .{ .x = 3150, .y = 237, .w = 258, .h = 144 }));
    // at the left, and at the bottom
    try testing.expectEqual([2]c_int{ 0, 148 }, atRight(3440, 1440, 248, 160, 2, .{ .x = 0, .y = 2, .w = 200, .h = 144 }));
    try testing.expectEqual([2]c_int{ 3192, 1140 - 162 }, atRight(3440, 1440, 248, 160, 2, .{ .x = 3200, .y = 1140, .w = 240, .h = 300 }));
}

test "above the game's speed meter" {
    try testing.expectEqual([2]c_int{ 2961 - 248, 1308 - 80 }, aboveMeter(3440, 1440, 248, 80, 2, 2));
    try testing.expectEqual([2]c_int{ 2961 - 248, 1383 - 80 }, aboveMeter(3440, 1440, 248, 80, 0, 0));
    try testing.expectEqual([2]c_int{ 0, 0 }, aboveMeter(320, 240, 744, 240, 0, 1));
}

test "slow frames still fit" {
    try testing.expectEqual(20, topFor(8, .{}));
    try testing.expectEqual(20, topFor(8, .{ .fps = 125, .worst = 90 }));
    try testing.expectEqual(40, topFor(8, .{ .fps = 44 }));
    try testing.expectEqual(160, topFor(8, .{ .fps = 10 }));
}

test "updates that are lost, late and held back" {
    var x: Connection = .{};
    try testing.expectEqual(-1, x.counts().ping);
    // the first one's number says nothing of loss
    x.came(500, 10_000, 7_000_000, 7_000_000, 40, false);
    try testing.expectEqual(1, x.updates.len);
    x.came(501, 10_050, 7_049_000, 7_050_000, 41, false);
    x.came(504, 10_200, 7_212_000, 7_213_000, 52, false); // two are missing, and it is 12 ms late
    try testing.expectEqual(5, x.updates.len);
    try testing.expect(x.updates.ago(1).lost and x.updates.ago(2).lost and !x.updates.ago(3).lost);
    var n = x.counts();
    try testing.expectApproxEqAbs(40, n.lost, 0.001);
    try testing.expectApproxEqAbs(12, n.latest, 0.001);
    try testing.expectEqual(52, n.ping);
    try testing.expect(!n.held);
    x.came(505, 10_250, 7_249_000, 7_249_000, 39, true); // the quickest
    n = x.counts();
    try testing.expectApproxEqAbs(13, n.latest, 0.001);
    try testing.expect(n.held);
    // read 30 ms late by a slow frame, which isn't the connection's doing
    x.came(506, 10_300, 7_299_000, 7_329_000, 70, false);
    try testing.expectApproxEqAbs(13, x.counts().latest, 0.001);
    try testing.expectEqual(0, x.updates.ago(0).late(x.counts().quickest));
    // a new match on the same server, and a long time away
    x.came(507, 0, 7_400_000, 7_400_000, 40, false);
    try testing.expectEqual(1, x.updates.len);
    x.came(508 + shown_updates, 50, 7_450_000, 7_450_000, 40, false);
    try testing.expectEqual(1, x.updates.len);
    try testing.expectEqual(0, x.counts().lost);
}

test "how fast, on the ground and in the air" {
    var x: Speeds = .{};
    try testing.expectEqual(0, x.now());
    try testing.expectEqual(0, x.highest());
    x.came(70, 1000, 3, .{ 300, -400, -900 }, true); // falling isn't in it
    x.came(71, 1050, 3, .{ 30, 40, 0 }, false);
    try testing.expectEqual(50, x.now());
    try testing.expectEqual(500, x.highest());
    try testing.expect(x.updates.ago(1).in_air and !x.updates.ago(0).in_air);
    x.came(74, 1200, 3, .{ 0, 120, 0 }, false); // two are missing
    try testing.expectEqual(5, x.updates.len);
    try testing.expect(x.updates.ago(1).lost and x.updates.ago(2).lost and !x.updates.ago(3).lost);
    // someone else is watched, and another map
    x.came(75, 1250, 4, .{ 10, 0, 0 }, false);
    try testing.expectEqual(1, x.updates.len);
    x.came(76, 50, 4, .{ 20, 0, 0 }, false);
    try testing.expectEqual(1, x.updates.len);
    try testing.expectEqual(20, x.highest());
}

test "the speed's scale goes in steps" {
    try testing.expectEqual(184, endsRight("top 500"));
    try testing.expectEqual(176, endsRight("top 1250"));
    for ([_][2]f64{ .{ 0, 500 }, .{ 500, 500 }, .{ 501, 750 }, .{ 750, 750 }, .{ 1204, 1250 } }) |one| try testing.expectEqual(one[1], topSpeed(one[0]));
}

test "bars that are alike are one" {
    const S = struct {
        var list: [8][4]c_int = undefined;
        var n: usize = 0;
        fn put(x: c_int, y: c_int, w: c_int, h: c_int) void {
            list[n] = .{ x, y, w, h };
            n += 1;
        }
    };
    var b: Bars = .{ .left = 100, .bottom = 50, .width = 2 };
    for ([_]Bar{ .{}, .{ .to = 5 }, .{ .to = 5 }, .{ .from = 5, .to = 9 }, .{}, .{ .to = 1 } }, 0..) |bar, i| b.put(cast(c_int, i), bar, S.put);
    b.finish(6, S.put);
    try testing.expectEqualSlices([4]c_int, &.{ .{ 102, 45, 4, 5 }, .{ 106, 41, 2, 4 }, .{ 110, 49, 2, 1 } }, S.list[0..S.n]);
    try testing.expectEqual(40, high(900, 20, 40));
    try testing.expectEqual(16, high(8, 20, 40));
}
