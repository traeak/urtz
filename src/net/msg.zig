//! Network message encoding: the bit stream, the Huffman coder and the
//! delta compression of usercmds, entities and player states.  Replaces
//! code/qcommon/msg.c and code/qcommon/huffman.c; the C ABI (MSG_*,
//! Huff_Compress, Huff_Decompress) lives in msg_c.zig.
//!
//! Everything a peer can see is bit-for-bit what the C code produced, so
//! protocol 68 servers and clients interoperate unchanged.  What differs is
//! only where the C code read or wrote memory it did not own:
//!
//!   * reads past the end of the buffer (`maxsize`) see zero bits instead
//!     of whatever lies after it (reads between `cursize` and `maxsize`
//!     still see the buffer's stale bytes, exactly as before);
//!   * a write that would run past the buffer sets `overflowed` and writes
//!     nothing: the C code checked for 4 free bytes, but a Huffman-coded
//!     32-bit value can take up to 44 bits (`max_code_len` is 11);
//!   * an entity or player state delta with a field count beyond the field
//!     table (or a truncated one, -1) is refused: the C code walked off the
//!     table and wrote to wherever the garbage offsets pointed;
//!   * a message whose bits end on a whole byte has one more byte after
//!     them, which the C code left as it was: a byte of what the server's
//!     or client's memory held before went to the other side;
//!   * Huff_Decompress / Huff_Compress pad with zeros where the C code
//!     copied uninitialised stack bytes into the message.
const std = @import("std");
const cast = @import("cast").cast;

pub const max_string_chars = 1024;
pub const big_info_string = 8192;
pub const gentitynum_bits = 10;
pub const max_gentities = 1 << gentitynum_bits;
const max_stats = 16;
const max_persistant = 16;
const max_powerups = 16;
const max_weapons = 16;

// ---------------------------------------------------------------------------
// Engine structures (code/qcommon/qcommon.h, q_shared.h)

pub const Msg = extern struct {
    allowoverflow: c_int,
    overflowed: c_int,
    oob: c_int,
    data: [*]u8,
    maxsize: c_int,
    cursize: c_int,
    readcount: c_int,
    bit: c_int, // for bitwise reads and writes
};

pub const Usercmd = extern struct {
    serverTime: i32,
    angles: [3]i32,
    buttons: i32,
    weapon: u8,
    forwardmove: i8,
    rightmove: i8,
    upmove: i8,
};

pub const Trajectory = extern struct {
    trType: i32,
    trTime: i32,
    trDuration: i32,
    trBase: [3]f32,
    trDelta: [3]f32,
};

pub const EntityState = extern struct {
    number: i32,
    eType: i32,
    eFlags: i32,
    pos: Trajectory,
    apos: Trajectory,
    time: i32,
    time2: i32,
    origin: [3]f32,
    origin2: [3]f32,
    angles: [3]f32,
    angles2: [3]f32,
    otherEntityNum: i32,
    otherEntityNum2: i32,
    groundEntityNum: i32,
    constantLight: i32,
    loopSound: i32,
    modelindex: i32,
    modelindex2: i32,
    clientNum: i32,
    frame: i32,
    solid: i32,
    event: i32,
    eventParm: i32,
    powerups: i32,
    weapon: i32,
    legsAnim: i32,
    torsoAnim: i32,
    generic1: i32,
};

pub const PlayerState = extern struct {
    commandTime: i32,
    pm_type: i32,
    bobCycle: i32,
    pm_flags: i32,
    pm_time: i32,
    origin: [3]f32,
    velocity: [3]f32,
    weaponTime: i32,
    gravity: i32,
    speed: i32,
    delta_angles: [3]i32,
    groundEntityNum: i32,
    legsTimer: i32,
    legsAnim: i32,
    torsoTimer: i32,
    torsoAnim: i32,
    movementDir: i32,
    grapplePoint: [3]f32,
    eFlags: i32,
    eventSequence: i32,
    events: [2]i32,
    eventParms: [2]i32,
    externalEvent: i32,
    externalEventParm: i32,
    externalEventTime: i32,
    clientNum: i32,
    weapon: i32,
    weaponstate: i32,
    viewangles: [3]f32,
    viewheight: i32,
    damageEvent: i32,
    damageYaw: i32,
    damagePitch: i32,
    damageCount: i32,
    stats: [max_stats]i32,
    persistant: [max_persistant]i32,
    powerups: [max_powerups]i32,
    ammo: [max_weapons]i32,
    generic1: i32,
    loopSound: i32,
    jumppad_ent: i32,
    ping: i32,
    pmove_framecount: i32,
    jumppad_frame: i32,
    entityEventSequence: i32,
};

/// Errors the C code raised with Com_Error; `err_value` holds the number
/// its message printed.
pub const Error = error{
    /// MSG_WriteBits: bits 0, < -31 or > 32 (ERR_DROP).
    BadWriteBits,
    /// A byte-aligned (OOB) message read or written with a width other than
    /// 8, 16 or 32 bits (ERR_DROP).
    BadOobBits,
    /// MSG_ReadDeltaEntity: entity number out of range (ERR_DROP).
    BadEntityNumber,
    /// MSG_WriteDeltaEntity: entity number out of range (ERR_FATAL).
    BadEntityNumberWrite,
    /// An entity or player state delta with an impossible field count
    /// (ERR_DROP; the C code did not check).
    BadEntityFieldCount,
    BadPlayerFieldCount,
};
pub var err_value: i32 = 0;

fn fail(e: Error, value: i32) Error {
    err_value = value;
    return e;
}

// ---------------------------------------------------------------------------
// Adaptive Huffman coding (Sayood, as huffman.c).  The ranks are implicit
// in a doubly linked list ordered by weight; `cells` hold the head (highest
// ranked node) of each block of equal weight.  This is a literal port: the
// tree it builds decides the wire format, quirks included (swap() of two
// siblings, for instance, leaves them where they were).

const nil: u16 = 0xffff;
const nyt: u16 = 256; // not yet transmitted
const internal: u16 = 257;

const Node = struct {
    left: u16 = nil,
    right: u16 = nil,
    parent: u16 = nil,
    next: u16 = nil,
    prev: u16 = nil,
    head: u16 = nil, // index into cells
    weight: u32 = 0,
    symbol: u16 = 0,
};

