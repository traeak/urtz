//! Differential test of src/net/msg.zig against the original msg.c and
//! huffman.c (test/msg_ref.c, symbols renamed ref_*).  Both sides get the
//! same buffers; the reference's are followed by zeroed slack, so where the
//! C code reads past the end it sees what the port does (zeros) and where
//! it writes past the end the damage is visible.  MSG_BENCH=1 also times
//! both.
const std = @import("std");
const cast = @import("cast").cast;
const msg = @import("msg.zig");
const Msg = msg.Msg;
const Usercmd = msg.Usercmd;
const EntityState = msg.EntityState;
const PlayerState = msg.PlayerState;
const testing = std.testing;

// ---- the reference ----------------------------------------------------------

const RefField = extern struct { name: [*:0]const u8, offset: c_int, bits: c_int };
extern const ref_entityStateFields: [51]RefField;
extern const ref_playerStateFields: [48]RefField;
extern const ref_layout: [14]c_int;
extern var ref_log: [65536]u8;
extern var ref_log_len: c_int;
extern fn ref_set_shownet(value: c_int) void;

extern fn ref_MSG_Init(buf: *Msg, data: [*]u8, length: c_int) void;
extern fn ref_MSG_InitOOB(buf: *Msg, data: [*]u8, length: c_int) void;
extern fn ref_try_WriteBits(m: *Msg, value: c_int, bits: c_int) c_int;
extern fn ref_try_ReadBits(m: *Msg, bits: c_int, out: *c_int) c_int;
extern fn ref_MSG_ReadChar(m: *Msg) c_int;
extern fn ref_MSG_ReadByte(m: *Msg) c_int;
extern fn ref_MSG_ReadShort(m: *Msg) c_int;
extern fn ref_MSG_ReadLong(m: *Msg) c_int;
extern fn ref_MSG_ReadFloat(m: *Msg) f32;
extern fn ref_MSG_ReadAngle16(m: *Msg) f32;
extern fn ref_MSG_ReadString(m: *Msg) [*:0]u8;
extern fn ref_MSG_ReadBigString(m: *Msg) [*:0]u8;
extern fn ref_MSG_ReadStringLine(m: *Msg) [*:0]u8;
extern fn ref_MSG_WriteString(m: *Msg, s: ?[*:0]const u8) void;
extern fn ref_MSG_WriteBigString(m: *Msg, s: ?[*:0]const u8) void;
extern fn ref_MSG_WriteAngle(m: *Msg, f: f32) void;
extern fn ref_MSG_WriteAngle16(m: *Msg, f: f32) void;
extern fn ref_MSG_WriteDeltaFloat(m: *Msg, old: f32, new: f32) void;
extern fn ref_MSG_ReadDeltaFloat(m: *Msg, old: f32) f32;
extern fn ref_MSG_WriteDeltaKeyFloat(m: *Msg, key: c_int, old: f32, new: f32) void;
extern fn ref_MSG_ReadDeltaKeyFloat(m: *Msg, key: c_int, old: f32) f32;
extern fn ref_MSG_WriteDeltaUsercmd(m: *Msg, from: *const Usercmd, to: *const Usercmd) void;
extern fn ref_MSG_ReadDeltaUsercmd(m: *Msg, from: *const Usercmd, to: *Usercmd) void;
extern fn ref_MSG_WriteDeltaUsercmdKey(m: *Msg, key: c_int, from: *const Usercmd, to: *const Usercmd) void;
extern fn ref_MSG_ReadDeltaUsercmdKey(m: *Msg, key: c_int, from: *const Usercmd, to: *Usercmd) void;
extern fn ref_try_WriteDeltaEntity(m: *Msg, from: ?*const EntityState, to: ?*const EntityState, force: c_int) c_int;
extern fn ref_try_ReadDeltaEntity(m: *Msg, from: *const EntityState, to: *EntityState, number: c_int) c_int;
extern fn ref_MSG_WriteDeltaPlayerstate(m: *Msg, from: ?*const PlayerState, to: *const PlayerState) void;
extern fn ref_try_ReadDeltaPlayerstate(m: *Msg, from: ?*const PlayerState, to: *PlayerState) c_int;
extern fn ref_Huff_Compress(m: *Msg, offset: c_int) void;
extern fn ref_Huff_Decompress(m: *Msg, offset: c_int) void;

const slack = 4096;
const Rng = std.Random.DefaultPrng;

