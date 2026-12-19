//! The engine's process on Linux and macOS, in Zig (port of
//! code/unix/unix_main.c): the start, the end, the native game modules, the
//! clipboard.  The terminal is terminal.zig, the events events.zig, time and
//! files unix.zig.  Sys_Error takes printf arguments and stays in C
//! (code/unix/sys_varargs.c), with main and what differs between the client's
//! binary and the dedicated server's.
//!
//! The same as the C, which src/sys/unix_main_test.zig compares against, with
//! these bugs fixed the same way:
//!  - A dedicated server lost a character of every 256 that came through a pipe
//!    at once, and cut the command there in two; the end of the last line was
//!    lost if it had no newline.
//!  - Colours for the terminal (ttycon_ansicolor) were written past the end of
//!    their buffer when a message had many of them, or many lines.
//!  - When the terminal went away, dropping what else had been typed never
//!    ended.
//!  - After a signal the shell was left with a terminal that doesn't wait.
//!  - ttycon set to 0 in the game made each key a command.
//!  - After 2^31 events, 256 were lost.
//!  - The clipboard's text was never freed.
//!  - What --version says was lost in a pipe.
//!  - An error's arguments were read after the client had freed its memory.
//!  - A part of the path was copied onto itself, with strncpy, to find what is
//!    next to a macOS bundle.
//!  - A module without dllEntry was an error without a text, which some
//!    libraries crash on.
//!
//! Not here, as nothing calls them: Sys_Warn, Sys_FileTime, Sys_StreamSeek and
//! the streaming thread, Sys_FunctionCmp and Sys_FunctionCheckSum, Sys_CheckCD,
//! Sys_AppActivate, Sys_EndProfiling, Sys_MonkeyShouldBeSpanked; nor
//! Sys_ConfigureFPU, which was for 32 bit x86.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("server_c");
const terminal = @import("terminal.zig");

comptime {
    _ = @import("events.zig");
}

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_Init(command_line: [*:0]u8) void;
extern fn Com_Frame() void;
extern fn NET_Init() void;
extern fn CL_Shutdown() void;
extern fn IN_Init() void;
extern fn IN_Shutdown() void;
extern fn InitSig() void; // unix.zig
extern fn Sys_SetDefaultCDPath(path: [*:0]const u8) void;
extern fn Sys_SetDefaultInstallPath(path: [*:0]const u8) void;
extern fn Sys_FrameSleep() void; // sys_varargs.c
extern const sys_buildTime: [64]u8;
extern const sys_defaultBasedir: ?[*:0]const u8;
extern const com_dedicatedBuild: c_int; // com_varargs.c

extern "c" fn exit(code: c_int) noreturn;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn fgets(buffer: [*]u8, size: c_int, file: *std.c.FILE) ?[*:0]u8;

/// The test has its own
fn sys(comptime T: type, comptime name: []const u8) *const T {
    return @extern(*const T, .{ .name = if (builtin.is_test) "sim_" ++ name else name });
}
const access = sys(fn ([*:0]const u8, c_int) callconv(.c) c_int, "access");
const popen = sys(fn ([*:0]const u8, [*:0]const u8) callconv(.c) ?*std.c.FILE, "popen");
const pclose = sys(fn (*std.c.FILE) callconv(.c) c_int, "pclose");

const debug = builtin.mode == .debug;

// ---- the end --------------------------------------------------------------------

/// Sys_Exit: the only way out
pub export fn Sys_Exit(code: c_int) noreturn {
    terminal.shutdown();
    terminal.setBlocking(true); // (it is the shell's too)
    if (debug) exit(code);
    std.c._exit(code); // not exit, as the GL library may have left something there
}

/// Sys_Quit
export fn Sys_Quit() noreturn {
    CL_Shutdown();
    Sys_Exit(0);
}

/// The rest of Sys_Error
export fn Sys_ErrorMessage(message: [*:0]const u8) noreturn {
    terminal.setBlocking(true);
    terminal.hide();
    CL_Shutdown();
    terminal.put(2, "Sys_Error: ");
    terminal.put(2, std.mem.span(message));
    terminal.put(2, "\n");
    Sys_Exit(1);
}

// ---- native game modules -----------------------------------------------------------

const Syscalls = fn (arg: isize, ...) callconv(.c) isize;

fn tryLoad(base: [*c]const u8, game: [*c]const u8, file: [*:0]const u8, fqpath: [*c]u8) ?*anyopaque {
    fqpath[0] = 0;
    const path = c.FS_BuildOSPath(base, game, file);
    Com_Printf("Sys_LoadDll(%s)... \n", path);
    const lib = std.c.dlopen(path, .{ .NOW = true }) orelse {
        Com_Printf("Sys_LoadDll(%s) failed:\n\"%s\"\n", path, std.c.dlerror() orelse "");
        return null;
    };
    Com_Printf("Sys_LoadDll(%s): succeeded ...\n", path);
    c.Q_strncpyz(fqpath, path, c.MAX_QPATH);
    return lib;
}

