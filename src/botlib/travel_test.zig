//! The bots' movement (travel.zig) vs. the C it replaced
//! (code/botlib/be_ai_move.c, renamed ref_* in test/bottravel_ref_move.c).
//! The helpers both call (memory, variables) are the Zig's, shared; the
//! engine's memory and printing are logged stubs (test/botai_ref.c), and the
//! AAS and the elementary actions made-up, logged ones
//! (test/bottravel_aas.c).  A scenario runs on the C and then on the Zig,
//! with the same world, calls and rand(): what they return, print, ask of
//! the AAS and press must be the same, and after each call the whole of the
//! bot's move state.
//!
//! A world has 24 reachabilities of every kind (and kinds there aren't),
//! elevators and bobbing platforms with entities at the ends of their way or
//! between, or none, and map entities for the model types.  The bots are put
//! near a reachability's start or end, at the distances the movement decides
//! by, looking about where it wants them to, on the ground, in the air, in
//! water, at a ladder, on a platform, a door or another entity.
//!
//! BOT_TRAVEL_RUNS=n scenarios (2000), BOT_TRAVEL_SEED, BOT_TRAVEL_OPS (calls
//! in a scenario, 80), BOT_TRAVEL_CONLY=1 only the C (for AddressSanitizer),
//! BOT_TRAVEL_DUMP=dir both logs of a difference, BOT_AI_ECHO=1 the log as it
//! goes.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
comptime {
    _ = @import("script.zig");
    _ = @import("precomp.zig");
    _ = @import("log.zig");
    _ = @import("lstruct.zig");
    _ = @import("memory.zig");
    _ = @import("libvar.zig");
    _ = @import("travel.zig");
}

const gpa = std.testing.allocator;
const Rng = std.Random;
const V3 = [3]f32;

extern fn u_start() void;
extern fn u_log(fmt: [*:0]const u8, ...) void;
extern fn u_log_text(len: *usize) [*]const u8;
extern fn u_log_clear() void;
extern fn u_side(side: c_int) void;
extern fn u_blocks() c_long;
extern fn u_hunk_clear() void;
extern fn u_files_clear() void;
extern fn u_files_open() c_int;
extern fn u_live() void;

extern fn t_world(seed: c_uint, areas: c_int, time: f32) void;
extern fn t_time(t: f32) void;
extern fn t_about(at: *const V3, area: c_int, onground: c_int, swimming: c_int, ladder: c_int, under: c_int, ahead: c_int, flat: c_int) void;
extern fn t_reach(from: c_int, r: *const c.aas_reachability_t) void;
extern fn t_model(n: c_int, mins: *const V3, maxs: *const V3) void;
extern fn t_ent(n: c_int, valid: c_int, @"type": c_int, model: c_int, weapon: c_int, origin: *const V3) void;
extern fn t_bsp(classname: ?[*:0]const u8, model: ?[*:0]const u8) void;
extern fn t_watch() void;
extern fn t_watched() c_int;
extern fn t_log_state(i: c_int) void;
extern fn t_lastreach() c_int;
extern fn t_area_of(p: *const V3) c_int;

const Goal = c.bot_goal_t;
const Result = c.bot_moveresult_t;