/// A message for each side over identical buffers; the reference's has
/// zeroed slack after `size` bytes.
const Pair = struct {
    ours_buf: []u8,
    ref_buf: []u8,
    ours: Msg,
    ref: Msg,

    fn init(size: usize, oob: bool) !Pair {
        var p: Pair = .{
            .ours_buf = try testing.allocator.alloc(u8, size),
            .ref_buf = try testing.allocator.alloc(u8, size + slack),
            .ours = undefined,
            .ref = undefined,
        };
        @memset(p.ours_buf, 0);
        @memset(p.ref_buf, 0);
        msg.initCodec();
        p.ours = std.mem.zeroes(Msg);
        p.ours.data = p.ours_buf.ptr;
        p.ours.maxsize = cast(c_int, size);
        p.ours.oob = @intFromBool(oob);
        if (oob) ref_MSG_InitOOB(&p.ref, p.ref_buf.ptr, cast(c_int, size)) else ref_MSG_Init(&p.ref, p.ref_buf.ptr, cast(c_int, size));
        return p;
    }

    fn deinit(p: *Pair) void {
        testing.allocator.free(p.ours_buf);
        testing.allocator.free(p.ref_buf);
    }

    /// Same contents in both, for reading.
    fn fill(p: *Pair, bytes: []const u8) void {
        @memcpy(p.ours_buf[0..bytes.len], bytes);
        @memcpy(p.ref_buf[0..bytes.len], bytes);
        p.ours.cursize = cast(c_int, bytes.len);
        p.ref.cursize = cast(c_int, bytes.len);
    }

    fn beginReading(p: *Pair, oob: bool) void {
        for ([_]*Msg{ &p.ours, &p.ref }) |m| {
            m.readcount = 0;
            m.bit = 0;
            m.oob = @intFromBool(oob);
        }
    }

    /// The messages agree, buffers included.
    fn expectSame(p: *const Pair) !void {
        try expectMsg(&p.ours, &p.ref);
        try testing.expectEqualSlices(u8, p.ref_buf[0..p.ours_buf.len], p.ours_buf);
        // The reference stayed inside its buffer.
        try testing.expect(std.mem.allEqual(u8, p.ref_buf[p.ours_buf.len..], 0));
    }
};

fn expectMsg(a: *const Msg, b: *const Msg) !void {
    try testing.expectEqual(b.overflowed, a.overflowed);
    try testing.expectEqual(b.oob, a.oob);
    try testing.expectEqual(b.maxsize, a.maxsize);
    try testing.expectEqual(b.cursize, a.cursize);
    try testing.expectEqual(b.readcount, a.readcount);
    try testing.expectEqual(b.bit, a.bit);
}

/// Values with the edges in: small, wide, negative, all bits.
fn randValue(r: std.Random) i32 {
    return switch (r.uintLessThan(u8, 6)) {
        0 => r.intRangeAtMost(i32, -2, 2),
        1 => r.int(u8),
        2 => r.int(i16),
        3 => r.int(i32),
        4 => @bitCast(@as(u32, 1) << r.int(u5)),
        else => -%@as(i32, @bitCast(@as(u32, 1) << r.int(u5))),
    };
}

/// Floats with the awkward ones in.
fn randFloat(r: std.Random) f32 {
    return switch (r.uintLessThan(u8, 10)) {
        0 => 0.0,
        1 => -0.0,
        2 => std.math.nan(f32),
        3 => if (r.boolean()) std.math.inf(f32) else -std.math.inf(f32),
        4 => cast(f32, r.intRangeAtMost(i32, -4100, 4100)),
        5 => cast(f32, r.int(i32)),
        6 => (r.float(f32) - 0.5) * 1e10,
        7 => @bitCast(r.int(u32)),
        8 => -4096.0,
        else => (r.float(f32) - 0.5) * 8192,
    };
}

// ---- layout -----------------------------------------------------------------

test "structures and field tables match msg.c" {
    const want = [_]usize{
        @sizeOf(Msg),         @offsetOf(Msg, "data"),       @offsetOf(Msg, "bit"),
        @sizeOf(Usercmd),     @offsetOf(Usercmd, "weapon"), @offsetOf(Usercmd, "upmove"),
        @sizeOf(EntityState), @sizeOf(PlayerState),         @offsetOf(PlayerState, "stats"),
        @offsetOf(PlayerState, "powerups"), @offsetOf(PlayerState, "ammo"), 4 * @sizeOf(usize) + 4 * 4, // cvar_t.integer
        msg.entity_fields.len,              msg.player_fields.len,
    };
    for (want, ref_layout) |w, r| try testing.expectEqual(cast(usize, r), w);
    for (msg.entity_fields, ref_entityStateFields) |f, r| {
        try testing.expectEqualStrings(std.mem.span(r.name), f.name);
        try testing.expectEqual(cast(usize, r.offset), f.word * 4);
        try testing.expectEqual(r.bits, f.bits);
    }
    for (msg.player_fields, ref_playerStateFields) |f, r| {
        try testing.expectEqualStrings(std.mem.span(r.name), f.name);
        try testing.expectEqual(cast(usize, r.offset), f.word * 4);
        try testing.expectEqual(r.bits, f.bits);
    }
}

// ---- bits ---------------------------------------------------------------------

test "every byte codes as in msg.c" {
    var p = try Pair.init(64, false);
    defer p.deinit();
    for (0..256) |b| {
        for ([_]*Msg{ &p.ours, &p.ref }) |m| {
            m.cursize = 0;
            m.bit = 0;
        }
        try msg.writeBits(&p.ours, cast(i32, b), 8);
        try testing.expectEqual(0, ref_try_WriteBits(&p.ref, cast(c_int, b), 8));
        try p.expectSame();
        // and decodes back
        p.beginReading(false);
        var got: c_int = 0;
        try testing.expectEqual(0, ref_try_ReadBits(&p.ref, 8, &got));
        try testing.expectEqual(cast(i32, b), got);
        try testing.expectEqual(got, try msg.readBits(&p.ours, 8));
    }
}

