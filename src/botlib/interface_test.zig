//! The bot library's interface (interface.zig) vs. the C it replaced
//! (code/botlib/be_interface.c, renamed ref_* through
//! test/botiface_ref_interface.c).  Both sides have the rest of the library,
//! the real one (all of src/botlib), and its globals; the engine's side is
//! logged stubs (test/botai_ref.c, botiface_stubs.c).  A scenario goes
//! through a side's table: setups, also ones that fail, a small made-up map,
//! frames, entities, variables, what a game loads, and shutdowns.  What the
//! calls return, print, allocate and give back must be the same, and nothing
//! may be left.
//!
//! BOT_IFACE_RUNS (2000) scenarios from BOT_IFACE_SEED; BOT_IFACE_CONLY runs
//! only the C (for a sanitizer to watch), BOT_IFACE_DUMP=dir writes both logs
//! of a difference.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
comptime {
    _ = @import("script.zig");
    _ = @import("precomp.zig");
    _ = @import("route.zig");
    _ = @import("routealt.zig");
    _ = @import("sample.zig");
    _ = @import("move.zig");
    _ = @import("reach.zig");
    _ = @import("aasmain.zig");
    _ = @import("aasfile.zig");
    _ = @import("bspq3.zig");
    _ = @import("entity.zig");
    _ = @import("cluster.zig");
    _ = @import("optimize.zig");
    _ = @import("debug.zig");
    _ = @import("memory.zig");
    _ = @import("libvar.zig");
    _ = @import("log.zig");
    _ = @import("crc.zig");
    _ = @import("lstruct.zig");
    _ = @import("weight.zig");
    _ = @import("weap.zig");
    _ = @import("gen.zig");
    _ = @import("character.zig");
    _ = @import("goal.zig");
    _ = @import("travel.zig");
    _ = @import("chat.zig");
    _ = @import("action.zig");
    _ = @import("interface.zig");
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
extern fn u_live() void;
extern fn u_files_open() c_int;
extern fn u_files_clear() void;
extern fn u_file_add(name: [*c]const u8, data: [*c]const u8, len: c_int) void;
extern fn i_clock(t: c_long, step: c_long) void;
extern fn i_import(t: *c.botlib_import_t) void;
extern fn chdir(path: [*:0]const u8) c_int;
extern fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
extern fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern fn rmdir(path: [*:0]const u8) c_int;
extern fn unlink(path: [*:0]const u8) c_int;

fn Side(comptime p: []const u8) type {
    return struct {
        const api = @extern(*const fn (c_int, *c.botlib_import_t) callconv(.c) ?*c.botlib_export_t, .{ .name = p ++ "GetBotLibAPI" });
        const millis = @extern(*const fn () callconv(.c) c_int, .{ .name = p ++ "Sys_MilliSeconds" });
    };
}
const C = Side("ref_");
const Z = Side("");

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [16384]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt ++ "\n", args, 0) catch return;
    u_log("%s", s.ptr);
}

fn envNum(name: [*:0]const u8, default: usize) usize {
    const v = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 0) catch default;
}

fn rare(r: Rng, n: u32) bool {
    return r.uintLessThan(u32, n) == 0;
}

fn mut(s: [:0]const u8) [*c]u8 {
    return @constCast(s.ptr);
}

fn logGlobals() void {
    const g = &c.botlibglobals;
    log("globals {d} {d} {d} {x} developer {d}", .{ g.botlibsetup, g.maxentities, g.maxclients, @as(u32, @bitCast(g.time)), c.bot_developer });
}

// ---- files ----

fn put(name: [:0]const u8, data: []const u8) void {
    u_file_add(name.ptr, data.ptr, cast(c_int, data.len));
}

