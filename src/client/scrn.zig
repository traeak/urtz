//! The screen: Zig replacement for code/client/cl_scrn.c.  Draws through
//! the renderer at the 640x480 virtual screen (scaled to the real one):
//! pictures, filled boxes, the character set's chars and strings with
//! their colour codes and drop shadow; the demo recording notice, the
//! clock and the kill spree's skulls; the debug graph; and each frame,
//! what the connection state calls for (the cinematic, the menus, the
//! connect screen, the cgame's view) under the menus and the console.
//! The client state comes from code/client/client.h, translated by
//! build.zig.
//!
//! The same as the C, which src/client/scrn_test.zig compares against
//! (code/client/cl_scrn.c with this bug fixed the same way):
//!  - The debug graph took each value % graphheight: at 0 a division by
//!    zero, at -1 a value past an int's range trapped too.  A graph under
//!    one pixel high draws its background only.
//!
//! Known and not fixed (the same in both): SCR_UpdateScreen's guard
//! against being called from itself never fires (it sets its count back
//! to 1 on the way in); and a float past an int's range becomes what x86
//! makes it, INT_MIN.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");
const hints = @import("hints.zig");
const hideview = @import("hideview.zig");
const fpslog = @import("fpslog.zig");
const graph = @import("graph.zig");
/// (not in the tests against the C, which has no hints)
const with_hints = !@import("builtin").is_test;

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern var time_frontend: c_int;
extern var time_backend: c_int;

const SMALLCHAR_WIDTH = c.SMALLCHAR_WIDTH;
const SMALLCHAR_HEIGHT = c.SMALLCHAR_HEIGHT;
const BIGCHAR_WIDTH = c.BIGCHAR_WIDTH;

export var scr_initialized: c.qboolean = c.qfalse;
export var cl_timegraph: [*c]c.cvar_t = null;
export var cl_debuggraph: [*c]c.cvar_t = null;
export var cl_graphheight: [*c]c.cvar_t = null;
export var cl_graphscale: [*c]c.cvar_t = null;
export var cl_graphshift: [*c]c.cvar_t = null;
export var cl_drawClock: [*c]c.cvar_t = null;
export var cl_demoBlink: [*c]c.cvar_t = null;
export var cl_drawSpree: [*c]c.cvar_t = null;

/// A float as an int, where x86 puts it (INT_MIN past an int's range)
fn cvtt(f: f32) c_int {
    if (std.math.isNan(f)) return std.math.minInt(c_int);
    if (2147483648.0 <= f or f < -2147483648.0) return std.math.minInt(c_int);
    return cast(c_int, f);
}

fn float(i: c_int) f32 {
    return cast(f32, i);
}

fn stretch(x: f32, y: f32, w: f32, h: f32, s1: f32, t1: f32, s2: f32, t2: f32, shader: c.qhandle_t) void {
    c.re.DrawStretchPic.?(x, y, w, h, s1, t1, s2, t2, shader);
}

/// SCR_DrawNamedPic: a picture by name, at 640x480
export fn SCR_DrawNamedPic(x_in: f32, y_in: f32, width_in: f32, height_in: f32, picname: [*c]const u8) void {
    var x = x_in;
    var y = y_in;
    var width = width_in;
    var height = height_in;
    if (width == 0 or height == 0) {
        Com_DPrintf("SCR_DrawNamedPic: invalid picture size for '%s' (width=%f, height=%f)", picname, @as(f64, width), @as(f64, height));
        return;
    }
    const shader = c.re.RegisterShader.?(picname);
    SCR_AdjustFrom640(&x, &y, &width, &height);
    stretch(x, y, width, height, 0, 0, 1, 1, shader);
}

/// SCR_AdjustFrom640: from the 640x480 screen to the real one
export fn SCR_AdjustFrom640(x: ?*f32, y: ?*f32, w: ?*f32, h: ?*f32) void {
    const xscale: f32 = cast(f32, cast(f64, c.cls.glconfig.vidWidth) / 640.0);
    const yscale: f32 = cast(f32, cast(f64, c.cls.glconfig.vidHeight) / 480.0);
    if (x) |p| p.* *= xscale;
    if (y) |p| p.* *= yscale;
    if (w) |p| p.* *= xscale;
    if (h) |p| p.* *= yscale;
}

