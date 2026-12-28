//! src/inflate.zig vs. std.compress.flate, which it is used instead of where
//! all of the data is there.  Both get the same data: packed by std's
//! compressor, or made here from random codes (std's makes no very long codes,
//! few far copies and no odd ones), whole, cut off, or damaged.  They must say
//! the same of it and unpack the same, into any room: also one byte too small.
//! The buffers have exactly the size that is told, on the heap, and this is
//! built with all checks.
const std = @import("std");
const flate = std.compress.flate;
const inflate = @import("inflate.zig").inflate;
const Result = @import("inflate.zig").Result;
const testing = std.testing;
const gpa = testing.allocator;

const Known = struct { data: []u8, whole: bool };

fn std_(from: []const u8) !Known {
    var in: std.Io.Reader = .fixed(from);
    // (without a window what came before the damage isn't lost)
    var d: flate.Decompress = .init(&in, .raw, &.{});
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const whole = if (d.reader.streamRemaining(&out.writer)) |_| true else |err| switch (err) {
        error.ReadFailed => false,
        error.WriteFailed => return error.OutOfMemory,
    };
    return .{ .data = try out.toOwnedSlice(), .whole = whole };
}

const Counts = struct { whole: usize = 0, damaged: usize = 0, bytes: usize = 0 };

fn into(from: []const u8, room: usize, known: Known) !Result {
    const to = try gpa.alloc(u8, room);
    defer gpa.free(to);
    const r = inflate(to, from);
    const n = @min(r.len, known.data.len);
    try testing.expectEqualSlices(u8, known.data[0..n], to[0..n]);
    return r;
}

/// Unpacks `from` both ways
fn check(from: []const u8, r: std.Random, counts: *Counts) !void {
    const known = try std_(from);
    defer gpa.free(known.data);
    const n = known.data.len;
    counts.bytes += n;
    if (known.whole) {
        counts.whole += 1;
        for ([_]usize{ n, n + 1, n + r.uintLessThan(usize, 600) }) |room| {
            const got = try into(from, room, known);
            try testing.expectEqual(Result{ .len = n, .end = .whole }, got);
        }
        for ([_]usize{ 1, 2, r.uintLessThan(usize, 600), r.uintLessThan(usize, n + 1) }) |less| {
            if (n < less or less == 0) continue;
            const got = try into(from, n - less, known);
            try testing.expectEqual(Result{ .len = n - less, .end = .full }, got);
        }
    } else {
        counts.damaged += 1;
        const got = try into(from, n + 70000, known);
        try testing.expectEqual(.damaged, got.end);
        // and as far as it is sound the same comes out
        try testing.expectEqual(n, got.len);
        const less = @min(n, r.uintLessThan(usize, 600));
        if (less != 0) try testing.expect((try into(from, n - less, known)).end != .whole);
    }
}

/// And what becomes of it when it is cut off or damaged
fn checkAll(from: []const u8, r: std.Random, times: usize, counts: *Counts) !void {
    try check(from, r, counts);
    const bad = try gpa.dupe(u8, from);
    defer gpa.free(bad);
    for (0..times) |_| {
        // (its own allocation, so that a read past the end is found)
        const cut = try gpa.dupe(u8, from[0..r.uintAtMost(usize, from.len)]);
        defer gpa.free(cut);
        try check(cut, r, counts);
        @memcpy(bad, from);
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
            const at = if (r.boolean()) r.uintLessThan(usize, @min(bad.len, 100)) else r.uintLessThan(usize, bad.len);
            bad[at] = if (r.boolean()) r.int(u8) else bad[at] ^ @as(u8, 1) << r.int(u3);
        }
        try check(bad, r, counts);
    }
}

// ---- streams made here ------------------------------------------------------------