/// a map of two areas on either side of x = 0
fn makeMap(version: c_int, checksum: c_int) []const u8 {
    const S = struct {
        var buf: [4096]u8 = undefined;
        var len: usize = 0;
        var header: c.aas_header_t = undefined;
        fn lump(n: usize, bytes: []const u8) void {
            header.lumps[n] = .{ .fileofs = cast(c_int, len), .filelen = cast(c_int, bytes.len) };
            @memcpy(buf[len..][0..bytes.len], bytes);
            len += bytes.len;
        }
    };
    S.header = std.mem.zeroes(c.aas_header_t);
    S.header.ident = c.AASID;
    S.header.version = version;
    S.header.bspchecksum = checksum;
    S.len = @sizeOf(c.aas_header_t);
    const box = [_]c.aas_bbox_t{
        .{ .presencetype = c.PRESENCE_NORMAL, .flags = 0, .mins = .{ -15, -15, -24 }, .maxs = .{ 15, 15, 32 } },
        .{ .presencetype = c.PRESENCE_CROUCH, .flags = 0, .mins = .{ -15, -15, -24 }, .maxs = .{ 15, 15, 16 } },
    };
    const planes = [_]c.aas_plane_t{
        .{ .normal = .{ 1, 0, 0 }, .dist = 0, .type = 0 },
        .{ .normal = .{ -1, 0, 0 }, .dist = 0, .type = 0 },
    };
    var areas = std.mem.zeroes([3]c.aas_area_t);
    var settings = std.mem.zeroes([3]c.aas_areasettings_t);
    for (1..3) |i| {
        areas[i].areanum = cast(c_int, i);
        areas[i].mins = .{ if (i == 1) 0 else -64, -64, -64 };
        areas[i].maxs = .{ if (i == 1) 64 else 0, 64, 64 };
        settings[i].presencetype = c.PRESENCE_NORMAL | c.PRESENCE_CROUCH;
        settings[i].areaflags = c.AREA_GROUNDED;
        settings[i].cluster = 1;
        settings[i].clusterareanum = cast(c_int, i - 1);
        settings[i].numreachableareas = 1;
        settings[i].firstreachablearea = cast(c_int, i);
    }
    var reach = std.mem.zeroes([3]c.aas_reachability_t);
    for (1..3) |i| {
        reach[i].areanum = cast(c_int, 3 - i);
        reach[i].traveltype = c.TRAVEL_WALK;
        reach[i].traveltime = 10;
    }
    var nodes = std.mem.zeroes([2]c.aas_node_t);
    nodes[1].children = .{ -1, -2 };
    var clusters = std.mem.zeroes([2]c.aas_cluster_t);
    clusters[1] = .{ .numareas = 2, .numreachabilityareas = 2, .numportals = 0, .firstportal = 0 };
    const portals = std.mem.zeroes([1]c.aas_portal_t);
    S.lump(c.AASLUMP_BBOXES, std.mem.asBytes(&box));
    S.lump(c.AASLUMP_PLANES, std.mem.asBytes(&planes));
    S.lump(c.AASLUMP_AREAS, std.mem.asBytes(&areas));
    S.lump(c.AASLUMP_AREASETTINGS, std.mem.asBytes(&settings));
    S.lump(c.AASLUMP_REACHABILITY, std.mem.asBytes(&reach));
    S.lump(c.AASLUMP_NODES, std.mem.asBytes(&nodes));
    S.lump(c.AASLUMP_PORTALS, std.mem.asBytes(&portals));
    S.lump(c.AASLUMP_CLUSTERS, std.mem.asBytes(&clusters));
    @memcpy(S.buf[0..@sizeOf(c.aas_header_t)], std.mem.asBytes(&S.header));
    return S.buf[0..S.len];
}