fn Side(comptime p: []const u8) type {
    const F = struct {
        fn f(comptime name: []const u8, comptime T: type) T {
            return @extern(T, .{ .name = p ++ name });
        }
    };
    const f = F.f;
    const v = [*c]f32;
    const i = c_int;
    return struct {
        const setup = f("BotSetupMoveAI", *const fn () callconv(.c) i);
        const shutdown = f("BotShutdownMoveAI", *const fn () callconv(.c) void);
        const modelTypes = f("BotSetBrushModelTypes", *const fn () callconv(.c) void);
        const alloc = f("BotAllocMoveState", *const fn () callconv(.c) i);
        const free = f("BotFreeMoveState", *const fn (i) callconv(.c) void);
        const init = f("BotInitMoveState", *const fn (i, *c.bot_initmove_t) callconv(.c) void);
        const reset = f("BotResetMoveState", *const fn (i) callconv(.c) void);
        const resetAvoid = f("BotResetAvoidReach", *const fn (i) callconv(.c) void);
        const resetLastAvoid = f("BotResetLastAvoidReach", *const fn (i) callconv(.c) void);
        const avoidSpot = f("BotAddAvoidSpot", *const fn (i, v, f32, i) callconv(.c) void);
        const moveToGoal = f("BotMoveToGoal", *const fn (*Result, i, ?*Goal, i) callconv(.c) void);
        const moveInDirection = f("BotMoveInDirection", *const fn (i, v, f32, i) callconv(.c) i);
        const area = f("BotReachabilityArea", *const fn (v, i) callconv(.c) i);
        const viewTarget = f("BotMovementViewTarget", *const fn (i, ?*Goal, i, f32, v) callconv(.c) i);
        const predict = f("BotPredictVisiblePosition", *const fn (v, i, ?*Goal, i, v) callconv(.c) i);
    };
}
const C = Side("ref_");
const Z = Side("");

fn envNum(name: [*:0]const u8, default: usize) usize {
    const v = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch default;
}

fn wanted(kind: []const u8) bool {
    const only = std.c.getenv("BOT_TRAVEL_ONLY") orelse return true;
    return std.mem.eql(u8, std.mem.span(only), kind);
}

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt ++ "\n", args, 0) catch return;
    u_log("%s", s.ptr);
}

fn bits(f: f32) u32 {
    return @bitCast(f);
}

/// a name, made a C string in a buffer of its own (8 at a time)
fn cz(s: []const u8) [*c]u8 {
    const S = struct {
        var bufs: [8][512]u8 = undefined;
        var at: usize = 0;
    };
    const b = &S.bufs[S.at];
    S.at = (S.at + 1) % 8;
    const n = @min(s.len, b.len - 1);
    @memcpy(b[0..n], s[0..n]);
    b[n] = 0;
    return b;
}

fn setVar(name: []const u8, value: []const u8) void {
    c.LibVarSet(cz(name), cz(value));
}

var stats: struct { scenarios: usize = 0, lines: usize = 0 } = .{};

/// The scenario on the C, then on the Zig: the same log and no blocks left
fn both(label: []const u8, seed: u64, comptime body: anytype) !void {
    var logs: [2][]u8 = .{ &.{}, &.{} };
    var blocks: [2]c_long = .{ 0, 0 };
    var open: [2]c_int = .{ 0, 0 };
    const conly = std.c.getenv("BOT_TRAVEL_CONLY") != null;
    inline for (.{ C, Z }, 0..) |S, side| run: {
        if (side == 1 and conly) break :run;
        u_side(side);
        u_log_clear();
        c.srand(@truncate(seed));
        const before = u_blocks();
        var prng = std.Random.DefaultPrng.init(seed);
        body(S, prng.random());
        c.LibVarDeAllocAll();
        u_hunk_clear();
        u_files_clear();
        blocks[side] = u_blocks() - before;
        if (blocks[side] != 0) u_live();
        open[side] = u_files_open();
        var len: usize = 0;
        const got = u_log_text(&len);
        logs[side] = try gpa.dupe(u8, got[0..len]);
    }
    defer for (logs) |l| gpa.free(l);
    if (conly) {
        if (blocks[0] != 0 or open[0] != 0) {
            std.debug.print("{s} (seed {d}): blocks left by the C: {d}, files open {d}\n", .{ label, seed, blocks[0], open[0] });
            return error.Leak;
        }
        return;
    }
    stats.scenarios += 1;
    stats.lines += std.mem.count(u8, logs[0], "\n");
    if (!std.mem.eql(u8, logs[0], logs[1])) {
        var line: usize = 1;
        var i: usize = 0;
        while (i < @min(logs[0].len, logs[1].len) and logs[0][i] == logs[1][i]) : (i += 1) {
            if (logs[0][i] == '\n') line += 1;
        }
        const a0 = if (std.mem.lastIndexOfScalar(u8, logs[0][0..i], '\n')) |k| k + 1 else 0;
        const e0 = std.mem.indexOfScalarPos(u8, logs[0], i, '\n') orelse logs[0].len;
        const e1 = std.mem.indexOfScalarPos(u8, logs[1], i, '\n') orelse logs[1].len;
        std.debug.print("{s} (seed {d}): the sides differ at line {d}:\n  c:   {s}\n  zig: {s}\n", .{ label, seed, line, logs[0][a0..e0], logs[1][a0..e1] });
        if (std.c.getenv("BOT_TRAVEL_DUMP")) |dir| dump(std.mem.span(dir), logs);
        return error.Differ;
    }
    if (blocks[0] != blocks[1] or blocks[0] != 0 or open[0] != 0 or open[1] != 0) {
        std.debug.print("{s} (seed {d}): blocks left: c {d}, zig {d}; files open: c {d}, zig {d}\n", .{ label, seed, blocks[0], blocks[1], open[0], open[1] });
        return error.Differ;
    }
}