/// A width the reference handles without undefined behaviour: msg.c's sign
/// extension shifts by (width & ~7) - 1, so -1..-7 and -32 are out.
fn randWidth(r: std.Random) i32 {
    while (true) {
        const w = r.intRangeAtMost(i32, -31, 32);
        if (w != 0 and !(w < 0 and -8 < w)) return w;
    }
}

test "writes match msg.c" {
    var rng = Rng.init(1);
    const r = rng.random();
    var refused: usize = 0;
    for (0..3000) |round| {
        const oob = round % 4 == 0;
        const size = r.intRangeAtMost(usize, 4, 200);
        var p = try Pair.init(size, oob);
        defer p.deinit();
        for (0..r.intRangeAtMost(usize, 1, 120)) |_| {
            const bits: i32 = if (oob) ([_]i32{ 8, 16, 32 })[r.uintLessThan(usize, 3)] else randWidth(r);
            const v = randValue(r);
            const before = p.ours;
            try msg.writeBits(&p.ours, v, bits);
            try testing.expectEqual(0, ref_try_WriteBits(&p.ref, v, bits));
            if (p.ours.overflowed != 0 and p.ref.overflowed == 0) {
                // Refused: only where msg.c ran past the buffer.
                try testing.expect(p.ref.maxsize < p.ref.cursize);
                try testing.expectEqual(before.bit, p.ours.bit);
                refused += 1;
                break;
            }
            try p.expectSame();
            if (p.ours.overflowed != 0) break;
        }
    }
    try testing.expect(0 < refused);
}

test "no byte of what the buffer held before is sent" {
    msg.initCodec();
    var whole: usize = 0;
    for (1..33) |bits| for (1..12) |times| {
        var ends: [2][]const u8 = undefined;
        var bufs: [2][128]u8 = .{ @splat(0xaa), @splat(0x55) };
        for (&bufs, &ends) |*buf, *end| {
            var m = std.mem.zeroes(Msg);
            m.data = buf;
            m.maxsize = buf.len;
            for (0..times) |i| try msg.writeBits(&m, cast(i32, i * 5), cast(i32, bits));
            whole += @intFromBool(m.bit & 7 == 0);
            end.* = buf[0..cast(usize, m.cursize)];
        }
        try testing.expectEqualSlices(u8, ends[0], ends[1]);
    };
    try testing.expect(20 < whole);
}

test "bad widths raise the same errors" {
    var p = try Pair.init(64, false);
    defer p.deinit();
    for ([_]i32{ 0, -32, 33, 100, -100 }) |w| {
        try testing.expectError(error.BadWriteBits, msg.writeBits(&p.ours, 1, w));
        try testing.expectEqual(1, ref_try_WriteBits(&p.ref, 1, w));
    }
    var o = try Pair.init(64, true);
    defer o.deinit();
    for ([_]i32{ 1, 7, 12, 24, 31 }) |w| {
        try testing.expectError(error.BadOobBits, msg.writeBits(&o.ours, 1, w));
        try testing.expectEqual(1, ref_try_WriteBits(&o.ref, 1, w));
        var out: c_int = 0;
        try testing.expectError(error.BadOobBits, msg.readBits(&o.ours, w));
        try testing.expectEqual(1, ref_try_ReadBits(&o.ref, w, &out));
    }
}

test "reads of any bytes match msg.c" {
    var rng = Rng.init(2);
    const r = rng.random();
    var bytes: [600]u8 = undefined;
    for (0..3000) |round| {
        const oob = round % 4 == 0;
        const size = r.intRangeAtMost(usize, 1, bytes.len);
        r.bytes(bytes[0..size]);
        var p = try Pair.init(size, oob);
        defer p.deinit();
        // Fill all of the buffer, but say less of it is the message.
        p.fill(bytes[0..size]);
        const cursize: c_int = cast(c_int, r.intRangeAtMost(usize, 0, size));
        p.ours.cursize = cursize;
        p.ref.cursize = cursize;
        p.beginReading(oob);
        for (0..r.intRangeAtMost(usize, 1, 200)) |_| {
            // Stay well inside the reference's slack.
            if ((cast(c_int, size) + slack / 2) * 8 < p.ref.bit) break;
            switch (r.uintLessThan(u8, 8)) {
                0 => try testing.expectEqual(ref_MSG_ReadChar(&p.ref), try msg.readChar(&p.ours)),
                1 => try testing.expectEqual(ref_MSG_ReadByte(&p.ref), try msg.readByte(&p.ours)),
                2 => try testing.expectEqual(ref_MSG_ReadShort(&p.ref), try msg.readShort(&p.ours)),
                3 => try testing.expectEqual(ref_MSG_ReadLong(&p.ref), try msg.readLong(&p.ours)),
                4 => try expectFloat(ref_MSG_ReadFloat(&p.ref), try msg.readFloat(&p.ours)),
                5 => try expectFloat(ref_MSG_ReadAngle16(&p.ref), try msg.readAngle16(&p.ours)),
                else => {
                    const bits: i32 = if (oob) ([_]i32{ 8, 16, 32, -8, -16 })[r.uintLessThan(usize, 5)] else randWidth(r);
                    var want: c_int = 0;
                    try testing.expectEqual(0, ref_try_ReadBits(&p.ref, bits, &want));
                    try testing.expectEqual(want, try msg.readBits(&p.ours, bits));
                },
            }
            try expectMsg(&p.ours, &p.ref);
        }
    }
}

