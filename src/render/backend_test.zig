//! The back end and the seam to the hardware (backend.zig, rhi.zig) vs. the C
//! they replaced (code/renderer/tr_backend.c, tr_rhi_gpu.c, through
//! test/r_backend_ref.c): random lists of commands, the same for both.  What
//! comes out below, at gpu.zig, and the state they leave are the same.
//!
//! R_BACKEND_FUZZ=n: n random games of some frames (4000).  R_BACKEND_BENCH=1
//! times both.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const backend = @import("backend.zig");
const rhi = @import("rhi.zig");

const testing = std.testing;
const tr = &c.tr;
const Vec3 = [3]f32;
const shader_count = 8;

extern var u_flares: c_int;
extern var u_projection: [16]f32;
extern var u_scaled: [16]f32;
extern var u_draws: [shader_count]c.rhiDraw_t;
extern var u_shaders: [shader_count]c.shader_t;
extern var u_lists: [4]?*const anyopaque;
extern fn u_start(ref: c_int) void;
extern fn u_cvar(i: c_int, value: f32) void;
extern fn u_run(f: *const fn (?*anyopaque) callconv(.c) void, arg: ?*anyopaque) c_int;
extern fn u_log(len: *usize) [*]const u8;
extern fn u_quiet(on: c_int) void;
extern fn u_wake() void;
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
        const execute = F.f("RB_ExecuteRenderCommands", fn (*const anyopaque) callconv(.c) void);
        const thread = F.f("RB_RenderThread", fn () callconv(.c) void);
        const lines = F.f("RB_DrawDebugLines", fn (c_int, [*c]const [4]f32, *const [4]f32, c_ulong) callconv(.c) void);
        const raw = F.f("RE_StretchRaw", fn (c_int, c_int, c_int, c_int, c_int, c_int, [*c]const u8, c_int, c_int) callconv(.c) void);
        const upload = F.f("RE_UploadCinematic", fn (c_int, c_int, c_int, c_int, [*c]const u8, c_int, c_int) callconv(.c) void);
        const stats = F.f("RHI_PrintStats", fn () callconv(.c) void);
    };
}
const C = Side("ref_");
const Z = Side("");

const Cvar = enum(c_int) { shadows, fastsky, speeds, clear, show_images, smp, offset_factor, offset_units, edge_aa, bloom, bloom_threshold, ssao, ssao_radius, gun_scale, soft_smoke, player_shadows, sharpen, sun_shafts, shine };

fn set(which: Cvar, value: f32) void {
    u_cvar(@backingInt(which), value);
}

// ---- random games ----------------------------------------------------------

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
        2 => if (chance(r, 30)) std.math.nan(f32) else size,
        else => (r.float(f32) * 2 - 1) * size,
    };
}

fn vec(r: std.Random, size: f32) Vec3 {
    return .{ num(r, size), num(r, size), num(r, size) };
}

fn matrix(r: std.Random) [16]f32 {
    var m: [16]f32 = undefined;
    for (&m) |*x| x.* = num(r, 3);
    return m;
}

const image_count = 30;
var images: [image_count]c.image_t = undefined;
var entities: [40]c.trRefEntity_t = undefined;
var dlights: [4]c.dlight_t = undefined;
var surfaces: [c.SF_NUM_SURFACE_TYPES]c.surfaceType_t = undefined;
var draw_surfs: [400]c.drawSurf_t = undefined;
var pixels: [4]u8 = .{ 1, 2, 3, 4 };

const src_blends = [_]c_ulong{
    c.GLS_SRCBLEND_ZERO,                c.GLS_SRCBLEND_ONE,                 c.GLS_SRCBLEND_DST_COLOR,
    c.GLS_SRCBLEND_ONE_MINUS_DST_COLOR, c.GLS_SRCBLEND_SRC_ALPHA,           c.GLS_SRCBLEND_ONE_MINUS_SRC_ALPHA,
    c.GLS_SRCBLEND_DST_ALPHA,           c.GLS_SRCBLEND_ONE_MINUS_DST_ALPHA, c.GLS_SRCBLEND_ALPHA_SATURATE,
};
const dst_blends = [_]c_ulong{
    c.GLS_DSTBLEND_ZERO,                c.GLS_DSTBLEND_ONE,                 c.GLS_DSTBLEND_SRC_COLOR,
    c.GLS_DSTBLEND_ONE_MINUS_SRC_COLOR, c.GLS_DSTBLEND_SRC_ALPHA,           c.GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA,
    c.GLS_DSTBLEND_DST_ALPHA,           c.GLS_DSTBLEND_ONE_MINUS_DST_ALPHA,
};

fn newState(r: std.Random) c_ulong {
    var bits: c_ulong = 0;
    if (r.boolean()) bits |= src_blends[pick(r, src_blends.len)] | dst_blends[pick(r, dst_blends.len)];
    if (chance(r, 400)) bits = 1 + pick(r, 0xff); // only one of them, or neither of any
    for ([_]c_ulong{ c.GLS_DEPTHTEST_DISABLE, c.GLS_DEPTHMASK_TRUE, c.GLS_DEPTHFUNC_EQUAL, c.GLS_POLYMODE_LINE }) |bit| {
        if (chance(r, 3)) bits |= bit;
    }
    return bits | ([_]c_ulong{ 0, 0, c.GLS_ATEST_GT_0, c.GLS_ATEST_LT_80, c.GLS_ATEST_GE_80 })[pick(r, 5)];
}

fn newDraw(r: std.Random) c.rhiDraw_t {
    var d = std.mem.zeroes(c.rhiDraw_t);
    d.source = cast(c_uint, pick(r, c.RHI_SRC_COUNT));
    d.primitive = if (chance(r, 5)) c.RHI_PRIM_LINES else c.RHI_PRIM_TRIANGLES;
    d.stencil = cast(c_uint, if (chance(r, 3)) pick(r, 4) else 0);
    d.stateBits = newState(r);
    d.cullType = cast(c_int, pick(r, 4));
    d.polygonOffset = cast(c_uint, if (chance(r, 4)) 1 + pick(r, 2) else 0);
    for (&d.color) |*x| x.* = num(r, 1);
    if (chance(r, 3)) d.light = .{ num(r, 900), num(r, 900), num(r, 900), num(r, 1) };
    if (chance(r, 3)) d.soft = num(r, 90);
    d.map = @intFromBool(chance(r, 2));
    if (chance(r, 2)) d.sameIndexes = r.int(c_uint);
    if (chance(r, 3)) d.shine = .{ num(r, 1), num(r, 1) };
    if (chance(r, 5)) d.shadow = cast(c_int, pick(r, 33));
    if (chance(r, 3)) d.entity = cast(c_int, pick(r, 900));
    if (chance(r, 3)) d.entityIndexes = cast(c_int, pick(r, 9000));
    if (!chance(r, 5)) d.image[0] = &images[pick(r, image_count)];
    if (chance(r, 3)) d.image[1] = &images[pick(r, image_count)];
    d.texEnv1 = if (chance(r, 300)) 0 else ([_]c_int{ c.GL_MODULATE, c.GL_ADD, c.GL_REPLACE, c.GL_DECAL, c.RHI_ENV_LAYERS })[pick(r, 5)];
    return d;
}

