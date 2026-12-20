//! Scenes and the commands of a frame (scene.zig, commands.zig) vs. the C they
//! replaced (code/renderer/tr_scene.c, tr_cmds.c, through test/r_scene_ref.c):
//! random frames, the same on both.  All that the rest of the renderer gets,
//! to the last byte of the list of commands, and the state they leave are the
//! same.
//!
//! R_SCENE_FUZZ=n: n random games of some frames (4000).  R_SCENE_BENCH=1
//! times both.
const std = @import("std");
const c = @import("renderer_c");
const scene = @import("scene.zig");
const commands = @import("commands.zig");

const testing = std.testing;
const tr = &c.tr;
const Vec3 = [3]f32;

extern var u_ref: c_int;
extern var u_spawn: c_int;
extern fn u_start(ref: c_int) void;
extern fn u_cvar(i: c_int, value: c_int, modified: c_int) void;
extern fn u_run(f: *const fn (?*anyopaque) callconv(.c) void, arg: ?*anyopaque) c_int;
extern fn u_log(len: *usize) [*]const u8;
extern fn u_note(what: [*:0]const u8, n: c_int) void;
extern fn u_quiet(on: c_int) void;
extern fn u_thread_active(on: c_int) void;
extern fn u_list() c_int;
extern fn u_state() void;
extern fn u_sizes(out: *[8]usize) void;

/// Either side, with the same names
fn Side(comptime prefix: []const u8) type {
    const F = struct {
        fn f(comptime name: []const u8, comptime T: type) *const T {
            return @extern(*const T, .{ .name = prefix ++ name });
        }
    };
    return struct {
        const toggle = F.f("R_ToggleSmpFrame", fn () callconv(.c) void);
        const clear = F.f("RE_ClearScene", fn () callconv(.c) void);
        const poly = F.f("RE_AddPolyToScene", fn (c_int, c_int, [*c]const c.polyVert_t, c_int) callconv(.c) void);
        const entity = F.f("RE_AddRefEntityToScene", fn (*const c.refEntity_t) callconv(.c) void);
        const light = F.f("RE_AddLightToScene", fn (*const Vec3, f32, f32, f32, f32) callconv(.c) void);
        const additive = F.f("RE_AddAdditiveLightToScene", fn (*const Vec3, f32, f32, f32, f32) callconv(.c) void);
        const render = F.f("RE_RenderScene", fn (*const c.refdef_t) callconv(.c) void);
        const init = F.f("R_InitCommandBuffers", fn () callconv(.c) void);
        const shutdown = F.f("R_ShutdownCommandBuffers", fn () callconv(.c) void);
        const sync = F.f("R_SyncRenderThread", fn () callconv(.c) void);
        const buffer = F.f("R_GetCommandBuffer", fn (c_int) callconv(.c) ?*anyopaque);
        const color = F.f("RE_SetColor", fn (?*const [4]f32) callconv(.c) void);
        const pic = F.f("RE_StretchPic", fn (f32, f32, f32, f32, f32, f32, f32, f32, c_int) callconv(.c) void);
        const begin = F.f("RE_BeginFrame", fn (c_uint) callconv(.c) void);
        const end = F.f("RE_EndFrame", fn (?*c_int, ?*c_int) callconv(.c) void);
        const video = F.f("RE_TakeVideoFrame", fn (c_int, c_int, [*c]u8, [*c]u8, c_int) callconv(.c) void);
    };
}
const C = Side("ref_");
const Z = Side("");

const Cvar = enum(c_int) { smp, norefresh, dynamiclight, vertex_light, speeds, show_smp, skip_back_end, texture_mode, gamma };

fn set(which: Cvar, value: c_int, modified: bool) void {
    u_cvar(@backingInt(which), value, @intFromBool(modified));
}

// ---- random frames ---------------------------------------------------------

fn pick(r: std.Random, n: usize) usize {
    return r.uintLessThan(usize, n);
}

fn chance(r: std.Random, n: usize) bool {
    return pick(r, n) == 0;
}