fn expectFloat(want: f32, got: f32) !void {
    try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(got)));
}

test "reads past the end of the buffer see zeros" {
    var p = try Pair.init(3, false);
    defer p.deinit();
    p.fill(&.{ 0xff, 0xff, 0xff });
    p.beginReading(false);
    for (0..400) |_| {
        var want: c_int = 0;
        try testing.expectEqual(0, ref_try_ReadBits(&p.ref, 32, &want));
        try testing.expectEqual(want, try msg.readBits(&p.ours, 32));
    }
    try expectMsg(&p.ours, &p.ref);
}

// ---- strings and angles -------------------------------------------------------

test "strings match msg.c" {
    var rng = Rng.init(3);
    const r = rng.random();
    var text: [9000]u8 = undefined;
    var out: [msg.big_info_string]u8 = undefined;
    for (0..400) |round| {
        const len: usize = switch (round % 4) {
            0 => r.uintLessThan(usize, 40),
            1 => r.intRangeAtMost(usize, 1020, 1030),
            2 => r.intRangeAtMost(usize, 8185, 8195),
            else => r.uintLessThan(usize, 2000),
        };
        for (text[0..len]) |*c| c.* = switch (r.uintLessThan(u8, 6)) {
            0 => '%',
            1 => '\n',
            2 => r.intRangeAtMost(u8, 128, 255),
            else => r.intRangeAtMost(u8, 1, 127),
        };
        text[len] = 0;
        const s: [*:0]const u8 = @ptrCast(&text);
        const big = round % 2 == 1;
        var p = try Pair.init(20000, round % 3 == 0);
        defer p.deinit();
        if (round % 7 == 0) {
            _ = try msg.writeString(&p.ours, null, msg.max_string_chars);
            ref_MSG_WriteString(&p.ref, null);
        } else if (big) {
            _ = try msg.writeString(&p.ours, s, msg.big_info_string);
            ref_MSG_WriteBigString(&p.ref, s);
        } else {
            _ = try msg.writeString(&p.ours, s, msg.max_string_chars);
            ref_MSG_WriteString(&p.ref, s);
        }
        // and a raw copy behind it, newlines and all, to read as lines
        try msg.writeData(&p.ours, text[0 .. len + 1]);
        for (text[0 .. len + 1]) |c| try testing.expectEqual(0, ref_try_WriteBits(&p.ref, c, 8));
        try p.expectSame();

        p.beginReading(p.ours.oob != 0);
        const kinds = [_]u8{ 0, 1, 2, 2, 2 };
        for (kinds) |k| {
            const want = std.mem.span(switch (k) {
                0 => ref_MSG_ReadString(&p.ref),
                1 => ref_MSG_ReadBigString(&p.ref),
                else => ref_MSG_ReadStringLine(&p.ref),
            });
            const got = try msg.readString(&p.ours, if (k == 0 or k == 2) out[0..msg.max_string_chars] else &out, k == 2);
            try testing.expectEqualStrings(want, got);
            try expectMsg(&p.ours, &p.ref);
        }
    }
}

test "angles and delta floats match msg.c" {
    var rng = Rng.init(4);
    const r = rng.random();
    var p = try Pair.init(16384, false);
    defer p.deinit();
    for (0..2000) |_| {
        const a = randFloat(r);
        const b = if (r.boolean()) a else randFloat(r);
        const key = randValue(r);
        // (int) of an angle out of int range is undefined in C (x86 gives
        // INT_MIN, arm64 saturates): see the next test.
        const aa = if (inIntRange(a * 256 / 360)) a else 90.0;
        const ab = if (inIntRange(b * 65536 / 360)) b else -90.0;
        try msg.writeAngle(&p.ours, aa);
        ref_MSG_WriteAngle(&p.ref, aa);
        try msg.writeAngle16(&p.ours, ab);
        ref_MSG_WriteAngle16(&p.ref, ab);
        try msg.writeDeltaFloat(&p.ours, a, b);
        ref_MSG_WriteDeltaFloat(&p.ref, a, b);
        try msg.writeDeltaKeyFloat(&p.ours, key, a, b);
        ref_MSG_WriteDeltaKeyFloat(&p.ref, key, a, b);
        if (16000 < p.ours.cursize) break;
    }
    try p.expectSame();
    var rng2 = Rng.init(4);
    const r2 = rng2.random();
    p.beginReading(false);
    while (p.ours.readcount < p.ours.cursize) {
        const a = randFloat(r2);
        _ = randFloat(r2);
        const key = randValue(r2);
        try testing.expectEqual(ref_MSG_ReadByte(&p.ref), try msg.readByte(&p.ours));
        try expectFloat(ref_MSG_ReadAngle16(&p.ref), try msg.readAngle16(&p.ours));
        try expectFloat(ref_MSG_ReadDeltaFloat(&p.ref, a), try msg.readDeltaFloat(&p.ours, a));
        try expectFloat(ref_MSG_ReadDeltaKeyFloat(&p.ref, key, a), try msg.readDeltaKeyFloat(&p.ours, key, a));
        try expectMsg(&p.ours, &p.ref);
    }
}

