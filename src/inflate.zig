//! Inflate (RFC 1951) from memory to memory: what pk3s and PNGs are packed
//! with, and most of what loading a map takes.  All of the packed data and
//! room for all that comes out are there, so nothing has to stop and go on
//! later; for that there is std.compress.flate.  What is accepted is what that
//! accepts, and the test compares the two.
//!
//! The data can come from a stranger's server and builds that are played have
//! no bounds checks: every length, distance and bit is checked here, once for a
//! whole step where there is room for the largest one, else each by itself.
const std = @import("std");

pub const Result = struct {
    /// how much came out
    len: usize,
    end: End,

    /// the data ended; there is more of it than fits; it is damaged or cut off
    pub const End = enum { whole, full, damaged };
};

// ---- tables ---------------------------------------------------------------------

/// What a code stands for: in the low byte its length in bits, or of the part
/// that is looked up in this table; above it how many bits follow that are added
/// to the value; the flags; and in the upper half the value
const Entry = u32;
const extra_shift = 8;
const extra_mask = 0x1f;
/// Not a byte as it is
const other: Entry = 1 << 13;
/// And no length or distance either: the end of the block, or one of the next
const special: Entry = 1 << 14;
/// The code is longer than the table is wide: the value is where the rest is
/// looked up
const longer: Entry = 1 << 15;
const value_shift = 16;

const the_end: Entry = other | special;
const no_code: Entry = other | special | 1 << value_shift;

fn worth(value: u32, extra: u32) Entry {
    return value << value_shift | other | extra << extra_shift;
}

const literals: [288]Entry = blk: {
    var e: [288]Entry = @splat(no_code);
    for (0..256) |i| e[i] = i << value_shift;
    e[256] = the_end;
    var length = 3;
    for (257..285) |i| {
        const extra = if (i < 265) 0 else (i - 261) / 4;
        e[i] = worth(length, extra);
        length += 1 << extra;
    }
    e[285] = worth(258, 0);
    break :blk e;
};

const distances: [32]Entry = blk: {
    var e: [32]Entry = @splat(no_code);
    var distance = 1;
    for (0..30) |i| {
        const extra = if (i < 4) 0 else i / 2 - 1;
        e[i] = worth(distance, extra);
        distance += 1 << extra;
    }
    break :blk e;
};

/// The codes of the lengths of codes are bytes too
const plain: [19]Entry = blk: {
    var e: [19]Entry = undefined;
    for (&e, 0..) |*x, i| x.* = i << value_shift;
    break :blk e;
};

/// Looks up `width` bits at once.  Behind that, for each start of longer codes,
/// is room for the rest of them.  Such a start has two codes or more, or some
/// bits would mean nothing, which isn't accepted
fn Table(comptime width: u4, comptime longest: u4, comptime symbols: usize) type {
    return struct {
        const rest = longest - width;
        const first = 1 << width;
        entries: [first + (if (rest == 0) 0 else symbols / 2 << rest)]Entry,

        const Self = @This();

        /// From the length of each symbol's code, 0 for none; false if they
        /// can't be, or leave some bits without meaning (but for a single code
        /// of one bit, or none at all)
        fn fill(t: *Self, lengths: []const u8, worths: []const Entry) bool {
            var count: [16]u32 = @splat(0);
            for (lengths) |n| count[n] += 1;
            const used = lengths.len - count[0];
            var left: u32 = 1;
            for (1..16) |n| {
                left *= 2;
                if (left < count[n]) return false;
                left -= count[n];
            }
            if (left != 0) {
                if (used != count[1]) return false;
                @memset(t.entries[0..first], no_code);
            }

            // the symbols by the length of their codes, which is the codes' order
            var start: [16]u32 = undefined;
            start[1] = 0;
            for (2..16) |n| start[n] = start[n - 1] + count[n - 1];
            var sorted: [symbols]u16 = undefined;
            for (lengths, 0..) |n, i| if (n != 0) {
                sorted[start[n]] = @intCast(i);
                start[n] += 1;
            };

            var code: u32 = 0; // its first bit is the highest
            var before: u32 = 0; // the length of the one before
            var next: u32 = first; // free room
            var begun: u32 = first; // the start that has the last
            for (sorted[0..used]) |symbol| {
                const n: u32 = lengths[symbol];
                code <<= @intCast(n - before);
                before = n;
                const turned: u32 = @bitReverse(code) >> @intCast(32 - n);
                code += 1;
                if (n <= width) {
                    var i = turned;
                    while (i < first) : (i += @as(u32, 1) << @intCast(n)) t.entries[i] = worths[symbol] | n;
                    continue;
                }
                const head = turned & (first - 1);
                if (head != begun) {
                    begun = head;
                    t.entries[head] = next << value_shift | other | special | longer | width;
                    next += 1 << rest;
                }
                const at = t.entries[head] >> value_shift;
                var i = turned >> width;
                while (i < 1 << rest) : (i += @as(u32, 1) << @intCast(n - width)) t.entries[at + i] = worths[symbol] | (n - width);
            }
            return true;
        }
    };
}