fn dump(dir: []const u8, logs: [2][]u8) void {
    for (logs, [_][]const u8{ "c.log", "zig.log" }) |l, name| {
        var path: [1024]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ dir, name }, 0) catch return;
        const fp = c.fopen(p.ptr, "wb") orelse return;
        _ = c.fwrite(l.ptr, 1, l.len, fp);
        _ = c.fclose(fp);
    }
}

/// now and then (one in n)
fn rare(r: Rng, n: u32) bool {
    return r.uintLessThan(u32, n) == 0;
}

// ---- a made-up world ----

const NREACH = 24;
const NMODELS = 8;
/// the entities of the models: the platform of model n is entity MOVER + n
const MOVER = 10;
const Reach = c.aas_reachability_t;
var reaches: [NREACH]Reach = undefined;
var froms: [NREACH]c_int = undefined;
const Model = struct { mins: V3, maxs: V3, origin: V3 };
var models: [NMODELS]Model = undefined;

fn point(r: Rng) V3 {
    return .{ cast(f32, r.intRangeAtMost(i32, -600, 600)), cast(f32, r.intRangeAtMost(i32, -600, 600)), cast(f32, r.intRangeAtMost(i32, -100, 200)) };
}

/// the distances the movement decides by, and about them
const distances = [_]f32{ 0, 1, 3, 4.75, 5, 5.25, 7, 8.75, 9, 9.25, 10, 12, 15.75, 16, 16.25, 19.5, 20, 20.5, 23.75, 24, 24.25, 30, 31.5, 32, 32.5, 39, 47.5, 48, 48.5, 59.5, 60, 63.5, 64, 65, 69.5, 70, 75, 80, 81, 100, 105, 150, 300 };

fn near(r: Rng, p: V3) V3 {
    const d = distances[r.uintLessThan(usize, distances.len)];
    const out = p;
    // (along an axis the distance is exact)
    switch (r.uintLessThan(u32, 6)) {
        0 => return .{ p[0] + d, p[1], p[2] },
        1 => return .{ p[0] - d, p[1], p[2] },
        2 => return .{ p[0], p[1] + d, p[2] },
        3 => return .{ p[0], p[1] - d, p[2] },
        else => {
            const a = r.float(f32) * 6.2831853;
            return .{ out[0] + d * @cos(a), out[1] + d * @sin(a), p[2] };
        },
    }
}

fn mid(m: *const Model) V3 {
    return .{ (m.mins[0] + m.maxs[0]) * 0.5, (m.mins[1] + m.maxs[1]) * 0.5, (m.mins[2] + m.maxs[2]) * 0.5 };
}