fn inIntRange(f: f32) bool {
    return -2147483904.0 < f and f < 2147483648.0;
}

test "angles out of int range send 0 on every platform" {
    var p = try Pair.init(64, false);
    defer p.deinit();
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1e30, -1e30, 1e10 }) |f| {
        p.ours.cursize = 0;
        p.ours.bit = 0;
        try msg.writeAngle(&p.ours, f);
        try msg.writeAngle16(&p.ours, f);
        p.beginReading(false);
        try testing.expectEqual(0, try msg.readByte(&p.ours));
        try testing.expectEqual(0, try msg.readShort(&p.ours));
    }
}

// ---- usercmds -------------------------------------------------------------------

fn randCmd(r: std.Random, base: *const Usercmd) Usercmd {
    var c = base.*;
    if (r.boolean()) c.serverTime = if (r.boolean()) base.serverTime +% r.intRangeAtMost(i32, -50, 300) else r.int(i32);
    for (&c.angles) |*a| {
        if (r.boolean()) a.* = if (r.boolean()) r.int(u16) else randValue(r);
    }
    if (r.boolean()) c.buttons = randValue(r);
    if (r.boolean()) c.weapon = r.int(u8);
    if (r.boolean()) c.forwardmove = r.int(i8);
    if (r.boolean()) c.rightmove = r.int(i8);
    if (r.boolean()) c.upmove = r.int(i8);
    return c;
}

test "usercmd deltas match msg.c" {
    var rng = Rng.init(5);
    const r = rng.random();
    for (0..500) |round| {
        var p = try Pair.init(4000, false);
        defer p.deinit();
        const key = randValue(r);
        var from = std.mem.zeroes(Usercmd);
        var cmds: [24][2]Usercmd = undefined;
        for (&cmds) |*c| {
            const to = randCmd(r, &from);
            c.* = .{ from, to };
            if (round % 2 == 0) {
                try msg.writeDeltaUsercmdKey(&p.ours, key, &from, &to);
                ref_MSG_WriteDeltaUsercmdKey(&p.ref, key, &from, &to);
            } else {
                try msg.writeDeltaUsercmd(&p.ours, &from, &to);
                ref_MSG_WriteDeltaUsercmd(&p.ref, &from, &to);
            }
            from = to;
        }
        try p.expectSame();
        // Read back what was written, or garbage.
        if (round % 3 == 2) {
            r.bytes(p.ours_buf);
            @memcpy(p.ref_buf[0..p.ours_buf.len], p.ours_buf);
        }
        p.beginReading(false);
        for (cmds) |c| {
            var a: Usercmd = undefined;
            var b: Usercmd = undefined;
            if (round % 2 == 0) {
                try msg.readDeltaUsercmdKey(&p.ours, key, &c[0], &a);
                ref_MSG_ReadDeltaUsercmdKey(&p.ref, key, &c[0], &b);
            } else {
                try msg.readDeltaUsercmd(&p.ours, &c[0], &a);
                ref_MSG_ReadDeltaUsercmd(&p.ref, &c[0], &b);
            }
            try testing.expectEqual(b, a);
            try expectMsg(&p.ours, &p.ref);
        }
    }
}

// ---- entities and player states ------------------------------------------------

fn mutate(r: std.Random, comptime T: type, s: *T, fields: []const msg.NetField, changes: usize) void {
    const w: [*]u32 = @ptrCast(s);
    for (0..changes) |_| {
        const f = fields[r.uintLessThan(usize, fields.len)];
        w[f.word] = if (f.bits == 0) @bitCast(randFloat(r)) else @bitCast(randValue(r));
    }
}

fn randEntity(r: std.Random, base: *const EntityState) EntityState {
    var e = base.*;
    mutate(r, EntityState, &e, &msg.entity_fields, r.uintLessThan(usize, 12));
    e.number = base.number;
    return e;
}

fn randPlayer(r: std.Random, base: *const PlayerState) PlayerState {
    var ps = base.*;
    mutate(r, PlayerState, &ps, &msg.player_fields, r.uintLessThan(usize, 16));
    for ([_][]i32{ &ps.stats, &ps.persistant, &ps.ammo, &ps.powerups }) |a| {
        if (r.uintLessThan(u8, 3) == 0) a[r.uintLessThan(usize, a.len)] = randValue(r);
    }
    if (r.uintLessThan(u8, 4) == 0) ps.ping = randValue(r); // not sent
    return ps;
}