pub const Adaptive = struct {
    tree: u16,
    lhead: u16,
    loc: [257]u16,
    n: [768]Node,
    num_nodes: u16,
    cells: [768]u16,
    num_cells: u16,
    free: [768]u16,
    num_free: u16,

    pub fn init(h: *Adaptive) void {
        h.loc = @splat(nil);
        h.n[0] = .{ .symbol = nyt };
        h.num_nodes = 1;
        h.num_cells = 0;
        h.num_free = 0;
        h.tree = 0;
        h.lhead = 0;
        h.loc[nyt] = 0;
    }

    fn getCell(h: *Adaptive) u16 {
        if (0 < h.num_free) {
            h.num_free -= 1;
            return h.free[h.num_free];
        }
        // At most one live cell per node (513 of them), freed ones reused.
        const c = h.num_cells;
        h.num_cells += 1;
        return c;
    }

    fn freeCell(h: *Adaptive, c: u16) void {
        h.free[h.num_free] = c;
        h.num_free += 1;
    }

    /// Swap the location of these two nodes in the tree.
    fn swap(h: *Adaptive, a: u16, b: u16) void {
        const n = &h.n;
        const pa = n[a].parent;
        const pb = n[b].parent;
        if (pa != nil) {
            if (n[pa].left == a) n[pa].left = b else n[pa].right = b;
        } else h.tree = b;
        if (pb != nil) {
            if (n[pb].left == b) n[pb].left = a else n[pb].right = a;
        } else h.tree = a;
        n[a].parent = pb;
        n[b].parent = pa;
    }

    /// Swap these two nodes in the linked list (update ranks).
    fn swapList(h: *Adaptive, a: u16, b: u16) void {
        const n = &h.n;
        var t = n[a].next;
        n[a].next = n[b].next;
        n[b].next = t;
        t = n[a].prev;
        n[a].prev = n[b].prev;
        n[b].prev = t;
        if (n[a].next == a) n[a].next = b;
        if (n[b].next == b) n[b].next = a;
        if (n[a].next != nil) n[n[a].next].prev = a;
        if (n[b].next != nil) n[n[b].next].prev = b;
        if (n[a].prev != nil) n[n[a].prev].next = a;
        if (n[b].prev != nil) n[n[b].prev].next = b;
    }

    fn increment(h: *Adaptive, node: u16) void {
        if (node == nil) return;
        const n = &h.n;
        if (n[node].next != nil and n[n[node].next].weight == n[node].weight) {
            const l = h.cells[n[node].head];
            if (l != n[node].parent) h.swap(l, node);
            h.swapList(l, node);
        }
        if (n[node].prev != nil and n[n[node].prev].weight == n[node].weight) {
            h.cells[n[node].head] = n[node].prev;
        } else {
            h.cells[n[node].head] = nil;
            h.freeCell(n[node].head);
        }
        n[node].weight += 1;
        if (n[node].next != nil and n[n[node].next].weight == n[node].weight) {
            n[node].head = n[n[node].next].head;
        } else {
            n[node].head = h.getCell();
            h.cells[n[node].head] = node;
        }
        if (n[node].parent != nil) {
            h.increment(n[node].parent);
            if (n[node].prev == n[node].parent) {
                h.swapList(node, n[node].parent);
                if (h.cells[n[node].head] == node) h.cells[n[node].head] = n[node].parent;
            }
        }
    }

    pub fn addRef(h: *Adaptive, ch: u8) void {
        const n = &h.n;
        if (h.loc[ch] != nil) return h.increment(h.loc[ch]);

        // First transmission of this symbol: split the NYT node.
        const t = h.num_nodes;
        const t2 = t + 1;
        h.num_nodes += 2;
        const lh = h.lhead;

        n[t2] = .{ .symbol = internal, .weight = 1, .next = n[lh].next };
        if (n[lh].next != nil) {
            n[n[lh].next].prev = t2;
            if (n[n[lh].next].weight == 1) {
                n[t2].head = n[n[lh].next].head;
            } else {
                n[t2].head = h.getCell();
                h.cells[n[t2].head] = t2;
            }
        } else {
            n[t2].head = h.getCell();
            h.cells[n[t2].head] = t2;
        }
        n[lh].next = t2;
        n[t2].prev = lh;

        n[t] = .{ .symbol = ch, .weight = 1, .next = n[lh].next };
        if (n[lh].next != nil) {
            n[n[lh].next].prev = t;
            if (n[n[lh].next].weight == 1) {
                n[t].head = n[n[lh].next].head;
            } else { // "this should never happen"
                n[t].head = h.getCell();
                h.cells[n[t].head] = t2;
            }
        } else { // "this should never happen"
            n[t].head = h.getCell();
            h.cells[n[t].head] = t;
        }
        n[lh].next = t;
        n[t].prev = lh;
        n[t].left = nil;
        n[t].right = nil;

        const lp = n[lh].parent;
        if (lp != nil) {
            if (n[lp].left == lh) n[lp].left = t2 else n[lp].right = t2;
        } else h.tree = t2;
        n[t2].right = t;
        n[t2].left = lh;
        n[t2].parent = n[lh].parent;
        n[lh].parent = t2;
        n[t].parent = t2;
        h.loc[ch] = t;
        h.increment(n[t2].parent);
    }

    /// The code of `node`, root first, in the low bits of the result.
    fn path(h: *const Adaptive, node: u16, bits: *[768]u1) []const u1 {
        var len: usize = 0;
        var c = node;
        while (h.n[c].parent != nil) : (len += 1) {
            const p = h.n[c].parent;
            bits[bits.len - 1 - len] = @intFromBool(h.n[p].right == c);
            c = p;
        }
        return bits[bits.len - len ..];
    }

    /// Huff_transmit: the code of `ch`, or NYT then the 8 bits of `ch`.
    fn transmit(h: *const Adaptive, ch: u8, out: *SeqWriter) void {
        var buf: [768]u1 = undefined;
        if (h.loc[ch] == nil) {
            for (h.path(h.loc[nyt], &buf)) |b| out.put(b);
            var i: u3 = 7;
            while (true) : (i -= 1) {
                out.put(@truncate(ch >> i));
                if (i == 0) break;
            }
        } else {
            for (h.path(h.loc[ch], &buf)) |b| out.put(b);
        }
    }

    /// Huff_Receive: walk from the root to a leaf.
    fn receive(h: *const Adaptive, in: *SeqReader) u16 {
        var node = h.tree;
        while (node != nil and h.n[node].symbol == internal) {
            node = if (in.get() != 0) h.n[node].right else h.n[node].left;
        }
        return if (node == nil) 0 else h.n[node].symbol;
    }
};

/// Writes bits LSB first into Huff_Compress's 64 KB staging buffer.
const SeqWriter = struct {
    buf: *[65536]u8,
    bloc: u32,

    fn put(w: *SeqWriter, bit: u1) void {
        const i = w.bloc >> 3;
        if (i < w.buf.len) {
            if (w.bloc & 7 == 0) w.buf[i] = 0;
            w.buf[i] |= @as(u8, bit) << @truncate(w.bloc);
        }
        w.bloc +%= 1;
    }
};

/// Reads bits LSB first from `data[0..limit]`; past it, zeros.
const SeqReader = struct {
    data: [*]const u8,
    limit: usize,
    bloc: u32,

    fn get(r: *SeqReader) u1 {
        const i = r.bloc >> 3;
        const b: u1 = if (i < r.limit) @truncate(r.data[i] >> @truncate(r.bloc)) else 0;
        r.bloc +%= 1;
        return b;
    }
};

