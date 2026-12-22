//! src/client/cgame.zig against code/client/cl_cgame.c (built with its
//! functions and the client state renamed ref_* by test/cgame_ref.c, its
//! bugs fixed as the Zig's header says): both run the same random
//! scenarios (test/cgame_ref_stubs.c: the cgame's system calls, every one
//! of them, with arguments good and bad pointing into a VM's memory; server
//! commands for it to run, configstrings, big configstrings in pieces,
//! kills and chat; frames, demo playback and the cgame's loading, with the
//! client's state changing under them), and after every operation cl, clc
//! and cls byte for byte, the VM's memory, every engine call and print and
//! what it was handed, the errors, the cvars, the tokenized command and
//! what came back must be the same.  Every system call the C handles must
//! have succeeded somewhere.
//!
//! CGAME_FUZZ=n runs n scenarios (200) of CGAME_OPS operations (400).  To
//! chase a failure: CGAME_FIRST=k starts at scenario k, CGAME_VERBOSE=1
//! names each scenario, 2 each operation and every call.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("cgame.zig");
}

extern fn cgame_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn cgame_uncovered() c_int;
extern fn cgame_unmarked() ?[*:0]const u8;
extern var cgame_stats: [16]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "cl_cgame: Zig and C answer the cgame the same" {
    const runs = envInt("CGAME_FUZZ", 200);
    const nops = envInt("CGAME_OPS", 400);
    const first = envInt("CGAME_FIRST", 0);
    const verbose = envInt("CGAME_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d} seed {d}\n", .{ run, seed });
        const r = cgame_run(seed, cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const s = cgame_stats;
    std.debug.print("cl_cgame: {d} scenarios, {d} operations the same ({d} errors; {d} server commands run, {d} snapshots handed over, {d} demo reads, {d} frames, {d} kills and {d} team kills counted)\n", .{ runs - first, s[0], s[1], s[2], s[3], s[5], s[6], s[7], s[8] });
    if (first == 0 and 50 <= runs) {
        const missed = cgame_uncovered();
        if (missed != -1) {
            std.debug.print("system call {d} never succeeded\n", .{missed});
            return error.Uncovered;
        }
        if (cgame_unmarked()) |path| {
            std.debug.print("no scenario took the path with \"{s}\"\n", .{path});
            return error.Uncovered;
        }
    }
}