fn expectSameBits(comptime T: type, want: *const T, got: *const T) !void {
    try testing.expectEqualSlices(u8, std.mem.asBytes(want), std.mem.asBytes(got));
}

const garbage_rounds = 3;

test "entity deltas match msg.c" {
    var rng = Rng.init(6);
    const r = rng.random();
    var refused: usize = 0;
    var bad_numbers: usize = 0;
    for (0..600) |round| {
        var p = try Pair.init(16384, false);
        defer p.deinit();
        var states: [40][2]EntityState = undefined;
        var force: [40]bool = undefined;
        var old = std.mem.zeroes(EntityState);
        old.number = r.intRangeLessThan(i32, 0, msg.max_gentities);
        for (&states, &force) |*s, *fo| {
            const new = randEntity(r, &old);
            s.* = .{ old, new };
            fo.* = r.boolean();
            const remove = r.uintLessThan(u8, 10) == 0;
            try msg.writeDeltaEntity(&p.ours, &old, if (remove) null else &new, fo.*);
            try testing.expectEqual(0, ref_try_WriteDeltaEntity(&p.ref, &old, if (remove) null else &new, @intFromBool(fo.*)));
            old = new;
        }
        try p.expectSame();

        const garbage = round % garbage_rounds == 0;
        if (garbage) {
            r.bytes(p.ours_buf[0..cast(usize, p.ours.cursize)]);
            @memcpy(p.ref_buf[0..p.ours_buf.len], p.ours_buf);
        }
        p.beginReading(false);
        const shownet: c_int = ([_]c_int{ 0, 0, 2, -1, 4 })[round % 5];
        ref_set_shownet(shownet);
        defer ref_set_shownet(0);
        var log_buf: [65536]u8 = undefined;
        var log: std.Io.Writer = .fixed(&log_buf);
        ref_log_len = 0;
        for (states) |s| {
            const want_num = try msg.readBits(&p.ours, msg.gentitynum_bits);
            var want: c_int = 0;
            try testing.expectEqual(0, ref_try_ReadBits(&p.ref, msg.gentitynum_bits, &want));
            try testing.expectEqual(want, want_num);
            var a: EntityState = std.mem.zeroes(EntityState);
            var b: EntityState = std.mem.zeroes(EntityState);
            if (msg.max_gentities <= want_num) {
                // Garbage can decode to the NYT symbol, 256, and so to a
                // number past 1023: both refuse it.
                try testing.expect(garbage);
                try testing.expectError(error.BadEntityNumber, msg.readDeltaEntity(&p.ours, &s[0], &a, want_num, 0, null));
                try testing.expectEqual(1, ref_try_ReadDeltaEntity(&p.ref, &s[0], &b, want_num));
                bad_numbers += 1;
                break;
            }
            msg.readDeltaEntity(&p.ours, &s[0], &a, want_num, shownet, &log) catch |e| {
                // A field count msg.c would have run off its table with.
                try testing.expectEqual(error.BadEntityFieldCount, e);
                try testing.expect(garbage);
                try testing.expect(msg.err_value < 0 or msg.entity_fields.len < msg.err_value);
                refused += 1;
                break;
            };
            try testing.expectEqual(0, ref_try_ReadDeltaEntity(&p.ref, &s[0], &b, want_num));
            try expectSameBits(EntityState, &b, &a);
            try expectMsg(&p.ours, &p.ref);
            if (p.ours.cursize + 64 < p.ours.readcount) break;
        }
        if (shownet != 0) try expectLog(log.buffered(), ref_log[0..cast(usize, ref_log_len)]);
    }
    try testing.expect(0 < refused);
    try testing.expect(0 < bad_numbers);
}

/// cl_shownet output: the same but for how floats are spelled (%f prints
/// every digit of a huge one, Zig's shortest form does not), and that the
/// port prints the entity number where msg.c printed whatever `to` held.
fn expectLog(got: []const u8, want: []const u8) !void {
    var g = std.mem.tokenizeAny(u8, got, " \n");
    var w = std.mem.tokenizeAny(u8, want, " \n");
    while (true) {
        const a = g.next();
        const b = w.next();
        if (a == null or b == null) {
            try testing.expectEqual(b == null, a == null);
            return;
        }
        if (std.mem.eql(u8, a.?, b.?)) continue;
        if (std.mem.startsWith(u8, b.?, "#")) continue; // entity number
        const ca = std.mem.indexOfScalar(u8, a.?, ':') orelse return error.TestUnexpectedResult;
        const cb = std.mem.indexOfScalar(u8, b.?, ':') orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(b.?[0..cb], a.?[0..ca]);
        const fa = try std.fmt.parseFloat(f64, a.?[ca + 1 ..]);
        const fb = try std.fmt.parseFloat(f64, b.?[cb + 1 ..]);
        if (std.math.isNan(fa) and std.math.isNan(fb)) continue;
        try testing.expectApproxEqRel(fb, fa, 1e-6);
    }
}

