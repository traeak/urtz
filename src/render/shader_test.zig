//! Differential test: the shader system (shader.zig) against code/renderer/tr_shader.c
//! (test/r_shader_ref.c), over stubs of the rest of the renderer that log
//! what each asks of it.
//!
//! Generated shader files (every keyword of the language, with parameters
//! good, missing and unknown, comments, quoted words, line breaks where
//! they end a command, the same name in several files) are loaded both ways
//! and a script of calls runs on each (finding shaders with every kind of
//! lightmap, registering, from images, remapping, by name and handle, the
//! shader list) under varied settings (vertex light, detail textures, fast
//! paths, multitexture and GL_ADD, 3Dfx, SMP, lightmaps).  What each call
//! returns, the log, and the shaders made (every field, pointers as names
//! or indexes, the sorted order, the render command list) must match.
//!
//! Damaged text, long names and the other cases tr_shader.c read or wrote
//! out of bounds go through the Zig side alone: each must leave shaders
//! that pass an invariant check.  BSP_CORPUS=dir also loads the shader
//! files of dir/*.pk3 both ways and finds every shader they define and
//! every shader their maps name.
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const pk3 = @import("pk3");
const bsp = @import("bsp");
const sh = @import("shader.zig");

const testing = std.testing;
const gpa = testing.allocator;

extern fn s_settings(ignore_fast_path: c_int, detail_textures: c_int, vertex_light: c_int, ui_full_screen: c_int, smp: c_int, print_shaders: c_int, voodoo: c_int, permedia2: c_int, texture_env_add: c_int, multitexture: c_int, lightmaps: c_int, argc: c_int) void;
extern fn s_files(n: c_int, names: ?[*]const [*:0]const u8, texts: ?[*]const ?[*]const u8, lens: ?[*]const c_int) void;
extern fn s_commands(n: c_int, sorts: [*]const c_uint) void;
extern fn s_reset() void;
extern fn s_log() [*:0]const u8;
extern fn s_files_out() c_int;
extern fn s_hidden(names: ?[*]const ?[*:0]const u8, texts: ?[*]const ?[*:0]const u8) void;
extern fn s_lists_out() c_int;
extern fn s_call(ref: c_int, op: c_int, a: ?[*:0]const u8, b: ?[*:0]const u8, c: ?[*:0]const u8, i: c_int, j: c_int) c_int;
extern fn s_dump() [*:0]const u8;
extern fn s_num_shaders() c_int;
extern fn s_shader(i: c_int, sorted: c_int) ?*sh.Shader;
extern fn s_special(which: c_int) ?*sh.Shader;
extern const s_layout: [72]c_int;
extern const s_layout_len: c_int;

test "layout of tr_local.h" {
    const S = sh.Shader;
    const St = sh.Stage;
    const B = sh.TextureBundle;
    const T = sh.TexModInfo;
    const want = [_]usize{
        @sizeOf(S),                                   @offsetOf(S, "lightmapIndex"),            @offsetOf(S, "sort"),           @offsetOf(S, "surfaceFlags"),
        @offsetOf(S, "sky"),                          @offsetOf(S, "fogParms"),                 @offsetOf(S, "portalRange"),    @offsetOf(S, "multitextureEnv"),
        @offsetOf(S, "fogPass"),                      @offsetOf(S, "numDeforms"),               @offsetOf(S, "deforms"),        @offsetOf(S, "numUnfoggedPasses"),
        @offsetOf(S, "stages"),                       @offsetOf(S, "optimalStageIteratorFunc"), @offsetOf(S, "clampTime"),      @offsetOf(S, "timeOffset"),
        @offsetOf(S, "currentShader"),                @offsetOf(S, "expireTime"),               @offsetOf(S, "remappedShader"), @offsetOf(S, "shaderStates"),
        @offsetOf(S, "next"),                         @offsetOf(S, "askedLightmap"),            @sizeOf(St),                    @offsetOf(St, "bundle"),
        @offsetOf(St, "rgbWave"),                     @offsetOf(St, "rgbGen"),                  @offsetOf(St, "alphaWave"),     @offsetOf(St, "constantColor"),
        @offsetOf(St, "stateBits"),                   @offsetOf(St, "isDetail"),                @sizeOf(B),                     @offsetOf(B, "numImageAnimations"),
        @offsetOf(B, "tcGen"),                        @offsetOf(B, "tcGenVectors"),             @offsetOf(B, "numTexMods"),     @offsetOf(B, "texMods"),
        @offsetOf(B, "videoMapHandle"),               @offsetOf(B, "isVideoMap"),               @sizeOf(T),                     @offsetOf(T, "wave"),
        @offsetOf(T, "matrix"),                       @offsetOf(T, "translate"),                @offsetOf(T, "rotateSpeed"),    @sizeOf(sh.DeformStage),
        @offsetOf(sh.DeformStage, "deformationWave"), @offsetOf(sh.DeformStage, "bulgeSpeed"),  @sizeOf(sh.WaveForm),           @sizeOf(sh.SkyParms),
        @offsetOf(sh.SkyParms, "innerbox"),           @sizeOf(sh.FogParms),
    };
    const consts = [_]c_int{
        sh.MAX_SHADERS,            sh.MAX_SHADER_STAGES, sh.TR_MAX_TEXMODS, sh.MAX_IMAGE_ANIMATIONS,           sh.MAX_SHADER_DEFORMS,      sh.MAX_STATES_PER_SHADER,
        0x2100,                    0x0104,               0x2101,            cast(c_int, sh.SS.stencil_shadow), cast(c_int, sh.SS.nearest), cast(c_int, sh.SS.underwater),
        cast(c_int, sh.SS.blend1), 11,                   9,                 6,                                 8,                          7,
        0x100,                     0x40000000,           64,                2,
    };
    try testing.expectEqual(@as(c_int, want.len + consts.len), s_layout_len);
    for (want, s_layout[0..want.len], 0..) |a, c, i| {
        errdefer std.debug.print("layout entry {d}\n", .{i});
        try testing.expectEqual(a, cast(usize, c));
    }
    for (consts, s_layout[want.len..], 0..) |a, c, i| {
        errdefer std.debug.print("constant {d}\n", .{i});
        try testing.expectEqual(a, c);
    }
}

// ---- scripts --------------------------------------------------------------------

const Op = enum(c_int) { init, find, by_name, register, register_nomip, register_lightmap, from_image, remap, by_handle, list };

const Call = struct {
    op: Op,
    a: ?[:0]const u8 = null,
    b: ?[:0]const u8 = null,
    c: ?[:0]const u8 = null,
    i: c_int = 0,
    j: c_int = 0,
};

const Settings = struct {
    ignore_fast_path: bool = false,
    detail_textures: bool = true,
    vertex_light: bool = false,
    ui_full_screen: bool = false,
    smp: bool = false,
    print_shaders: bool = false,
    voodoo: bool = false,
    permedia2: bool = false,
    texture_env_add: bool = true,
    multitexture: bool = true,
    lightmaps: c_int = 4,
    argc: c_int = 1,

    fn apply(s: Settings) void {
        const b = struct {
            fn f(x: bool) c_int {
                return @intFromBool(x);
            }
        }.f;
        s_settings(b(s.ignore_fast_path), b(s.detail_textures), b(s.vertex_light), b(s.ui_full_screen), b(s.smp), b(s.print_shaders), b(s.voodoo), b(s.permedia2), b(s.texture_env_add), b(s.multitexture), s.lightmaps, s.argc);
    }

    fn random(r: std.Random) Settings {
        var s: Settings = .{
            .ignore_fast_path = r.uintLessThan(u8, 4) == 0,
            .detail_textures = r.boolean(),
            .vertex_light = r.uintLessThan(u8, 3) == 0,
            .ui_full_screen = r.uintLessThan(u8, 4) == 0,
            .smp = r.uintLessThan(u8, 4) == 0,
            .print_shaders = r.uintLessThan(u8, 4) == 0,
            .voodoo = r.uintLessThan(u8, 8) == 0,
            .permedia2 = r.uintLessThan(u8, 10) == 0,
            .texture_env_add = r.boolean(),
            .multitexture = r.uintLessThan(u8, 5) != 0,
            .lightmaps = r.intRangeAtMost(c_int, 0, 4),
            .argc = r.intRangeAtMost(c_int, 1, 2),
        };
        // (with 3Dfx, tr_shader.c reads the image of a detail stage moved
        // down unchecked, which can have none)
        if (s.voodoo) s.detail_textures = true;
        return s;
    }
};

