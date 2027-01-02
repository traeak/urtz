//! SDL3 window and GPU device: replaces code/unix/sdl_glimp.c (GLimp_*).
//!
//! What changed versus the SDL 1.2 code:
//!   * there is no OpenGL: SDL's GPU API draws through Vulkan, Metal or
//!     Direct3D 12 (src/render/gpu.zig owns the device);
//!   * glConfig.vidWidth/vidHeight come from the real drawable size in
//!     pixels, so HiDPI and any aspect ratio work;
//!   * r_mode -2 = desktop resolution (borderless fullscreen when
//!     r_fullscreen 1); other modes use the closest exclusive mode;
//!   * gamma is applied by the shader that presents the frame, so it
//!     changes the game's window only and works everywhere.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("c");
const eng = @import("engine.zig");
const input = @import("input.zig");
const gpu = @import("../render/gpu.zig");
const card_clock = @import("card_clock.zig");
const preset = @import("../qcommon/preset.zig");

pub var window: ?*c.SDL_Window = null;

const windowpos_centered: c_int = @bitCast(@as(c_uint, 0x2FFF0000));

fn sdlError() [*:0]const u8 {
    return c.SDL_GetError();
}

fn initVideo() bool {
    if (c.SDL_WasInit(c.SDL_INIT_VIDEO) != 0) return true;
    // The engine installs its own handlers (InitSig); don't let SDL replace them.
    _ = c.SDL_SetHint(c.SDL_HINT_NO_SIGNAL_HANDLERS, "1");
    eng.print("Calling SDL_InitSubSystem(SDL_INIT_VIDEO)...\n", .{});
    if (!c.SDL_InitSubSystem(c.SDL_INIT_VIDEO)) {
        eng.print("SDL_InitSubSystem(SDL_INIT_VIDEO) failed: {s}\n", .{sdlError()});
        return false;
    }
    const ver = c.SDL_GetVersion();
    eng.print("SDL {d}.{d}.{d} initialized, video driver \"{s}\"\n", .{
        @divTrunc(ver, 1000000),                      @mod(@divTrunc(ver, 1000), 1000), @mod(ver, 1000),
        eng.cstr(c.SDL_GetCurrentVideoDriver(), "?"),
    });
    return true;
}

/// Called once per main-loop iteration (src/sys/unix_main.zig, windows_main.zig): idle when unfocused.
export fn Plat_FrameSleep() void {
    const w = window orelse return;
    const flags = c.SDL_GetWindowFlags(w);
    const away = flags & (c.SDL_WINDOW_INPUT_FOCUS | c.SDL_WINDOW_MOUSE_FOCUS) == 0;
    const unseen = flags & (c.SDL_WINDOW_MINIMIZED | c.SDL_WINDOW_OCCLUDED) != 0;
    if (away) c.SDL_Delay(16);
    if (unseen) c.SDL_Delay(32);
    plat_idle = @intFromBool(away or unseen);
}

/// Whether it did so for the last frame (src/client/fpslog.zig)
export var plat_idle: c_int = 0;

var faster: ?*eng.Cvar = null;

/// The end of each of the client's frames: whether a match is played (r_fasterResponse)
export fn Plat_Playing(playing: c_int) void {
    if (!card_clock.can) return;
    if (faster == null) faster = eng.Cvar_Get("r_fasterResponse", "0", eng.CVAR_ARCHIVE);
    const on = eng.cvarInt(faster) != 0;
    const seen = if (window) |w| c.SDL_GetWindowFlags(w) & c.SDL_WINDOW_INPUT_FOCUS != 0 else false;
    switch (card_clock.frame(on, playing != 0 and seen, gpu.cardName())) {
        .same => {},
        .held => eng.print("Faster Response: the graphics card keeps its clock up\n", .{}),
        .let_go => eng.print("Faster Response: the graphics card chooses its clock again\n", .{}),
        .failed => eng.print("Faster Response: not with this graphics card, or another program has its clock\n", .{}),
    }
}

/// Sleeps, but for what the graphics have to do in between.  (SDL sees to it
/// that Windows does so by the millisecond.)
export fn Plat_Wait(msec: c_int) void {
    if (0 < msec) gpu.wait(msec);
}

// ---- mode setting -----------------------------------------------------------

const ModeResult = enum { ok, invalid_mode };

fn destroyWindow() void {
    card_clock.release();
    gpu.shutdown();
    if (window) |w| c.SDL_DestroyWindow(w);
    window = null;
}