fn addFiles(r: Rng) void {
    u_files_clear();
    if (!rare(r, 8)) put("botfiles/weapons.c",
        \\projectileinfo { name "shot" model "" flags 0 gravity 0 damage 10 radius 0 visdamage 0 damagetype 1 healthinc 0 push 0 detonation 0 bounce 0 bouncefric 0 bouncestop 0 }
        \\weaponinfo { number 1 name "gun" level 0 model "" weaponindex 1 flags 0 projectile "shot" numprojectiles 1 }
        \\
    );
    if (!rare(r, 8)) put("botfiles/items.c",
        \\iteminfo "weapon_test" { name "Test" model "m" modelindex 1 type 1 index 1 respawntime 5 mins {-13,-13,-13} maxs {13,13,13} }
        \\
    );
    if (!rare(r, 6)) put("botfiles/syn.c", "1 { [(\"rl\", 1), (\"rocket launcher\", 0)] }\n");
    if (!rare(r, 6)) put("botfiles/rnd.c", "gun = { \"rl\"; \"mg\"; }\n");
    if (!rare(r, 6)) put("botfiles/match.c", "1 { 0, \" says hi\" = (1, 0); }\n");
    if (!rare(r, 6)) put("botfiles/rchat.c", "[\"hi\"] = 5 { \"hello \", gun; }\n");
    put("botfiles/chat.c", "chat \"bot\" { type \"enter\" { \"here I am\"; } }\n");
    put("botfiles/char.c", "skill 1 { 0 \"Bot\" 1 0.5 }\nskill 5 { 0 \"Bot\" 1 1.0 }\n");
    put("botfiles/w.c", "weight \"gun\" { return 10; }\n");
    put("open.c", "#define TWO 2\none TWO NUMBER\n");
    put("maps/small.aas", makeMap(c.AASVERSION_OLD, 0));
    put("maps/stale.aas", makeMap(c.AASVERSION_OLD, 7));
    put("maps/wrong.aas", makeMap(9, 0));
}

// ---- scenarios ----

/// where a log can be opened: homedir/q3ut4 and homedir/other
var home: [:0]const u8 = "";
var longdir: [5000]u8 = undefined;
/// the scenario had a setup with no shutdown before it
var twice = false;

const Vars = [_]struct { [:0]const u8, []const [:0]const u8 }{
    .{ "maxclients", &.{ "12", "1", "64", "0", "8.9", "junk" } },
    .{ "maxentities", &.{ "64", "1", "1024", "0", "2.5" } },
    .{ "bot_developer", &.{ "1", "0", "3.7", "99999999999" } },
    .{ "log", &.{ "1", "0" } },
    .{ "gamedir", &.{ "q3ut4", "other", "", "none" } },
    .{ "sv_mapChecksum", &.{ "0", "7" } },
    .{ "nochat", &.{ "1", "0" } },
    .{ "g_gametype", &.{ "3", "0" } },
    .{ "max_messages", &.{ "4", "0" } },
};

fn setVars(t: *c.botlib_export_t, r: Rng) void {
    for (Vars) |v| if (r.boolean()) {
        log("set {d}", .{t.BotLibVarSet.?(mut(v[0]), mut(v[1][r.uintLessThan(usize, v[1].len)]))});
    };
    if (!rare(r, 3)) {
        const dir: [*c]u8 = if (rare(r, 10)) blk: {
            // past the name's room, or just in it
            const n = 4096 - r.uintLessThan(usize, 40);
            @memset(longdir[0..n], 'd');
            longdir[n] = 0;
            break :blk &longdir;
        } else if (rare(r, 5)) mut("") else mut(home);
        _ = t.BotLibVarSet.?(mut("homedir"), dir);
    }
}

