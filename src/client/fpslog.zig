//! cl_fpsLog 1: how fast the game ran, a line for each map played, printed when it ends and added to
//! fps.csv in the game's folder.  A frame that isn't played doesn't count: loading, paused, recorded
//! as a video, or with the window out of sight or focus (the platform layer slows those down).
//!
//! Two times are kept for each frame: from the end of the one before to its own end, which is what is
//! seen, and the part of it that wasn't spent waiting for com_maxfps.  With a limit every map looks the
//! same by the first; the second tells which are close to it.  It is the main thread's time, with its
//! waiting for the graphics card and for the screen.  What the card itself takes is a third time
//! (Card in src/render/gpu.zig), known while there is a limit and the card is done within it.  A card
//! with little to do runs slower to save power, so it could do with less than that.
//!
//! Nothing is allocated or written while the map is played.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");

const ms = 1_000_000;

/// How many frames took how long, to a hundredth of a millisecond
const Times = struct {
    const step = 10_000;
    /// those of 100 ms and longer are in the last one
    counts: [10_001]u32 = @splat(0),
    frames: u64 = 0,
    sum: u64 = 0,
    long_sum: u64 = 0,
    most: u64 = 0,

    fn add(t: *Times, ns: u64) void {
        const bin = @min(ns / step, t.counts.len - 1);
        t.counts[bin] += 1;
        t.frames += 1;
        t.sum += ns;
        if (bin == t.counts.len - 1) t.long_sum += ns;
        t.most = @max(t.most, ns);
    }

    /// What one in a bin took, near enough
    fn typical(t: *const Times, bin: usize) f64 {
        if (bin == t.counts.len - 1) return cast(f64, t.long_sum) / cast(f64, @max(1, t.counts[bin]));
        return (cast(f64, bin) + 0.5) * step;
    }

    fn mean(t: *const Times) f64 {
        return cast(f64, t.sum) / cast(f64, @max(1, t.frames));
    }

    /// The time that this share of the frames is within
    fn within(t: *const Times, share: f64) f64 {
        const wanted = share * cast(f64, t.frames);
        var seen: u64 = 0;
        for (t.counts, 0..) |n, bin| {
            seen += n;
            if (n != 0 and wanted <= cast(f64, seen)) return t.typical(bin);
        }
        return cast(f64, t.most);
    }

    /// The mean of the slowest, one in so many
    fn slowest(t: *const Times, one_in: u64) f64 {
        const wanted = @max(1, t.frames / one_in);
        var left = wanted;
        var sum: f64 = 0;
        var bin = t.counts.len;
        while (left != 0 and bin != 0) {
            bin -= 1;
            const n = @min(left, t.counts[bin]);
            if (n != 0) sum += cast(f64, n) * t.typical(bin);
            left -= n;
        }
        return sum / cast(f64, wanted);
    }

    fn over(t: *const Times, ns: f64) u64 {
        var n: u64 = 0;
        for (t.counts, 0..) |count, bin| {
            if (count != 0 and ns < t.typical(bin)) n += count;
        }
        return n;
    }
};

/// A slow moment: when, where the player was, and how long it took
const Moment = struct {
    at: u64 = 0,
    ns: u64 = 0,
    place: [3]f32 = @splat(0),
};

/// Keeps the longest, in order
fn keep(list: []Moment, new: Moment) void {
    var one = new;
    for (list) |*m| if (m.ns < one.ns) std.mem.swap(Moment, m, &one);
}