/// SCR_FillRect: a box of the colour, at 640x480
export fn SCR_FillRect(x_in: f32, y_in: f32, width_in: f32, height_in: f32, color: [*c]const f32) void {
    var x = x_in;
    var y = y_in;
    var width = width_in;
    var height = height_in;
    c.re.SetColor.?(color);
    SCR_AdjustFrom640(&x, &y, &width, &height);
    stretch(x, y, width, height, 0, 0, 0, 0, c.cls.whiteShader);
    c.re.SetColor.?(null);
}

/// SCR_DrawPic: a picture, at 640x480
export fn SCR_DrawPic(x_in: f32, y_in: f32, width_in: f32, height_in: f32, shader: c.qhandle_t) void {
    var x = x_in;
    var y = y_in;
    var width = width_in;
    var height = height_in;
    SCR_AdjustFrom640(&x, &y, &width, &height);
    stretch(x, y, width, height, 0, 0, 1, 1, shader);
}

/// The character set's cell for a char: its corner and size
const Cell = struct { s: f32, t: f32 };
fn cell(ch: c_int) Cell {
    const row = ch >> 4;
    const col = ch & 15;
    return .{ .s = cast(f32, cast(f64, col) * 0.0625), .t = cast(f32, cast(f64, row) * 0.0625) };
}

/// SCR_DrawChar: a char of the size, at 640x480
fn drawChar(x: c_int, y: c_int, size: f32, ch_in: c_int) void {
    const ch = ch_in & 255;
    if (ch == ' ') return;
    if (float(y) < -size) return;
    var ax = float(x);
    var ay = float(y);
    var aw = size;
    var ah = size;
    SCR_AdjustFrom640(&ax, &ay, &aw, &ah);
    const k = cell(ch);
    stretch(ax, ay, aw, ah, k.s, k.t, k.s + 0.0625, k.t + 0.0625, c.cls.charSetShader);
}

/// SCR_DrawSmallChar: a small char, at the real screen's size
export fn SCR_DrawSmallChar(x: c_int, y: c_int, ch_in: c_int) void {
    const ch = ch_in & 255;
    if (ch == ' ') return;
    if (y < -SMALLCHAR_HEIGHT) return;
    const k = cell(ch);
    stretch(float(x), float(y), SMALLCHAR_WIDTH, SMALLCHAR_HEIGHT, k.s, k.t, k.s + 0.0625, k.t + 0.0625, c.cls.charSetShader);
}

fn isColorString(p: [*c]const u8) bool {
    return p[0] == c.Q_COLOR_ESCAPE and p[1] != 0 and '0' <= p[1] and p[1] <= '9';
}

/// A C char's value: signed, as the C passes it on
fn sc(b: u8) c_int {
    return @as(i8, @bitCast(b));
}

/// The string's chars of the size, its colour codes changing the colour
/// (kept at setColor's alpha) unless forceColor; at x + dx, y + dx
fn drawColoured(x: c_int, y: c_int, dx: c_int, size: f32, string: [*c]const u8, setColor: [*c]f32, forceColor: c.qboolean, small: bool) void {
    var s = string;
    var xx = x;
    c.re.SetColor.?(setColor);
    while (s[0] != 0) {
        if (isColorString(s)) {
            if (forceColor == 0) {
                var color: [4]f32 = c.g_color_table[cast(usize, @rem(@as(c_int, s[1]) - '0', 10))];
                color[3] = setColor[3];
                c.re.SetColor.?(&color);
            }
            s += 2;
            continue;
        }
        if (small) {
            SCR_DrawSmallChar(xx, y, sc(s[0]));
            xx +%= SMALLCHAR_WIDTH;
        } else {
            drawChar(xx +% dx, y +% dx, size, sc(s[0]));
            xx = cvtt(float(xx) + size);
        }
        s += 1;
    }
    c.re.SetColor.?(null);
}

