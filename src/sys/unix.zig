//! What the engine asks of Linux and macOS, in Zig (port of
//! code/unix/unix_shared.c and linux_signals.c): the clock, where its files
//! are, what is in a directory, random bytes, and an end in good order when
//! the process is killed or crashes.  Windows has windows.zig, both shared.zig.
//!
//! The same as the C, which src/sys/unix_test.zig compares against, with these
//! bugs fixed the same way:
//!  - The engine's time was the time of day: when that was set back, the game
//!    stood still until it had caught up.
//!  - What was said of a crash was never seen: it waited in stdio's buffer, and
//!    a release build leaves without writing that out.
//!  - Sockets and block devices were listed as directories.
//!  - A path too long for its buffer was cut short, and could then be the
//!    directory being listed, which was listed again until the stack ran out.
//!  - Fewer random bytes than asked for were taken for enough.
//!  - The name of a working directory that is gone was whatever it was before.
//!
//! Not here, as nothing calls them: Sys_XTimeToSysTime (X11 events), fastftol,
//! strlwr, Sys_GetProcessorId, Sys_ProcessorCount.
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const c = @import("server_c");
const shared = @import("shared.zig");

extern fn Com_sprintf(dest: [*]u8, size: c_int, fmt: [*:0]const u8, ...) void;
extern fn Sys_Error(fmt: [*:0]const u8, ...) noreturn; // code/unix/unix_main.c
extern fn Sys_Exit(code: c_int) noreturn;
extern fn CL_Shutdown() void;
extern fn SV_Shutdown(message: [*:0]const u8) void;
extern "c" fn strerror(err: c_int) [*:0]const u8;

const Path = shared.Path;
const Found = shared.Found;

// ---- time -----------------------------------------------------------------

/// The second the clock was first asked in
var time_base: ?i64 = null;

/// Sys_Milliseconds
export fn Sys_Milliseconds() c_int {
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &now);
    const ms: i64 = cast(i64, @divTrunc(now.nsec, 1_000_000));
    const base = time_base orelse {
        time_base = now.sec;
        return cast(c_int, ms);
    };
    return @truncate((now.sec - base) * 1000 + ms);
}

// ---- odds and ends -----------------------------------------------------------

/// Sys_RandomBytes
export fn Sys_RandomBytes(bytes: [*]u8, len: c_int) c.qboolean {
    const file = std.c.fopen("/dev/urandom", "r") orelse return c.qfalse;
    defer _ = std.c.fclose(file);
    const n: usize = cast(usize, len);
    return @intFromBool(std.c.fread(bytes, 1, n, file) == n);
}

/// Sys_GetCurrentUser
export fn Sys_GetCurrentUser() [*c]const u8 {
    const user = std.c.getpwuid(std.c.getuid()) orelse return "player";
    return user.name;
}

/// Sys_ShowConsole: there is a window for it on Windows
export fn Sys_ShowConsole(_: c_int, _: c.qboolean) void {}

// ---- what is in a directory ------------------------------------------------------

/// Whether it is a directory, or leads to one; null if there is nothing
fn isDirectory(path: [*:0]const u8) ?bool {
    const mode: u32 = if (builtin.os.tag == .linux) mode: {
        var st: std.os.linux.Statx = undefined;
        if (std.c.statx(std.c.AT.FDCWD, path, 0, @bitCast(@as(u32, 1)), &st) != 0) return null; // (its type)
        break :mode st.mode;
    } else mode: {
        var st: std.c.Stat = undefined;
        if (std.c.stat(path, &st) != 0) return null;
        break :mode st.mode;
    };
    return mode & std.c.S.IFMT == std.c.S.IFDIR;
}

/// Sys_ListFilteredFiles: what the filter lets through of basedir/subdirs and
/// everything below
fn listFiltered(basedir: [*:0]const u8, subdirs: [*:0]const u8, filter: [*:0]const u8, found: *Found) void {
    if (found.full()) return;

    var search: Path = undefined;
    if (subdirs[0] != 0) {
        Com_sprintf(&search, search.len, "%s/%s", basedir, subdirs);
    } else {
        Com_sprintf(&search, search.len, "%s", basedir);
    }
    const dir = std.c.opendir(@ptrCast(&search)) orelse return;
    defer _ = std.c.closedir(dir);

    while (std.c.readdir(dir)) |entry| {
        const name: [*:0]const u8 = @ptrCast(&entry.name);
        var filename: Path = undefined;
        if (filename.len <= std.mem.len(@as([*:0]const u8, @ptrCast(&search))) + 1 + std.mem.len(name)) continue;
        Com_sprintf(&filename, filename.len, "%s/%s", &search, name);
        const directory = isDirectory(@ptrCast(&filename)) orelse continue;
        if (directory and !std.mem.eql(u8, std.mem.span(name), ".") and !std.mem.eql(u8, std.mem.span(name), "..")) {
            var below: Path = undefined;
            if (subdirs[0] != 0) {
                Com_sprintf(&below, below.len, "%s/%s", subdirs, name);
            } else {
                Com_sprintf(&below, below.len, "%s", name);
            }
            listFiltered(basedir, @ptrCast(&below), filter, found);
        }
        if (found.full()) break;
        Com_sprintf(&filename, filename.len, "%s/%s", subdirs, name);
        if (c.Com_FilterPath(@constCast(filter), &filename, c.qfalse) == 0) continue;
        found.add(@ptrCast(&filename));
    }
}