fn clampLen(v: i64) usize {
    return cast(usize, std.math.clamp(v, 0, std.math.maxInt(i32)));
}

/// Huff_Compress: replaces data[offset..cursize] by its adaptive Huffman
/// coding, preceded by its length (big endian, 16 bits).  Like the C code
/// it does not look at `maxsize` (net_chan.c leaves it unset).  Returns the
/// number of bits written (the result is padded with a zero byte).
pub fn compress(m: *Msg, offset: i32) u32 {
    const size = @as(i64, m.cursize) - offset;
    if (size <= 0) return 0;
    const in = m.data + cast(usize, offset);
    const h = &scratch.huff;
    h.init();
    const seq = &scratch.seq;
    seq.* = @splat(0);
    seq[0] = @truncate(cast(u64, size) >> 8);
    seq[1] = @truncate(cast(u64, size));
    var w: SeqWriter = .{ .buf = seq, .bloc = 16 };
    for (in[0..cast(usize, size)]) |ch| {
        h.transmit(ch, &w);
        h.addRef(ch);
    }
    const bits = w.bloc;
    const len = @min((bits + 8) >> 3, seq.len);
    m.cursize = cast(c_int, len + cast(usize, offset));
    @memcpy(in[0..len], seq[0..len]);
    return bits;
}

/// Huff_Decompress: the inverse of `compress`.  The decoded length comes
/// from the message and is capped at the buffer's room; if the coded data
/// runs out first, the rest is zeros.  Returns the number of bytes
/// actually decoded.
pub fn decompress(m: *Msg, offset: i32) usize {
    const size = @as(i64, m.cursize) - offset;
    if (size <= 0) return 0;
    const room = @as(i64, m.maxsize) - offset;
    const off: usize = cast(usize, offset);
    const buf = m.data + off;
    var in: SeqReader = .{ .data = buf, .limit = clampLen(room), .bloc = 0 };
    const b0: i64 = if (0 < in.limit) buf[0] else 0;
    const b1: i64 = if (1 < in.limit) buf[1] else 0;
    var cch = b0 * 256 + b1;
    if (room < cch) cch = room; // don't overflow with bad messages
    const out_len = @min(clampLen(cch), scratch.seq.len);
    in.bloc = 16;

    const h = &scratch.huff;
    h.init();
    const seq = &scratch.seq;
    @memset(seq[0..out_len], 0);
    var j: usize = 0;
    while (j < out_len) : (j += 1) {
        // don't overflow reading from the message
        if (size < in.bloc >> 3) break;
        var ch = h.receive(&in);
        if (ch == nyt) {
            ch = 0;
            for (0..8) |_| ch = (ch << 1) + in.get();
        }
        seq[j] = @truncate(ch);
        h.addRef(@truncate(ch));
    }
    m.cursize = cast(c_int, cast(i64, out_len) + offset);
    @memcpy(buf[0..out_len], seq[0..out_len]);
    return j;
}

/// Huff_Compress and Huff_Decompress work here rather than on the stack
/// (the C code used 110 KB of it).  Main thread only, like the C code.
var scratch: struct { huff: Adaptive, seq: [65536]u8 } = undefined;

// ---------------------------------------------------------------------------
// The message Huffman code: a fixed tree, built once by feeding the adaptive
// coder the symbol counts of msg_hData, as MSG_initHuffman did.

const msg_hdata = [256]u32{
    250315, 41193, 6292, 7106,  3730, 3750, 6110, 23283, 33317, 6950, 7838, 9714, 9257, 17259, 3949,  1778,
    8288,   1604,  1590, 1663,  1100, 1213, 1238, 1134,  1749,  1059, 1246, 1149, 1273, 4486,  2805,  3472,
    21819,  1159,  1670, 1066,  1043, 1012, 1053, 1070,  1726,  888,  1180, 850,  960,  780,   1752,  3296,
    10630,  4514,  5881, 2685,  4650, 3837, 2093, 1867,  2584,  1949, 1972, 940,  1134, 1788,  1670,  1206,
    5719,   6128,  7222, 6654,  3710, 3795, 1492, 1524,  2215,  1140, 1355, 971,  2180, 1248,  1328,  1195,
    1770,   1078,  1264, 1266,  1168, 965,  1155, 1186,  1347,  1228, 1529, 1600, 2617, 2048,  2546,  3275,
    2410,   3585,  2504, 2800,  2675, 6146, 3663, 2840,  14253, 3164, 2221, 1687, 3208, 2739,  3512,  4796,
    4091,   3515,  5288, 4016,  7937, 6031, 5360, 3924,  4892,  3743, 4566, 4807, 5852, 6400,  6225,  8291,
    23243,  7838,  7073, 8935,  5437, 4483, 3641, 5256,  5312,  5328, 5370, 3492, 2458, 1694,  1821,  2121,
    1916,   1149,  1516, 1367,  1236, 1029, 1258, 1104,  1245,  1006, 1149, 1025, 1241, 952,   1287,  997,
    1713,   1009,  1187, 879,   1099, 929,  1078, 951,   1656,  930,  1153, 1030, 1262, 1062,  1214,  1060,
    1621,   930,   1106, 912,   1034, 892,  1158, 990,   1175,  850,  1121, 903,  1087, 920,   1144,  1056,
    3462,   2240,  4397, 12136, 7758, 1345, 1307, 3278,  1950,  886,  1023, 1112, 1077, 1042,  1061,  1071,
    1484,   1001,  1096, 915,   1052, 995,  1070, 876,   1111,  851,  1059, 805,  1112, 923,   1103,  817,
    1899,   1872,  976,  841,   1127, 956,  1159, 950,   7791,  954,  1289, 933,  1127, 3207,  1020,  927,
    1355,   768,   1040, 745,   952,  805,  1073, 740,   1013,  805,  1008, 796,  996,  1057,  11457, 13504,
};

/// Longest code in the message tree, the NYT leaf's included; checked
/// when the tree is built.  Any code decodes with one table lookup.
pub const max_code_len = 11;

const Codec = struct {
    /// Code of each byte, first bit in bit 0.
    code: [256]u32,
    len: [256]u8,
    /// Indexed by the next max_code_len bits: the symbol they start with
    /// and its code length.
    lut: [1 << max_code_len]struct { symbol: u16, len: u8 },
};

var codec: Codec = undefined;
/// Public for the test's timing of initCodec.
pub var codec_ready = false;

