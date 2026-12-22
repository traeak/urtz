//! src/server/main.zig and ccmds.zig against code/server/sv_main.c and
//! sv_ccmds.c (built with their functions, the server's state and its cvars
//! renamed ref_* by test/server_main_ref.c and server_ccmds_ref.c, their bugs
//! fixed as the Zig's headers say): both run the same random operations
//! (test/server_main_stubs.c: packets without a connection from a few
//! networks, rcon with good and bad passwords and odd spacing, at the rate
//! limits exactly, commands and floods of them to clients, the log, saved
//! positions, votes, heartbeats, pings, timeouts and frames; the operator's
//! commands, added by each side and run from its own table, on players found
//! by slot, name or auth, maps by part of a name, and server-side demos) and
//! every engine call, the results, errors and the state left behind must be
//! the same.  The engine's stubs tokenize other commands and use va() in the
//! middle of calls, as the game and the rest of the engine can.  The
//! formatting C (code/server/sv_varargs.c) is the Zig's, as in the game.
//! Errors are also thrown out of the middle of calls.
//!
//! What both sides could get wrong is checked by itself: nothing from the
//! network is an error, rcon runs nothing without the password, no more than
//! 3 replies go to one network in 2 seconds (MAX_INFO_RECEIPTS in all), no
//! client is left holding more commands than it can, and no file stays open
//! but each recorded client's demo, its own.
//!
//! SV_FUZZ, SV_OPS, SV_FIRST and SV_VERBOSE as in server_test.zig; with
//! SV_OFTEN set, everything is compared after every operation, not every 16th.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");

comptime {
    _ = @import("main.zig");
    _ = @import("ccmds.zig");
    _ = @import("msg"); // the engine's MSG_* and Huff_*
}

extern fn main_run(seed: u32, nops: c_int, verbose: c_int, often: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn main_stat_name(i: c_int) ?[*:0]const u8;
extern var main_stats: [160]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "sv_main: Zig and C do the same" {
    const runs = envInt("SV_FUZZ", 60);
    const nops = envInt("SV_OPS", 1000);
    const first = envInt("SV_FIRST", 0);
    const verbose = envInt("SV_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        const r = main_run(seed, cast(c_int, nops), cast(c_int, verbose), @intFromBool(0 < first), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 60 <= runs - first and 1000 <= nops;
    var missing = false;
    for (main_stats, 0..) |n, i| {
        const name = main_stat_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    if (missing) return error.NotCovered;
}
