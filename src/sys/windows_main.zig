//! The engine's process on Windows, in Zig (port of code/win32/win_sys.c): the
//! start, the end, the native game modules, the clipboard.  What is typed is
//! windows_console.zig, the events events.zig, time and files windows.zig.
//! Sys_Error takes printf arguments and stays in C (code/unix/sys_varargs.c),
//! with main and what differs between the client's binary and the dedicated
//! server's.
//!
//! The same as the C, which src/sys/windows_test.zig compares against, with
//! these bugs fixed the same way:
//!  - All of the clipboard was copied to the zone, and more than fits there
//!    ended the game.
//!  - The console was read with stdio, whose files exit closes: it may wait for
//!    the thread that is reading (by the documentation; Wine doesn't).
//!  - After 2^31 events, 256 were lost.
//!  - An error's arguments were read after the client had freed its memory.
//!  - When Windows didn't tell where the binary is, fs_basepath was whatever
//!    was on the stack; and a path cut short may have had no end.
//!
//! Not here, as nothing calls them: Sys_GetTimeStamp, Sys_ProcessorCount,
//! Sys_GetProcessorId, Sys_MonkeyShouldBeSpanked, Sys_CheckCD, Sys_StreamSeek
//! and the streaming thread, Sys_DisplaySystemConsole, Sys_SetErrorText.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const process = @import("process.zig");
const console = @import("windows_console.zig");
const win32 = @import("win32.zig");

comptime {
    _ = @import("events.zig");
}

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_sprintf(dest: [*]u8, size: c_int, fmt: [*:0]const u8, ...) void;
extern fn Com_Init(command_line: [*:0]u8) void;
extern fn Com_Frame() void;
extern fn NET_Init() void;
extern fn CL_Shutdown() void;
extern fn Sys_SetDefaultCDPath(path: [*:0]const u8) void;
extern fn Sys_SetDefaultInstallPath(path: [*:0]const u8) void;
extern fn Sys_FrameSleep() void; // sys_varargs.c
extern const sys_defaultBasedir: ?[*:0]const u8;
extern const com_dedicatedBuild: c_int; // com_varargs.c

// ---- printing, and the end --------------------------------------------------------

/// Sys_Print
export fn Sys_Print(message: [*:0]const u8) void {
    _ = win32.fputs(message, win32.__acrt_iob_func(2));
    win32.OutputDebugStringA(message);
}

/// Sys_Exit: the only way out
export fn Sys_Exit(code: c_int) noreturn {
    _ = win32.fflush(win32.__acrt_iob_func(2));
    _ = win32.fflush(win32.__acrt_iob_func(1));
    win32.exit(code);
}

/// Sys_Quit
export fn Sys_Quit() noreturn {
    CL_Shutdown();
    Sys_Exit(0);
}

/// The rest of Sys_Error
export fn Sys_ErrorMessage(message: [*:0]const u8) noreturn {
    CL_Shutdown();
    const stderr = win32.__acrt_iob_func(2);
    _ = win32.fputs("Sys_Error: ", stderr);
    _ = win32.fputs(message, stderr);
    _ = win32.fputs("\n", stderr);
    const ok_and_error_icon = 0x10;
    if (com_dedicatedBuild == 0) _ = win32.MessageBoxA(null, message, "Urban Terror error", ok_and_error_icon);
    Sys_Exit(1);
}

// ---- native game modules -----------------------------------------------------------

const Syscalls = fn (arg: isize, ...) callconv(.c) isize;

fn tryLoad(base: [*c]const u8, game: [*c]const u8, file: [*:0]const u8, fqpath: [*c]u8) win32.HANDLE {
    if (base == null or base[0] == 0) return null;
    const path = c.FS_BuildOSPath(base, game, file);
    Com_Printf("Sys_LoadDll(%s)... \n", path);
    const lib = win32.LoadLibraryA(path);
    if (lib != null and fqpath != null) c.Q_strncpyz(fqpath, path, c.MAX_QPATH);
    Com_Printf(if (lib != null) "Sys_LoadDll(%s): succeeded ...\n" else "Sys_LoadDll(%s) failed\n", path);
    return lib;
}

fn tryBoth(base: [*c]const u8, game: [*c]const u8, file: *const [c.MAX_OSPATH]u8, old_file: *const [c.MAX_OSPATH]u8, fqpath: [*c]u8) win32.HANDLE {
    return tryLoad(base, game, @ptrCast(file), fqpath) orelse tryLoad(base, game, @ptrCast(old_file), fqpath);
}