fn setMode(mode_in: i32, fullscreen_in: bool) ModeResult {
    var fullscreen = fullscreen_in;
    const mode = mode_in;

    if (fullscreen and input.noGrab()) {
        eng.print("Fullscreen not allowed with in_nograb 1\n", .{});
        eng.Cvar_Set("r_fullscreen", "0");
        eng.Glue_CvarClearModified(eng.r_fullscreen);
        fullscreen = false;
    }

    eng.print("Initializing SDL GPU display\n", .{});

    var w: c_int = 0;
    var h: c_int = 0;
    var aspect: f32 = 1;
    const display = c.SDL_GetPrimaryDisplay();
    if (mode == -2) {
        const dm = c.SDL_GetDesktopDisplayMode(display) orelse {
            eng.print("...setting mode -2: no desktop mode: {s}\n", .{sdlError()});
            return .invalid_mode;
        };
        w = dm.*.w;
        h = dm.*.h;
        eng.print("...setting mode -2 (desktop): {d} {d}\n", .{ w, h });
    } else {
        if (eng.Glue_GetModeInfo(mode, &w, &h, &aspect) == 0) {
            eng.print("...setting mode {d}: invalid mode\n", .{mode});
            return .invalid_mode;
        }
        eng.print("...setting mode {d}: {d} {d}\n", .{ mode, w, h });
    }

    if (!createWindow(w, h, mode, fullscreen, display)) return .invalid_mode;
    const win = window.?;

    var pw: c_int = w;
    var ph: c_int = h;
    _ = c.SDL_GetWindowSizeInPixels(win, &pw, &ph);
    const real_aspect: f32 = cast(f32, pw) / cast(f32, @max(ph, 1));
    const is_fs = c.SDL_GetWindowFlags(win) & c.SDL_WINDOW_FULLSCREEN != 0;
    eng.print("...drawable {d}x{d} pixels (aspect {d:.3}){s}\n", .{ pw, ph, real_aspect, if (is_fs) " fullscreen" else "" });
    eng.Glue_SetVideoConfig(pw, ph, real_aspect, @intFromBool(is_fs), 24, 24, 8);

    _ = c.SDL_StartTextInput(win);
    return .ok;
}

/// A window, then an SDL GPU device for it. Cleans up on failure.
fn createWindow(w: c_int, h: c_int, mode: i32, fullscreen: bool, display: c.SDL_DisplayID) bool {
    var flags: c.SDL_WindowFlags = c.SDL_WINDOW_HIGH_PIXEL_DENSITY | c.SDL_WINDOW_HIDDEN;
    if (!fullscreen and eng.cvarInt(eng.r_noborder) == 1) flags |= c.SDL_WINDOW_BORDERLESS;
    const win = c.SDL_CreateWindow(eng.Glue_WindowTitle(), w, h, flags) orelse {
        eng.print("SDL_CreateWindow failed: {s}\n", .{sdlError()});
        return false;
    };
    window = win;
    const density = c.SDL_GetWindowPixelDensity(win);
    if (!fullscreen and 1.0 < density) {
        const fw: f32 = cast(f32, w);
        const fh: f32 = cast(f32, h);
        _ = c.SDL_SetWindowSize(win, cast(c_int, @round(fw / density)), cast(c_int, @round(fh / density)));
    }
    if (eng.cvarInt(eng.r_centerWindow) != 0)
        _ = c.SDL_SetWindowPosition(win, windowpos_centered, windowpos_centered);
    if (fullscreen) {
        var closest: c.SDL_DisplayMode = undefined;
        const refresh: f32 = cast(f32, eng.cvarInt(eng.r_displayRefresh));
        if (mode != -2 and c.SDL_GetClosestFullscreenDisplayMode(display, w, h, refresh, false, &closest)) {
            _ = c.SDL_SetWindowFullscreenMode(win, &closest);
        } else {
            _ = c.SDL_SetWindowFullscreenMode(win, null);
        }
        if (!c.SDL_SetWindowFullscreen(win, true))
            eng.print("SDL_SetWindowFullscreen failed: {s}\n", .{sdlError()});
    }
    _ = c.SDL_ShowWindow(win);
    _ = c.SDL_SyncWindow(win);

    const debug = eng.cvarInt(eng.Cvar_Get("r_gpuDebug", "0", eng.CVAR_ARCHIVE | eng.CVAR_LATCH)) != 0;
    // smoother edges: 2, 4 or 8 samples a pixel
    const multisample = eng.cvarInt(eng.Cvar_Get("r_ext_multisample", "0", eng.CVAR_ARCHIVE | eng.CVAR_LATCH));
    // and with it, smooth edges for fences, grates and leaves
    const coverage = eng.cvarInt(eng.Cvar_Get("r_alphaToCoverage", "1", eng.CVAR_ARCHIVE | eng.CVAR_LATCH)) != 0;
    // everything drawn with more pixels, up to twice as many each way, and averaged
    // down; below 1 the world with fewer, and enlarged
    const supersample = eng.cvarFloat(eng.Cvar_Get("r_supersample", "1", eng.CVAR_ARCHIVE | eng.CVAR_LATCH));
    if (!gpu.init(win, debug, eng.cvarInt(eng.r_swapInterval), multisample, coverage, supersample)) {
        destroyWindow();
        return false;
    }
    return true;
}

