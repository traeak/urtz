//! src/qcommon/q_shared.zig against code/qcommon/q_shared.c (renamed ref_* by
//! test/qcommon_q_shared_ref.c, its bugs fixed as the Zig's header says): both
//! run the same random operations on their own copies of the same random text
//! (test/qcommon_q_shared_stubs.c), and the results, what is printed, the
//! errors and the text left behind must be the same.
//!
//! QT_FUZZ (scenarios, 60), QT_OPS (operations in each), QT_FIRST (the first
//! scenario) and QT_VERBOSE (1: the stats, 2: each operation, 3: each result)
//! are read from the environment.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("q_shared.zig");
}

extern fn qt_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn qt_stat_name(i: c_int) ?[*:0]const u8;
extern var qt_stats: [64]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "q_shared: Zig and C do the same" {
    const runs = envInt("QT_FUZZ", 60);
    const nops = envInt("QT_OPS", 3000);
    const first = envInt("QT_FIRST", 0);
    const verbose = envInt("QT_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        // the trace of the last scenario only (2 and up)
        const v = if (run + 1 == runs or verbose < 2) verbose else 0;
        const r = qt_run(cast(u32, run * 7919 + 1), cast(c_int, nops), cast(c_int, v), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 60 <= runs - first and 3000 <= nops;
    var missing = false;
    for (qt_stats, 0..) |n, i| {
        const name = qt_stat_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    if (missing) return error.NotCovered;
}
