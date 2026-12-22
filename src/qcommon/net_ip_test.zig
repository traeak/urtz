//! src/qcommon/net_ip.zig against code/qcommon/net_ip.c (its functions renamed
//! ref_* by test/qcommon_net_ip_ref.c, its bugs fixed as net_ip.zig's header
//! says), on a network made up by test/qcommon_net_ip_stubs.c: sockets that
//! can't be opened, a SOCKS server, packets from it and from elsewhere, local
//! addresses, cvars that change.  What both call and print must be the same.
//!
//! NI_FUZZ (scenarios, 100), NI_OPS (operations in each, 2000), NI_FIRST (the
//! first scenario) and NI_VERBOSE (1: the stats, 2: each operation, 3: each
//! call) are read from the environment.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("net_ip.zig");
}

extern fn ni_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn ni_stat_name(i: c_int) ?[*:0]const u8;
extern var ni_stats: [160]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "net_ip: Zig and C do the same" {
    const runs = envInt("NI_FUZZ", 100);
    const nops = envInt("NI_OPS", 2000);
    const first = envInt("NI_FIRST", 0);
    const verbose = envInt("NI_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        // the trace of the last scenario only (2 and up)
        const v = if (run + 1 == runs or verbose < 2) verbose else 0;
        const r = ni_run(seed, cast(c_int, nops), cast(c_int, v), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 100 <= runs - first and 2000 <= nops;
    var missing = false;
    for (ni_stats, 0..) |n, i| {
        const name = ni_stat_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    if (missing) return error.NotCovered;
}