fn num(r: std.Random, size: f32) f32 {
    return switch (pick(r, 20)) {
        0 => 0,
        1 => -0.0,
        2 => if (chance(r, 10)) std.math.nan(f32) else size,
        else => (r.float(f32) * 2 - 1) * size,
    };
}

fn vec(r: std.Random, size: f32) Vec3 {
    return .{ num(r, size), num(r, size), num(r, size) };
}

var world: c.world_t = undefined;
var fogs: [6]c.fog_t = undefined;
var poly_verts: [3300]c.polyVert_t = undefined;
var entity: c.refEntity_t = undefined;
var refdef: c.refdef_t = undefined;
const V = 3200;
const P = 700;

fn newRefdef(r: std.Random) void {
    r.bytes(std.mem.asBytes(&refdef.text));
    refdef.x = @intCast(pick(r, 100));
    refdef.y = if (chance(r, 50)) std.math.maxInt(c_int) else @intCast(pick(r, 100));
    refdef.width = @intCast(pick(r, 900));
    refdef.height = @intCast(pick(r, 700));
    refdef.fov_x = num(r, 120);
    refdef.fov_y = num(r, 120);
    refdef.vieworg = vec(r, 1000);
    refdef.viewaxis = .{ vec(r, 1), vec(r, 1), vec(r, 1) };
    refdef.time = r.int(c_int);
    refdef.rdflags = if (chance(r, 4)) c.RDF_NOWORLDMODEL else 0;
    if (chance(r, 3)) refdef.areamask[pick(r, refdef.areamask.len)] = r.int(u8);
}

