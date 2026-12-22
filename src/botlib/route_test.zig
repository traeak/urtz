//! The bot library's route finding (route.zig, routealt.zig) vs. the C it
//! replaced (code/botlib/be_aas_route.c and be_aas_routealt.c, through
//! test/botroute_ref.c): the AAS files of real maps loaded by the C loader,
//! then on each side the routing set up, the same random calls made in the
//! same order (routes, travel times, predictions, areas turned off and on,
//! alternative routes, random goals, hiding places, little memory left so
//! that the oldest caches are freed, the cache written to a file), the
//! routing set up again from that file and from broken copies of it, and
//! shut down.  What each side gives back, prints, opens and allocates is
//! logged and must be the same, and so must the caches it keeps; what either
//! leaves allocated fails the test.
//!
//! Without map files the same runs in made-up worlds (BOT_ROUTE_WORLDS=n of
//! them, 40, from BOT_ROUTE_SEED): grids of areas in clusters with portals.
//! BOT_ROUTE_MAPS=dir: the .aas files there;
//! BOT_ROUTE_ONLY=name: just that map.  BOT_ROUTE_OPS=n calls a map (2000),
//! BOT_ROUTE_BROKEN=n broken files a map (40), BOT_ROUTE_ALL=1 also
//! AAS_CreateAllRoutingCache on maps of up to 1500 areas.
//!
//! To look into a difference: BOT_ROUTE_DUMP=dir writes both logs to
//! dir/c.log and dir/zig.log; BOT_ROUTE_ECHO=1 prints the log as it goes;
//! BOT_ROUTE_BENCH=1 times the calls of each side (no logs, no checks).
//! BOT_ROUTE_PLAIN=1 makes only calls the original C handles (areas with
//! reachabilities, always an origin, no hiding places, alternative routes or
//! route cache read back), to compare the fixed C with the original.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
comptime {
    _ = @import("route.zig");
    _ = @import("routealt.zig");
}

const testing = std.testing;
const gpa = testing.allocator;
const Vec = [*c]f32;

extern fn u_start() void;
extern fn u_log(fmt: [*:0]const u8, ...) void;
extern fn u_log_text(len: *usize) [*]const u8;
extern fn u_log_clear() void;
extern fn u_log_quiet(off: c_int) void;
extern fn u_side(side: c_int) void;
extern fn u_blocks() c_long;
extern fn u_inuse() c_long;
extern fn u_set_budget(b: c_long) void;
extern fn u_mem_log(on: c_int) void;
extern fn u_file_set(name: [*:0]const u8, data: [*]const u8, len: c_int) void;
extern fn u_file_get(name: [*:0]const u8, len: *c_int) ?[*]const u8;
extern fn u_file_remove(name: [*:0]const u8) void;
extern fn u_developer(on: c_int) void;
extern fn u_set_checksum(sum: c_int) void;
extern fn AAS_LoadAASFile(filename: [*:0]const u8) c_int;
extern fn AAS_DumpAASData() void;
extern fn AAS_DData(data: [*]u8, size: c_int) void;
extern fn srand(seed: c_uint) void;

/// Either side, with the same names
fn Side(comptime prefix: []const u8) type {
    const F = struct {
        fn f(comptime name: []const u8, comptime T: type) *const T {
            return @extern(*const T, .{ .name = prefix ++ name });
        }
    };
    const I = c_int;
    return struct {
        const initRouting = F.f("AAS_InitRouting", fn () callconv(.c) void);
        const freeRoutingCaches = F.f("AAS_FreeRoutingCaches", fn () callconv(.c) void);
        const initAlt = F.f("AAS_InitAlternativeRouting", fn () callconv(.c) void);
        const shutdownAlt = F.f("AAS_ShutdownAlternativeRouting", fn () callconv(.c) void);
        const routeTo = F.f("AAS_AreaRouteToGoalArea", fn (I, Vec, I, I, *I, *I) callconv(.c) I);
        const travelTime = F.f("AAS_AreaTravelTimeToGoalArea", fn (I, Vec, I, I) callconv(.c) I);
        const reachTo = F.f("AAS_AreaReachabilityToGoalArea", fn (I, Vec, I, I) callconv(.c) I);
        const predict = F.f("AAS_PredictRoute", fn (*c.aas_predictroute_t, I, Vec, I, I, I, I, I, I, I, I) callconv(.c) I);
        const enable = F.f("AAS_EnableRoutingArea", fn (I, I) callconv(.c) I);
        const alt = F.f("AAS_AlternativeRouteGoals", fn (Vec, I, Vec, I, I, [*c]c.aas_altroutegoal_t, I, I) callconv(.c) I);
        const randomGoal = F.f("AAS_RandomGoalArea", fn (I, I, *I, Vec) callconv(.c) I);
        const hide = F.f("AAS_NearestHideArea", fn (I, Vec, I, I, Vec, I, I) callconv(.c) I);
        const nextAreaReach = F.f("AAS_NextAreaReachability", fn (I, I) callconv(.c) I);
        const nextModelReach = F.f("AAS_NextModelReachability", fn (I, I) callconv(.c) I);
        const reachFromNum = F.f("AAS_ReachabilityFromNum", fn (I, *c.aas_reachability_t) callconv(.c) void);
        const tflForType = F.f("AAS_TravelFlagForType", fn (I) callconv(.c) I);
        const contentsTfl = F.f("AAS_AreaContentsTravelFlags", fn (I) callconv(.c) I);
        const areaTravelTime = F.f("AAS_AreaTravelTime", fn (I, Vec, Vec) callconv(.c) c_ushort);
        const routingInfo = F.f("AAS_RoutingInfo", fn () callconv(.c) void);
        const writeRouteCache = F.f("AAS_WriteRouteCache", fn () callconv(.c) void);
        const createAll = F.f("AAS_CreateAllRoutingCache", fn () callconv(.c) void);
        const freeOldest = F.f("AAS_FreeOldestCache", fn () callconv(.c) I);
    };
}
const C = Side("ref_");
const Z = Side("");

fn w() *c.aas_t {
    return &c.aasworld;
}

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const line = std.fmt.bufPrintSentinel(&buf, fmt ++ "\n", args, 0) catch return;
    u_log("%s", line.ptr);
}

fn bits(f: f32) u32 {
    return @bitCast(f);
}

fn env(name: []const u8) ?[]const u8 {
    return std.c.getenv(@ptrCast((name ++ "\x00").ptr)) orelse return null;
}

fn envNum(name: [:0]const u8, default: usize) usize {
    const v = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch default;
}

fn logText() []const u8 {
    var len: usize = 0;
    const p = u_log_text(&len);
    return p[0..len];
}

// ---- the state the routing keeps ----------------------------------------

