//! C ABI of the network message code (src/net/msg.zig): the MSG_* functions
//! of code/qcommon/qcommon.h, and Huff_Compress / Huff_Decompress.  Errors
//! become Com_Error calls with the C code's messages.
const std = @import("std");
const cast = @import("cast").cast;
const msg = @import("msg.zig");
const Msg = msg.Msg;

const ERR_FATAL: c_int = 0;
const ERR_DROP: c_int = 1;
extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;

const Cvar = extern struct {
    name: ?[*:0]u8,
    string: ?[*:0]u8,
    resetString: ?[*:0]u8,
    latchedString: ?[*:0]u8,
    flags: c_int,
    modified: c_int,
    modificationCount: c_int,
    value: f32,
    integer: c_int,
    next: ?*Cvar,
    hashNext: ?*Cvar,
};
/// Defined by the client (cl_main.c) or, in the dedicated server, by
/// null_client.c.
extern var cl_shownet: ?*Cvar;

fn shownet() i32 {
    return if (cl_shownet) |c| c.integer else 0;
}

fn fail(e: msg.Error) noreturn {
    const v = msg.err_value;
    switch (e) {
        error.BadWriteBits => Com_Error(ERR_DROP, "MSG_WriteBits: bad bits %i", v),
        error.BadOobBits => Com_Error(ERR_DROP, "can't read %d bits\n", v),
        error.BadEntityNumber => Com_Error(ERR_DROP, "Bad delta entity number: %i", v),
        error.BadEntityNumberWrite => Com_Error(ERR_FATAL, "MSG_WriteDeltaEntity: Bad entity number: %i", v),
        error.BadEntityFieldCount => Com_Error(ERR_DROP, "MSG_ReadDeltaEntity: invalid field count %i", v),
        error.BadPlayerFieldCount => Com_Error(ERR_DROP, "MSG_ReadDeltaPlayerstate: invalid field count %i", v),
    }
}

/// cl_shownet output, printed in one piece (Com_Printf takes up to 4 KB).
const Log = struct {
    buf: [4096]u8 = undefined,
    w: std.Io.Writer = undefined,

    fn writer(l: *Log) *std.Io.Writer {
        l.w = .fixed(l.buf[0 .. l.buf.len - 1]);
        return &l.w;
    }

    fn flush(l: *Log) void {
        if (l.w.end == 0) return;
        l.buf[l.w.end] = 0;
        Com_Printf("%s", @as([*:0]const u8, @ptrCast(&l.buf)));
    }
};

// ---------------------------------------------------------------------------

export fn MSG_Init(buf: *Msg, data: [*]u8, length: c_int) void {
    msg.initCodec();
    buf.* = std.mem.zeroes(Msg);
    buf.data = data;
    buf.maxsize = length;
}

export fn MSG_InitOOB(buf: *Msg, data: [*]u8, length: c_int) void {
    MSG_Init(buf, data, length);
    buf.oob = 1;
}

export fn MSG_Clear(buf: *Msg) void {
    buf.cursize = 0;
    buf.overflowed = 0;
    buf.bit = 0;
}

export fn MSG_Bitstream(buf: *Msg) void {
    buf.oob = 0;
}

export fn MSG_BeginReading(m: *Msg) void {
    m.readcount = 0;
    m.bit = 0;
    m.oob = 0;
}

export fn MSG_BeginReadingOOB(m: *Msg) void {
    m.readcount = 0;
    m.bit = 0;
    m.oob = 1;
}

/// Copies `src` and its contents into `data` (`length` bytes).  Unlike the
/// C code, the copy's maxsize is capped at `length`.
export fn MSG_Copy(buf: *Msg, data: [*]u8, length: c_int, src: *const Msg) void {
    if (length < src.cursize or src.cursize < 0) {
        Com_Error(ERR_DROP, "MSG_Copy: can't copy into a smaller msg_t buffer");
    }
    buf.* = src.*;
    buf.data = data;
    buf.maxsize = @min(src.maxsize, length);
    const n: usize = cast(usize, src.cursize);
    @memcpy(data[0..n], src.data[0..n]);
}

export fn MSG_WriteBits(m: *Msg, value: c_int, bits: c_int) void {
    msg.initCodec();
    msg.writeBits(m, value, bits) catch |e| fail(e);
}

export fn MSG_ReadBits(m: *Msg, bits: c_int) c_int {
    msg.initCodec();
    return msg.readBits(m, bits) catch |e| fail(e);
}

export fn MSG_WriteChar(m: *Msg, c: c_int) void {
    MSG_WriteBits(m, c, 8);
}
export fn MSG_WriteByte(m: *Msg, c: c_int) void {
    MSG_WriteBits(m, c, 8);
}
export fn MSG_WriteShort(m: *Msg, c: c_int) void {
    MSG_WriteBits(m, c, 16);
}
export fn MSG_WriteLong(m: *Msg, c: c_int) void {
    MSG_WriteBits(m, c, 32);
}
export fn MSG_WriteFloat(m: *Msg, f: f32) void {
    MSG_WriteBits(m, @bitCast(f), 32);
}

export fn MSG_WriteData(m: *Msg, data: ?*const anyopaque, length: c_int) void {
    if (length <= 0) return;
    const p: [*]const u8 = @ptrCast(data.?);
    msg.initCodec();
    msg.writeData(m, p[0..cast(usize, length)]) catch |e| fail(e);
}

