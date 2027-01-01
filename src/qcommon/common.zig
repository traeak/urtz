//! What client and server both stand on, in Zig (port of
//! code/qcommon/common.c): printing and errors, the command line, events and
//! their journal, the CD key and config files, the start, the frame and the
//! end.  The memory is memory.zig, completing a console line complete.zig.
//!
//! Com_Printf, Com_DPrintf and Com_Error take printf arguments, and an error
//! comes back to a setjmp, which Zig can't call: these stay in C
//! (code/qcommon/com_varargs.c), as small as they get.  Com_Init and Com_Frame
//! there only set the place to come back to and call Com_InitBody and
//! Com_FrameBody here.  An error jumps out over any Zig that is running, so
//! nothing here holds what a defer would have to give back.
//!
//! The same as the C, which src/qcommon/common_test.zig compares against,
//! with these bugs fixed the same way:
//!  - An error's text went into 4096 bytes without a limit.
//!  - Info_Print (serverinfo, systeminfo, dumpuser, clientinfo) copied keys
//!    and values into 512 bytes each on its stack, and they can be longer: a
//!    player's userinfo holds 1023, so one could crash the server when an
//!    admin looked at them.
//!  - A filter (cmdlist, cvarlist, files) with a ? or a [ past the name's
//!    end went on reading after it, as did one with a [ that isn't closed
//!    after its own end; and the text after a * was copied into 1024 bytes
//!    without a limit.
//!  - The ERR_NEED_CD of a server left the mark that an error is being
//!    handled, and the next error ended the game.
//!  - A packet too long for a message was never freed, nor one whose handling
//!    ended in an error.
//!  - A journal being replayed was believed: a length of data below 0 or past
//!    anything, data that isn't there, and as a pointer to free what was one
//!    when it was written.  When it couldn't be opened, the journal was to be
//!    turned off by a cvar it doesn't go by, and the game ended instead.
//!  - fs_game, which a server sends, went into the name of the key file
//!    without a limit.
//!  - While the player hosted a game, all packets went to its server, and
//!    with them the masters' lists and other servers' answers: the server
//!    list stayed empty.
//!  - Milliseconds scaled past an int's range were left to the processor, and
//!    "freeze nan" never ended.
//!
//! Characters are signed, as on x86, which Com_HashKey's result (a part of
//! the key packets are encoded with) and the order in the [a-z] of a filter
//! that minds the case need.  (One that doesn't gave toupper negative numbers,
//! which only some libraries bear: now it has them unsigned, as glibc did.)
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const c = @import("server_c");
const memory = @import("memory.zig");

comptime {
    _ = @import("complete.zig");
}

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_sprintf(dest: [*c]u8, size: c_int, fmt: [*:0]const u8, ...) void;
extern fn va(format: [*:0]const u8, ...) [*c]u8;
extern fn FS_Printf(f: c.fileHandle_t, fmt: [*:0]const u8, ...) void;
extern fn Sys_Error(fmt: [*:0]const u8, ...) noreturn;
extern fn CL_CDKeyValidate(key: [*c]const u8, checksum: [*c]const u8) c.qboolean;

/// Of the dedicated server's binary, or the client's (com_varargs.c)
extern const com_dedicatedBuild: c_int;
pub fn dedicatedBuild() bool {
    return com_dedicatedBuild != 0;
}
extern const com_versionString: u8; // the first of its characters

const Cvar = [*c]c.cvar_t;

pub export var demo_protocols: [4]c_int = .{ 66, 67, 68, 0 };

/// Events are written here, and config files there
pub export var com_journalFile: c.fileHandle_t = 0;
pub export var com_journalDataFile: c.fileHandle_t = 0;
var logfile: c.fileHandle_t = 0;

pub export var com_viewlog: Cvar = null;
pub export var com_speeds: Cvar = null;
pub export var com_developer: Cvar = null;
pub export var com_dedicated: Cvar = null;
pub export var com_timescale: Cvar = null;
pub export var com_journal: Cvar = null;
pub export var com_altivec: Cvar = null;
pub export var com_sv_running: Cvar = null;
pub export var com_cl_running: Cvar = null;
pub export var com_version: Cvar = null;
pub export var com_blood: Cvar = null;
pub export var com_buildScript: Cvar = null;
pub export var cl_paused: Cvar = null;
pub export var sv_paused: Cvar = null;
pub export var cl_packetdelay: Cvar = null;
pub export var sv_packetdelay: Cvar = null;
pub export var cl_packetjitter: Cvar = null;
pub export var sv_packetjitter: Cvar = null;
pub export var com_cameraMode: Cvar = null;
pub export var com_logfileName: Cvar = null;
var fixedtime: Cvar = null;
var dropsim: Cvar = null; // 0 to 1, packets dropped
var maxfps: Cvar = null;
var yield_cpu: Cvar = null; // sleep until the next frame, rather than spin
var timedemo: Cvar = null;
var com_logfile: Cvar = null; // 1: buffered, 2: flushed after each print
var showtrace: Cvar = null;
var intro_played: Cvar = null;

// com_speeds' times
pub export var time_game: c_int = 0;
pub export var time_frontend: c_int = 0;
pub export var time_backend: c_int = 0;

pub export var com_frameTime: c_int = 0;
pub export var com_frameMsec: c_int = 0;
var frame_number: c_int = 0;

pub export var com_errorEntered: c.qboolean = 0;
pub export var com_fullyInitialized: c.qboolean = 0;