fn hashCache(h: *std.hash.Wyhash, cache: *c.aas_routingcache_t) void {
    const n = (cast(usize, cache.size) - @sizeOf(c.aas_routingcache_t)) / 3;
    h.update(std.mem.asBytes(&cache.type));
    h.update(std.mem.asBytes(&cache.time));
    h.update(std.mem.asBytes(&cache.size));
    h.update(std.mem.asBytes(&cache.cluster));
    h.update(std.mem.asBytes(&cache.areanum));
    h.update(std.mem.asBytes(&cache.origin));
    h.update(std.mem.asBytes(&cache.starttraveltime));
    h.update(std.mem.asBytes(&cache.travelflags));
    const times: [*]const u8 = @ptrCast(&cache.traveltimes);
    h.update(times[0 .. n * 2]);
    h.update(cache.reachabilities[0..n]);
}

/// Logs a hash of all the caches, in their lists and by time
fn digest(label: []const u8) void {
    var lists = std.hash.Wyhash.init(0);
    var count: usize = 0;
    if (w().portalcache != null) {
        for (w().portalcache[0..cast(usize, w().numareas)]) |list| {
            var cache = list;
            while (cache != null) : (cache = cache.*.next) {
                hashCache(&lists, cache);
                count += 1;
            }
            lists.update("|");
        }
    }
    if (w().clusterareacache != null) {
        for (0..cast(usize, w().numclusters)) |i| {
            for (w().clusterareacache[i][0..cast(usize, w().clusters[i].numareas)]) |list| {
                var cache = list;
                while (cache != null) : (cache = cache.*.next) {
                    hashCache(&lists, cache);
                    count += 1;
                }
                lists.update("|");
            }
        }
    }
    var order = std.hash.Wyhash.init(0);
    var timed: usize = 0;
    var cache = w().oldestcache;
    while (cache != null) : (cache = cache.*.time_next) {
        order.update(std.mem.asBytes(&cache.*.type));
        order.update(std.mem.asBytes(&cache.*.cluster));
        order.update(std.mem.asBytes(&cache.*.areanum));
        order.update(std.mem.asBytes(&cache.*.travelflags));
        timed += 1;
    }
    log("caches {s}: {d} ({d} by time) {x} {x}", .{ label, count, timed, lists.final(), order.final() });
}

/// Logs the route cache file written, without its pointers
fn logRouteCacheFile(name: [:0]const u8) void {
    var len: c_int = 0;
    const data = u_file_get(name, &len) orelse {
        log("no {s}", .{name});
        return;
    };
    const bytes = data[0..cast(usize, len)];
    var h = std.hash.Wyhash.init(0);
    const hdr = 8 * @sizeOf(c_int);
    if (bytes.len < hdr) {
        log("{s}: {d} bytes", .{ name, len });
        return;
    }
    h.update(bytes[0..hdr]);
    var pos: usize = hdr;
    var n: usize = 0;
    const first_ptr = @offsetOf(c.aas_routingcache_t, "prev");
    const after_ptr = @offsetOf(c.aas_routingcache_t, "traveltimes");
    while (pos + @sizeOf(c.aas_routingcache_t) <= bytes.len) : (n += 1) {
        const size: usize = cast(usize, std.mem.bytesToValue(c_int, bytes[pos + @offsetOf(c.aas_routingcache_t, "size") ..]));
        h.update(bytes[pos .. pos + first_ptr]);
        h.update(bytes[pos + after_ptr .. pos + size]);
        pos += size;
    }
    log("{s}: {d} bytes, {d} caches, {x}", .{ name, len, n, h.final() });
}

// ---- the calls ------------------------------------------------------------

const Rng = std.Random;

const Map = struct {
    name: [:0]const u8,
    /// areas with reachabilities
    reach_areas: []c_int,
    /// travel flags to route with
    flags: [6]c_int,
};

fn anyArea(r: Rng) c_int {
    return 1 + cast(c_int, r.uintLessThan(u32, cast(u32, w().numareas - 1)));
}

fn area(r: Rng, m: *const Map) c_int {
    if (plain and m.reach_areas.len != 0) return m.reach_areas[r.uintLessThan(usize, m.reach_areas.len)];
    const p = r.uintLessThan(u32, 100);
    if (p < 85 and m.reach_areas.len != 0) return m.reach_areas[r.uintLessThan(usize, m.reach_areas.len)];
    if (p < 95) return anyArea(r);
    const bad = [_]c_int{ -1, 0, w().numareas, w().numareas + 7 };
    return bad[r.uintLessThan(usize, bad.len)];
}

fn goodArea(r: Rng, m: *const Map) c_int {
    if (m.reach_areas.len != 0 and r.uintLessThan(u32, 10) != 0) return m.reach_areas[r.uintLessThan(usize, m.reach_areas.len)];
    return anyArea(r);
}

fn near(r: Rng, a: c_int) [3]f32 {
    const cen = if (0 < a and a < w().numareas) w().areas[cast(usize, a)].center else [3]f32{ 0, 0, 0 };
    var v: [3]f32 = undefined;
    for (&v, cen) |*o, x| o.* = x + cast(f32, r.intRangeAtMost(i32, -40, 40));
    return v;
}

fn flags(r: Rng, m: *const Map) c_int {
    return m.flags[r.uintLessThan(usize, m.flags.len)];
}