// ---- the preset of the graphics settings ----------------------------------------

const Cvars = struct {
    pub fn get(_: Cvars, name: [:0]const u8) ?[]const u8 {
        return if (eng.Cvar_FindVar(name) == null) null else std.mem.span(eng.Cvar_VariableString(name));
    }
    pub fn set(_: Cvars, name: [:0]const u8, value: [:0]const u8) void {
        eng.Cvar_Set(name, value);
    }
};

fn checkPreset() void {
    if (preset.check(Cvars{}))
        eng.print("Graphics settings: {s}; vid_restart for all of them\n", .{if (Cvars.get(.{}, preset.own).?.len != 0) "low" else "your own"});
}

/// What the preset needs to be there, before the window is made
fn initPreset() void {
    _ = eng.Cvar_Get(preset.preset, "0", eng.CVAR_ARCHIVE);
    _ = eng.Cvar_Get(preset.own, "", eng.CVAR_ARCHIVE);
    // the only one whose default isn't the preset's (gpu.zig makes it later)
    _ = eng.Cvar_Get("r_fastGamma", "0", eng.CVAR_ARCHIVE);
    checkPreset();
}

// ---- GLimp_* -----------------------------------------------------------------

export fn GLimp_Init() void {
    const renderer = std.mem.span(eng.Cvar_VariableString("r_renderer"));
    if (renderer.len != 0 and !std.ascii.eqlIgnoreCase(renderer, "gpu"))
        eng.print("r_renderer \"{s}\" is ignored: the OpenGL renderer is gone, SDL GPU draws everything\n", .{renderer});

    initPreset();
    eng.InitSig();
    input.IN_Init();

    const mode = eng.cvarInt(eng.r_mode);
    const fullscreen = eng.cvarInt(eng.r_fullscreen) != 0;
    if (!start(mode, fullscreen) and (mode == 3 or !start(3, fullscreen))) {
        shutdownVideo();
        eng.fatal("GLimp_Init() - could not open a window with a Vulkan, Metal or Direct3D 12 device.\nThe lines above say what failed; the graphics driver may need installing or updating.\n", .{});
    }
    eng.Glue_GPU_FinishInit(gpu.driverName());
    eng.InitSig(); // legacy: SDL or the driver may have touched the handlers
}

fn start(mode: i32, fullscreen: bool) bool {
    return initVideo() and setMode(mode, fullscreen) == .ok;
}

fn shutdownVideo() void {
    destroyWindow();
    // On X11 the connection stays, for the next window or until the process
    // ends.  As libX11 (1.8.14) closes one, it goes through the events it has
    // done with, to free what belongs to them, and those it had no use for hold
    // whatever was in that memory before.  The graphics driver (AMDVLK,
    // not RADV) seems to leave such events, and one in 128 of them looked like
    // one of the mouse's: then it freed memory that wasn't its own.
    if (c.SDL_GetCurrentVideoDriver()) |driver| {
        if (std.mem.eql(u8, std.mem.span(driver), "x11")) return;
    }
    if (c.SDL_WasInit(c.SDL_INIT_VIDEO) != 0) c.SDL_QuitSubSystem(c.SDL_INIT_VIDEO);
}

export fn GLimp_Shutdown() void {
    input.IN_Shutdown();
    shutdownVideo();
    eng.Glue_ClearState();
}

export fn GLimp_EndFrame() void {
    const win = window orelse return;

    gpu.endFrame();
    checkPreset();

    if (eng.cvarInt(eng.r_minimize) != 0) {
        input.releaseMouse();
        _ = c.SDL_MinimizeWindow(win);
        eng.Cvar_Set("r_minimize", "0");
    }

    if (eng.Glue_CvarModified(eng.r_fullscreen) != 0) {
        const want = eng.cvarInt(eng.r_fullscreen) != 0;
        const have = c.SDL_GetWindowFlags(win) & c.SDL_WINDOW_FULLSCREEN != 0;
        // Toggling can change the drawable size, so always rebuild the
        // renderer rather than flipping the window behind its back.
        if (want != have) eng.Cbuf_AddText("vid_restart\n");
        eng.Glue_CvarClearModified(eng.r_fullscreen);
    }
}

export fn GLimp_SetGamma(red: [*]u8, green: [*]u8, blue: [*]u8) void {
    gpu.setGamma(red, green, blue);
}

// SMP render thread: never supported on this platform (r_smp is refused).
export fn GLimp_SpawnRenderThread(function: ?*const fn () callconv(.c) void) c_int {
    _ = function;
    return 0;
}
export fn GLimp_RendererSleep() ?*anyopaque {
    return null;
}
export fn GLimp_FrontEndSleep() void {}
export fn GLimp_WakeRenderer(data: ?*anyopaque) void {
    _ = data;
}