/// Builds the message code (MSG_initHuffman).  Called by MSG_Init; cheap
/// once done.
pub fn initCodec() void {
    if (codec_ready) return;
    const h = &scratch.huff;
    h.init();
    for (msg_hdata, 0..) |count, sym| {
        for (0..count) |_| h.addRef(cast(u8, sym));
    }
    std.debug.assert(h.num_nodes == 513);

    var buf: [768]u1 = undefined;
    for (0..257) |sym| {
        const bits = h.path(h.loc[sym], &buf);
        std.debug.assert(bits.len <= max_code_len);
        var c: u32 = 0;
        for (bits, 0..) |b, i| c |= @as(u32, b) << @intCast(i);
        if (sym < 256) {
            codec.code[sym] = c;
            codec.len[sym] = cast(u8, bits.len);
        }
        // Every table index that starts with this code.
        const step = @as(usize, 1) << @intCast(bits.len);
        var idx: usize = c;
        while (idx < codec.lut.len) : (idx += step) {
            codec.lut[idx] = .{ .symbol = cast(u16, sym), .len = cast(u8, bits.len) };
        }
    }
    codec_ready = true;
}

// ---------------------------------------------------------------------------
// Bit stream

fn limitOf(m: *const Msg) u64 {
    return cast(u64, @max(m.maxsize, 0));
}

fn getBit(m: *const Msg, pos: u32) u32 {
    const i = pos >> 3;
    if (limitOf(m) <= i) return 0;
    return (m.data[i] >> @truncate(pos)) & 1;
}

/// The next `n` (<= 24) bits from bit `pos`, first in bit 0.
fn peekBits(m: *const Msg, pos: u32, comptime n: u5) u32 {
    const i: u64 = pos >> 3;
    const limit = limitOf(m);
    var w: u32 = 0;
    inline for (0..4) |k| {
        if (i + k < limit) w |= @as(u32, m.data[cast(usize, i + k)]) << (8 * k);
    }
    return (w >> @truncate(pos & 7)) & ((1 << n) - 1);
}

/// Huff_offsetReceive with the message tree.  Decoding can end on the NYT
/// leaf (it is in the tree, though no encoder sends it): that yields 256.
fn hufRead(m: *Msg) u32 {
    const pos: u32 = @bitCast(m.bit);
    const e = codec.lut[peekBits(m, pos, max_code_len)];
    m.bit = @bitCast(pos +% e.len);
    return e.symbol;
}

/// Writes the low `n` bits of `v` from msg->bit on, starting each new byte
/// from zero (Huff_putBit).  The caller has checked the room.
fn putBits(m: *Msg, v: u32, n: u32) void {
    var pos: u32 = @bitCast(m.bit);
    var x = v;
    for (0..n) |_| {
        const i = pos >> 3;
        if (pos & 7 == 0) m.data[i] = 0;
        m.data[i] |= @as(u8, @truncate(x & 1)) << @truncate(pos);
        x >>= 1;
        pos += 1;
    }
    m.bit = @bitCast(pos);
}

fn shl(a: u32, n: anytype) u32 {
    return a << @truncate(cast(u32, n) & 31);
}

pub fn writeBits(m: *Msg, value_in: i32, bits_in: i32) Error!void {
    // this isn't an exact overflow check, but close enough
    if (@as(i64, m.maxsize) - m.cursize < 4) {
        m.overflowed = 1;
        return;
    }
    if (bits_in == 0 or bits_in < -31 or 32 < bits_in) return fail(error.BadWriteBits, bits_in);
    const bits: u32 = @abs(bits_in);
    var value: u32 = @bitCast(value_in);

    if (m.oob != 0) {
        if (m.cursize < 0) {
            m.overflowed = 1;
            return;
        }
        const at = m.data + cast(usize, m.cursize);
        switch (bits) {
            8 => at[0] = @truncate(value),
            16 => std.mem.writeInt(u16, at[0..2], @truncate(value), .little),
            32 => std.mem.writeInt(u32, at[0..4], value, .little),
            else => return fail(error.BadOobBits, cast(i32, bits)),
        }
        m.cursize += cast(c_int, bits / 8);
        m.bit +%= cast(c_int, bits);
        return;
    }

    value &= @as(u32, 0xffffffff) >> @intCast(32 - bits);
    const nbits = bits & 7;
    const nbytes = bits / 8;
    // Room for all of it, and for cursize = (bit >> 3) + 1 after it?
    var need: u64 = nbits;
    for (0..nbytes) |k| need += codec.len[(value >> @intCast(nbits + 8 * k)) & 0xff];
    if (m.bit < 0 or limitOf(m) <= (cast(u64, m.bit) + need) >> 3) {
        m.overflowed = 1;
        return;
    }
    putBits(m, value, nbits);
    value >>= @intCast(nbits);
    for (0..nbytes) |_| {
        const b = value & 0xff;
        putBits(m, codec.code[b], codec.len[b]);
        value >>= 8;
    }
    // the last byte is sent even if none of its bits is used yet
    if (m.bit & 7 == 0) m.data[cast(usize, m.bit >> 3)] = 0;
    m.cursize = (m.bit >> 3) + 1;
}

pub fn readBits(m: *Msg, bits_in: i32) Error!i32 {
    var value: u32 = 0;
    const sgn = bits_in < 0;
    var bits: u32 = @abs(bits_in);

    if (m.oob != 0) {
        const limit = limitOf(m);
        const at: u64 = cast(u64, @max(m.readcount, 0));
        var b: [4]u8 = @splat(0);
        for (&b, 0..) |*x, k| {
            if (0 <= m.readcount and at + k < limit) x.* = m.data[cast(usize, at + k)];
        }
        switch (bits) {
            8 => value = b[0],
            16 => value = std.mem.readInt(u16, b[0..2], .little),
            32 => value = std.mem.readInt(u32, &b, .little),
            else => return fail(error.BadOobBits, cast(i32, bits)),
        }
        m.readcount +%= cast(c_int, bits / 8);
        m.bit +%= cast(c_int, bits);
    } else {
        var nbits: u32 = 0;
        if (bits & 7 != 0) {
            nbits = bits & 7;
            var pos: u32 = @bitCast(m.bit);
            for (0..nbits) |i| {
                value |= getBit(m, pos) << @intCast(i);
                pos +%= 1;
            }
            m.bit = @bitCast(pos);
            bits -= nbits;
        }
        var i: u32 = 0;
        while (i < bits) : (i += 8) value |= shl(hufRead(m), i + nbits);
        m.readcount = (m.bit >> 3) +% 1;
    }
    // Sign extension from `bits`, which (as in the C code) excludes the odd
    // low bits.  The shifts wrap like the x86 ones the C code compiled to.
    if (sgn and bits != 32 and value & shl(1, bits -% 1) != 0) {
        value |= ~(shl(1, bits) -% 1);
    }
    return @bitCast(value);
}

// ---------------------------------------------------------------------------
// Bytes, words, strings

