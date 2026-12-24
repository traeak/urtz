//! src/qcommon/files.zig, with code/qcommon/fs_varargs.c, against
//! code/qcommon/files.c (its functions renamed ref_* by
//! test/qcommon_files_ref.c, its bugs fixed as files.zig's header says).  Both
//! work on real files, in a temporary folder with games, folders and pk3 files
//! made up at random (test/qcommon_files_stubs.c): files opened, read, written,
//! listed and renamed, pure servers, missing pk3s, restarts with other games.
//! What both return, print and call must be the same, and what they leave.
//!
//! FQ_FUZZ (scenarios, 100), FQ_OPS (operations in each, 600), FQ_FIRST (the
//! first scenario) and FQ_VERBOSE (1: the stats, 2: each operation, 3: each
//! call) are read from the environment.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("files.zig");
    _ = @import("pk3");
}

extern fn fq_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn fq_hidden(why: [*]u8, whylen: c_int) c_int;
extern fn fq_stat_name(i: c_int) ?[*:0]const u8;
extern var fq_stats: [160]c_int;

test "FS_ReadHidden: the copies of a file behind the one that is found" {
    var why: [512]u8 = @splat(0);
    if (fq_hidden(&why, why.len) != 0) {
        std.debug.print("{s}\n", .{std.mem.sliceTo(&why, 0)});
        return error.Differs;
    }
}

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "files: Zig and C do the same" {
    const runs = envInt("FQ_FUZZ", 100);
    const nops = envInt("FQ_OPS", 600);
    const first = envInt("FQ_FIRST", 0);
    const verbose = envInt("FQ_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        // the trace of the last scenario only (2 and up)
        const v = if (run + 1 == runs or verbose < 2) verbose else 0;
        const r = fq_run(seed, cast(c_int, nops), cast(c_int, v), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 100 <= runs - first and 600 <= nops;
    var missing = false;
    for (fq_stats, 0..) |n, i| {
        const name = fq_stat_name(cast(c_int, i)) orelse continue;
        if (full and n == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            missing = true;
        }
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, n });
    }
    if (missing) return error.NotCovered;
}
