//! The bot library's goals (goal.zig) vs. the C it replaced
//! (code/botlib/be_ai_goal.c, renamed ref_* in test/botgoal_ref_goal.c).
//! The helpers both call (memory, variables, the parser, structures, the
//! fuzzy weights) are the Zig's, shared; the engine's memory, files and
//! printing are logged stubs (test/botai_ref.c), and the AAS a made-up one
//! (test/botgoal_aas.c): the map's entities, the game's entities and the
//! time set by the test, the areas, traces and travel times made up from
//! the points.  A scenario runs on the C and then on the Zig, with the same
//! files, calls and rand(): what they return, print, log, allocate and give
//! back must be the same, and nothing may be left allocated.
//!
//! Made-up item configs (items.c: fields missing, broken, too many, cut
//! short), item weights, maps (items, floating ones, roam items, map
//! locations, camp spots, keys missing) and game entities appearing,
//! moving, changing model and going; goal states with their weights
//! loaded, loaded again and freed, their goal stacks and avoid goals, and
//! goals chosen from them.  With BOT_GOAL_CORPUS=dir (a folder with
//! botfiles/ in it, as the game's pk3s have it) the shipped items.c and
//! each shipped bot's item weights.
//!
//! BOT_GOAL_RUNS=n scenarios (2000), BOT_GOAL_SEED, BOT_GOAL_OPS (calls in a
//! scenario, 80), BOT_GOAL_ONLY=goal|corpus, BOT_GOAL_CONLY=1 only the C
//! (for AddressSanitizer), BOT_GOAL_DUMP=dir both logs of a difference,
//! BOT_AI_ECHO=1 the log as it goes.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
comptime {
    _ = @import("script.zig");
    _ = @import("precomp.zig");
    _ = @import("memory.zig");
    _ = @import("libvar.zig");
    _ = @import("log.zig");
    _ = @import("lstruct.zig");
    _ = @import("weight.zig");
    _ = @import("goal.zig");
}

const gpa = std.testing.allocator;
const Rng = std.Random;

extern fn u_start() void;
extern fn u_log(fmt: [*:0]const u8, ...) void;
extern fn u_log_text(len: *usize) [*]const u8;
extern fn u_log_clear() void;
extern fn u_side(side: c_int) void;
extern fn u_blocks() c_long;
extern fn u_hunk_clear() void;
extern fn u_files_clear() void;
extern fn u_file_add(name: [*:0]const u8, data: [*]const u8, len: c_int) void;
extern fn u_folder(path: [*:0]const u8) void;
extern fn u_files_open() c_int;
extern fn u_live() void;

extern fn g_world(seed: c_uint, areas: c_int, loaded: c_int, time: f32) void;
extern fn g_time(t: f32) void;
extern fn g_bsp_ent() c_int;
extern fn g_bsp_pair(e: c_int, k: [*:0]const u8, v: [*:0]const u8) void;
extern fn g_ent(n: c_int, valid: c_int, @"type": c_int, model: c_int, origin: *const [3]f32, lastvis: *const [3]f32, ltime: f32) void;

const Goal = c.bot_goal_t;