/// Sys_Milliseconds: a function, but on Windows a pointer to one
pub const milliseconds = if (builtin.os.tag == .windows) struct {
    extern var Sys_Milliseconds: ?*const fn () callconv(.c) c_int;
    fn get() c_int {
        return Sys_Milliseconds.?();
    }
}.get else c.Sys_Milliseconds;

// ---- printing --------------------------------------------------------------

var redirect: ?struct { buffer: [*:0]u8, size: c_int, flush: *const fn ([*c]u8) callconv(.c) void } = null;
var opening_log = false;

/// What is printed from here on goes into a buffer, as rcon's answer
export fn Com_BeginRedirect(buffer: [*c]u8, buffersize: c_int, flush: ?*const fn ([*c]u8) callconv(.c) void) void {
    const f = flush orelse return; // (not inside the struct: it would be set by half)
    if (buffer == null or buffersize == 0) return;
    redirect = .{ .buffer = @ptrCast(buffer), .size = buffersize, .flush = f };
    buffer[0] = 0;
}

export fn Com_EndRedirect() void {
    if (redirect) |r| r.flush(r.buffer);
    redirect = null;
}

/// What Com_Printf does with its text
export fn Com_PrintMessage(msg: [*:0]u8) void {
    const len = std.mem.len(msg);
    if (redirect) |r| {
        if (r.size - 1 < cast(c_int, len + std.mem.len(r.buffer))) {
            r.flush(r.buffer);
            r.buffer[0] = 0;
        }
        c.Q_strcat(r.buffer, r.size, msg);
        return;
    }

    if (com_dedicated != null and com_dedicated.*.integer == 0) c.CL_ConsolePrint(msg);
    c.Sys_Print(msg);

    if (com_logfile == null or com_logfile.*.integer == 0) return;
    if (logfile == 0 and c.FS_Initialized() != 0 and !opening_log) openLog();
    if (logfile != 0 and c.FS_Initialized() != 0) _ = c.FS_Write(msg, cast(c_int, len), logfile);
}

fn openLog() void {
    opening_log = true; // what is printed meanwhile doesn't try again
    var now: c.time_t = undefined;
    _ = c.time(&now);
    const when = c.localtime(&now);
    logfile = c.FS_FOpenFileWrite(com_logfileName.*.string);
    if (logfile != 0) {
        Com_Printf("logfile opened on %s\n", c.asctime(when));
        // so that it is all there after a crash
        if (1 < com_logfile.*.integer) c.FS_ForceFlush(logfile);
    } else {
        Com_Printf("Opening %s failed!\n", com_logfileName.*.string);
        c.Cvar_SetValue("logfile", 0);
    }
    opening_log = false;
}

// ---- errors ----------------------------------------------------------------

var error_message: [c.MAXPRINTMSG]u8 = @splat(0);
var last_error_time: c_int = 0;
var error_count: c_int = 0;

/// What Com_Error does with its text.  Comes back if the game goes on from
/// where the frame began.
export fn Com_ErrorMessage(code_in: c_int, msg: [*:0]const u8) void {
    var code = code_in;
    // a script must know that something failed
    if (com_buildScript != null and com_buildScript.*.integer != 0) code = c.ERR_FATAL;

    // one after the other: it won't get better
    const now = milliseconds();
    if (now -% last_error_time < 100) {
        error_count += 1;
        if (3 < error_count) code = c.ERR_FATAL;
    } else {
        error_count = 0;
    }
    last_error_time = now;

    if (com_errorEntered != 0) Sys_Error("recursive error after: %s", &error_message);
    com_errorEntered = c.qtrue;
    c.Q_strncpyz(&error_message, msg, error_message.len);

    if (code != c.ERR_DISCONNECT and code != c.ERR_NEED_CD) c.Cvar_Set("com_errorMessage", &error_message);

    switch (code) {
        c.ERR_DISCONNECT, c.ERR_SERVERDISCONNECT => leave(),
        c.ERR_DROP => {
            Com_Printf("********************\nERROR: %s\n********************\n", &error_message);
            c.SV_Shutdown(va("Server crashed: %s", &error_message));
            leave();
        },
        c.ERR_NEED_CD => {
            c.SV_Shutdown(@constCast("Server didn't have CD"));
            if (com_cl_running != null and com_cl_running.*.integer != 0) {
                c.CL_Disconnect(c.qtrue);
                c.CL_FlushMemory();
                com_errorEntered = c.qfalse;
                c.CL_CDDialog();
            } else {
                Com_Printf("Server didn't have CD\n");
                com_errorEntered = c.qfalse;
            }
            c.FS_PureServerSetLoadedPaks("", "");
        },
        else => {
            c.CL_Shutdown();
            c.SV_Shutdown(va("Server fatal crashed: %s", &error_message));
            Com_Shutdown();
            Sys_Error("%s", &error_message);
        },
    }
}

/// Back to the menu
fn leave() void {
    c.CL_Disconnect(c.qtrue);
    c.CL_FlushMemory();
    // so that our own files can be read
    c.FS_PureServerSetLoadedPaks("", "");
    com_errorEntered = c.qfalse;
}

/// The quit command
export fn Com_Quit_f() callconv(.c) void {
    // an error in the middle of it ends here too
    if (com_errorEntered == 0) {
        c.SV_Shutdown(@constCast("Server quit"));
        c.CL_Shutdown();
        Com_Shutdown();
        c.FS_Shutdown(c.qtrue);
    }
    c.Sys_Quit();
}

export fn Com_Shutdown() void {
    for ([_]*c.fileHandle_t{ &logfile, &com_journalFile, &com_journalDataFile }) |f| {
        if (f.* != 0) c.FS_FCloseFile(f.*);
        f.* = 0;
    }
}

// ---- the command line ------------------------------------------------------