const Literals = Table(11, 15, 288);
const Distances = Table(9, 15, 32);
const Lengths = Table(7, 7, 19);

const Codes = struct { literal: Literals, distance: Distances };

/// Those that are used without being told
const fixed: Codes = blk: {
    @setEvalBranchQuota(100_000);
    var c: Codes = .{ .literal = .{ .entries = @splat(no_code) }, .distance = .{ .entries = @splat(no_code) } };
    const lengths = @as([144]u8, @splat(8)) ++ @as([112]u8, @splat(9)) ++ @as([24]u8, @splat(7)) ++ @as([8]u8, @splat(8));
    if (!c.literal.fill(&lengths, &literals)) unreachable;
    if (!c.distance.fill(&@as([32]u8, @splat(5)), &distances)) unreachable;
    break :blk c;
};

// ---- bits -----------------------------------------------------------------------

const Bits = struct {
    in: []const u8,
    /// of the bytes, the next to be taken into `held`
    at: usize = 0,
    /// `count` bits, the next one lowest.  Above them can be more, which are
    /// those of the bytes from `at` on
    held: u64 = 0,
    count: u32 = 0,

    /// At least 56, with 8 bytes left
    inline fn fillFast(b: *Bits) void {
        b.held |= std.mem.readInt(u64, b.in[b.at..][0..8], .little) << @intCast(b.count);
        b.at += (63 - b.count) >> 3;
        b.count |= 56;
    }

    /// The same if there are as many
    fn fill(b: *Bits) void {
        while (b.count <= 56 and b.at < b.in.len) {
            b.held |= @as(u64, b.in[b.at]) << @intCast(b.count);
            b.at += 1;
            b.count += 8;
        }
    }

    inline fn drop(b: *Bits, n: u32) void {
        b.held >>= @intCast(n);
        b.count -= n;
    }

    /// The next `n`, at most 32; they are there
    inline fn take(b: *Bits, n: u32) u32 {
        const v: u32 = @truncate(b.held & ((@as(u64, 1) << @intCast(n)) - 1));
        b.drop(n);
        return v;
    }

    /// The same, if they are
    fn get(b: *Bits, n: u32) error{Damaged}!u32 {
        b.fill();
        if (b.count < n) return error.Damaged;
        return b.take(n);
    }

    /// The entry of the next code, which is taken
    fn code(b: *Bits, t: anytype) error{Damaged}!Entry {
        b.fill();
        const T = @TypeOf(t.*);
        var e = t.entries[@intCast(b.held & (T.first - 1))];
        if (b.count < e & 0xff) return error.Damaged;
        b.drop(e & 0xff);
        if (e & longer == 0) return e;
        e = t.entries[(e >> value_shift) + @as(usize, @intCast(b.held & ((1 << T.rest) - 1)))];
        if (b.count < e & 0xff) return error.Damaged;
        b.drop(e & 0xff);
        return e;
    }
};

