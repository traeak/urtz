//! src/qcommon/net_chan.zig against code/qcommon/net_chan.c (built with its
//! functions and state renamed ref_* by test/qcommon_net_chan_ref.c, its bugs
//! fixed as the Zig's header says): both run the same random operations
//! (test/qcommon_net_chan_stubs.c: messages sent on channels, whole and in
//! fragments, and what was sent given back in order, again, out of order,
//! cut short, damaged, with headers made up, and whole messages of fragments
//! to the end of the buffers and past them; the loopback overrun and with
//! packets too long; addresses compared, written and read; packets sent to
//! every kind of address, through the packet delay, out of band and from the
//! VMs) and every engine call, the results, errors, the channels and the
//! loopback must be the same.  A message sent and read back must be the one
//! sent, and nothing may be written past a msg's maxsize.
//!
//! NC_FUZZ (scenarios, 60), NC_OPS (operations in each, 1000), NC_FIRST (the
//! first scenario) and NC_VERBOSE (1: the stats, 2: each operation, 3: each
//! call).
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("net_chan.zig");
    _ = @import("msg"); // the engine's MSG_* and Huff_*
}

extern fn nc_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn nc_stat_name(i: c_int) ?[*:0]const u8;
extern var nc_stats: [64]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "net_chan: Zig and C do the same" {
    const runs = envInt("NC_FUZZ", 60);
    const nops = envInt("NC_OPS", 1000);
    const first = envInt("NC_FIRST", 0);
    const verbose = envInt("NC_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        // the trace of the last scenario only (2 and up)
        const v = if (run + 1 == runs or verbose < 2) verbose else 0;
        const r = nc_run(seed, cast(c_int, nops), cast(c_int, v), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 60 <= runs - first and 1000 <= nops;
    var missing = false;
    for (nc_stats, 0..) |n, i| {
        const name = nc_stat_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    if (missing) return error.NotCovered;
}
