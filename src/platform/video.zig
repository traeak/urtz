//! SDL3 window / OpenGL context: replaces code/unix/sdl_glimp.c (GLimp_*).
//!
//! What changed versus the SDL 1.2 code:
//!   * the window and GL context are created first, then the QGL function
//!     table is bound (SDL3 resolves GL entry points per context);
//!   * glConfig.vidWidth/vidHeight come from the real drawable size in
//!     pixels, so HiDPI and any aspect ratio work;
//!   * r_mode -2 = desktop resolution (borderless fullscreen when
//!     r_fullscreen 1); other modes use the closest exclusive mode;
//!   * hardware gamma only on X11 (XF86VidMode, via plat_glue.c). SDL3 has no
//!     gamma ramps; elsewhere the renderer bakes r_gamma into textures.
const std = @import("std");
const c = @import("c");
const eng = @import("engine.zig");
const input = @import("input.zig");
const gpu = @import("../render/gpu.zig");

pub var window: ?*c.SDL_Window = null;
var gl_context: c.SDL_GLContext = null;
var gl_lib_loaded = false;
var alt_gamma = false;
/// r_renderer gpu: the window has no GL context; src/render/gpu.zig owns it.
var gpu_mode = false;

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
        @divTrunc(ver, 1000000), @mod(@divTrunc(ver, 1000), 1000), @mod(ver, 1000),
        eng.cstr(c.SDL_GetCurrentVideoDriver(), "?"),
    });
    return true;
}

// ---- linux_qgl.c hooks ------------------------------------------------------

/// QGL_Init calls this; the library was already loaded by GLimp_Init before
/// the context was created, so just report whether that worked.
export fn Plat_GL_LoadLibrary(name: ?[*:0]const u8) c_int {
    _ = name;
    return @intFromBool(gl_lib_loaded);
}

/// Unloading is owned by GLimp_Shutdown (it must follow context teardown).
export fn Plat_GL_UnloadLibrary() void {}

export fn Plat_GL_GetProcAddress(name: [*:0]const u8) ?*anyopaque {
    const p = c.SDL_GL_GetProcAddress(name);
    return if (p) |f| @ptrCast(@constCast(f)) else null;
}

/// Called once per main-loop iteration (src/sys/unix_main.zig, windows_main.zig): idle when unfocused.
export fn Plat_FrameSleep() void {
    const w = window orelse return;
    const flags = c.SDL_GetWindowFlags(w);
    if (flags & (c.SDL_WINDOW_INPUT_FOCUS | c.SDL_WINDOW_MOUSE_FOCUS) == 0) c.SDL_Delay(16);
    if (flags & (c.SDL_WINDOW_MINIMIZED | c.SDL_WINDOW_OCCLUDED) != 0) c.SDL_Delay(32);
}

// ---- mode setting -----------------------------------------------------------

const ModeResult = enum { ok, invalid_mode };

