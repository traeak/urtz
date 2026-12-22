//! The bot library's genetic selection (be_ai_gen.c): two parents and a
//! child chosen from the bots' rankings, the better ranked more likely to be
//! parents and the worse to be the child.
//!
//! Faults of the C, fixed here and in the C (tested in ai_test.zig):
//!  - the weighted choice drew a number and didn't use it: it always took
//!    the last bot with a ranking;
//!  - the random choice could draw one past the last bot (when rand()'s 15
//!    bits were all set), and read its ranking past the array.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
const random = @import("weight.zig").random;

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

fn select(numranks: c_int, rankings: [*c]const f32) c_int {
    const n: usize = cast(usize, @max(numranks, 0));
    var sum: f32 = 0;
    for (rankings[0..n]) |r| {
        if (r < 0) continue;
        sum += r;
    }
    if (0 < sum) {
        // the better ranked, the likelier
        var left = random() * sum;
        for (rankings[0..n], 0..) |r, i| {
            if (r < 0) continue;
            // (the C took from sum: the last ranked one)
            left -= r;
            if (left <= 0) return cast(c_int, i);
        }
    }
    // any one
    var index: c_int = cast(c_int, random() * cast(f32, numranks));
    // (random() can be 1)
    if (0 < numranks and numranks <= index) index = numranks - 1;
    for (0..n) |_| {
        if (0 <= rankings[cast(usize, index)]) return index;
        index = @rem(index + 1, numranks);
    }
    return 0;
}

export fn GeneticParentsAndChildSelection(numranks: c_int, ranks: [*c]f32, parent1: *c_int, parent2: *c_int, child: *c_int) c_int {
    var rankings: [256]f32 = undefined;
    if (256 < numranks) {
        c.botimport.Print.?(c.PRT_WARNING, str("GeneticParentsAndChildSelection: too many bots\n"));
        parent1.* = 0;
        parent2.* = 0;
        child.* = 0;
        return c.qfalse;
    }
    const n: usize = cast(usize, @max(numranks, 0));
    var max: f32 = 0;
    for (ranks[0..n]) |r| {
        if (r < 0) continue;
        max += 1;
    }
    if (max < 3) {
        c.botimport.Print.?(c.PRT_WARNING, str("GeneticParentsAndChildSelection: too few valid bots\n"));
        parent1.* = 0;
        parent2.* = 0;
        child.* = 0;
        return c.qfalse;
    }
    @memcpy(rankings[0..n], ranks[0..n]);
    parent1.* = select(numranks, &rankings);
    rankings[cast(usize, parent1.*)] = -1;
    parent2.* = select(numranks, &rankings);
    rankings[cast(usize, parent2.*)] = -1;
    // the worse ranked, the likelier the child
    max = 0;
    for (rankings[0..n]) |r| {
        if (r < 0) continue;
        if (max < r) max = r;
    }
    for (rankings[0..n]) |*r| {
        if (r.* < 0) continue;
        r.* = max - r.*;
    }
    child.* = select(numranks, &rankings);
    return c.qtrue;
}