export fn MSG_WriteString(m: *Msg, s: ?[*:0]const u8) void {
    msg.initCodec();
    if (!(msg.writeString(m, s, msg.max_string_chars) catch |e| fail(e))) {
        Com_Printf("MSG_WriteString: MAX_STRING_CHARS");
    }
}

export fn MSG_WriteBigString(m: *Msg, s: ?[*:0]const u8) void {
    msg.initCodec();
    if (!(msg.writeString(m, s, msg.big_info_string) catch |e| fail(e))) {
        Com_Printf("MSG_WriteString: BIG_INFO_STRING");
    }
}

export fn MSG_WriteAngle16(m: *Msg, f: f32) void {
    msg.initCodec();
    msg.writeAngle16(m, f) catch |e| fail(e);
}

export fn MSG_ReadChar(m: *Msg) c_int {
    msg.initCodec();
    return msg.readChar(m) catch |e| fail(e);
}
export fn MSG_ReadByte(m: *Msg) c_int {
    msg.initCodec();
    return msg.readByte(m) catch |e| fail(e);
}
export fn MSG_ReadShort(m: *Msg) c_int {
    msg.initCodec();
    return msg.readShort(m) catch |e| fail(e);
}
export fn MSG_ReadLong(m: *Msg) c_int {
    msg.initCodec();
    return msg.readLong(m) catch |e| fail(e);
}
export fn MSG_ReadFloat(m: *Msg) f32 {
    msg.initCodec();
    return msg.readFloat(m) catch |e| fail(e);
}
export fn MSG_ReadAngle16(m: *Msg) f32 {
    msg.initCodec();
    return msg.readAngle16(m) catch |e| fail(e);
}

export fn MSG_ReadData(m: *Msg, data: ?*anyopaque, len: c_int) void {
    if (len <= 0) return;
    const p: [*]u8 = @ptrCast(data.?);
    msg.initCodec();
    msg.readData(m, p[0..cast(usize, len)]) catch |e| fail(e);
}

// Each returns its own static buffer, as in msg.c.
var string_buf: [msg.max_string_chars]u8 = undefined;
var big_string_buf: [msg.big_info_string]u8 = undefined;
var line_buf: [msg.max_string_chars]u8 = undefined;

export fn MSG_ReadString(m: *Msg) [*:0]u8 {
    msg.initCodec();
    return (msg.readString(m, &string_buf, false) catch |e| fail(e)).ptr;
}
export fn MSG_ReadBigString(m: *Msg) [*:0]u8 {
    msg.initCodec();
    return (msg.readString(m, &big_string_buf, false) catch |e| fail(e)).ptr;
}
export fn MSG_ReadStringLine(m: *Msg) [*:0]u8 {
    msg.initCodec();
    return (msg.readString(m, &line_buf, true) catch |e| fail(e)).ptr;
}

export fn MSG_WriteDeltaUsercmd(m: *Msg, from: *const msg.Usercmd, to: *const msg.Usercmd) void {
    msg.initCodec();
    msg.writeDeltaUsercmd(m, from, to) catch |e| fail(e);
}
export fn MSG_ReadDeltaUsercmd(m: *Msg, from: *const msg.Usercmd, to: *msg.Usercmd) void {
    msg.initCodec();
    msg.readDeltaUsercmd(m, from, to) catch |e| fail(e);
}
export fn MSG_WriteDeltaUsercmdKey(m: *Msg, key: c_int, from: *const msg.Usercmd, to: *const msg.Usercmd) void {
    msg.initCodec();
    msg.writeDeltaUsercmdKey(m, key, from, to) catch |e| fail(e);
}
export fn MSG_ReadDeltaUsercmdKey(m: *Msg, key: c_int, from: *const msg.Usercmd, to: *msg.Usercmd) void {
    msg.initCodec();
    msg.readDeltaUsercmdKey(m, key, from, to) catch |e| fail(e);
}

export fn MSG_WriteDeltaEntity(m: *Msg, from: ?*const msg.EntityState, to: ?*const msg.EntityState, force: c_int) void {
    msg.initCodec();
    msg.writeDeltaEntity(m, from, to, force != 0) catch |e| fail(e);
}

export fn MSG_ReadDeltaEntity(m: *Msg, from: *const msg.EntityState, to: *msg.EntityState, number: c_int) void {
    msg.initCodec();
    var log: Log = .{};
    msg.readDeltaEntity(m, from, to, number, shownet(), log.writer()) catch |e| {
        log.flush();
        fail(e);
    };
    log.flush();
}

export fn MSG_WriteDeltaPlayerstate(m: *Msg, from: ?*const msg.PlayerState, to: *const msg.PlayerState) void {
    msg.initCodec();
    msg.writeDeltaPlayerstate(m, from, to) catch |e| fail(e);
}

export fn MSG_ReadDeltaPlayerstate(m: *Msg, from: ?*const msg.PlayerState, to: *msg.PlayerState) void {
    msg.initCodec();
    var log: Log = .{};
    msg.readDeltaPlayerstate(m, from, to, shownet(), log.writer()) catch |e| {
        log.flush();
        fail(e);
    };
    log.flush();
}

/// The "changeVectors" command.  msg.c printed field change counts that
/// nothing ever counted, so it printed nothing; so does this.
export fn MSG_ReportChangeVectors_f() void {}

export fn Huff_Compress(m: *Msg, offset: c_int) void {
    _ = msg.compress(m, offset);
}

export fn Huff_Decompress(m: *Msg, offset: c_int) void {
    _ = msg.decompress(m, offset);
}
