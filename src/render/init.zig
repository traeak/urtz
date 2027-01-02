//! The renderer's start and end: its cvars and commands, the video modes, the
//! memory of a frame, and the table of calls that the client gets.  Replaces
//! code/renderer/tr_init.c, which stays in the tree as the reference of
//! init_test.zig (test/r_init_ref.c); the screenshots are in screenshot.zig.
//!
//! The same as the C, with two faults fixed there too: r_maxpolys and
//! r_maxpolyverts have a limit, past which their memory's size didn't fit an
//! int and too little of it was taken, and an end before the first start
//! doesn't read a cvar that isn't there yet.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const screenshot = @import("screenshot.zig");

extern fn sin(x: f64) f64;

pub export var glConfig: c.glconfig_t = std.mem.zeroes(c.glconfig_t);
/// Set by the platform with the device (code/unix/plat_glue.c)
pub export var textureFilterAnisotropic: c.qboolean = c.qfalse;
pub export var maxAnisotropy: c_int = 0;

pub export var max_polys: c_int = 0;
pub export var max_polyverts: c_int = 0;

// the games have this layout too
comptime {
    if (@sizeOf(c.glconfig_t) != 11332) @compileError("glconfig_t isn't the one that the games know");
}

// ---- the cvars -------------------------------------------------------------

const Cvar = struct {
    name: [:0]const u8,
    default: [:0]const u8,
    flags: c_int,
    /// of the pointer to it, unless it's the cvar's
    pointer: ?[]const u8 = null,
    range: ?[2]f32 = null,
};

const archive = c.CVAR_ARCHIVE;
/// waits for the next vid_restart
const latch = c.CVAR_LATCH;
const cheat = c.CVAR_CHEAT;
const temp = c.CVAR_TEMP;