const Game = struct {
    seed: u64,
    failed: bool = false,
    fn run(comptime S: type, g: *Game) void {
        var prng = std.Random.DefaultPrng.init(g.seed);
        const r = prng.random();
        u_start(@intFromBool(S == C));
        u_thread_active(0);
        for (std.enums.values(Cvar)) |v| set(v, 0, false);
        set(.dynamiclight, @intFromBool(!chance(r, 8)), false);
        set(.vertex_light, @intCast(pick(r, 12)), false);
        set(.smp, @intFromBool(chance(r, 3)), false);
        u_spawn = @intFromBool(chance(r, 3));
        c.glConfig.vidWidth = 800;
        c.glConfig.vidHeight = 600;
        c.max_polys = @intCast(if (chance(r, 3)) 1 + pick(r, 20) else P);
        c.max_polyverts = @intCast(if (chance(r, 3)) 1 + pick(r, 200) else V);
        world = std.mem.zeroes(c.world_t);
        world.numfogs = @intCast(1 + pick(r, fogs.len));
        world.fogs = &fogs;
        for (&fogs) |*f| {
            f.* = std.mem.zeroes(c.fog_t);
            const a = vec(r, 600);
            const b = vec(r, 600);
            for (&f.bounds[0], &f.bounds[1], a, b) |*lo, *hi, x, y| {
                lo.* = @min(x, y);
                hi.* = @max(x, y);
            }
        }
        tr.world = if (chance(r, 10)) null else &world;
        tr.registered = @intFromBool(!chance(r, 30));
        refdef = std.mem.zeroes(c.refdef_t);
        entity = std.mem.zeroes(c.refEntity_t);
        @memset(std.mem.asBytes(&poly_verts), 0);
        S.toggle();
        S.init();
        const full = chance(r, 6); // frames that don't fit
        for (0..1 + pick(r, 5)) |frame| {
            u_note("frame", @intCast(frame));
            if (chance(r, 6)) set(.speeds, @intCast(pick(r, 8)), false);
            if (chance(r, 10)) set(.texture_mode, 0, true);
            if (chance(r, 10)) set(.gamma, 0, true);
            set(.skip_back_end, @intFromBool(chance(r, 12)), false);
            set(.norefresh, @intFromBool(chance(r, 12)), false);
            set(.show_smp, @intFromBool(chance(r, 3)), false);
            u_thread_active(@intFromBool(r.boolean()));
            S.begin(if (chance(r, 200)) c.STEREO_LEFT else c.STEREO_CENTER);
            for (0..1 + pick(r, 4)) |_| part(S, r, full);
            if (chance(r, 30)) S.sync();
            if (chance(r, 20)) S.video(320, 240, &log_buffers[0], &log_buffers[1], @intFromBool(r.boolean()));
            _ = u_list();
            var msec = [2]c_int{ -1, -1 };
            S.end(if (chance(r, 9)) null else &msec[0], if (chance(r, 9)) null else &msec[1]);
            u_note("front", msec[0]);
            u_note("back", msec[1]);
            u_state();
        }
        S.shutdown();
        u_state();
    }

    fn part(comptime S: type, r: std.Random, full: bool) void {
        if (chance(r, 5)) S.clear();
        for (0..if (chance(r, 60)) 1100 else pick(r, 6)) |_| {
            entity.reType = @intCast(pick(r, c.RT_MAX_REF_ENTITY_TYPE));
            if (chance(r, 3000)) entity.reType = 8 + @as(c_uint, @truncate(r.int(u32))) / 2;
            entity.origin = vec(r, 1000);
            entity.hModel = @intCast(pick(r, 90));
            entity.shaderTime = num(r, 10);
            entity.rotation = num(r, 10);
            S.entity(&entity);
        }
        for (0..pick(r, if (chance(r, 10)) 40 else 4)) |_| {
            const at = vec(r, 1000);
            (if (r.boolean()) S.light else S.additive)(&at, num(r, 200) + 80, r.float(f32), num(r, 1), r.float(f32));
        }
        for (0..pick(r, 5)) |_| {
            const n: usize = if (chance(r, 40)) V - 5 + pick(r, 10) else 1 + pick(r, 9);
            const polys: usize = if (n < 10) pick(r, 12) else 1;
            for (poly_verts[0..@max(@min(n, 90) * polys, 1)]) |*v| v.* = .{ .xyz = vec(r, 700), .st = .{ num(r, 1), num(r, 1) }, .modulate = .{ r.int(u8), 2, 3, 4 } };
            S.poly(if (chance(r, 20)) 0 else @intCast(1 + pick(r, 7)), if (chance(r, 60)) -@as(c_int, @intCast(n)) else @intCast(n), &poly_verts, @intCast(polys));
        }
        const color = [4]f32{ num(r, 1), num(r, 1), num(r, 1), num(r, 1) };
        for (0..if (full) 2000 + pick(r, 2000) else pick(r, 30)) |_| {
            if (chance(r, 3)) S.color(if (chance(r, 3)) null else &color);
            S.pic(num(r, 640), 1, num(r, 64), 2, 0, num(r, 1), 1, 3, @intCast(pick(r, 8)));
        }
        if (chance(r, 40)) {
            const size = 4 * (1 + pick(r, 4));
            if (S.buffer(@intCast(size))) |p| @memset(@as([*]u8, @ptrCast(p))[0..size], @intCast(c.RC_END_OF_LIST));
        }
        newRefdef(r);
        if (tr.world == null and !chance(r, 9)) refdef.rdflags = c.RDF_NOWORLDMODEL;
        if (!chance(r, 10)) S.render(&refdef);
    }

    fn zig(arg: ?*anyopaque) callconv(.c) void {
        run(Z, @ptrCast(@alignCast(arg)));
    }
    fn ref(arg: ?*anyopaque) callconv(.c) void {
        run(C, @ptrCast(@alignCast(arg)));
    }
};
var log_buffers: [2]u8 = .{ 0, 0 };

fn logged() []const u8 {
    var len: usize = 0;
    const p = u_log(&len);
    return p[0..len];
}

var last: std.ArrayList(u8) = .empty;

fn sameLog() !void {
    const now_ = logged();
    if (std.mem.eql(u8, last.items, now_)) return;
    var i: usize = 0;
    while (i < last.items.len and i < now_.len and last.items[i] == now_[i]) i += 1;
    const from = if (std.mem.findScalarLast(u8, now_[0..i], '\n')) |x| x + 1 else 0;
    const before = from -| 400;
    std.debug.print("after:\n{s}\nC:\n{s}\nZig:\n{s}\n", .{ now_[before..from], last.items[from..@min(from + 400, last.items.len)], now_[from..@min(from + 400, now_.len)] });
    return error.Different;
}