pub const Run = struct {
    seen: Times = .{},
    busy: Times = .{},
    card: Times = .{},
    /// the longest frames, and the seconds with the most work a frame (the main thread's or the card's)
    frames: [3]Moment = @splat(.{}),
    seconds: [3]Moment = @splat(.{}),
    /// 0: none yet
    began: u64 = 0,
    last: u64 = 0,
    // the second that goes on
    part: u64 = 0,
    part_busy: u64 = 0,
    part_card: u64 = 0,
    part_cards: u64 = 0,
    part_frames: u64 = 0,

    /// A frame that isn't played: the next one's time would have this in it
    pub fn skip(r: *Run) void {
        r.last = 0;
        r.nextSecond();
    }

    fn nextSecond(r: *Run) void {
        r.part = 0;
        r.part_busy = 0;
        r.part_card = 0;
        r.part_cards = 0;
        r.part_frames = 0;
    }

    /// `due`: when its waiting was over.  `card`: what the card took lately, 0 if that isn't known
    pub fn frame(r: *Run, due: u64, now: u64, card: u64, place: [3]f32) void {
        if (r.began == 0) r.began = now;
        defer r.last = now;
        if (r.last == 0) return;
        const all = now -| r.last;
        const work = @min(all, now -| due);
        r.seen.add(all);
        r.busy.add(work);
        if (card != 0) {
            r.card.add(card);
            r.part_card += card;
            r.part_cards += 1;
        }
        keep(&r.frames, .{ .at = now - r.began, .ns = all, .place = place });
        r.part += all;
        r.part_busy += work;
        r.part_frames += 1;
        if (r.part < 1000 * ms) return;
        keep(&r.seconds, .{ .at = now - r.began, .ns = @max(r.part_busy / r.part_frames, r.part_card / @max(1, r.part_cards)), .place = place });
        r.nextSecond();
    }

    /// Frames that stand out: twice as long as is usual, and 10 ms longer
    pub fn stutters(r: *const Run) u64 {
        const usual = r.seen.within(0.5);
        return r.seen.over(@max(2 * usual, usual + 10 * ms));
    }

    /// Whether what the card took is known of enough frames to go by
    fn cardKnown(r: *const Run) bool {
        return r.seen.frames <= 2 * r.card.frames;
    }

    /// The share of the frames that needed more than com_maxfps allows, in percent
    pub fn late(r: *const Run, maxfps: c_int) f64 {
        if (maxfps <= 0) return 0;
        const least = @divTrunc(1000, maxfps); // whole milliseconds, as Com_Frame has it
        return 100 * cast(f64, r.busy.over(cast(f64, least) * ms)) / cast(f64, @max(1, r.busy.frames));
    }
};

fn fps(ns: f64) f64 {
    return if (0 < ns) 1000 * ms / ns else 0;
}

fn inMs(ns: anytype) f64 {
    return cast(f64, ns) / ms;
}

/// What a run was of, for its line
const About = struct {
    kind: [:0]const u8 = "",
    map: [64]u8 = @splat(0),
    maxfps: c_int = 0,
    width: c_int = 0,
    height: c_int = 0,
    msaa: c_int = 0,
    supersample: f32 = 1,

    fn name(a: *const About) []const u8 {
        return std.mem.sliceTo(&a.map, 0);
    }
};

pub const header = "date,map,kind,seconds,frames,fps,fps_slowest_1_percent,fps_slowest_0.1_percent,longest_ms,stutters," ++
    "work_ms,work_ms_99_percent,card_ms,card_ms_99_percent,over_limit_percent,com_maxfps,width,height,msaa,supersample,longest_frames,slowest_seconds\n";

fn moments(w: *std.Io.Writer, list: []const Moment) !void {
    for (list, 0..) |m, i| {
        if (m.ns == 0) break;
        if (i != 0) try w.writeAll("; ");
        try w.print("{d:.1} ms at {d:.0} s ({d:.0} {d:.0} {d:.0})", .{ inMs(m.ns), inMs(m.at) / 1000, m.place[0], m.place[1], m.place[2] });
    }
}

fn line(w: *std.Io.Writer, date: []const u8, a: *const About, r: *const Run) !void {
    try w.print("{s},{s},{s},{d:.1},{d},{d:.1},{d:.1},{d:.1},{d:.1},{d},{d:.2},{d:.2},", .{
        date,                     a.name(),                  a.kind,
        inMs(r.seen.sum) / 1000,  r.seen.frames,             fps(r.seen.mean()),
        fps(r.seen.slowest(100)), fps(r.seen.slowest(1000)), inMs(r.seen.most),
        r.stutters(),             inMs(r.busy.mean()),       inMs(r.busy.within(0.99)),
    });
    if (r.cardKnown()) try w.print("{d:.2},{d:.2},", .{ inMs(r.card.mean()), inMs(r.card.within(0.99)) }) else try w.writeAll(",,");
    try w.print("{d:.1},{d},{d},{d},{d},{d:.2},", .{ r.late(a.maxfps), a.maxfps, a.width, a.height, a.msaa, a.supersample });
    try moments(w, &r.frames);
    try w.writeByte(',');
    try moments(w, &r.seconds);
    try w.writeByte('\n');
}

// ---- in the game -----------------------------------------------------------------

extern fn SDL_GetTicksNS() u64;
/// (src/render/gpu.zig)
extern fn UrtGpu_CardTime(wanted: c_int) u64;
/// (src/platform/video.zig) the window has no focus, or can't be seen
extern var plat_idle: c_int;
extern fn Com_Printf(fmt: [*:0]const u8, ...) void;

const file_name = "fps.csv";
/// fewer aren't worth a line
const frames_least = 100;

var cl_fpsLog: [*c]c.cvar_t = null;
var run: Run = .{};
var about: About = .{};
var due_at: u64 = 0;

pub fn init() void {
    cl_fpsLog = c.Cvar_Get("cl_fpsLog", "0", c.CVAR_ARCHIVE);
}