/// SCR_DrawStringExt: a string with its drop shadow, at 640x480
export fn SCR_DrawStringExt(x: c_int, y: c_int, size: f32, string: [*c]const u8, setColor: [*c]f32, forceColor: c.qboolean) void {
    // the drop shadow
    var color = [4]f32{ 0, 0, 0, setColor[3] };
    c.re.SetColor.?(&color);
    var s = string;
    var xx = x;
    while (s[0] != 0) {
        if (isColorString(s)) {
            s += 2;
            continue;
        }
        drawChar(xx +% 1, y +% 1, size, sc(s[0]));
        xx = cvtt(float(xx) + size);
        s += 1;
    }
    // the coloured text
    drawColoured(x, y, 0, size, string, setColor, forceColor, false);
}

/// SCR_DrawStringExtNoShadow
export fn SCR_DrawStringExtNoShadow(x: c_int, y: c_int, size: f32, string: [*c]const u8, setColor: [*c]f32, forceColor: c.qboolean) void {
    drawColoured(x, y, 0, size, string, setColor, forceColor, false);
}

export fn SCR_DrawBigString(x: c_int, y: c_int, s: [*c]const u8, alpha: f32) void {
    var color = [4]f32{ 1.0, 1.0, 1.0, alpha };
    SCR_DrawStringExt(x, y, BIGCHAR_WIDTH, s, &color, c.qfalse);
}

export fn SCR_DrawBigStringColor(x: c_int, y: c_int, s: [*c]const u8, color: [*c]f32) void {
    SCR_DrawStringExt(x, y, BIGCHAR_WIDTH, s, color, c.qtrue);
}

/// SCR_DrawSmallStringExt: small chars, at the real screen's size
export fn SCR_DrawSmallStringExt(x: c_int, y: c_int, string: [*c]const u8, setColor: [*c]f32, forceColor: c.qboolean) void {
    drawColoured(x, y, 0, SMALLCHAR_WIDTH, string, setColor, forceColor, true);
}

/// SCR_Strlen: the chars, less the colour codes
fn strlenNoColor(str: [*c]const u8) c_int {
    var s = str;
    var count: c_int = 0;
    while (s[0] != 0) {
        if (isColorString(s)) {
            s += 2;
        } else {
            count +%= 1;
            s += 1;
        }
    }
    return count;
}

export fn SCR_GetSmallStringWidth(str: [*c]const u8) c_int {
    return strlenNoColor(str) *% SMALLCHAR_WIDTH;
}

export fn SCR_GetBigStringWidth(str: [*c]const u8) c_int {
    return strlenNoColor(str) *% BIGCHAR_WIDTH;
}

// ---- custom drawing ---------------------------------------------------------

/// SCR_DrawDemoRecording: [RECORDING][nKB] at the top, blinking
export fn SCR_DrawDemoRecording() void {
    if (c.clc.demorecording == 0) return;
    if (c.clc.spDemoRecording == 0) {} else return;
    const pos = c.FS_FTell(c.clc.demofile);
    var string: [1024]u8 = undefined;
    const blink = ((c.cls.realtime >> 10) & 1) != 0 or cl_demoBlink.*.integer == 0;
    c.Com_sprintf(&string, string.len, "%s[%sRECORDING%s][%s%iKB%s]", c.S_COLOR_WHITE, if (blink) c.S_COLOR_RED else c.S_COLOR_WHITE, c.S_COLOR_WHITE, c.S_COLOR_YELLOW, @divTrunc(pos, 1024), c.S_COLOR_WHITE);
    SCR_DrawStringExt(320 - @divTrunc(SCR_GetSmallStringWidth(&string), 2), 4, SMALLCHAR_WIDTH, &string, &c.g_color_table[7], c.qfalse);
}

