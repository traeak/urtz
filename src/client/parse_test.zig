//! src/client/parse.zig against code/client/cl_parse.c and cl_net_chan.c
//! (built with their functions and the client state renamed ref_* by
//! test/parse_ref.c, their bugs fixed as the Zig's header says): both run
//! the same random scenarios (test/parse_ref_stubs.c: a server writing
//! gamestates with systeminfo, serverinfo and compressed pure lists,
//! snapshots delta-compressed from frames the client may or may not have,
//! server commands and download blocks, with the engine's MSG_* calls, then
//! damaged; client packets to encode, server packets to decode; the
//! client's download, demo, sequence and packet state changing under
//! them), and after every operation cl, clc and cls byte for byte, every
//! engine call and print, the errors, the cvars, the message and what came
//! back must be the same.
//!
//! PARSE_FUZZ=n runs n scenarios (200) of PARSE_OPS operations (400).  To
//! chase a failure: PARSE_FIRST=k starts at scenario k, PARSE_VERBOSE=1
//! names each scenario, 2 each operation and every call.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");

comptime {
    _ = @import("parse.zig");
    _ = @import("msg"); // the engine's MSG_* and Huff_*
}

extern fn parse_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn parse_layout(i: c_int) usize;
extern var parse_stats: [8]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "client.h translates to the client's layout" {
    const want = [_]usize{
        @sizeOf(c.clientActive_t),
        @sizeOf(c.clientConnection_t),
        @sizeOf(c.clientStatic_t),
        @offsetOf(c.clientActive_t, "parseEntities"),
        @offsetOf(c.clientConnection_t, "netchan"),
        @offsetOf(c.clientConnection_t, "downloadTempName"),
        @offsetOf(c.clientConnection_t, "g_gametype"),
        @offsetOf(c.clientStatic_t, "realtime"),
        @sizeOf(c.clSnapshot_t),
        @sizeOf(c.msg_t),
        @offsetOf(c.clientActive_t, "outPackets"),
        @offsetOf(c.clientConnection_t, "demoplaying"),
    };
    for (want, 0..) |w, i| try std.testing.expectEqual(parse_layout(cast(c_int, i)), w);
}

test "cl_parse: Zig and C parse the same" {
    const runs = envInt("PARSE_FUZZ", 200);
    const nops = envInt("PARSE_OPS", 400);
    const first = envInt("PARSE_FIRST", 0);
    const verbose = envInt("PARSE_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d} seed {d}\n", .{ run, seed });
        const r = parse_run(seed, cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const s = parse_stats;
    std.debug.print("cl_parse: {d} scenarios, {d} operations the same ({d} errors; {d} snapshots, {d} gamestates, {d} compressed pure lists, {d} download writes, {d} packets encoded, {d} decoded)\n", .{ runs - first, s[0], s[1], s[2], s[3], s[5], s[4], s[6], s[7] });
}