fn call(t: *c.botlib_export_t, r: Rng) void {
    switch (r.uintLessThan(u32, 14)) {
        0 => setVars(t, r),
        1 => {
            // into a block of its size, for a sanitizer to watch
            const names = [_][:0]const u8{ "maxclients", "homedir", "nowhere", "gamedir", "bot_developer" };
            const size = r.intRangeAtMost(c_int, if (rare(r, 4)) -3 else 0, 12);
            const n = cast(usize, @max(size, 0));
            const buf: [*]u8 = @ptrCast(c.malloc(n + 1).?);
            defer c.free(buf);
            @memset(buf[0 .. n + 1], '#');
            const ret = t.BotLibVarGet.?(mut(names[r.uintLessThan(usize, names.len)]), buf + 1, size - @intFromBool(0 < size));
            log("get {d}: {x}", .{ ret, buf[0 .. n + 1] });
        },
        2, 3 => {
            const maps = [_][*c]const u8{ "small", "small", "small", "stale", "wrong", "none", null };
            log("load map {d}", .{t.BotLibLoadMap.?(maps[r.uintLessThan(usize, maps.len)])});
        },
        4, 5 => {
            const time: f32 = cast(f32, r.uintLessThan(u32, 100)) / 10;
            log("frame {d}, time {x}", .{ t.BotLibStartFrame.?(time), @as(u32, @bitCast(t.aas.AAS_Time.?())) });
        },
        6, 7, 8 => {
            const max = c.botlibglobals.maxentities;
            const ent = switch (r.uintLessThan(u32, 6)) {
                0 => max,
                1 => max - 1,
                2 => max + 1,
                3 => r.intRangeAtMost(c_int, -2, 0),
                else => r.intRangeAtMost(c_int, 0, 70),
            };
            var state = std.mem.zeroes(c.bot_entitystate_t);
            state.solid = if (r.boolean()) c.SOLID_BBOX else c.SOLID_BSP;
            state.modelindex = 1;
            state.origin = .{ cast(f32, r.intRangeAtMost(i32, -32, 32)), 0, 0 };
            state.mins = .{ -8, -8, -8 };
            state.maxs = .{ 8, 8, 8 };
            log("entity {d}: {d}", .{ ent, t.BotLibUpdateEntity.?(ent, if (rare(r, 5)) null else &state) });
            if (0 <= ent and ent < max) {
                var info: c.aas_entityinfo_t = undefined;
                t.aas.AAS_EntityInfo.?(ent, &info);
                log("info {d} {d} {d} {x}", .{ info.valid, info.number, info.solid, @as(u32, @bitCast(info.origin[0])) });
            }
        },
        9 => {
            // what a game loads for a bot, given back by the shutdown
            log("character {d}", .{t.ai.BotLoadCharacter.?(mut("char.c"), 1)});
            const chat = t.ai.BotAllocChatState.?();
            log("chat {d}: {d}", .{ chat, t.ai.BotLoadChatFile.?(chat, mut("chat.c"), mut("bot")) });
            log("goal {d}, move {d}", .{ t.ai.BotAllocGoalState.?(1), t.ai.BotAllocMoveState.?() });
            const w = t.ai.BotAllocWeaponState.?();
            log("weapon {d}: {d}", .{ w, t.ai.BotLoadWeaponWeights.?(w, mut("w.c")) });
        },
        10 => {
            log("define {d}", .{t.PC_AddGlobalDefine.?(mut("NUMBER 7"))});
            const h = t.PC_LoadSourceHandle.?("open.c");
            var token = std.mem.zeroes(c.pc_token_t);
            for (0..4) |_| {
                const got = t.PC_ReadTokenHandle.?(h, &token);
                log("token {d} {s}", .{ got, std.mem.sliceTo(&token.string, 0) });
            }
            var name: [256]u8 = @splat(0);
            var line: c_int = 0;
            log("at {d}", .{t.PC_SourceFileAndLine.?(h, &name, &line)});
            log("line {d} {s}", .{ line, std.mem.sliceTo(&name, 0) });
            // now and then left open for the shutdown to tell of
            if (!rare(r, 4)) log("close {d}", .{t.PC_FreeSourceHandle.?(h)});
        },
        11 => {
            var v: c.vec3_t = .{ 0, 0, 0 };
            log("test {d}", .{t.Test.?(r.int(c_int), mut("x"), &v, &v)});
        },
        12 => {
            t.ea.EA_Attack.?(r.intRangeAtMost(c_int, -1, 13));
            var input = std.mem.zeroes(c.bot_input_t);
            t.ea.EA_GetInput.?(0, 1, &input);
            log("input {d}", .{input.actionflags});
        },
        else => logGlobals(),
    }
}

