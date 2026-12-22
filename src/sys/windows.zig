//! What the engine asks of Windows, in Zig (port of a part of
//! code/win32/win_sys.c): the clock, where its files are, what is in a
//! directory, random bytes.  Linux and macOS have unix.zig, both shared.zig;
//! the rest of win_sys.c is windows_main.zig.
//!
//! The same as the C, which src/sys/windows_test.zig compares against, with
//! these bugs fixed the same way:
//!  - A path too long for its buffer was cut short, and could then be the
//!    directory being listed, which was listed again until the stack ran out.
//!  - Files were listed by the end of the short name Windows gives them:
//!    x.cfg_old for *.cfg.
//! And one difference: Sys_RandomBytes asks RtlGenRandom (SystemFunction036),
//! not CryptGenRandom through a context of its own.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const shared = @import("shared.zig");
const win32 = @import("win32.zig");

extern fn Com_sprintf(dest: [*]u8, size: c_int, fmt: [*:0]const u8, ...) void;

const Path = shared.Path;
const Found = shared.Found;

// ---- time -----------------------------------------------------------------

var frequency: i64 = 0;
var first: i64 = 0;

fn milliseconds() callconv(.c) c_int {
    if (frequency == 0) {
        _ = win32.QueryPerformanceFrequency(&frequency);
        _ = win32.QueryPerformanceCounter(&first);
    }
    var now: i64 = undefined;
    _ = win32.QueryPerformanceCounter(&now);
    return @truncate(@divTrunc(@as(i128, now - first) * 1000, frequency));
}

/// qcommon.h has a pointer to a function here
export var Sys_Milliseconds: *const fn () callconv(.c) c_int = &milliseconds;

// ---- odds and ends -----------------------------------------------------------

/// Sys_RandomBytes
export fn Sys_RandomBytes(bytes: [*]u8, len: c_int) c.qboolean {
    return @intFromBool(win32.SystemFunction036(bytes, cast(u32, len)) != 0);
}

/// Sys_GetCurrentUser
export fn Sys_GetCurrentUser() [*c]u8 {
    const static = struct {
        var name: [256]u8 = undefined;
    };
    var size: u32 = static.name.len;
    if (win32.GetUserNameA(&static.name, &size) == 0 or static.name[0] == 0) c.Q_strncpyz(&static.name, "player", static.name.len);
    return &static.name;
}

/// Sys_ShowConsole: there is no window for it any more
export fn Sys_ShowConsole(_: c_int, _: c.qboolean) void {}

/// InitSig: Windows puts the screen back itself when the process dies
export fn InitSig() void {}

// ---- what is in a directory ------------------------------------------------------

const Entries = struct {
    find: win32.HANDLE,
    data: win32.FindData,
    started: bool = false,

    fn open(pattern: [*:0]const u8) ?Entries {
        var entries: Entries = .{ .find = undefined, .data = undefined };
        entries.find = win32.FindFirstFileA(pattern, &entries.data);
        return if (@intFromPtr(entries.find) == std.math.maxInt(usize)) null else entries;
    }

    fn next(entries: *Entries) ?[*:0]const u8 {
        if (entries.started and win32.FindNextFileA(entries.find, &entries.data) == 0) return null;
        entries.started = true;
        return @ptrCast(&entries.data.name);
    }

    fn isDirectory(entries: *const Entries) bool {
        return entries.data.attributes & win32.directory_attribute != 0;
    }

    fn close(entries: *Entries) void {
        _ = win32.FindClose(entries.find);
    }
};