// ---- the data -------------------------------------------------------------------

const Out = struct { to: []u8, at: usize = 0 };
const Stop = error{ Damaged, Full };

pub fn inflate(to: []u8, from: []const u8) Result {
    var out: Out = .{ .to = to };
    var bits: Bits = .{ .in = from };
    const end: Result.End = if (blocks(&out, &bits)) .whole else |err| switch (err) {
        error.Full => .full,
        error.Damaged => .damaged,
    };
    return .{ .len = out.at, .end = end };
}

fn blocks(out: *Out, bits: *Bits) Stop!void {
    var codes: Codes = undefined;
    while (true) {
        const last = try bits.get(1);
        switch (try bits.get(2)) {
            0 => try stored(out, bits),
            1 => try coded(out, bits, &fixed),
            2 => {
                try readCodes(bits, &codes);
                try coded(out, bits, &codes);
            },
            else => return error.Damaged,
        }
        if (last != 0) return;
    }
}

/// Bytes as they are
fn stored(out: *Out, bits: *Bits) Stop!void {
    bits.drop(bits.count & 7);
    const len = try bits.get(16);
    if (try bits.get(16) != len ^ 0xffff) return error.Damaged;
    // what was taken of them already is given back
    bits.at -= bits.count >> 3;
    bits.held = 0;
    bits.count = 0;
    const n = @min(len, bits.in.len - bits.at, out.to.len - out.at);
    @memcpy(out.to[out.at..][0..n], bits.in[bits.at..][0..n]);
    out.at += n;
    bits.at += n;
    if (n == len) return;
    return if (out.at == out.to.len) error.Full else error.Damaged;
}

/// The codes of a block that brings its own
fn readCodes(bits: *Bits, codes: *Codes) error{Damaged}!void {
    const literal_count = 257 + try bits.get(5);
    const distance_count = 1 + try bits.get(5);
    if (286 < literal_count or 30 < distance_count) return error.Damaged;
    const order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
    var short: [19]u8 = @splat(0);
    for (order[0 .. 4 + try bits.get(4)]) |i| short[i] = @intCast(try bits.get(3));
    // (one code alone isn't accepted here)
    var left: i32 = 128;
    for (short) |n| left -= if (n == 0) 0 else @as(i32, 128) >> @intCast(n);
    var table: Lengths = undefined;
    if (left != 0 or !table.fill(&short, &plain)) return error.Damaged;

    var lengths: [286 + 30]u8 = undefined;
    const all = lengths[0 .. literal_count + distance_count];
    var n: usize = 0;
    while (n < all.len) {
        const symbol = try bits.code(&table) >> value_shift;
        if (symbol < 16) {
            all[n] = @intCast(symbol);
            n += 1;
            continue;
        }
        if (symbol == 16 and n == 0) return error.Damaged;
        const value: u8 = if (symbol == 16) all[n - 1] else 0;
        const many = switch (symbol) {
            16 => 3 + try bits.get(2),
            17 => 3 + try bits.get(3),
            else => 11 + try bits.get(7),
        };
        if (all.len - n < many) return error.Damaged;
        @memset(all[n..][0..many], value);
        n += many;
    }
    if (all[256] == 0) return error.Damaged; // it couldn't end
    if (!codes.literal.fill(all[0..literal_count], &literals)) return error.Damaged;
    if (!codes.distance.fill(all[literal_count..], &distances)) return error.Damaged;
}

/// What a step of the fast loop reads and writes at most: two bytes, a copy of
/// 258, and what is copied beyond its end
const most_in = 16;
const most_out = 2 + 258 + 16;