/// Sys_LoadDll: from the working directory, fs_homepath, fs_basepath or
/// fs_cdpath, whichever has it first
export fn Sys_LoadDll(name: [*:0]const u8, fqpath: [*c]u8, entry_point: *?*anyopaque, systemcalls: *const Syscalls) ?*anyopaque {
    var file: [c.MAX_OSPATH]u8 = undefined;
    const suffix = c.ARCH_STRING ++ c.DLL_EXT;
    const len = @min(std.mem.len(name), file.len - 1);
    @memcpy(file[0..len], name[0..len]);
    const end = @min(suffix.len, file.len - 1 - len);
    @memcpy(file[len..][0..end], suffix[0..end]);
    file[len + end] = 0;

    const cwd = c.Sys_Cwd();
    const base = c.Cvar_VariableString("fs_basepath");
    const home = c.Cvar_VariableString("fs_homepath");
    const cd = c.Cvar_VariableString("fs_cdpath");
    const game = c.Cvar_VariableString("fs_game");
    const lib = for ([_][*c]const u8{ cwd, home, base, cd }) |path| {
        if (tryLoad(path, game, @ptrCast(&file), fqpath)) |lib| break lib;
    } else {
        Com_Printf("Sys_LoadDll(%s) failed dlopen() completely!\n", name);
        return null;
    };

    const dll_entry = std.c.dlsym(lib, "dllEntry");
    entry_point.* = std.c.dlsym(lib, "vmMain");
    if (entry_point.* == null or dll_entry == null) {
        const err = std.c.dlerror() orelse "no dllEntry"; // (vmMain's, if that is missing)
        if (debug) Com_Error(c.ERR_FATAL, "Sys_LoadDll(%s) failed dlsym(vmMain):\n\"%s\" !\n", name, err);
        Com_Printf("Sys_LoadDll(%s) failed dlsym(vmMain):\n\"%s\" !\n", name, err);
        _ = std.c.dlclose(lib);
        if (std.c.dlerror()) |why| Com_Printf("Sys_LoadDll(%s) failed dlcose:\n\"%s\"\n", name, why);
        return null;
    }
    Com_Printf("Sys_LoadDll(%s) found **vmMain** at  %p  \n", name, entry_point.*);
    const dllEntry: *const fn (*const Syscalls) callconv(.c) void = @ptrCast(@alignCast(dll_entry.?));
    dllEntry(systemcalls);
    Com_Printf("Sys_LoadDll(%s) succeeded!\n", name);
    return lib;
}

/// Sys_UnloadDll
export fn Sys_UnloadDll(handle: ?*anyopaque) void {
    const lib = handle orelse return Com_Printf("Sys_UnloadDll(NULL)\n");
    _ = std.c.dlclose(lib);
    if (std.c.dlerror()) |err| Com_Printf("Sys_UnloadGame failed on dlclose: \"%s\"!\n", err);
}

/// do_dlerror: for code/unix/linux_qgl.c
export fn do_dlerror() ?[*:0]const u8 {
    return std.c.dlerror();
}

// ---- odds and ends --------------------------------------------------------------------

/// Sys_GetClipboardData: its first line, the zone's, or null
export fn Sys_GetClipboardData() [*c]u8 {
    const command = if (builtin.os.tag == .macos)
        "/usr/bin/pbpaste"
    else if (access("/usr/bin/xclip", 0) != -1)
        "/usr/bin/xclip -o"
    else if (access("/usr/local/bin/xclip", 0) != -1)
        "/usr/local/bin/xclip -o"
    else
        return null;
    const pipe = popen(command, "r") orelse return null;
    defer _ = pclose(pipe);

    var buffer: [c.MAX_STRING_CHARS]u8 = undefined;
    const text = std.mem.span(fgets(&buffer, buffer.len - 1, pipe) orelse return null);
    // up to the first of these after something else
    const ends = "\n\r\x08";
    const start = std.mem.findNone(u8, text, ends) orelse text.len;
    const end = std.mem.findAnyPos(u8, text, start, ends) orelse text.len;
    const data: [*]u8 = @ptrCast(c.Z_Malloc(c.MAX_STRING_CHARS + 1));
    @memcpy(data[0..end], text[0..end]);
    data[end] = 0;
    return data;
}

/// Sys_SetEnv: an empty value removes it
export fn Sys_SetEnv(name: [*:0]const u8, value: ?[*:0]const u8) void {
    if (value) |v| if (v[0] != 0) {
        _ = setenv(name, v, 1);
        return;
    };
    _ = unsetenv(name);
}

/// Sys_LowPhysicalMemory
export fn Sys_LowPhysicalMemory() c.qboolean {
    return c.qfalse;
}