fn Side(comptime p: []const u8) type {
    const F = struct {
        fn f(comptime name: []const u8, comptime T: type) T {
            return @extern(T, .{ .name = p ++ name });
        }
    };
    const f = F.f;
    const s = [*c]u8;
    const v = [*c]f32;
    return struct {
        const setup = f("BotSetupGoalAI", *const fn () callconv(.c) c_int);
        const shutdown = f("BotShutdownGoalAI", *const fn () callconv(.c) void);
        const initLevelItems = f("BotInitLevelItems", *const fn () callconv(.c) void);
        const updateEntityItems = f("BotUpdateEntityItems", *const fn () callconv(.c) void);
        const alloc = f("BotAllocGoalState", *const fn (c_int) callconv(.c) c_int);
        const free = f("BotFreeGoalState", *const fn (c_int) callconv(.c) void);
        const loadWeights = f("BotLoadItemWeights", *const fn (c_int, s) callconv(.c) c_int);
        const freeWeights = f("BotFreeItemWeights", *const fn (c_int) callconv(.c) void);
        const reset = f("BotResetGoalState", *const fn (c_int) callconv(.c) void);
        const resetAvoid = f("BotResetAvoidGoals", *const fn (c_int) callconv(.c) void);
        const removeAvoid = f("BotRemoveFromAvoidGoals", *const fn (c_int, c_int) callconv(.c) void);
        const push = f("BotPushGoal", *const fn (c_int, *Goal) callconv(.c) void);
        const pop = f("BotPopGoal", *const fn (c_int) callconv(.c) void);
        const empty = f("BotEmptyGoalStack", *const fn (c_int) callconv(.c) void);
        const dumpAvoid = f("BotDumpAvoidGoals", *const fn (c_int) callconv(.c) void);
        const dumpStack = f("BotDumpGoalStack", *const fn (c_int) callconv(.c) void);
        const goalName = f("BotGoalName", *const fn (c_int, s, c_int) callconv(.c) void);
        const top = f("BotGetTopGoal", *const fn (c_int, *Goal) callconv(.c) c_int);
        const second = f("BotGetSecondGoal", *const fn (c_int, *Goal) callconv(.c) c_int);
        const ltg = f("BotChooseLTGItem", *const fn (c_int, v, [*c]c_int, c_int) callconv(.c) c_int);
        const nbg = f("BotChooseNBGItem", *const fn (c_int, v, [*c]c_int, c_int, ?*Goal, f32) callconv(.c) c_int);
        const touching = f("BotTouchingGoal", *const fn (v, *Goal) callconv(.c) c_int);
        const inVis = f("BotItemGoalInVisButNotVisible", *const fn (c_int, v, v, *Goal) callconv(.c) c_int);
        const levelItemGoal = f("BotGetLevelItemGoal", *const fn (c_int, s, *Goal) callconv(.c) c_int);
        const campSpot = f("BotGetNextCampSpotGoal", *const fn (c_int, *Goal) callconv(.c) c_int);
        const mapLocation = f("BotGetMapLocationGoal", *const fn (s, *Goal) callconv(.c) c_int);
        const avoidTime = f("BotAvoidGoalTime", *const fn (c_int, c_int) callconv(.c) f32);
        const setAvoidTime = f("BotSetAvoidGoalTime", *const fn (c_int, c_int, f32) callconv(.c) void);
        const interbreed = f("BotInterbreedGoalFuzzyLogic", *const fn (c_int, c_int, c_int) callconv(.c) void);
        const save = f("BotSaveGoalFuzzyLogic", *const fn (c_int, s) callconv(.c) void);
        const mutate = f("BotMutateGoalFuzzyLogic", *const fn (c_int, f32) callconv(.c) void);
    };
}
const C = Side("ref_");
const Z = Side("");

fn envNum(name: [*:0]const u8, default: usize) usize {
    const v = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch default;
}

