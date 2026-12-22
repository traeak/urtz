//! src/qcommon/q_math.zig against code/qcommon/q_math.c (renamed ref_* by
//! test/qcommon_q_math_ref.c, built without fused multiply-add, its bugs fixed
//! as the Zig's header says): test/qcommon_q_math_stubs.c calls both with the
//! same numbers, from any bits at all to angles and unit vectors, the vectors
//! also over each other, and what comes back and the memory must be the same
//! bits.  The tables too.
//!
//! QM_FUZZ (scenarios, 60), QM_OPS (operations in each), QM_FIRST (the first
//! scenario) and QM_VERBOSE (1: the stats, 2: each operation, 3: each result)
//! are read from the environment.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("q_math.zig");
}

extern fn qm_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn qm_name(i: c_int) ?[*:0]const u8;
extern fn qm_special_name(i: c_int) ?[*:0]const u8;
extern var qm_calls: [64]c_int;
/// the calls that gave a finite number other than 0, or changed something
extern var qm_real: [64]c_int;
extern var qm_special: [16]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "q_math: Zig and C do the same" {
    const runs = envInt("QM_FUZZ", 60);
    const nops = envInt("QM_OPS", 20000);
    const first = envInt("QM_FIRST", 0);
    const verbose = envInt("QM_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        // the trace of the last scenario only (2 and up)
        const v = if (run + 1 == runs or verbose < 2) verbose else 0;
        const r = qm_run(cast(u32, run * 7919 + 1), cast(c_int, nops), cast(c_int, v), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 60 <= runs - first and 20000 <= nops;
    var missing = false;
    for (qm_real, 0..) |n, i| {
        const name = qm_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    for (qm_special, 0..) |n, i| {
        const name = qm_special_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    if (missing) return error.NotCovered;
}