test "player state deltas match msg.c" {
    var rng = Rng.init(7);
    const r = rng.random();
    var refused: usize = 0;
    for (0..600) |round| {
        var p = try Pair.init(16384, false);
        defer p.deinit();
        var states: [30][2]PlayerState = undefined;
        var old = std.mem.zeroes(PlayerState);
        for (&states, 0..) |*s, i| {
            const new = randPlayer(r, &old);
            s.* = .{ old, new };
            const from: ?*const PlayerState = if (i == 0) null else &old;
            try msg.writeDeltaPlayerstate(&p.ours, from, &new);
            ref_MSG_WriteDeltaPlayerstate(&p.ref, from, &new);
            old = new;
        }
        try p.expectSame();

        const garbage = round % garbage_rounds == 0;
        if (garbage) {
            r.bytes(p.ours_buf[0..cast(usize, p.ours.cursize)]);
            @memcpy(p.ref_buf[0..p.ours_buf.len], p.ours_buf);
        }
        p.beginReading(false);
        const shownet: c_int = ([_]c_int{ 0, 0, 2, -2, 4 })[round % 5];
        ref_set_shownet(shownet);
        defer ref_set_shownet(0);
        var log_buf: [65536]u8 = undefined;
        var log: std.Io.Writer = .fixed(&log_buf);
        ref_log_len = 0;
        for (states, 0..) |s, i| {
            const from: ?*const PlayerState = if (i == 0) null else &s[0];
            var a: PlayerState = std.mem.zeroes(PlayerState);
            var b: PlayerState = std.mem.zeroes(PlayerState);
            const log_end = log.end;
            msg.readDeltaPlayerstate(&p.ours, from, &a, shownet, &log) catch |e| {
                log.end = log_end; // the header msg.c would print too, but we stop here
                try testing.expectEqual(error.BadPlayerFieldCount, e);
                try testing.expect(garbage);
                try testing.expect(msg.err_value < 0 or msg.player_fields.len < msg.err_value);
                refused += 1;
                break;
            };
            try testing.expectEqual(0, ref_try_ReadDeltaPlayerstate(&p.ref, from, &b));
            try expectSameBits(PlayerState, &b, &a);
            try expectMsg(&p.ours, &p.ref);
            if (p.ours.cursize + 64 < p.ours.readcount) break;
        }
        if (shownet != 0) try expectLog(log.buffered(), ref_log[0..cast(usize, ref_log_len)]);
    }
    try testing.expect(0 < refused);
}

test "bad entity numbers raise the same errors" {
    var p = try Pair.init(64, false);
    defer p.deinit();
    const zero = std.mem.zeroes(EntityState);
    var bad = zero;
    for ([_]i32{ -1, msg.max_gentities, std.math.maxInt(i32) }) |n| {
        var to: EntityState = undefined;
        try testing.expectError(error.BadEntityNumber, msg.readDeltaEntity(&p.ours, &zero, &to, n, 0, null));
        try testing.expectEqual(1, ref_try_ReadDeltaEntity(&p.ref, &zero, &to, n));
        bad.number = n;
        try testing.expectError(error.BadEntityNumberWrite, msg.writeDeltaEntity(&p.ours, &zero, &bad, true));
        try testing.expectEqual(1, ref_try_WriteDeltaEntity(&p.ref, &zero, &bad, 1));
    }
}

// ---- Huff_Compress / Huff_Decompress ----------------------------------------------