/// +set this that +map there: the commands, cut at each + (but in quotes)
var lines: [32][*:0]u8 = undefined;
var num_lines: usize = 0;

fn parseCommandLine(text: [*:0]u8) void {
    var quoted = false;
    lines[0] = text;
    num_lines = 1;
    var p = text;
    while (p[0] != 0) : (p += 1) {
        if (p[0] == '"') quoted = !quoted;
        // (a file's could have real lines)
        if ((p[0] == '+' and !quoted) or p[0] == '\n' or p[0] == '\r') {
            if (num_lines == lines.len) return;
            lines[num_lines] = p + 1;
            num_lines += 1;
            p[0] = 0;
        }
    }
}

/// Whether the command line has "safe": q3config.cfg is left alone then
export fn Com_SafeMode() c.qboolean {
    for (lines[0..num_lines]) |line| {
        c.Cmd_TokenizeString(line);
        if (c.Q_stricmp(c.Cmd_Argv(0), "safe") == 0 or c.Q_stricmp(c.Cmd_Argv(0), "cvar_restart") == 0) {
            line[0] = 0;
            return c.qtrue;
        }
    }
    return c.qfalse;
}

/// Sets what the command line does, or only the cvar match, as those needed
/// before there are files
export fn Com_StartupVariable(match: [*c]const u8) void {
    for (lines[0..num_lines]) |line| {
        c.Cmd_TokenizeString(line);
        if (c.strcmp(c.Cmd_Argv(0), "set") != 0) continue;
        const name = c.Cmd_Argv(1);
        if (match != null and c.strcmp(name, match) != 0) continue;
        c.Cvar_Set(name, c.Cmd_Argv(2));
        c.Cvar_Get(name, "", 0).*.flags |= c.CVAR_USER_CREATED;
    }
}

/// The command line's commands, to be run.  Whether any wasn't a set.
fn addStartupCommands() bool {
    var added = false;
    for (lines[0..num_lines]) |line| {
        if (line[0] == 0) continue;
        if (c.Q_stricmpn(line, "set", 3) != 0) added = true;
        c.Cbuf_AddText(line);
        c.Cbuf_AddText("\n");
    }
    return added;
}

// ---- text ------------------------------------------------------------------

/// An info string, a line for each key
export fn Info_Print(info: [*:0]const u8) void {
    var buf: [c.BIG_INFO_STRING]u8 = undefined;
    var s = info;
    if (s[0] == '\\') s += 1;
    while (s[0] != 0) {
        var n: usize = 0;
        while (s[0] != 0 and s[0] != '\\') : (s += 1) {
            if (n + 1 < buf.len) {
                buf[n] = s[0];
                n += 1;
            }
        }
        while (n < 20) : (n += 1) buf[n] = ' ';
        buf[n] = 0;
        Com_Printf("%s", &buf);

        if (s[0] == 0) {
            Com_Printf("MISSING VALUE\n");
            return;
        }

        s += 1;
        n = 0;
        while (s[0] != 0 and s[0] != '\\') : (s += 1) {
            if (n + 1 < buf.len) {
                buf[n] = s[0];
                n += 1;
            }
        }
        buf[n] = 0;
        if (s[0] != 0) s += 1;
        Com_Printf("%s\n", &buf);
    }
}

/// A character to compare: signed, but unsigned when the case doesn't
/// matter, as from toupper
fn folded(ch: u8, case: bool) i16 {
    return if (case) @as(i8, @bitCast(ch)) else std.ascii.toUpper(ch);
}

/// Where text first is in s
fn contains(s: []const u8, text: []const u8, case: bool) ?usize {
    if (s.len < text.len) return null;
    for (0..s.len - text.len + 1) |i| {
        for (s[i..][0..text.len], text) |a, b| {
            if (folded(a, case) != folded(b, case)) break;
        } else return i;
    }
    return null;
}

/// Whether name begins as filter says: * for anything, ? for a character,
/// [a-z0] for one of these, [[ for a [
export fn Com_Filter(filter_in: [*:0]const u8, name_in: [*:0]const u8, casesensitive: c_int) c_int {
    const case = casesensitive != 0;
    var filter = filter_in;
    var name = name_in;
    while (filter[0] != 0) {
        if (filter[0] == '*') {
            filter += 1;
            var n: usize = 0;
            while (filter[n] != 0 and filter[n] != '*' and filter[n] != '?') n += 1;
            if (c.MAX_TOKEN_CHARS <= n) return 0;
            if (n != 0) {
                const i = contains(std.mem.span(name), filter[0..n], case) orelse return 0;
                name += i + n;
                filter += n;
            }
        } else if (filter[0] == '?') {
            if (name[0] == 0) return 0;
            filter += 1;
            name += 1;
        } else if (filter[0] == '[' and filter[1] == '[') {
            filter += 1;
        } else if (filter[0] == '[') {
            if (name[0] == 0) return 0;
            filter += 1;
            const ch = folded(name[0], case);
            var found = false;
            while (filter[0] != 0 and !found) {
                if (filter[0] == ']' and filter[1] != ']') break;
                const from = folded(filter[0], case);
                if (filter[1] == '-' and filter[2] != 0 and (filter[2] != ']' or filter[3] == ']')) {
                    found = from <= ch and ch <= folded(filter[2], case);
                    filter += 3;
                } else {
                    found = from == ch;
                    filter += 1;
                }
            }
            if (!found) return 0;
            while (filter[0] != 0 and !(filter[0] == ']' and filter[1] != ']')) filter += 1;
            if (filter[0] != 0) filter += 1;
            name += 1;
        } else {
            if (folded(filter[0], case) != folded(name[0], case)) return 0;
            filter += 1;
            name += 1;
        }
    }
    return 1;
}