pub const cvars = [_]Cvar{
    .{ .name = "r_ext_texture_filter_anisotropic", .default = "0", .flags = archive | latch },
    .{ .name = "r_ext_max_anisotropy", .default = "2", .flags = archive | latch },
    .{ .name = "r_picmip", .default = "0", .flags = archive | latch, .range = .{ 0, 16 } },
    .{ .name = "r_roundImagesDown", .default = "1", .flags = archive | latch },
    .{ .name = "r_exactTextures", .default = "1", .flags = archive | latch },
    .{ .name = "r_textureDetail", .default = "0", .flags = archive },
    .{ .name = "r_relief", .default = "0", .flags = archive },
    .{ .name = "r_colorMipLevels", .default = "0", .flags = latch },
    .{ .name = "r_detailtextures", .default = "1", .flags = archive | latch, .pointer = "r_detailTextures" },
    .{ .name = "r_texturebits", .default = "0", .flags = archive | latch },
    .{ .name = "r_overBrightBits", .default = "0", .flags = archive | latch | cheat },
    .{ .name = "r_mode", .default = "3", .flags = archive | latch },
    .{ .name = "r_fullscreen", .default = "1", .flags = archive },
    .{ .name = "r_minimize", .default = "0", .flags = 0 },
    .{ .name = "r_customwidth", .default = "1600", .flags = archive | latch },
    .{ .name = "r_customheight", .default = "1024", .flags = archive | latch },
    .{ .name = "r_customPixelAspect", .default = "1", .flags = archive | latch },
    .{ .name = "r_simpleMipMaps", .default = "1", .flags = archive | latch },
    .{ .name = "r_vertexLight", .default = "0", .flags = archive | latch },
    .{ .name = "r_uifullscreen", .default = "0", .flags = 0, .pointer = "r_uiFullScreen" },
    .{ .name = "r_subdivisions", .default = "4", .flags = archive | latch },
    .{ .name = "r_smp", .default = "0", .flags = archive | latch },
    .{ .name = "r_ignoreFastPath", .default = "1", .flags = archive | latch },
    .{ .name = "r_displayRefresh", .default = "0", .flags = latch, .range = .{ 0, 200 } },
    .{ .name = "r_fullbright", .default = "0", .flags = latch | cheat },
    .{ .name = "r_mapOverBrightBits", .default = "0", .flags = archive | latch | cheat },
    .{ .name = "r_intensity", .default = "1", .flags = latch },
    .{ .name = "r_singleShader", .default = "0", .flags = cheat | latch },
    .{ .name = "r_lodCurveError", .default = "800", .flags = archive },
    .{ .name = "r_curveDetail", .default = "1", .flags = archive | latch },
    .{ .name = "r_mergeLightmaps", .default = "1", .flags = archive | latch },
    .{ .name = "r_lodbias", .default = "0", .flags = archive },
    .{ .name = "r_flares", .default = "0", .flags = archive },
    .{ .name = "r_znear", .default = "4", .flags = cheat, .range = .{ 0.001, 200 } },
    .{ .name = "r_fastsky", .default = "0", .flags = archive },
    .{ .name = "r_inGameVideo", .default = "1", .flags = archive },
    .{ .name = "r_drawSun", .default = "0", .flags = archive },
    .{ .name = "r_dynamiclight", .default = "1", .flags = archive },
    .{ .name = "r_dlightBacks", .default = "1", .flags = archive },
    .{ .name = "r_dlightMode", .default = "1", .flags = archive },
    .{ .name = "r_modelLight", .default = "1", .flags = archive },
    .{ .name = "r_mergeLayers", .default = "1", .flags = archive },
    .{ .name = "r_mapOnCard", .default = "1", .flags = archive | latch },
    .{ .name = "r_modelsOnCard", .default = "1", .flags = archive | latch },
    .{ .name = "r_compressTextures", .default = "1", .flags = archive | latch },
    .{ .name = "r_dlightBrightness", .default = "2", .flags = archive },
    .{ .name = "r_edgeAA", .default = "0", .flags = archive },
    .{ .name = "r_sharpen", .default = "0", .flags = archive },
    .{ .name = "r_bloom", .default = "0", .flags = archive },
    .{ .name = "r_bloomThreshold", .default = "0.6", .flags = archive },
    .{ .name = "r_sunShafts", .default = "0", .flags = archive },
    .{ .name = "r_ssao", .default = "0", .flags = archive },
    .{ .name = "r_ssaoRadius", .default = "48", .flags = archive },
    .{ .name = "r_gunScale", .default = "1", .flags = archive },
    .{ .name = "r_smoothModels", .default = "0", .flags = archive },
    .{ .name = "r_softSmoke", .default = "0", .flags = archive },
    .{ .name = "r_shine", .default = "0", .flags = archive },
    .{ .name = "r_plantSway", .default = "0", .flags = archive },
    .{ .name = "r_playerShadows", .default = "0", .flags = archive },
    .{ .name = "r_textureMode", .default = "GL_LINEAR_MIPMAP_NEAREST", .flags = archive },
    .{ .name = "r_swapInterval", .default = "0", .flags = archive | latch },
    .{ .name = "r_gamma", .default = "1", .flags = archive },
    .{ .name = "r_facePlaneCull", .default = "1", .flags = archive },
    .{ .name = "r_railWidth", .default = "16", .flags = archive },
    .{ .name = "r_railCoreWidth", .default = "6", .flags = archive },
    .{ .name = "r_railSegmentLength", .default = "32", .flags = archive },
    .{ .name = "r_ambientScale", .default = "0.6", .flags = cheat },
    .{ .name = "r_directedScale", .default = "1", .flags = cheat },
    .{ .name = "r_showImages", .default = "0", .flags = temp },
    .{ .name = "r_debuglight", .default = "0", .flags = temp, .pointer = "r_debugLight" },
    .{ .name = "r_debugSort", .default = "0", .flags = cheat },
    .{ .name = "r_printShaders", .default = "0", .flags = 0 },
    .{ .name = "r_saveFontData", .default = "0", .flags = 0 },
    .{ .name = "r_nocurves", .default = "0", .flags = cheat },
    .{ .name = "r_drawworld", .default = "1", .flags = cheat },
    .{ .name = "r_lightmap", .default = "0", .flags = 0 },
    .{ .name = "r_portalOnly", .default = "0", .flags = cheat },
    .{ .name = "r_flareSize", .default = "40", .flags = cheat },
    .{ .name = "r_flareFade", .default = "7", .flags = cheat },
    .{ .name = "r_flareCoeff", .default = c.FLARE_STDCOEFF, .flags = cheat },
    .{ .name = "r_showSmp", .default = "0", .flags = cheat },
    .{ .name = "r_skipBackEnd", .default = "0", .flags = cheat },
    .{ .name = "r_lodscale", .default = "5", .flags = cheat },
    .{ .name = "r_norefresh", .default = "0", .flags = cheat },
    .{ .name = "r_drawentities", .default = "1", .flags = cheat },
    .{ .name = "r_ignore", .default = "1", .flags = cheat },
    .{ .name = "r_nocull", .default = "0", .flags = cheat },
    .{ .name = "r_novis", .default = "0", .flags = cheat },
    .{ .name = "r_showcluster", .default = "0", .flags = cheat },
    .{ .name = "r_speeds", .default = "0", .flags = cheat },
    .{ .name = "r_verbose", .default = "0", .flags = cheat },
    .{ .name = "r_rhiStats", .default = "0", .flags = temp },
    .{ .name = "r_debugSurface", .default = "0", .flags = cheat },
    .{ .name = "r_showtris", .default = "0", .flags = cheat },
    .{ .name = "r_showsky", .default = "0", .flags = cheat },
    .{ .name = "r_shownormals", .default = "0", .flags = cheat },
    .{ .name = "r_clear", .default = "0", .flags = cheat },
    .{ .name = "r_offsetfactor", .default = "-1", .flags = cheat, .pointer = "r_offsetFactor" },
    .{ .name = "r_offsetunits", .default = "-2", .flags = cheat, .pointer = "r_offsetUnits" },
    .{ .name = "r_lockpvs", .default = "0", .flags = cheat },
    .{ .name = "r_noportals", .default = "0", .flags = cheat },
    .{ .name = "cg_shadows", .default = "1", .flags = 0, .pointer = "r_shadows" },
    .{ .name = "r_maxpolys", .default = std.fmt.comptimePrint("{d}", .{c.MAX_POLYS}), .flags = 0 },
    .{ .name = "r_maxpolyverts", .default = std.fmt.comptimePrint("{d}", .{c.MAX_POLYVERTS}), .flags = 0 },
    .{ .name = "r_noborder", .default = "0", .flags = archive | latch },
    .{ .name = "r_centerWindow", .default = "1", .flags = archive | latch },
};