/// Sys_ListFiles: a directory's files that end in extension, or its
/// directories ("/", or wantsubs); or with a filter, all it lets through there
/// and below.  Sys_FreeFileList frees them.
export fn Sys_ListFiles(directory: [*:0]const u8, extension_in: ?[*:0]const u8, filter: ?[*:0]const u8, numfiles: *c_int, wantsubs: c.qboolean) [*c][*c]u8 {
    var found: Found = undefined;
    found.count = 0;
    if (filter) |f| {
        listFiltered(directory, "", f, &found);
        return found.list(numfiles);
    }

    var extension: []const u8 = if (extension_in) |e| std.mem.span(e) else "";
    var directories = wantsubs != 0;
    if (std.mem.eql(u8, extension, "/")) {
        extension = "";
        directories = true;
    }
    const dir = std.c.opendir(directory) orelse {
        numfiles.* = 0;
        return null;
    };
    while (std.c.readdir(dir)) |entry| {
        const name: [*:0]const u8 = @ptrCast(&entry.name);
        var path: Path = undefined;
        Com_sprintf(&path, path.len, "%s/%s", directory, name);
        if ((isDirectory(@ptrCast(&path)) orelse continue) != directories) continue;
        if (!std.ascii.endsWithIgnoreCase(std.mem.span(name), extension)) continue;
        if (found.full()) break;
        found.add(name);
    }
    _ = std.c.closedir(dir);
    return found.list(numfiles);
}

// ---- where the files are ------------------------------------------------------------

/// Sys_Mkdir
export fn Sys_Mkdir(path: [*:0]const u8) void {
    _ = std.c.mkdir(path, 0o777);
}

/// Sys_Cwd: the working directory, "" if it has no name any more
export fn Sys_Cwd() [*c]u8 {
    const static = struct {
        var cwd: Path = @splat(0);
    };
    if (std.c.getcwd(&static.cwd, static.cwd.len - 1) == null) static.cwd[0] = 0;
    return &static.cwd;
}

/// Sys_DefaultHomePath: fs_homepath, unless it is set, where the player's own
/// files go.  It is made if it isn't there.
export fn Sys_DefaultHomePath() [*c]const u8 {
    if (shared.home_path[0] != 0) return &shared.home_path;
    const home = std.c.getenv("HOME") orelse return ""; // the working directory
    c.Q_strncpyz(&shared.home_path, home, shared.home_path.len);
    c.Q_strcat(&shared.home_path, shared.home_path.len, if (builtin.os.tag == .macos) "/Library/Application Support/Quake3" else "/.q3a");
    if (std.c.mkdir(@ptrCast(&shared.home_path), 0o777) != 0) {
        const err = std.c._errno().*;
        if (err != @backingInt(std.c.E.EXIST)) Sys_Error("Unable to create directory \"%s\", error is %s(%d)\n", &shared.home_path, strerror(err), err);
    }
    return &shared.home_path;
}

// ---- the end ---------------------------------------------------------------------------

/// A crash is being dealt with, or the game ends as it was asked to
var ending: std.atomic.Value(bool) = .init(false);
/// The signal that asked the game to end, 0 for none
var asked: std.atomic.Value(c_int) = .init(0);
/// Seconds: what isn't over then never will be.  (Not const for the test.)
export var sys_endTime: c_uint = 10;

/// Not with printf: Sys_Exit may leave without writing out what it keeps
fn say(comptime what: []const u8, sig: c_int) void {
    var line: [100]u8 = undefined;
    const text = std.fmt.bufPrint(&line, what ++ " {d}, exiting...\n", .{sig}) catch return;
    _ = std.c.write(1, text.ptr, text.len);
}

/// Whatever ends the process, the screen, the demos and the players get their
/// due; unless that fails too, or waits for what the crash left locked
fn crashed(sig: c_int) callconv(.c) void {
    if (ending.swap(true, .seq_cst)) {
        say("DOUBLE SIGNAL FAULT: Received signal", sig);
        Sys_Exit(1);
    }
    say("Received signal", sig);
    _ = alarm(sys_endTime);
    end();
}

/// Someone wants the game to end.  It may be anywhere, such as in the graphics
/// driver, with something locked that ending needs too: the C did all of it
/// here, and now and then waited for ever.  So it only makes a note.
fn askedToEnd(sig: c_int) callconv(.c) void {
    // (`timeout` for one asks twice)
    if (asked.swap(sig, .seq_cst) != 0 or ending.load(.seq_cst)) return;
    say("Received signal", sig);
    _ = alarm(sys_endTime);
}

fn tooLate(sig: c_int) callconv(.c) void {
    say("Ending takes too long: Received signal", sig);
    Sys_Exit(1);
}

fn end() noreturn {
    CL_Shutdown(); // (a dedicated server's does nothing)
    SV_Shutdown("Signal caught");
    Sys_Exit(0); // (not 1, which says that it failed)
}

/// Between two frames, where nothing is half done
export fn Sys_EndIfAsked() void {
    if (asked.load(.seq_cst) == 0) return;
    ending.store(true, .seq_cst);
    _ = alarm(sys_endTime); // (the frame may have taken most of it)
    end();
}

extern "c" fn alarm(seconds: c_uint) c_uint;
extern "c" fn signal(sig: c_int, handler: *const fn (c_int) callconv(.c) void) ?*const anyopaque;

/// InitSig
export fn InitSig() void {
    const SIG = std.c.SIG;
    for ([_]SIG{ .ILL, .TRAP, .ABRT, .BUS, .FPE, .SEGV }) |sig| {
        _ = signal(cast(c_int, @backingInt(sig)), crashed);
    }
    for ([_]SIG{ .HUP, .QUIT, .TERM }) |sig| {
        _ = signal(cast(c_int, @backingInt(sig)), askedToEnd);
    }
    _ = signal(cast(c_int, @backingInt(SIG.ALRM)), tooLate);
}