/// Com_Filter for names of files, with any of / \ : between folders
export fn Com_FilterPath(filter: [*:0]const u8, name: [*:0]const u8, casesensitive: c_int) c_int {
    var new_filter: [c.MAX_QPATH:0]u8 = undefined;
    var new_name: [c.MAX_QPATH:0]u8 = undefined;
    for ([_][]u8{ &new_filter, &new_name }, [_][*:0]const u8{ filter, name }) |to, from| {
        var i: usize = 0;
        while (i < c.MAX_QPATH - 1 and from[i] != 0) : (i += 1) {
            to[i] = if (from[i] == '\\' or from[i] == ':') '/' else from[i];
        }
        to[i] = 0;
    }
    return Com_Filter(&new_filter, &new_name, casesensitive);
}

export fn Com_HashKey(string: [*]const u8, maxlen: c_int) c_int {
    var hash: i32 = 0;
    var i: i32 = 0;
    while (i < maxlen and string[cast(usize, i)] != 0) : (i += 1) {
        hash +%= @as(i32, @as(i8, @bitCast(string[cast(usize, i)]))) *% (119 +% i);
    }
    return hash ^ (hash >> 10) ^ (hash >> 20);
}

/// The time of day, and the seconds since 1970
export fn Com_RealTime(qtime: ?*align(1) c.qtime_t) c_int {
    const t = c.time(null);
    if (qtime) |q| {
        // (the game asks in every player's move, and it took 8 us there)
        if (real_time == null or real_time.?.at != t) real_time = inSeconds(t);
        if (real_time) |last| q.* = last.is;
    }
    return @truncate(t);
}
/// the last second someone asked about
var real_time: ?Second = null;
const Second = struct { at: c.time_t, is: c.qtime_t };

fn inSeconds(t: c.time_t) ?Second {
    const tms = c.localtime(&t);
    if (tms == null) return null;
    var q: c.qtime_t = undefined;
    inline for (.{ "tm_sec", "tm_min", "tm_hour", "tm_mday", "tm_mon", "tm_year", "tm_wday", "tm_yday", "tm_isdst" }) |f| {
        @field(q, f) = @field(tms.*, f);
    }
    return .{ .at = t, .is = q };
}

extern fn acos(x: f64) f64;

/// Never past pi.  (The game's modules have it from here too.)
export fn Q_acos(x: f32) f32 {
    const angle: f32 = cast(f32, acos(x));
    if (std.math.pi < @as(f64, angle) or @as(f64, angle) < -std.math.pi) return cast(f32, @as(f64, std.math.pi));
    return angle;
}

/// The system's, or else not very random
export fn Com_RandomBytes(string: [*]u8, len: c_int) void {
    if (c.Sys_RandomBytes(string, len) != 0) return;
    Com_Printf("Com_RandomBytes: using weak randomization\n");
    c.srand(@truncate(@as(u64, @bitCast(@as(i64, c.time(null))))));
    var i: usize = 0;
    while (i < len) : (i += 1) string[i] = cast(u8, @rem(c.rand(), 255));
}

// ---- events and their journal ----------------------------------------------

/// Events that Com_Milliseconds took and that wait for the loop
var pushed: [1024]c.sysEvent_t = undefined;
var pushed_head: c_uint = 0;
var pushed_tail: c_uint = 0;
var push_warned = false;
/// No event has more data with it
const max_journal_block = 0x10000;

fn initJournaling() void {
    Com_StartupVariable("journal");
    com_journal = c.Cvar_Get("journal", "0", c.CVAR_INIT);
    if (com_journal.*.integer == 0) return;

    if (com_journal.*.integer == 1) {
        Com_Printf("Journaling events\n");
        com_journalFile = c.FS_FOpenFileWrite("journal.dat");
        com_journalDataFile = c.FS_FOpenFileWrite("journaldata.dat");
    } else if (com_journal.*.integer == 2) {
        Com_Printf("Replaying journaled events\n");
        _ = c.FS_FOpenFileRead("journal.dat", &com_journalFile, c.qtrue);
        _ = c.FS_FOpenFileRead("journaldata.dat", &com_journalDataFile, c.qtrue);
    }

    if (com_journalFile == 0 or com_journalDataFile == 0) {
        c.Cvar_Set("journal", "0");
        if (com_journalFile != 0) c.FS_FCloseFile(com_journalFile);
        if (com_journalDataFile != 0) c.FS_FCloseFile(com_journalDataFile);
        com_journalFile = 0;
        com_journalDataFile = 0;
        Com_Printf("Couldn't open journal files\n");
    }
}

/// The next event, of the system or the journal
fn realEvent() c.sysEvent_t {
    var ev: c.sysEvent_t = undefined;
    if (com_journal.*.integer == 2) {
        readJournal(&ev, @sizeOf(c.sysEvent_t));
        ev.evPtr = null; // what the file has was a pointer once
        if (ev.evPtrLength < 0 or max_journal_block < ev.evPtrLength) Com_Error(c.ERR_FATAL, "Error reading from journal file");
        if (ev.evPtrLength != 0) {
            ev.evPtr = c.Z_Malloc(ev.evPtrLength + 1);
            readJournal(ev.evPtr, ev.evPtrLength);
        }
    } else {
        ev = c.Sys_GetEvent();
        if (com_journal.*.integer == 1) {
            writeJournal(&ev, @sizeOf(c.sysEvent_t));
            if (ev.evPtrLength != 0) writeJournal(ev.evPtr, ev.evPtrLength);
        }
    }
    return ev;
}