/// SCR_DrawClock
export fn SCR_DrawClock() void {
    if (c.Cvar_VariableValue("cl_drawClock") == 0) return;
    if (c.Cvar_VariableValue("cg_draw2D") == 0) return;
    if (c.Cvar_VariableValue("cl_paused") != 0) return;
    var now: c.qtime_t = undefined;
    _ = c.Com_RealTime(&now);
    var string: [16]u8 = undefined;
    c.Com_sprintf(&string, string.len, "%02i:%02i:%02i", now.tm_hour, now.tm_min, now.tm_sec);
    SCR_DrawStringExt(320 - @divTrunc(SCR_GetSmallStringWidth(&string), 2), 15, SMALLCHAR_WIDTH, &string, &c.g_color_table[7], c.qtrue);
}

/// SCR_DrawSpree: a skull a kill, 12 at most, at the bottom
export fn SCR_DrawSpree() void {
    const ps = &c.cl.snap.ps;
    if (ps.persistant[c.PERS_TEAM] == c.TEAM_SPECTATOR or 4 < ps.pm_type or
        c.cl_paused.*.value != 0 or cl_drawSpree.*.integer == 0 or ps.clientNum != c.clc.clientNum or
        c.Cvar_VariableIntegerValue("cg_draw2d") == 0) return;
    const y = 450;
    const spacing = 2;
    const size = 20;
    const max = 12;
    const n = c.cl.spreeCount;
    const width = size *% n +% spacing *% (n -% 1);
    var x = 320 -% @divTrunc(width, 2);
    var i: c_int = 0;
    while (i < cvtt(c.Com_Clamp(0, max, float(n)))) : (i += 1) {
        SCR_DrawNamedPic(float(x), y, size, size, "skull.tga");
        x +%= spacing + size;
    }
}

// ---- the debug graph --------------------------------------------------------

const GraphSample = extern struct { value: f32, color: c_int };
pub var current: c_int = 0;
pub var values: [1024]GraphSample = std.mem.zeroes([1024]GraphSample);

export fn SCR_DebugGraph(value: f32, color: c_int) void {
    values[cast(usize, current & 1023)] = .{ .value = value, .color = color };
    current +%= 1;
}

/// SCR_DrawDebugGraph: a pixel wide bar a sample, newest on the right
export fn SCR_DrawDebugGraph() void {
    const w = c.cls.glconfig.vidWidth;
    const x: c_int = 0;
    const y = c.cls.glconfig.vidHeight;
    const height = cl_graphheight.*.integer;
    c.re.SetColor.?(&c.g_color_table[0]);
    stretch(float(x), float(y -% height), float(w), float(height), 0, 0, 0, 0, c.cls.whiteShader);
    c.re.SetColor.?(null);
    if (height < 1) return; // (see the header)
    var a: c_int = 0;
    while (a < w) : (a += 1) {
        const i = (current -% 1 -% a +% 1024) & 1023;
        var v = values[cast(usize, i)].value;
        v = v * float(cl_graphscale.*.integer) + float(cl_graphshift.*.integer);
        if (v < 0) v += float(height *% (1 +% cvtt(-v / float(height))));
        const h = @rem(cvtt(v), height);
        stretch(float(x +% w -% 1 -% a), float(y -% h), 1, float(h), 0, 0, 0, 0, c.cls.whiteShader);
    }
}

export fn SCR_Init() void {
    cl_timegraph = c.Cvar_Get("timegraph", "0", c.CVAR_CHEAT);
    cl_debuggraph = c.Cvar_Get("debuggraph", "0", c.CVAR_CHEAT);
    cl_graphheight = c.Cvar_Get("graphheight", "32", c.CVAR_CHEAT);
    cl_graphscale = c.Cvar_Get("graphscale", "1", c.CVAR_CHEAT);
    cl_graphshift = c.Cvar_Get("graphshift", "0", c.CVAR_CHEAT);
    cl_drawClock = c.Cvar_Get("cl_drawClock", "0", c.CVAR_ARCHIVE);
    cl_demoBlink = c.Cvar_Get("cl_demoBlink", "1", c.CVAR_ARCHIVE);
    cl_drawSpree = c.Cvar_Get("cl_drawSpree", "1", c.CVAR_ARCHIVE);
    if (with_hints) hints.init();
    if (with_hints) fpslog.init();
    if (with_hints) graph.init();
    scr_initialized = c.qtrue;
}