const Files = struct {
    names: std.ArrayList([*:0]const u8) = .empty,
    texts: std.ArrayList(?[*]const u8) = .empty,
    lens: std.ArrayList(c_int) = .empty,
    name_bufs: std.ArrayList([:0]u8) = .empty,
    text_bufs: std.ArrayList([]u8) = .empty,

    fn deinit(f: *Files) void {
        for (f.name_bufs.items) |o| gpa.free(o);
        for (f.text_bufs.items) |o| gpa.free(o);
        f.name_bufs.deinit(gpa);
        f.text_bufs.deinit(gpa);
        f.names.deinit(gpa);
        f.texts.deinit(gpa);
        f.lens.deinit(gpa);
    }

    /// Adds a file (text null: one that cannot be read); the name and text
    /// are copied.
    fn add(f: *Files, name: []const u8, text: ?[]const u8) !void {
        const n = try gpa.dupeSentinel(u8, name, 0);
        try f.name_bufs.append(gpa, n);
        try f.names.append(gpa, n.ptr);
        if (text) |t| {
            const c = try gpa.dupe(u8, t);
            try f.text_bufs.append(gpa, c);
            try f.texts.append(gpa, c.ptr);
            try f.lens.append(gpa, cast(c_int, c.len));
        } else {
            try f.texts.append(gpa, null);
            try f.lens.append(gpa, 0);
        }
    }

    fn apply(f: *const Files) void {
        s_files(cast(c_int, f.names.items.len), f.names.items.ptr, f.texts.items.ptr, f.lens.items.ptr);
    }
};

const Run = struct {
    rets: std.ArrayList(c_int) = .empty,
    log: []u8 = &.{},
    dump: []u8 = &.{},

    fn deinit(r: *Run) void {
        r.rets.deinit(gpa);
        gpa.free(r.log);
        gpa.free(r.dump);
    }
};

/// Runs the script on one side, from an empty renderer.
fn runSide(ref: bool, calls: []const Call, sorts: []const c_uint) !Run {
    s_commands(cast(c_int, sorts.len), sorts.ptr);
    s_reset();
    sh.resetScratch();
    var run: Run = .{};
    errdefer run.deinit();
    for (calls) |c| {
        const ret = s_call(@intFromBool(ref), @backingInt(c.op), if (c.a) |x| x.ptr else null, if (c.b) |x| x.ptr else null, if (c.c) |x| x.ptr else null, c.i, c.j);
        try run.rets.append(gpa, ret);
        if (c.op == .init and ret == -999999) break;
    }
    run.log = try gpa.dupe(u8, std.mem.span(s_log()));
    run.dump = try gpa.dupe(u8, std.mem.span(s_dump()));
    return run;
}

fn firstDifference(what: []const u8, a: []const u8, b: []const u8) void {
    var la = std.mem.splitScalar(u8, a, '\n');
    var lb = std.mem.splitScalar(u8, b, '\n');
    var line: usize = 0;
    var context: [4][]const u8 = @splat("");
    while (true) : (line += 1) {
        const x = la.next();
        const y = lb.next();
        if (x == null and y == null) return;
        if (x == null or y == null or !std.mem.eql(u8, x.?, y.?)) {
            std.debug.print("{s} differs at line {d}:\n", .{ what, line + 1 });
            for (context) |c| std.debug.print("    {s}\n", .{c[0..@min(c.len, 300)]});
            const cx: []const u8 = x orelse "<end>";
            const zy: []const u8 = y orelse "<end>";
            std.debug.print("  C:   {s}\n  Zig: {s}\n", .{ cx[0..@min(cx.len, 400)], zy[0..@min(zy.len, 400)] });
            return;
        }
        std.mem.copyForwards([]const u8, context[0..3], context[1..]);
        context[3] = x.?;
    }
}

/// Runs the script both ways: the returns, the logs and the shaders must
/// match, and the Zig side must give back what it read.
fn compareRun(files: *const Files, settings: Settings, calls: []const Call, sorts: []const c_uint) !void {
    settings.apply();
    files.apply();
    var c = try runSide(true, calls, sorts);
    defer c.deinit();
    var z = try runSide(false, calls, sorts);
    defer z.deinit();
    errdefer {
        firstDifference("log", c.log, z.log);
        firstDifference("shaders", c.dump, z.dump);
    }
    try testing.expectEqual(0, s_files_out());
    try testing.expectEqual(0, s_lists_out());
    try testing.expectEqualSlices(c_int, c.rets.items, z.rets.items);
    try testing.expect(std.mem.eql(u8, c.log, z.log));
    try testing.expect(std.mem.eql(u8, c.dump, z.dump));
    try checkInvariants();
}

/// Runs the script on the Zig side alone: it must not drop where the
/// script says it does not, and must leave sound shaders.
fn zigRun(files: ?*const Files, settings: Settings, calls: []const Call) !void {
    settings.apply();
    if (files) |f| f.apply() else s_files(-1, null, null, null);
    var z = try runSide(false, calls, &.{});
    defer z.deinit();
    try testing.expectEqual(0, s_files_out());
    try testing.expectEqual(0, s_lists_out());
    try checkInvariants();
}

/// What the rest of the renderer follows in the shaders.
fn checkInvariants() !void {
    const n = s_num_shaders();
    if (n == 0) return;
    try testing.expect(n <= sh.MAX_SHADERS);
    try testing.expect(s_special(0) != null);
    var i: c_int = 0;
    while (i < n) : (i += 1) {
        const s = s_shader(i, 0).?;
        try testing.expectEqual(i, s.index);
        try testing.expect(0 <= s.sortedIndex and s.sortedIndex < n);
        try testing.expectEqual(s, s_shader(s.sortedIndex, 1).?);
        try testing.expect(std.mem.indexOfScalar(u8, &s.name, 0) != null);
        try testing.expect(0 <= s.numUnfoggedPasses and s.numUnfoggedPasses <= sh.MAX_SHADER_STAGES);
        try testing.expect(0 <= s.numDeforms and s.numDeforms <= sh.MAX_SHADER_DEFORMS);
        try testing.expect(s.optimalStageIteratorFunc != null);
        if (s.next) |x| try testing.expect(0 <= x.index and x.index < n and s_shader(x.index, 0).? == x);
        if (s.remappedShader) |x| try testing.expect(0 <= x.index and x.index < n and s_shader(x.index, 0).? == x);
        for (s.stages) |stage| {
            const st = stage orelse continue;
            for (st.bundle) |b| {
                try testing.expect(0 <= b.numTexMods and b.numTexMods <= sh.TR_MAX_TEXMODS);
                if (0 < b.numTexMods) try testing.expect(b.texMods != null);
                try testing.expect(0 <= b.numImageAnimations and b.numImageAnimations <= sh.MAX_IMAGE_ANIMATIONS);
            }
        }
    }
}

