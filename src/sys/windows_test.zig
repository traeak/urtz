//! src/sys/windows.zig, windows_main.zig, windows_console.zig and events.zig
//! against code/win32/win_sys.c (renamed ref_* by test/sys_win_ref.c, its bugs
//! fixed as the headers of the Zig say), on the files, pipes and modules of
//! Windows, or Wine: zig build sys-windows -Dtarget=x86_64-windows-gnu -fwine.
//! What both call, return and print must be the same.
//!
//! SW_FUZZ (scenarios, 60), SW_OPS (operations in each, 200), SW_FIRST (the
//! first scenario) and SW_VERBOSE (1: the stats, 2: each operation, 3: each
//! call) are read from the environment.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("windows.zig");
    _ = @import("windows_main.zig");
}

extern fn sw_run(seed: u32, nops: c_int, verbose: c_int, last: c_int, modules: *const [3][*:0]const u8, why: [*]u8, whylen: c_int) c_int;
extern fn sw_stat_name(i: c_int) ?[*:0]const u8;
extern var sw_stats: [160]c_int;

const dlls = @import("dlls");
/// one that is whole, one without vmMain, one without dllEntry
const modules = [3][*:0]const u8{ dlls.whole ++ "", dlls.nomain ++ "", dlls.noentry ++ "" };

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "sys/windows: Zig and C do the same" {
    const runs = envInt("SW_FUZZ", 60);
    const nops = envInt("SW_OPS", 200);
    const first = envInt("SW_FIRST", 0);
    const verbose = envInt("SW_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        // the trace of the last scenario only (2 and up)
        const v = if (run + 1 == runs or verbose < 2) verbose else 0;
        const r = sw_run(seed, @intCast(nops), @intCast(v), @intFromBool(run + 1 == runs), &modules, &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 60 <= runs - first and 200 <= nops;
    var missing = false;
    for (sw_stats, 0..) |n, i| {
        const name = sw_stat_name(@intCast(i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    if (missing) return error.NotCovered;
}
