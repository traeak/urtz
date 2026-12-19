//! Calls into Windows, for the files beside this one.  The tests have their own
//! of some (sim_*, test/sys_win_stubs.c).
const std = @import("std");
const builtin = @import("builtin");

pub const HANDLE = ?*anyopaque;
pub const BOOL = c_int;
pub const File = opaque {};

fn sys(comptime T: type, comptime name: []const u8) *const T {
    return @extern(*const T, .{ .name = if (builtin.is_test) "sim_" ++ name else name });
}

pub const directory_attribute: u32 = 0x10;

pub const FindData = extern struct { // WIN32_FIND_DATAA
    attributes: u32,
    times: [3][2]u32,
    size: [2]u32,
    reserved: [2]u32,
    name: [260]u8,
    short_name: [14]u8,
};
comptime {
    std.debug.assert(@sizeOf(FindData) == 320);
}

pub const MemoryStatus = extern struct { // MEMORYSTATUSEX
    length: u32 = @sizeOf(MemoryStatus),
    load: u32 = 0,
    total_physical: u64 = 0,
    others: [6]u64 = @splat(0),
};
comptime {
    std.debug.assert(@sizeOf(MemoryStatus) == 64);
}

pub extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) BOOL;
pub extern "kernel32" fn QueryPerformanceFrequency(frequency: *i64) callconv(.winapi) BOOL;
pub extern "kernel32" fn FindFirstFileA(pattern: [*:0]const u8, data: *FindData) callconv(.winapi) HANDLE;
pub extern "kernel32" fn FindNextFileA(find: HANDLE, data: *FindData) callconv(.winapi) BOOL;
pub extern "kernel32" fn FindClose(find: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn LoadLibraryA(path: [*:0]const u8) callconv(.winapi) HANDLE;
pub extern "kernel32" fn FreeLibrary(lib: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetProcAddress(lib: HANDLE, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn GetStdHandle(which: u32) callconv(.winapi) HANDLE;
pub extern "kernel32" fn GetFileType(file: HANDLE) callconv(.winapi) u32;
pub extern "kernel32" fn ReadFile(file: HANDLE, buffer: [*]u8, size: u32, read: *u32, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;
pub extern "advapi32" fn SystemFunction036(buffer: [*]u8, len: u32) callconv(.winapi) u8; // RtlGenRandom

pub extern "c" fn _mkdir(path: [*:0]const u8) c_int;
pub extern "c" fn _getcwd(buffer: [*]u8, size: c_int) ?[*:0]u8;
pub extern "c" fn _putenv_s(name: [*:0]const u8, value: [*:0]const u8) c_int;
pub extern "c" fn __acrt_iob_func(which: c_uint) *File;
pub extern "c" fn fputs(text: [*:0]const u8, file: *File) c_int;
pub extern "c" fn fflush(file: ?*File) c_int;
pub extern "c" fn setvbuf(file: *File, buffer: ?[*]u8, mode: c_int, size: usize) c_int;

pub const exit = sys(fn (code: c_int) callconv(.c) noreturn, "exit");
pub const timeBeginPeriod = sys(fn (milliseconds: c_uint) callconv(.winapi) c_uint, "timeBeginPeriod");
pub const GetModuleFileNameA = sys(fn (module: HANDLE, buffer: [*]u8, size: u32) callconv(.winapi) u32, "GetModuleFileNameA");
pub const GetUserNameA = sys(fn (buffer: [*]u8, size: *u32) callconv(.winapi) BOOL, "GetUserNameA");
pub const SHGetFolderPathA = sys(fn (window: HANDLE, folder: c_int, token: HANDLE, flags: u32, path: *[260]u8) callconv(.winapi) c_long, "SHGetFolderPathA");
pub const GlobalMemoryStatusEx = sys(fn (status: *MemoryStatus) callconv(.winapi) BOOL, "GlobalMemoryStatusEx");
pub const OutputDebugStringA = sys(fn (text: [*:0]const u8) callconv(.winapi) void, "OutputDebugStringA");
pub const MessageBoxA = sys(fn (window: HANDLE, text: [*:0]const u8, title: [*:0]const u8, kind: c_uint) callconv(.winapi) c_int, "MessageBoxA");
pub const OpenClipboard = sys(fn (window: HANDLE) callconv(.winapi) BOOL, "OpenClipboard");
pub const CloseClipboard = sys(fn () callconv(.winapi) BOOL, "CloseClipboard");
pub const GetClipboardData = sys(fn (format: c_uint) callconv(.winapi) HANDLE, "GetClipboardData");
pub const GlobalLock = sys(fn (memory: HANDLE) callconv(.winapi) ?*anyopaque, "GlobalLock");
pub const GlobalUnlock = sys(fn (memory: HANDLE) callconv(.winapi) BOOL, "GlobalUnlock");