test "Huff_Compress and Huff_Decompress match huffman.c" {
    var rng = Rng.init(8);
    const r = rng.random();
    var data: [3000]u8 = undefined;
    for (0..1500) |round| {
        const offset: usize = r.uintLessThan(usize, 16);
        const len = r.uintLessThan(usize, data.len);
        // text-like, uniform, or a few symbols
        const kind = round % 3;
        for (data[0..len]) |*c| c.* = switch (kind) {
            0 => r.intRangeAtMost(u8, 32, 126),
            1 => r.int(u8),
            else => r.uintLessThan(u8, 4) * 60,
        };
        var p = try Pair.init(16384, false);
        defer p.deinit();
        r.bytes(p.ours_buf[0..offset]);
        @memcpy(p.ref_buf[0..offset], p.ours_buf[0..offset]);
        @memcpy(p.ours_buf[offset..][0..len], data[0..len]);
        @memcpy(p.ref_buf[offset..][0..len], data[0..len]);
        p.ours.cursize = cast(c_int, offset + len);
        p.ref.cursize = p.ours.cursize;

        const bits = msg.compress(&p.ours, cast(i32, offset));
        ref_Huff_Compress(&p.ref, cast(c_int, offset));
        try testing.expectEqual(p.ref.cursize, p.ours.cursize);
        // The last byte is padding msg.c left uninitialised.
        const n = offset + (bits + 7) / 8;
        try testing.expectEqualSlices(u8, p.ref_buf[0..n], p.ours_buf[0..n]);
        @memcpy(p.ref_buf[0..p.ours_buf.len], p.ours_buf);

        if (round % 4 == 3) { // damage it
            const cl: usize = cast(usize, p.ours.cursize);
            for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
                if (cl <= offset) break;
                const at = r.intRangeLessThan(usize, offset, cl);
                p.ours_buf[at] = r.int(u8);
            }
            if (r.boolean()) p.ours.cursize = cast(c_int, r.intRangeAtMost(usize, offset, cl));
            p.ref.cursize = p.ours.cursize;
            @memcpy(p.ref_buf[0..p.ours_buf.len], p.ours_buf);
        }
        const decoded = msg.decompress(&p.ours, cast(i32, offset));
        ref_Huff_Decompress(&p.ref, cast(c_int, offset));
        try testing.expectEqual(p.ref.cursize, p.ours.cursize);
        // Past what was decoded, msg.c copied uninitialised stack.
        try testing.expectEqualSlices(u8, p.ref_buf[0 .. offset + decoded], p.ours_buf[0 .. offset + decoded]);
        try testing.expect(std.mem.allEqual(u8, p.ours_buf[offset + decoded .. cast(usize, p.ours.cursize)], 0));
        if (round % 4 != 3) {
            try testing.expectEqual(len, decoded);
            try testing.expectEqualSlices(u8, data[0..len], p.ours_buf[offset..][0..len]);
        }
    }
}

// ---- speed ------------------------------------------------------------------------

test "speed (MSG_BENCH=1)" {
    if (std.c.getenv("MSG_BENCH") == null) return error.SkipZigTest;
    var rng = Rng.init(9);
    const r = rng.random();
    // A snapshot's worth: 64 entities changing a few fields, a player state.
    var ents: [64][2]EntityState = undefined;
    for (&ents, 0..) |*e, i| {
        var a = std.mem.zeroes(EntityState);
        a.number = cast(i32, i);
        mutate(r, EntityState, &a, &msg.entity_fields, 20);
        e.* = .{ a, randEntity(r, &a) };
    }
    var ps: [2]PlayerState = undefined;
    ps[0] = randPlayer(r, &std.mem.zeroes(PlayerState));
    ps[1] = randPlayer(r, &ps[0]);
    var p = try Pair.init(16384, false);
    defer p.deinit();
    const io = testing.io;
    const reps = 20000;

    var times: [2][2]u64 = undefined; // [ours, ref][write, read]
    for (0..2) |side| {
        const m = if (side == 0) &p.ours else &p.ref;
        var t0 = std.Io.Timestamp.now(io, .awake);
        for (0..reps) |_| {
            m.cursize = 0;
            m.bit = 0;
            for (&ents) |*e| {
                if (side == 0) try msg.writeDeltaEntity(m, &e[0], &e[1], true) else _ = ref_try_WriteDeltaEntity(m, &e[0], &e[1], 1);
            }
            if (side == 0) try msg.writeDeltaPlayerstate(m, &ps[0], &ps[1]) else ref_MSG_WriteDeltaPlayerstate(m, &ps[0], &ps[1]);
        }
        times[side][0] = cast(u64, t0.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds);
        t0 = std.Io.Timestamp.now(io, .awake);
        var out: EntityState = undefined;
        var pout: PlayerState = undefined;
        for (0..reps) |_| {
            m.readcount = 0;
            m.bit = 0;
            for (&ents) |*e| {
                var num: c_int = 0;
                if (side == 0) num = try msg.readBits(m, msg.gentitynum_bits) else _ = ref_try_ReadBits(m, msg.gentitynum_bits, &num);
                if (side == 0) try msg.readDeltaEntity(m, &e[0], &out, num, 0, null) else _ = ref_try_ReadDeltaEntity(m, &e[0], &out, num);
            }
            if (side == 0) try msg.readDeltaPlayerstate(m, &ps[0], &pout, 0, null) else _ = ref_try_ReadDeltaPlayerstate(m, &ps[0], &pout);
        }
        times[side][1] = cast(u64, t0.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds);
    }
    try testing.expectEqualSlices(u8, p.ref_buf[0..cast(usize, p.ref.cursize)], p.ours_buf[0..cast(usize, p.ours.cursize)]);

    var t0 = std.Io.Timestamp.now(io, .awake);
    msg.codec_ready = false;
    msg.initCodec(); // as MSG_initHuffman, which built two trees
    const build: u64 = cast(u64, t0.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds);
    std.debug.print(
        \\msg speed, {d} snapshots of {d} bytes:
        \\  write  msg.zig {d:>6} ms   msg.c {d:>6} ms
        \\  read   msg.zig {d:>6} ms   msg.c {d:>6} ms
        \\  building the message code: {d} ms
        \\
    , .{
        reps,                    p.ours.cursize,
        times[0][0] / 1_000_000, times[1][0] / 1_000_000,
        times[0][1] / 1_000_000, times[1][1] / 1_000_000,
        build / 1_000_000,
    });
}
