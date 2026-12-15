//! Engine entry points the platform layer calls. Everything here is plain C
//! from the engine (qcommon / renderer / linux_qgl.c) or the narrow glue in
//! code/unix/plat_glue.c, so no engine struct layouts are mirrored in Zig.
const std = @import("std");

pub const Cvar = opaque {};

pub const CVAR_ARCHIVE: c_int = 1;
pub const CVAR_LATCH: c_int = 32;
pub const CVAR_ROM: c_int = 64;
pub const CVAR_TEMP: c_int = 256;

// qcommon
pub extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
pub extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
pub extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) void;
pub extern fn Cvar_Get(name: [*:0]const u8, value: [*:0]const u8, flags: c_int) ?*Cvar;
pub extern fn Cvar_Set(name: [*:0]const u8, value: [*:0]const u8) void;
pub extern fn Cbuf_AddText(text: [*:0]const u8) void;
pub extern fn Sys_Quit() void;
pub extern fn InitSig() void;

// linux_qgl.c
pub extern fn QGL_Init(dllname: [*:0]const u8) c_int;
pub extern fn QGL_Shutdown() void;
pub extern fn QGL_EnableLogging(enable: c_int) void;

// renderer cvars (tr_init.c)
pub extern var r_mode: ?*Cvar;
pub extern var r_fullscreen: ?*Cvar;
pub extern var r_noborder: ?*Cvar;
pub extern var r_centerWindow: ?*Cvar;
pub extern var r_colorbits: ?*Cvar;
pub extern var r_depthbits: ?*Cvar;
pub extern var r_stencilbits: ?*Cvar;
pub extern var r_swapInterval: ?*Cvar;
pub extern var r_glDriver: ?*Cvar;
pub extern var r_drawBuffer: ?*Cvar;
pub extern var r_minimize: ?*Cvar;
pub extern var r_logFile: ?*Cvar;
pub extern var r_displayRefresh: ?*Cvar;
pub extern var r_ignorehwgamma: ?*Cvar;

// plat_glue.c
pub extern fn Glue_CvarInt(cv: ?*const Cvar) c_int;
pub extern fn Glue_CvarFloat(cv: ?*const Cvar) f32;
pub extern fn Glue_CvarString(cv: ?*const Cvar) [*:0]const u8;
pub extern fn Glue_CvarModified(cv: ?*const Cvar) c_int;
pub extern fn Glue_CvarClearModified(cv: ?*Cvar) void;
pub extern fn Glue_KeyCatchers() c_int;
pub extern fn Glue_ConsoleActive() c_int;
pub extern fn Glue_QueKey(key: c_int, down: c_int) void;
pub extern fn Glue_QueChar(ch: c_int) void;
pub extern fn Glue_QueMouse(dx: c_int, dy: c_int) void;
pub extern fn Glue_WindowTitle() [*:0]const u8;
pub extern fn Glue_DefaultGLDriver() [*:0]const u8;
pub extern fn Glue_GetModeInfo(mode: c_int, w: *c_int, h: *c_int, aspect: *f32) c_int;
pub extern fn Glue_SetVideoConfig(w: c_int, h: c_int, aspect: f32, fullscreen: c_int, colorbits: c_int, depthbits: c_int, stencilbits: c_int) void;
pub extern fn Glue_GL_SetDeviceGamma(supported: c_int) void;
pub extern fn Glue_GL_ClearState() void;
pub extern fn Glue_GL_CheckSoftware(drivername: [*:0]const u8) c_int;
pub extern fn Glue_GL_FinishInit() void;
pub extern fn Glue_GPU_FinishInit(gpu_driver: [*:0]const u8) void;
pub extern fn Glue_AltGammaInit() c_int;
pub extern fn Glue_AltGammaSet(g: f32) void;
pub extern fn Glue_AltGammaRestore() void;
pub extern fn Glue_DmaSetup(samplebits: c_int, channels: c_int, samples: c_int, speed: c_int, buffer: ?*anyopaque) void;
pub extern fn Glue_DmaClear() void;

pub fn cvarInt(cv: ?*const Cvar) i32 {
    return Glue_CvarInt(cv);
}
pub fn cvarFloat(cv: ?*const Cvar) f32 {
    return Glue_CvarFloat(cv);
}
pub fn cvarStr(cv: ?*const Cvar) [:0]const u8 {
    return std.mem.span(Glue_CvarString(cv));
}

/// printf-free logging: format in Zig, hand the engine a finished string.
pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch blk: {
        buf[buf.len - 1] = 0;
        break :blk buf[0 .. buf.len - 1 :0];
    };
    Com_Printf("%s", s.ptr);
}

pub fn dprint(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch blk: {
        buf[buf.len - 1] = 0;
        break :blk buf[0 .. buf.len - 1 :0];
    };
    Com_DPrintf("%s", s.ptr);
}

pub fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch blk: {
        buf[buf.len - 1] = 0;
        break :blk buf[0 .. buf.len - 1 :0];
    };
    Com_Error(0, "%s", s.ptr); // ERR_FATAL; longjmps / exits, never returns
    unreachable;
}

/// Null-safe view of a C string returned by SDL (`[*c]` pointers aren't optionals).
pub fn cstr(p: [*c]const u8, default: [*:0]const u8) [*:0]const u8 {
    return if (p == null) default else @ptrCast(p);
}