fn readJournal(to: ?*anyopaque, len: c_int) void {
    if (c.FS_Read(to, len, com_journalFile) != len) Com_Error(c.ERR_FATAL, "Error reading from journal file");
}

fn writeJournal(from: ?*const anyopaque, len: c_int) void {
    if (c.FS_Write(from, len, com_journalFile) != len) Com_Error(c.ERR_FATAL, "Error writing to journal file");
}

fn pushEvent(event: c.sysEvent_t) void {
    const ev = &pushed[pushed_head % pushed.len];
    if (pushed.len <= pushed_head -% pushed_tail) {
        // the oldest goes; said once, or it would only take more time
        if (!push_warned) {
            push_warned = true;
            Com_Printf("WARNING: Com_PushEvent overflow\n");
        }
        if (ev.evPtr != null) c.Z_Free(ev.evPtr);
        pushed_tail +%= 1;
    } else {
        push_warned = false;
    }
    ev.* = event;
    pushed_head +%= 1;
}

fn nextEvent() c.sysEvent_t {
    if (pushed_head == pushed_tail) return realEvent();
    pushed_tail +%= 1;
    return pushed[(pushed_tail -% 1) % pushed.len];
}

/// Answers to what the client asked of others (a master's list, a server's
/// info and status) are the client's while it hosts a game, too
fn clientsAnswer(buf: *const c.msg_t) bool {
    if (com_dedicated.*.integer != 0 or buf.cursize < 4) return false;
    const data = buf.data[0..cast(usize, buf.cursize)];
    if (!std.mem.startsWith(u8, data, "\xff\xff\xff\xff")) return false;
    for ([_][]const u8{ "getserversResponse", "infoResponse", "statusResponse" }) |word| {
        if (std.mem.startsWith(u8, data[4..], word)) return true;
    }
    return false;
}

fn serverPacket(from: c.netadr_t, buf: *c.msg_t) void {
    const start = if (com_speeds.*.integer != 0) milliseconds() else 0;
    c.SV_PacketEvent(from, buf);
    if (com_speeds.*.integer != 0) {
        const msec = milliseconds() -% start;
        if (com_speeds.*.integer == 3) Com_Printf("SV_PacketEvent time: %i\n", msec);
    }
}

var drop_seed: c_int = 0;

/// Everything that came since the last time; returns the last event's time
export fn Com_EventLoop() c_int {
    // a whole message, with the sequence number Netchan_Process puts in front
    // of one it puts together from fragments
    var data: [c.MAX_MSGLEN + 4]u8 = undefined;
    var buf: c.msg_t = undefined;
    var from: c.netadr_t = undefined;
    c.MSG_Init(&buf, &data, data.len);

    while (true) {
        c.NET_FlushPacketQueue();
        const ev = nextEvent();
        switch (ev.evType) {
            c.SE_NONE => {
                // the packets between the local player and their server
                while (c.NET_GetLoopPacket(c.NS_CLIENT, &from, &buf) != 0) c.CL_PacketEvent(from, &buf);
                while (c.NET_GetLoopPacket(c.NS_SERVER, &from, &buf) != 0) {
                    // (none of a server that just shut down)
                    if (com_sv_running.*.integer != 0) serverPacket(from, &buf);
                }
                return ev.evTime;
            },
            c.SE_KEY => c.CL_KeyEvent(ev.evValue, @bitCast(ev.evValue2), @bitCast(ev.evTime)),
            c.SE_CHAR => c.CL_CharEvent(ev.evValue),
            c.SE_MOUSE => c.CL_MouseEvent(ev.evValue, ev.evValue2, ev.evTime),
            c.SE_JOYSTICK_AXIS => c.CL_JoystickEvent(ev.evValue, ev.evValue2, ev.evTime),
            c.SE_CONSOLE => if (ev.evPtr != null) {
                c.Cbuf_AddText(@ptrCast(ev.evPtr));
                c.Cbuf_AddText("\n");
            },
            c.SE_PACKET => {
                if (packet(&ev, &from, &buf)) {
                    if (com_sv_running.*.integer != 0 and !clientsAnswer(&buf)) serverPacket(from, &buf) else c.CL_PacketEvent(from, &buf);
                }
                continue; // packet() freed it
            },
            else => Com_Error(c.ERR_FATAL, "Com_EventLoop: bad event type %i", ev.evType),
        }
        if (ev.evPtr != null) c.Z_Free(ev.evPtr);
    }
}

/// Copies a packet out of its event, which has an address and the bytes
/// behind it, and frees it: before anything that can end in an error, which
/// doesn't come back.  A message put together from fragments needs the room of
/// buf.  False if there is none to handle.
fn packet(ev: *const c.sysEvent_t, from: *c.netadr_t, buf: *c.msg_t) bool {
    const take = take: {
        // com_dropsim: a connection that loses packets (not the loopback's)
        if (0 < dropsim.*.value and c.Q_random(&drop_seed) < dropsim.*.value) break :take false;
        buf.cursize = if (ev.evPtr != null) ev.evPtrLength - @sizeOf(c.netadr_t) else -1;
        if (buf.cursize < 0 or buf.maxsize < buf.cursize) {
            Com_Printf("Com_EventLoop: oversize packet\n");
            break :take false;
        }
        const bytes: [*]const u8 = @ptrCast(ev.evPtr);
        @memcpy(std.mem.asBytes(from), bytes[0..@sizeOf(c.netadr_t)]);
        const len: usize = cast(usize, buf.cursize);
        @memcpy(buf.data[0..len], bytes[@sizeOf(c.netadr_t)..][0..len]);
        break :take true;
    };
    if (ev.evPtr != null) c.Z_Free(ev.evPtr);
    return take;
}

