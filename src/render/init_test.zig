//! init.zig and screenshot.zig vs. code/renderer/tr_init.c, whose globals are
//! ref_* here (test/r_init_ref.c): random games from the client's table to the
//! end, played on both, have to do the same calls and leave the same behind.
//! R_INIT_FUZZ=n plays n games (400).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const init = @import("init.zig");
const shot = @import("screenshot.zig");
const testing = std.testing;

extern fn i_log() [*:0]const u8;
extern fn i_reset(client: *c.refimport_t) void;
extern fn i_user(name: [*:0]const u8, text: [*:0]const u8) void;
extern fn i_exec(name: [*:0]const u8, arg: [*:0]const u8, argc: c_int) void;
extern var i_gl: *c.glconfig_t;
extern var i_free: c_int;
extern var i_queue: [4096]u8;
extern var i_used: c_int;
extern var i_room: c_int;
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

extern fn ref_R_Init() void;
extern fn ref_GetRefAPI(version: c_int, client: *c.refimport_t) ?*c.refexport_t;
extern fn ref_R_GetModeInfo(w: *c_int, h: *c_int, aspect: *f32, mode: c_int) c.qboolean;
extern fn ref_RB_TakeScreenshotCmd(data: *const anyopaque) *const anyopaque;
extern fn ref_RB_TakeVideoFrameCmd(data: *const anyopaque) *const anyopaque;
extern var ref_glConfig: c.glconfig_t;
extern var ref_max_polys: c_int;
extern var ref_max_polyverts: c_int;
extern var ref_textureFilterAnisotropic: c.qboolean;
extern var ref_maxAnisotropy: c_int;

const Side = struct {
    start: *const fn () callconv(.c) void,
    api: *const fn (c_int, *c.refimport_t) callconv(.c) ?*c.refexport_t,
    mode: *const fn (*c_int, *c_int, *f32, c_int) callconv(.c) c.qboolean,
    screenshot: *const fn (*const anyopaque) callconv(.c) *const anyopaque,
    video: *const fn (*const anyopaque) callconv(.c) *const anyopaque,
    gl: *c.glconfig_t,
    max_polys: *c_int,
    max_polyverts: *c_int,
};
const reference: Side = .{
    .start = &ref_R_Init,
    .api = &ref_GetRefAPI,
    .mode = &ref_R_GetModeInfo,
    .screenshot = &ref_RB_TakeScreenshotCmd,
    .video = &ref_RB_TakeVideoFrameCmd,
    .gl = &ref_glConfig,
    .max_polys = &ref_max_polys,
    .max_polyverts = &ref_max_polyverts,
};
const port: Side = .{
    .start = &init.R_Init,
    .api = @ptrCast(&init.GetRefAPI),
    .mode = &init.R_GetModeInfo,
    .screenshot = &shot.RB_TakeScreenshotCmd,
    .video = &shot.RB_TakeVideoFrameCmd,
    .gl = &init.glConfig,
    .max_polys = &init.max_polys,
    .max_polyverts = &init.max_polyverts,
};

/// What a side leaves behind
const Result = struct {
    log: std.ArrayList(u8) = .empty,
    api: ?c.refexport_t = null,
    tr: c.trGlobals_t = undefined,
    backEnd: c.backEndState_t = undefined,
    tess: c.shaderCommands_t = undefined,
    gl: c.glconfig_t = undefined,

    fn say(r: *Result, comptime fmt: []const u8, args: anytype) !void {
        try r.log.print(testing.allocator, fmt, args);
    }
};

const numbers = [_][:0]const u8{ "0", "1", "2", "-1", "0.5", "0.0005", "17", "200", "201", "1e20", "-1e20", "nan", "3.7", "599", "601", "5000", "2147483647", "178956971", "" };
const words = [_][:0]const u8{ "", "silent", "levelshot", "one", "a b", "../x", "Silent", "%s%d" };
const long_name: [300:0]u8 = @splat('n');

