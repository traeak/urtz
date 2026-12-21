//! The bot library's log file (l_log.c), opened by the "log" library
//! variable.  Log_Write and Log_WriteTimeStamped, printf-like, are C
//! (l_logwrite.c) and write to Log_FilePointer.
//!
//! Faults of the C, fixed here and in the C (tested in util_test.zig):
//!  - a name of 1024 characters or more was kept without its end, and then
//!    printed.
//!  - a close that failed (a full disk) kept the closed file, which the next
//!    write used.

const std = @import("std");
const c = @import("botlib_c");

const MAX_LOGFILENAMESIZE = 1024;

var filename: [MAX_LOGFILENAMESIZE]u8 = @splat(0);
var fp: ?*c.FILE = null;

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

export fn Log_Open(name: [*c]const u8) void {
    if (c.LibVarValue(str("log"), str("0")) == 0) return;
    if (name == null or name[0] == 0) {
        c.botimport.Print.?(c.PRT_MESSAGE, str("openlog <filename>\n"));
        return;
    }
    if (fp != null) {
        c.botimport.Print.?(c.PRT_ERROR, str("log file %s is already opened\n"), &filename);
        return;
    }
    fp = c.fopen(name, "wb");
    if (fp == null) {
        c.botimport.Print.?(c.PRT_ERROR, str("can't open the log file %s\n"), name);
        return;
    }
    const len = @min(std.mem.len(name), MAX_LOGFILENAMESIZE - 1);
    @memcpy(filename[0..len], name[0..len]);
    @memset(filename[len..], 0);
    c.botimport.Print.?(c.PRT_MESSAGE, str("Opened log %s\n"), &filename);
}

export fn Log_Close() void {
    const f = fp orelse return;
    fp = null;
    if (c.fclose(f) != 0) {
        c.botimport.Print.?(c.PRT_ERROR, str("can't close log file %s\n"), &filename);
        return;
    }
    c.botimport.Print.?(c.PRT_MESSAGE, str("Closed log %s\n"), &filename);
}

export fn Log_Shutdown() void {
    if (fp != null) Log_Close();
}

export fn Log_FilePointer() ?*c.FILE {
    return fp;
}

export fn Log_Flush() void {
    if (fp) |f| _ = c.fflush(f);
}