/// The pointer to a cvar, which the rest of the renderer knows as c.r_...
fn Pointer(comptime name: []const u8) type {
    return struct {
        const symbol = name; // a type of its own for each
        var cvar: [*c]c.cvar_t = null;
    };
}

/// For those that no header declares
inline fn own(comptime name: []const u8) [*c]c.cvar_t {
    return Pointer(name).cvar;
}

comptime {
    @setEvalBranchQuota(20000);
    for (cvars) |v| {
        const name = v.pointer orelse v.name;
        @export(&Pointer(name).cvar, .{ .name = name });
    }
}

/// C's (int) as x86 does it: what doesn't fit, and NaN, is the lowest int.
fn toInt(x: f32) c_int {
    return if (-2147483648.0 <= x and x < 2147483648.0) cast(c_int, x) else std.math.minInt(c_int);
}

fn keepInRange(cv: *c.cvar_t, range: [2]f32) void {
    const warn = c.ri.Printf.?;
    const set = c.ri.Cvar_Set.?;
    const low: f64, const high: f64 = range;
    // no fraction is noticed: r_znear may be 0.001
    if (toInt(cv.value) != cv.integer) {
        warn(c.PRINT_WARNING, "WARNING: cvar '%s' must be integral (%f)\n", cv.name, @as(f64, cv.value));
        set(cv.name, c.va(@constCast("%d"), cv.integer));
    }
    if (cv.value < range[0]) {
        warn(c.PRINT_WARNING, "WARNING: cvar '%s' out of range (%f < %f)\n", cv.name, @as(f64, cv.value), low);
        set(cv.name, c.va(@constCast("%f"), low));
    } else if (range[1] < cv.value) {
        warn(c.PRINT_WARNING, "WARNING: cvar '%s' out of range (%f > %f)\n", cv.name, @as(f64, cv.value), high);
        set(cv.name, c.va(@constCast("%f"), high));
    }
}

// ---- the commands ----------------------------------------------------------

const Command = struct { [*:0]const u8, *const fn () callconv(.c) void };

const commands = [_]Command{
    .{ "imagelist", &c.R_ImageList_f },
    .{ "shaderlist", &c.R_ShaderList_f },
    .{ "skinlist", &c.R_SkinList_f },
    .{ "modellist", &c.R_Modellist_f },
    .{ "modelist", &modeList },
    .{ "screenshot", &screenshot.screenshot },
    .{ "screenshotJPEG", &screenshot.screenshotJPEG },
    .{ "gfxinfo", &gfxInfo },
};