fn play(side: Side, r: std.Random, out: *Result) !void {
    var client: c.refimport_t = undefined;
    i_reset(&client);
    i_gl = side.gl;
    if (r.uintLessThan(u32, 4) == 0) side.gl.* = std.mem.zeroes(c.glconfig_t); // no window yet

    const wrong = r.uintLessThan(u32, 20) == 0;
    const version: c_int = if (wrong) r.intRangeAtMost(c_int, 0, 20) else c.REF_API_VERSION;
    const api = side.api(version, &client) orelse {
        try out.say("no table\n", .{});
        try out.log.appendSlice(testing.allocator, std.mem.span(i_log()));
        return;
    };
    out.api = api.*;

    inline for (.{ "r_picmip", "r_displayRefresh", "r_znear", "r_maxpolys", "r_maxpolyverts", "r_smp", "r_rhiStats", "r_mode", "r_fullscreen", "r_vertexLight", "r_customwidth", "r_customheight", "r_customPixelAspect" }) |name| {
        if (r.uintLessThan(u32, 3) == 0) i_user(name, numbers[r.uintLessThan(usize, numbers.len)]);
    }
    side.start();
    out.tr = c.tr;
    out.backEnd = c.backEnd;
    out.tess = c.tess;
    try out.say("polys {d} {d}\n", .{ side.max_polys.*, side.max_polyverts.* });
    for (c.backEndData) |data| {
        if (data == null) continue;
        const base = @intFromPtr(data);
        try out.say("frame {d} {d}\n", .{ @intFromPtr(data.*.polys) - base, @intFromPtr(data.*.polyVerts) - base });
    }
    if (c.backEndData[1] != null) try testing.expect(c.backEndData[0] != c.backEndData[1]);

    for (0..23) |i| {
        var w: c_int = -5;
        var h: c_int = -6;
        var aspect: f32 = -7;
        const ok = side.mode(&w, &h, &aspect, cast(c_int, i) - 3);
        try out.say("mode {d} {d} {d} {x}\n", .{ ok, w, h, if (std.math.isNan(aspect)) 1 else @as(u32, @bitCast(aspect)) });
    }

    side.gl.vidWidth = r.intRangeAtMost(c_int, 1, 90);
    side.gl.vidHeight = r.intRangeAtMost(c_int, 1, 60);
    if (r.uintLessThan(u32, 20) == 0) side.gl.vidWidth = 1100;
    side.gl.deviceSupportsGamma = r.uintLessThan(c.qboolean, 2);
    side.gl.hardwareType = r.uintLessThan(c_uint, 5);
    side.gl.smpActive = r.uintLessThan(c.qboolean, 2);
    side.gl.displayFrequency = if (r.boolean()) 0 else 144;
    side.gl.colorBits = 24;
    side.gl.depthBits = 32;
    side.gl.stencilBits = 8;
    _ = std.fmt.bufPrintSentinel(&side.gl.vendor_string, "vendor {d}", .{r.int(u8)}, 0) catch unreachable;
    _ = std.fmt.bufPrintSentinel(&side.gl.renderer_string, "renderer {d}", .{r.int(u8)}, 0) catch unreachable;
    _ = std.fmt.bufPrintSentinel(&side.gl.version_string, "version {d}", .{r.int(u8)}, 0) catch unreachable;
    c.tr.overbrightBits = r.intRangeAtMost(c_int, 0, 2);
    var world = std.mem.zeroes(c.world_t);
    _ = std.fmt.bufPrintSentinel(&world.baseName, "ut4_{d}", .{r.int(u8)}, 0) catch unreachable;
    if (r.boolean()) c.tr.world = &world;
    i_free = r.intRangeAtMost(c_int, 0, 40);

    const names = [_][:0]const u8{ "screenshot", "screenshotJPEG", "screenshot", "screenshotJPEG", "gfxinfo", "modelist", "imagelist", "shaderlist", "skinlist", "modellist", "shaderstate" };
    for (0..r.uintLessThan(usize, 8)) |_| {
        const name = names[r.uintLessThan(usize, names.len)];
        const word: [:0]const u8 = if (r.uintLessThan(u32, 12) == 0) &long_name else words[r.uintLessThan(usize, words.len)];
        if (r.uintLessThan(u32, 6) == 0) i_room = i_used + r.intRangeAtMost(c_int, 0, 300);
        i_exec(name, word, if (word.len == 0) 1 else r.intRangeAtMost(c_int, 2, 3));
    }
    // what is waiting now is drawn, the first command at an odd address
    var at: usize = 1;
    while (at < 1 + cast(usize, i_used)) {
        const cmd: *align(1) c.screenshotCommand_t = @ptrCast(&i_queue[at]);
        cmd.x = r.uintLessThan(u8, 9); // the game only asks for all of it
        cmd.y = r.uintLessThan(u8, 9);
        const next = side.screenshot(&i_queue[at]);
        try testing.expectEqual(@sizeOf(c.screenshotCommand_t), @intFromPtr(next) - @intFromPtr(&i_queue[at]));
        at += @sizeOf(c.screenshotCommand_t);
    }

    const w = r.intRangeAtMost(c_int, 1, 60);
    const h = r.intRangeAtMost(c_int, 1, 40);
    const size = cast(usize, w * h * 4);
    const guard = 32;
    const pictures = try testing.allocator.alloc(u8, 2 * (size + guard));
    defer testing.allocator.free(pictures);
    @memset(pictures, 0xC3);
    const capture = pictures[0 .. size + guard];
    const encode = pictures[size + guard ..];
    const jpeg = r.boolean();
    var video: c.videoFrameCommand_t = .{ .commandId = c.RC_VIDEOFRAME, .width = w, .height = h, .captureBuffer = capture.ptr, .encodeBuffer = encode.ptr, .motionJpeg = @intFromBool(jpeg) };
    const place = i_queue[2001..][0..@sizeOf(c.videoFrameCommand_t)];
    place.* = std.mem.asBytes(&video).*;
    try testing.expectEqual(@intFromPtr(place) + place.len, @intFromPtr(side.video(place)));
    for (capture[size..], encode[size..]) |a, b| try testing.expect(a == 0xC3 and b == 0xC3);
    try out.say("pictures {x}\n", .{std.hash.Wyhash.hash(0, pictures)});

    out.gl = side.gl.*;
    c.tr.world = null;
    c.tr.registered = r.uintLessThan(c.qboolean, 2);
    // shaders with stages that rarely blend with the alpha that is there
    var stages: [12]c.shaderStage_t = undefined;
    var shaders: [4]c.shader_t = undefined;
    for (&stages) |*stage| {
        stage.* = std.mem.zeroes(c.shaderStage_t);
        const rare = r.uintLessThan(u32, 20) == 0;
        const src: u32 = if (rare) r.uintLessThan(u32, 10) else r.uintLessThan(u32, 7);
        const dst: u32 = if (rare) r.uintLessThan(u32, 9) else r.uintLessThan(u32, 7);
        stage.stateBits = src | dst << 4 | (r.int(u32) & 0xffffff00);
    }
    for (&shaders, 0..) |*shader, i| {
        shader.* = std.mem.zeroes(c.shader_t);
        for (0..r.uintLessThan(usize, 4)) |j| shader.stages[j * 2] = &stages[i * 3 + j];
        c.tr.shaders[i] = shader;
    }
    c.tr.numShaders = r.intRangeLessThan(c_int, 0, 5);
    api.EndRegistration.?();
    api.Shutdown.?(r.uintLessThan(c.qboolean, 2));
    try out.say("registered {d} window {d}\n", .{ c.tr.registered, side.gl.vidWidth });
    try out.log.appendSlice(testing.allocator, std.mem.span(i_log()));
}