fn coded(out: *Out, bits: *Bits, codes: *const Codes) Stop!void {
    if (try codedFast(out, bits, codes)) return;
    // near one of the ends: with all checks
    while (true) {
        const e = try bits.code(&codes.literal);
        if (e & other == 0) {
            if (out.at == out.to.len) return error.Full;
            out.to[out.at] = @intCast(e >> value_shift);
            out.at += 1;
            continue;
        }
        if (e & special != 0) return if (e & ~@as(Entry, 0xff) == the_end) {} else error.Damaged;
        const len = (e >> value_shift) + try bits.get(e >> extra_shift & extra_mask);
        const d = try bits.code(&codes.distance);
        if (d & special != 0) return error.Damaged;
        const distance = (d >> value_shift) + try bits.get(d >> extra_shift & extra_mask);
        if (out.at < distance) return error.Damaged;
        const n = @min(len, out.to.len - out.at);
        for (out.to[out.at..][0..n], out.to[out.at - distance ..][0..n]) |*to, from| to.* = from;
        out.at += n;
        if (n < len) return error.Full;
    }
}

/// While there is room for a whole step; true at the end of the block
fn codedFast(o: *Out, b: *Bits, codes: *const Codes) error{Damaged}!bool {
    var bits = b.*;
    const to = o.to;
    var at = o.at;
    defer {
        b.* = bits;
        o.at = at;
    }
    const literal = &codes.literal.entries;
    const distance = &codes.distance.entries;
    while (most_in <= bits.in.len - bits.at and most_out <= to.len - at) {
        bits.fillFast();
        var e = literal[@intCast(bits.held & (Literals.first - 1))];
        // of 56 bits or more two short codes take at most 22, and a length 20
        if (e & other == 0) {
            bits.drop(e & 0xff);
            to[at] = @intCast(e >> value_shift);
            at += 1;
            e = literal[@intCast(bits.held & (Literals.first - 1))];
            if (e & other == 0) {
                bits.drop(e & 0xff);
                to[at] = @intCast(e >> value_shift);
                at += 1;
                e = literal[@intCast(bits.held & (Literals.first - 1))];
            }
        }
        bits.drop(e & 0xff);
        if (e & longer != 0) {
            e = literal[(e >> value_shift) + @as(usize, @intCast(bits.held & ((1 << Literals.rest) - 1)))];
            bits.drop(e & 0xff);
        }
        if (e & other == 0) {
            to[at] = @intCast(e >> value_shift);
            at += 1;
            continue;
        }
        if (e & special != 0) return if (e & ~@as(Entry, 0xff) == the_end) true else error.Damaged;
        const len: usize = (e >> value_shift) + bits.take(e >> extra_shift & extra_mask);

        bits.fillFast();
        var d = distance[@intCast(bits.held & (Distances.first - 1))];
        bits.drop(d & 0xff);
        if (d & longer != 0) {
            d = distance[(d >> value_shift) + @as(usize, @intCast(bits.held & ((1 << Distances.rest) - 1)))];
            bits.drop(d & 0xff);
        }
        if (d & special != 0) return error.Damaged;
        const back: usize = (d >> value_shift) + bits.take(d >> extra_shift & extra_mask);
        if (at < back) return error.Damaged;
        copy(to, at, back, len);
        at += len;
    }
    return false;
}

/// `len` bytes at `at` from `back` before, which can be some of themselves.  Up
/// to 16 more are written
inline fn copy(to: []u8, at: usize, back: usize, len: usize) void {
    if (16 <= back) {
        var i: usize = 0;
        while (true) {
            to[at + i ..][0..16].* = to[at - back + i ..][0..16].*;
            i += 16;
            if (len <= i) return;
        }
    }
    if (back == 1) return @memset(to[at..][0..len], to[at - 1]);
    // the same bytes again and again, so also from a multiple of that before
    var far = back;
    while (far < 8) far += back;
    var i: usize = 0;
    while (i < far - back) : (i += 1) to[at + i] = to[at - back + i];
    while (i < len) : (i += 8) to[at + i ..][0..8].* = to[at + i - far ..][0..8].*;
}
