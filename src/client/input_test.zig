//! src/client/input.zig against code/client/cl_input.c (built with its
//! functions, globals, the client state and the cvars it reads renamed
//! ref_* by test/input_ref.c, its bugs fixed as the Zig's header says):
//! both run the same random scenarios (test/input_ref_stubs.c: every key
//! command by name, with key numbers that repeat, pile up and come from the
//! console, and press and release times; mouse and joystick events; frames
//! of usercmds and packets, through every limit and every cvar the code
//! reads, set good and bad; the client's connection, demo, download,
//! sequence and packet state changing under them), and after every
//! operation cl, clc and cls byte for byte, the buttons, the cvars, every
//! engine call and print and what it was handed (the packets byte for
//! byte), the errors and what came back must be the same.
//!
//! INPUT_FUZZ=n runs n scenarios (200) of INPUT_OPS operations (600).  To
//! chase a failure: INPUT_FIRST=k starts at scenario k, INPUT_VERBOSE=1
//! names each scenario, 2 each operation and every call.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("input.zig");
    _ = @import("msg"); // the engine's MSG_* and Huff_*
}

extern fn input_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn input_unmarked() ?[*:0]const u8;
extern var input_stats: [16]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "cl_input: Zig and C make the same commands and packets" {
    const runs = envInt("INPUT_FUZZ", 200);
    const nops = envInt("INPUT_OPS", 600);
    const first = envInt("INPUT_FIRST", 0);
    const verbose = envInt("INPUT_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d} seed {d}\n", .{ run, seed });
        const r = input_run(seed, cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const s = input_stats;
    std.debug.print("cl_input: {d} scenarios, {d} operations the same ({d} errors; {d} key commands, {d} usercmds made, {d} packets sent)\n", .{ runs - first, s[0], s[1], s[4], s[2], s[3] });
    if (first == 0 and 50 <= runs) {
        if (input_unmarked()) |path| {
            std.debug.print("no scenario took the path with \"{s}\"\n", .{path});
            return error.Uncovered;
        }
    }
}
