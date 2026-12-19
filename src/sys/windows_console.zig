//! What is typed into the console window or comes through a pipe, in Zig (port
//! of a part of code/win32/win_sys.c).  A thread reads it, as nothing else
//! works for cmd.exe, PowerShell and a pipe alike.
const std = @import("std");
const c = @import("server_c");
const win32 = @import("win32.zig");

const Line = [c.MAX_STRING_CHARS]u8;

/// The thread's while there is nothing in it, the engine's while there is
var line: Line = undefined;
var line_len: usize = 0;
var ready: std.atomic.Value(bool) = .init(false);

var buffer: [1024]u8 = undefined;
var have: u32 = 0;
var used: u32 = 0;

/// The next line, with its end, or a part of one that is longer; "" at the end.
/// Not with stdio: exit closes its files, and may wait for the one that is
/// being read.
fn readLine(in: win32.HANDLE, to: *Line) []u8 {
    var len: usize = 0;
    while (len < to.len - 1) {
        if (used == have) {
            used = 0;
            if (win32.ReadFile(in, &buffer, buffer.len, &have, null) == 0) have = 0;
            if (have == 0) break;
        }
        to[len] = buffer[used];
        used += 1;
        len += 1;
        if (to[len - 1] == '\n') break;
    }
    return to[0..len];
}

fn reader(in: win32.HANDLE) void {
    while (true) {
        while (ready.load(.acquire)) win32.Sleep(5);
        const text = readLine(in, &line);
        if (text.len == 0) return;
        line_len = std.mem.trimEnd(u8, text, "\r\n").len;
        ready.store(true, .release);
    }
}

/// Sys_ConsoleInputInit: none if there is nothing to read from (a client
/// started from the Explorer)
pub fn init() void {
    const in = win32.GetStdHandle(@bitCast(@as(i32, -10))); // STD_INPUT_HANDLE
    if (in == null or win32.GetFileType(in) == 0) return;
    const thread = std.Thread.spawn(.{}, reader, .{in}) catch return;
    thread.detach();
}

/// Sys_ConsoleInput: what was entered, if anything; good until the next call
pub fn input() ?[]const u8 {
    const static = struct {
        var text: Line = undefined;
    };
    if (!ready.load(.acquire)) return null;
    const text = static.text[0..line_len];
    @memcpy(text, line[0..line_len]);
    ready.store(false, .release);
    return std.mem.sliceTo(text, 0);
}