test "plants that don't move already are found" {
    var files: Files = .{};
    defer files.deinit();
    try files.add("scripts/a.shader",
        \\textures/a/leaves
        \\{
        \\{
        \\map textures/a.tga
        \\alphaFunc GE128
        \\}
        \\}
        \\textures/a/tree_moving
        \\{
        \\deformVertexes wave 5 sin 0 .3 0 .3
        \\{
        \\map textures/a.tga
        \\alphaFunc GE128
        \\}
        \\}
        \\textures/a/grass_field
        \\{
        \\{
        \\map textures/b.tga
        \\}
        \\{
        \\map textures/a.tga
        \\alphaFunc GE128
        \\blendFunc blend
        \\}
        \\}
        \\textures/a/fern_blend
        \\{
        \\{
        \\map textures/a.tga
        \\alphaFunc GT0
        \\blendFunc blend
        \\}
        \\}
        \\textures/a/grille
        \\{
        \\{
        \\map textures/a.tga
        \\alphaFunc GE128
        \\}
        \\}
        \\
    );
    (Settings{}).apply();
    files.apply();
    const names = [_][:0]const u8{ "textures/a/leaves", "textures/a/tree_moving", "textures/a/grass_field", "textures/a/fern_blend", "textures/a/grille" };
    var calls: [names.len + 1]Call = undefined;
    calls[0] = .{ .op = .init };
    for (calls[1..], names) |*call, n| call.* = .{ .op = .find, .a = n, .i = -1, .j = 1 };
    var z = try runSide(false, &calls, &.{});
    defer z.deinit();
    var found: usize = 0;
    var i: c_int = 0;
    while (i < s_num_shaders()) : (i += 1) {
        const s = s_shader(i, 0).?;
        const n = std.mem.sliceTo(&s.name, 0);
        for (names, 0..) |want, k| if (std.mem.eql(u8, want, n)) {
            found += 1;
            try testing.expectEqual(1, s.explicitlyDefined);
            try testing.expectEqual(@intFromBool(k == 0), s.isPlant);
        };
    }
    try testing.expectEqual(names.len, found);
}

test "the textures that shine do, unless they can be seen through" {
    var files: Files = .{};
    defer files.deinit();
    try files.add("scripts/a.shader",
        \\textures/ut4_suburbs/Tile_1
        \\{
        \\{
        \\map textures/a.tga
        \\}
        \\}
        \\textures/ut4_suburbs/tile_4
        \\{
        \\{
        \\map textures/a.tga
        \\blendFunc blend
        \\}
        \\}
        \\textures/a/floor
        \\{
        \\{
        \\map textures/a.tga
        \\}
        \\}
        \\
    );
    (Settings{}).apply();
    files.apply();
    const names = [_][:0]const u8{ "textures/ut4_suburbs/Tile_1", "textures/ut4_suburbs/tile_4", "textures/a/floor" };
    var calls: [names.len + 1]Call = undefined;
    calls[0] = .{ .op = .init };
    for (calls[1..], names) |*call, n| call.* = .{ .op = .find, .a = n, .i = -1, .j = 1 };
    var z = try runSide(false, &calls, &.{});
    defer z.deinit();
    var found: usize = 0;
    var i: c_int = 0;
    while (i < s_num_shaders()) : (i += 1) {
        const s = s_shader(i, 0).?;
        const n = std.mem.sliceTo(&s.name, 0);
        for (names, 0..) |want, k| if (std.mem.eql(u8, want, n)) {
            found += 1;
            try testing.expectEqual(1, s.explicitlyDefined);
            try testing.expectEqual(k == 0, 0 < s.shine[0]);
        };
    }
    try testing.expectEqual(names.len, found);
}

// ---- a shader text generator ------------------------------------------------------

