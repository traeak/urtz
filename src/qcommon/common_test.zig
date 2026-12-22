//! src/qcommon/common.zig, memory.zig and complete.zig, with
//! code/qcommon/com_varargs.c, against code/qcommon/common.c (its functions
//! and state renamed ref_* by test/qcommon_common_ref.c, its bugs fixed as the
//! Zig's headers say).  Each side starts an engine of its own (Com_Init), with
//! everything around it made up (test/qcommon_common_stubs.c), and runs frames
//! in which random things are done: memory had and given back, errors thrown
//! from anywhere, events and journals, console lines completed, filters, keys,
//! configs.  Every call into the rest of the engine, with what it is given,
//! must be the same, and what is left behind; memory is compared by where it
//! lies in its zone or hunk, and must not be written over by another's.
//!
//! It is built twice, as the client's binary and as the dedicated server's.
//! CQ_FUZZ (scenarios, 200), CQ_OPS (frames in each, 2000), CQ_FIRST (the first
//! scenario) and CQ_VERBOSE (1: the stats, 2: each frame, 3: each call) are
//! read from the environment.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("common.zig");
}

extern fn cq_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn cq_stat_name(i: c_int) ?[*:0]const u8;
extern var cq_stats: [160]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "common: Zig and C do the same" {
    const runs = envInt("CQ_FUZZ", 200);
    const nops = envInt("CQ_OPS", 2000);
    const first = envInt("CQ_FIRST", 0);
    const verbose = envInt("CQ_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        // the trace of the last scenario only (2 and up)
        const v = if (run + 1 == runs or verbose < 2) verbose else 0;
        const r = cq_run(seed, cast(c_int, nops), cast(c_int, v), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 200 <= runs - first and 2000 <= nops;
    var missing = false;
    for (cq_stats, 0..) |n, i| {
        const name = cq_stat_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    if (missing) return error.NotCovered;
}