const Bits = struct {
    list: std.ArrayList(u8) = .empty,
    held: u64 = 0,
    count: u6 = 0,

    fn put(b: *Bits, v: u32, n: u6) !void {
        b.held |= @as(u64, v) << b.count;
        b.count += n;
        while (8 <= b.count) {
            try b.list.append(gpa, @truncate(b.held));
            b.held >>= 8;
            b.count -= 8;
        }
    }
    fn toByte(b: *Bits) !void {
        if (b.count != 0) try b.put(0, 8 - b.count);
    }
};

/// Codes of random lengths that use up all there are: starts with one of no
/// bits and splits one of them until there are as many as wanted.
fn randomLengths(r: std.Random, lengths: []u8, used: usize, longest: u8) void {
    @memset(lengths, 0);
    var split: [288]u8 = undefined;
    split[0] = 0;
    var n: usize = 1;
    const deep = r.boolean();
    while (n < used) {
        // the last one again and again makes the longest codes
        const i = if (deep and r.uintLessThan(u8, 4) != 0) n - 1 else r.uintLessThan(usize, n);
        if (split[i] == longest) {
            // (there is a shorter one, as fewer are wanted than 2^longest)
            for (split[0..n]) |*x| if (x.* < longest) {
                x.* += 1;
                split[n] = x.*;
                break;
            };
        } else {
            split[i] += 1;
            split[n] = split[i];
        }
        n += 1;
    }
    if (used == 1) split[0] = 1;
    // to random symbols
    var order: [288]u16 = undefined;
    for (order[0..lengths.len], 0..) |*o, i| o.* = @intCast(i);
    r.shuffle(u16, order[0..lengths.len]);
    for (split[0..used], order[0..used]) |len, at| lengths[at] = len;
}

/// The codes, first bit lowest
fn codesOf(lengths: []const u8, codes: []u32) void {
    var code: u32 = 0;
    for (1..16) |n| {
        code <<= 1;
        for (lengths, codes) |len, *c| if (len == n) {
            c.* = @bitReverse(code) >> @intCast(32 - n);
            code += 1;
        };
    }
}

const length_extra = [29]u6{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };

/// Some blocks of random codes.  The copies that reach before the start are
/// left in now and then.
fn makeStream(r: std.Random) ![]u8 {
    var b: Bits = .{};
    errdefer b.list.deinit(gpa);
    var out: usize = 0;
    const blocks = r.intRangeAtMost(usize, 1, 4);
    const reckless = r.uintLessThan(u8, 8) == 0;
    for (0..blocks) |i| {
        try b.put(@intFromBool(i + 1 == blocks), 1);
        const kind = r.uintLessThan(u32, 6);
        if (kind == 0) {
            try b.put(0, 2);
            try b.toByte();
            const n = r.uintLessThan(u32, if (r.boolean()) 10 else 40000);
            try b.put(n, 16);
            try b.put(n ^ 0xffff, 16);
            for (0..n) |_| try b.put(r.int(u8), 8);
            out += n;
            continue;
        }
        var lit: [288]u8 = undefined;
        var dist: [32]u8 = undefined;
        var lit_n: usize = 288;
        var dist_n: usize = 32;
        if (kind == 1) {
            try b.put(1, 2);
            for (&lit, 0..) |*l, s| l.* = if (s < 144) 8 else if (s < 256) 9 else if (s < 280) 7 else 8;
            dist = @splat(5);
        } else {
            try b.put(2, 2);
            lit_n = r.intRangeAtMost(usize, 257, 286);
            dist_n = r.intRangeAtMost(usize, 1, 30);
            const longest = r.intRangeAtMost(u8, 9, 15);
            randomLengths(r, lit[0..lit_n], r.intRangeAtMost(usize, 1, lit_n), longest);
            if (lit[256] == 0 and !(reckless and r.boolean())) {
                // swap one in: it has to be there
                for (lit[0..lit_n]) |*l| if (l.* != 0) {
                    lit[256] = l.*;
                    l.* = 0;
                    break;
                };
            }
            randomLengths(r, dist[0..dist_n], r.intRangeAtMost(usize, 1, dist_n), r.intRangeAtMost(u8, 5, 15));
            // sometimes none at all
            if (r.uintLessThan(u8, 10) == 0) @memset(dist[0..dist_n], 0);
            // the lengths, by codes of 5 bits for all but a few, with the runs
            try b.put(@intCast(lit_n - 257), 5);
            try b.put(@intCast(dist_n - 1), 5);
            try b.put(15, 4);
            const order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
            var cl: [19]u8 = undefined;
            randomLengths(r, &cl, 19, r.intRangeAtMost(u8, 5, 7));
            for (order) |s| try b.put(cl[s], 3);
            var cc: [19]u32 = undefined;
            codesOf(&cl, &cc);
            var all: [320]u8 = undefined;
            @memcpy(all[0..lit_n], lit[0..lit_n]);
            @memcpy(all[lit_n..][0..dist_n], dist[0..dist_n]);
            const total = lit_n + dist_n;
            var k: usize = 0;
            // more of nothing, which isn't accepted
            if (reckless and std.mem.allEqual(u8, all[0..3], 0)) {
                try b.put(cc[16], @intCast(cl[16]));
                try b.put(0, 2);
                k = 3;
            }
            while (k < total) {
                var run: usize = 1;
                while (k + run < total and all[k + run] == all[k]) run += 1;
                if (all[k] == 0 and 11 <= run and r.uintLessThan(u8, 8) != 0) {
                    run = @min(run, 138);
                    try b.put(cc[18], @intCast(cl[18]));
                    try b.put(@intCast(run - 11), 7);
                } else if (all[k] == 0 and 3 <= run and r.uintLessThan(u8, 8) != 0) {
                    run = @min(run, 10);
                    try b.put(cc[17], @intCast(cl[17]));
                    try b.put(@intCast(run - 3), 3);
                } else if (k != 0 and all[k] == all[k - 1] and 3 <= run and r.uintLessThan(u8, 8) != 0) {
                    run = @min(run, 6);
                    try b.put(cc[16], @intCast(cl[16]));
                    try b.put(@intCast(run - 3), 2);
                } else {
                    run = 1;
                    try b.put(cc[all[k]], @intCast(cl[all[k]]));
                }
                k += run;
            }
        }
        var lit_codes: [288]u32 = undefined;
        var dist_codes: [32]u32 = undefined;
        codesOf(lit[0..lit_n], lit_codes[0..lit_n]);
        codesOf(dist[0..dist_n], dist_codes[0..dist_n]);
        // the symbols there are
        var syms: [288]u16 = undefined;
        var n_syms: usize = 0;
        var copies: [32]u16 = undefined;
        var n_copies: usize = 0;
        for (lit[0..@min(lit_n, 286)], 0..) |l, s| if (l != 0 and s != 256) {
            if (s < 256) {
                syms[n_syms] = @intCast(s);
                n_syms += 1;
            } else {
                copies[n_copies] = @intCast(s);
                n_copies += 1;
            }
        };
        var dists: [32]u16 = undefined;
        var n_dists: usize = 0;
        for (dist[0..@min(dist_n, 30)], 0..) |l, s| if (l != 0) {
            dists[n_dists] = @intCast(s);
            n_dists += 1;
        };
        const share = r.uintAtMost(u8, 100);
        for (0..r.uintLessThan(usize, 3000)) |_| {
            if (n_syms != 0 and (n_copies == 0 or n_dists == 0 or r.uintLessThan(u8, 100) < share or out == 0)) {
                const s = syms[r.uintLessThan(usize, n_syms)];
                try b.put(lit_codes[s], @intCast(lit[s]));
                out += 1;
                continue;
            }
            if (n_copies == 0 or n_dists == 0) break;
            const d = dists[r.uintLessThan(usize, n_dists)];
            const extra: u6 = if (d < 4) 0 else @intCast(d / 2 - 1);
            const base = if (d < 4) d + 1 else (@as(usize, 2 + d % 2) << extra) + 1;
            var more = r.uintLessThan(usize, @as(usize, 1) << extra);
            if (out < base + more) more = 0;
            if (out < base and !reckless) continue;
            const s = copies[r.uintLessThan(usize, n_copies)];
            const le = length_extra[s - 257];
            const lm = r.uintLessThan(u32, @as(u32, 1) << @intCast(le));
            try b.put(lit_codes[s], @intCast(lit[s]));
            try b.put(lm, le);
            try b.put(dist_codes[d], @intCast(dist[d]));
            try b.put(@intCast(more), extra);
            out += 3; // at least
        }
        try b.put(lit_codes[256], @intCast(lit[256]));
    }
    try b.toByte();
    return b.list.toOwnedSlice(gpa);
}