fn expectSameTable(a: ?c.refexport_t, b: ?c.refexport_t) !void {
    try testing.expectEqual(a == null, b == null);
    const x = a orelse return;
    const y = b.?;
    inline for (comptime std.meta.fieldNames(c.refexport_t)) |name| {
        if (comptime (std.mem.eql(u8, name, "DrawArc") or std.mem.eql(u8, name, "DrawGlow") or std.mem.eql(u8, name, "DrawArrow"))) continue; // the C has none
        const p = @field(x, name);
        const q = @field(y, name);
        const own = comptime (std.mem.eql(u8, name, "Shutdown") or std.mem.eql(u8, name, "EndRegistration"));
        if (p == null or (if (own) q == null else p != q)) {
            std.debug.print("the table's {s} isn't the same\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

/// Each pointer leads to the cvar that the C's leads to
fn expectSameCvars() !void {
    @setEvalBranchQuota(40000);
    try testing.expectEqual(101, init.cvars.len);
    inline for (init.cvars) |v| {
        const name = comptime (v.pointer orelse v.name);
        const ours = @extern(*[*c]c.cvar_t, .{ .name = name });
        const theirs = @extern(*[*c]c.cvar_t, .{ .name = "ref_" ++ name });
        try testing.expect(@intFromPtr(ours) != @intFromPtr(theirs));
        if (ours.* == null or ours.* != theirs.*) {
            std.debug.print("{s} isn't the same cvar\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

fn games() !usize {
    return if (getenv("R_INIT_FUZZ")) |n| std.fmt.parseInt(usize, std.mem.span(n), 10) else 400;
}

fn game(seed: u64) !void {
    var results: [2]Result = .{ .{}, .{} };
    defer for (&results) |*r| r.log.deinit(testing.allocator);
    for ([_]Side{ reference, port }, &results) |side, *result| {
        var prng: std.Random.DefaultPrng = .init(seed);
        play(side, prng.random(), result) catch |e| {
            std.debug.print("game {d}\n", .{seed});
            return e;
        };
    }
    const a, const b = results;
    errdefer std.debug.print("game {d}\n", .{seed});
    try testing.expectEqualStrings(a.log.items, b.log.items);
    try expectSameTable(a.api, b.api);
    if (a.api == null) return;
    try testing.expectEqualSlices(u8, std.mem.asBytes(&a.tr), std.mem.asBytes(&b.tr));
    try testing.expectEqualSlices(u8, std.mem.asBytes(&a.backEnd), std.mem.asBytes(&b.backEnd));
    try testing.expectEqualSlices(u8, std.mem.asBytes(&a.tess), std.mem.asBytes(&b.tess));
    try testing.expectEqualSlices(u8, std.mem.asBytes(&a.gl), std.mem.asBytes(&b.gl));
    try expectSameCvars();
}

// has to be the first: the cvars are there after the first start
test "an end before the first start" {
    var logs: [2][]u8 = undefined;
    for ([_]Side{ reference, port }, &logs) |side, *log| {
        var client: c.refimport_t = undefined;
        i_reset(&client);
        i_gl = side.gl;
        side.api(c.REF_API_VERSION, &client).?.Shutdown.?(c.qtrue);
        log.* = try testing.allocator.dupe(u8, std.mem.span(i_log()));
    }
    defer for (logs) |log| testing.allocator.free(log);
    try testing.expectEqualStrings(logs[0], logs[1]);
    try testing.expect(std.mem.indexOf(u8, logs[0], "GLimp_Shutdown") != null);
}

test "the same games as the C" {
    for (0..try games()) |i| try game(i);
}

test "the platform's globals are the port's own" {
    try testing.expect(&ref_glConfig != &init.glConfig);
    try testing.expect(&ref_maxAnisotropy != &init.maxAnisotropy);
    try testing.expect(&ref_textureFilterAnisotropic != &init.textureFilterAnisotropic);
}

// both sides could be wrong the same way
test "a width that isn't a multiple of four, against the screen itself" {
    var client: c.refimport_t = undefined;
    i_reset(&client);
    i_gl = port.gl;
    _ = port.api(c.REF_API_VERSION, &client);
    port.gl.deviceSupportsGamma = 0;
    var rgba: [5 * 3 * 4]u8 = undefined;
    c.rhi.ReadPixels.?(0, 0, 5, 3, 4, &rgba);
    var capture: [60]u8 = undefined;
    var encode: [60]u8 = undefined;
    const cmd: c.videoFrameCommand_t = .{ .width = 5, .height = 3, .captureBuffer = &capture, .encodeBuffer = &encode };
    _ = port.video(&cmd);
    for (0..3) |y| {
        for (0..5) |x| {
            const p = rgba[4 * (y * 5 + x) ..][0..3];
            try testing.expectEqualSlices(u8, &.{ p[2], p[1], p[0] }, encode[y * 16 + x * 3 ..][0..3]);
        }
        try testing.expectEqual(0, encode[y * 16 + 15]);
    }

    var tga = [_]u8{ 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5, 0, 3, 0, 24, 0 } ++ @as([45]u8, @splat(0));
    for (0..15) |i| tga[18 + i * 3 ..][0..3].* = .{ rgba[i * 4 + 2], rgba[i * 4 + 1], rgba[i * 4] };
    var hash: u32 = 2166136261;
    for (tga) |byte| hash = (hash ^ byte) *% 16777619;
    var line: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&line, "file x.tga 63 {x:0>8}", .{hash});
    var shot_cmd: c.screenshotCommand_t = .{ .width = 5, .height = 3 };
    shot_cmd.fileName[0..6].* = "x.tga\x00".*;
    _ = port.screenshot(&shot_cmd);
    try testing.expect(std.mem.indexOf(u8, std.mem.span(i_log()), expected) != null);
}

// has to be the last: the numbers never go back
test "the last screenshots" {
    var logs: [2][]u8 = undefined;
    for ([_]Side{ reference, port }, &logs) |side, *log| {
        var client: c.refimport_t = undefined;
        i_reset(&client);
        i_gl = side.gl;
        _ = side.api(c.REF_API_VERSION, &client);
        side.start();
        i_free = 9998;
        for (0..4) |_| for ([_][:0]const u8{ "screenshot", "screenshotJPEG" }) |name| i_exec(name, "", 1);
        log.* = try testing.allocator.dupe(u8, std.mem.span(i_log()));
    }
    defer for (logs) |log| testing.allocator.free(log);
    try testing.expectEqualStrings(logs[0], logs[1]);
    if (20000 < try games()) return; // so many use up the numbers before
    for ([_][]const u8{ "Wrote screenshots/shot9999.tga", "Wrote screenshots/shot9999.jpg", "Couldn't create a file" }) |text|
        try testing.expect(std.mem.indexOf(u8, logs[1], text) != null);
}