/// The time, for measuring, but the same when a journal is replayed
export fn Com_Milliseconds() c_int {
    while (true) {
        const ev = realEvent();
        if (ev.evType == c.SE_NONE) return ev.evTime;
        pushEvent(ev);
    }
}

// ---- commands to try things ------------------------------------------------

fn Com_Error_f() callconv(.c) void {
    if (1 < c.Cmd_Argc()) Com_Error(c.ERR_DROP, "Testing drop error");
    Com_Error(c.ERR_FATAL, "Testing fatal error");
}

/// Stands still for so many seconds
fn Com_Freeze_f() callconv(.c) void {
    if (c.Cmd_Argc() != 2) {
        Com_Printf("freeze <seconds>\n");
        return;
    }
    const s: f32 = cast(f32, c.atof(c.Cmd_Argv(1)));
    const start = Com_Milliseconds();
    while (cast(f64, Com_Milliseconds() -% start) * 0.001 <= s) {}
}

fn Com_Crash_f() callconv(.c) void {
    @trap();
}

// ---- the CD key ------------------------------------------------------------

/// Of the game and of a mod, 16 characters each (com_varargs.c)
extern var cl_cdkey: [34]u8;
const no_key = "                ";

/// The key in a game's folder, or spaces
fn readKey(game: [*:0]const u8, key: [*]u8) void {
    var f: c.fileHandle_t = 0;
    var name: [c.MAX_OSPATH]u8 = undefined;
    var buffer: [33]u8 = @splat(0);
    Com_sprintf(&name, name.len, "%s/q3key", game);
    _ = c.FS_SV_FOpenFileRead(&name, &f);
    if (f != 0) {
        _ = c.FS_Read(&buffer, 16, f);
        c.FS_FCloseFile(f);
    }
    c.Q_strncpyz(key, if (f != 0 and CL_CDKeyValidate(&buffer, null) != 0) &buffer else no_key, 17);
}

export fn Com_ReadCDKey(game: [*:0]const u8) void {
    readKey(game, &cl_cdkey);
}

export fn Com_AppendCDKey(game: [*:0]const u8) void {
    readKey(game, cl_cdkey[16..]);
}

/// For nobody else to read
const private_files = if (builtin.os.tag == .windows) struct {
    fn set(mask: c_uint) c_uint {
        return mask;
    }
} else struct {
    extern fn umask(mask: std.c.mode_t) std.c.mode_t;
    fn set(mask: c_uint) c_uint {
        return umask(@intCast(mask));
    }
};

fn writeKey(game: [*:0]const u8, key_in: [*c]const u8) void {
    var name: [c.MAX_OSPATH]u8 = undefined;
    var key: [17]u8 = undefined;
    Com_sprintf(&name, name.len, "%s/q3key", game);
    c.Q_strncpyz(&key, key_in, key.len);
    if (CL_CDKeyValidate(&key, null) == 0) return;

    const mask = private_files.set(0o077);
    const f = c.FS_SV_FOpenFileWrite(&name);
    if (f == 0) {
        Com_Printf("Couldn't write CD key to %s.\n", &name);
    } else {
        _ = c.FS_Write(&key, 16, f);
        FS_Printf(f, "\n// generated by quake, do not modify\r\n");
        FS_Printf(f, "// Do not give this file to ANYONE.\r\n");
        FS_Printf(f, "// id Software and Activision will NOT ask you to send this file to them.\r\n");
        c.FS_FCloseFile(f);
    }
    _ = private_files.set(mask);
}

// ---- the config ------------------------------------------------------------

fn writeConfig(filename: [*:0]const u8) void {
    const f = c.FS_FOpenFileWrite(filename);
    if (f == 0) {
        Com_Printf("Couldn't write %s.\n", filename);
        return;
    }
    FS_Printf(f, "// generated by quake, do not modify\n");
    c.Key_WriteBindings(f);
    c.Cvar_WriteVariables(f);
    c.FS_FCloseFile(f);
}

/// The key bindings and the archived cvars, if any changed
fn writeConfiguration() void {
    // nothing of a game that didn't get through its start
    if (com_fullyInitialized == 0) return;
    if (c.cvar_modifiedFlags & c.CVAR_ARCHIVE == 0) return;
    c.cvar_modifiedFlags &= ~@as(c_int, c.CVAR_ARCHIVE);

    writeConfig("q3config.cfg");

    if (dedicatedBuild()) return;
    const fs = c.Cvar_Get("fs_game", "", c.CVAR_INIT | c.CVAR_SYSTEMINFO);
    if (c.UI_usesUniqueCDKey() != 0 and fs != null and fs.*.string[0] != 0) {
        writeKey(fs.*.string, cl_cdkey[16..]);
    } else {
        writeKey(c.BASEGAME, &cl_cdkey);
    }
}

/// The writeconfig command
fn Com_WriteConfig_f() callconv(.c) void {
    if (c.Cmd_Argc() != 2) {
        Com_Printf("Usage: writeconfig <filename>\n");
        return;
    }
    var filename: [c.MAX_QPATH:0]u8 = undefined;
    c.Q_strncpyz(&filename, c.Cmd_Argv(1), filename.len);
    c.COM_DefaultExtension(&filename, filename.len, ".cfg");
    Com_Printf("Writing %s.\n", &filename);
    writeConfig(&filename);
}

// ---- the start -------------------------------------------------------------

var altivec: ?bool = null;

