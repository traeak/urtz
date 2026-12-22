//! src/client/ui.zig against code/client/cl_ui.c (built with its
//! functions and the client state renamed ref_* by test/ui_ref.c, its bugs
//! fixed as the Zig's header says): both run the same random scenarios
//! (test/ui_ref_stubs.c: the ui's system calls, every one of them, with
//! arguments good and bad pointing into a VM's memory; the server
//! browser's lists, their counts at their ends and waiting for the master,
//! and servercache.dat whole, short, the wrong size and with counts that
//! don't fit; the ui's loading, its commands and the CD key, with the
//! client's state changing under them), and after every operation cl, clc
//! and cls byte for byte, the CD key, the VM's memory, every engine call
//! and print and what it was handed, the errors, the cvars, the tokenized
//! command and what came back must be the same.  Every system call the C
//! handles must have succeeded somewhere.
//!
//! UI_FUZZ=n runs n scenarios (200) of UI_OPS operations (400).  To chase
//! a failure: UI_FIRST=k starts at scenario k, UI_VERBOSE=1 names each
//! scenario, 2 each operation and every call.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("ui.zig");
}

extern fn ui_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn ui_uncovered() c_int;
extern fn ui_unmarked() ?[*:0]const u8;
extern var ui_stats: [16]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "cl_ui: Zig and C answer the ui the same" {
    const runs = envInt("UI_FUZZ", 200);
    const nops = envInt("UI_OPS", 400);
    const first = envInt("UI_FIRST", 0);
    const verbose = envInt("UI_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d} seed {d}\n", .{ run, seed });
        const r = ui_run(seed, cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const s = ui_stats;
    std.debug.print("cl_ui: {d} scenarios, {d} operations the same ({d} errors; {d} servers added, {d} found already there, {d} removed, {d} refused by a list waiting for the master; {d} caches read whole, {d} with counts refused; {d} configstrings read, {d} restarts put off)\n", .{ runs - first, s[0], s[1], s[2], s[9], s[3], s[10], s[4], s[5], s[7], s[8] });
    if (first == 0 and 50 <= runs) {
        const missed = ui_uncovered();
        if (missed != -1) {
            std.debug.print("system call {d} never succeeded\n", .{missed});
            return error.Uncovered;
        }
        if (ui_unmarked()) |path| {
            std.debug.print("no scenario took the path with \"{s}\"\n", .{path});
            return error.Uncovered;
        }
    }
}