pub fn writeByte(m: *Msg, c: i32) Error!void {
    return writeBits(m, c, 8);
}
pub fn writeShort(m: *Msg, c: i32) Error!void {
    return writeBits(m, c, 16);
}
pub fn writeLong(m: *Msg, c: i32) Error!void {
    return writeBits(m, c, 32);
}
pub fn writeFloat(m: *Msg, f: f32) Error!void {
    return writeBits(m, @bitCast(f), 32);
}
pub fn writeData(m: *Msg, data: []const u8) Error!void {
    for (data) |b| try writeByte(m, b);
}

/// MSG_WriteString / MSG_WriteBigString: bytes above 127 become '.'.  A
/// string of `limit` bytes or more is sent empty; returns false then.
pub fn writeString(m: *Msg, s: ?[*:0]const u8, limit: usize) Error!bool {
    const str = s orelse {
        try writeByte(m, 0);
        return true;
    };
    const l = std.mem.len(str);
    if (limit <= l) {
        try writeByte(m, 0);
        return false;
    }
    for (str[0 .. l + 1]) |c| try writeByte(m, if (127 < c) '.' else c);
    return true;
}

/// (int)f as x86 builds of msg.c computed it (cvttss2si): out of range and
/// NaN give INT_MIN, so such an angle is sent as 0.  (C leaves it
/// undefined; arm64 builds saturated.)
fn truncToInt(f: f32) i32 {
    if (!(-2147483904.0 < f and f < 2147483648.0)) return std.math.minInt(i32);
    return cast(i32, f);
}

pub fn writeAngle(m: *Msg, f: f32) Error!void {
    return writeByte(m, truncToInt(f * 256 / 360) & 255);
}
pub fn writeAngle16(m: *Msg, f: f32) Error!void {
    return writeShort(m, truncToInt(f * 65536 / 360) & 65535);
}

fn pastEnd(m: *const Msg) bool {
    return m.cursize < m.readcount;
}

/// -1 if no more characters are available.
pub fn readChar(m: *Msg) Error!i32 {
    const c: i8 = @truncate(try readBits(m, 8));
    return if (pastEnd(m)) -1 else c;
}
pub fn readByte(m: *Msg) Error!i32 {
    const c: u8 = @truncate(@as(u32, @bitCast(try readBits(m, 8))));
    return if (pastEnd(m)) -1 else c;
}
pub fn readShort(m: *Msg) Error!i32 {
    const c: i16 = @truncate(try readBits(m, 16));
    return if (pastEnd(m)) -1 else c;
}
pub fn readLong(m: *Msg) Error!i32 {
    const c = try readBits(m, 32);
    return if (pastEnd(m)) -1 else c;
}
pub fn readFloat(m: *Msg) Error!f32 {
    const c = try readBits(m, 32);
    return if (pastEnd(m)) -1 else @bitCast(c);
}
pub fn readAngle16(m: *Msg) Error!f32 {
    const s: f64 = cast(f64, try readShort(m));
    return cast(f32, s * (360.0 / 65536.0));
}
pub fn readData(m: *Msg, out: []u8) Error!void {
    for (out) |*b| b.* = @truncate(@as(u32, @bitCast(try readByte(m))));
}

/// MSG_ReadString and friends: up to the terminating zero (or newline, for
/// lines), the end of the message or out.len - 1 bytes.  '%' and bytes
/// above 127 become '.'.
pub fn readString(m: *Msg, out: []u8, line: bool) Error![:0]u8 {
    var l: usize = 0;
    while (true) {
        const c = try readByte(m);
        if (c == -1 or c == 0 or (line and c == '\n')) break;
        out[l] = if (c == '%' or 127 < c) '.' else cast(u8, c);
        l += 1;
        if (out.len - 1 <= l) break;
    }
    out[l] = 0;
    return out[0..l :0];
}

// ---------------------------------------------------------------------------
// Delta functions

pub fn writeDelta(m: *Msg, old: i32, new: i32, bits: i32) Error!void {
    if (old == new) return writeBits(m, 0, 1);
    try writeBits(m, 1, 1);
    try writeBits(m, new, bits);
}

pub fn readDelta(m: *Msg, old: i32, bits: i32) Error!i32 {
    if (try readBits(m, 1) != 0) return readBits(m, bits);
    return old;
}

pub fn writeDeltaFloat(m: *Msg, old: f32, new: f32) Error!void {
    if (old == new) return writeBits(m, 0, 1);
    try writeBits(m, 1, 1);
    try writeBits(m, @bitCast(new), 32);
}

pub fn readDeltaFloat(m: *Msg, old: f32) Error!f32 {
    if (try readBits(m, 1) != 0) return @bitCast(try readBits(m, 32));
    return old;
}

/// kbitmask[bits] of msg.c: one bit more than `bits` (so a 16-bit field
/// is xored with 17 bits of the key on reading).  That is the protocol.
fn keyMask(bits: i32) u32 {
    if (bits < 0 or 31 <= bits) return 0xffffffff;
    return shl(1, bits + 1) - 1;
}

pub fn writeDeltaKey(m: *Msg, key: i32, old: i32, new: i32, bits: i32) Error!void {
    if (old == new) return writeBits(m, 0, 1);
    try writeBits(m, 1, 1);
    try writeBits(m, new ^ key, bits);
}

pub fn readDeltaKey(m: *Msg, key: i32, old: i32, bits: i32) Error!i32 {
    if (try readBits(m, 1) != 0) {
        return try readBits(m, bits) ^ @as(i32, @bitCast(@as(u32, @bitCast(key)) & keyMask(bits)));
    }
    return old;
}

pub fn writeDeltaKeyFloat(m: *Msg, key: i32, old: f32, new: f32) Error!void {
    if (old == new) return writeBits(m, 0, 1);
    try writeBits(m, 1, 1);
    try writeBits(m, @as(i32, @bitCast(new)) ^ key, 32);
}

pub fn readDeltaKeyFloat(m: *Msg, key: i32, old: f32) Error!f32 {
    if (try readBits(m, 1) != 0) return @bitCast(try readBits(m, 32) ^ key);
    return old;
}

// ---------------------------------------------------------------------------
// usercmd_t

fn writeServerTime(m: *Msg, from: *const Usercmd, to: *const Usercmd) Error!void {
    const d = to.serverTime -% from.serverTime;
    if (d < 256) {
        try writeBits(m, 1, 1);
        try writeBits(m, d, 8);
    } else {
        try writeBits(m, 0, 1);
        try writeBits(m, to.serverTime, 32);
    }
}

fn readServerTime(m: *Msg, from: *const Usercmd) Error!i32 {
    if (try readBits(m, 1) != 0) return from.serverTime +% try readBits(m, 8);
    return readBits(m, 32);
}

pub fn writeDeltaUsercmd(m: *Msg, from: *const Usercmd, to: *const Usercmd) Error!void {
    try writeServerTime(m, from, to);
    for (0..3) |i| try writeDelta(m, from.angles[i], to.angles[i], 16);
    try writeDelta(m, from.forwardmove, to.forwardmove, 8);
    try writeDelta(m, from.rightmove, to.rightmove, 8);
    try writeDelta(m, from.upmove, to.upmove, 8);
    try writeDelta(m, from.buttons, to.buttons, 16);
    try writeDelta(m, from.weapon, to.weapon, 8);
}