/// Sys_DetectAltivec: on PowerPC
export fn Sys_DetectAltivec() c.qboolean {
    return c.qfalse;
}

/// Sys_BeginProfiling
export fn Sys_BeginProfiling() void {}

// a cinematic's file, read as it plays (src/client/cinematic.zig)
export fn Sys_BeginStreamedFile(_: c.fileHandle_t, _: c_int) void {}
export fn Sys_EndStreamedFile(_: c.fileHandle_t) void {}
export fn Sys_StreamedRead(buffer: ?*anyopaque, size: c_int, count: c_int, file: c.fileHandle_t) c_int {
    return c.FS_Read(buffer, size *% count, file);
}

// ---- the start ---------------------------------------------------------------------------

/// in_restart
fn restartInput() callconv(.c) void {
    IN_Shutdown();
    IN_Init();
}

/// Sys_Init
export fn Sys_Init() void {
    c.Cmd_AddCommand("in_restart", restartInput);
    c.Cvar_Set("arch", c.OS_STRING ++ " " ++ c.ARCH_STRING);
    c.Cvar_Set("username", c.Sys_GetCurrentUser());
}

/// Sys_BinName: the binary; on Linux and in a release build the one that links
/// lead to
fn binaryPath(arg0: [*:0]const u8, buffer: *[c.MAX_OSPATH]u8) []const u8 {
    if (builtin.os.tag == .linux and !debug) {
        const n = std.c.readlink("/proc/self/exe", buffer, buffer.len - 1);
        if (0 <= n) return buffer[0..@intCast(n)];
    }
    const name = std.mem.span(arg0);
    const len = @min(name.len, buffer.len - 1);
    @memcpy(buffer[0..len], name[0..len]);
    return buffer[0..len];
}

/// Sys_StripAppBundle: the directory a macOS bundle (Name.app/Contents/MacOS)
/// is in, or else the one given
pub fn outsideBundle(dir: []const u8) []const u8 {
    const path = std.fs.path;
    if (!std.mem.eql(u8, path.basename(dir), "MacOS")) return dir;
    const contents = path.dirname(dir) orelse ".";
    if (!std.mem.eql(u8, path.basename(contents), "Contents")) return dir;
    const app = path.dirname(contents) orelse ".";
    if (std.mem.find(u8, path.basename(app), ".app") == null) return dir;
    return path.dirname(app) orelse ".";
}

fn printVersion(binary: []const u8) void {
    const bar = "==============================================================";
    terminal.put(1, "\n\n" ++ bar ++ "\nLinux Quake3 ");
    terminal.put(1, if (com_dedicatedBuild != 0) "Dedicated Server [" else "Full Executable  [");
    terminal.put(1, std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&sys_buildTime)), 0));
    terminal.put(1, "]\n local install: ");
    terminal.put(1, binary);
    terminal.put(1, "\n" ++ bar ++ "\n\n");
}

/// main (sys_varargs.c)
export fn Sys_Main(argc: c_int, argv: [*]const [*:0]const u8) c_int {
    const args = argv[0..@intCast(argc)];
    var buffer: [c.MAX_OSPATH]u8 = undefined;
    const binary = binaryPath(args[0], &buffer);
    if (args.len == 2) {
        const arg = std.mem.span(args[1]);
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            printVersion(binary);
            Sys_Exit(0);
        }
    }

    const dir = std.fs.path.dirname(binary) orelse ".";
    var dirz: [c.MAX_OSPATH]u8 = undefined;
    @memcpy(dirz[0..dir.len], dir);
    dirz[dir.len] = 0;
    Sys_SetDefaultCDPath(@ptrCast(&dirz));
    if (sys_defaultBasedir) |base| {
        Sys_SetDefaultInstallPath(base);
    } else if (builtin.os.tag == .macos) {
        // what is next to the bundle
        const outside = outsideBundle(dir);
        @memmove(dirz[0..outside.len], outside);
        dirz[outside.len] = 0;
        Sys_SetDefaultInstallPath(@ptrCast(&dirz));
    } else Sys_SetDefaultInstallPath(c.Sys_DefaultCDPath());

    // the arguments as one line; it stays, as Com_Init keeps what it points to
    const line = std.mem.joinZ(std.heap.c_allocator, " ", joined: {
        const list = std.heap.c_allocator.alloc([]const u8, args.len - 1) catch @panic("out of memory");
        for (list, args[1..]) |*to, arg| to.* = std.mem.span(arg);
        break :joined list;
    }) catch @panic("out of memory");

    Com_Init(line);
    NET_Init();
    terminal.init();
    terminal.setBlocking(false);
    if (com_dedicatedBuild != 0) InitSig(); // (the client's window does it)

    while (true) {
        Sys_FrameSleep();
        Com_Frame();
    }
}