const Gen = struct {
    r: std.Random,
    out: std.ArrayList(u8) = .empty,
    names: []const []const u8,
    /// No colors out of a byte's range (C converts those as the CPU does).
    x86: bool = builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .x86,

    fn deinit(g: *Gen) void {
        g.out.deinit(gpa);
    }

    fn w(g: *Gen, s: []const u8) !void {
        try g.out.appendSlice(gpa, s);
    }

    fn f(g: *Gen, comptime fmt: []const u8, args: anytype) !void {
        try g.out.print(gpa, fmt, args);
    }

    fn chance(g: *Gen, n: u32) bool {
        return g.r.uintLessThan(u32, n) == 0;
    }

    fn pick(g: *Gen, list: []const []const u8) []const u8 {
        return list[g.r.uintLessThan(usize, list.len)];
    }

    /// A parameter's separator: a space, or now and then a line break (which
    /// ends the command).
    fn sep(g: *Gen) !void {
        try g.w(if (g.chance(40)) "\n" else if (g.chance(6)) "\t" else " ");
    }

    fn num(g: *Gen) !void {
        try g.sep();
        if (g.chance(3)) {
            try g.w(g.pick(&.{ "0", "1", "-1", "0.5", "2", "255", "1e-3", "-0.25", "3.14159", "100", "1024", "0.0001", "7", ".5", "1.", "-0", "1e30", "abc", "12abc", "nan", "-inf" }));
        } else {
            try g.f("{d:.3}", .{(g.r.float(f32) - 0.3) * 50});
        }
    }

    /// A color component, after a space (a line break would end the
    /// command, which leaves tr_shader.c's color uninitialized).
    fn unit(g: *Gen) !void {
        try g.w(" ");
        if (g.x86 and g.chance(10)) {
            try g.f("{d:.3}", .{(g.r.float(f32) - 0.5) * 4});
        } else {
            try g.f("{d:.3}", .{g.r.float(f32)});
        }
    }

    fn image(g: *Gen) !void {
        try g.sep();
        if (g.chance(25)) {
            try g.f("textures/missing{d}.tga", .{g.r.uintLessThan(u8, 3)});
        } else {
            try g.f("{s}textures/img{d}.{s}", .{ if (g.chance(20)) "Upper/" else "", g.r.uintLessThan(u8, 30), g.pick(&.{ "tga", "jpg", "TGA" }) });
        }
    }

    fn wave(g: *Gen) !void {
        try g.sep();
        try g.w(g.pick(&.{ "sin", "square", "triangle", "sawtooth", "inversesawtooth", "noise", "SIN", "bogus" }));
        const n: usize = if (g.chance(8)) g.r.uintLessThan(usize, 4) else 4;
        for (0..n) |_| try g.num();
    }

    fn vector(g: *Gen, n: usize) !void {
        try g.sep();
        try g.w(if (g.chance(30)) "[" else "(");
        const k = if (g.chance(30)) g.r.uintLessThan(usize, n) else n;
        for (0..k) |_| try g.num();
        try g.sep();
        try g.w(if (g.chance(30)) "]" else ")");
    }

    fn tcMod(g: *Gen) !void {
        try g.w("tcMod");
        const kind = g.r.uintLessThan(u8, 9);
        switch (kind) {
            0 => {
                try g.w(" turb");
                for (0..if (g.chance(6)) g.r.uintLessThan(usize, 4) else 4) |_| try g.num();
            },
            1 => {
                try g.w(" scale");
                for (0..if (g.chance(6)) g.r.uintLessThan(usize, 2) else 2) |_| try g.num();
            },
            2 => {
                try g.w(if (g.chance(4)) " \"scroll\"" else " scroll");
                for (0..if (g.chance(6)) g.r.uintLessThan(usize, 2) else 2) |_| try g.num();
            },
            3 => {
                try g.w(" stretch");
                try g.wave();
            },
            4 => {
                try g.w(" transform");
                for (0..if (g.chance(6)) g.r.uintLessThan(usize, 6) else 6) |_| try g.num();
            },
            5 => {
                try g.w(" rotate");
                if (!g.chance(6)) try g.num();
            },
            6 => try g.w(" entityTranslate"),
            7 => try g.w(" \"rotate 30\""),
            else => try g.w(if (g.chance(2)) " bogus 1 2" else ""),
        }
        try g.w("\n");
    }

    fn stage(g: *Gen, needs_image: bool) !void {
        try g.w(if (g.chance(10)) "\t{ " else "\t{\n");
        // the image
        switch (if (needs_image) 0 else g.r.uintLessThan(u8, 12)) {
            0, 1, 2, 3 => {
                try g.w("\t\tmap");
                if (needs_image) try g.f(" textures/img{d}.tga", .{g.r.uintLessThan(u8, 30)}) else try g.image();
                try g.w("\n");
            },
            4 => try g.w("\t\tmap $lightmap\n"),
            5 => try g.w("\t\tmap $whiteimage\n"),
            6 => {
                try g.w("\t\tclampmap");
                try g.image();
                try g.w("\n");
            },
            7 => {
                try g.w("\t\tanimMap");
                try g.num();
                for (0..g.r.uintLessThan(usize, 11)) |_| try g.image();
                try g.w("\n");
            },
            8 => try g.f("\t\tvideoMap video/{s}{d}.roq\n", .{ if (g.chance(3)) "missing" else "v", g.r.uintLessThan(u8, 5) }),
            9 => try g.w("\t\tmap\n"),
            else => {}, // none
        }
        // (one more tcMod than a stage holds drops the load)
        if (g.chance(150)) {
            for (0..sh.TR_MAX_TEXMODS + 1) |_| try g.w("\t\ttcMod scale 1 1\n");
        }
        for (0..g.r.uintLessThan(usize, 7)) |_| {
            switch (g.r.uintLessThan(u8, 13)) {
                0 => {
                    try g.w("\t\talphaFunc");
                    if (!g.chance(10)) {
                        try g.sep();
                        try g.w(g.pick(&.{ "GT0", "LT128", "GE128", "ge128", "bogus" }));
                    }
                },
                1 => {
                    try g.w("\t\tdepthFunc");
                    if (!g.chance(10)) {
                        try g.sep();
                        try g.w(g.pick(&.{ "lequal", "equal", "EQUAL", "bogus" }));
                    }
                },
                2 => try g.w("\t\tdetail"),
                3 => {
                    try g.w("\t\tblendFunc");
                    if (g.chance(2)) {
                        try g.sep();
                        try g.w(g.pick(&.{ "add", "filter", "blend", "ADD" }));
                    } else if (!g.chance(10)) {
                        const modes = [_][]const u8{ "GL_ONE", "GL_ZERO", "GL_DST_COLOR", "GL_ONE_MINUS_DST_COLOR", "GL_SRC_ALPHA", "GL_ONE_MINUS_SRC_ALPHA", "GL_DST_ALPHA", "GL_ONE_MINUS_DST_ALPHA", "GL_SRC_ALPHA_SATURATE", "GL_SRC_COLOR", "GL_ONE_MINUS_SRC_COLOR", "gl_one", "bogus" };
                        try g.sep();
                        try g.w(g.pick(&modes));
                        if (!g.chance(10)) {
                            try g.sep();
                            try g.w(g.pick(&modes));
                        }
                    }
                },
                4 => {
                    try g.w("\t\trgbGen");
                    switch (g.r.uintLessThan(u8, 13)) {
                        0 => {
                            try g.w(" wave");
                            try g.wave();
                        },
                        1 => {
                            // (always whole: what it does not read, C leaves
                            // uninitialized)
                            try g.w(" const (");
                            for (0..3) |_| try g.unit();
                            try g.w(" )");
                        },
                        12 => {},
                        else => |k| {
                            try g.sep();
                            try g.w((&[_][]const u8{ "", "", "identity", "identityLighting", "entity", "oneMinusEntity", "vertex", "exactVertex", "lightingDiffuse", "oneMinusVertex", "bogus", "Vertex" })[k]);
                        },
                    }
                },
                5 => {
                    try g.w("\t\talphaGen");
                    switch (g.r.uintLessThan(u8, 13)) {
                        0 => {
                            try g.w(" wave");
                            try g.wave();
                        },
                        1 => {
                            try g.w(" const");
                            try g.unit();
                        },
                        2 => {
                            try g.w(" portal");
                            if (!g.chance(3)) try g.num();
                        },
                        12 => {},
                        else => |k| {
                            try g.sep();
                            try g.w((&[_][]const u8{ "", "", "", "identity", "entity", "oneMinusEntity", "vertex", "lightingSpecular", "oneMinusVertex", "bogus", "Entity", "x" })[k]);
                        },
                    }
                },
                6 => {
                    try g.w(if (g.chance(2)) "\t\ttcGen" else "\t\ttexgen");
                    switch (g.r.uintLessThan(u8, 7)) {
                        0 => {
                            try g.w(" vector");
                            try g.vector(3);
                            try g.vector(3);
                        },
                        6 => {},
                        else => |k| {
                            try g.sep();
                            try g.w((&[_][]const u8{ "", "environment", "lightmap", "texture", "base", "bogus" })[k]);
                        },
                    }
                },
                7, 8 => {
                    try g.w("\t\t");
                    try g.tcMod();
                    continue;
                },
                9 => try g.w("\t\tdepthWrite"),
                10 => try g.w("\t\t// a comment"),
                11 => try g.w(if (g.chance(4)) "\t\tbogusParm" else "\t\t/* a\n comment */"),
                else => try g.w("\t\t\"rgbGen\" identity"),
            }
            try g.w("\n");
        }
        try g.w(if (g.chance(60)) "" else "\t}\n");
    }

    /// A shader definition; flare: one whose stages all have images (the
    /// flare shader's are followed unchecked).
    fn shader(g: *Gen, name: []const u8, flare: bool) !void {
        if (g.chance(15)) try g.w("// a shader\n");
        if (g.chance(20)) try g.f("\"{s}\"\n", .{name}) else try g.f("{s}\n", .{name});
        try g.w(if (g.chance(30)) "" else "{\n");
        var stages_left: usize = if (g.chance(10)) 9 else g.r.uintLessThan(usize, 5);
        for (0..g.r.uintLessThan(usize, 10) + stages_left) |_| {
            if (0 < stages_left and g.r.boolean()) {
                try g.stage(flare);
                stages_left -= 1;
                continue;
            }
            switch (g.r.uintLessThan(u8, 26)) {
                0 => try g.w("\tqer_editorimage textures/x.tga\n"),
                1 => {
                    const more = g.r.boolean();
                    try g.w(if (more) "\tq3map_sunExt" else "\tq3map_sun");
                    const all: usize = if (more) 8 else 6;
                    for (0..if (g.chance(8)) g.r.uintLessThan(usize, all) else all) |_| try g.num();
                    try g.w("\n");
                },
                2, 3 => {
                    try g.w("\tdeformVertexes");
                    switch (g.r.uintLessThan(u8, 12)) {
                        0 => {
                            try g.w(" wave");
                            try g.num();
                            try g.wave();
                        },
                        1 => {
                            try g.w(" normal");
                            try g.num();
                            if (!g.chance(5)) try g.num();
                        },
                        2 => {
                            try g.w(" move");
                            for (0..3) |_| try g.num();
                            try g.wave();
                        },
                        3 => {
                            try g.w(" bulge");
                            for (0..if (g.chance(5)) g.r.uintLessThan(usize, 3) else 3) |_| try g.num();
                        },
                        4 => try g.w(" projectionShadow"),
                        5 => try g.w(" autosprite"),
                        6 => try g.w(" autoSprite2"),
                        7 => try g.f(" text{d}", .{g.r.uintLessThan(u8, 10)}),
                        8 => try g.w(" text"),
                        9 => try g.w(" bogus"),
                        10 => try g.w(" wave 0 sin 0 1 0 1"),
                        else => {},
                    }
                    try g.w("\n");
                },
                4 => try g.w("\ttessSize 64\n"),
                5 => {
                    try g.w("\tclampTime");
                    if (!g.chance(4)) try g.num();
                    try g.w("\n");
                },
                6 => try g.w("\tq3map_lightimage textures/x.tga\n"),
                7 => {
                    try g.w("\tsurfaceparm");
                    try g.sep();
                    try g.w(g.pick(&.{ "water", "slime", "lava", "playerclip", "monsterclip", "nodrop", "nonsolid", "origin", "trans", "detail", "structural", "areaportal", "clusterportal", "donotenter", "fog", "sky", "lightfilter", "alphashadow", "hint", "slick", "noimpact", "nomarks", "ladder", "nodamage", "metalsteps", "flesh", "nosteps", "nodraw", "pointlight", "nolightmap", "nodlight", "dust", "bogus", "FOG" }));
                    try g.w("\n");
                },
                8 => try g.w("\tnomipmaps\n"),
                9 => try g.w("\tnopicmip\n"),
                10 => try g.w("\tpolygonOffset\n"),
                11 => try g.w("\tentityMergable\n"),
                12, 13 => {
                    try g.w("\tfogParms");
                    try g.vector(3);
                    if (!g.chance(5)) try g.num();
                    if (g.chance(3)) try g.w(" 1 2 3");
                    try g.w("\n");
                },
                14 => try g.w("\tportal\n"),
                15, 16 => {
                    try g.w("\tskyParms");
                    const n: usize = if (g.chance(6)) g.r.uintLessThan(usize, 3) else 3;
                    for (0..n) |k| {
                        try g.sep();
                        if (k == 1) {
                            try g.w(g.pick(&.{ "0", "512", "128", "-", "x", "256.5" }));
                        } else if (g.chance(3)) {
                            try g.w("-");
                        } else {
                            try g.f("env/{s}{d}", .{ if (g.chance(5)) "missing" else "sky", g.r.uintLessThan(u8, 4) });
                        }
                    }
                    try g.w("\n");
                },
                17 => {
                    try g.w("\tlight");
                    if (!g.chance(4)) try g.num();
                    try g.w("\n");
                },
                18 => {
                    try g.w("\tcull");
                    if (!g.chance(8)) {
                        try g.sep();
                        try g.w(g.pick(&.{ "none", "twosided", "disable", "back", "backside", "backsided", "front", "bogus" }));
                    }
                    try g.w("\n");
                },
                19, 20 => {
                    try g.w("\tsort");
                    if (!g.chance(8)) {
                        if (g.r.boolean()) {
                            try g.sep();
                            try g.w(g.pick(&.{ "portal", "sky", "opaque", "decal", "seeThrough", "banner", "additive", "nearest", "underwater", "SKY" }));
                        } else {
                            try g.num();
                        }
                    }
                    try g.w("\n");
                },
                21 => if (g.chance(5)) try g.w("\tbogusKeyword\n"),
                22 => try g.w("\t/* comment { } */\n"),
                23 => try g.w("\tq3map_globaltexture\n"),
                else => {},
            }
        }
        try g.w(if (g.chance(40)) "" else "}\n");
        if (g.chance(30)) try g.w("garbage\n");
    }

    fn file(g: *Gen) ![]u8 {
        g.out.clearRetainingCapacity();
        for (0..g.r.uintLessThan(usize, 10) + 1) |_| {
            const n = g.pick(g.names);
            try g.shader(n, false);
        }
        return gpa.dupe(u8, g.out.items);
    }
};