fn register() void {
    inline for (cvars) |v| {
        const cv = c.ri.Cvar_Get.?(v.name, v.default, v.flags);
        Pointer(v.pointer orelse v.name).cvar = cv;
        if (v.range) |range| keepInRange(cv, range);
    }
    for (commands) |cmd| c.ri.Cmd_AddCommand.?(cmd[0], cmd[1]);
}

// ---- the video modes -------------------------------------------------------

const Mode = struct { width: c_int, height: c_int, wide: bool = false };

/// r_mode; -1 is r_customwidth x r_customheight
const modes = [_]Mode{
    .{ .width = 320, .height = 240 },
    .{ .width = 400, .height = 300 },
    .{ .width = 512, .height = 384 },
    .{ .width = 640, .height = 480 },
    .{ .width = 800, .height = 600 },
    .{ .width = 960, .height = 720 },
    .{ .width = 1024, .height = 768 },
    .{ .width = 1152, .height = 864 },
    .{ .width = 1280, .height = 1024 },
    .{ .width = 1600, .height = 1200 },
    .{ .width = 2048, .height = 1536 },
    .{ .width = 856, .height = 480, .wide = true },
    .{ .width = 1280, .height = 720, .wide = true },
    .{ .width = 1366, .height = 768, .wide = true },
    .{ .width = 1600, .height = 900, .wide = true },
    .{ .width = 1680, .height = 1050, .wide = true },
    .{ .width = 1920, .height = 1080, .wide = true },
    .{ .width = 2560, .height = 1440, .wide = true },
};

pub export fn R_GetModeInfo(width: *c_int, height: *c_int, aspect: *f32, mode: c_int) c.qboolean {
    if (mode < -1 or modes.len <= mode) return c.qfalse;
    var pixel_aspect: f32 = 1;
    if (mode == -1) {
        width.* = own("r_customwidth").*.integer;
        height.* = own("r_customheight").*.integer;
        pixel_aspect = own("r_customPixelAspect").*.value;
    } else {
        width.* = modes[cast(usize, mode)].width;
        height.* = modes[cast(usize, mode)].height;
    }
    aspect.* = cast(f32, width.*) / (cast(f32, height.*) * pixel_aspect);
    return c.qtrue;
}

fn modeList() callconv(.c) void {
    const printf = c.ri.Printf.?;
    printf(c.PRINT_ALL, "\n");
    for (modes, 0..) |mode, i| {
        const wide: [*:0]const u8 = if (mode.wide) " (wide)" else "";
        printf(c.PRINT_ALL, "Mode %2d: %dx%d%s\n", cast(c_int, i), mode.width, mode.height, wide);
    }
    printf(c.PRINT_ALL, "\n");
}

/// gfxinfo, and at each start: the device and what the settings make of it
fn gfxInfo() callconv(.c) void {
    const printf = c.ri.Printf.?;
    const cpu = c.ri.Cvar_Get.?("sys_cpustring", "", 0);
    const g = &glConfig;

    printf(c.PRINT_ALL, "\nVENDOR: %s\n", &g.vendor_string);
    printf(c.PRINT_ALL, "RENDERER: %s\n", &g.renderer_string);
    printf(c.PRINT_ALL, "VERSION: %s\n", &g.version_string);
    printf(c.PRINT_ALL, "MAX_TEXTURE_SIZE: %d\n", g.maxTextureSize);
    printf(c.PRINT_ALL, "\nPIXELFORMAT: color(%d-bits) Z(%d-bit) stencil(%d-bits)\n", g.colorBits, g.depthBits, g.stencilBits);
    const screen: [*:0]const u8 = if (c.r_fullscreen.*.integer == 1) "fullscreen" else "windowed";
    printf(c.PRINT_ALL, "MODE: %d, %d x %d %s hz:", c.r_mode.*.integer, g.vidWidth, g.vidHeight, screen);
    if (g.displayFrequency != 0) printf(c.PRINT_ALL, "%d\n", g.displayFrequency) else printf(c.PRINT_ALL, "N/A\n");
    const gamma: [*:0]const u8 = if (g.deviceSupportsGamma != 0) "ramps" else "software";
    printf(c.PRINT_ALL, "GAMMA: %s w/ %d overbright bits\n", gamma, c.tr.overbrightBits);
    printf(c.PRINT_ALL, "CPU: %s\n", cpu.*.string);

    printf(c.PRINT_ALL, "texturemode: %s\n", c.r_textureMode.*.string);
    printf(c.PRINT_ALL, "picmip: %d\n", c.r_picmip.*.integer);
    printf(c.PRINT_ALL, "texture bits: %d\n", c.r_texturebits.*.integer);
    if (c.r_vertexLight.*.integer != 0 or g.hardwareType == c.GLHW_PERMEDIA2) printf(c.PRINT_ALL, "HACK: using vertex lightmap approximation\n");
    if (g.hardwareType == c.GLHW_RAGEPRO) printf(c.PRINT_ALL, "HACK: ragePro approximations\n");
    if (g.hardwareType == c.GLHW_RIVA128) printf(c.PRINT_ALL, "HACK: riva128 approximations\n");
    if (g.smpActive != 0) printf(c.PRINT_ALL, "Using dual processor acceleration\n");
}