const List = struct {
    p: [*]u8,
    fn add(l: *List, comptime T: type, cmd: T) void {
        @memcpy(l.p[0..@sizeOf(T)], std.mem.asBytes(&cmd));
        l.p += @sizeOf(T);
    }
    fn pic(l: *List, r: std.Random, shader: usize) void {
        var cmd = std.mem.zeroes(c.stretchPicCommand_t);
        cmd.commandId = c.RC_STRETCH_PIC;
        cmd.shader = &u_shaders[shader];
        cmd.x = num(r, 800);
        cmd.y = num(r, 600);
        cmd.w = num(r, 90);
        cmd.h = num(r, 90);
        cmd.s1 = num(r, 1);
        cmd.t1 = num(r, 1);
        cmd.s2 = num(r, 1);
        cmd.t2 = num(r, 1);
        l.add(c.stretchPicCommand_t, cmd);
    }
    fn view(l: *List, r: std.Random) void {
        var cmd = std.mem.zeroes(c.drawSurfsCommand_t);
        cmd.commandId = c.RC_DRAW_SURFS;
        const d = &cmd.refdef;
        d.time = r.int(c_int);
        d.floatTime = num(r, 100);
        d.rdflags = cast(c_int, ([_]usize{ 0, 0, 0, c.RDF_NOWORLDMODEL, c.RDF_HYPERSPACE })[pick(r, 5)]);
        d.entities = &entities;
        d.num_entities = entities.len;
        d.dlights = &dlights;
        d.num_dlights = cast(c_int, pick(r, 5));
        const v = &cmd.viewParms;
        v.viewportX = cast(c_int, pick(r, 50));
        v.viewportY = cast(c_int, pick(r, 50));
        v.viewportWidth = cast(c_int, pick(r, 800));
        v.viewportHeight = cast(c_int, pick(r, 600));
        v.projectionMatrix = matrix(r);
        v.world.modelMatrix = matrix(r);
        v.world.origin = vec(r, 900);
        v.isPortal = @intFromBool(chance(r, 3));
        v.isMirror = @intFromBool(chance(r, 3));
        v.portalPlane.normal = vec(r, 1);
        v.portalPlane.dist = num(r, 900);
        v.@"or".origin = vec(r, 900);
        v.@"or".axis = .{ vec(r, 1), vec(r, 1), vec(r, 1) };
        // some with much in common with those before
        const n = if (chance(r, 8)) 0 else if (chance(r, 9)) draw_surfs.len else pick(r, 30);
        const first = pick(r, draw_surfs.len - n + 1);
        cmd.drawSurfs = draw_surfs[first..].ptr;
        cmd.numDrawSurfs = cast(c_int, n);
        l.add(c.drawSurfsCommand_t, cmd);
    }
};

const Game = struct {
    seed: u64,

    fn run(comptime S: type, g: *const Game) void {
        var prng = std.Random.DefaultPrng.init(g.seed);
        const r = prng.random();
        for (std.enums.values(Cvar)) |v| set(v, if (chance(r, 8)) 1 else 0);
        if (chance(r, 4)) set(.shadows, 2);
        set(.edge_aa, @floatFromInt(r.uintLessThan(u8, 3)));
        set(.bloom, ([_]f32{ 0, 0.5, 1.5, -1 })[pick(r, 4)]);
        set(.bloom_threshold, ([_]f32{ 0, 0.6 })[pick(r, 2)]);
        set(.ssao, ([_]f32{ 0, 0.5, 1, -1 })[pick(r, 4)]);
        set(.ssao_radius, ([_]f32{ 32, 50 })[pick(r, 2)]);
        set(.soft_smoke, ([_]f32{ 0, 1, 0.5, -1, std.math.nan(f32) })[pick(r, 5)]);
        set(.player_shadows, ([_]f32{ 0, 1, 0.5, -1, std.math.nan(f32) })[pick(r, 5)]);
        set(.sharpen, ([_]f32{ 0, 1, 0.5, -1, std.math.nan(f32) })[pick(r, 5)]);
        set(.sun_shafts, ([_]f32{ 0, 1, 0.5, -1, std.math.nan(f32) })[pick(r, 5)]);
        set(.shine, ([_]f32{ 0, 1, 0.5, -1, std.math.nan(f32) })[pick(r, 5)]);
        set(.gun_scale, ([_]f32{ 1, 1, 0.75, 0.5, 0, 2, std.math.nan(f32) })[pick(r, 7)]);
        if (chance(r, 12)) set(.show_images, 2);
        set(.offset_factor, num(r, 2));
        set(.offset_units, num(r, 2));
        u_start(@intFromBool(S == C));
        c.glConfig.vidWidth = cast(c_int, 1 + pick(r, 3000));
        c.glConfig.vidHeight = cast(c_int, 1 + pick(r, 2000));
        tr.registered = @intFromBool(!chance(r, 30));
        tr.identityLight = ([_]f32{ 1, 0.5 })[pick(r, 2)];
        tr.sunSeen = if (chance(r, 3)) .{ 0, 0, 0 } else vec(r, 1);
        tr.frameCount = cast(c_int, pick(r, 1000));
        tr.numImages = image_count;
        for (&images, 0..) |*image, i| {
            image.* = std.mem.zeroes(c.image_t);
            image.texnum = cast(c_uint, i + 1);
            image.mipmap = @intFromBool(r.boolean());
            image.width = @as(c_int, 1) << @intCast(pick(r, 9));
            image.height = @as(c_int, 1) << @intCast(pick(r, 9));
            image.uploadWidth = image.width;
            image.uploadHeight = image.height;
            tr.images[i] = image;
        }
        tr.defaultImage = &images[0];
        tr.whiteImage = &images[1];
        for (&tr.scratchImage, 0..) |*s, i| s.* = &images[2 + i % 20];
        for (&u_shaders, &u_draws) |*s, *d| {
            s.* = std.mem.zeroes(c.shader_t);
            s.entityMergable = @intFromBool(chance(r, 3));
            s.timeOffset = num(r, 5);
            s.sort = @floatFromInt(1 + pick(r, 12));
            d.* = newDraw(r);
        }
        for (&entities) |*e| {
            e.* = std.mem.zeroes(c.trRefEntity_t);
            e.e.origin = vec(r, 900);
            e.e.shaderTime = num(r, 9);
            e.e.renderfx = if (chance(r, 3)) c.RF_DEPTHHACK else 0;
            if (chance(r, 60)) e.e.reType = c.RT_SPRITE;
            e.e.radius = num(r, 100);
            e.needDlights = @intFromBool(chance(r, 3));
        }
        for (&dlights) |*l| {
            l.* = std.mem.zeroes(c.dlight_t);
            l.origin = vec(r, 900);
        }
        for (&surfaces, 0..) |*s, i| s.* = cast(c_uint, i);
        var sort: c_uint = 0;
        for (&draw_surfs) |*s| {
            // often the same but for one thing
            switch (pick(r, 6)) {
                0 => sort = sort & ~@as(c_uint, 3) | r.int(u2),
                1 => sort = sort & ~@as(c_uint, 0xc) | @as(c_uint, r.int(u2)) << 2,
                2 => sort = sort & ~@as(c_uint, 0x70) | @as(c_uint, r.int(u3)) << 4,
                3, 4 => sort = sort & 0xff | cast(c_uint, if (chance(r, 3)) c.ENTITYNUM_WORLD else pick(r, entities.len)) << 8,
                else => {},
            }
            s.* = .{ .sort = sort, .surface = &surfaces[pick(r, 7)] };
        }
        const smp = chance(r, 3);
        if (smp) set(.smp, 1);

        for (0..1 + pick(r, 4)) |_| {
            u_flares = cast(c_int, if (chance(r, 3)) pick(r, 200) else 0);
            const buffer = if (chance(r, 3)) pick(r, 2) else 0;
            const start: [*]u8 = &backend.backEndData[buffer].*.commands.cmds;
            frame(r, start);
            if (smp and chance(r, 3)) {
                u_lists = .{ start, if (r.boolean()) start else null, null, null };
                u_wake();
                S.thread();
            } else S.execute(start);
            u_state();
            between(S, r);
        }
        S.stats();
        u_state();
    }

    fn frame(r: std.Random, start: [*]u8) void {
        var l: List = .{ .p = start };
        if (!chance(r, 9)) l.add(c.drawBufferCommand_t, .{ .commandId = c.RC_DRAW_BUFFER });
        for (0..pick(r, 12)) |_| switch (pick(r, 9)) {
            0, 1, 2 => {
                const shader = pick(r, shader_count);
                for (0..if (chance(r, 20)) 600 else 1 + pick(r, 8)) |_| l.pic(r, shader);
            },
            3, 4 => l.pic(r, pick(r, shader_count)),
            5 => {
                var cmd: c.setColorCommand_t = .{ .commandId = c.RC_SET_COLOR, .color = undefined };
                for (&cmd.color) |*x| x.* = if (chance(r, 6)) num(r, 1e11) else if (chance(r, 4)) num(r, 4) else r.float(f32);
                l.add(c.setColorCommand_t, cmd);
            },
            6, 7 => l.view(r),
            else => {
                if (r.boolean()) {
                    var cmd = std.mem.zeroes(c.screenshotCommand_t);
                    cmd.commandId = c.RC_SCREENSHOT;
                    cmd.width = r.int(c_int);
                    l.add(c.screenshotCommand_t, cmd);
                } else {
                    var cmd = std.mem.zeroes(c.videoFrameCommand_t);
                    cmd.commandId = c.RC_VIDEOFRAME;
                    cmd.width = r.int(c_int);
                    l.add(c.videoFrameCommand_t, cmd);
                }
            },
        };
        // a sync has no end of the frame
        if (!chance(r, 4)) l.add(c.swapBuffersCommand_t, .{ .commandId = c.RC_SWAP_BUFFERS });
        std.mem.writeInt(c_int, l.p[0..4], if (chance(r, 20)) 99 else c.RC_END_OF_LIST, .native);
    }

    /// What isn't in the list
    fn between(comptime S: type, r: std.Random) void {
        const size = [2]c_int{ @as(c_int, 1) << @intCast(pick(r, 9)), @as(c_int, 1) << @intCast(pick(r, 9)) };
        const client: c_int = cast(c_int, pick(r, 3));
        switch (pick(r, 7)) {
            0, 1 => {
                const cols = if (chance(r, 40)) ([_]c_int{ 0, -4, 3, std.math.minInt(c_int), std.math.maxInt(c_int), 1 << 30 })[pick(r, 6)] else size[0];
                const x = if (chance(r, 30)) std.math.maxInt(c_int) else cast(c_int, pick(r, 90));
                for (0..1 + pick(r, 3)) |_| S.raw(x, 7, cast(c_int, pick(r, 800)), 99, cols, size[1], &pixels, client, @intFromBool(r.boolean()));
            },
            2 => S.upload(1, 1, size[0], size[1], &pixels, client, @intFromBool(r.boolean())),
            3 => {
                const color = [4]f32{ num(r, 1), num(r, 1), num(r, 1), 1 };
                for (lines_xyz[0..10]) |*p| p.* = vec(r, 99) ++ [1]f32{0};
                S.lines(cast(c_int, if (chance(r, 9)) 990 + pick(r, 20) else pick(r, 9)), &lines_xyz, &color, newState(r));
            },
            4 => {
                const api = &rhi.rhi;
                const image = &images[pick(r, image_count)];
                const formats = [_]c_int{ 3, 4, c.GL_RGB, c.GL_RGB4, c.GL_RGB5, c.GL_RGB8, c.GL_RGB_S3TC, c.GL_RGB4_S3TC, c.GL_RGBA4, c.GL_RGBA8 };
                api.ImageLevel.?(image, cast(c_int, pick(r, 5)), formats[pick(r, formats.len)], 4, 8, &pixels);
                api.ImageFilter.?(image, c.GL_NEAREST, c.GL_LINEAR, cast(c_int, pick(r, 9)));
                api.ImageWrap.?(image, if (r.boolean()) c.GL_REPEAT else c.GL_CLAMP);
                api.ImageSetFilter.?(image, c.GL_LINEAR, c.GL_NEAREST);
                api.ReadPixels.?(1, 2, 3, 4, 3, &pixels);
                const sizes = [_]c_int{ 300, 200, 100 };
                const entity = cast(c_int, pick(r, 8));
                const found = api.ShadowOf.?(entity, 3, &sizes, cast(c_int, pick(r, 4)));
                testing.expectEqual(@intFromBool(entity & 2 != 0), found) catch unreachable; // (r_backend_ref.c)
                api.Clear.?(cast(c_int, ([_]usize{ 0, 1, c.GL_STENCIL_BUFFER_BIT, 0xffff })[pick(r, 4)]), &[4]f32{ 1, 2, 3, 4 });
                pixels[0] = 1;
            },
            5 => if (chance(r, 5)) rhi.rhi.DeleteAllImages.?(),
            else => {},
        }
    }

    fn zig(arg: ?*anyopaque) callconv(.c) void {
        run(Z, @ptrCast(@alignCast(arg)));
    }
    fn ref(arg: ?*anyopaque) callconv(.c) void {
        run(C, @ptrCast(@alignCast(arg)));
    }
};
var lines_xyz: [2100][4]f32 = @splat(@splat(1));