/// Names for shaders: in the text, looked up, or both.
const shader_names = [_][]const u8{
    "textures/t0",     "textures/t1",   "textures/t2",   "textures/t3", "textures/t4",       "textures/t5",
    "textures/t6",     "textures/t7",   "Textures/T1",   "models/m0",   "models/m1",         "textures/img3",
    "textures/img4",   "textures/sky0", "textures/fog0", "textures/t9", "projectionShadow",  "sun",
    "textures/t0.tga", "textures/x/y",  "textures\\t2",  "gfx/2d/menu", "textures/missing0", "textures/t8",
};

/// n copies of c.
fn rep(comptime c: []const u8, comptime n: usize) *const [n:0]u8 {
    return &struct {
        const v: [n:0]u8 = @splat(c[0]);
    }.v;
}

// Long names, at file scope: a concatenation is an array value, and one
// written in an expression is a temporary that a slice must not outlive.
const long_font: [:0]const u8 = "fonts/fontImage_0_16_" ++ rep("d", 60) ++ ".tga";
const long_z: [:0]const u8 = "textures/" ++ rep("z", 2000);
const long_q: [:0]const u8 = "textures/" ++ rep("q", 1000);
const long_w: [:0]const u8 = "textures/" ++ rep("w", 1000);

const lookup_names = shader_names ++ [_][]const u8{
    "",           "textures/img5.tga",         "textures/IMG6.jpg", "textures/t3.anything", "gfx/missing.tga", "models/m0.md3",
    rep("a", 63), "textures/" ++ rep("b", 50), "video/v1",
};

fn genScript(r: std.Random, calls: *std.ArrayList(Call), lightmaps: c_int) !void {
    try calls.append(gpa, .{ .op = .init });
    const lightmap_choices = [_]c_int{ -4, -3, -2, -1, 0, 1, 2, 3, lightmaps, lightmaps + 1 };
    for (0..r.uintLessThan(usize, 60) + 10) |_| {
        const name: [:0]const u8 = lookup(r);
        const lm = lightmap_choices[r.uintLessThan(usize, lightmap_choices.len)];
        const call: Call = switch (r.uintLessThan(u8, 20)) {
            0...6 => .{ .op = .find, .a = name, .i = lm, .j = @intFromBool(r.boolean()) },
            7 => .{ .op = .by_name, .a = if (r.uintLessThan(u8, 10) == 0) null else name },
            8, 9 => .{ .op = .register, .a = if (r.uintLessThan(u8, 10) == 0) rep("c", 70) else name },
            10 => .{ .op = .register_nomip, .a = name },
            11 => .{ .op = .register_lightmap, .a = name, .i = lm },
            12, 13 => .{ .op = .from_image, .a = if (r.uintLessThan(u8, 8) == 0) long_font else name, .b = if (r.uintLessThan(u8, 6) == 0) null else lookup(r), .i = lm, .j = @intFromBool(r.boolean()) },
            14, 15 => .{ .op = .remap, .a = name, .b = lookup(r), .c = switch (r.uintLessThan(u8, 4)) {
                0 => null,
                1 => "0",
                2 => "1.5",
                else => "abc",
            } },
            16, 17 => .{ .op = .by_handle, .i = r.intRangeAtMost(c_int, -3, 60) },
            18 => .{ .op = .list, .i = r.intRangeAtMost(c_int, 1, 2) },
            else => .{ .op = .find, .a = name, .i = lm, .j = 1 },
        };
        try calls.append(gpa, call);
    }
}

fn lookup(r: std.Random) [:0]const u8 {
    const all = comptime blk: {
        var list: [lookup_names.len][:0]const u8 = undefined;
        for (lookup_names, 0..) |n, i| list[i] = n ++ "";
        break :blk list;
    };
    return all[r.uintLessThan(usize, all.len)];
}