fn both(seed: u64) !void {
    var g: Game = .{ .seed = seed };
    const ref_failed = u_run(&Game.ref, &g);
    last.clearRetainingCapacity();
    try last.appendSlice(std.heap.c_allocator, logged());
    try testing.expectEqual(ref_failed, u_run(&Game.zig, &g));
    errdefer std.debug.print("seed {d}\n", .{seed});
    try sameLog();
}

fn env(name: [*:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

test "the C structs are the renderer's" {
    var got: [8]usize = undefined;
    u_sizes(&got);
    const want = [8]usize{
        @sizeOf(c.trGlobals_t),         @sizeOf(c.backEndData_t), @sizeOf(c.drawSurfsCommand_t), @sizeOf(c.stretchPicCommand_t),
        @sizeOf(c.videoFrameCommand_t), @sizeOf(c.refdef_t),      @sizeOf(c.polyVert_t),         @sizeOf(c.srfPoly_t),
    };
    try testing.expectEqual(want, got);
    // both are in this binary
    _ = scene;
    _ = commands;
}

test "random frames" {
    const times = try std.fmt.parseInt(usize, env("R_SCENE_FUZZ") orelse "4000", 10);
    const Seen = struct { what: []const u8, n: usize = 0 };
    var seen = [_]Seen{
        .{ .what = "execute buffer 1" }, .{ .what = "execute buffer 0" }, .{ .what = "wake 0" },     .{ .what = "view " },
        .{ .what = "add " },             .{ .what = "fog 1" },            .{ .what = "maxed" },      .{ .what = "error 1" },
        .{ .what = "error 0" },          .{ .what = "mtex" },             .{ .what = "zFar" },       .{ .what = "flare adds" },
        .{ .what = "(md3)" },            .{ .what = "viewcluster" },      .{ .what = "dlight srf" }, .{ .what = "texture mode" },
        .{ .what = "colors" },           .{ .what = "NULL poly" },        .{ .what = "command 7 " }, .{ .what = "print 0: R" },
    };
    seen[6].what = "r_max_polys";
    for (0..times) |seed| {
        try both(seed);
        for (&seen) |*s| s.n += std.mem.count(u8, logged(), s.what);
        try testing.expect(std.mem.find(u8, logged(), "no end") == null);
    }
    for (seen) |s| {
        if (env("R_SCENE_FUZZ") != null) std.debug.print("{s}: {d}\n", .{ s.what, s.n });
        if (s.n == 0) {
            std.debug.print("never: {s}\n", .{s.what});
            return error.Missing;
        }
    }
}

/// A side ready for a frame
fn ready(comptime S: type) void {
    u_start(@intFromBool(S == C));
    for (std.enums.values(Cvar)) |v| set(v, 0, false);
    u_thread_active(0);
    c.max_polys = P;
    c.max_polyverts = V;
    world = std.mem.zeroes(c.world_t);
    world.numfogs = 1;
    tr.world = &world;
    tr.registered = c.qtrue;
    refdef = std.mem.zeroes(c.refdef_t);
    S.toggle();
}

test "a frame that is full is still shown, and the next one is whole" {
    inline for (.{ C, Z }) |S| for (0..60) |extra| {
        ready(S);
        S.begin(c.STEREO_CENTER);
        // every way that the list can come to its end
        for (0..extra) |_| S.color(null);
        for (0..6000) |_| S.pic(0, 0, 8, 8, 0, 0, 1, 1, 1);
        for (0..60) |_| _ = S.color(null);
        S.video(1, 1, null, null, 0);
        for (0..60) |_| {
            if (S.buffer(4)) |p| @as(*align(1) c_int, @ptrCast(p)).* = c.RC_DRAW_BUFFER;
        }
        S.end(null, null);
        try testing.expect(std.mem.find(u8, logged(), "command 5 at") != null);
        try testing.expect(std.mem.find(u8, logged(), "no end") == null);
        try testing.expectEqual(0, c.backEndData[0].*.commands.used);
        S.begin(c.STEREO_CENTER);
        S.pic(0, 0, 8, 8, 0, 0, 1, 1, 1);
        try testing.expectEqual(2, u_list());
        S.end(null, null);
        try testing.expectEqual(2, std.mem.count(u8, logged(), "execute"));
    };
}

test "the list ends wherever it is read" {
    inline for (.{ C, Z }) |S| {
        ready(S);
        try testing.expectEqual(0, u_list());
        for (0..3) |_| {
            S.begin(c.STEREO_CENTER);
            try testing.expectEqual(1, u_list());
            S.render(&refdef);
            try testing.expectEqual(2, u_list());
            S.color(null);
            try testing.expectEqual(3, u_list());
            S.sync();
            try testing.expectEqual(0, u_list());
            S.pic(0, 0, 8, 8, 0, 0, 1, 1, 1);
            try testing.expectEqual(1, u_list());
            S.end(null, null);
            try testing.expectEqual(0, u_list());
        }
    }
}

test "polygons without corners, or with too many, are left out" {
    inline for (.{ C, Z }) |S| {
        ready(S);
        world.numfogs = 2;
        fogs[1] = std.mem.zeroes(c.fog_t);
        world.fogs = &fogs;
        for ([_]c_int{ 0, -1, std.math.minInt(c_int), std.math.maxInt(c_int), V + 1 }) |n| S.poly(1, n, &poly_verts, 1);
        S.poly(1, 3, null, 1);
        S.poly(1, 3, &poly_verts, 0);
        S.poly(1, 3, &poly_verts, -1);
        S.poly(1, 4, &poly_verts, 1);
        // more than there is, with some already there
        S.poly(1, std.math.maxInt(c_int), &poly_verts, 1);
        S.render(&refdef);
        try testing.expect(std.mem.find(u8, logged(), ", 1 polys") != null);
    }
}

fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return @as(u64, @intCast(t.sec)) * 1_000_000_000 + @as(u64, @intCast(t.nsec));
}

test "speed" {
    if (env("R_SCENE_BENCH") == null) return error.SkipZigTest;
    u_quiet(1);
    defer u_quiet(0);
    const Kind = enum { pictures, entities, polygons, view };
    for (std.enums.values(Kind)) |kind| {
        var best: [2]u64 = @splat(std.math.maxInt(u64));
        const n = 400;
        for (0..60) |_| inline for (.{ C, Z }, 0..) |S, k| {
            ready(S);
            world.numfogs = 4;
            world.fogs = &fogs;
            for (&fogs) |*f| f.* = std.mem.zeroes(c.fog_t);
            for (poly_verts[0..4]) |*v| v.* = std.mem.zeroes(c.polyVert_t);
            poly_verts[0].xyz = .{ 9, 9, 9 };
            poly_verts[1].xyz = .{ 8, 8, 8 };
            entity = std.mem.zeroes(c.refEntity_t);
            const from = now();
            for (0..50) |_| {
                S.begin(c.STEREO_CENTER);
                for (0..n) |_| switch (kind) {
                    .pictures => S.pic(0, 0, 8, 8, 0, 0, 1, 1, 1),
                    .entities => S.entity(&entity),
                    .polygons => S.poly(1, 4, &poly_verts, 1),
                    .view => S.render(&refdef),
                };
                S.end(null, null);
            }
            best[k] = @min(best[k], now() - from);
        };
        std.debug.print("{s:<10} C {d:>8.2} ns   Zig {d:>8.2} ns   {d:.2}\n", .{
            @tagName(kind),                              @as(f64, @floatFromInt(best[0])) / (50 * n),
            @as(f64, @floatFromInt(best[1])) / (50 * n), @as(f64, @floatFromInt(best[1])) / @as(f64, @floatFromInt(best[0])),
        });
    }
}
