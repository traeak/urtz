//! src/sys/unix.zig against code/unix/unix_shared.c and linux_signals.c
//! (renamed ref_* by test/sys_unix_ref.c, their bugs fixed as unix.zig's header
//! says), on directories that test/sys_unix_stubs.c makes.  What both call,
//! return and print must be the same.
//!
//! SU_FUZZ (scenarios, 60), SU_OPS (operations in each, 300), SU_FIRST (the
//! first scenario) and SU_VERBOSE (1: the stats, 2: each operation, 3: each
//! call) are read from the environment.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("unix.zig");
}

extern fn su_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn su_hang(sig: c_int, how: c_int) c_int;
extern fn su_stat_name(i: c_int) ?[*:0]const u8;
extern var su_stats: [160]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "sys/unix: Zig and C do the same" {
    // print reads the environment the first time, which the scenarios change
    std.debug.print("", .{});
    const runs = envInt("SU_FUZZ", 60);
    const nops = envInt("SU_OPS", 300);
    const first = envInt("SU_FIRST", 0);
    const verbose = envInt("SU_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        // the trace of the last scenario only (2 and up)
        const v = if (run + 1 == runs or verbose < 2) verbose else 0;
        const r = su_run(seed, cast(c_int, nops), cast(c_int, v), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 60 <= runs - first and 300 <= nops;
    var missing = false;
    for (su_stats, 0..) |n, i| {
        const name = su_stat_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    if (missing) return error.NotCovered;
}

test "sys/unix: the game ends, whatever hangs" {
    const SIG = std.c.SIG;
    for ([_]SIG{ .HUP, .QUIT, .TERM }) |sig| {
        const s = cast(c_int, @backingInt(sig));
        try std.testing.expectEqual(40, su_hang(s, 0)); // asked twice, it ends in good order
        try std.testing.expectEqual(55, su_hang(s, 2)); // but not before the frame is over
        try std.testing.expectEqual(41, su_hang(s, 1)); // the driver hangs as it ends
        try std.testing.expectEqual(41, su_hang(s, 3)); // or the frame is never over
    }
    for ([_]SIG{ .SEGV, .ABRT }) |sig| {
        const s = cast(c_int, @backingInt(sig));
        try std.testing.expectEqual(40, su_hang(s, 0));
        try std.testing.expectEqual(41, su_hang(s, 1)); // a crash with something locked
    }
}