fn logged() []const u8 {
    var len: usize = 0;
    const p = u_log(&len);
    return p[0..len];
}

var last: std.ArrayList(u8) = .empty;

fn both(seed: u64) !void {
    var g: Game = .{ .seed = seed };
    const ref_failed = u_run(&Game.ref, &g);
    last.clearRetainingCapacity();
    try last.appendSlice(std.heap.c_allocator, logged());
    const failed = u_run(&Game.zig, &g);
    const mine = logged();
    if (ref_failed == failed and std.mem.eql(u8, last.items, mine)) return;
    var i: usize = 0;
    while (i < last.items.len and i < mine.len and last.items[i] == mine[i]) i += 1;
    const from = if (std.mem.findScalarLast(u8, mine[0..i], '\n')) |x| x + 1 else 0;
    std.debug.print("seed {d}, after:\n{s}\nC:\n{s}\nZig:\n{s}\n", .{ seed, mine[from -| 500..from], last.items[from..@min(from + 300, last.items.len)], mine[from..@min(from + 300, mine.len)] });
    return error.Different;
}

fn env(name: [*:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

test "the C structs are the renderer's" {
    var got: [8]usize = undefined;
    u_sizes(&got);
    const want = [8]usize{
        @sizeOf(c.trGlobals_t), @sizeOf(c.backEndState_t), @sizeOf(c.drawSurfsCommand_t), @sizeOf(c.stretchPicCommand_t),
        @sizeOf(c.gpuDraw_t),   @sizeOf(c.rhiDraw_t),      @sizeOf(c.rhiApi_t),           @sizeOf(c.shaderCommands_t),
    };
    try testing.expectEqual(want, got);
}

test "random frames" {
    const times = try std.fmt.parseInt(usize, env("R_BACKEND_FUZZ") orelse "4000", 10);
    const what = [_][]const u8{
        "end of frame", "overflow",   "clip 0x",       "depth range 0x0p+0 0x1.3", "draw blend 1", "alpha 3",      "stencil 3",
        "rotate",       "clear 7",    "clear 1 ",      "invalid blend",            "invalid env",  "power of 2",   "cinematic upload",
        "sub image",    "screenshot", "video",         "sleep, active",            "smpFrame 1",   "entity 2D or", "entity world or",
        "hyper 1",      "test 64",    "delete images", " 2000 verts",              "debug=",       "env 4",        "color 0 ",
        "\nsmooth ",    "\nbloom ",   "\nocclude ",    " soft 1\n",                "\nshadows 1 ", "\nsharpen ",   "\nshafts ",
        " reflect 1\n",
    };
    var seen: [what.len]usize = @splat(0);
    for (0..times) |seed| {
        try both(seed);
        for (&seen, what) |*n, s| n.* += std.mem.count(u8, logged(), s);
    }
    for (seen, what) |n, s| {
        if (env("R_BACKEND_FUZZ") != null) std.debug.print("{s}: {d}\n", .{ s, n });
        if (n == 0) {
            std.debug.print("never: {s}\n", .{s});
            return error.Missing;
        }
    }
}

/// A side, with a shader and nothing that gets in the way
fn ready(comptime S: type) List {
    for (std.enums.values(Cvar)) |v| set(v, 0);
    set(.gun_scale, 1);
    u_start(@intFromBool(S == C));
    u_flares = 0;
    c.glConfig.vidWidth = 800;
    c.glConfig.vidHeight = 600;
    tr.registered = c.qtrue;
    for (&images, 0..) |*image, i| {
        image.* = std.mem.zeroes(c.image_t);
        image.texnum = cast(c_uint, i + 1);
    }
    tr.defaultImage = &images[0];
    for (&tr.scratchImage) |*s| s.* = &images[2];
    for (&u_shaders, &u_draws) |*s, *d| {
        s.* = std.mem.zeroes(c.shader_t);
        d.* = std.mem.zeroes(c.rhiDraw_t);
    }
    for (&entities) |*e| e.* = std.mem.zeroes(c.trRefEntity_t);
    for (&surfaces, 0..) |*s, i| s.* = cast(c_uint, i);
    return .{ .p = &backend.backEndData[0].*.commands.cmds };
}

fn finish(comptime S: type, l: List) void {
    std.mem.writeInt(c_int, l.p[0..4], c.RC_END_OF_LIST, .native);
    S.execute(&backend.backEndData[0].*.commands.cmds);
}

test "a model's normals and light are passed on" {
    _ = ready(Z);
    var prng = std.Random.DefaultPrng.init(6);
    var d = newDraw(prng.random());
    d.texEnv1 = c.GL_MODULATE;
    d.stateBits = 0;
    rhi.rhi.Draw.?(&d);
    try testing.expect(std.mem.find(u8, logged(), " normals -1 light 1\n") != null);
    const normals = [4]f32{ 7, 0, 0, 0 };
    var light = std.mem.zeroes(c.gpuModelLight_t);
    var before: [80]u8 = undefined;
    var len: usize = 0;
    for ([_]f32{ 0, 5 }) |x| {
        light.dark[3] = x;
        d.normals = &normals;
        d.modelLight = &light;
        u_start(0);
        tr.defaultImage = &images[0];
        rhi.rhi.Draw.?(&d);
        const line = std.mem.sliceTo(logged()[std.mem.find(u8, logged(), " normals 7 light ").?..], '\n');
        try testing.expect(!std.mem.eql(u8, before[0..len], line));
        len = line.len;
        @memcpy(before[0..len], line);
    }
}

test "the map's vertexes are passed on, and draws from them" {
    _ = ready(Z);
    var prng = std.Random.DefaultPrng.init(7);
    var d = newDraw(prng.random());
    d.texEnv1 = c.GL_MODULATE;
    d.stateBits = 0;
    rhi.rhi.Draw.?(&d);
    try testing.expect(std.mem.find(u8, logged(), " stored") == null);
    d.stored = c.RHI_STORED_MAP;
    d.storedFirst = 1234;
    rhi.rhi.Draw.?(&d);
    try testing.expect(std.mem.find(u8, logged(), " stored from 1234 (1)\n") != null);
    const vertexes: [4 * 32]u8 = @splat(9);
    try testing.expect(rhi.rhi.StoreMap.?(4, &vertexes) != 0);
    try testing.expect(rhi.rhi.StoreMap.?(3, &vertexes) == 0);
    try testing.expect(rhi.rhi.StoreMap.?(0, null) != 0);
    try testing.expect(std.mem.find(u8, logged(), "store 4 ") != null);
    // and the same with models'
    try testing.expect(std.mem.find(u8, logged(), "stored from 1234 (2)") == null);
    d.stored = c.RHI_STORED_MODELS;
    rhi.rhi.Draw.?(&d);
    try testing.expect(std.mem.find(u8, logged(), "stored from 1234 (2)") != null);
    try testing.expect(rhi.rhi.StoreModels.?(4, &vertexes) != 0);
    try testing.expect(rhi.rhi.StoreModels.?(3, &vertexes) == 0);
    try testing.expect(std.mem.find(u8, logged(), "store models 4 ") != null);
}

test "what is prepared is what is drawn and cleared with" {
    _ = ready(Z);
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    const Lines = struct {
        fn start(mirror: bool) void {
            u_start(0);
            tr.defaultImage = &images[0];
            c.backEnd.viewParms.isMirror = @intFromBool(mirror);
        }
        /// the last line that starts like this
        fn last(what: []const u8) []const u8 {
            const log = logged();
            const at = std.mem.findLast(u8, log, what).?;
            return log[at..][0..std.mem.findScalar(u8, log[at..], '\n').?];
        }
    };
    var kept: [300]u8 = undefined;
    for (0..2000) |_| {
        var d = newDraw(r);
        d.texEnv1 = c.GL_MODULATE;
        d.stateBits = src_blends[pick(r, src_blends.len)] | dst_blends[pick(r, dst_blends.len)] | (d.stateBits & ~@as(c_ulong, 0xff));
        if (chance(r, 3)) d.stateBits &= ~@as(c_ulong, 0xff);
        const mirror = r.boolean();
        Lines.start(mirror);
        rhi.rhi.Draw.?(&d);
        const drawn = Lines.last("state ");
        @memcpy(kept[0..drawn.len], drawn);
        const n = drawn.len;
        Lines.start(mirror);
        rhi.rhi.Prepare.?(&d);
        try testing.expectEqualStrings(kept[0..n], Lines.last("state "));

        const bits: c_int = cast(c_int, r.int(u16));
        Lines.start(false);
        rhi.rhi.Clear.?(bits, &[4]f32{ 0, 0, 0, 0 });
        const cleared = std.mem.find(u8, logged(), "clear ") != null;
        const what = if (cleared) try std.fmt.parseInt(c_int, std.mem.sliceTo(Lines.last("clear ")["clear ".len..], ' '), 10) else 0;
        Lines.start(false);
        rhi.rhi.PrepareClear.?(bits);
        const prepared = std.mem.find(u8, logged(), "clear state ") != null;
        try testing.expectEqual(cleared, prepared);
        if (prepared) try testing.expectEqual(what, try std.fmt.parseInt(c_int, Lines.last("clear state ")["clear state ".len..], 10));
    }
}

test "a 2D picture has nothing of the view before it" {
    inline for (.{ C, Z }) |S| {
        var prng = std.Random.DefaultPrng.init(1);
        const r = prng.random();
        var l = ready(S);
        // shader 3, fog 2, entity 5; then a picture with the same shader
        draw_surfs[0] = .{ .sort = 5 << 8 | 3 << 4 | 2 << 2, .surface = &surfaces[2] };
        l.view(r);
        const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
        cmd.drawSurfs = &draw_surfs;
        cmd.numDrawSurfs = 1;
        l.pic(r, 3);
        l.add(c.swapBuffersCommand_t, .{ .commandId = c.RC_SWAP_BUFFERS });
        finish(S, l);
        try testing.expect(std.mem.find(u8, logged(), "\nend 3 fog 2") != null);
        const end = std.mem.findLast(u8, logged(), "\nend 3 ").? + 1;
        const text = logged()[end..];
        try testing.expect(std.mem.startsWith(u8, text, "end 3 fog 0 "));
        try testing.expect(std.mem.find(u8, text[0..std.mem.findScalar(u8, text, '\n').?], "entity 2D ") != null);
        try testing.expect(std.mem.find(u8, text, ": 4 verts") != null);
    }
}

test "arcs share a batch with pictures, each with its own points" {
    const arcs = @import("arc.zig");
    var prng = std.Random.DefaultPrng.init(1);
    var l = ready(Z);
    l.pic(prng.random(), 3);
    const pair = [_]arcs.Arc{
        .{ .center = .{ 400, 300 }, .toward = .{ 1, 0 }, .half = 0.4, .inner = 60, .outer = 70 },
        .{ .center = .{ 200, 100 }, .toward = .{ 0, 1 }, .half = 0.1, .inner = 90, .outer = 95 },
    };
    for (pair) |arc| l.add(c.arcCommand_t, .{
        .commandId = c.RC_ARC,
        .shader = &u_shaders[3],
        .center = arc.center,
        .toward = arc.toward,
        .half = arc.half,
        .inner = arc.inner,
        .outer = arc.outer,
    });
    finish(Z, l);
    const tess = &c.tess;
    var first: usize = 4;
    var index: usize = 6;
    for (pair) |arc| {
        for (0..arcs.columns(arc)) |column| for (0..arcs.rings) |ring|
            try testing.expectEqual(arcs.point(arc, column, ring).at, tess.xyz[first + column * arcs.rings + ring][0..2].*);
        for (0..arcs.columns(arc) - 1) |column| for (0..arcs.rings - 1) |ring| for (arcs.corners(column, ring)) |corner| {
            try testing.expectEqual(first + corner, tess.indexes[index]);
            index += 1;
        };
        first += arcs.columns(arc) * arcs.rings;
    }
    try testing.expectEqual(cast(c_int, first), tess.numVertexes);
    try testing.expectEqual(cast(c_int, index), tess.numIndexes);
}

test "a glow shares a batch with pictures, with its own points" {
    const glow = @import("glow.zig");
    var prng = std.Random.DefaultPrng.init(1);
    var l = ready(Z);
    l.pic(prng.random(), 3);
    const toward = [2]f32{ -1, 0 };
    for (0..2) |_| l.add(c.glowCommand_t, .{ .commandId = c.RC_GLOW, .shader = &u_shaders[3], .toward = toward });
    finish(Z, l);
    const tess = &c.tess;
    const size = [2]f32{ cast(f32, c.glConfig.vidWidth), cast(f32, c.glConfig.vidHeight) };
    var index: usize = 6;
    for (0..2) |i| {
        const first = 4 + i * glow.most_points;
        for (0..glow.columns) |column| for (0..glow.rings) |ring|
            try testing.expectEqual(glow.point(toward, size, column, ring).at, tess.xyz[first + column * glow.rings + ring][0..2].*);
        for (0..glow.columns - 1) |column| if (glow.seen(toward, column)) for (0..glow.rings - 1) |ring| for (glow.corners(column, ring)) |corner| {
            try testing.expectEqual(first + corner, tess.indexes[index]);
            index += 1;
        };
    }
    try testing.expectEqual(@as(c_int, 4 + 2 * glow.most_points), tess.numVertexes);
    try testing.expectEqual(cast(c_int, index), tess.numIndexes);
    try testing.expect(index < 6 + 2 * glow.most_indexes);
}

test "an arrow shares a batch with pictures, with its own points" {
    const arrow = @import("arrow.zig");
    var prng = std.Random.DefaultPrng.init(1);
    var l = ready(Z);
    l.pic(prng.random(), 3);
    const sides = [_][2]f32{ .{ -1, 0 }, .{ 0.6, 0.8 } };
    for (sides) |toward| l.add(c.arrowCommand_t, .{ .commandId = c.RC_ARROW, .shader = &u_shaders[3], .toward = toward });
    finish(Z, l);
    const tess = &c.tess;
    const size = [2]f32{ cast(f32, c.glConfig.vidWidth), cast(f32, c.glConfig.vidHeight) };
    for (sides, 0..) |toward, i| {
        const first = 4 + i * arrow.most_points;
        for (arrow.points(toward, size), first..) |point, n| try testing.expectEqual(point.at, tess.xyz[n][0..2].*);
        for (arrow.corners, 6 + i * arrow.corners.len..) |corner, n| try testing.expectEqual(first + corner, tess.indexes[n]);
    }
    try testing.expectEqual(@as(c_int, 4 + 2 * arrow.most_points), tess.numVertexes);
    try testing.expectEqual(@as(c_int, 6 + 2 * arrow.corners.len), tess.numIndexes);
}

test "a view is smoothed once, before the 2D pictures above it" {
    inline for (.{ C, Z }) |S| for ([_]struct { flags: c_int, pics: bool, on: f32, times: usize }{
        .{ .flags = 0, .pics = true, .on = 1, .times = 1 },
        .{ .flags = 0, .pics = true, .on = 2, .times = 1 },
        .{ .flags = 0, .pics = false, .on = 2, .times = 1 }, // at the end of the frame
        .{ .flags = 0, .pics = true, .on = 0, .times = 0 },
        .{ .flags = c.RDF_NOWORLDMODEL, .pics = true, .on = 1, .times = 0 }, // a model in a menu
    }) |t| {
        var prng = std.Random.DefaultPrng.init(1);
        const r = prng.random();
        var l = ready(S);
        set(.edge_aa, t.on);
        set(.bloom, t.on / 2);
        set(.bloom_threshold, 0.25);
        l.pic(r, 1);
        l.view(r);
        const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
        cmd.numDrawSurfs = 0;
        cmd.refdef.rdflags = t.flags;
        cmd.viewParms.viewportX = 3;
        cmd.viewParms.viewportY = 4;
        cmd.viewParms.viewportWidth = 500;
        cmd.viewParms.viewportHeight = 400;
        if (t.pics) for (0..2) |_| {
            l.pic(r, 3);
            l.pic(r, 4);
        };
        l.add(c.swapBuffersCommand_t, .{ .commandId = c.RC_SWAP_BUFFERS });
        finish(S, l);
        try testing.expectEqual(t.times, std.mem.count(u8, logged(), "\nsmooth "));
        try testing.expectEqual(t.times, std.mem.count(u8, logged(), "\nbloom "));
        if (t.times == 0) continue;
        const at = std.mem.find(u8, logged(), if (t.on == 2) "\nsmooth 2 3 4 500 400\n" else "\nsmooth 1 3 4 500 400\n") orelse return error.Missing;
        // the glow is that of the smoothed view, right after it
        try testing.expect(std.mem.startsWith(u8, logged()[at + "\nsmooth 1 3 4 500 400\n".len ..], if (t.on == 2) "bloom 3 4 500 400 1 0.25\n" else "bloom 3 4 500 400 0.5 0.25\n"));
        try testing.expect(std.mem.findLast(u8, logged()[0..at], "\nend 1 ") != null); // what was before the view
        if (t.pics) try testing.expect(at < std.mem.find(u8, logged(), "\nend 3 ").?);
        try testing.expect(at < std.mem.find(u8, logged(), "\nend of frame").?);
    };
}

test "a view is smoothed, then sharpened, then glows, before what is above it" {
    inline for (.{ C, Z }) |S| for ([_]struct { on: f32, edge: f32 = 1, bloom: f32 = 0.5, flags: c_int = 0, says: []const u8 }{
        .{ .on = 0.5, .says = "\nsmooth 1 3 4 500 400\nsharpen 3 4 500 400 0.5\nbloom 3 4 500 400 0.5 0.25\n" },
        .{ .on = 1, .edge = 0, .bloom = 0, .says = "\nsharpen 3 4 500 400 1\n" },
        .{ .on = 0, .says = "\nsmooth 1 3 4 500 400\nbloom 3 4 500 400 0.5 0.25\n" },
        .{ .on = -1, .says = "\nsmooth 1 3 4 500 400\nbloom 3 4 500 400 0.5 0.25\n" },
        .{ .on = std.math.nan(f32), .says = "\nsmooth 1 3 4 500 400\nbloom 3 4 500 400 0.5 0.25\n" },
        .{ .on = 1, .flags = c.RDF_NOWORLDMODEL, .says = "" }, // a model in a menu
    }) |t| {
        var prng = std.Random.DefaultPrng.init(1);
        const r = prng.random();
        var l = ready(S);
        set(.sharpen, t.on);
        set(.edge_aa, t.edge);
        set(.bloom, t.bloom);
        set(.bloom_threshold, 0.25);
        l.view(r);
        const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
        cmd.numDrawSurfs = 0;
        cmd.refdef.rdflags = t.flags;
        cmd.viewParms.viewportX = 3;
        cmd.viewParms.viewportY = 4;
        cmd.viewParms.viewportWidth = 500;
        cmd.viewParms.viewportHeight = 400;
        l.add(c.swapBuffersCommand_t, .{ .commandId = c.RC_SWAP_BUFFERS });
        finish(S, l);
        const at = std.mem.find(u8, logged(), t.says) orelse return error.Missing;
        try testing.expect(at < std.mem.find(u8, logged(), "\nend of frame").?);
        const sharp = 0 < t.on and t.flags == 0;
        try testing.expectEqual(@as(usize, @intFromBool(sharp)), std.mem.count(u8, logged(), "\nsharpen "));
    };
}

extern fn s_draws_small(on: c_int) void;

test "a view drawn small is enlarged once it is smoothed and glows, then sharpened" {
    s_draws_small(1);
    defer s_draws_small(0);
    const Case = struct { next: enum { nothing, picture, model, same, other }, says: []const u8 };
    for ([_]Case{
        .{ .next = .nothing, .says = "smooth 1 3 4 500 400|bloom 3 4 500 400 0.5 0.25|enlarge 3 4 500 400|sharpen 3 4 500 400 0.5|" },
        .{ .next = .picture, .says = "smooth 1 3 4 500 400|bloom 3 4 500 400 0.5 0.25|enlarge 3 4 500 400|sharpen 3 4 500 400 0.5|" },
        // before a model in the HUD
        .{ .next = .model, .says = "smooth 1 3 4 500 400|bloom 3 4 500 400 0.5 0.25|enlarge 3 4 500 400|sharpen 3 4 500 400 0.5|" },
        // the first was what a portal shows
        .{ .next = .same, .says = "small|smooth 1 3 4 500 400|bloom 3 4 500 400 0.5 0.25|enlarge 3 4 500 400|sharpen 3 4 500 400 0.5|" },
        // two pictures of the world
        .{ .next = .other, .says = "smooth 1 3 4 500 400|bloom 3 4 500 400 0.5 0.25|enlarge 3 4 500 400|sharpen 3 4 500 400 0.5|" ++
            "small|smooth 1 9 4 500 400|bloom 9 4 500 400 0.5 0.25|enlarge 9 4 500 400|sharpen 9 4 500 400 0.5|" },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{@tagName(t.next)});
        var prng = std.Random.DefaultPrng.init(1);
        const r = prng.random();
        var l = ready(Z);
        set(.sharpen, 0.5);
        set(.edge_aa, 1);
        set(.bloom, 0.5);
        set(.bloom_threshold, 0.25);
        for (0..2) |i| {
            if (i == 1 and (t.next == .nothing or t.next == .picture)) break;
            l.view(r);
            const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
            cmd.numDrawSurfs = 0;
            cmd.refdef.rdflags = if (i == 1 and t.next == .model) c.RDF_NOWORLDMODEL else 0;
            cmd.viewParms.viewportX = if (i == 1 and t.next == .other) 9 else 3;
            cmd.viewParms.viewportY = 4;
            cmd.viewParms.viewportWidth = 500;
            cmd.viewParms.viewportHeight = 400;
        }
        if (t.next == .picture) l.pic(r, 3);
        l.add(c.swapBuffersCommand_t, .{ .commandId = c.RC_SWAP_BUFFERS });
        finish(Z, l);

        // what was asked for of these, in order
        var said: std.ArrayList(u8) = .empty;
        defer said.deinit(testing.allocator);
        var lines = std.mem.splitScalar(u8, logged(), '\n');
        while (lines.next()) |line| for ([_][]const u8{ "small", "smooth ", "bloom ", "enlarge ", "sharpen " }) |what| {
            if (!std.mem.startsWith(u8, line, what)) continue;
            try said.appendSlice(testing.allocator, line);
            try said.append(testing.allocator, '|');
        };
        try testing.expect(std.mem.startsWith(u8, said.items, "small|"));
        try testing.expectEqualStrings(t.says, said.items["small|".len..]);
        // the viewport is that of the small targets
        try testing.expect(std.mem.find(u8, logged(), "\nsmall\n").? < std.mem.find(u8, logged(), "\nviewport 3 4 500 400").?);
    }
}

/// A surface of the shader that makes test/r_backend_ref.c say there is a sky
fn skySurface(cmd: *align(1) c.drawSurfsCommand_t) void {
    draw_surfs[0] = .{ .sort = cast(c_uint, c.ENTITYNUM_WORLD) << 8 | 3 << 4, .surface = &surfaces[2] };
    cmd.drawSurfs = &draw_surfs;
    cmd.numDrawSurfs = 1;
}

test "light past what hides the sun: from a sun, ahead, and sky that was drawn; else the last goes" {
    inline for (.{ C, Z }) |S| for ([_]struct { on: f32 = 1, to: [3]f32 = .{ 0.6, -0.64, 0.48 }, sky: bool = true, flags: c_int = 0, then: bool = false, says: ?[]const u8 = null }{
        .{ .says = "\nshafts 3 4 500 400 sun 0.64 0.48 0.6 slope 2 0.5 strength 1\n" },
        .{ .on = 0.5, .then = true, .says = "\nshafts 3 4 500 400 sun 0.64 0.48 0.6 slope 2 0.5 strength 0.5\n" }, // a model in the HUD follows
        .{ .on = 0 },
        .{ .on = std.math.nan(f32) },
        .{ .to = .{ 0, 0, 0 }, .says = "\nshafts 3 4 500 400 sun 0 0 0 slope 2 0.5 strength 1\n" }, // the sky has none
        .{ .to = .{ -0.6, -0.64, 0.48 }, .says = "\nshafts 3 4 500 400 sun 0 0 0 slope 2 0.5 strength 1\n" }, // behind
        .{ .sky = false, .says = "\nshafts 3 4 500 400 sun 0 0 0 slope 2 0.5 strength 1\n" },
        .{ .flags = c.RDF_NOWORLDMODEL },
        .{ .flags = c.RDF_HYPERSPACE },
    }) |t| {
        var prng = std.Random.DefaultPrng.init(1);
        const r = prng.random();
        var l = ready(S);
        set(.sun_shafts, t.on);
        tr.sunSeen = t.to;
        for (0..if (t.then) @as(usize, 2) else 1) |i| {
            l.view(r);
            const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
            const view = &cmd.viewParms;
            cmd.refdef.rdflags = if (i == 1) c.RDF_NOWORLDMODEL else t.flags;
            view.viewportX = 3;
            view.viewportY = 4;
            view.viewportWidth = 500;
            view.viewportHeight = 400;
            view.@"or".axis = if (i == 1) .{ .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 1, 0, 0 } } else .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
            view.@"or".origin = .{ cast(f32, i), 2, 3 };
            cmd.refdef.time = if (i == 1) 999 else 1234;
            view.projectionMatrix[0] = 0.5;
            view.projectionMatrix[5] = 2;
            cmd.numDrawSurfs = 0;
            if (i == 0 and t.sky) skySurface(cmd);
        }
        l.add(c.swapBuffersCommand_t, .{ .commandId = c.RC_SWAP_BUFFERS });
        finish(S, l);
        if (t.says) |says| {
            const at = std.mem.find(u8, logged(), says) orelse return error.Missing;
            try testing.expect(at < std.mem.find(u8, logged(), "\nend of frame").?);
            try testing.expect(std.mem.startsWith(u8, logged()[at + says.len ..], " camera "));
            const line = logged()[at + says.len ..];
            try testing.expect(std.mem.endsWith(u8, line[0..std.mem.findScalar(u8, line, '\n').?], " 1234"));
        } else try testing.expect(std.mem.find(u8, logged(), "\nshafts ") == null);
    };
}

test "a view gets darker where it meets after its opaque surfaces, before the others" {
    inline for (.{ C, Z }) |S| for ([_]struct { sorts: []const u8, flags: c_int = 0, on: f32 = 1, after: ?usize }{
        .{ .sorts = &.{ c.SS_OPAQUE, c.SS_SEE_THROUGH, c.SS_BANNER, c.SS_BLEND0 }, .after = 2 },
        .{ .sorts = &.{ c.SS_OPAQUE, c.SS_OPAQUE }, .after = 2 },
        .{ .sorts = &.{ c.SS_BLEND0, c.SS_BLEND1 }, .after = 0 },
        .{ .sorts = &.{}, .after = 0 },
        .{ .sorts = &.{ c.SS_OPAQUE, c.SS_BLEND0 }, .on = 0, .after = null },
        .{ .sorts = &.{ c.SS_OPAQUE, c.SS_BLEND0 }, .flags = c.RDF_NOWORLDMODEL, .after = null },
        .{ .sorts = &.{ c.SS_OPAQUE, c.SS_BLEND0 }, .flags = c.RDF_HYPERSPACE, .after = null },
    }) |t| {
        var prng = std.Random.DefaultPrng.init(1);
        const r = prng.random();
        var l = ready(S);
        set(.ssao, t.on);
        set(.ssao_radius, 40);
        l.view(r);
        const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
        for (t.sorts, 0..) |sort, i| {
            u_shaders[i].sort = @floatFromInt(sort);
            draw_surfs[i] = .{ .sort = cast(c_uint, c.ENTITYNUM_WORLD) << 8 | cast(c_uint, i) << 4, .surface = &surfaces[2] };
        }
        cmd.drawSurfs = &draw_surfs;
        cmd.numDrawSurfs = cast(c_int, t.sorts.len);
        cmd.refdef.rdflags = t.flags;
        cmd.viewParms.viewportX = 3;
        cmd.viewParms.viewportY = 4;
        cmd.viewParms.viewportWidth = 500;
        cmd.viewParms.viewportHeight = 400;
        l.add(c.swapBuffersCommand_t, .{ .commandId = c.RC_SWAP_BUFFERS });
        finish(S, l);
        const after = t.after orelse {
            try testing.expectEqual(0, std.mem.count(u8, logged(), "occlude "));
            continue;
        };
        try testing.expectEqual(1, std.mem.count(u8, logged(), "\nocclude 3 4 500 400 1 40 soft 0\n"));
        const at = std.mem.find(u8, logged(), "\nocclude ").?;
        try testing.expectEqual(after, std.mem.count(u8, logged()[0..at], ": 3 verts "));
        try testing.expectEqual(t.sorts.len - after, std.mem.count(u8, logged()[at..], ": 3 verts "));
    };
}

test "the map's depth is there before smoke, if there may be some" {
    inline for (.{ C, Z }) |S| for ([_]struct { on: f32 = 1, ssao: f32 = 0, type: c_uint = c.RT_SPRITE, radius: f32 = 33, fx: c_int = 0, flags: c_int = 0, sort: c_int = c.SS_BLEND0, says: ?[]const u8 }{
        .{ .says = "\nocclude 3 4 500 400 0 40 soft 1\n" },
        .{ .ssao = 0.5, .says = "\nocclude 3 4 500 400 0.5 40 soft 1\n" },
        .{ .on = 0, .ssao = 0.5, .says = "\nocclude 3 4 500 400 0.5 40 soft 0\n" },
        .{ .type = c.RT_MODEL, .ssao = 0.5, .says = "\nocclude 3 4 500 400 0.5 40 soft 0\n" },
        .{ .on = 0, .says = null },
        .{ .on = -1, .says = null },
        .{ .type = c.RT_MODEL, .says = null },
        .{ .radius = 32, .says = null }, // the puff where a bullet hits
        .{ .radius = std.math.nan(f32), .says = null },
        .{ .fx = c.RF_FIRST_PERSON, .says = null }, // blood on the eyes
        .{ .fx = c.RF_DEPTHHACK, .says = null },
        .{ .flags = c.RDF_NOWORLDMODEL, .says = null },
        .{ .flags = c.RDF_HYPERSPACE, .says = null },
        .{ .sort = c.SS_OPAQUE, .says = null }, // nothing to be seen through
        .{ .sort = c.SS_OPAQUE, .ssao = 0.5, .says = "\nocclude 3 4 500 400 0.5 40 soft 0\n" },
    }) |t| {
        var prng = std.Random.DefaultPrng.init(1);
        const r = prng.random();
        var l = ready(S);
        set(.soft_smoke, t.on);
        set(.ssao, t.ssao);
        set(.ssao_radius, 40);
        l.view(r);
        const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
        u_shaders[0].sort = c.SS_OPAQUE;
        u_shaders[1].sort = @floatFromInt(t.sort);
        entities[1].e.reType = t.type;
        entities[1].e.radius = t.radius;
        entities[1].e.renderfx = t.fx;
        draw_surfs[0] = .{ .sort = cast(c_uint, c.ENTITYNUM_WORLD) << 8, .surface = &surfaces[2] };
        draw_surfs[1] = .{ .sort = 1 << 8 | 1 << 4, .surface = &surfaces[2] };
        cmd.drawSurfs = &draw_surfs;
        cmd.numDrawSurfs = 2;
        cmd.refdef.entities = &entities;
        cmd.refdef.num_entities = 2;
        cmd.refdef.rdflags = t.flags;
        cmd.viewParms.viewportX = 3;
        cmd.viewParms.viewportY = 4;
        cmd.viewParms.viewportWidth = 500;
        cmd.viewParms.viewportHeight = 400;
        finish(S, l);
        const says = t.says orelse {
            try testing.expectEqual(0, std.mem.count(u8, logged(), "\nocclude "));
            continue;
        };
        try testing.expectEqual(1, std.mem.count(u8, logged(), "\nocclude "));
        const place = std.mem.find(u8, logged(), says) orelse return error.Missing;
        const drawn_before: usize = if (t.sort == c.SS_OPAQUE) 2 else 1;
        try testing.expectEqual(drawn_before, std.mem.count(u8, logged()[0..place], ": 3 verts "));
    };
}

test "shiny surfaces reflect once the opaque ones are there" {
    inline for (.{ C, Z }) |S| for ([_]struct { on: f32 = 1, ssao: f32 = 0, portal: bool = false, flags: c_int = 0, blend: bool = true, says: ?[]const u8 }{
        .{ .says = "\nocclude 3 4 500 400 0 40 soft 0\n reflect 1\n" },
        .{ .on = 0.5, .blend = false, .says = "\nocclude 3 4 500 400 0 40 soft 0\n reflect 0.5\n" },
        .{ .ssao = 0.5, .says = "\nocclude 3 4 500 400 0.5 40 soft 0\n reflect 1\n" },
        .{ .on = 0, .ssao = 0.5, .says = "\nocclude 3 4 500 400 0.5 40 soft 0\n reflect 0\n" },
        .{ .portal = true, .ssao = 0.5, .says = "\nocclude 3 4 500 400 0.5 40 soft 0\n reflect 0\n" },
        .{ .on = 0, .says = null },
        .{ .on = -1, .says = null },
        .{ .on = std.math.nan(f32), .says = null },
        .{ .portal = true, .says = null },
        .{ .flags = c.RDF_NOWORLDMODEL, .says = null },
        .{ .flags = c.RDF_HYPERSPACE, .says = null },
    }) |t| {
        var prng = std.Random.DefaultPrng.init(1);
        const r = prng.random();
        var l = ready(S);
        set(.shine, t.on);
        set(.ssao, t.ssao);
        set(.ssao_radius, 40);
        l.view(r);
        const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
        for (0..3) |i| {
            u_shaders[i].sort = if (t.blend and i == 2) c.SS_BLEND0 else c.SS_OPAQUE;
            draw_surfs[i] = .{ .sort = cast(c_uint, c.ENTITYNUM_WORLD) << 8 | cast(c_uint, i) << 4, .surface = &surfaces[2] };
        }
        cmd.drawSurfs = &draw_surfs;
        cmd.numDrawSurfs = 3;
        cmd.refdef.rdflags = t.flags;
        cmd.viewParms.isPortal = @intFromBool(t.portal);
        cmd.viewParms.viewportX = 3;
        cmd.viewParms.viewportY = 4;
        cmd.viewParms.viewportWidth = 500;
        cmd.viewParms.viewportHeight = 400;
        finish(S, l);
        const says = t.says orelse {
            try testing.expectEqual(0, std.mem.count(u8, logged(), "\nocclude "));
            continue;
        };
        try testing.expectEqual(1, std.mem.count(u8, logged(), "\nocclude "));
        const at = std.mem.find(u8, logged(), says) orelse return error.Missing;
        try testing.expectEqual(@as(usize, if (t.blend) 2 else 3), std.mem.count(u8, logged()[0..at], ": 3 verts "));
    };
}

test "players' shadows come after the opaque surfaces, before they are put on them" {
    inline for (.{ C, Z }) |S| for ([_]struct { on: f32 = 1, ssao: f32 = 0, portal: bool = false, flags: c_int = 0, blend: bool = true, says: ?[]const u8 }{
        .{ .says = "\nocclude 3 4 500 400 0 40 soft 0\n" },
        .{ .blend = false, .says = "\nocclude 3 4 500 400 0 40 soft 0\n" },
        .{ .ssao = 0.5, .says = "\nocclude 3 4 500 400 0.5 40 soft 0\n" },
        .{ .on = 0, .says = null },
        .{ .on = -1, .says = null },
        .{ .on = std.math.nan(f32), .says = null },
        .{ .portal = true, .says = null },
        .{ .flags = c.RDF_NOWORLDMODEL, .says = null },
        .{ .flags = c.RDF_HYPERSPACE, .says = null },
    }) |t| {
        var prng = std.Random.DefaultPrng.init(1);
        const r = prng.random();
        var l = ready(S);
        set(.player_shadows, t.on);
        set(.ssao, t.ssao);
        set(.ssao_radius, 40);
        l.view(r);
        const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
        for (0..3) |i| {
            u_shaders[i].sort = if (t.blend and i == 2) c.SS_BLEND0 else c.SS_OPAQUE;
            draw_surfs[i] = .{ .sort = cast(c_uint, c.ENTITYNUM_WORLD) << 8 | cast(c_uint, i) << 4, .surface = &surfaces[2] };
        }
        cmd.drawSurfs = &draw_surfs;
        cmd.numDrawSurfs = 3;
        cmd.refdef.rdflags = t.flags;
        cmd.viewParms.isPortal = @intFromBool(t.portal);
        cmd.viewParms.viewportX = 3;
        cmd.viewParms.viewportY = 4;
        cmd.viewParms.viewportWidth = 500;
        cmd.viewParms.viewportHeight = 400;
        finish(S, l);
        const says = t.says orelse {
            try testing.expectEqual(0, std.mem.count(u8, logged(), "\nplayer shadows\n"));
            continue;
        };
        try testing.expectEqual(1, std.mem.count(u8, logged(), "\nplayer shadows\n"));
        const at = std.mem.find(u8, logged(), "\nplayer shadows\n").?;
        try testing.expectEqual(@as(usize, if (t.blend) 2 else 3), std.mem.count(u8, logged()[0..at], ": 3 verts "));
        const then = std.mem.find(u8, logged(), says) orelse return error.Missing;
        try testing.expect(at < then);
        try testing.expectEqual(0, std.mem.count(u8, logged()[at..then], ": 3 verts "));
    };
}

test "the player's weapon is smaller, and nothing else" {
    const smaller = "\nprojection ";
    inline for (.{ C, Z }) |S| for ([_]struct { scale: f32, flags: c_int = 0, as: f32 }{
        .{ .scale = 1, .as = 1 },
        .{ .scale = 0.5, .as = 0.5 },
        .{ .scale = 0, .as = 0.3 },
        .{ .scale = 9, .as = 1 },
        .{ .scale = std.math.nan(f32), .as = 0.3 },
        .{ .scale = 0.5, .flags = c.RDF_NOWORLDMODEL, .as = 1 }, // a model in a menu
    }) |t| for ([_]bool{ false, true }) |at_end| {
        var prng = std.Random.DefaultPrng.init(1);
        const r = prng.random();
        var l = ready(S);
        set(.gun_scale, t.scale);
        l.view(r);
        const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
        // smoke in one batch: of the world, of the weapon, of the world
        u_shaders[0].entityMergable = c.qtrue;
        entities[1].e.renderfx = c.RF_DEPTHHACK;
        for ([_]c_uint{ 0, 1, 2 }, 0..) |entity, i| draw_surfs[i] = .{ .sort = entity << 8, .surface = &surfaces[2] };
        cmd.drawSurfs = &draw_surfs;
        cmd.numDrawSurfs = if (at_end) 2 else 3;
        cmd.refdef.entities = &entities;
        cmd.refdef.num_entities = 3;
        cmd.refdef.rdflags = t.flags;
        cmd.viewParms.projectionMatrix = .{ 2, 0, 0, 0, 0, 3, 0, 0, 0.5, 0.25, -1, -1, 0, 0, -8, 0 };
        finish(S, l);
        const changes: usize = if (t.as == 1) 0 else 2;
        try testing.expectEqual(1 + changes, std.mem.count(u8, logged(), smaller));
        // it is put back for what follows
        const m = cmd.viewParms.projectionMatrix;
        try testing.expectEqualSlices(f32, &m, &u_projection);
        if (changes == 0) continue;
        // each has a batch of its own, between the changes
        var parts = std.mem.splitSequence(u8, logged(), smaller);
        _ = parts.next();
        for ([_]usize{ 1, 1, if (at_end) 0 else 1 }) |n| try testing.expectEqual(n, std.mem.count(u8, parts.next().?, ": 3 verts "));
    };
}

test "the player's weapon shrinks towards the middle of the lower edge" {
    inline for (.{ C, Z }) |S| {
        var prng = std.Random.DefaultPrng.init(1);
        const r = prng.random();
        var l = ready(S);
        set(.gun_scale, 0.5);
        l.view(r);
        const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
        entities[1].e.renderfx = c.RF_DEPTHHACK;
        draw_surfs[0] = .{ .sort = 1 << 8, .surface = &surfaces[2] };
        cmd.drawSurfs = &draw_surfs;
        cmd.numDrawSurfs = 1;
        cmd.refdef.entities = &entities;
        cmd.refdef.num_entities = 2;
        cmd.refdef.rdflags = 0;
        const m = [16]f32{ 2, 0, 0, 0, 0, 3, 0, 0, 0.5, 0.25, -1, -1, 0, 0, -8, 0 };
        cmd.viewParms.projectionMatrix = m;
        u_scaled = std.mem.zeroes([16]f32);
        finish(S, l);
        for ([_][3]f32{ .{ 0, 0, -10 }, .{ 4, -3, -10 }, .{ -7, 5, -20 } }) |p| {
            const from = clip(&m, p);
            const to = clip(&u_scaled, p);
            try testing.expectApproxEqAbs(from[0] * 0.5, to[0], 1e-6);
            try testing.expectApproxEqAbs(-1 + (from[1] + 1) * 0.5, to[1], 1e-6);
            try testing.expectEqual(from[2], to[2]);
        }
    }
}

/// Where a projection puts a point, in the window
fn clip(m: *const [16]f32, p: [3]f32) [3]f32 {
    var out: [4]f32 = undefined;
    for (&out, 0..) |*o, i| o.* = m[i] * p[0] + m[4 + i] * p[1] + m[8 + i] * p[2] + m[12 + i];
    return .{ out[0] / out[3], out[1] / out[3], out[2] / out[3] };
}

test "pictures before a cinematic are under it" {
    inline for (.{ C, Z }) |S| {
        var prng = std.Random.DefaultPrng.init(1);
        var l = ready(S);
        l.pic(prng.random(), 1);
        finish(S, l); // what R_SyncRenderThread does
        S.raw(0, 0, 800, 600, 256, 256, &pixels, 0, 1);
        const pic = std.mem.find(u8, logged(), "\nend 1 ") orelse return error.Missing;
        const video = std.mem.find(u8, logged(), " texture 3 ") orelse return error.Missing;
        try testing.expect(pic < video);
    }
}

fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return cast(u64, t.sec) * 1_000_000_000 + cast(u64, t.nsec);
}