fn genFiles(r: std.Random, files: *Files) !void {
    var g: Gen = .{ .r = r, .names = &shader_names };
    defer g.deinit();
    const n = r.uintLessThan(usize, 4) + 1;
    for (0..n) |k| {
        const text = try g.file();
        defer gpa.free(text);
        var name: [32]u8 = undefined;
        try files.add(try std.fmt.bufPrint(&name, "f{d}.shader", .{k}), text);
    }
    // (tr_shader.c follows the flare shader's stages unchecked)
    if (r.uintLessThan(u8, 4) == 0) {
        try files.add("flare.shader", switch (r.uintLessThan(u8, 3)) {
            0 => "flareShader\n{\n\tcull none\n\t{\n\t\tmap gfx/misc/flare.tga\n\t\tblendFunc GL_ONE GL_ONE\n\t\trgbGen vertex\n\t}\n}\n",
            1 => "flareShader\n{\n\t{\n\t\tmap gfx/misc/flare.tga\n\t}\n\t{\n\t\tmap $lightmap\n\t\tblendFunc filter\n\t}\n}\n",
            else => "flareShader\n{\n\tdeformVertexes autosprite\n\t{\n\t\tanimMap 5 gfx/a.tga gfx/b.tga\n\t\tblendFunc add\n\t}\n}\n",
        });
    }
}

fn randomSorts(r: std.Random, sorts: []c_uint) void {
    for (sorts) |*s| s.* = r.int(c_uint);
}

test "generated shader text gives what tr_shader.c gives, under varied settings" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    var sorts: [24]c_uint = undefined;
    const cases: usize = 600;
    var dropped: usize = 0;
    for (0..cases) |case| {
        errdefer std.debug.print("case {d}\n", .{case});
        var files: Files = .{};
        defer files.deinit();
        try genFiles(r, &files);
        const settings = if (case == 0) Settings{} else Settings.random(r);
        var calls: std.ArrayList(Call) = .empty;
        defer calls.deinit(gpa);
        try genScript(r, &calls, settings.lightmaps);
        randomSorts(r, &sorts);
        errdefer for (files.texts.items, files.lens.items) |t, l| std.debug.print("---- file\n{s}\n", .{t.?[0..cast(usize, l)]});
        try compareRun(&files, settings, calls.items, &sorts);
        if (std.mem.indexOf(u8, std.mem.span(s_log()), "-> dropped") != null) dropped += 1;
    }
    std.debug.print("generated: {d} cases, {d} with a drop\n", .{ cases, dropped });
    try testing.expect(0 < dropped);
}

/// The shader that these ask for the last, and what all shaders are then; null
/// if the text isn't taken
fn lastOf(calls: []const Call) !?struct { *sh.Shader, []u8 } {
    var run = try runSide(false, calls, &.{});
    defer run.deinit();
    for (run.rets.items[1..]) |ret| if (ret < 0) return null;
    if (run.rets.items.len < calls.len) return null;
    return .{ s_shader(run.rets.items[run.rets.items.len - 1], 0).?, try gpa.dupe(u8, run.dump) };
}

test "one shader for all lightmaps only if it is the same with each" {
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    var shared: usize = 0;
    var own: usize = 0;
    for (0..300) |case| {
        errdefer std.debug.print("case {d}\n", .{case});
        var files: Files = .{};
        defer files.deinit();
        try genFiles(r, &files);
        var settings = Settings.random(r);
        settings.lightmaps = 4;
        settings.apply();
        files.apply();
        for (0..6) |_| {
            const name = lookup(r);
            if (name.len == 0) continue;
            const first: Call = .{ .op = .find, .a = name, .i = 0, .j = 1 };
            const second: Call = .{ .op = .find, .a = name, .i = 3, .j = 1 };
            const a = try lastOf(&.{ .{ .op = .init }, first }) orelse continue;
            defer gpa.free(a[1]);
            const is_shared = a[0].askedLightmap == -1;
            // asked for alone, either gives the same
            const b = try lastOf(&.{ .{ .op = .init }, second }) orelse return error.OnlyOneIsTaken;
            defer gpa.free(b[1]);
            if (is_shared) try testing.expectEqualStrings(a[1], b[1]);
            // (the name may be one the renderer itself has asked for)
            const both = try runSide(false, &.{ .{ .op = .init }, first, first, second }, &.{});
            defer @constCast(&both).deinit();
            const got = both.rets.items[1..];
            try testing.expectEqual(got[0], got[1]);
            const it = s_shader(got[0], 0).?;
            try testing.expectEqual(it.askedLightmap == -1 or it.defaultShader != 0, got[0] == got[2]);
            if (it.askedLightmap == -1) shared += 1 else own += 1;
        }
    }
    std.debug.print("{d} for all lightmaps, {d} not\n", .{ shared, own });
    try testing.expect(100 < shared and 100 < own);
}

test "with r_vertexLight a shader can still show its lightmap" {
    var files: Files = .{};
    defer files.deinit();
    try files.add("a.shader", "textures/two\n{\n{\nmap $lightmap\n}\n{\nmap $lightmap\nblendFunc add\n}\n}\ntextures/plain\n{\n{\nmap textures/a.tga\nrgbGen exactVertex\n}\n}\n");
    const calls = [_]Call{
        .{ .op = .init },
        .{ .op = .find, .a = "textures/two", .i = 0, .j = 1 },
        .{ .op = .find, .a = "textures/two", .i = 1, .j = 1 },
        .{ .op = .find, .a = "textures/plain", .i = 0, .j = 1 },
        .{ .op = .find, .a = "textures/plain", .i = 1, .j = 1 },
        // on a model, as before
        .{ .op = .find, .a = "textures/plain", .i = -1, .j = 1 },
        .{ .op = .find, .a = "textures/plain", .i = -3, .j = 1 },
        .{ .op = .find, .a = "textures/two", .i = 0, .j = 1 },
    };
    const settings: Settings = .{ .vertex_light = true };
    try compareRun(&files, settings, &calls, &.{});
    var run = try runSide(false, &calls, &.{});
    defer run.deinit();
    const got = run.rets.items;
    try testing.expect(got[1] != got[2]);
    try testing.expectEqual(got[1], got[7]);
    try testing.expectEqual(got[3], got[4]);
    try testing.expectEqual(got[3], got[5]);
    try testing.expect(got[3] != got[6]);
}

test "a file that cannot be read drops with tr_shader.c's message" {
    var prng: std.Random.DefaultPrng = .init(2);
    var files: Files = .{};
    defer files.deinit();
    try genFiles(prng.random(), &files);
    try files.add("unreadable.shader", null);
    try compareRun(&files, .{}, &.{.{ .op = .init }}, &.{});
    try testing.expect(std.mem.indexOf(u8, std.mem.span(s_log()), "Couldn't load scripts/unreadable.shader") != null);
}

test "too many tcMods drops, as tr_shader.c, and later calls still match" {
    var files: Files = .{};
    defer files.deinit();
    try files.add("a.shader", "textures/a\n{\n{\nmap textures/a.tga\ntcMod scale 1 1\ntcMod scale 2 2\ntcMod scroll 1 1\ntcMod rotate 5\ntcMod turb 0 1 0 1\n}\n}\ntextures/b\n{\n{\nmap textures/b.tga\ntcMod scale 3 3\n}\n}\n");
    const calls = [_]Call{
        .{ .op = .init },
        .{ .op = .find, .a = "textures/b", .i = -1, .j = 1 },
        .{ .op = .find, .a = "textures/a", .i = -1, .j = 1 },
        .{ .op = .find, .a = "textures/a", .i = 0, .j = 1 },
        .{ .op = .find, .a = "textures/c", .i = -1, .j = 1 },
        .{ .op = .register, .a = "textures/b" },
        .{ .op = .list, .i = 1 },
    };
    try compareRun(&files, .{}, &calls, &.{});
    try testing.expect(std.mem.indexOf(u8, std.mem.span(s_log()), "too many tcMod stages") != null);
}