test "random codes" {
    var prng = std.Random.DefaultPrng.init(0x1951);
    const r = prng.random();
    var counts: Counts = .{};
    const times = if (std.c.getenv("INFLATE_FUZZ")) |t| try std.fmt.parseInt(usize, std.mem.span(t), 10) else 1500;
    var good: usize = 0;
    for (0..times) |_| {
        const s = try makeStream(r);
        defer gpa.free(s);
        const before = counts.whole;
        try check(s, r, &counts);
        good += counts.whole - before;
        try checkAll(s, r, 6, &counts);
    }
    // most of them are sound, so it is the unpacking that is compared
    try testing.expect(times * 7 / 10 < good);
    std.debug.print("inflate, random codes: {d} sound of {d}; {d} whole, {d} damaged, {d} MB\n", .{ good, times, counts.whole, counts.damaged, counts.bytes >> 20 });
}

test "packed data" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    var counts: Counts = .{};
    const levels = [_]flate.Compress.Options{ .level_1, .level_4, .level_6, .level_9 };
    for (0..400) |i| {
        const data = try gpa.alloc(u8, r.uintLessThan(usize, if (i % 8 == 0) 300_000 else 3000));
        defer gpa.free(data);
        // repeats, from 1 byte on, with some noise
        const period = r.intRangeAtMost(usize, 1, if (r.boolean()) 20 else 5000);
        const noise = r.uintLessThan(u32, 40);
        for (data, 0..) |*x, at| x.* = if (at < period or r.uintLessThan(u32, 1000) < noise) r.int(u8) else data[at - period];
        var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, 1024);
        defer aw.deinit();
        var window: [flate.max_window_len]u8 = undefined;
        var c = try flate.Compress.init(&aw.writer, &window, .raw, levels[i % levels.len]);
        try c.writer.writeAll(data);
        try c.finish();
        const known = try std_(aw.written());
        defer gpa.free(known.data);
        try testing.expectEqualSlices(u8, data, known.data);
        try checkAll(aw.written(), r, 6, &counts);
    }
    std.debug.print("inflate, packed data: {d} whole, {d} damaged\n", .{ counts.whole, counts.damaged });
}

test "every cut and every room of small ones" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    var counts: Counts = .{};
    for (0..60) |_| {
        const all = try makeStream(r);
        defer gpa.free(all);
        const s = all[0..@min(all.len, 700)];
        for (0..s.len + 1) |n| {
            const cut = try gpa.dupe(u8, s[0..n]);
            defer gpa.free(cut);
            try check(cut, r, &counts);
        }
        const known = try std_(all);
        defer gpa.free(known.data);
        if (!known.whole) continue;
        for (0..@min(known.data.len, 700)) |less| {
            const got = try into(all, known.data.len - less, known);
            try testing.expectEqual(if (less == 0) Result.End.whole else .full, got.end);
            try testing.expectEqual(known.data.len - less, got.len);
        }
    }
}

test "noise" {
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    var counts: Counts = .{};
    for (0..30000) |_| {
        const s = try gpa.alloc(u8, r.uintLessThan(usize, 200));
        defer gpa.free(s);
        r.bytes(s);
        try check(s, r, &counts);
    }
}
