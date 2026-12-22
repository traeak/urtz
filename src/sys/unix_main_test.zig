//! src/sys/unix_main.zig, terminal.zig and events.zig against
//! code/unix/unix_main.c (renamed ref_* by test/sys_main_ref.c, its bugs fixed
//! as unix_main.zig's header says), on terminals, pipes and game modules that
//! test/sys_main_stubs.c makes.  What both call, return and print, and how they
//! leave the terminal, must be the same.
//!
//! UM_FUZZ (scenarios, 300), UM_OPS (operations in each, 80), UM_FIRST (the
//! first scenario) and UM_VERBOSE (1: the stats, 2: each operation, 3: each
//! call) are read from the environment.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("unix_main.zig");
}

extern fn um_run(seed: u32, nops: c_int, verbose: c_int, modules: *const [3][*:0]const u8, why: [*]u8, whylen: c_int) c_int;
extern fn um_stat_name(i: c_int) ?[*:0]const u8;
extern var um_stats: [160]c_int;

const dlls = @import("dlls");
/// one that is whole, one without vmMain, one without dllEntry
const modules = [3][*:0]const u8{ dlls.whole ++ "", dlls.nomain ++ "", dlls.noentry ++ "" };

export fn um_init() void {
    @import("terminal.zig").init();
}

export fn um_strip(dir: [*:0]const u8, result: [*]u8) void {
    const outside = @import("unix_main.zig").outsideBundle(std.mem.span(dir));
    @memcpy(result[0..outside.len], outside);
    result[outside.len] = 0;
}

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "sys/unix_main: Zig and C do the same" {
    const runs = envInt("UM_FUZZ", 300);
    const nops = envInt("UM_OPS", 80);
    const first = envInt("UM_FIRST", 0);
    const verbose = envInt("UM_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        // the trace of the last scenario only (2 and up)
        const v = if (run + 1 == runs or verbose < 2) verbose else 0;
        const r = um_run(seed, cast(c_int, nops), cast(c_int, v), &modules, &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 300 <= runs - first and 80 <= nops;
    var missing = false;
    for (um_stats, 0..) |n, i| {
        const name = um_stat_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    if (missing) return error.NotCovered;
}