test "speed" {
    if (env("R_BACKEND_BENCH") == null) return error.SkipZigTest;
    u_quiet(1);
    defer u_quiet(0);
    const Kind = enum { pictures, surfaces, draws };
    for (std.enums.values(Kind)) |kind| {
        var best: [2]u64 = @splat(std.math.maxInt(u64));
        const n = 1000;
        for (0..200) |_| inline for (.{ C, Z }, 0..) |S, k| {
            var prng = std.Random.DefaultPrng.init(1);
            const r = prng.random();
            var l = ready(S);
            switch (kind) {
                .pictures => for (0..n) |_| l.pic(r, 1),
                .surfaces => {
                    for (&draw_surfs, 0..) |*d, i| d.* = .{ .sort = cast(c_uint, (i / 4 % 30) << 8 | (i / 8 % 8) << 4), .surface = &surfaces[2] };
                    l.view(r);
                    const cmd: *align(1) c.drawSurfsCommand_t = @ptrCast(l.p - @sizeOf(c.drawSurfsCommand_t));
                    cmd.drawSurfs = &draw_surfs;
                    cmd.numDrawSurfs = draw_surfs.len;
                },
                .draws => {},
            }
            std.mem.writeInt(c_int, l.p[0..4], c.RC_END_OF_LIST, .native);
            var d = newDraw(r);
            d.stateBits = c.GLS_SRCBLEND_SRC_ALPHA | c.GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
            d.texEnv1 = c.GL_MODULATE;
            const from = now();
            if (kind == .draws) {
                for (0..n) |_| rhi.rhi.Draw.?(&d);
            } else S.execute(&backend.backEndData[0].*.commands.cmds);
            best[k] = @min(best[k], now() - from);
        };
        const per: f64 = if (kind == .surfaces) draw_surfs.len else n;
        std.debug.print("{s:<10} C {d:>8.2} ns   Zig {d:>8.2} ns   {d:.2}\n", .{
            @tagName(kind),           cast(f64, best[0]) / per,
            cast(f64, best[1]) / per, cast(f64, best[1]) / cast(f64, best[0]),
        });
    }
}
