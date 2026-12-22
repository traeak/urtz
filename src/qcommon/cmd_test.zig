//! src/qcommon/cmd.zig and cvar.zig against code/qcommon/cmd.c and cvar.c
//! (built with their functions and state renamed ref_* by
//! test/qcommon_cmd_ref.c and qcommon_cvar_ref.c, their bugs fixed as the
//! Zig's headers say): both run the same random operations
//! (test/qcommon_cmd_stubs.c: text into the buffer and run, at its limits
//! exactly; lines tokenized, about MAX_STRING_TOKENS, 8191 characters and
//! past cmd_tokenized; commands added, removed and run, which look at their
//! arguments and from inside the buffer put more text in, run some now,
//! tokenize another line, remove themselves, set cvars and throw; configs
//! execed, vstr, +vstr/-vstr and wait; cvars made, set, latched, reset, with
//! every flag, from the console and the code, up to MAX_CVARS, written to the
//! config, as info strings and to the VMs at unaligned addresses; the console
//! commands for them, cvar_restart among them) and every engine call, the
//! results, errors and the state left behind must be the same: the buffer,
//! the tokens, the commands in their order, and every cvar with its links.
//! Errors are also thrown out of the middle of calls.
//!
//! What both sides could get wrong is checked by itself: every block from the
//! zone is held by a cvar or a command, and nothing holds a block that was
//! freed; no file is left read; each cvar on the list can be found by name.
//!
//! QC_FUZZ (scenarios, 60), QC_OPS (operations in each, 1000), QC_FIRST (the
//! first scenario) and QC_VERBOSE (1: the stats, 2: each operation, 3: each
//! call).
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("cmd.zig");
    _ = @import("cvar.zig");
}

extern fn cmd_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn cmd_stat_name(i: c_int) ?[*:0]const u8;
extern var cmd_stats: [96]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "cmd, cvar: Zig and C do the same" {
    const runs = envInt("QC_FUZZ", 60);
    const nops = envInt("QC_OPS", 1000);
    const first = envInt("QC_FIRST", 0);
    const verbose = envInt("QC_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        // the trace of the last scenario only (1 and up)
        const v = if (run + 1 == runs or verbose < 2) verbose else 0;
        const r = cmd_run(seed, cast(c_int, nops), cast(c_int, v), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 60 <= runs - first and 1000 <= nops;
    var missing = false;
    for (cmd_stats, 0..) |n, i| {
        const name = cmd_stat_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    if (missing) return error.NotCovered;
}