/// the entity of a model at a place on its way: its ends, near them, between
fn placeMover(r: Rng, n: usize) void {
    const m = &models[n];
    m.origin = .{ 0, 0, 0 };
    for (&reaches) |*reach| {
        if (cast(usize, reach.facenum & 0xffff) != n) continue;
        switch (reach.traveltype & c.TRAVELTYPE_MASK) {
            c.TRAVEL_ELEVATOR => {
                const top = m.maxs[2];
                m.origin[2] = switch (r.uintLessThan(u32, 4)) {
                    0 => reach.start[2] - top - 1,
                    1 => reach.start[2] - top,
                    2 => reach.end[2] - top - 24,
                    else => cast(f32, r.intRangeAtMost(i32, -100, 100)),
                };
            },
            c.TRAVEL_FUNCBOB => {
                const flags = reach.facenum >> 16;
                const axis: usize = if (flags & 1 != 0) 0 else if (flags & 2 != 0) 1 else 2;
                const lo = cast(f32, reach.edgenum >> 16);
                const hi = cast(f32, @as(i16, @truncate(reach.edgenum)));
                const off = ([_]f32{ 0, 0, 8, 15.5, 16, 16.5, 23.5, 24, 24.5, -15.5, -20, 40 })[r.uintLessThan(usize, 12)];
                m.origin[axis] = (if (r.boolean()) lo else hi) - mid(m)[axis] + off;
            },
            else => continue,
        }
        break;
    }
    t_ent(cast(c_int, MOVER + n), @intFromBool(!rare(r, 12)), 4, cast(c_int, n), 0, &m.origin);
}

fn makeWorld(r: Rng) void {
    t_world(r.int(c_uint), r.intRangeAtMost(c_int, 3, 10), 10);
    for (&models, 0..) |*m, n| {
        const p = point(r);
        const half = V3{ cast(f32, r.intRangeAtMost(i32, 2, 8) * 8), cast(f32, r.intRangeAtMost(i32, 2, 8) * 8), cast(f32, r.intRangeAtMost(i32, 1, 4) * 4) };
        m.* = .{ .mins = .{ p[0] - half[0], p[1] - half[1], p[2] - half[2] }, .maxs = .{ p[0] + half[0], p[1] + half[1], p[2] + half[2] }, .origin = .{ 0, 0, 0 } };
        t_model(cast(c_int, n), &m.mins, &m.maxs);
    }
    // (all of one kind now and then, for more of its rare cases)
    const only: ?c_int = if (rare(r, 3)) r.intRangeAtMost(c_int, 2, 19) else null;
    for (&reaches, &froms, 0..) |*reach, *from, k| {
        // (every kind there is, 2 to 19, then any, one not there now and then)
        var kind: c_int = if (k < 18) cast(c_int, k + 2) else r.intRangeAtMost(c_int, 2, 19);
        if (rare(r, 12)) kind = ([_]c_int{ 0, 1, 20, 300 })[r.uintLessThan(usize, 4)];
        if (only) |o| kind = o;
        if (rare(r, 10)) kind |= c.TRAVELFLAG_NOTTEAM1;
        const n = r.uintLessThan(usize, NMODELS);
        const m = &models[n];
        const start = if (rare(r, 3)) near(r, reaches[r.uintLessThan(usize, @max(k, 1))].end) else point(r);
        reach.* = std.mem.zeroes(Reach);
        reach.start = if (k == 0) point(r) else start;
        reach.end = if (rare(r, 4)) near(r, reach.start) else point(r);
        reach.end[2] += cast(f32, r.intRangeAtMost(i32, -40, 40));
        // along an axis, for distances that come out exactly
        if (rare(r, 3)) reach.end = .{ reach.start[0] + cast(f32, r.intRangeAtMost(i32, -400, 400)), reach.start[1], reach.end[2] };
        reach.traveltype = kind;
        reach.traveltime = r.intRangeAtMost(u16, 0, 60);
        const t = kind & c.TRAVELTYPE_MASK;
        if (t == c.TRAVEL_ELEVATOR or t == c.TRAVEL_FUNCBOB) {
            const at = mid(m);
            reach.start = near(r, at);
            reach.facenum = cast(c_int, n);
            if (t == c.TRAVEL_FUNCBOB) {
                const flags = r.intRangeLessThan(c_int, 0, 4);
                reach.facenum |= flags << 16;
                const lo = r.intRangeAtMost(i32, -300, 300);
                const hi = r.intRangeAtMost(i32, -300, 300);
                reach.edgenum = (lo << 16) | (hi & 0xffff);
            }
        }
        from.* = t_area_of(&reach.start);
        reach.areanum = if (rare(r, 5)) r.intRangeAtMost(c_int, 1, 10) else t_area_of(&reach.end);
        if (from.* == 0) from.* = r.intRangeAtMost(c_int, 1, 10);
        t_reach(from.*, reach);
    }
    for (0..NMODELS) |n| placeMover(r, n);
    // the grapple, and others
    for (1..5) |n| t_ent(cast(c_int, n), @intFromBool(r.boolean()), r.intRangeAtMost(c_int, 2, 3), r.intRangeAtMost(c_int, 0, 12), r.intRangeAtMost(c_int, 9, 10), &point(r));
    // a model past the types
    t_ent(5, 1, 0, ([_]c_int{ 256, 300, -1, 100000 })[r.uintLessThan(usize, 4)], 0, &point(r));
    var buf: [32]u8 = undefined;
    for (0..NMODELS) |n| {
        // the type of its first reachability, or any
        var kind: []const u8 = ([_][]const u8{ "func_door", "func_static", "func_plat", "func_bobbing", "func_train" })[r.uintLessThan(usize, 5)];
        for (&reaches) |*reach| {
            const t = reach.traveltype & c.TRAVELTYPE_MASK;
            if ((t != c.TRAVEL_ELEVATOR and t != c.TRAVEL_FUNCBOB) or cast(usize, reach.facenum & 0xffff) != n) continue;
            if (!rare(r, 8)) kind = if (t == c.TRAVEL_ELEVATOR) "func_plat" else "Func_Bobbing";
            break;
        }
        t_bsp(if (rare(r, 30)) null else cz(kind), if (rare(r, 30)) null else cz(std.fmt.bufPrint(&buf, "*{d}", .{n}) catch unreachable));
    }
    if (rare(r, 4)) t_bsp("func_plat", ([_][*:0]const u8{ "", "*255", "*256", "*257", "*-1", "*99999" })[r.uintLessThan(usize, 6)]);
}

