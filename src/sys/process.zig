//! What unix_main.zig and windows_main.zig have in common.
const std = @import("std");
const c = @import("server_c");

extern fn IN_Init() void;
extern fn IN_Shutdown() void;

/// Of the clipboard's text: up to the first of these after something else
pub fn firstLine(text: []const u8) []const u8 {
    const ends = "\n\r\x08";
    const start = std.mem.findNone(u8, text, ends) orelse return text;
    return text[0 .. std.mem.findAnyPos(u8, text, start, ends) orelse text.len];
}

/// The arguments as one line; it stays, as Com_Init keeps what it points to
pub fn commandLine(args: []const [*:0]const u8) [*:0]u8 {
    var len: usize = 1;
    for (args) |arg| len += std.mem.len(arg) + 1;
    const line = std.heap.c_allocator.alloc(u8, len) catch @panic("out of memory");
    var at: usize = 0;
    for (args, 0..) |arg, i| {
        if (i != 0) {
            line[at] = ' ';
            at += 1;
        }
        const text = std.mem.span(arg);
        @memcpy(line[at..][0..text.len], text);
        at += text.len;
    }
    line[at] = 0;
    return line[0..at :0];
}

/// in_restart
pub fn restartInput() callconv(.c) void {
    IN_Shutdown();
    IN_Init();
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