fn wanted(kind: []const u8) bool {
    const only = std.c.getenv("BOT_GOAL_ONLY") orelse return true;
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
    const conly = std.c.getenv("BOT_GOAL_CONLY") != null;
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
        if (std.c.getenv("BOT_GOAL_DUMP")) |dir| dump(std.mem.span(dir), logs);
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

// ---- made-up files ----

const Text = struct {
    buf: [1 << 18]u8 = undefined,
    len: usize = 0,
    fn add(t: *Text, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(t.buf[t.len..], fmt, args) catch return;
        t.len += s.len;
    }
    fn put(t: *Text, s: []const u8) void {
        const n = @min(s.len, t.buf.len - t.len);
        @memcpy(t.buf[t.len..][0..n], s[0..n]);
        t.len += n;
    }
    fn file(t: *Text, name: []const u8) void {
        u_file_add(cz(name), &t.buf, cast(c_int, t.len));
        t.len = 0;
    }
    /// the file, now and then cut short
    fn fileCut(t: *Text, r: Rng, name: []const u8) void {
        if (!rich and rare(r, 8) and 0 < t.len) t.len = r.uintLessThan(usize, t.len);
        t.file(name);
    }
};
var text: Text = .{};

/// a scenario where items are to be had: whole files, more items, no flags
/// keeping them out (else goals are seldom chosen)
var rich = false;

/// now and then (one in n)
fn rare(r: Rng, n: u32) bool {
    return r.uintLessThan(u32, n) == 0;
}

// ---- made-up items, weights and maps ----

const classnames = [_][]const u8{ "item_health", "item_armor", "weapon_gun", "weapon_rifle", "ammo_box", "item_botroam", "team_flag", "holdable_kit", "item_quad", "weapon_long_name_of_a_weapon_xy", "a_classname_past_the_thirty_two_of_its_field" };
const itemNames = [_][]const u8{ "Health", "Armor", "Gun", "Rifle", "Ammo", "Roam", "Flag", "Kit", "Quad", "health", "GUN", "none" };
const places = [_][]const u8{ "Red Base", "blue base", "Mid", "RED BASE", "Tower", "" };

fn pick(r: Rng, list: []const []const u8) []const u8 {
    return list[r.uintLessThan(usize, list.len)];
}

fn vec3(t: *Text, r: Rng) void {
    t.add("{{{d},{d},{d}}}", .{ r.intRangeAtMost(i32, -20, 0), r.intRangeAtMost(i32, -20, 0), r.intRangeAtMost(i32, -24, 4) });
}

fn itemsFile(t: *Text, r: Rng) void {
    const n = if (rare(r, 30)) @as(u32, 40) else r.uintLessThan(u32, 10);
    for (0..n) |k| {
        if (rare(r, 80)) t.add("itemnfo ", .{}) else t.add("iteminfo ", .{});
        const cn = if (n == 40) "ammo_box" else pick(r, &classnames);
        if (rare(r, 60)) t.add("{s}\n", .{cn}) else t.add("\"{s}\"\n", .{cn});
        t.add("{{\n", .{});
        if (!rare(r, 8)) t.add("name \"{s}\"\n", .{pick(r, &itemNames)});
        if (rich or !rare(r, 8)) t.add("model \"models/{d}.md3\"\n", .{k});
        if (rich or !rare(r, 10)) t.add("modelindex {d}\n", .{r.uintLessThan(u32, 7)});
        if (!rare(r, 6)) t.add("type {d}\n", .{r.uintLessThan(u32, 4)});
        if (!rare(r, 6)) t.add("index {d}\n", .{r.uintLessThan(u32, 40)});
        if (!rare(r, 5)) t.add("respawntime {d}\n", .{switch (r.uintLessThan(u32, 5)) {
            0 => @as(i32, 0),
            1 => -3,
            2 => 5,
            3 => 120,
            else => 30,
        }});
        if (rare(r, 60)) t.add("speed 3\n", .{});
        if (!rare(r, 6)) {
            t.add("mins ", .{});
            vec3(t, r);
            t.add("\n", .{});
        }
        if (!rare(r, 6)) {
            t.add("maxs {{{d},{d},{d}}}\n", .{ r.intRangeAtMost(i32, 0, 20), r.intRangeAtMost(i32, 0, 20), r.intRangeAtMost(i32, 0, 30) });
        }
        t.put(if (rare(r, 80)) "\n" else "}\n");
    }
}

fn weightsFile(t: *Text, r: Rng) void {
    for (classnames) |cn| {
        if (!rich and rare(r, 4)) continue;
        t.add("weight \"{s}\"\n{{\n", .{cn});
        if (r.boolean()) {
            t.add("return {d};\n", .{r.uintLessThan(u32, 200)});
        } else {
            t.add("switch({d})\n{{\ncase {d}: return {d};\n", .{ r.uintLessThan(u32, 8), r.uintLessThan(u32, 5), r.uintLessThan(u32, 300) });
            if (rare(r, 3)) t.add("default: return balance({d}, {d}, {d});\n", .{ r.uintLessThan(u32, 100), r.uintLessThan(u32, 50), r.uintLessThan(u32, 150) }) else t.add("default: return {d};\n", .{r.uintLessThan(u32, 100)});
            t.add("}}\n", .{});
        }
        t.add("}}\n", .{});
    }
}

/// a point: on a grid of 8 now and then off it, now and then in solid
fn point(r: Rng) [3]f32 {
    var p: [3]f32 = undefined;
    p[0] = cast(f32, r.intRangeAtMost(i32, -128, 128) * 8);
    p[1] = cast(f32, r.intRangeAtMost(i32, -128, 128) * 8);
    p[2] = cast(f32, r.intRangeAtMost(i32, -12, 60) * 8);
    if (rare(r, 4)) p[0] += 0.5 * cast(f32, r.intRangeAtMost(i32, -3, 3));
    if (rare(r, 30)) p[2] = -5000;
    return p;
}

var origins: [128][3]f32 = undefined;
var numOrigins: usize = 0;

fn mapEntities(r: Rng, names: []const []const u8) void {
    numOrigins = 0;
    var buf: [128]u8 = undefined;
    const n = if (rich) r.intRangeAtMost(u32, 20, 60) else r.uintLessThan(u32, 50);
    for (0..n) |_| {
        const e = g_bsp_ent();
        const p = point(r);
        if (numOrigins < origins.len) {
            origins[numOrigins] = p;
            numOrigins += 1;
        }
        const kind = if (rich and rare(r, 2)) 9 else r.uintLessThan(u32, 10);
        const cn: []const u8 = switch (kind) {
            0 => "target_location",
            1 => "info_camp",
            2 => "func_door",
            else => pick(r, names),
        };
        if (!rare(r, 40)) g_bsp_pair(e, "classname", cz(cn));
        if (!rare(r, 30)) g_bsp_pair(e, "origin", cz(std.fmt.bufPrint(&buf, "{d} {d} {d}", .{ p[0], p[1], p[2] }) catch unreachable));
        if (r.boolean()) g_bsp_pair(e, "spawnflags", if (r.boolean()) "1" else "3");
        if (!rich and rare(r, 6)) g_bsp_pair(e, "notfree", "1");
        if (!rich and rare(r, 6)) g_bsp_pair(e, "notteam", "1");
        if (!rich and rare(r, 6)) g_bsp_pair(e, "notsingle", "1");
        if (!rich and rare(r, 8)) g_bsp_pair(e, "notbot", "1");
        if (r.boolean()) g_bsp_pair(e, "weight", cz(std.fmt.bufPrint(&buf, "{d}", .{r.uintLessThan(u32, 4)}) catch unreachable));
        if (kind < 2) {
            if (!rare(r, 8)) g_bsp_pair(e, "message", cz(pick(r, &places)));
            if (r.boolean()) g_bsp_pair(e, "range", "128");
            if (r.boolean()) g_bsp_pair(e, "wait", "5");
            if (r.boolean()) g_bsp_pair(e, "random", "0.5");
        }
    }
}

// ---- the game's entities ----

const Ent = struct { valid: bool = false, type: c_int = 0, model: c_int = 0, origin: [3]f32 = .{ 0, 0, 0 }, still: bool = true, ltime: f32 = 0 };
var ents: [64]Ent = undefined;

fn setEnt(n: usize) void {
    const e = &ents[n];
    var last = e.origin;
    if (!e.still) last[0] += 1;
    g_ent(cast(c_int, n), @intFromBool(e.valid), e.type, e.model, &e.origin, &last, e.ltime);
}

fn changeEnts(r: Rng, now: f32) void {
    for (0..r.uintLessThan(usize, 6)) |_| {
        const n = r.uintLessThan(usize, ents.len);
        const e = &ents[n];
        switch (r.uintLessThan(u32, 6)) {
            0, 1 => {
                e.* = .{ .valid = true, .type = if (rare(r, 6)) 1 else 2, .model = r.intRangeLessThan(c_int, 0, 7), .still = !rare(r, 5), .ltime = now };
                e.origin = if (0 < numOrigins and r.boolean()) origins[r.uintLessThan(usize, numOrigins)] else point(r);
                if (rare(r, 3)) e.origin[0] += cast(f32, r.intRangeAtMost(i32, -40, 40));
                if (rare(r, 4)) e.origin[r.uintLessThan(usize, 3)] += switch (r.uintLessThan(u32, 4)) {
                    0 => @as(f32, 30),
                    1 => -30,
                    2 => 29.5,
                    else => 30.5,
                };
            },
            2 => e.valid = false,
            3 => e.model = r.intRangeLessThan(c_int, 0, 7),
            4 => e.origin[2] += 4,
            else => {
                e.still = !e.still;
                e.ltime = now - switch (r.uintLessThan(u32, 5)) {
                    0 => @as(f32, 0),
                    1 => 0.25,
                    2 => 0.5,
                    3 => 0.75,
                    else => 2,
                };
            },
        }
        setEnt(n);
    }
}

// ---- goals ----

fn logGoal(what: []const u8, g: *const Goal) void {
    log("{s}: {x} {x} {x} area {d} {x} {x} {x} {x} {x} {x} ent {d} num {d} flags {d} info {d}", .{ what, bits(g.origin[0]), bits(g.origin[1]), bits(g.origin[2]), g.areanum, bits(g.mins[0]), bits(g.mins[1]), bits(g.mins[2]), bits(g.maxs[0]), bits(g.maxs[1]), bits(g.maxs[2]), g.entitynum, g.number, g.flags, g.iteminfo });
}

fn madeGoal(r: Rng) Goal {
    var g: Goal = undefined;
    g.origin = point(r);
    g.areanum = r.intRangeAtMost(c_int, 0, 40);
    g.mins = .{ -cast(f32, r.uintLessThan(u32, 20)), -8, -cast(f32, r.uintLessThan(u32, 20)) };
    g.maxs = .{ cast(f32, r.uintLessThan(u32, 20)), 8, cast(f32, r.uintLessThan(u32, 30)) };
    g.entitynum = r.intRangeAtMost(c_int, -1, 70);
    g.number = r.intRangeAtMost(c_int, 0, 60);
    g.flags = r.intRangeAtMost(c_int, 0, 7);
    g.iteminfo = r.intRangeAtMost(c_int, 0, 9);
    return g;
}

fn inventory(r: Rng, inv: *[256]c_int) void {
    for (inv) |*v| v.* = if (r.boolean()) 0 else r.intRangeAtMost(c_int, 0, 8);
}

fn handle(r: Rng, states: []const c_int) c_int {
    if (rare(r, 12)) return switch (r.uintLessThan(u32, 4)) {
        0 => 0,
        1 => -1,
        2 => 65,
        else => 63,
    };
    return states[r.uintLessThan(usize, states.len)];
}

fn ops(comptime S: type, r: Rng, states: []c_int, names: []const []const u8) void {
    var now: f32 = 10;
    var inv: [256]c_int = undefined;
    var g: Goal = undefined;
    var ltgGoal: Goal = madeGoal(r);
    var name: [72]u8 = undefined;
    const nops = envNum("BOT_GOAL_OPS", 80);
    for (0..nops) |_| {
        const gs = handle(r, states);
        switch (r.uintLessThan(u32, 31)) {
            0, 1 => {
                now += cast(f32, r.uintLessThan(u32, 20));
                if (rare(r, 10)) now += 40;
                g_time(now);
                changeEnts(r, now);
                S.updateEntityItems();
                log("updated at {x}", .{bits(now)});
            },
            2, 3, 4, 5 => {
                inventory(r, &inv);
                var p = if (0 < numOrigins and r.boolean()) origins[r.uintLessThan(usize, numOrigins)] else point(r);
                const flags: c_int = if (r.boolean()) 0x2 else r.intRangeAtMost(c_int, 0, 0xfff);
                log("ltg {d}: {d}", .{ gs, S.ltg(gs, &p, &inv, flags) });
            },
            6, 7, 8 => {
                inventory(r, &inv);
                var p = if (0 < numOrigins and r.boolean()) origins[r.uintLessThan(usize, numOrigins)] else point(r);
                const maxtime: f32 = switch (r.uintLessThan(u32, 6)) {
                    0 => std.math.nan(f32),
                    1 => -1,
                    2 => 1e9,
                    3 => cast(f32, 100 * r.intRangeAtMost(u32, 1, 30)),
                    else => cast(f32, r.uintLessThan(u32, 3000)),
                };
                const lt: ?*Goal = if (rare(r, 3)) null else &ltgGoal;
                log("nbg {d}: {d}", .{ gs, S.nbg(gs, &p, &inv, 0x2, lt, maxtime) });
            },
            9 => for (0..if (rare(r, 3)) r.uintLessThan(usize, 10) else 1) |_| {
                g = madeGoal(r);
                S.push(gs, &g);
                log("pushed {d}", .{gs});
            },
            10 => {
                S.pop(gs);
                log("popped {d}", .{gs});
            },
            11 => if (rare(r, 3)) S.empty(gs) else S.reset(gs),
            12 => {
                const t = S.top(gs, &g);
                log("top {d}: {d}", .{ gs, t });
                if (t != 0) {
                    logGoal("top", &g);
                    ltgGoal = g;
                }
                const s2 = S.second(gs, &g);
                log("second {d}: {d}", .{ gs, s2 });
                if (s2 != 0) logGoal("second", &g);
            },
            13 => {
                // a goal name, into a buffer with 8 bytes before it
                @memset(&name, 0xcc);
                const size: c_int = switch (r.uintLessThan(u32, 6)) {
                    0 => 0,
                    1 => 1,
                    2 => 5,
                    else => 32,
                };
                const number = r.intRangeAtMost(c_int, -1, 70);
                S.goalName(number, name[8..].ptr, size);
                log("name {d} {d}: {x} {s}", .{ number, size, name[0..8].*, std.mem.sliceTo(name[8..], 0xcc) });
            },
            14 => {
                const number = r.intRangeAtMost(c_int, -1, 70);
                const t: f32 = switch (r.uintLessThan(u32, 5)) {
                    0 => -1,
                    1 => std.math.nan(f32),
                    2 => 0,
                    else => cast(f32, r.uintLessThan(u32, 60)),
                };
                S.setAvoidTime(gs, number, t);
                log("avoid {d} {d}: {x}", .{ gs, number, bits(S.avoidTime(gs, number)) });
            },
            15 => {
                const number = r.intRangeAtMost(c_int, -1, 70);
                S.removeAvoid(gs, number);
                log("not avoided {d} {d}: {x}", .{ gs, number, bits(S.avoidTime(gs, number)) });
            },
            16 => if (rare(r, 3)) S.resetAvoid(gs) else S.dumpAvoid(gs),
            17 => S.dumpStack(gs),
            18, 29 => {
                g = std.mem.zeroes(Goal);
                const index = r.intRangeAtMost(c_int, -1, 40);
                const n = S.levelItemGoal(index, cz(pick(r, &itemNames)), &g);
                log("level item goal {d}: {d}", .{ index, n });
                if (0 <= n) logGoal("item", &g);
            },
            19 => {
                g = std.mem.zeroes(Goal);
                const n = S.campSpot(r.intRangeAtMost(c_int, -2, 8), &g);
                log("camp spot: {d}", .{n});
                logGoal("camp", &g);
            },
            20 => {
                g = std.mem.zeroes(Goal);
                const n = S.mapLocation(cz(pick(r, &places)), &g);
                log("map location: {d}", .{n});
                logGoal("location", &g);
            },
            21 => {
                g = if (r.boolean()) ltgGoal else madeGoal(r);
                var p = if (r.boolean()) g.origin else point(r);
                if (rare(r, 2)) p[0] += cast(f32, r.intRangeAtMost(i32, -40, 40));
                log("touching: {d}", .{S.touching(&p, &g)});
            },
            22 => {
                g = if (r.boolean()) ltgGoal else madeGoal(r);
                var eye = point(r);
                var angles: [3]f32 = .{ 0, 0, 0 };
                log("in vis: {d}", .{S.inVis(r.intRangeAtMost(c_int, 0, 64), &eye, &angles, &g)});
            },
            23 => {
                S.interbreed(handle(r, states), handle(r, states), handle(r, states));
                log("interbred", .{});
            },
            24 => {
                S.mutate(gs, 1);
                S.save(gs, cz("x.c"));
                log("mutated {d}", .{gs});
            },
            25 => {
                const n = S.loadWeights(gs, cz(std.fmt.bufPrint(&name, "w{d}.c", .{r.uintLessThan(u32, 3)}) catch unreachable));
                log("weights again {d}: {d}", .{ gs, n });
            },
            26 => {
                S.freeWeights(gs);
                log("weights freed {d}", .{gs});
            },
            27 => if (rare(r, 4)) {
                // the map again
                if (rare(r, 2)) mapEntities(r, names);
                S.initLevelItems();
            },
            else => {
                const k = r.uintLessThan(usize, states.len);
                if (rare(r, 6)) {
                    const h = handle(r, states);
                    S.free(h);
                    log("freed {d}", .{h});
                } else if (rare(r, 2)) {
                    S.free(states[k]);
                    log("freed {d}", .{states[k]});
                    states[k] = S.alloc(r.intRangeAtMost(c_int, 0, 63));
                    log("alloc: {d}", .{states[k]});
                }
            },
        }
    }
}

fn goalBody(comptime S: type, r: Rng) void {
    rich = rare(r, 3);
    setVar("bot_reloadcharacters", if (r.boolean()) "1" else "0");
    setVar("g_gametype", switch (r.uintLessThan(u32, 6)) {
        0 => "0",
        1 => "2",
        2 => "3",
        3 => "4",
        4 => "8",
        else => "1",
    });
    // (a negative one can't be set: the library's variables read no sign; past
    // an int, the float is the lowest int)
    if (rare(r, 15)) setVar("max_iteminfo", if (r.boolean()) "3000000000" else "2");
    if (rare(r, 40)) setVar("max_iteminfo", "99999999");
    if (rare(r, 12)) setVar("max_levelitems", switch (r.uintLessThan(u32, 4)) {
        0 => "0",
        1 => "-5",
        2 => "3",
        else => "200000",
    });
    if (!rich and rare(r, 5)) setVar("droppedweight", "-2000");
    if (rich) setVar("droppedweight", if (r.boolean()) "300" else "-2000");
    if (rare(r, 20)) setVar("itemconfig", "missing.c");
    if (rare(r, 30)) setVar("itemconfig", "a_name_of_sixty_four_characters_or_more_for_the_item_config_file_x.c");
    c.bot_developer = @intFromBool(r.boolean());
    itemsFile(&text, r);
    text.fileCut(r, "botfiles/items.c");
    itemsFile(&text, r);
    text.fileCut(r, "botfiles/a_name_of_sixty_four_characters_or_more_for_the_item_config_file_x.c");
    var name: [32]u8 = undefined;
    for (0..3) |k| {
        weightsFile(&text, r);
        text.fileCut(r, std.fmt.bufPrint(&name, "botfiles/w{d}.c", .{k}) catch unreachable);
    }
    g_world(r.int(c_uint), r.intRangeAtMost(c_int, 1, 60), @intFromBool(!rare(r, 20)), 10);
    for (&ents, 0..) |*e, n| {
        e.* = .{};
        setEnt(n);
    }
    mapEntities(r, &classnames);
    log("setup: {d}", .{S.setup()});
    S.initLevelItems();
    // (rich: an entity on most of the items, to be matched to them)
    if (rich) for (0..@min(numOrigins, ents.len - 1)) |k| {
        if (rare(r, 4)) continue;
        ents[k + 1] = .{ .valid = true, .type = 2, .model = r.intRangeLessThan(c_int, 0, 7), .still = true, .ltime = 10, .origin = origins[k] };
        // (now and then at the edge of being the item's: 30 units off)
        if (rare(r, 3)) ents[k + 1].origin[r.uintLessThan(usize, 3)] += if (r.boolean()) @as(f32, 30) else -30;
        setEnt(k + 1);
    };
    // now and then every state taken, and one more
    if (rare(r, 20)) {
        var all: [c.MAX_CLIENTS + 1]c_int = undefined;
        for (&all) |*s| s.* = S.alloc(1);
        log("all states: {d} {d}", .{ all[0], all[c.MAX_CLIENTS] });
        for (all) |s| if (s != 0) S.free(s);
    }
    var states: [4]c_int = undefined;
    for (&states) |*s| {
        s.* = S.alloc(r.intRangeAtMost(c_int, 0, 63));
        const w = if (rare(r, 10)) "none.c" else std.fmt.bufPrint(&name, "w{d}.c", .{r.uintLessThan(u32, 3)}) catch unreachable;
        log("state {d}: weights {d}", .{ s.*, S.loadWeights(s.*, cz(w)) });
    }
    ops(S, r, &states, &classnames);
    for (states) |s| if (r.boolean()) S.free(s);
    S.shutdown();
    c.BotShutdownWeights();
}

// ---- the shipped files ----

/// The next name in a directory.  (On Linux through readdir64: std.c's
/// dirent is the 64-bit one, which a 32-bit glibc's readdir doesn't give.)
fn readDir(d: *std.c.DIR) ?[*:0]const u8 {
    if (@import("builtin").os.tag == .linux) {
        const Dirent64 = extern struct { ino: u64, off: i64, reclen: u16, type: u8, name: [256]u8 };
        const ext = struct {
            extern fn readdir64(d: *std.c.DIR) ?*Dirent64;
        };
        const e = ext.readdir64(d) orelse return null;
        return @ptrCast(&e.name);
    }
    const e = std.c.readdir(d) orelse return null;
    return @ptrCast(&e.name);
}

/// the bots of the corpus: the names before _c.c in botfiles/bots
var corpusNames: [64][64]u8 = undefined;
var corpusCount: usize = 0;
var corpusAt: usize = 0;
var shippedNames: [256][]const u8 = undefined;
var shippedBuf: [256][64]u8 = undefined;
var shippedCount: usize = 0;

/// the bots of the corpus (the names before _i.c in botfiles/bots), and the
/// item classnames of its items.c
fn listCorpus(dir: []const u8) void {
    var path: [1024]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, "{s}/botfiles/bots", .{dir}, 0) catch return;
    if (std.c.opendir(p.ptr)) |d| {
        defer _ = std.c.closedir(d);
        while (readDir(d)) |e| {
            const n = std.mem.span(e);
            if (!std.mem.endsWith(u8, n, "_i.c") or 60 < n.len or corpusCount == corpusNames.len) continue;
            @memset(&corpusNames[corpusCount], 0);
            @memcpy(corpusNames[corpusCount][0 .. n.len - 4], n[0 .. n.len - 4]);
            corpusCount += 1;
        }
    }
    std.mem.sortUnstable([64]u8, corpusNames[0..corpusCount], {}, struct {
        fn less(_: void, a: [64]u8, b: [64]u8) bool {
            return std.mem.order(u8, &a, &b) == .lt;
        }
    }.less);
    const ip = std.fmt.bufPrintSentinel(&path, "{s}/botfiles/items.c", .{dir}, 0) catch return;
    const fp = c.fopen(ip.ptr, "rb") orelse return;
    defer _ = c.fclose(fp);
    var data: [1 << 17]u8 = undefined;
    const len = c.fread(&data, 1, data.len, fp);
    var it = std.mem.tokenizeAny(u8, data[0..len], " \t\r\n");
    while (it.next()) |tok| {
        if (!std.mem.eql(u8, tok, "iteminfo")) continue;
        const q = it.next() orelse break;
        const n = std.mem.trim(u8, q, "\"");
        if (shippedCount == shippedBuf.len or 63 < n.len) continue;
        @memcpy(shippedBuf[shippedCount][0..n.len], n);
        shippedNames[shippedCount] = shippedBuf[shippedCount][0..n.len];
        shippedCount += 1;
    }
}