fn op(comptime S: type, r: Rng, m: *const Map, base: c_long) void {
    const k = r.uintLessThan(u32, 1000);
    if (k < 350) {
        const a = area(r, m);
        const g = area(r, m);
        const tfl = flags(r, m);
        var o = near(r, a);
        const origin: Vec = if (plain or r.boolean()) &o else null;
        var tt: c_int = -5;
        var rn: c_int = -5;
        const ret = S.routeTo(a, origin, g, tfl, &tt, &rn);
        log("route {d} {s} {d} {x}: {d} {d} {d}", .{ a, if (origin == null) "-" else "o", g, tfl, ret, tt, rn });
    } else if (k < 500) {
        const a = area(r, m);
        const g = area(r, m);
        var o = near(r, a);
        const origin: Vec = if (!plain and r.uintLessThan(u32, 4) == 0) null else &o;
        log("time {d} {d}: {d}", .{ a, g, S.travelTime(a, origin, g, flags(r, m)) });
    } else if (k < 600) {
        const a = area(r, m);
        const g = area(r, m);
        var o = near(r, a);
        log("reach {d} {d}: {d}", .{ a, g, S.reachTo(a, &o, g, flags(r, m)) });
    } else if (k < 720) {
        const a = area(r, m);
        const g = area(r, m);
        var o = near(r, a);
        var route = std.mem.zeroes(c.aas_predictroute_t);
        const stopevent: c_int = cast(c_int, r.uintLessThan(u32, 16) & ~@as(u32, 1));
        const stopcontents: c_int = @bitCast(@as(u32, 1) << @intCast(r.uintLessThan(u32, 12)));
        const stoptfl: c_int = @bitCast(@as(u32, 1) << @intCast(r.uintLessThan(u32, 28)));
        const maxtime: c_int = if (r.boolean()) 0 else r.intRangeAtMost(c_int, 1, 3000);
        const ret = S.predict(&route, a, &o, g, flags(r, m), r.intRangeAtMost(c_int, 0, 30), maxtime, stopevent, stopcontents, stoptfl, goodArea(r, m));
        log("predict {d} {d}: {d} {x} {x} {x} {d} {d} {d} {d} {d}", .{ a, g, ret, bits(route.endpos[0]), bits(route.endpos[1]), bits(route.endpos[2]), route.endarea, route.stopevent, route.endcontents, route.endtravelflags, route.time });
    } else if (k < 740) {
        const a = area(r, m);
        const e = r.intRangeAtMost(c_int, -1, 1);
        log("enable {d} {d}: {d}", .{ a, e, S.enable(a, e) });
    } else if (k < 750) {
        if (plain) return;
        const sa = if (r.uintLessThan(u32, 10) == 0) 0 else goodArea(r, m);
        const ga = goodArea(r, m);
        var s = near(r, sa);
        var g = near(r, ga);
        var goals = std.mem.zeroes([10]c.aas_altroutegoal_t);
        const types = [_]c_int{ c.ALTROUTEGOAL_ALL, c.ALTROUTEGOAL_CLUSTERPORTALS, c.ALTROUTEGOAL_VIEWPORTALS, c.ALTROUTEGOAL_CLUSTERPORTALS | c.ALTROUTEGOAL_VIEWPORTALS, 0 };
        const max = r.intRangeAtMost(c_int, -1, 10);
        const n = S.alt(&s, sa, &g, ga, flags(r, m), &goals, max, types[r.uintLessThan(usize, types.len)]);
        log("alt {d} {d} {d}: {d}", .{ sa, ga, max, n });
        for (goals) |goal| log("  goal {d} {x} {x} {x} {d} {d} {d}", .{ goal.areanum, bits(goal.origin[0]), bits(goal.origin[1]), bits(goal.origin[2]), goal.starttraveltime, goal.goaltraveltime, goal.extratraveltime });
    } else if (k < 765) {
        const a = goodArea(r, m);
        srand(r.int(u32));
        var g: c_int = -5;
        var o: [3]f32 = .{ 0, 0, 0 };
        const ret = S.randomGoal(a, flags(r, m), &g, &o);
        log("random goal {d}: {d} {d} {x} {x} {x}", .{ a, ret, g, bits(o[0]), bits(o[1]), bits(o[2]) });
    } else if (k < 780) {
        if (plain) return;
        const a = goodArea(r, m);
        const e = if (r.uintLessThan(u32, 5) == 0) 0 else goodArea(r, m);
        var o = near(r, a);
        var eo = near(r, e);
        log("hide {d} {d}: {d}", .{ a, e, S.hide(0, &o, a, 1, &eo, e, flags(r, m)) });
    } else if (k < 860) {
        switch (r.uintLessThan(u32, 6)) {
            0 => {
                const a = area(r, m);
                const rn = if (0 < a and a < w().numareas and r.boolean()) w().areasettings[cast(usize, a)].firstreachablearea + r.intRangeAtMost(c_int, -1, 3) else 0;
                log("next reach {d} {d}: {d}", .{ a, rn, S.nextAreaReach(a, rn) });
            },
            1 => {
                const num = r.intRangeAtMost(c_int, -2, w().reachabilitysize + 2);
                const model = r.intRangeAtMost(c_int, 0, 40);
                log("next model reach {d} {d}: {d}", .{ num, model, S.nextModelReach(num, model) });
            },
            2 => {
                const num = r.intRangeAtMost(c_int, -2, w().reachabilitysize + 2);
                var reach: c.aas_reachability_t = undefined;
                @memset(std.mem.asBytes(&reach), 0x77);
                S.reachFromNum(num, &reach);
                log("reach from {d}: {d} {d} {d} {x} {d} {d}", .{ num, reach.areanum, reach.facenum, reach.edgenum, bits(reach.start[0]), reach.traveltype, reach.traveltime });
            },
            3 => {
                const t: c_int = if (r.boolean()) r.intRangeAtMost(c_int, -2, 25) else r.int(c_int);
                log("flag for type {d}: {x}", .{ t, S.tflForType(t) });
            },
            4 => {
                const a = anyArea(r);
                log("contents flags {d}: {x}", .{ a, S.contentsTfl(a) });
            },
            else => {
                const a = anyArea(r);
                var p1 = near(r, goodArea(r, m));
                var p2 = near(r, goodArea(r, m));
                log("area time {d}: {d}", .{ a, S.areaTravelTime(a, &p1, &p2) });
            },
        }
    } else if (k < 930) {
        w().time += cast(f32, r.uintLessThan(u32, 3));
        w().frameroutingupdates = 0;
    } else if (k < 960) {
        // memory: plenty, or so little that the oldest caches go
        const budget: c_long = switch (r.uintLessThan(u32, 3)) {
            0 => plenty,
            else => base + 1024 * 1024 + r.intRangeAtMost(c_long, 0, 300 * 1024),
        };
        u_set_budget(budget);
        log("budget {d}", .{budget - base});
    } else if (k < 970) {
        S.routingInfo();
    } else if (k < 980) {
        const on = r.uintLessThan(u32, 2);
        u_developer(cast(c_int, on));
    } else if (k < 990) {
        log("free oldest: {d}", .{S.freeOldest()});
    } else {
        digest("now");
    }
}

// ---- a side's run -----------------------------------------------------------

/// Only calls the original C handles too (BOT_ROUTE_PLAIN)
var plain = false;

/// memory enough never to free a cache
const plenty: c_long = std.math.maxInt(c_long) / 2;

var settings_saved: []c.aas_areasettings_t = &.{};

fn restore() void {
    @memcpy(w().areasettings[0..settings_saved.len], settings_saved);
    w().time = 0;
    w().frameroutingupdates = 0;
    w().initialized = c.qtrue;
    u_developer(0);
}

const Run = struct {
    seed: u64,
    ops: usize,
    /// write the route cache at the end
    write: bool = false,
    /// a route cache file to start from (else none)
    rcd: ?[]const u8 = null,
    all: bool = false,
};