fn scenario(comptime S: type, r: Rng) void {
    var import: c.botlib_import_t = undefined;
    i_import(&import);
    i_clock(r.int(u32), r.uintLessThan(u32, 100000));
    addFiles(r);
    if (rare(r, 20)) {
        const version = r.intRangeAtMost(c_int, 0, 5);
        log("version {d}: {}", .{ version, S.api(version, &import) != null });
    }
    const t = S.api(c.BOTLIB_API_VERSION, &import).?;
    for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
        // a map: setup, calls and a shutdown, any of them now and then not
        setVars(t, r);
        if (!rare(r, 10)) log("setup {d}", .{t.BotLibSetup.?()});
        logGlobals();
        if (rare(r, 12)) {
            // again, with no shutdown: what the first one made is lost, in
            // the C as well
            twice = true;
            addFiles(r);
            log("setup again {d}", .{t.BotLibSetup.?()});
            logGlobals();
        }
        for (0..r.uintLessThan(usize, 25)) |_| call(t, r);
        log("shutdown {d}", .{t.BotLibShutdown.?()});
        logGlobals();
        if (rare(r, 10)) log("again {d}", .{t.BotLibShutdown.?()});
        for (1..64) |h| _ = t.PC_FreeSourceHandle.?(cast(c_int, h));
        u_hunk_clear();
        // (loaded without a setup, and so never given back)
        c.BotShutdownChatAI();
        c.BotShutdownMoveAI();
        c.BotShutdownGoalAI();
        c.BotShutdownWeaponAI();
        c.BotShutdownWeights();
        c.BotShutdownCharacters();
        c.PC_RemoveAllGlobalDefines();
        c.LibVarDeAllocAll();
        // the log is closed: a new one could be opened
        log("log {}", .{c.Log_FilePointer() != null});
    }
}

fn both(seed: u64, stats: *[2]usize) !void {
    var logs: [2][]u8 = .{ &.{}, &.{} };
    defer for (logs) |l| gpa.free(l);
    const conly = std.c.getenv("BOT_IFACE_CONLY") != null;
    var bad = false;
    var left: [2]c_long = .{ 0, 0 };
    inline for (.{ C, Z }, 0..) |S, side| run: {
        if (side == 1 and conly) break :run;
        u_side(side);
        u_log_clear();
        c.srand(@truncate(seed));
        c.botlibglobals = std.mem.zeroes(c.botlib_globals_t);
        c.bot_developer = 0;
        u_start();
        const before = u_blocks();
        twice = false;
        var prng = std.Random.DefaultPrng.init(seed);
        scenario(S, prng.random());
        const text = if (side == 0) "c" else "zig";
        left[side] = u_blocks() - before;
        if ((left[side] != 0 and !twice) or u_files_open() != 0) {
            std.debug.print("seed {d}: {s} left {d} blocks, {d} files\n", .{ seed, text, u_blocks() - before, u_files_open() });
            u_live();
            bad = true;
        }
        var len: usize = 0;
        const got = u_log_text(&len);
        logs[side] = try gpa.dupe(u8, got[0..len]);
    }
    u_files_clear();
    if (!conly and left[0] != left[1]) {
        std.debug.print("seed {d}: blocks left: c {d}, zig {d}\n", .{ seed, left[0], left[1] });
        bad = true;
    }
    if (std.mem.indexOf(u8, logs[0], "log true") != null) {
        std.debug.print("seed {d}: the log is left open\n", .{seed});
        bad = true;
    }
    if (!conly and !std.mem.eql(u8, logs[0], logs[1])) {
        const i = std.mem.indexOfDiff(u8, logs[0], logs[1]).?;
        const a = if (std.mem.lastIndexOfScalar(u8, logs[0][0..i], '\n')) |k| k + 1 else 0;
        std.debug.print("seed {d}: the sides differ at line {d}:\n", .{ seed, std.mem.count(u8, logs[0][0..i], "\n") + 1 });
        for (logs, [_][]const u8{ "c", "zig" }) |l, name| std.debug.print("  {s}: {s}\n", .{ name, l[a .. std.mem.indexOfScalarPos(u8, l, i, '\n') orelse l.len] });
        if (std.c.getenv("BOT_IFACE_DUMP")) |dir| for (logs, [_][]const u8{ "c.log", "zig.log" }) |l, name| {
            var path: [1024]u8 = undefined;
            const p = try std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ std.mem.span(dir), name }, 0);
            const fp = c.fopen(p.ptr, "wb") orelse continue;
            _ = c.fwrite(l.ptr, 1, l.len, fp);
            _ = c.fclose(fp);
        };
        bad = true;
    }
    if (bad) return error.Differ;
    stats[0] += 1;
    stats[1] += std.mem.count(u8, logs[0], "\n");
}