// ---- the bots ----

const NBOTS = 3;

fn angleTo(from: V3, to: V3) V3 {
    var d = V3{ to[0] - from[0], to[1] - from[1], to[2] - from[2] };
    var a: V3 = undefined;
    c.vectoangles(&d, &a);
    return a;
}

/// Puts the bot somewhere that matters to a reachability
fn place(r: Rng, S: type, handle: c_int, now: f32, reach_: *Reach, from: c_int, frame: usize) V3 {
    var im = std.mem.zeroes(c.bot_initmove_t);
    const t = reach_.traveltype & c.TRAVELTYPE_MASK;
    var at = near(r, if (rare(r, 3)) reach_.end else reach_.start);
    if (rare(r, 8)) {
        // past the end, on the way it goes
        const d = distances[r.uintLessThan(usize, distances.len)];
        const x = reach_.end[0] - reach_.start[0];
        const y = reach_.end[1] - reach_.start[1];
        const l = @max(@sqrt(x * x + y * y), 1);
        at = .{ reach_.end[0] + d * x / l, reach_.end[1] + d * y / l, reach_.end[2] };
    }
    var under: c_int = c.ENTITYNUM_WORLD;
    // a grapple: shot from the start, then hanging at the end
    const grapple = t == c.TRAVEL_GRAPPLEHOOK and !rare(r, 4);
    if (grapple) at = if (frame == 0) reach_.start else .{ reach_.end[0] + ([_]f32{ 0, 1, 2, 3, 46, 47, 48, 50, 60, 62, 63 })[r.uintLessThan(usize, 11)], reach_.end[1], reach_.end[2] };
    if (!grapple and rare(r, 5)) at[2] += ([_]f32{ -40, -10, 5, 20, 33, 70 })[r.uintLessThan(usize, 6)];
    if (rare(r, 10)) under = c.ENTITYNUM_NONE;
    if (rare(r, 12)) under = ([_]c_int{ 1, 2, 5, -1, MOVER + 3, MOVER + 5 })[r.uintLessThan(usize, 6)];
    if ((t == c.TRAVEL_ELEVATOR or t == c.TRAVEL_FUNCBOB) and r.boolean()) {
        // on the platform
        const n = cast(usize, reach_.facenum & 0xffff);
        const m = &models[n];
        const p = mid(m);
        at = near(r, .{ p[0] + m.origin[0], p[1] + m.origin[1], m.maxs[2] + m.origin[2] + 24 });
        if (rare(r, 3)) at[2] = reach_.end[2] + ([_]f32{ 0, 31.5, 32, 32.5, 33, -32.5, -33 })[r.uintLessThan(usize, 7)];
        under = cast(c_int, MOVER + n);
    }
    im.origin = at;
    im.viewoffset = .{ 0, 0, 26 };
    im.velocity = .{ cast(f32, r.intRangeAtMost(i32, -300, 300)), cast(f32, r.intRangeAtMost(i32, -300, 300)), ([_]f32{ 0, 0, 49, 50, 200, 249, 250, 270, -100, -400 })[r.uintLessThan(usize, 10)] };
    if (rare(r, 6)) im.velocity = .{ 0, 0, 0 };
    im.entitynum = handle;
    im.client = handle - 1;
    im.thinktime = if (r.boolean()) 0.1 else 0.05;
    im.presencetype = if (rare(r, 4)) c.PRESENCE_CROUCH else c.PRESENCE_NORMAL;
    // looking about where the movement wants it to
    im.viewangles = if (t == c.TRAVEL_GRAPPLEHOOK) angleTo(.{ at[0], at[1], at[2] + 26 }, reach_.end) else angleTo(at, .{ reach_.start[0], reach_.start[1], at[2] });
    if (t != c.TRAVEL_GRAPPLEHOOK) im.viewangles[0] = if (rare(r, 8)) 0 else 90;
    if (!grapple or r.boolean()) for (im.viewangles[0..2]) |*a| {
        a.* += ([_]f32{ 0, 0, 0, 0, 1, 1.9, 2.02, 2.1, -1.9, -2.02, 4.9, 5.1, -4.9, 20 })[r.uintLessThan(usize, 14)];
        if (rare(r, 5)) a.* += if (r.boolean()) 360 else -360;
        if (rare(r, 40)) a.* += 180;
    };
    for ([_]c_int{ c.MFL_ONGROUND, c.MFL_TELEPORTED, c.MFL_WATERJUMP, c.MFL_WALK, c.MFL_GRAPPLEPULL, c.MFL_ACTIVEGRAPPLE }) |f| {
        if (rare(r, if (f == c.MFL_WALK) 3 else 8)) im.or_moveflags |= f;
    }
    const ahead: c_int = if (rare(r, 6)) MOVER + r.intRangeLessThan(c_int, 0, NMODELS) else if (r.boolean()) c.ENTITYNUM_WORLD else c.ENTITYNUM_NONE;
    const area: c_int = if (rare(r, 25)) 0 else if (rare(r, 4)) -1 else from;
    const air = rare(r, 3);
    t_about(&at, area, @intFromBool(!air), @intFromBool(rare(r, 8)), @intFromBool(rare(r, 12)), under, ahead, @intFromBool(!rare(r, 3)));
    t_time(now);
    S.init(handle, &im);
    return at;
}