fn detectAltivec() void {
    // only if the user wants it
    if (com_altivec.*.integer == 0) return;
    if (altivec == null) altivec = c.Sys_DetectAltivec() != 0;
    if (!altivec.?) c.Cvar_Set("com_altivec", "0");
}

/// Com_Init, with a place for errors to come back to
export fn Com_InitBody(command_line: [*:0]u8) void {
    // before anything pushes one
    pushed = std.mem.zeroes(@TypeOf(pushed));
    pushed_head = 0;
    pushed_tail = 0;

    memory.initSmallZone();
    c.Cvar_Init();
    parseCommandLine(command_line);
    c.Cbuf_Init();
    memory.initZone();
    c.Cmd_Init();

    // the command line is stronger than the config files
    Com_StartupVariable(null);
    Com_StartupVariable("developer");

    // before the configs, which bind keys
    c.CL_InitKeyCommands();
    c.FS_InitFilesystem();
    initJournaling();

    c.Cbuf_AddText("exec default.cfg\n");
    if (Com_SafeMode() == 0) c.Cbuf_AddText("exec q3config.cfg\n");
    c.Cbuf_AddText("exec autoexec.cfg\n");
    c.Cbuf_Execute();
    Com_StartupVariable(null);

    // the hunk's size goes by this
    com_dedicated = if (dedicatedBuild()) c.Cvar_Get("dedicated", "2", c.CVAR_ROM) else c.Cvar_Get("dedicated", "0", c.CVAR_LATCH);
    memory.initHunk();

    // what changes from here on is written to the config
    c.cvar_modifiedFlags &= ~@as(c_int, c.CVAR_ARCHIVE);

    com_altivec = c.Cvar_Get("com_altivec", "1", c.CVAR_ARCHIVE);
    maxfps = c.Cvar_Get("com_maxfps", "85", c.CVAR_ARCHIVE);
    yield_cpu = c.Cvar_Get("com_yieldCPU", "1", c.CVAR_ARCHIVE);
    com_blood = c.Cvar_Get("com_blood", "1", c.CVAR_ARCHIVE);

    com_developer = c.Cvar_Get("developer", "0", c.CVAR_TEMP);
    com_logfile = c.Cvar_Get("logfile", "0", c.CVAR_TEMP);
    com_logfileName = c.Cvar_Get("logfileName", "qconsole.log", c.CVAR_ARCHIVE);

    com_timescale = c.Cvar_Get("timescale", "1", c.CVAR_CHEAT | c.CVAR_SYSTEMINFO);
    fixedtime = c.Cvar_Get("fixedtime", "0", c.CVAR_CHEAT);
    showtrace = c.Cvar_Get("com_showtrace", "0", c.CVAR_CHEAT);
    dropsim = c.Cvar_Get("com_dropsim", "0", c.CVAR_CHEAT);
    com_viewlog = c.Cvar_Get("viewlog", "0", c.CVAR_CHEAT);
    com_speeds = c.Cvar_Get("com_speeds", "0", 0);
    timedemo = c.Cvar_Get("timedemo", "0", c.CVAR_CHEAT);
    com_cameraMode = c.Cvar_Get("com_cameraMode", "0", c.CVAR_CHEAT);

    cl_paused = c.Cvar_Get("cl_paused", "0", c.CVAR_ROM);
    sv_paused = c.Cvar_Get("sv_paused", "0", c.CVAR_ROM);
    cl_packetdelay = c.Cvar_Get("cl_packetdelay", "0", c.CVAR_CHEAT);
    sv_packetdelay = c.Cvar_Get("sv_packetdelay", "0", c.CVAR_CHEAT);
    cl_packetjitter = c.Cvar_Get("cl_packetjitter", "0", c.CVAR_CHEAT);
    sv_packetjitter = c.Cvar_Get("sv_packetjitter", "0", c.CVAR_CHEAT);
    com_sv_running = c.Cvar_Get("sv_running", "0", c.CVAR_ROM);
    com_cl_running = c.Cvar_Get("cl_running", "0", c.CVAR_ROM);
    com_buildScript = c.Cvar_Get("com_buildScript", "0", 0);
    intro_played = c.Cvar_Get("com_introplayed", "0", c.CVAR_ARCHIVE);

    if (com_dedicated.*.integer != 0 and com_viewlog.*.integer == 0) c.Cvar_Set("viewlog", "1");

    if (com_developer.*.integer != 0) {
        c.Cmd_AddCommand("error", &Com_Error_f);
        c.Cmd_AddCommand("crash", &Com_Crash_f);
        c.Cmd_AddCommand("freeze", &Com_Freeze_f);
    }
    c.Cmd_AddCommand("quit", &Com_Quit_f);
    c.Cmd_AddCommand("changeVectors", &c.MSG_ReportChangeVectors_f);
    c.Cmd_AddCommand("writeconfig", &Com_WriteConfig_f);

    com_version = c.Cvar_Get("version", &com_versionString, c.CVAR_ROM | c.CVAR_SERVERINFO);

    c.Sys_Init();
    c.Netchan_Init(Com_Milliseconds() & 0xffff); // a port nobody else has, with luck
    c.VM_Init();
    c.SV_Init();

    com_dedicated.*.modified = c.qfalse;
    if (com_dedicated.*.integer == 0) {
        c.CL_Init();
        c.Sys_ShowConsole(com_viewlog.*.integer, c.qfalse);
    }

    // a map the command line starts takes its serverid from this
    com_frameTime = Com_Milliseconds();

    if (!addStartupCommands() and com_dedicated.*.integer == 0) {
        c.Cbuf_AddText("cinematic idlogo.RoQ\n");
        if (intro_played.*.integer == 0) {
            c.Cvar_Set(intro_played.*.name, "1");
            c.Cvar_Set("nextmap", "cinematic intro.RoQ");
        }
    }

    c.Cvar_Set("r_uiFullScreen", "1");
    c.CL_StartHunkUsers();
    c.Cvar_Set("ui_singlePlayerActive", "0");

    com_fullyInitialized = c.qtrue;
    detectAltivec();
    Com_Printf("--- Common Initialization Complete ---\n");
}

