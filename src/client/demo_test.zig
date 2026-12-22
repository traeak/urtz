//! src/client/demo.zig against code/client/cl_demo.c (built with its
//! functions and the client state renamed ref_* by test/demo_ref.c, its bugs
//! fixed as the Zig's header says): both run the same random scenarios
//! (test/demo_ref_stubs.c: every command and call; demos whole, cut short at
//! any byte, with lengths below zero, too long or that don't match; names
//! long, short, taken and with slashes; the next demo started from within
//! the one that ended), and after every operation every engine call and what
//! it was handed, every byte written, and cl, clc and cls must be the same,
//! with no file left open but the one in clc.
//!
//! DEMO_FUZZ=n runs n scenarios (50) of DEMO_OPS operations (500).  To chase
//! a failure: DEMO_FIRST=k starts at scenario k, DEMO_VERBOSE=1 names each
//! scenario, 2 each operation, 3 every call.
const std = @import("std");
const cast = @import("cast").cast;
comptime {
    _ = @import("demo.zig");
}

extern fn demo_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn demo_unmarked() ?[*:0]const u8;
extern var demo_stats: [4]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "cl_demo: Zig and C record and play the same demos" {
    const runs = envInt("DEMO_FUZZ", 50);
    const nops = envInt("DEMO_OPS", 500);
    const first = envInt("DEMO_FIRST", 0);
    const verbose = envInt("DEMO_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d} seed {d}\n", .{ run, seed });
        const r = demo_run(seed, cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    std.debug.print("cl_demo: {d} scenarios, {d} operations the same ({d} demos played, {d} messages read, {d} recordings)\n", .{ runs - first, demo_stats[0], demo_stats[1], demo_stats[2], demo_stats[3] });
    if (first == 0 and 50 <= runs) {
        if (demo_unmarked()) |path| {
            std.debug.print("no scenario took the path with \"{s}\"\n", .{path});
            return error.Uncovered;
        }
    }
}