/// One side's run of a map; its log (to free)
fn run(comptime S: type, side: c_int, m: *const Map, how: Run) ![]u8 {
    var rcd_name_buf: [80]u8 = undefined;
    const rcd_name = try std.fmt.bufPrintSentinel(&rcd_name_buf, "maps/{s}.rcd", .{m.name}, 0);
    u_file_remove(rcd_name);
    if (how.rcd) |f| u_file_set(rcd_name, f.ptr, cast(c_int, f.len));
    restore();
    u_log_clear();
    u_side(side);
    srand(1);
    const blocks = u_blocks();
    const base = u_inuse();
    u_set_budget(plenty);
    S.initRouting();
    S.initAlt();
    digest("set up");
    var prng = std.Random.DefaultPrng.init(how.seed);
    const r = prng.random();
    for (0..how.ops) |_| op(S, r, m, base);
    if (how.all) {
        S.createAll();
        digest("all");
    }
    digest("end");
    if (how.write) {
        S.writeRouteCache();
        logRouteCacheFile(rcd_name);
    }
    S.shutdownAlt();
    S.freeRoutingCaches();
    if (u_blocks() != blocks) log("LEFT {d} blocks", .{u_blocks() - blocks});
    return gpa.dupe(u8, logText());
}

fn same(name: []const u8, what: []const u8, a: []const u8, b: []const u8) !void {
    if (std.mem.indexOf(u8, a, "LEFT ") != null or std.mem.indexOf(u8, b, "LEFT ") != null) {
        std.debug.print("{s} {s}: blocks left allocated\n", .{ name, what });
        dump(a, b);
        return error.Leaked;
    }
    if (std.mem.eql(u8, a, b)) return;
    var line: usize = 1;
    var i: usize = 0;
    while (i < @min(a.len, b.len) and a[i] == b[i]) : (i += 1) {
        if (a[i] == '\n') line += 1;
    }
    std.debug.print("{s} {s}: the logs differ at line {d}\n  c:   {s}\n  zig: {s}\n", .{ name, what, line, lineAt(a, i), lineAt(b, i) });
    dump(a, b);
    return error.Differ;
}

fn lineAt(s: []const u8, i: usize) []const u8 {
    var start = @min(i, s.len);
    while (0 < start and s[start - 1] != '\n') start -= 1;
    const end = std.mem.indexOfScalarPos(u8, s, start, '\n') orelse s.len;
    return s[start..end];
}

fn dump(a: []const u8, b: []const u8) void {
    const dir = std.c.getenv("BOT_ROUTE_DUMP") orelse return;
    var buf: [512]u8 = undefined;
    for ([_][]const u8{ "c.log", "zig.log" }, [_][]const u8{ a, b }) |n, text| {
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ std.mem.span(dir), n }, 0) catch return;
        const f = std.c.fopen(path, "wb") orelse return;
        _ = std.c.fwrite(text.ptr, 1, text.len, f);
        _ = std.c.fclose(f);
    }
}

fn loadMap(dir: []const u8, file: []const u8) !?Map {
    var pbuf: [1024]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&pbuf, "{s}/{s}", .{ dir, file }, 0);
    const f = std.c.fopen(path, "rb") orelse return error.CantOpen;
    defer _ = std.c.fclose(f);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = std.c.fread(&chunk, 1, chunk.len, f);
        if (n == 0) break;
        try data.appendSlice(gpa, chunk[0..n]);
    }
    const name = try gpa.dupeSentinel(u8, file[0 .. file.len - 4], 0);
    errdefer gpa.free(name);
    var nbuf: [256]u8 = undefined;
    const qpath = try std.fmt.bufPrintSentinel(&nbuf, "maps/{s}.aas", .{name}, 0);
    u_file_set(qpath, data.items.ptr, cast(c_int, data.items.len));
    // its checksum is what the server would have
    var header: c.aas_header_t = undefined;
    @memcpy(std.mem.asBytes(&header), data.items[0..@sizeOf(c.aas_header_t)]);
    if (header.version == c.AASVERSION) AAS_DData(@as([*]u8, @ptrCast(&header)) + 8, @sizeOf(c.aas_header_t) - 8);
    u_set_checksum(header.bspchecksum);
    u_log_quiet(1);
    defer u_log_quiet(0);
    const err = AAS_LoadAASFile(qpath);
    u_file_remove(qpath);
    if (err != 0) {
        std.debug.print("{s}: not loaded ({d})\n", .{ file, err });
        gpa.free(name);
        return null;
    }
    @memset(&w().mapname, 0);
    @memcpy(w().mapname[0..name.len], name);
    w().loaded = c.qtrue;
    var areas: std.ArrayList(c_int) = .empty;
    for (1..cast(usize, w().numareas)) |i| {
        if (0 < w().areasettings[i].numreachableareas) try areas.append(gpa, cast(c_int, i));
    }
    settings_saved = try gpa.dupe(c.aas_areasettings_t, w().areasettings[0..cast(usize, w().numareasettings)]);
    return .{
        .name = name,
        .reach_areas = try areas.toOwnedSlice(gpa),
        .flags = default_flags,
    };
}

const default_flags = [6]c_int{
    c.TFL_DEFAULT,
    c.TFL_DEFAULT | c.TFL_ROCKETJUMP | c.TFL_GRAPPLEHOOK | c.TFL_DOUBLEJUMP | c.TFL_RAMPJUMP | c.TFL_STRAFEJUMP,
    c.TFL_DEFAULT & ~@as(c_int, c.TFL_JUMP | c.TFL_WALKOFFLEDGE),
    c.TFL_WALK | c.TFL_AIR | c.TFL_CROUCH,
    -1,
    c.TFL_DEFAULT | c.TFL_LAVA | c.TFL_SLIME,
};

fn freeMap(m: *Map) void {
    gpa.free(m.name);
    gpa.free(m.reach_areas);
    gpa.free(settings_saved);
    settings_saved = &.{};
    u_log_quiet(1);
    AAS_DumpAASData();
    u_log_quiet(0);
}

/// A broken copy of a route cache file
fn broken(r: Rng, good: []const u8) ![]u8 {
    var out = try gpa.dupe(u8, good);
    switch (r.uintLessThan(u32, 5)) {
        0 => {
            // cut short
            const keep = r.uintLessThan(usize, out.len + 1);
            out = try gpa.realloc(out, keep);
        },
        1 => {
            // a byte changed anywhere
            if (out.len != 0) out[r.uintLessThan(usize, out.len)] ^= @as(u8, 1) << @intCast(r.uintLessThan(u32, 8));
        },
        2 => {
            // a field of the first caches: size, cluster, areanum
            const fields = [_]usize{ @offsetOf(c.aas_routingcache_t, "size"), @offsetOf(c.aas_routingcache_t, "cluster"), @offsetOf(c.aas_routingcache_t, "areanum"), @offsetOf(c.aas_routingcache_t, "type") };
            const at = 8 * @sizeOf(c_int) + fields[r.uintLessThan(usize, fields.len)];
            if (at + 4 <= out.len) {
                const vals = [_]c_int{ -1, 0, 1, 3, 7, 100000, 0x7fffffff, std.math.minInt(c_int), r.int(c_int) };
                std.mem.bytesAsValue(c_int, out[at..][0..4]).* = vals[r.uintLessThan(usize, vals.len)];
            }
        },
        3 => {
            // the counts of the header
            const at = (6 + r.uintLessThan(usize, 2)) * @sizeOf(c_int);
            if (at + 4 <= out.len) std.mem.bytesAsValue(c_int, out[at..][0..4]).* = r.intRangeAtMost(c_int, -2, 100000);
        },
        else => {
            // an exit past the area's
            if (out.len != 0) out[out.len - 1 - r.uintLessThan(usize, @min(out.len, 64))] = r.int(u8);
        },
    }
    return out;
}

