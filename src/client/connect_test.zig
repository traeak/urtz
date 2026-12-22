//! src/client/connect.zig against code/client/cl_connect.c (built with its
//! functions and the client state renamed ref_* by test/connect_ref.c, its
//! bugs fixed as the Zig's header says): both run the same random scenarios
//! (test/connect_ref_stubs.c: every command, call and kind of packet, from
//! the server, others and cut short; ports over 32767; full reliable
//! commands; lists of missing files whole and broken; errors, gamestates
//! and packets in the middle of a call), and after every operation every
//! engine call and what it was handed, and cl, clc and cls must be the same.
//!
//! CONN_FUZZ=n runs n scenarios (50) of CONN_OPS operations (1000).  To
//! chase a failure: CONN_FIRST=k starts at scenario k, CONN_VERBOSE=1 names
//! each scenario, 2 each operation, 3 every call.
const std = @import("std");
const cast = @import("cast").cast;
comptime {
    _ = @import("connect.zig");
}

extern fn conn_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn conn_unmarked() ?[*:0]const u8;
extern var conn_stats: [4]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "cl_connect: Zig and C connect the same way" {
    const runs = envInt("CONN_FUZZ", 50);
    const nops = envInt("CONN_OPS", 1000);
    const first = envInt("CONN_FIRST", 0);
    const verbose = envInt("CONN_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d} seed {d}\n", .{ run, seed });
        const r = conn_run(seed, cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    std.debug.print("cl_connect: {d} scenarios, {d} operations the same ({d} packets, {d} connections made, {d} downloads)\n", .{ runs - first, conn_stats[0], conn_stats[1], conn_stats[2], conn_stats[3] });
    if (first == 0 and 50 <= runs) {
        if (conn_unmarked()) |path| {
            std.debug.print("no scenario took the path with \"{s}\"\n", .{path});
            return error.Uncovered;
        }
    }
}