test "the bot library's interface" {
    var dirbuf = "/tmp/botifaceXXXXXX".*;
    home = std.mem.span(mkdtemp(&dirbuf) orelse return error.NoTmp);
    var paths: [2][128]u8 = undefined;
    for (&paths, [_][]const u8{ "q3ut4", "other" }) |*p, name| {
        _ = mkdir((try std.fmt.bufPrintSentinel(p, "{s}/{s}", .{ home, name }, 0)).ptr, 0o755);
    }
    defer {
        for (&paths) |*p| {
            var f: [160]u8 = undefined;
            _ = unlink((std.fmt.bufPrintSentinel(&f, "{s}/botlib.log", .{std.mem.sliceTo(p, 0)}, 0) catch unreachable).ptr);
            _ = rmdir(@ptrCast(p));
        }
        _ = rmdir(home.ptr);
    }
    // (with no home directory the log is made in the current one)
    var cwdbuf: [4096]u8 = undefined;
    const cwd = getcwd(&cwdbuf, cwdbuf.len) orelse return error.NoCwd;
    if (chdir(home.ptr) != 0) return error.NoTmp;
    defer {
        _ = unlink("botlib.log");
        _ = chdir(cwd);
    }
    var stats: [2]usize = .{ 0, 0 };
    const seed = envNum("BOT_IFACE_SEED", 1);
    for (0..envNum("BOT_IFACE_RUNS", 2000)) |i| try both(seed *% 0x9e3779b97f4a7c15 +% i, &stats);
    std.debug.print("interface: {d} scenarios the same, {d} lines\n", .{ stats[0], stats[1] });
}

test "the table of functions" {
    u_start();
    var import: c.botlib_import_t = undefined;
    i_import(&import);
    const a = C.api(c.BOTLIB_API_VERSION, &import).?;
    const b = Z.api(c.BOTLIB_API_VERSION, &import).?;
    // the library's functions, the same in both
    inline for (.{ "aas", "ea", "ai" }) |part| {
        const pa = &@field(a, part);
        const pb = &@field(b, part);
        inline for (comptime std.meta.fieldNames(@TypeOf(pa.*))) |name| {
            try std.testing.expect(@field(pa, name) != null);
            if (@field(pa, name) != @field(pb, name)) {
                std.debug.print("{s}.{s}\n", .{ part, name });
                return error.Differ;
            }
        }
    }
    inline for (comptime std.meta.fieldNames(c.botlib_export_t)) |name| {
        if (comptime std.mem.eql(u8, name, "aas") or std.mem.eql(u8, name, "ea") or std.mem.eql(u8, name, "ai")) continue;
        try std.testing.expect(@field(a, name) != null and @field(b, name) != null);
        // the interface's own, and the precompiler's
        try std.testing.expectEqual(comptime std.mem.startsWith(u8, name, "PC_"), @field(a, name) == @field(b, name));
    }
}

test "Sys_MilliSeconds" {
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    for (0..10000) |_| {
        i_clock(r.int(c_long) >> r.intRangeAtMost(u6, 10, 63), 0);
        const t = C.millis();
        try std.testing.expectEqual(t, Z.millis());
    }
}