pub fn readDeltaUsercmd(m: *Msg, from: *const Usercmd, to: *Usercmd) Error!void {
    to.serverTime = try readServerTime(m, from);
    for (0..3) |i| to.angles[i] = try readDelta(m, from.angles[i], 16);
    to.forwardmove = @truncate(try readDelta(m, from.forwardmove, 8));
    to.rightmove = @truncate(try readDelta(m, from.rightmove, 8));
    to.upmove = @truncate(try readDelta(m, from.upmove, 8));
    to.buttons = try readDelta(m, from.buttons, 16);
    to.weapon = @truncate(@as(u32, @bitCast(try readDelta(m, from.weapon, 8))));
}

pub fn writeDeltaUsercmdKey(m: *Msg, key_in: i32, from: *const Usercmd, to: *const Usercmd) Error!void {
    try writeServerTime(m, from, to);
    if (std.mem.eql(i32, &from.angles, &to.angles) and
        from.forwardmove == to.forwardmove and from.rightmove == to.rightmove and
        from.upmove == to.upmove and from.buttons == to.buttons and from.weapon == to.weapon)
    {
        return writeBits(m, 0, 1); // no change
    }
    const key = key_in ^ to.serverTime;
    try writeBits(m, 1, 1);
    for (0..3) |i| try writeDeltaKey(m, key, from.angles[i], to.angles[i], 16);
    try writeDeltaKey(m, key, from.forwardmove, to.forwardmove, 8);
    try writeDeltaKey(m, key, from.rightmove, to.rightmove, 8);
    try writeDeltaKey(m, key, from.upmove, to.upmove, 8);
    try writeDeltaKey(m, key, from.buttons, to.buttons, 16);
    try writeDeltaKey(m, key, from.weapon, to.weapon, 8);
}

pub fn readDeltaUsercmdKey(m: *Msg, key_in: i32, from: *const Usercmd, to: *Usercmd) Error!void {
    to.serverTime = try readServerTime(m, from);
    if (try readBits(m, 1) != 0) {
        const key = key_in ^ to.serverTime;
        for (0..3) |i| to.angles[i] = try readDeltaKey(m, key, from.angles[i], 16);
        to.forwardmove = @truncate(try readDeltaKey(m, key, from.forwardmove, 8));
        to.rightmove = @truncate(try readDeltaKey(m, key, from.rightmove, 8));
        to.upmove = @truncate(try readDeltaKey(m, key, from.upmove, 8));
        to.buttons = try readDeltaKey(m, key, from.buttons, 16);
        to.weapon = @truncate(@as(u32, @bitCast(try readDeltaKey(m, key, from.weapon, 8))));
    } else {
        to.angles = from.angles;
        to.forwardmove = from.forwardmove;
        to.rightmove = from.rightmove;
        to.upmove = from.upmove;
        to.buttons = from.buttons;
        to.weapon = from.weapon;
    }
}

// ---------------------------------------------------------------------------
// entityState_t and playerState_t

pub const NetField = struct {
    name: [:0]const u8,
    /// In 32-bit words from the start of the structure.
    word: usize,
    /// 0 = float; negative = signed.
    bits: i32,
};

/// Byte offset of a field path such as "pos.trBase[2]".
fn fieldOffset(comptime T: type, comptime path: []const u8) usize {
    comptime {
        @setEvalBranchQuota(10000);
        var t = T;
        var off: usize = 0;
        var rest = path;
        while (0 < rest.len) {
            var end: usize = 0;
            while (end < rest.len and rest[end] != '.' and rest[end] != '[') end += 1;
            const name = rest[0..end];
            off += @offsetOf(t, name);
            t = @FieldType(t, name);
            rest = rest[end..];
            if (0 < rest.len and rest[0] == '[') {
                const close = std.mem.indexOfScalar(u8, rest, ']').?;
                const E = @typeInfo(t).array.child;
                off += (std.fmt.parseInt(usize, rest[1..close], 10) catch unreachable) * @sizeOf(E);
                t = E;
                rest = rest[close + 1 ..];
            }
            if (0 < rest.len and rest[0] == '.') rest = rest[1..];
        }
        if (@sizeOf(t) != 4) @compileError(path ++ " is not a 32-bit field");
        return off;
    }
}

fn netFields(comptime T: type, comptime spec: anytype) [spec.len]NetField {
    var out: [spec.len]NetField = undefined;
    inline for (spec, 0..) |s, i| {
        out[i] = .{ .name = s[0], .word = fieldOffset(T, s[0]) / 4, .bits = s[1] };
    }
    return out;
}

// The order is the wire format: most often changed first.
pub const entity_fields = netFields(EntityState, .{
    .{ "pos.trTime", 32 },                   .{ "pos.trBase[0]", 0 },       .{ "pos.trBase[1]", 0 },
    .{ "pos.trDelta[0]", 0 },                .{ "pos.trDelta[1]", 0 },      .{ "pos.trBase[2]", 0 },
    .{ "apos.trBase[1]", 0 },                .{ "pos.trDelta[2]", 0 },      .{ "apos.trBase[0]", 0 },
    .{ "event", 10 },                        .{ "angles2[1]", 0 },          .{ "eType", 8 },
    .{ "torsoAnim", 8 },                     .{ "eventParm", 8 },           .{ "legsAnim", 8 },
    .{ "groundEntityNum", gentitynum_bits }, .{ "pos.trType", 8 },          .{ "eFlags", 19 },
    .{ "otherEntityNum", gentitynum_bits },  .{ "weapon", 8 },              .{ "clientNum", 8 },
    .{ "angles[1]", 0 },                     .{ "pos.trDuration", 32 },     .{ "apos.trType", 8 },
    .{ "origin[0]", 0 },                     .{ "origin[1]", 0 },           .{ "origin[2]", 0 },
    .{ "solid", 24 },                        .{ "powerups", max_powerups }, .{ "modelindex", 8 },
    .{ "otherEntityNum2", gentitynum_bits }, .{ "loopSound", 8 },           .{ "generic1", 8 },
    .{ "origin2[2]", 0 },                    .{ "origin2[0]", 0 },          .{ "origin2[1]", 0 },
    .{ "modelindex2", 8 },                   .{ "angles[0]", 0 },           .{ "time", 32 },
    .{ "apos.trTime", 32 },                  .{ "apos.trDuration", 32 },    .{ "apos.trBase[2]", 0 },
    .{ "apos.trDelta[0]", 0 },               .{ "apos.trDelta[1]", 0 },     .{ "apos.trDelta[2]", 0 },
    .{ "time2", 32 },                        .{ "angles[2]", 0 },           .{ "angles2[0]", 0 },
    .{ "angles2[2]", 0 },                    .{ "constantLight", 32 },      .{ "frame", 16 },
});