// ---- the start -------------------------------------------------------------

/// What the waves of shaders look up
fn makeTables() void {
    const size = c.FUNCTABLE_SIZE;
    const tr = &c.tr;
    for (0..size) |i| {
        const x = cast(f32, i);
        const degrees = x * 360.0 / cast(f32, size - 1);
        tr.sinTable[i] = @floatCast(sin(@as(f64, degrees) * std.math.pi / 180.0));
        tr.squareTable[i] = if (i < size / 2) 1 else -1;
        tr.sawToothTable[i] = x / size;
        tr.inverseSawToothTable[i] = 1 - tr.sawToothTable[i];
        tr.triangleTable[i] = if (i < size / 4)
            x / (size / 4)
        else if (i < size / 2)
            1 - tr.triangleTable[i - size / 4]
        else
            -tr.triangleTable[i - size / 2];
    }
}

/// What the game may put in a frame: the lists, and behind them its polygons
fn frameMemory() *c.backEndData_t {
    const Data = c.backEndData_t;
    const polys = @sizeOf(Data);
    const verts = polys + @sizeOf(c.srfPoly_t) * cast(usize, max_polys);
    const size = verts + @sizeOf(c.polyVert_t) * cast(usize, max_polyverts);
    const memory: [*]u8 = @ptrCast(c.ri.Hunk_Alloc.?(cast(c_int, size), c.h_low).?);
    const data: *Data = @ptrCast(@alignCast(memory));
    data.polys = @ptrCast(@alignCast(memory + polys));
    data.polyVerts = @ptrCast(@alignCast(memory + verts));
    return data;
}

pub export fn R_Init() void {
    const printf = c.ri.Printf.?;
    printf(c.PRINT_ALL, "----- R_Init -----\n");

    @memset(std.mem.asBytes(&c.tr), 0);
    @memset(std.mem.asBytes(&c.backEnd), 0);
    @memset(std.mem.asBytes(&c.tess), 0);
    @memset(std.mem.asBytes(&c.tess.constantColor255), 255);

    makeTables();
    c.R_InitFogTable();
    c.R_NoiseInit();
    register();

    // the most still fits an int, as bytes
    max_polys = std.math.clamp(own("r_maxpolys").*.integer, c.MAX_POLYS, 0x100000);
    max_polyverts = std.math.clamp(own("r_maxpolyverts").*.integer, c.MAX_POLYVERTS, 0x400000);
    c.backEndData[0] = frameMemory();
    c.backEndData[1] = if (c.r_smp.*.integer != 0) frameMemory() else null;
    c.R_ToggleSmpFrame();

    // a map or a connection starts the renderer again and keeps the window
    if (glConfig.vidWidth == 0) {
        c.GLimp_Init();
        glConfig.maxTextureSize = c.UrtGpu_MaxTextureSize();
    }
    c.RHI_InitGPU();
    c.R_InitCommandBuffers();
    gfxInfo();

    c.R_InitImages();
    c.R_InitShaders();
    c.R_InitSkins();
    c.R_ModelInit();
    c.R_InitFreeType();
    printf(c.PRINT_ALL, "----- finished R_Init -----\n");
}

// ---- the end ---------------------------------------------------------------