/// Sys_ListFilteredFiles: what the filter lets through of basedir\subdirs and
/// everything below
fn listFiltered(basedir: [*:0]const u8, subdirs: [*:0]const u8, filter: [*:0]const u8, found: *Found) void {
    if (found.full()) return;

    var search: Path = undefined;
    if (subdirs[0] != 0) {
        Com_sprintf(&search, search.len, "%s\\%s\\*", basedir, subdirs);
    } else {
        Com_sprintf(&search, search.len, "%s\\*", basedir);
    }
    var entries = Entries.open(@ptrCast(&search)) orelse return;
    defer entries.close();

    while (entries.next()) |name_z| {
        const name = std.mem.span(name_z);
        // (what would be searched there: basedir\subdirs\name\*)
        if (search.len <= std.mem.len(basedir) + 1 + std.mem.len(subdirs) + 1 + name.len + 2) continue;
        if (entries.isDirectory() and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) {
            var below: Path = undefined;
            if (subdirs[0] != 0) {
                Com_sprintf(&below, below.len, "%s\\%s", subdirs, name_z);
            } else {
                Com_sprintf(&below, below.len, "%s", name_z);
            }
            listFiltered(basedir, @ptrCast(&below), filter, found);
        }
        if (found.full()) break;
        var filename: Path = undefined;
        Com_sprintf(&filename, filename.len, "%s\\%s", subdirs, name_z);
        if (c.Com_FilterPath(@constCast(filter), &filename, c.qfalse) == 0) continue;
        found.add(@ptrCast(&filename));
    }
}

/// strgtr: whether the first of the characters that differ is greater in b; a
/// name that only goes on after the other is not
fn after(a: [*:0]const u8, b: [*:0]const u8) bool {
    var i: usize = 0;
    while (a[i] != 0 and b[i] != 0) : (i += 1) {
        if (a[i] != b[i]) return @as(i8, @bitCast(a[i])) < @as(i8, @bitCast(b[i]));
    }
    return false;
}

/// Sys_ListFiles: a directory's files that end in extension, or its
/// directories ("/", or wantsubs), the last first; or with a filter, all it
/// lets through there and below.  Sys_FreeFileList frees them.
export fn Sys_ListFiles(directory: [*:0]const u8, extension_in: ?[*:0]const u8, filter: ?[*:0]const u8, numfiles: *c_int, wantsubs: c.qboolean) [*c][*c]u8 {
    var found: Found = undefined;
    found.count = 0;
    if (filter) |f| {
        listFiltered(directory, "", f, &found);
        return found.list(numfiles);
    }

    var extension: [*:0]const u8 = extension_in orelse "";
    var directories = wantsubs != 0;
    if (std.mem.eql(u8, std.mem.span(extension), "/")) {
        extension = "";
        directories = true;
    }
    var search: Path = undefined;
    Com_sprintf(&search, search.len, "%s\\*%s", directory, extension);
    var entries = Entries.open(@ptrCast(&search)) orelse {
        numfiles.* = 0;
        return null;
    };
    while (entries.next()) |name| {
        if (!std.ascii.endsWithIgnoreCase(std.mem.span(name), std.mem.span(extension))) continue;
        if (entries.isDirectory() != directories) continue;
        if (found.full()) break;
        found.add(name);
    }
    entries.close();

    // (as it was: which order names come in that differ only in length
    // depends on how they are sorted)
    const names = found.names[0..found.count];
    var sorted = names.len < 2;
    while (!sorted) {
        sorted = true;
        for (names[0 .. names.len - 1], names[1..]) |*a, *b| {
            if (after(a.*, b.*)) {
                std.mem.swap([*c]u8, a, b);
                sorted = false;
            }
        }
    }
    return found.list(numfiles);
}

// ---- where the files are ------------------------------------------------------------

/// Sys_Mkdir
export fn Sys_Mkdir(path: [*:0]const u8) void {
    _ = win32._mkdir(path);
}

/// Sys_Cwd: the working directory
export fn Sys_Cwd() [*c]u8 {
    const static = struct {
        var cwd: Path = @splat(0);
    };
    if (win32._getcwd(&static.cwd, static.cwd.len - 1) == null) static.cwd[0] = 0;
    return &static.cwd;
}

/// Sys_DefaultHomePath: fs_homepath, unless it is set: %APPDATA%\Quake3, as
/// where the game is installed often can't be written to.  It is made if it
/// isn't there.  Null, if there is none, is fs_basepath.
export fn Sys_DefaultHomePath() [*c]const u8 {
    if (shared.home_path[0] != 0) return &shared.home_path;
    var appdata: [260]u8 = undefined;
    const csidl_appdata = 0x1a;
    if (win32.SHGetFolderPathA(null, csidl_appdata, null, 0, &appdata) < 0) return null;
    Com_sprintf(&shared.home_path, shared.home_path.len, "%s\\Quake3", &appdata);
    _ = win32._mkdir(@ptrCast(&shared.home_path));
    return &shared.home_path;
}