pub const player_fields = netFields(PlayerState, .{
    .{ "commandTime", 32 },      .{ "origin[0]", 0 },       .{ "origin[1]", 0 },
    .{ "bobCycle", 8 },          .{ "velocity[0]", 0 },     .{ "velocity[1]", 0 },
    .{ "viewangles[1]", 0 },     .{ "viewangles[0]", 0 },   .{ "weaponTime", -16 },
    .{ "origin[2]", 0 },         .{ "velocity[2]", 0 },     .{ "legsTimer", 8 },
    .{ "pm_time", -16 },         .{ "eventSequence", 16 },  .{ "torsoAnim", 8 },
    .{ "movementDir", 4 },       .{ "events[0]", 8 },       .{ "legsAnim", 8 },
    .{ "events[1]", 8 },         .{ "pm_flags", 16 },       .{ "groundEntityNum", gentitynum_bits },
    .{ "weaponstate", 4 },       .{ "eFlags", 16 },         .{ "externalEvent", 10 },
    .{ "gravity", 16 },          .{ "speed", 16 },          .{ "delta_angles[1]", 16 },
    .{ "externalEventParm", 8 }, .{ "viewheight", -8 },     .{ "damageEvent", 8 },
    .{ "damageYaw", 8 },         .{ "damagePitch", 8 },     .{ "damageCount", 8 },
    .{ "generic1", 8 },          .{ "pm_type", 8 },         .{ "delta_angles[0]", 16 },
    .{ "delta_angles[2]", 16 },  .{ "torsoTimer", 12 },     .{ "eventParms[0]", 8 },
    .{ "eventParms[1]", 8 },     .{ "clientNum", 8 },       .{ "weapon", 5 },
    .{ "viewangles[2]", 0 },     .{ "grapplePoint[0]", 0 }, .{ "grapplePoint[1]", 0 },
    .{ "grapplePoint[2]", 0 },   .{ "jumppad_ent", 10 },    .{ "loopSound", 16 },
});

comptime {
    // Every field but `number` is sent: one added to entityState_t needs a
    // line above.
    std.debug.assert(entity_fields.len + 1 == @sizeOf(EntityState) / 4);
}

// If (int)f == f and it fits in float_int_bits once biased, a float is sent
// as that small integer, otherwise as all 32 bits.
const float_int_bits = 13;
const float_int_bias = 1 << (float_int_bits - 1);

/// The integer a float is sent as, if it is one in range.  (-0.0 is 0.)
fn smallInt(f: f32) ?i32 {
    if (-float_int_bias <= f and f < float_int_bias and @trunc(f) == f) return cast(i32, f);
    return null;
}

fn words(p: anytype) [*]u32 {
    return @ptrCast(@constCast(p));
}

/// Where msg.c's shownet output put the message position.
fn shownetBit(m: *const Msg) i32 {
    return if (m.bit == 0)
        m.readcount *% 8 -% gentitynum_bits
    else
        (m.readcount -% 1) *% 8 +% m.bit -% gentitynum_bits;
}

/// printf's %3i and %-3i (Zig's {d:>3} would add a '+').
const Pad = struct {
    v: i32,
    width: i8, // negative: left-justified

    pub fn format(p: Pad, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [12]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{p.v}) catch unreachable;
        const pad = @as(usize, @abs(p.width)) -| s.len;
        if (0 < p.width) try w.splatByteAll(' ', pad);
        try w.writeAll(s);
        if (p.width < 0) try w.splatByteAll(' ', pad);
    }
};

fn print(log: ?*std.Io.Writer, comptime fmt: []const u8, args: anytype) void {
    if (log) |w| w.print(fmt, args) catch {};
}

/// MSG_WriteDeltaEntity: part of a packetentities message, including the
/// entity number.  `to` null sends a removal; unless `force`, an entity
/// identical to `from` sends nothing.
pub fn writeDeltaEntity(m: *Msg, from_in: ?*const EntityState, to_in: ?*const EntityState, force: bool) Error!void {
    const to = to_in orelse {
        const from = from_in orelse return;
        try writeBits(m, from.number, gentitynum_bits);
        try writeBits(m, 1, 1);
        return;
    };
    if (to.number < 0 or max_gentities <= to.number) return fail(error.BadEntityNumberWrite, to.number);
    const zero = std.mem.zeroes(EntityState); // the C code would have crashed
    const f = words(from_in orelse &zero);
    const t = words(to);

    var lc: usize = 0;
    for (entity_fields, 1..) |field, i| {
        if (f[field.word] != t[field.word]) lc = i;
    }
    if (lc == 0) {
        if (!force) return; // nothing at all
        try writeBits(m, to.number, gentitynum_bits);
        try writeBits(m, 0, 1); // not removed
        try writeBits(m, 0, 1); // no delta
        return;
    }
    try writeBits(m, to.number, gentitynum_bits);
    try writeBits(m, 0, 1); // not removed
    try writeBits(m, 1, 1); // we have a delta
    try writeByte(m, cast(i32, lc));

    for (entity_fields[0..lc]) |field| {
        const v = t[field.word];
        if (f[field.word] == v) {
            try writeBits(m, 0, 1);
            continue;
        }
        try writeBits(m, 1, 1);
        if (field.bits == 0) {
            const full: f32 = @bitCast(v);
            if (full == 0) {
                try writeBits(m, 0, 1);
            } else {
                try writeBits(m, 1, 1);
                if (smallInt(full)) |trunc| {
                    try writeBits(m, 0, 1);
                    try writeBits(m, trunc + float_int_bias, float_int_bits);
                } else {
                    try writeBits(m, 1, 1);
                    try writeBits(m, @bitCast(v), 32);
                }
            }
        } else if (v == 0) {
            try writeBits(m, 0, 1);
        } else {
            try writeBits(m, 1, 1);
            try writeBits(m, @bitCast(v), field.bits);
        }
    }
}