/// With destroy_window 0 the window and the device stay, for the next start
fn shutdown(destroy_window: c.qboolean) callconv(.c) void {
    c.ri.Printf.?(c.PRINT_ALL, "RE_Shutdown( %i )\n", destroy_window);
    for (commands) |cmd| c.ri.Cmd_RemoveCommand.?(cmd[0]);

    // there are no cvars before the first start
    if (c.r_rhiStats != null and c.r_rhiStats.*.integer != 0) c.RHI_PrintStats();

    if (c.tr.registered != 0) {
        c.R_SyncRenderThread();
        c.R_ShutdownCommandBuffers();
        c.R_DeleteTextures();
    }
    c.R_DoneFreeType();
    if (destroy_window != 0) c.GLimp_Shutdown();
    c.tr.registered = c.qfalse;
}

fn endRegistration() callconv(.c) void {
    c.R_SyncRenderThread();
    c.UrtGpu_KeepAlpha(@intFromBool(needsAlpha()));
    c.R_FindSun();
    c.R_PrepareDraws();
    c.R_PrepareModels();
}

/// Whether a shader blends with the alpha of what was drawn before it
fn needsAlpha() bool {
    for (c.tr.shaders[0..@intCast(@max(c.tr.numShaders, 0))]) |shader| {
        for (shader.*.stages) |stage| {
            if (stage == null) continue;
            const bits = stage.*.stateBits;
            switch (bits & c.GLS_SRCBLEND_BITS) {
                c.GLS_SRCBLEND_DST_ALPHA, c.GLS_SRCBLEND_ONE_MINUS_DST_ALPHA => return true,
                else => {},
            }
            switch (bits & c.GLS_DSTBLEND_BITS) {
                c.GLS_DSTBLEND_DST_ALPHA, c.GLS_DSTBLEND_ONE_MINUS_DST_ALPHA => return true,
                else => {},
            }
        }
    }
    return false;
}

// ---- the client's calls ----------------------------------------------------

/// The renderer's calls for the client, and the client's for the renderer.
/// Null if the two weren't made for each other
pub export fn GetRefAPI(version: c_int, client: *const c.refimport_t) ?*c.refexport_t {
    const calls = struct {
        var re: c.refexport_t = undefined;
    };
    c.ri = client.*;
    if (version != c.REF_API_VERSION) {
        c.ri.Printf.?(c.PRINT_ALL, "Mismatched REF_API_VERSION: expected %i, got %i\n", @as(c_int, c.REF_API_VERSION), version);
        return null;
    }
    calls.re = .{
        .Shutdown = &shutdown,

        .BeginRegistration = &c.RE_BeginRegistration,
        .RegisterModel = &c.RE_RegisterModel,
        .RegisterSkin = &c.RE_RegisterSkin,
        .RegisterShader = &c.RE_RegisterShader,
        .RegisterShaderNoMip = &c.RE_RegisterShaderNoMip,
        .LoadWorld = &c.RE_LoadWorldMap,
        .SetWorldVisData = &c.RE_SetWorldVisData,
        .EndRegistration = &endRegistration,

        .BeginFrame = &c.RE_BeginFrame,
        .EndFrame = &c.RE_EndFrame,

        .MarkFragments = &c.R_MarkFragments,
        .LerpTag = &c.R_LerpTag,
        .ModelBounds = &c.R_ModelBounds,

        .ClearScene = &c.RE_ClearScene,
        .AddRefEntityToScene = &c.RE_AddRefEntityToScene,
        .AddPolyToScene = &c.RE_AddPolyToScene,
        .LightForPoint = &c.R_LightForPoint,
        .AddLightToScene = &c.RE_AddLightToScene,
        .AddAdditiveLightToScene = &c.RE_AddAdditiveLightToScene,
        .RenderScene = &c.RE_RenderScene,

        .SetColor = &c.RE_SetColor,
        .DrawStretchPic = &c.RE_StretchPic,
        .DrawStretchRaw = &c.RE_StretchRaw,
        .UploadCinematic = &c.RE_UploadCinematic,

        .RegisterFont = &c.RE_RegisterFont,
        .RemapShader = &c.R_RemapShader,
        .GetEntityToken = &c.R_GetEntityToken,
        .inPVS = &c.R_inPVS,

        .TakeVideoFrame = &c.RE_TakeVideoFrame,
        .DrawArc = &c.RE_DrawArc,
        .DrawGlow = &c.RE_DrawGlow,
        .DrawArrow = &c.RE_DrawArrow,
    };
    return &calls.re;
}
