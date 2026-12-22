//! src/client/servers.zig against code/client/cl_servers.c (built with its
//! functions, globals and the client state renamed ref_* by
//! test/servers_ref.c, its bugs fixed as the Zig's header says): both run
//! the same random scenarios (test/servers_ref_stubs.c: every command and
//! every call of the ui's; masters that answer, don't, or don't resolve;
//! lists, infos and statuses whole, cut short, broken and too long; full
//! and almost full lists; ping numbers out of range), and after every
//! operation every engine call and what it was handed, what came back, and
//! the pings, statuses and cls byte for byte must be the same.
//!
//! SRV_FUZZ=n runs n scenarios (50) of SRV_OPS operations (500).  To chase
//! a failure: SRV_FIRST=k starts at scenario k, SRV_VERBOSE=1 names each
//! scenario, 2 each operation, 3 every call.
const std = @import("std");
const cast = @import("cast").cast;
const servers = @import("servers.zig");

export fn zig_srv_pings(size: *c_int) *anyopaque {
    size.* = @sizeOf(@TypeOf(servers.pings));
    return &servers.pings;
}
export fn zig_srv_statuses(size: *c_int) *anyopaque {
    size.* = @sizeOf(@TypeOf(servers.statuses));
    return &servers.statuses;
}
export fn zig_srv_masters(size: *c_int) *anyopaque {
    size.* = @sizeOf(servers.Masters);
    return &servers.masters;
}

extern fn srv_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn srv_unmarked() ?[*:0]const u8;
extern var srv_stats: [8]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "cl_servers: Zig and C find the same servers" {
    const runs = envInt("SRV_FUZZ", 50);
    const nops = envInt("SRV_OPS", 500);
    const first = envInt("SRV_FIRST", 0);
    const verbose = envInt("SRV_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d} seed {d}\n", .{ run, seed });
        const r = srv_run(seed, cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    std.debug.print("cl_servers: {d} scenarios, {d} operations the same ({d} packets)\n", .{ runs - first, srv_stats[0], srv_stats[1] });
    if (first == 0 and 50 <= runs) {
        if (srv_unmarked()) |path| {
            std.debug.print("no scenario took the path with \"{s}\"\n", .{path});
            return error.Uncovered;
        }
    }
}