test "MAX_SHADERS: the default shader past it, as tr_shader.c" {
    var files: Files = .{};
    defer files.deinit();
    try files.add("a.shader", "textures/a\n{\n{\nmap textures/a.tga\n}\n}\n");
    var calls: std.ArrayList(Call) = .empty;
    defer calls.deinit(gpa);
    try calls.append(gpa, .{ .op = .init });
    var names: std.ArrayList([:0]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    for (0..sh.MAX_SHADERS + 10) |i| {
        const n = try std.fmt.allocPrintSentinel(gpa, "textures/n{d}", .{i}, 0);
        try names.append(gpa, n);
        try calls.append(gpa, .{ .op = .find, .a = n, .i = -1, .j = 1 });
    }
    try compareRun(&files, .{}, calls.items, &.{});
    try testing.expectEqual(@as(c_int, sh.MAX_SHADERS), s_num_shaders());
}

// ---- what tr_shader.c did out of bounds: the Zig side alone -------------------------

fn mutate(r: std.Random, text: []u8) void {
    if (text.len == 0) return;
    for (0..r.uintLessThan(usize, 8) + 1) |_| {
        const at = r.uintLessThan(usize, text.len);
        text[at] = switch (r.uintLessThan(u8, 6)) {
            0 => r.int(u8),
            1 => '{',
            2 => '}',
            3 => '\n',
            4 => '"',
            else => 0x80 | r.int(u8),
        };
    }
}

test "damaged text: safe to render" {
    const n: usize = if (std.c.getenv("SHADER_FUZZ")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 1500;
    var prng: std.Random.DefaultPrng = .init(4);
    const r = prng.random();
    for (0..n) |case| {
        errdefer std.debug.print("case {d}\n", .{case});
        var files: Files = .{};
        defer files.deinit();
        try genFiles(r, &files);
        for (files.text_bufs.items) |t| mutate(r, t);
        // long words and long lines
        if (r.uintLessThan(u8, 4) == 0) {
            var long: std.ArrayList(u8) = .empty;
            defer long.deinit(gpa);
            try long.appendSlice(gpa, "textures/t1\n{\n{\nmap textures/a.tga\ntcMod");
            for (0..r.uintLessThan(usize, 3000)) |_| try long.appendSlice(gpa, " scroll");
            try long.appendSlice(gpa, "\nrgbGen const ( 9e9 -7 nan )\nalphaGen const -3e9\n}\n}\ntextures/");
            try long.appendNTimes(gpa, 'x', r.uintLessThan(usize, 5000));
            try long.appendSlice(gpa, "\n{\nskyParms env/");
            try long.appendNTimes(gpa, 'y', r.uintLessThan(usize, 3000));
            try long.appendSlice(gpa, " 0 -\n}\n");
            try files.add("long.shader", long.items);
        }
        const settings = Settings.random(r);
        var calls: std.ArrayList(Call) = .empty;
        defer calls.deinit(gpa);
        try genScript(r, &calls, settings.lightmaps);
        // names past MAX_QPATH, and lightmaps below LIGHTMAP_2D
        try calls.append(gpa, .{ .op = .find, .a = long_z, .i = -1, .j = 1 });
        try calls.append(gpa, .{ .op = .find, .a = "textures/t1", .i = -100, .j = 1 });
        try calls.append(gpa, .{ .op = .from_image, .a = "img", .b = "textures/img1.tga", .i = -77, .j = 1 });
        try calls.append(gpa, .{ .op = .by_name, .a = long_z });
        try calls.append(gpa, .{ .op = .remap, .a = long_q, .b = long_w, .c = "1" });
        try zigRun(&files, settings, calls.items);
    }
}

test "no shader files: names are just not found" {
    const calls = [_]Call{ .{ .op = .init }, .{ .op = .find, .a = "textures/t1", .i = -1, .j = 1 }, .{ .op = .register, .a = "gfx/x" }, .{ .op = .remap, .a = "a", .b = "b" } };
    try zigRun(null, .{}, &calls);
    var empty: Files = .{};
    defer empty.deinit();
    try zigRun(&empty, .{}, &calls);
}

test "a flare shader with a stage without an image" {
    var files: Files = .{};
    defer files.deinit();
    try files.add("flare.shader", "flareShader\n{\n{\nmap textures/a.tga\n}\n{\nrgbGen identity\n}\n{\nmap textures/b.tga\n}\n}\n");
    try zigRun(&files, .{}, &.{.{ .op = .init }});
    const flare = s_special(3).?;
    try testing.expectEqual(@as(c_int, 3), flare.numUnfoggedPasses);
    try testing.expect(flare.stages[1] == null);
}

test "R_InitShaders again forgets the old text" {
    var files: Files = .{};
    defer files.deinit();
    try files.add("a.shader", "textures/a\n{\n{\nmap textures/a.tga\n}\n}\n");
    files.apply();
    Settings.apply(.{});
    s_commands(0, &[_]c_uint{});
    s_reset();
    _ = s_call(0, @backingInt(Op.init), null, null, null, 0, 0);
    // the renderer restarts with the hunk cleared, and no shader files now
    s_reset();
    s_files(-1, null, null, null);
    _ = s_call(0, @backingInt(Op.init), null, null, null, 0, 0);
    const i = s_call(0, @backingInt(Op.find), "textures/a", null, null, -1, 1);
    try testing.expect(s_shader(i, 0).?.explicitlyDefined == 0);
}

test "a shader that is only in a hidden file" {
    const stage = "{\n{\nmap textures/$.tga\n}\n}\n";
    const text = struct {
        fn of(comptime names: []const [:0]const u8, comptime images: []const [:0]const u8) [:0]const u8 {
            return comptime all: {
                var all: [:0]const u8 = "";
                for (names, images) |n, i| {
                    const at = std.mem.findScalar(u8, stage, '$').?;
                    all = all ++ n ++ "\n" ++ stage[0..at] ++ i ++ stage[at + 1 ..];
                }
                break :all all;
            };
        }
    }.of;
    var files: Files = .{};
    defer files.deinit();
    const a = text(&.{ "textures/both", "textures/map" }, &.{ "shown", "shown" });
    try files.add("a.shader", a);
    try files.add("b.shader", text(&.{"textures/other"}, &.{"shown"}));
    const names = [_]?[*:0]const u8{ "a.shader", "a.shader", "a.shader", "b.shader", null };
    const texts = [_]?[*:0]const u8{
        // the same again; the next found, and one behind it
        a,
        text(&.{ "textures/both", "textures/missing1", "textures/picture" }, &.{ "near", "near", "near" }),
        text(&.{ "textures/missing1", "textures/missing2" }, &.{ "far", "far" }),
        // one that ends in the middle, which is no other's trouble
        "textures/missing3\n{\n{\nmap textures/b.tga\n}\n}\ntextures/missing4\n{\n{\nmap textures/b.tga\n",
        null,
    };
    Settings.apply(.{});
    files.apply();
    s_commands(0, &[_]c_uint{});
    s_hidden(&names, &texts);
    defer s_hidden(null, null);
    s_reset();
    _ = s_call(0, @backingInt(Op.init), null, null, null, 0, 0);
    try testing.expectEqual(0, s_files_out());

    const cases = [_]struct { [:0]const u8, ?[]const u8 }{
        .{ "textures/both", "textures/shown.tga" },
        .{ "textures/map", "textures/shown.tga" },
        .{ "textures/other", "textures/shown.tga" },
        .{ "textures/picture", "textures/picture" }, // there is an image: as without the hidden files
        .{ "textures/missing1", "textures/near.tga" },
        .{ "textures/missing2", "textures/far.tga" },
        .{ "textures/missing3", "textures/b.tga" },
        .{ "textures/missing5", null },
    };
    for (cases) |case| {
        const s = s_shader(s_call(0, @backingInt(Op.find), case[0], null, null, -1, 1), 0).?;
        errdefer std.debug.print("{s}\n", .{case[0]});
        const image = case[1] orelse {
            try testing.expect(s.defaultShader != 0);
            continue;
        };
        try testing.expect(s.defaultShader == 0);
        const it = s.stages[0].?.bundle[0].image[0].?;
        try testing.expectEqualStrings(image, std.mem.sliceTo(&it.imgName, 0));
    }

    // and none of it is left when the renderer starts without such files
    s_hidden(null, null);
    s_reset();
    _ = s_call(0, @backingInt(Op.init), null, null, null, 0, 0);
    for (sh.hidden_hash) |list| try testing.expect(list == null);
    const s = s_shader(s_call(0, @backingInt(Op.find), "textures/missing1", null, null, -1, 1), 0).?;
    try testing.expect(s.defaultShader != 0);
}

// ---- the game's shaders -------------------------------------------------------------

fn readEntry(arc: *pk3.Archive, i: usize, size: usize) ![]u8 {
    const data = try gpa.alloc(u8, size);
    errdefer gpa.free(data);
    const file = try pk3.openFile(arc, i);
    defer pk3.closeFile(file);
    var got: usize = 0;
    while (got < data.len) {
        const n = try file.read(data[got..]);
        if (n == 0) break;
        got += n;
    }
    if (got != data.len) return error.ShortRead;
    return data;
}

test "corpus (BSP_CORPUS=dir of pk3s)" {
    const dir_path = std.c.getenv("BSP_CORPUS") orelse return error.SkipZigTest;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, std.mem.span(dir_path), .{ .iterate = true });
    defer dir.close(io);

    // The pk3s in order (a later one's file of the same name wins), their
    // shader files, and the shaders their maps name.
    var pk3s: std.ArrayList([]u8) = .empty;
    defer {
        for (pk3s.items) |p| gpa.free(p);
        pk3s.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (std.ascii.endsWithIgnoreCase(ent.name, ".pk3")) try pk3s.append(gpa, try gpa.dupe(u8, ent.name));
    }
    std.mem.sort([]u8, pk3s.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    var scripts: std.StringArrayHashMapUnmanaged([]u8) = .empty;
    defer {
        for (scripts.keys(), scripts.values()) |k, v| {
            gpa.free(k);
            gpa.free(v);
        }
        scripts.deinit(gpa);
    }
    var map_shaders: std.ArrayList(struct { name: [:0]u8, lightmap: c_int }) = .empty;
    defer {
        for (map_shaders.items) |m| gpa.free(m.name);
        map_shaders.deinit(gpa);
    }
    var path: [4096]u8 = undefined;
    for (pk3s.items) |p| {
        const full = try std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ dir_path, p }, 0);
        const arc = pk3.open(full) orelse return error.BadPk3;
        defer pk3.close(arc);
        for (arc.entries, 0..) |entry, i| {
            if (std.ascii.startsWithIgnoreCase(entry.name, "scripts/") and std.ascii.endsWithIgnoreCase(entry.name, ".shader")) {
                const data = try readEntry(arc, i, entry.uncompressed);
                const got = try scripts.getOrPut(gpa, entry.name["scripts/".len..]);
                if (got.found_existing) {
                    gpa.free(got.value_ptr.*);
                } else {
                    got.key_ptr.* = try gpa.dupe(u8, entry.name["scripts/".len..]);
                }
                got.value_ptr.* = data;
            } else if (std.ascii.endsWithIgnoreCase(entry.name, ".bsp")) {
                const data = try readEntry(arc, i, entry.uncompressed);
                defer gpa.free(data);
                try mapShaders(data, &map_shaders);
            }
        }
    }
    const Sort = struct {
        keys: [][]const u8,
        pub fn lessThan(s: @This(), a: usize, b: usize) bool {
            return std.mem.lessThan(u8, s.keys[a], s.keys[b]);
        }
    };
    scripts.sort(Sort{ .keys = scripts.keys() });

    var files: Files = .{};
    defer files.deinit();
    var labels: std.ArrayList([:0]u8) = .empty;
    defer {
        for (labels.items) |l| gpa.free(l);
        labels.deinit(gpa);
    }
    for (scripts.keys(), scripts.values()) |k, v| {
        try files.add(k, v);
        try shaderLabels(v, &labels);
    }

    var calls: std.ArrayList(Call) = .empty;
    defer calls.deinit(gpa);
    try calls.append(gpa, .{ .op = .init });
    for (map_shaders.items) |m| try calls.append(gpa, .{ .op = .find, .a = m.name, .i = m.lightmap, .j = 1 });
    for (labels.items, 0..) |l, i| {
        try calls.append(gpa, .{ .op = switch (i % 4) {
            0 => .register,
            1 => .register_nomip,
            2 => .find,
            else => .register_lightmap,
        }, .a = l, .i = if (i % 4 == 2) -1 else 0, .j = 1 });
    }
    try calls.append(gpa, .{ .op = .list, .i = 2 });

    var prng: std.Random.DefaultPrng = .init(5);
    var sorts: [24]c_uint = undefined;
    randomSorts(prng.random(), &sorts);
    for (0..4) |k| {
        // the game's settings, vertex light, no multitexture, then others
        const settings: Settings = switch (k) {
            0 => .{},
            1 => .{ .vertex_light = true },
            2 => .{ .multitexture = false },
            else => Settings.random(prng.random()),
        };
        try compareRun(&files, settings, calls.items, &sorts);
    }
    std.debug.print("corpus: {d} shader files, {d} shaders defined, {d} map shaders, {d} shaders made\n", .{ files.names.items.len, labels.items.len, map_shaders.items.len, s_num_shaders() });
}