fn on() bool {
    return cl_fpsLog != null and cl_fpsLog.*.integer != 0;
}

/// Com_Frame has waited for com_maxfps
fn CL_FrameDue() callconv(.c) void {
    if (on()) due_at = SDL_GetTicksNS();
    @import("graph.zig").due();
}

comptime {
    if (!@import("builtin").is_test) @export(&CL_FrameDue, .{ .name = "CL_FrameDue" });
}

/// The end of each of the client's frames
pub fn frame() void {
    const card = UrtGpu_CardTime(@intFromBool(on()));
    if (!on()) return run.skip();
    if (c.cls.state != c.CA_ACTIVE or c.cl_paused.*.integer != 0 or plat_idle != 0 or c.CL_VideoRecording() != 0) return run.skip();
    if (run.began == 0) start();
    run.frame(due_at, SDL_GetTicksNS(), card, c.cl.snap.ps.origin);
}

fn start() void {
    about = .{
        .kind = if (c.CL_TimingDemo() != 0) "timedemo" else if (c.clc.demoplaying != 0) "demo" else "game",
        .maxfps = c.Cvar_VariableIntegerValue("com_maxfps"),
        .width = c.cls.glconfig.vidWidth,
        .height = c.cls.glconfig.vidHeight,
        .msaa = c.Cvar_VariableIntegerValue("r_ext_multisample"),
        .supersample = c.Cvar_VariableValue("r_supersample"),
    };
    // maps/<name>.bsp
    const path = std.mem.sliceTo(&c.cl.mapname, 0);
    const name = std.fs.path.stem(path);
    const n = @min(name.len, about.map.len - 1);
    @memcpy(about.map[0..n], name[0..n]);
}

/// The map ends (or the renderer starts again, perhaps with other settings).
/// Also after an error.
pub fn end() void {
    defer run = .{};
    if (run.seen.frames < frames_least) return;
    var now: c.qtime_t = undefined;
    _ = c.Com_RealTime(&now);
    var date_buf: [32]u8 = undefined;
    const date = std.fmt.bufPrint(&date_buf, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        cast(u32, now.tm_year + 1900), cast(u32, now.tm_mon + 1), cast(u32, now.tm_mday), cast(u32, now.tm_hour), cast(u32, now.tm_min),
    }) catch return;
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    line(&w, date, &about, &run) catch return;

    Com_Printf("%s: %.1f fps, the slowest 1%% %.1f, longest frame %.1f ms, %i stutters\n", @as([*:0]const u8, @ptrCast(&about.map)), fps(run.seen.mean()), fps(run.seen.slowest(100)), inMs(run.seen.most), cast(c_int, run.stutters()));
    Com_Printf("  %.2f ms of work a frame", inMs(run.busy.mean()));
    if (run.cardKnown()) Com_Printf(", %.2f ms for the graphics card", inMs(run.card.mean()));
    Com_Printf(" (added to %s)\n", @as([*:0]const u8, file_name));

    const new = c.FS_FileExists(file_name) == 0;
    const f = c.FS_FOpenFileAppend(file_name);
    if (f == 0) return;
    if (new) _ = c.FS_Write(header, header.len, f);
    _ = c.FS_Write(w.buffered().ptr, cast(c_int, w.buffered().len), f);
    c.FS_FCloseFile(f);
}

// ---- tests -----------------------------------------------------------------------

const testing = std.testing;

test "a steady run with a limit" {
    var r: Run = .{};
    // 100 a second, each with 4 ms of work
    for (1..502) |i| r.frame(i * 10 * ms - 4 * ms, i * 10 * ms, 0, .{ 1, 2, 3 });
    try testing.expectEqual(500, r.seen.frames);
    try testing.expectApproxEqAbs(100, fps(r.seen.mean()), 0.001);
    try testing.expectApproxEqAbs(4, inMs(r.busy.mean()), 0.001);
    try testing.expectApproxEqAbs(100, fps(r.seen.slowest(100)), 0.1);
    try testing.expectEqual(0, r.stutters());
    try testing.expectEqual(0, r.late(100));
    try testing.expectEqual(100, r.late(300)); // 3 ms
    try testing.expectEqual(0, r.late(0));
    try testing.expectEqual(4 * ms, r.seconds[2].ns);
}