fn logResult(res: *const Result) void {
    const v = res.movedir;
    const a = res.ideal_viewangles;
    log("result failure {d} type {d} blocked {d} by {d} travel {d} flags {d} weapon {d} dir {x} {x} {x} view {x} {x} {x}", .{ res.failure, res.type, res.blocked, res.blockentity, res.traveltype, res.flags, res.weapon, bits(v[0]), bits(v[1]), bits(v[2]), bits(a[0]), bits(a[1]), bits(a[2]) });
}

fn somewhere(r: Rng) Goal {
    var g = std.mem.zeroes(Goal);
    const reach = &reaches[r.uintLessThan(usize, NREACH)];
    g.origin = near(r, reach.end);
    g.areanum = if (rare(r, 30)) 0 else reach.areanum;
    g.entitynum = r.intRangeLessThan(c_int, 0, 8);
    return g;
}

fn anyHandle(r: Rng, handles: []const c_int) c_int {
    if (rare(r, 40)) return ([_]c_int{ 0, -1, 65, 64, 30 })[r.uintLessThan(usize, 5)];
    return handles[r.uintLessThan(usize, handles.len)];
}

fn travelBody(comptime S: type, r: Rng) void {
    t_watch();
    makeWorld(r);
    for ([_][]const u8{ "sv_step", "sv_maxbarrier", "offhandgrapple", "weapindex_grapple", "entitytypemissile", "sv_gravity" }, [_][]const u8{ "24", "43", "1", "9", "2", "300" }) |name, value| {
        if (rare(r, 5)) setVar(name, value);
    }
    if (rare(r, 5)) setVar("offhandgrapple", "0.5");
    if (rare(r, 8)) setVar("sv_maxbarrier", "32.3");
    // (so low that a jump doesn't come down in time)
    if (rare(r, 8)) setVar("sv_gravity", "3");
    c.bot_developer = @intFromBool(r.boolean());
    log("setup {d}", .{S.setup()});
    if (rare(r, 25)) {
        // every state, and one more
        var all: [c.MAX_CLIENTS + 1]c_int = undefined;
        for (&all) |*a| a.* = S.alloc();
        log("all {d} {d}", .{ all[0], all[c.MAX_CLIENTS] });
        for (all) |a| if (a != 0) S.free(a);
        t_watch();
    }
    var handles: [NBOTS]c_int = undefined;
    for (&handles) |*k| k.* = S.alloc();
    const allflags: c_int = -1;
    // (0.125 for sums without rounding, so that a time can be just reached)
    const tick: f32 = if (r.boolean()) 0.1 else 0.125;
    var now: f32 = 10;
    var goals: [NBOTS]Goal = undefined;
    for (&goals) |*g| g.* = somewhere(r);
    const ops = envNum("BOT_TRAVEL_OPS", 80);
    for (0..ops) |_| {
        now += ([_]f32{ 0, tick / 2, tick, tick, 2 * tick, 0.5, 2, 5, 6, 7 })[r.uintLessThan(usize, 10)];
        const b = r.uintLessThan(usize, NBOTS);
        const handle = handles[b];
        const k = r.uintLessThan(usize, NREACH);
        var at = place(r, S, handle, now, &reaches[k], froms[k], 0);
        if (rare(r, 4)) goals[b] = somewhere(r);
        const travelflags: c_int = if (rare(r, 10)) ~@as(c_int, ([_]c_int{ c.TFL_WALK, 1 << 30, c.TFL_WATER, c.TFL_JUMPPAD })[r.uintLessThan(usize, 4)]) else allflags;
        var target = V3{ -1, -1, -1 };
        switch (r.uintLessThan(u32, 41)) {
            0...24 => {
                // a few frames of it
                const grapple = reaches[k].traveltype & c.TRAVELTYPE_MASK == c.TRAVEL_GRAPPLEHOOK;
                for (1..if (grapple) 8 else r.intRangeAtMost(usize, 2, 5)) |frame| {
                    var res: Result = undefined;
                    @memset(std.mem.asBytes(&res), 0x77);
                    const hd = anyHandle(r, &.{handle});
                    S.moveToGoal(&res, hd, if (rare(r, 60)) null else &goals[b], travelflags);
                    log("to goal {d} area {d}", .{ hd, goals[b].areanum });
                    // (with no state the C leaves the caller's)
                    logResult(&res);
                    if (0 < t_watched()) t_log_state(cast(c_int, b));
                    if (!grapple and r.boolean()) break;
                    now += if (rare(r, 6)) 0.5 else tick;
                    // (mostly about the reachability it took)
                    const n = t_lastreach();
                    const on = if (0 < n and n <= NREACH and !rare(r, 4)) cast(usize, n - 1) else k;
                    at = place(r, S, handle, now, &reaches[on], froms[on], frame);
                }
            },
            25...28 => {
                var dir = near(r, .{ 0, 0, cast(f32, r.intRangeAtMost(i32, -5, 5)) });
                const speed = ([_]f32{ 400, 200, 0, 100, 400, 320 })[r.uintLessThan(usize, 6)];
                log("in direction: {d}", .{S.moveInDirection(anyHandle(r, &.{handle}), &dir, speed, r.intRangeLessThan(c_int, 0, 8))});
            },
            29 => log("area: {d}", .{S.area(&at, handle)}),
            30 => log("area: {d}", .{S.area(&at, handle)}),
            31, 32 => {
                const n = S.viewTarget(anyHandle(r, &.{handle}), if (rare(r, 30)) null else &goals[b], travelflags, ([_]f32{ 0, 50, 300, 1000, 3000 })[r.uintLessThan(usize, 5)], &target);
                log("view target {d}: {x} {x} {x}", .{ n, bits(target[0]), bits(target[1]), bits(target[2]) });
            },
            33 => {
                const n = S.predict(&at, froms[k], if (rare(r, 30)) null else &goals[b], travelflags, &target);
                log("predict {d}: {x} {x} {x}", .{ n, bits(target[0]), bits(target[1]), bits(target[2]) });
            },
            34 => {
                var p = near(r, if (r.boolean()) reaches[k].start else reaches[k].end);
                S.avoidSpot(anyHandle(r, &.{handle}), &p, ([_]f32{ 10, 40, 160, 400 })[r.uintLessThan(usize, 4)], ([_]c_int{ 0, 1, 1, 2, 2, 2 })[r.uintLessThan(usize, 6)]);
            },
            35 => {
                var p = near(r, reaches[k].start);
                // (past all there is room for)
                if (rare(r, 3)) for (0..34) |_| S.avoidSpot(handle, &p, 1, 2);
                if (rare(r, 2)) S.avoidSpot(handle, &p, 1, c.AVOID_CLEAR);
            },
            36 => S.resetLastAvoid(anyHandle(r, &.{handle})),
            37 => if (r.boolean()) S.resetAvoid(anyHandle(r, &.{handle})) else S.reset(anyHandle(r, &.{handle})),
            38 => {
                for (0..NMODELS) |n| if (r.boolean()) placeMover(r, n);
                S.modelTypes();
            },
            39 => {
                // on the same way again and again, for another goal each time,
                // till it is avoided, and just when that is over
                var other = somewhere(r);
                for (0..8) |n| {
                    var res = std.mem.zeroes(Result);
                    S.moveToGoal(&res, handle, if (n & 1 == 0) &other else &goals[b], allflags);
                    logResult(&res);
                    t_log_state(cast(c_int, b));
                    now += if (n < 5) 0.5 else ([_]f32{ 0.5, 5.5, 6 })[r.uintLessThan(usize, 3)];
                    t_time(now);
                }
            },
            else => {
                const bad = ([_]c_int{ 0, -5, 65, 60 })[r.uintLessThan(usize, 4)];
                S.free(bad);
            },
        }
        t_log_state(cast(c_int, b));
    }
    if (r.boolean()) S.free(handles[1]);
    S.shutdown();
}

test "the bots' movement" {
    u_start();
    const runs = envNum("BOT_TRAVEL_RUNS", 2000);
    const seed0: u64 = envNum("BOT_TRAVEL_SEED", 1);
    for (0..runs) |i| try both("travel", seed0 *% 0x9e3779b97f4a7c15 +% i, travelBody);
    std.debug.print("travel: {d} scenarios the same, {d} lines\n", .{ stats.scenarios, stats.lines });
}
