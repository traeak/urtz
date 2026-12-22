//! src/client/main.zig against code/client/cl_main.c (built with its
//! functions, cvars and the client state renamed ref_* by test/main_ref.c,
//! its bugs fixed as the Zig's header says): both run the same random
//! scenarios (test/main_ref_stubs.c: start, frames, the end, vid_restart
//! and the other commands, in every connection state; errors at any call;
//! odd frame rates, timescales and clocks), and after every operation every
//! engine call, what it was handed and the state it found, the cvars kept,
//! and cl, clc, cls and re must be the same.
//!
//! MAIN_FUZZ=n runs n scenarios (50) of MAIN_OPS operations (1000).  To
//! chase a failure: MAIN_FIRST=k starts at scenario k, MAIN_VERBOSE=1 names
//! each scenario, 2 each operation, 3 every call.
const std = @import("std");
const cast = @import("cast").cast;
const main = @import("main.zig");

export fn zig_main_reset() void {
    main.reset();
}

extern fn main_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn main_unmarked() ?[*:0]const u8;
extern var main_stats: [4]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "cl_main: Zig and C start, run and end the same way" {
    const runs = envInt("MAIN_FUZZ", 50);
    const nops = envInt("MAIN_OPS", 1000);
    const first = envInt("MAIN_FIRST", 0);
    const verbose = envInt("MAIN_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d} seed {d}\n", .{ run, seed });
        const r = main_run(seed, cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    std.debug.print("cl_main: {d} scenarios, {d} operations the same ({d} frames, {d} starts, {d} errors in the middle)\n", .{ runs - first, main_stats[0], main_stats[1], main_stats[2], main_stats[3] });
    if (first == 0 and 50 <= runs) {
        if (main_unmarked()) |path| {
            std.debug.print("no scenario took the path with \"{s}\"\n", .{path});
            return error.Uncovered;
        }
    }
}