test "one long frame, at its time and place" {
    var r: Run = .{};
    var t: u64 = 7000 * ms;
    for (0..1000) |i| {
        t += if (i == 300) 200 * ms else 5 * ms;
        r.frame(t - 5 * ms, t, 0, .{ cast(f32, i), 0, 0 });
    }
    try testing.expectEqual(1, r.stutters());
    try testing.expectEqual(200 * ms, r.seen.most);
    try testing.expectEqual(200 * ms, r.frames[0].ns);
    try testing.expectEqual(300, r.frames[0].place[0]);
    try testing.expectEqual((299 * 5 + 200) * ms, r.frames[0].at);
    try testing.expectEqual(5 * ms, r.frames[1].ns);
    // the slowest 9 of 999: this one, and 8 of 5 ms
    try testing.expectApproxEqAbs((200.0 + 8 * 5.005) / 9.0, inMs(r.seen.slowest(100)), 0.001);
    try testing.expectApproxEqAbs(5.005, inMs(r.seen.within(0.5)), 0.001);
}

test "the seconds with the most work" {
    var r: Run = .{};
    for (1..1002) |i| {
        const work: u64 = if (301 < i and i <= 401) 8 else 2;
        r.frame((i * 10 - work) * ms, i * 10 * ms, 0, .{ cast(f32, i), 0, 0 });
    }
    try testing.expectEqual(8 * ms, r.seconds[0].ns);
    try testing.expectEqual(401, r.seconds[0].place[0]);
    try testing.expectEqual(4000 * ms, r.seconds[0].at);
    try testing.expectEqual(2 * ms, r.seconds[1].ns);
}

test "what isn't played doesn't count" {
    var r: Run = .{};
    r.frame(0, 10 * ms, 0, @splat(0));
    try testing.expectEqual(0, r.seen.frames); // it has the loading in it
    r.frame(12 * ms, 20 * ms, 0, @splat(0));
    r.skip();
    r.frame(4990 * ms, 5000 * ms, 0, @splat(0));
    try testing.expectEqual(1, r.seen.frames);
    r.frame(5001 * ms, 5010 * ms, 0, @splat(0));
    try testing.expectEqual(2, r.seen.frames);
    try testing.expectEqual(10 * ms, r.seen.most);
    // nor in a second that it cut short
    for (1..99) |i| r.frame((5010 + i * 10 - 2) * ms, (5010 + i * 10) * ms, 0, @splat(0));
    try testing.expectEqual(0, r.seconds[0].ns);
    // it can't have worked for longer than it took
    r.frame(0, 6000 * ms, 0, @splat(0));
    try testing.expectEqual(10 * ms, r.busy.most);
}

test "a line has a field for each of the header's" {
    var r: Run = .{};
    for (1..502) |i| r.frame(i * 10 * ms - 4 * ms, i * 10 * ms, 0, .{ 1, -2.4, 3 });
    var a: About = .{ .kind = "game", .maxfps = 100, .width = 3440, .height = 1440, .msaa = 8 };
    @memcpy(a.map[0..8], "ut4_casa");
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try line(&w, "2026-12-30 09:05", &a, &r);
    try testing.expectStringStartsWith(w.buffered(), "2026-12-30 09:05,ut4_casa,game,5.0,500,100.0,");
    try testing.expectStringEndsWith(w.buffered(), "4.0 ms at 3 s (1 -2 3)\n");
    try testing.expectEqual(std.mem.countScalar(u8, header, ','), std.mem.countScalar(u8, w.buffered(), ','));
}

test "what the card takes" {
    var r: Run = .{};
    // 3 ms, but 9 in the third second; of every tenth frame it isn't known
    for (1..502) |i| {
        const heavy = 201 < i and i <= 301;
        r.frame(i * 10 * ms - ms, i * 10 * ms, if (i % 10 == 0) 0 else if (heavy) 9 * ms else 3 * ms, .{ cast(f32, i), 0, 0 });
    }
    try testing.expect(r.cardKnown());
    try testing.expectEqual(450, r.card.frames);
    try testing.expectApproxEqAbs(4.2, inMs(r.card.mean()), 0.001);
    try testing.expectEqual(9 * ms, r.seconds[0].ns);
    try testing.expectEqual(301, r.seconds[0].place[0]);
    try testing.expectEqual(3 * ms, r.seconds[1].ns);
    // the line leaves it out if it is known of too few
    var buf: [1024]u8 = undefined;
    for ([_]bool{ true, false }) |known| {
        var w: std.Io.Writer = .fixed(&buf);
        if (!known) r.card.frames = 249;
        try line(&w, "", &.{}, &r);
        try testing.expectEqual(known, std.mem.indexOf(u8, w.buffered(), ",,") == null or std.mem.indexOf(u8, w.buffered(), ",1.00,1.01,4.20,") != null);
        try testing.expectEqual(!known, std.mem.indexOf(u8, w.buffered(), ",1.00,1.01,,,") != null);
        try testing.expectEqual(std.mem.countScalar(u8, header, ','), std.mem.countScalar(u8, w.buffered(), ','));
    }
}