/// Sys_LoadDll: from the working directory, fs_homepath, fs_basepath or
/// fs_cdpath, whichever has it first; qagame.x86_64.dll, or as Quake 3 has it,
/// qagamex86_64.dll
export fn Sys_LoadDll(name: [*:0]const u8, fqpath: [*c]u8, entry_point: *?*anyopaque, systemcalls: *const Syscalls) ?*anyopaque {
    var file: [c.MAX_OSPATH]u8 = undefined;
    var old_file: [c.MAX_OSPATH]u8 = undefined;
    Com_sprintf(&file, file.len, "%s." ++ c.ARCH_STRING ++ c.DLL_EXT, name);
    Com_sprintf(&old_file, old_file.len, "%s" ++ c.ARCH_STRING ++ c.DLL_EXT, name);
    const game = c.Cvar_VariableString("fs_game");
    const lib = tryBoth(c.Sys_Cwd(), game, &file, &old_file, fqpath) orelse
        tryBoth(c.Cvar_VariableString("fs_homepath"), game, &file, &old_file, fqpath) orelse
        tryBoth(c.Cvar_VariableString("fs_basepath"), game, &file, &old_file, fqpath) orelse
        tryBoth(c.Cvar_VariableString("fs_cdpath"), game, &file, &old_file, fqpath) orelse {
        Com_Printf("Sys_LoadDll(%s) failed LoadLibrary() completely!\n", name);
        return null;
    };
    const dll_entry = win32.GetProcAddress(lib, "dllEntry");
    entry_point.* = win32.GetProcAddress(lib, "vmMain");
    if (entry_point.* == null or dll_entry == null) {
        Com_Printf("Sys_LoadDll(%s) failed GetProcAddress(vmMain)\n", name);
        _ = win32.FreeLibrary(lib);
        return null;
    }
    const dllEntry: *const fn (*const Syscalls) callconv(.c) void = @ptrCast(@alignCast(dll_entry.?));
    dllEntry(systemcalls);
    return lib;
}

/// Sys_UnloadDll
export fn Sys_UnloadDll(handle: ?*anyopaque) void {
    if (handle == null) return Com_Printf("Sys_UnloadDll(NULL)\n");
    if (win32.FreeLibrary(handle) == 0) Com_Printf("Sys_UnloadDll FreeLibrary failed\n");
}

// ---- odds and ends --------------------------------------------------------------------

/// Sys_GetClipboardData: its first line, the zone's, or null
export fn Sys_GetClipboardData() [*c]u8 {
    if (win32.OpenClipboard(null) == 0) return null;
    defer _ = win32.CloseClipboard();
    const cf_text = 1;
    const memory = win32.GetClipboardData(cf_text) orelse return null;
    const all: [*:0]const u8 = @ptrCast(win32.GlobalLock(memory) orelse return null);
    defer _ = win32.GlobalUnlock(memory);

    var len: usize = 0;
    while (len < c.MAX_STRING_CHARS - 1 and all[len] != 0) len += 1;
    const data: [*]u8 = @ptrCast(c.Z_Malloc(cast(c_int, len + 1)));
    const line = process.firstLine(all[0..len]);
    @memcpy(data[0..line.len], line);
    data[line.len] = 0;
    return data;
}

/// Sys_SetEnv: an empty value removes it
export fn Sys_SetEnv(name: [*:0]const u8, value: ?[*:0]const u8) void {
    _ = win32._putenv_s(name, value orelse "");
}

/// Sys_LowPhysicalMemory
export fn Sys_LowPhysicalMemory() c.qboolean {
    var status: win32.MemoryStatus = .{};
    _ = win32.GlobalMemoryStatusEx(&status);
    return @intFromBool(status.total_physical <= 256 * 1024 * 1024);
}

// ---- the start ---------------------------------------------------------------------------

/// Sys_Init
export fn Sys_Init() void {
    if (com_dedicatedBuild == 0) c.Cmd_AddCommand("in_restart", process.restartInput);
    c.Cvar_Set("arch", c.OS_STRING ++ " " ++ c.ARCH_STRING);
    c.Cvar_Set("username", c.Sys_GetCurrentUser());
}

/// main (sys_varargs.c)
export fn Sys_Main(argc: c_int, argv: [*]const [*:0]const u8) c_int {
    // the frames of server and client are timed by sleeping, which is to the
    // next 15.6 ms otherwise
    _ = win32.timeBeginPeriod(1);
    const unbuffered = 4; // _IONBF
    _ = win32.setvbuf(win32.__acrt_iob_func(2), null, unbuffered, 0);

    // where the binary is: UrT's releases for Windows have q3ut4 beside it
    var path: [c.MAX_OSPATH]u8 = @splat(0);
    if (win32.GetModuleFileNameA(null, &path, path.len) != 0) {
        if (std.mem.findScalarLast(u8, std.mem.sliceTo(&path, 0), '\\')) |slash| path[slash] = 0;
        path[path.len - 1] = 0;
        Sys_SetDefaultCDPath(@ptrCast(&path));
    }
    Sys_SetDefaultInstallPath(sys_defaultBasedir orelse @ptrCast(&path));

    Com_Init(process.commandLine(argv[1..cast(usize, argc)]));
    NET_Init();
    console.init();

    while (true) {
        Sys_FrameSleep();
        Com_Frame();
    }
}