fn corpusBody(comptime S: type, r: Rng) void {
    const bot = std.mem.sliceTo(&corpusNames[corpusAt], 0);
    setVar("bot_reloadcharacters", "0");
    setVar("g_gametype", if (r.boolean()) "4" else "0");
    g_world(r.int(c_uint), r.intRangeAtMost(c_int, 10, 60), 1, 10);
    for (&ents, 0..) |*e, n| {
        e.* = .{};
        setEnt(n);
    }
    mapEntities(r, shippedNames[0..shippedCount]);
    log("setup: {d}", .{S.setup()});
    S.initLevelItems();
    var name: [128]u8 = undefined;
    var states: [2]c_int = undefined;
    for (&states) |*s| {
        s.* = S.alloc(1);
        log("{s}: {d}", .{ bot, S.loadWeights(s.*, cz(std.fmt.bufPrint(&name, "bots/{s}_i.c", .{bot}) catch unreachable)) });
    }
    ops(S, r, &states, shippedNames[0..shippedCount]);
    S.shutdown();
    c.BotShutdownWeights();
}

test "the bot library's goals" {
    u_start();
    const runs = envNum("BOT_GOAL_RUNS", 2000);
    const seed0: u64 = envNum("BOT_GOAL_SEED", 1);
    for (0..runs) |i| {
        const seed = seed0 *% 0x9e3779b97f4a7c15 +% i;
        if (wanted("goal")) try both("goal", seed, goalBody);
    }
    if (std.c.getenv("BOT_GOAL_CORPUS")) |dir| {
        if (wanted("corpus")) {
            listCorpus(std.mem.span(dir));
            u_folder(dir);
            for (0..corpusCount) |k| {
                corpusAt = k;
                for (0..4) |j| try both(std.mem.sliceTo(&corpusNames[k], 0), seed0 +% k *% 16 +% j, corpusBody);
            }
            u_folder("");
            std.debug.print("{d} shipped bots, {d} items\n", .{ corpusCount, shippedCount });
        }
    }
    std.debug.print("goals: {d} scenarios the same, {d} lines\n", .{ stats.scenarios, stats.lines });
}