fn runMapAll(m: *const Map, seed: u64) !void {
    const ops = envNum("BOT_ROUTE_OPS", 2000);
    const all = std.c.getenv("BOT_ROUTE_ALL") != null and w().numareas <= 1500;
    // the calls, writing the cache at the end
    const a = try run(C, 0, m, .{ .seed = seed, .ops = ops, .write = true, .all = all });
    defer gpa.free(a);
    var len: c_int = 0;
    var rcd_name_buf: [80]u8 = undefined;
    const rcd_name = try std.fmt.bufPrintSentinel(&rcd_name_buf, "maps/{s}.rcd", .{m.name}, 0);
    const written = u_file_get(rcd_name, &len) orelse return error.NoRouteCache;
    const rcd = try gpa.dupe(u8, written[0..cast(usize, len)]);
    defer gpa.free(rcd);
    const b = try run(Z, 1, m, .{ .seed = seed, .ops = ops, .write = true, .all = all });
    defer gpa.free(b);
    try same(m.name, "calls", a, b);
    if (plain) return;
    // set up from that file
    {
        const a2 = try run(C, 0, m, .{ .seed = seed +% 1, .ops = ops / 4, .rcd = rcd });
        defer gpa.free(a2);
        const b2 = try run(Z, 1, m, .{ .seed = seed +% 1, .ops = ops / 4, .rcd = rcd });
        defer gpa.free(b2);
        if (std.mem.indexOf(u8, a2, "broken route cache") != null) {
            std.debug.print("{s}: the route cache written wasn't read back\n", .{m.name});
            return error.NotReadBack;
        }
        try same(m.name, "from the file", a2, b2);
    }
    // and from broken copies of it
    var prng = std.Random.DefaultPrng.init(seed ^ 0x5eed);
    const r = prng.random();
    for (0..envNum("BOT_ROUTE_BROKEN", 40)) |i| {
        const bad = try broken(r, rcd);
        defer gpa.free(bad);
        const a3 = try run(C, 0, m, .{ .seed = seed +% 2 +% i, .ops = 50, .rcd = bad });
        defer gpa.free(a3);
        const b3 = try run(Z, 1, m, .{ .seed = seed +% 2 +% i, .ops = 50, .rcd = bad });
        defer gpa.free(b3);
        try same(m.name, "from a broken file", a3, b3);
    }
    u_file_remove(rcd_name);
}

fn bench(m: *const Map, seed: u64) !void {
    u_mem_log(0);
    u_log_quiet(1);
    defer {
        u_mem_log(1);
        u_log_quiet(0);
    }
    var best: [2]u64 = .{ std.math.maxInt(u64), std.math.maxInt(u64) };
    for (0..5) |_| {
        inline for (.{ C, Z }, 0..) |S, side| {
            var t0: std.c.timespec = undefined;
            var t1: std.c.timespec = undefined;
            _ = std.c.clock_gettime(.MONOTONIC, &t0);
            const l = try run(S, side, m, .{ .seed = seed, .ops = envNum("BOT_ROUTE_OPS", 2000) });
            _ = std.c.clock_gettime(.MONOTONIC, &t1);
            gpa.free(l);
            const ns: u64 = cast(u64, (t1.sec - t0.sec) * std.time.ns_per_s + (t1.nsec - t0.nsec));
            best[side] = @min(best[side], ns);
        }
    }
    std.debug.print("{s}: C {d} us, Zig {d} us, Zig/C {d:.2}\n", .{ m.name, best[0] / 1000, best[1] / 1000, cast(f64, best[1]) / cast(f64, best[0]) });
}

