//! src/server/{net_chan,snapshot,world}.zig against code/server/sv_net_chan.c,
//! sv_snapshot.c and sv_world.c (built with their functions and the server's
//! state renamed ref_* by test/server_ref.c, their bugs fixed as the Zig's
//! headers say): both run the same random operations (test/
//! server_ref_stubs.c: entities linked and moved, areas, traces and point
//! contents, snapshots, messages in fragments, packets from clients, and
//! clients that ask for anything) on a made-up map, and every engine call,
//! what was written, the results, errors and the state left behind must be
//! the same.  Errors are also thrown out of the middle of calls.
//!
//! SV_FUZZ=n runs n scenarios (40) of SV_OPS operations (600).  To chase a
//! failure: SV_FIRST=k starts at scenario k and compares everything after
//! every operation, SV_VERBOSE=1 names each scenario, 2 each operation, 3
//! every call.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const world = @import("world.zig");

comptime {
    _ = world;
    _ = @import("snapshot.zig");
    _ = @import("net_chan.zig");
    _ = @import("msg"); // the engine's MSG_*
}

extern fn server_run(seed: u32, nops: c_int, verbose: c_int, often: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn server_layout(i: c_int) usize;
extern fn server_stat_name(i: c_int) ?[*:0]const u8;
extern var server_stats: [32]c_int;

export fn server_zig_sector(p: ?*const anyopaque) c_int {
    return world.sectorIndex(p);
}

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "server.h translates to the server's layout" {
    const want = [_]usize{
        @sizeOf(c.server_t),              @sizeOf(c.serverStatic_t),
        @sizeOf(c.client_t),              @offsetOf(c.server_t, "svEntities"),
        @offsetOf(c.server_t, "time"),    @offsetOf(c.client_t, "frames"),
        @offsetOf(c.client_t, "netchan"), @offsetOf(c.client_t, "demo_recording"),
        @offsetOf(c.client_t, "ghost"),   @sizeOf(c.sharedEntity_t),
        @sizeOf(c.netchan_buffer_t),      @sizeOf(c.trace_t),
    };
    for (want, 0..) |w, i| try std.testing.expectEqual(server_layout(cast(c_int, i)), w);
}

test "no byte takes more than two in a message" {
    // what snapshot.zig counts on when it fits commands into a message (the
    // C counts on the same, so comparing the two doesn't show it)
    var buffer: [64]u8 = undefined;
    for (0..256) |b| {
        var msg: c.msg_t = undefined;
        c.MSG_Init(&msg, &buffer, buffer.len);
        c.MSG_WriteByte(&msg, cast(c_int, b));
        try std.testing.expect(0 < msg.bit and msg.bit <= 16);
    }
}

test "sv_net_chan, sv_snapshot, sv_world: Zig and C do the same" {
    const runs = envInt("SV_FUZZ", 40);
    const nops = envInt("SV_OPS", 600);
    const first = envInt("SV_FIRST", 0);
    const verbose = envInt("SV_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        const r = server_run(seed, cast(c_int, nops), cast(c_int, verbose), @intFromBool(0 < first), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 40 <= runs - first and 600 <= nops;
    for (server_stats, 0..) |n, i| {
        const name = server_stat_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            return error.NotCovered;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
}