/// MSG_ReadDeltaEntity: the entity number has been read already.  A
/// removal sets `to` to zeros with number MAX_GENTITIES-1.  `shownet` is
/// cl_shownet's value; what it asks for is printed to `log`.
pub fn readDeltaEntity(m: *Msg, from: *const EntityState, to: *EntityState, number: i32, shownet: i32, log: ?*std.Io.Writer) Error!void {
    if (number < 0 or max_gentities <= number) return fail(error.BadEntityNumber, number);
    const start = shownetBit(m);
    const verbose = 2 <= shownet or shownet == -1;

    if (try readBits(m, 1) == 1) { // remove
        to.* = std.mem.zeroes(EntityState);
        to.number = max_gentities - 1;
        if (verbose) print(log, "{f}: #{f} remove\n", .{ Pad{ .v = m.readcount, .width = 3 }, Pad{ .v = number, .width = -3 } });
        return;
    }
    if (try readBits(m, 1) == 0) { // no delta
        to.* = from.*;
        to.number = number;
        return;
    }
    const lc_in = try readByte(m);
    if (lc_in < 0 or entity_fields.len < lc_in) return fail(error.BadEntityFieldCount, lc_in);
    const lc: usize = cast(usize, lc_in);
    if (verbose) print(log, "{f}: #{f} ", .{ Pad{ .v = m.readcount, .width = 3 }, Pad{ .v = number, .width = -3 } });
    to.number = number;

    const f = words(from);
    const t = words(to);
    for (entity_fields[0..lc]) |field| {
        if (try readBits(m, 1) == 0) {
            t[field.word] = f[field.word];
        } else if (field.bits == 0) {
            if (try readBits(m, 1) == 0) {
                t[field.word] = @bitCast(@as(f32, 0));
            } else if (try readBits(m, 1) == 0) {
                const trunc = try readBits(m, float_int_bits) - float_int_bias;
                t[field.word] = @bitCast(cast(f32, trunc));
                if (verbose) print(log, "{s}:{d} ", .{ field.name, trunc });
            } else {
                t[field.word] = @bitCast(try readBits(m, 32));
                if (verbose) print(log, "{s}:{d:.6} ", .{ field.name, @as(f32, @bitCast(t[field.word])) });
            }
        } else if (try readBits(m, 1) == 0) {
            t[field.word] = 0;
        } else {
            t[field.word] = @bitCast(try readBits(m, field.bits));
            if (verbose) print(log, "{s}:{d} ", .{ field.name, @as(i32, @bitCast(t[field.word])) });
        }
    }
    for (entity_fields[lc..]) |field| t[field.word] = f[field.word];

    if (verbose) print(log, " ({d} bits)\n", .{shownetBit(m) -% start});
}

fn arrayBits(from: []const i32, to: []const i32) i32 {
    var bits: u32 = 0;
    for (from, to, 0..) |a, b, i| {
        if (a != b) bits |= @as(u32, 1) << @intCast(i);
    }
    return @bitCast(bits);
}

pub fn writeDeltaPlayerstate(m: *Msg, from_in: ?*const PlayerState, to: *const PlayerState) Error!void {
    const zero = std.mem.zeroes(PlayerState);
    const from = from_in orelse &zero;
    const f = words(from);
    const t = words(to);

    var lc: usize = 0;
    for (player_fields, 1..) |field, i| {
        if (f[field.word] != t[field.word]) lc = i;
    }
    try writeByte(m, cast(i32, lc));
    for (player_fields[0..lc]) |field| {
        const v = t[field.word];
        if (f[field.word] == v) {
            try writeBits(m, 0, 1);
            continue;
        }
        try writeBits(m, 1, 1);
        if (field.bits == 0) {
            if (smallInt(@bitCast(v))) |trunc| {
                try writeBits(m, 0, 1);
                try writeBits(m, trunc + float_int_bias, float_int_bits);
            } else {
                try writeBits(m, 1, 1);
                try writeBits(m, @bitCast(v), 32);
            }
        } else {
            try writeBits(m, @bitCast(v), field.bits);
        }
    }

    const arrays = [_]struct { f: []const i32, t: []const i32, long: bool }{
        .{ .f = &from.stats, .t = &to.stats, .long = false },
        .{ .f = &from.persistant, .t = &to.persistant, .long = false },
        .{ .f = &from.ammo, .t = &to.ammo, .long = false },
        .{ .f = &from.powerups, .t = &to.powerups, .long = true },
    };
    var any = false;
    for (arrays) |a| any = any or arrayBits(a.f, a.t) != 0;
    if (!any) return writeBits(m, 0, 1); // no change
    try writeBits(m, 1, 1);
    for (arrays) |a| {
        const bits = arrayBits(a.f, a.t);
        if (bits == 0) {
            try writeBits(m, 0, 1);
            continue;
        }
        try writeBits(m, 1, 1);
        try writeBits(m, bits, cast(i32, a.t.len));
        for (a.t, 0..) |v, i| {
            if (bits & (@as(i32, 1) << @intCast(i)) == 0) continue;
            if (a.long) try writeLong(m, v) else try writeShort(m, v);
        }
    }
}

pub fn readDeltaPlayerstate(m: *Msg, from_in: ?*const PlayerState, to: *PlayerState, shownet: i32, log: ?*std.Io.Writer) Error!void {
    const zero = std.mem.zeroes(PlayerState);
    const from = from_in orelse &zero;
    to.* = from.*;
    const start = shownetBit(m);
    const verbose = 2 <= shownet or shownet == -2;
    if (verbose) print(log, "{f}: playerstate ", .{Pad{ .v = m.readcount, .width = 3 }});

    const lc_in = try readByte(m);
    if (lc_in < 0 or player_fields.len < lc_in) return fail(error.BadPlayerFieldCount, lc_in);
    const lc: usize = cast(usize, lc_in);
    const f = words(from);
    const t = words(to);
    for (player_fields[0..lc]) |field| {
        if (try readBits(m, 1) == 0) {
            t[field.word] = f[field.word];
        } else if (field.bits == 0) {
            if (try readBits(m, 1) == 0) {
                const trunc = try readBits(m, float_int_bits) - float_int_bias;
                t[field.word] = @bitCast(cast(f32, trunc));
                if (verbose) print(log, "{s}:{d} ", .{ field.name, trunc });
            } else {
                t[field.word] = @bitCast(try readBits(m, 32));
                if (verbose) print(log, "{s}:{d:.6} ", .{ field.name, @as(f32, @bitCast(t[field.word])) });
            }
        } else {
            t[field.word] = @bitCast(try readBits(m, field.bits));
            if (verbose) print(log, "{s}:{d} ", .{ field.name, @as(i32, @bitCast(t[field.word])) });
        }
    }
    for (player_fields[lc..]) |field| t[field.word] = f[field.word];

    if (try readBits(m, 1) != 0) {
        const arrays = [_]struct { a: []i32, name: []const u8, long: bool }{
            .{ .a = &to.stats, .name = "PS_STATS", .long = false },
            .{ .a = &to.persistant, .name = "PS_PERSISTANT", .long = false },
            .{ .a = &to.ammo, .name = "PS_AMMO", .long = false },
            .{ .a = &to.powerups, .name = "PS_POWERUPS", .long = true },
        };
        for (arrays) |a| {
            if (try readBits(m, 1) == 0) continue;
            if (shownet == 4) print(log, "{s} ", .{a.name});
            const bits = try readBits(m, cast(i32, a.a.len));
            for (a.a, 0..) |*v, i| {
                if (bits & (@as(i32, 1) << @intCast(i)) == 0) continue;
                v.* = if (a.long) try readLong(m) else try readShort(m);
            }
        }
    }

    if (verbose) print(log, " ({d} bits)\n", .{shownetBit(m) -% start});
}