fn destroyWindow() void {
    gpu.shutdown();
    if (gl_context) |ctx| _ = c.SDL_GL_DestroyContext(ctx);
    gl_context = null;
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

    eng.print("Initializing {s} display\n", .{if (gpu_mode) "SDL GPU" else "OpenGL"});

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

    var colorbits: i32 = eng.cvarInt(eng.r_colorbits);
    if (colorbits == 0) colorbits = 24;
    var depthbits: i32 = eng.cvarInt(eng.r_depthbits);
    if (depthbits == 0) depthbits = 24;
    var stencilbits: i32 = eng.cvarInt(eng.r_stencilbits);

    var tcolorbits: i32 = 0;
    var tdepthbits: i32 = 0;
    var tstencilbits: i32 = 0;

    // Same 16-step fallback as the legacy code: progressively drop colour,
    // depth and stencil precision until the driver gives us a context.
    var i: u32 = 0;
    while (i < 16) : (i += 1) {
        if (i % 4 == 0 and i != 0) {
            switch (i / 4) {
                2 => if (colorbits == 24) {
                    colorbits = 16;
                },
                1 => {
                    if (depthbits == 24) depthbits = 16 else if (depthbits == 16) depthbits = 8;
                    // legacy fallthrough into case 3
                    if (stencilbits == 24) stencilbits = 16 else if (stencilbits == 16) stencilbits = 8;
                },
                3 => if (stencilbits == 24) {
                    stencilbits = 16;
                } else if (stencilbits == 16) {
                    stencilbits = 8;
                },
                else => {},
            }
        }
        tcolorbits = colorbits;
        tdepthbits = depthbits;
        tstencilbits = stencilbits;
        if (i % 4 == 3 and tcolorbits == 24) tcolorbits = 16;
        if (i % 4 == 2) {
            if (tdepthbits == 24) tdepthbits = 16 else if (tdepthbits == 16) tdepthbits = 8;
        }
        if (i % 4 == 1) {
            if (tstencilbits == 24) tstencilbits = 16 else if (tstencilbits == 16) tstencilbits = 8 else tstencilbits = 0;
        }
        const channel: c_int = if (24 <= tcolorbits) 8 else 4;

        if (gpu_mode) {
            if (!createWindowGpu(w, h, mode, fullscreen, display)) return .invalid_mode;
            tcolorbits = 24;
            tdepthbits = 24;
            tstencilbits = 8;
            break;
        }

        _ = c.SDL_GL_ResetAttributes();
        _ = c.SDL_GL_SetAttribute(c.SDL_GL_RED_SIZE, channel);
        _ = c.SDL_GL_SetAttribute(c.SDL_GL_GREEN_SIZE, channel);
        _ = c.SDL_GL_SetAttribute(c.SDL_GL_BLUE_SIZE, channel);
        _ = c.SDL_GL_SetAttribute(c.SDL_GL_DEPTH_SIZE, tdepthbits);
        _ = c.SDL_GL_SetAttribute(c.SDL_GL_STENCIL_SIZE, tstencilbits);
        _ = c.SDL_GL_SetAttribute(c.SDL_GL_DOUBLEBUFFER, 1);
        // No profile/version attributes: the fixed-function renderer needs a
        // compatibility context, which is what drivers hand out by default.

        var flags: c.SDL_WindowFlags = c.SDL_WINDOW_OPENGL | c.SDL_WINDOW_HIGH_PIXEL_DENSITY | c.SDL_WINDOW_HIDDEN;
        if (!fullscreen and eng.cvarInt(eng.r_noborder) == 1) flags |= c.SDL_WINDOW_BORDERLESS;

        const win = c.SDL_CreateWindow(eng.Glue_WindowTitle(), w, h, flags) orelse {
            eng.print("SDL_CreateWindow failed: {s}\n", .{sdlError()});
            continue;
        };
        window = win;

        // r_mode is in pixels: undo HiDPI scaling for windowed modes.
        const density = c.SDL_GetWindowPixelDensity(win);
        if (!fullscreen and 1.0 < density) {
            const fw: f32 = @floatFromInt(w);
            const fh: f32 = @floatFromInt(h);
            _ = c.SDL_SetWindowSize(win, @intFromFloat(@round(fw / density)), @intFromFloat(@round(fh / density)));
        }
        if (eng.cvarInt(eng.r_centerWindow) != 0)
            _ = c.SDL_SetWindowPosition(win, windowpos_centered, windowpos_centered);

        if (fullscreen) {
            var closest: c.SDL_DisplayMode = undefined;
            const refresh: f32 = @floatFromInt(eng.cvarInt(eng.r_displayRefresh));
            if (mode != -2 and c.SDL_GetClosestFullscreenDisplayMode(display, w, h, refresh, false, &closest)) {
                _ = c.SDL_SetWindowFullscreenMode(win, &closest);
            } else {
                _ = c.SDL_SetWindowFullscreenMode(win, null); // borderless desktop
            }
            if (!c.SDL_SetWindowFullscreen(win, true))
                eng.print("SDL_SetWindowFullscreen failed: {s}\n", .{sdlError()});
        }
        _ = c.SDL_ShowWindow(win);
        _ = c.SDL_SyncWindow(win);

        gl_context = c.SDL_GL_CreateContext(win);
        if (gl_context == null) {
            eng.print("SDL_GL_CreateContext failed: {s}\n", .{sdlError()});
            destroyWindow();
            continue;
        }

        const swap = eng.cvarInt(eng.r_swapInterval);
        if (!c.SDL_GL_SetSwapInterval(swap))
            eng.print("r_swapInterval {d} not supported: {s}\n", .{ swap, sdlError() });

        eng.print("Using {d}/{d}/{d} Color bits, {d} depth, {d} stencil display.\n", .{ channel, channel, channel, tdepthbits, tstencilbits });
        break;
    }

    const win = window orelse {
        eng.print("Couldn't get a visual\n", .{});
        return .invalid_mode;
    };

    var pw: c_int = w;
    var ph: c_int = h;
    _ = c.SDL_GetWindowSizeInPixels(win, &pw, &ph);
    const real_aspect: f32 = @as(f32, @floatFromInt(pw)) / @as(f32, @floatFromInt(@max(ph, 1)));
    const is_fs = c.SDL_GetWindowFlags(win) & c.SDL_WINDOW_FULLSCREEN != 0;
    eng.print("...drawable {d}x{d} pixels (aspect {d:.3}){s}\n", .{ pw, ph, real_aspect, if (is_fs) " fullscreen" else "" });
    eng.Glue_SetVideoConfig(pw, ph, real_aspect, @intFromBool(is_fs), tcolorbits, tdepthbits, tstencilbits);

    _ = c.SDL_StartTextInput(win);
    return .ok;
}