/// SCR_DrawScreenField: a frame (twice for stereo, an eye each)
export fn SCR_DrawScreenField(stereoFrame: c.stereoFrame_t) void {
    c.re.BeginFrame.?(stereoFrame);
    const g = &c.cls.glconfig;
    // a screen wider than 4:3 is cleared at the sides, but for the game's view
    if (c.cls.state != c.CA_ACTIVE and c.cls.state != c.CA_CINEMATIC) {
        if (g.vidHeight *% 640 < g.vidWidth *% 480) {
            c.re.SetColor.?(&c.g_color_table[0]);
            stretch(0, 0, float(g.vidWidth), float(g.vidHeight), 0, 0, 0, 0, c.cls.whiteShader);
            c.re.SetColor.?(null);
        }
    }
    if (c.uivm == null) {
        Com_DPrintf("draw screen without UI loaded\n");
        return;
    }
    // nothing under a menu that covers the screen
    if (c.VM_Call(c.uivm, c.UI_IS_FULLSCREEN) == 0) {
        switch (c.cls.state) {
            c.CA_CINEMATIC => c.SCR_DrawCinematic(),
            c.CA_DISCONNECTED => {
                // the menu up
                c.S_StopAllSounds();
                _ = c.VM_Call(c.uivm, c.UI_SET_ACTIVE_MENU, c.UIMENU_MAIN);
            },
            c.CA_CONNECTING, c.CA_CHALLENGING, c.CA_CONNECTED => {
                // the connect screen, its time brought up to date
                _ = c.VM_Call(c.uivm, c.UI_REFRESH, c.cls.realtime);
                _ = c.VM_Call(c.uivm, c.UI_DRAW_CONNECT_SCREEN, c.qfalse);
            },
            c.CA_LOADING, c.CA_PRIMED => {
                // the loading screen, and over it the connect screen
                c.CL_CGameRendering(stereoFrame);
                _ = c.VM_Call(c.uivm, c.UI_REFRESH, c.cls.realtime);
                _ = c.VM_Call(c.uivm, c.UI_DRAW_CONNECT_SCREEN, c.qtrue);
            },
            c.CA_ACTIVE => {
                c.CL_CGameRendering(stereoFrame);
                SCR_DrawDemoRecording();
                SCR_DrawClock();
                SCR_DrawSpree();
                if (with_hints) hideview.draw();
                if (with_hints) hints.draw();
                if (with_hints) graph.draw();
            },
            else => Com_Error(c.ERR_FATAL, "SCR_DrawScreenField: bad cls.state"),
        }
    }
    // the menus next
    if (c.cls.keyCatchers & c.KEYCATCH_UI != 0 and c.uivm != null) _ = c.VM_Call(c.uivm, c.UI_REFRESH, c.cls.realtime);
    // the console next
    c.Con_DrawConsole();
    // the debug graph over all
    if (cl_debuggraph.*.integer != 0 or cl_timegraph.*.integer != 0 or c.cl_debugMove.*.integer != 0) SCR_DrawDebugGraph();
}

pub var recursive: c_int = 0;

/// SCR_UpdateScreen: every frame, and when text should show at once
export fn SCR_UpdateScreen() void {
    if (scr_initialized == 0) return;
    recursive +%= 1;
    if (2 < recursive) Com_Error(c.ERR_FATAL, "SCR_UpdateScreen: recursively called");
    recursive = 1;
    if (c.cls.glconfig.stereoEnabled != 0) {
        SCR_DrawScreenField(c.STEREO_LEFT);
        SCR_DrawScreenField(c.STEREO_RIGHT);
    } else {
        SCR_DrawScreenField(c.STEREO_CENTER);
    }
    const drawing = if (with_hints) graph.drawingStarts() else {};
    if (c.com_speeds.*.integer != 0) {
        c.re.EndFrame.?(&time_frontend, &time_backend);
    } else {
        c.re.EndFrame.?(null, null);
    }
    if (with_hints) graph.drawingEnds(drawing);
    recursive = 0;
}
