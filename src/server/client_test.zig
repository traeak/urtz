//! src/server/client.zig against code/server/sv_client.c (built with its
//! functions and the server's state renamed ref_* by
//! test/server_client_ref.c, its bugs fixed as the Zig's header says): both
//! run the same random operations (test/server_client_stubs.c: challenges,
//! connections from a few addresses that get in each other's way, messages
//! as a client writes them and broken ones, floods of commands, downloads)
//! and every engine call, the results, errors and the state left behind must
//! be the same.  Errors are also thrown out of the middle of calls.
//!
//! What both sides could get wrong is checked by itself: nothing a client
//! sends is an error (which ends the game for everyone), files and memory
//! always belong to a client, no more than 4 messages wait for one, the
//! game gets no commands from a client that isn't in it, and the log no
//! lines that a client made up.
//!
//! SV_FUZZ, SV_OPS, SV_FIRST and SV_VERBOSE as in server_test.zig.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");

comptime {
    _ = @import("client.zig");
    _ = @import("msg"); // the engine's MSG_*
}

extern fn client_run(seed: u32, nops: c_int, verbose: c_int, often: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn client_stat_name(i: c_int) ?[*:0]const u8;
extern var client_stats: [64]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "sv_client: Zig and C do the same" {
    const runs = envInt("SV_FUZZ", 60);
    const nops = envInt("SV_OPS", 1000);
    const first = envInt("SV_FIRST", 0);
    const verbose = envInt("SV_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        const r = client_run(seed, cast(c_int, nops), cast(c_int, verbose), @intFromBool(0 < first), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 60 <= runs - first and 1000 <= nops;
    for (client_stats, 0..) |n, i| {
        const name = client_stat_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            return error.NotCovered;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
}