/// GPU path: plain window (no SDL_WINDOW_OPENGL), then an SDL GPU device.
fn createWindowGpu(w: c_int, h: c_int, mode: i32, fullscreen: bool, display: c.SDL_DisplayID) bool {
    var flags: c.SDL_WindowFlags = c.SDL_WINDOW_HIGH_PIXEL_DENSITY | c.SDL_WINDOW_HIDDEN;
    if (!fullscreen and eng.cvarInt(eng.r_noborder) == 1) flags |= c.SDL_WINDOW_BORDERLESS;
    const win = c.SDL_CreateWindow(eng.Glue_WindowTitle(), w, h, flags) orelse {
        eng.print("SDL_CreateWindow failed: {s}\n", .{sdlError()});
        return false;
    };
    window = win;
    const density = c.SDL_GetWindowPixelDensity(win);
    if (!fullscreen and 1.0 < density) {
        const fw: f32 = @floatFromInt(w);
        const fh: f32 = @floatFromInt(h);
        _ = c.SDL_SetWindowSize(win, @intFromFloat(@round(fw / density)), @intFromFloat(@round(fh / density)));
    }
    if (eng.cvarInt(eng.r_centerWindow) != 0)
        _ = c.SDL_SetWindowPosition(win, windowpos_centered, windowpos_centered);
    if (fullscreen) {
        var closest: c.SDL_DisplayMode = undefined;
        const refresh: f32 = @floatFromInt(eng.cvarInt(eng.r_displayRefresh));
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
    if (!gpu.init(win, debug, eng.cvarInt(eng.r_swapInterval))) {
        destroyWindow();
        return false;
    }
    return true;
}

/// Load GL, open a window + context at `mode`, bind QGL. Cleans up on failure.
fn startDriverAndSetMode(driver: [:0]const u8, mode: i32, fullscreen: bool) bool {
    if (!initVideo()) return false;

    if (gpu_mode) {
        return switch (setMode(mode, fullscreen)) {
            .ok => true,
            .invalid_mode => false,
        };
    }

    eng.print("...loading {s}:\n", .{driver});
    if (!gl_lib_loaded) {
        // The stock driver name means "let SDL pick" (GLX or EGL as appropriate).
        const default = std.mem.span(eng.Glue_DefaultGLDriver());
        const path: ?[*:0]const u8 = if (driver.len == 0 or std.mem.eql(u8, driver, default)) null else driver.ptr;
        if (!c.SDL_GL_LoadLibrary(path)) {
            eng.print("SDL_GL_LoadLibrary failed: {s}\n", .{sdlError()});
            return false;
        }
        gl_lib_loaded = true;
    }

    switch (setMode(mode, fullscreen)) {
        .ok => {},
        .invalid_mode => {
            eng.print("...WARNING: could not set the given mode ({d})\n", .{mode});
            return false;
        },
    }

    if (eng.QGL_Init(driver.ptr) == 0) {
        eng.print("QGL_Init failed\n", .{});
        eng.QGL_Shutdown();
        destroyWindow();
        return false;
    }
    if (eng.Glue_GL_CheckSoftware(driver.ptr) == 0) {
        eng.QGL_Shutdown();
        destroyWindow();
        return false;
    }
    return true;
}

fn initGamma() void {
    const drv = std.mem.span(eng.cstr(c.SDL_GetCurrentVideoDriver(), ""));
    if (eng.cvarInt(eng.r_ignorehwgamma) == 0 and std.mem.eql(u8, drv, "x11") and eng.Glue_AltGammaInit() != 0) {
        alt_gamma = true;
        eng.Glue_GL_SetDeviceGamma(1);
        return;
    }
    alt_gamma = false;
    eng.Glue_GL_SetDeviceGamma(0);
    eng.print("...no hardware gamma on \"{s}\"; r_gamma is applied to textures (needs vid_restart)\n", .{drv});
}

// ---- GLimp_* -----------------------------------------------------------------

export fn GLimp_Init() void {
    _ = eng.Cvar_Get("r_allowSoftwareGL", "0", eng.CVAR_LATCH);
    const prev = eng.Cvar_Get("r_previousglDriver", "", eng.CVAR_ROM);

    eng.InitSig();
    input.IN_Init();

    // The UI may have changed r_glDriver; the renderer can't switch on the fly.
    if (eng.cvarStr(prev).len != 0) eng.Cvar_Set("r_glDriver", eng.Glue_CvarString(prev));

    const driver = eng.cvarStr(eng.r_glDriver);
    const mode = eng.cvarInt(eng.r_mode);
    const fullscreen = eng.cvarInt(eng.r_fullscreen) != 0;

    const renderer = eng.cvarStr(eng.Cvar_Get("r_renderer", "gpu", eng.CVAR_ARCHIVE | eng.CVAR_LATCH));
    gpu_mode = std.ascii.eqlIgnoreCase(renderer, "gpu");
    if (gpu_mode) {
        if (startDriverAndSetMode(driver, mode, fullscreen) or (mode != 3 and startDriverAndSetMode(driver, 3, fullscreen))) {
            eng.Glue_GPU_FinishInit(gpu.driverName());
            // gamma ramps are applied by the present shader
            eng.Glue_GL_SetDeviceGamma(1);
            eng.InitSig();
            return;
        }
        eng.print("...SDL GPU renderer unavailable, falling back to OpenGL\n", .{});
        gpu_mode = false;
    }

    if (!startDriverAndSetMode(driver, mode, fullscreen)) {
        if (mode == 3 or !startDriverAndSetMode(driver, 3, fullscreen)) {
            shutdownVideo();
            eng.fatal("GLimp_Init() - could not load OpenGL subsystem\n", .{});
        }
    }

    eng.Glue_GL_FinishInit();
    initGamma();
    eng.InitSig(); // legacy: SDL/GL init may have touched handlers
}

fn shutdownVideo() void {
    destroyWindow();
    if (gl_lib_loaded) c.SDL_GL_UnloadLibrary();
    gl_lib_loaded = false;
    if (c.SDL_WasInit(c.SDL_INIT_VIDEO) != 0) c.SDL_QuitSubSystem(c.SDL_INIT_VIDEO);
}

export fn GLimp_Shutdown() void {
    input.IN_Shutdown();
    if (alt_gamma) eng.Glue_AltGammaRestore();
    alt_gamma = false;
    eng.QGL_Shutdown();
    shutdownVideo();
    eng.Glue_GL_ClearState();
}

export fn GLimp_EndFrame() void {
    const win = window orelse return;

    if (gpu_mode) {
        gpu.endFrame();
    } else if (std.ascii.eqlIgnoreCase(eng.cvarStr(eng.r_drawBuffer), "GL_FRONT") == false)
        _ = c.SDL_GL_SwapWindow(win);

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

    if (!gpu_mode) eng.QGL_EnableLogging(eng.cvarInt(eng.r_logFile));
}

export fn GLimp_SetGamma(red: [*]u8, green: [*]u8, blue: [*]u8) void {
    if (gpu_mode) {
        gpu.setGamma(red, green, blue);
        return;
    }
    if (!alt_gamma) return;
    eng.Glue_AltGammaSet(eng.cvarFloat(eng.Cvar_Get("r_gamma", "1.0", 0)));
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