// ---- the frame -------------------------------------------------------------

/// Truncated; INT_MIN for what no int holds and NaN, as x86 does
fn toInt(f: f32) c_int {
    if (-2147483648.0 <= f and f < 2147483648.0) return cast(c_int, f);
    return std.math.minInt(c_int);
}

/// A frame's time, as the cvars to try things want it, and not too long
fn modifyMsec(msec_in: c_int) c_int {
    var msec = msec_in;
    if (fixedtime.*.integer != 0) {
        msec = fixedtime.*.integer;
    } else if (com_timescale.*.value != 0) {
        msec = toInt(cast(f32, msec) * com_timescale.*.value);
    } else if (com_cameraMode.*.integer != 0) {
        msec = 0;
    }
    if (msec < 1 and com_timescale.*.value != 0) msec = 1;

    var most: c_int = 5000;
    if (com_dedicated.*.integer != 0) {
        if (com_sv_running.*.integer != 0 and 500 < msec) Com_Printf("Hitch warning: %i msec frame time\n", msec);
    } else if (com_sv_running.*.integer != 0) {
        // a local game: so that nobody falls off an edge in a hitch.  (The
        // client of another server keeps to its time.)
        most = 200;
    }
    return @min(msec, most);
}

fn speedsTime() c_int {
    return if (com_speeds.*.integer != 0) milliseconds() else 0;
}

extern fn Sys_Wait(msec: c_int) void; // sys_varargs.c

var last_time: c_int = 0;

/// Com_Frame, with a place for errors to come back to
export fn Com_FrameBody() void {
    writeConfiguration();

    if (com_viewlog.*.modified != 0) {
        if (com_dedicated.*.value == 0) c.Sys_ShowConsole(com_viewlog.*.integer, c.qfalse);
        com_viewlog.*.modified = c.qfalse;
    }

    const before_first_events = speedsTime();

    // no more frames than com_maxfps; as many as there can be to time a demo
    const least = if (com_dedicated.*.integer == 0 and c.CL_TimingDemo() != 0)
        0
    else if (com_dedicated.*.integer == 0 and 0 < maxfps.*.integer and timedemo.*.integer == 0 and c.CL_IsDownloading() == 0)
        @divTrunc(1000, maxfps.*.integer)
    else
        1;
    var msec: c_int = undefined;
    while (true) {
        com_frameTime = Com_EventLoop();
        if (com_frameTime < last_time) last_time = com_frameTime; // possible on the first frame
        msec = com_frameTime -% last_time;
        if (least <= msec) break;
        // Not through the last one, which may be nearly over.  One at a time,
        // to see to packets and keys in between.
        if (yield_cpu.*.integer != 0 and 1 < least - msec) Sys_Wait(1);
    }
    c.CL_FrameDue();
    c.Cbuf_Execute();

    if (com_altivec.*.modified != 0) {
        detectAltivec();
        com_altivec.*.modified = c.qfalse;
    }

    last_time = com_frameTime;
    com_frameMsec = msec;
    msec = modifyMsec(msec);

    const before_server = speedsTime();
    c.SV_Frame(msec);

    // dedicated was changed: the client starts or ends, after the server may
    // have started and before the client wants to connect to it
    if (com_dedicated.*.modified != 0) {
        _ = c.Cvar_Get("dedicated", "0", 0); // takes the latched value
        com_dedicated.*.modified = c.qfalse;
        if (com_dedicated.*.integer == 0) {
            c.CL_Init();
            c.Sys_ShowConsole(com_viewlog.*.integer, c.qfalse);
            c.CL_StartHunkUsers(); // the frame below needs the menus
        } else {
            c.CL_Shutdown();
            c.Sys_ShowConsole(1, c.qtrue);
        }
    }

    var before_events: c_int = 0;
    var before_client: c_int = 0;
    var after: c_int = 0;
    if (com_dedicated.*.integer == 0) {
        // again, for what the server just sent
        before_events = speedsTime();
        _ = Com_EventLoop();
        c.Cbuf_Execute();

        before_client = speedsTime();
        c.CL_Frame(msec);
        after = speedsTime();
    }

    if (com_speeds.*.integer != 0) {
        const sv = before_events -% before_server -% time_game;
        const ev = before_server -% before_first_events +% before_client -% before_events;
        const cl = after -% before_client -% (time_frontend +% time_backend);
        Com_Printf("frame:%i all:%3i sv:%3i ev:%3i cl:%3i gm:%3i rf:%3i bk:%3i\n", frame_number, after -% before_server, sv, ev, cl, time_game, time_frontend, time_backend);
    }

    if (showtrace.*.integer != 0) {
        Com_Printf("%4i traces  (%ib %ip) %4i points\n", c_traces, c_brush_traces, c_patch_traces, c_pointcontents);
        c_traces = 0;
        c_brush_traces = 0;
        c_patch_traces = 0;
        c_pointcontents = 0;
    }

    frame_number +%= 1;
}

// src/cm/load.zig's
extern var c_traces: c_int;
extern var c_brush_traces: c_int;
extern var c_patch_traces: c_int;
extern var c_pointcontents: c_int;