/// The shader names of a map, each with a lightmap number as the world
/// loader asks for them.
fn mapShaders(data: []const u8, out: anytype) !void {
    if (data.len < @sizeOf(bsp.Header)) return;
    const header = std.mem.bytesToValue(bsp.Header, data[0..@sizeOf(bsp.Header)]);
    const lump = header.lumps[@backingInt(bsp.Lump.shaders)];
    const ofs: usize = cast(usize, lump.fileofs);
    const len: usize = cast(usize, lump.filelen);
    if (data.len < ofs + len) return;
    const n = len / @sizeOf(bsp.Shader);
    for (0..n) |i| {
        const s = std.mem.bytesToValue(bsp.Shader, data[ofs + i * @sizeOf(bsp.Shader) ..][0..@sizeOf(bsp.Shader)]);
        const name = std.mem.sliceTo(&s.shader, 0);
        if (name.len == 0 or 64 <= name.len) continue;
        try out.append(gpa, .{ .name = try gpa.dupeSentinel(u8, name, 0), .lightmap = cast(c_int, i % 3) });
    }
}

/// The names the text defines (the words before each braced section).
fn shaderLabels(text: []const u8, out: *std.ArrayList([:0]u8)) !void {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '/' and i + 1 < text.len and text[i + 1] == '/') {
            while (i < text.len and text[i] != '\n') i += 1;
        } else if (c == '/' and i + 1 < text.len and text[i + 1] == '*') {
            i += 2;
            while (i + 1 < text.len and !(text[i] == '*' and text[i + 1] == '/')) i += 1;
            i += 2;
        } else if (c == '{') {
            depth += 1;
            i += 1;
        } else if (c == '}') {
            if (0 < depth) depth -= 1;
            i += 1;
        } else if (c <= ' ') {
            i += 1;
        } else {
            const start = i;
            while (i < text.len and ' ' < text[i] and text[i] != '{' and text[i] != '}') i += 1;
            if (depth == 0 and i - start < 64) try out.append(gpa, try gpa.dupeSentinel(u8, text[start..i], 0));
        }
    }
}
