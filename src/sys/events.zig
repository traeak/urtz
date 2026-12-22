//! The queue of what happens to the engine, in Zig (port of a part of
//! code/unix/unix_main.c and code/win32/win_sys.c): keys and the mouse from the
//! window, lines from the terminal, packets from the network, each with the
//! time it came.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const builtin = @import("builtin");
const windows = builtin.os.tag == .windows;
const console = if (windows) @import("windows_console.zig") else @import("terminal.zig");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Sys_SendKeyEvents() void;
extern fn IN_Frame() void;
extern fn Sys_GetPacket(from: *c.netadr_t, message: *c.msg_t) c.qboolean;

const Event = c.sysEvent_t;

/// Sys_Milliseconds: a function, but on Windows a pointer to one
const milliseconds = if (windows) struct {
    extern var Sys_Milliseconds: *const fn () callconv(.c) c_int;
    fn get() c_int {
        return Sys_Milliseconds();
    }
}.get else c.Sys_Milliseconds;

var queue: [256]Event = undefined;
var first: usize = 0;
var count: usize = 0;
var packet: [c.MAX_MSGLEN]u8 = undefined;

fn next() ?Event {
    if (count == 0) return null;
    const event = queue[first];
    first = (first + 1) % queue.len;
    count -= 1;
    return event;
}

/// Sys_QueEvent: time 0 is now; data is the zone's, and goes to whoever
/// handles the event
export fn Sys_QueEvent(time: c_int, kind: c.sysEventType_t, value: c_int, value2: c_int, len: c_int, data: ?*anyopaque) void {
    if (count == queue.len) {
        Com_Printf("Sys_QueEvent: overflow\n");
        const lost = next().?;
        if (lost.evPtr != null) c.Z_Free(lost.evPtr);
    }
    queue[(first + count) % queue.len] = .{
        .evTime = if (time == 0) milliseconds() else time,
        .evType = kind,
        .evValue = value,
        .evValue2 = value2,
        .evPtrLength = len,
        .evPtr = data,
    };
    count += 1;
}

/// Sys_GetEvent: the next there is, or SE_NONE with the time
export fn Sys_GetEvent() Event {
    if (next()) |event| return event;

    Sys_SendKeyEvents(); // (the window's)

    if (console.input()) |line| {
        const len: c_int = cast(c_int, line.len + 1);
        const copy: [*]u8 = @ptrCast(c.Z_Malloc(len));
        @memcpy(copy[0..line.len], line);
        copy[line.len] = 0;
        Sys_QueEvent(0, c.SE_CONSOLE, 0, 0, len, copy);
    }

    IN_Frame();

    var message: c.msg_t = undefined;
    var from: c.netadr_t = undefined;
    c.MSG_Init(&message, &packet, packet.len);
    if (Sys_GetPacket(&from, &message) != 0) {
        // who it is from, then what it says
        const size: usize = cast(usize, message.cursize);
        const len = @sizeOf(c.netadr_t) + size;
        const copy: [*]u8 = @ptrCast(c.Z_Malloc(cast(c_int, len)));
        @memcpy(copy[0..@sizeOf(c.netadr_t)], std.mem.asBytes(&from));
        @memcpy(copy[@sizeOf(c.netadr_t)..len], message.data[0..size]);
        Sys_QueEvent(0, c.SE_PACKET, 0, 0, cast(c_int, len), copy);
    }

    if (next()) |event| return event;
    var none = std.mem.zeroes(Event);
    none.evTime = milliseconds();
    return none;
}