test "routes on the maps" {
    u_start();
    plain = std.c.getenv("BOT_ROUTE_PLAIN") != null;
    const dir_c = std.c.getenv("BOT_ROUTE_MAPS") orelse return;
    const dir = std.mem.span(dir_c);
    const only = if (std.c.getenv("BOT_ROUTE_ONLY")) |o| std.mem.span(o) else null;
    const d = std.c.opendir(dir_c) orelse return error.NoMaps;
    defer _ = std.c.closedir(d);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    while (std.c.readdir(d)) |e| {
        const n = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
        if (!std.mem.endsWith(u8, n, ".aas")) continue;
        if (only) |o| if (!std.mem.eql(u8, n[0 .. n.len - 4], o)) continue;
        try names.append(gpa, try gpa.dupe(u8, n));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var done: usize = 0;
    for (names.items, 0..) |n, i| {
        var m = (try loadMap(dir, n)) orelse continue;
        defer freeMap(&m);
        const seed = @as(u64, 0x9e3779b97f4a7c15) *% (i + 1);
        if (std.c.getenv("BOT_ROUTE_BENCH") != null) {
            try bench(&m, seed);
        } else {
            runMapAll(&m, seed) catch |e| {
                std.debug.print("{s}: {d} areas, {d} clusters, {d} portals\n", .{ m.name, w().numareas, w().numclusters, w().numportals });
                return e;
            };
        }
        done += 1;
    }
    std.debug.print("routes: {d} maps the same\n", .{done});
}

// ---- a made-up world ------------------------------------------------------
//
// For the test without map files: a grid of square areas over floors of
// different heights, split into blocks that are the clusters, with portal
// areas on the blocks' borders, and reachabilities of every travel type to
// the neighbours and further (a few that the clustering of a real map
// wouldn't allow: into portals of other clusters, out of areas of none).
// A BSP tree of the grid's lines and each floor finds points and traces.

const Synth = struct {
    areas: []c.aas_area_t,
    settings: []c.aas_areasettings_t,
    reach: []c.aas_reachability_t,
    nodes: []c.aas_node_t,
    planes: []c.aas_plane_t,
    portals: []c.aas_portal_t,
    portalindex: []c.aas_portalindex_t,
    clusters: []c.aas_cluster_t,
    faces: []c.aas_face_t,
    faceindex: []c.aas_faceindex_t,
    edges: []c.aas_edge_t,
    edgeindex: []c.aas_edgeindex_t,
    vertexes: []c.aas_vertex_t,
};

const CELL: f32 = 128;

fn synthWorld(r: Rng, name: [:0]const u8) !Map {
    const gx = r.intRangeAtMost(usize, 3, 24);
    const gy = r.intRangeAtMost(usize, 3, 24);
    const bx = r.intRangeAtMost(usize, 2, 6);
    const by = r.intRangeAtMost(usize, 2, 6);
    const ncells = gx * gy;
    const numareas = ncells + 1;
    const cellArea = struct {
        fn f(i: usize, j: usize, w_: usize) c_int {
            return cast(c_int, 1 + j * w_ + i);
        }
    }.f;
    const floor = try gpa.alloc(f32, numareas);
    defer gpa.free(floor);
    for (floor) |*h| h.* = cast(f32, r.uintLessThan(u32, 4) * 16);

    // the areas, their floors (faces, edges, vertexes)
    const areas = try gpa.alloc(c.aas_area_t, numareas);
    const vertexes = try gpa.alloc(c.aas_vertex_t, 1 + 4 * ncells);
    const edges = try gpa.alloc(c.aas_edge_t, 1 + 4 * ncells);
    const edgeindex = try gpa.alloc(c.aas_edgeindex_t, 4 * ncells);
    @memset(std.mem.sliceAsBytes(areas), 0);
    @memset(std.mem.sliceAsBytes(vertexes), 0);
    @memset(std.mem.sliceAsBytes(edges), 0);
    var faces: std.ArrayList(c.aas_face_t) = .empty;
    try faces.append(gpa, std.mem.zeroes(c.aas_face_t));
    var faceindex: std.ArrayList(c.aas_faceindex_t) = .empty;
    var planes: std.ArrayList(c.aas_plane_t) = .empty;
    const addPlane = struct {
        fn f(list: *std.ArrayList(c.aas_plane_t), axis: usize, dist: f32) !c_int {
            var p = std.mem.zeroes(c.aas_plane_t);
            p.normal[axis] = 1;
            p.dist = dist;
            p.type = cast(c_int, axis);
            try list.append(gpa, p);
            var q = p;
            q.normal[axis] = -1;
            q.dist = -dist;
            try list.append(gpa, q);
            return cast(c_int, list.items.len - 2);
        }
    }.f;
    for (0..gy) |j| for (0..gx) |i| {
        const a: usize = cast(usize, cellArea(i, j, gx));
        const x0 = cast(f32, i) * CELL;
        const y0 = cast(f32, j) * CELL;
        const h = floor[a];
        areas[a] = .{
            .areanum = cast(c_int, a),
            .numfaces = 0,
            .firstface = cast(c_int, faceindex.items.len),
            .mins = .{ x0, y0, h },
            .maxs = .{ x0 + CELL, y0 + CELL, h + 128 },
            .center = .{ x0 + CELL / 2, y0 + CELL / 2, h + 24 },
        };
        const v0 = 1 + 4 * (a - 1);
        vertexes[v0] = .{ x0, y0, h };
        vertexes[v0 + 1] = .{ x0 + CELL, y0, h };
        vertexes[v0 + 2] = .{ x0 + CELL, y0 + CELL, h };
        vertexes[v0 + 3] = .{ x0, y0 + CELL, h };
        for (0..4) |e| {
            edges[v0 + e] = .{ .v = .{ cast(c_int, v0 + e), cast(c_int, v0 + (e + 1) % 4) } };
            edgeindex[v0 - 1 + e] = cast(c_int, v0 + e);
        }
        // its ground
        var face = std.mem.zeroes(c.aas_face_t);
        face.planenum = try addPlane(&planes, 2, h);
        face.faceflags = c.FACE_GROUND;
        face.numedges = 4;
        face.firstedge = cast(c_int, v0 - 1);
        face.frontarea = cast(c_int, a);
        try faceindex.append(gpa, cast(c_int, faces.items.len));
        try faces.append(gpa, face);
        areas[a].numfaces += 1;
    };
    // faces between neighbours (what the alternative routes flood through),
    // listed with both areas afterwards
    var shared: std.ArrayList([3]c_int) = .empty;
    defer shared.deinit(gpa);
    for (0..gy) |j| for (0..gx) |i| {
        if (i + 1 < gx) try shared.append(gpa, .{ cellArea(i, j, gx), cellArea(i + 1, j, gx), 0 });
        if (j + 1 < gy) try shared.append(gpa, .{ cellArea(i, j, gx), cellArea(i, j + 1, gx), 1 });
    };
    {
        // regroup faceindex by area: each area's ground and then its sides
        var lists = try gpa.alloc(std.ArrayList(c.aas_faceindex_t), numareas);
        defer {
            for (lists) |*l| l.deinit(gpa);
            gpa.free(lists);
        }
        for (lists) |*l| l.* = .empty;
        for (1..numareas) |a| try lists[a].append(gpa, faceindex.items[cast(usize, areas[a].firstface)]);
        for (shared.items) |s| {
            var face = std.mem.zeroes(c.aas_face_t);
            face.planenum = 0;
            face.frontarea = s[0];
            face.backarea = s[1];
            const n: c_int = cast(c_int, faces.items.len);
            try faces.append(gpa, face);
            try lists[cast(usize, s[0])].append(gpa, n);
            try lists[cast(usize, s[1])].append(gpa, -n);
        }
        faceindex.clearRetainingCapacity();
        for (1..numareas) |a| {
            areas[a].firstface = cast(c_int, faceindex.items.len);
            areas[a].numfaces = cast(c_int, lists[a].items.len);
            try faceindex.appendSlice(gpa, lists[a].items);
        }
    }

    // the BSP: the grid's lines, then each cell's floor
    var nodes: std.ArrayList(c.aas_node_t) = .empty;
    try nodes.append(gpa, std.mem.zeroes(c.aas_node_t));
    const Bsp = struct {
        nodes: *std.ArrayList(c.aas_node_t),
        planes: *std.ArrayList(c.aas_plane_t),
        floor: []f32,
        gx: usize,
        fn build(self: @This(), x0_: usize, x1_: usize, y0_: usize, y1_: usize) !c_int {
            const n: c_int = cast(c_int, self.nodes.items.len);
            try self.nodes.append(gpa, std.mem.zeroes(c.aas_node_t));
            if (x1_ - x0_ == 1 and y1_ - y0_ == 1) {
                const a = 1 + y0_ * self.gx + x0_;
                const pn = try addPlane(self.planes, 2, self.floor[a]);
                self.nodes.items[cast(usize, n)] = .{ .planenum = pn, .children = .{ -cast(c_int, a), 0 } };
                return n;
            }
            var node = std.mem.zeroes(c.aas_node_t);
            if (y1_ - y0_ <= x1_ - x0_) {
                const mid = (x0_ + x1_) / 2;
                node.planenum = try addPlane(self.planes, 0, cast(f32, mid) * CELL);
                node.children[0] = try self.build(mid, x1_, y0_, y1_);
                node.children[1] = try self.build(x0_, mid, y0_, y1_);
            } else {
                const mid = (y0_ + y1_) / 2;
                node.planenum = try addPlane(self.planes, 1, cast(f32, mid) * CELL);
                node.children[0] = try self.build(x0_, x1_, mid, y1_);
                node.children[1] = try self.build(x0_, x1_, y0_, mid);
            }
            self.nodes.items[cast(usize, n)] = node;
            return n;
        }
    };
    _ = try (Bsp{ .nodes = &nodes, .planes = &planes, .floor = floor, .gx = gx }).build(0, gx, 0, gy);

    // the clusters (blocks) and the portals on their borders
    const nbx = (gx + bx - 1) / bx;
    const nby = (gy + by - 1) / by;
    const numclusters = nbx * nby + 1;
    const cluster_of = try gpa.alloc(c_int, numareas);
    defer gpa.free(cluster_of);
    cluster_of[0] = 0;
    for (0..gy) |j| for (0..gx) |i| {
        cluster_of[cast(usize, cellArea(i, j, gx))] = cast(c_int, 1 + (j / by) * nbx + i / bx);
    };
    // a few areas in no cluster
    for (0..r.uintLessThan(usize, 3)) |_| cluster_of[1 + r.uintLessThan(usize, ncells)] = 0;
    var portals: std.ArrayList(c.aas_portal_t) = .empty;
    try portals.append(gpa, std.mem.zeroes(c.aas_portal_t));
    const portal_of = try gpa.alloc(c_int, numareas);
    defer gpa.free(portal_of);
    @memset(portal_of, 0);
    for (shared.items) |s| {
        const ca = cluster_of[cast(usize, s[0])];
        const cb = cluster_of[cast(usize, s[1])];
        if (ca == 0 or cb == 0 or ca == cb) continue;
        if (portal_of[cast(usize, s[0])] != 0 or portal_of[cast(usize, s[1])] != 0) continue;
        if (r.uintLessThan(u32, 3) == 0) continue;
        portal_of[cast(usize, s[0])] = cast(c_int, portals.items.len);
        try portals.append(gpa, .{ .areanum = s[0], .frontcluster = ca, .backcluster = cb, .clusterareanum = .{ 0, 0 } });
    }

    // the reachabilities: to the neighbours, and further now and then
    const settings = try gpa.alloc(c.aas_areasettings_t, numareas);
    @memset(std.mem.sliceAsBytes(settings), 0);
    var reach: std.ArrayList(c.aas_reachability_t) = .empty;
    try reach.append(gpa, std.mem.zeroes(c.aas_reachability_t));
    const types = [_]c_int{ c.TRAVEL_WALK, c.TRAVEL_WALK, c.TRAVEL_WALK, c.TRAVEL_CROUCH, c.TRAVEL_BARRIERJUMP, c.TRAVEL_JUMP, c.TRAVEL_LADDER, c.TRAVEL_WALKOFFLEDGE, c.TRAVEL_SWIM, c.TRAVEL_WATERJUMP, c.TRAVEL_TELEPORT, c.TRAVEL_ELEVATOR, c.TRAVEL_ROCKETJUMP, c.TRAVEL_GRAPPLEHOOK, c.TRAVEL_JUMPPAD, c.TRAVEL_FUNCBOB, c.TRAVEL_STRAFEJUMP };
    for (1..numareas) |a| {
        const i = (a - 1) % gx;
        const j = (a - 1) / gx;
        const s = &settings[a];
        s.firstreachablearea = cast(c_int, reach.items.len);
        if (r.uintLessThan(u32, 25) == 0) continue; // a dead end
        var targets: [12]c_int = undefined;
        var nt: usize = 0;
        if (0 < i) {
            targets[nt] = cellArea(i - 1, j, gx);
            nt += 1;
        }
        if (i + 1 < gx) {
            targets[nt] = cellArea(i + 1, j, gx);
            nt += 1;
        }
        if (0 < j) {
            targets[nt] = cellArea(i, j - 1, gx);
            nt += 1;
        }
        if (j + 1 < gy) {
            targets[nt] = cellArea(i, j + 1, gx);
            nt += 1;
        }
        for (0..r.uintLessThan(usize, 3)) |_| {
            targets[nt] = cast(c_int, 1 + r.uintLessThan(usize, ncells));
            nt += 1;
        }
        for (targets[0..nt]) |t| {
            if (t == cast(c_int, a)) continue;
            if (r.uintLessThan(u32, 8) == 0) continue;
            // between clusters only through their portals (mostly)
            const ca = cluster_of[a];
            const ct = cluster_of[cast(usize, t)];
            const pa = portal_of[a];
            const pt = portal_of[cast(usize, t)];
            const ok = ca == ct or (pa != 0 and (portals.items[cast(usize, pa)].backcluster == ct)) or
                (pt != 0 and portals.items[cast(usize, pt)].backcluster == ca);
            if (!ok and r.uintLessThan(u32, 30) != 0) continue;
            var rc = std.mem.zeroes(c.aas_reachability_t);
            rc.areanum = t;
            rc.traveltype = types[r.uintLessThan(usize, types.len)];
            if (r.uintLessThan(u32, 20) == 0) rc.traveltype |= c.TRAVELFLAG_NOTTEAM1;
            rc.facenum = if (rc.traveltype == c.TRAVEL_FUNCBOB) cast(c_int, r.uintLessThan(u32, 8)) | (7 << 16) else cast(c_int, r.uintLessThan(u32, 8));
            rc.traveltime = cast(c_ushort, r.intRangeAtMost(u32, 0, 300));
            const ac = areas[a].center;
            const tc = areas[cast(usize, t)].center;
            rc.start = .{ (ac[0] * 3 + tc[0]) / 4, (ac[1] * 3 + tc[1]) / 4, ac[2] };
            rc.end = .{ (ac[0] + tc[0] * 3) / 4, (ac[1] + tc[1] * 3) / 4, tc[2] };
            try reach.append(gpa, rc);
            s.numreachableareas += 1;
        }
    }
    // contents, flags and presence
    for (1..numareas) |a| {
        const s = &settings[a];
        const k = r.uintLessThan(u32, 40);
        s.contents = if (k == 0) c.AREACONTENTS_WATER else if (k == 1) c.AREACONTENTS_LAVA else if (k == 2) c.AREACONTENTS_SLIME else if (k == 3) c.AREACONTENTS_DONOTENTER else if (k == 4) c.AREACONTENTS_NOTTEAM1 else if (k == 5) c.AREACONTENTS_VIEWPORTAL else 0;
        if (s.contents & c.AREACONTENTS_WATER != 0) s.areaflags |= c.AREA_LIQUID;
        if (r.uintLessThan(u32, 30) == 0) s.areaflags |= c.AREA_BRIDGE;
        if (r.uintLessThan(u32, 10) == 0) s.areaflags |= c.AREA_GROUNDED;
        s.presencetype = if (r.uintLessThan(u32, 8) == 0) c.PRESENCE_CROUCH else c.PRESENCE_NORMAL | c.PRESENCE_CROUCH;
        s.cluster = cluster_of[a];
        if (portal_of[a] != 0) {
            s.cluster = -portal_of[a];
            s.contents |= c.AREACONTENTS_CLUSTERPORTAL;
        }
    }
    // the clusters' areas numbered: those with reachabilities first
    const clusters = try gpa.alloc(c.aas_cluster_t, numclusters);
    @memset(std.mem.sliceAsBytes(clusters), 0);
    var portalindex: std.ArrayList(c.aas_portalindex_t) = .empty;
    for (1..numclusters) |cl| {
        const clc: c_int = cast(c_int, cl);
        var next: c_int = 0;
        for ([_]bool{ true, false }) |with_reach| {
            for (1..numareas) |a| {
                if ((settings[a].numreachableareas != 0) != with_reach) continue;
                if (settings[a].cluster == clc) {
                    settings[a].clusterareanum = next;
                    next += 1;
                } else if (settings[a].cluster < 0) {
                    const p = &portals.items[cast(usize, -settings[a].cluster)];
                    if (p.frontcluster == clc) {
                        p.clusterareanum[0] = next;
                        next += 1;
                    } else if (p.backcluster == clc) {
                        p.clusterareanum[1] = next;
                        next += 1;
                    }
                }
            }
            if (with_reach) clusters[cl].numreachabilityareas = next;
        }
        clusters[cl].numareas = next;
        clusters[cl].firstportal = cast(c_int, portalindex.items.len);
        for (portals.items[1..], 1..) |p, pn| {
            if (p.frontcluster == clc or p.backcluster == clc) {
                try portalindex.append(gpa, cast(c_int, pn));
                clusters[cl].numportals += 1;
            }
        }
    }

    const sy: Synth = .{
        .areas = areas,
        .settings = settings,
        .reach = try reach.toOwnedSlice(gpa),
        .nodes = try nodes.toOwnedSlice(gpa),
        .planes = try planes.toOwnedSlice(gpa),
        .portals = try portals.toOwnedSlice(gpa),
        .portalindex = try portalindex.toOwnedSlice(gpa),
        .clusters = clusters,
        .faces = try faces.toOwnedSlice(gpa),
        .faceindex = try faceindex.toOwnedSlice(gpa),
        .edges = edges,
        .edgeindex = edgeindex,
        .vertexes = vertexes,
    };
    const aw = w();
    aw.areas = sy.areas.ptr;
    aw.numareas = cast(c_int, sy.areas.len);
    aw.areasettings = sy.settings.ptr;
    aw.numareasettings = cast(c_int, sy.settings.len);
    aw.reachability = sy.reach.ptr;
    aw.reachabilitysize = cast(c_int, sy.reach.len);
    aw.nodes = sy.nodes.ptr;
    aw.numnodes = cast(c_int, sy.nodes.len);
    aw.planes = sy.planes.ptr;
    aw.numplanes = cast(c_int, sy.planes.len);
    aw.portals = sy.portals.ptr;
    aw.numportals = cast(c_int, sy.portals.len);
    aw.portalindex = sy.portalindex.ptr;
    aw.portalindexsize = cast(c_int, sy.portalindex.len);
    aw.clusters = sy.clusters.ptr;
    aw.numclusters = cast(c_int, sy.clusters.len);
    aw.faces = sy.faces.ptr;
    aw.numfaces = cast(c_int, sy.faces.len);
    aw.faceindex = sy.faceindex.ptr;
    aw.faceindexsize = cast(c_int, sy.faceindex.len);
    aw.edges = sy.edges.ptr;
    aw.numedges = cast(c_int, sy.edges.len);
    aw.edgeindex = sy.edgeindex.ptr;
    aw.edgeindexsize = cast(c_int, sy.edgeindex.len);
    aw.vertexes = sy.vertexes.ptr;
    aw.numvertexes = cast(c_int, sy.vertexes.len);
    @memset(&aw.mapname, 0);
    @memcpy(aw.mapname[0..name.len], name);
    aw.loaded = c.qtrue;
    synth_world = sy;
    var with: std.ArrayList(c_int) = .empty;
    for (1..numareas) |a| {
        if (0 < settings[a].numreachableareas) try with.append(gpa, cast(c_int, a));
    }
    settings_saved = try gpa.dupe(c.aas_areasettings_t, settings);
    return .{ .name = try gpa.dupeSentinel(u8, name, 0), .reach_areas = try with.toOwnedSlice(gpa), .flags = default_flags };
}

var synth_world: ?Synth = null;

fn freeSynth(m: *Map) void {
    gpa.free(m.name);
    gpa.free(m.reach_areas);
    gpa.free(settings_saved);
    settings_saved = &.{};
    const sy = synth_world orelse return;
    inline for (@typeInfo(Synth).@"struct".field_names) |f| gpa.free(@field(sy, f));
    synth_world = null;
    const aw = w();
    aw.areas = null;
    aw.numareas = 0;
    aw.areasettings = null;
    aw.numareasettings = 0;
    aw.reachability = null;
    aw.reachabilitysize = 0;
    aw.nodes = null;
    aw.numnodes = 0;
    aw.planes = null;
    aw.numplanes = 0;
    aw.portals = null;
    aw.numportals = 0;
    aw.portalindex = null;
    aw.portalindexsize = 0;
    aw.clusters = null;
    aw.numclusters = 0;
    aw.faces = null;
    aw.numfaces = 0;
    aw.faceindex = null;
    aw.faceindexsize = 0;
    aw.edges = null;
    aw.numedges = 0;
    aw.edgeindex = null;
    aw.edgeindexsize = 0;
    aw.vertexes = null;
    aw.numvertexes = 0;
    aw.loaded = c.qfalse;
}

test "routes in made-up worlds" {
    u_start();
    plain = std.c.getenv("BOT_ROUTE_PLAIN") != null;
    const n = envNum("BOT_ROUTE_WORLDS", 40);
    var prng = std.Random.DefaultPrng.init(envNum("BOT_ROUTE_SEED", 1));
    const r = prng.random();
    for (0..n) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&name_buf, "made_up_{d}", .{i}, 0);
        var m = try synthWorld(r, name);
        defer freeSynth(&m);
        runMapAll(&m, r.int(u64)) catch |e| {
            std.debug.print("{s}: {d} areas, {d} clusters, {d} portals\n", .{ m.name, w().numareas, w().numclusters, w().numportals });
            return e;
        };
    }
    std.debug.print("routes: {d} made-up worlds the same\n", .{n});
}
