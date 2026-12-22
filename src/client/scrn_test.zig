//! src/client/scrn.zig against code/client/cl_scrn.c (built with its
//! functions, globals and the client state renamed ref_* by
//! test/scrn_ref.c, its bug fixed as the Zig's header says): both run the
//! same random scenarios (test/scrn_ref_stubs.c: every drawing function with
//! places, sizes, colours and strings of every kind, NaN and huge included;
//! the debug graph fed and drawn under every graph cvar; the demo notice,
//! the clock and the spree; frames in every connection state, screen shape,
//! stereo or not, with and without the ui), and after every operation every
//! renderer and engine call and what it was handed (floats by their bits),
//! the errors, what came back, the graph's samples, the cvars and cl, clc
//! and cls byte for byte must be the same.
//!
//! SCRN_FUZZ=n runs n scenarios (200) of SCRN_OPS operations (600).  To
//! chase a failure: SCRN_FIRST=k starts at scenario k, SCRN_VERBOSE=1 names
//! each scenario, 2 each operation, 3 every call.
const std = @import("std");
const cast = @import("cast").cast;
const scrn = @import("scrn.zig");

export fn zig_scrn_values() *anyopaque {
    return @ptrCast(&scrn.values);
}
export fn zig_scrn_current() *c_int {
    return &scrn.current;
}

extern fn scrn_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn scrn_unmarked() ?[*:0]const u8;
extern var scrn_stats: [32]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "cl_scrn: Zig and C draw the same" {
    const runs = envInt("SCRN_FUZZ", 200);
    const nops = envInt("SCRN_OPS", 600);
    const first = envInt("SCRN_FIRST", 0);
    const verbose = envInt("SCRN_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d} seed {d}\n", .{ run, seed });
        const r = scrn_run(seed, cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const s = scrn_stats;
    std.debug.print("cl_scrn: {d} scenarios, {d} operations the same ({d} errors; {d} draws, {d} strings, {d} frames, {d} screens)\n", .{ runs - first, s[0], s[2], s[3], s[4 + 6], s[4 + 11], s[4 + 12] });
    if (first == 0 and 50 <= runs) {
        if (scrn_unmarked()) |path| {
            std.debug.print("no scenario took the path with \"{s}\"\n", .{path});
            return error.Uncovered;
        }
    }
}
