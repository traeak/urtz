//! Compares game.zig with code/server/sv_game.c (renamed by
//! test/server_game_ref.c): every system call a game can make, with arguments
//! good and bad, and the game's loading, restart and end, through the engine,
//! the server and the bot library in test/server_game_stubs.c.  SV_FUZZ=n
//! scenarios (from SV_FIRST) of SV_OPS operations; SV_VERBOSE=1 prints what was
//! tested, 2 every operation, 3 every call.
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    _ = @import("game.zig");
}

const botroutes = @import("botroutes.zig");

fn noEntities() callconv(.c) [*c]u8 {
    return null;
}

extern fn game_run(seed: c_uint, ops: c_int, verbose: c_int, why: [*]u8, why_len: c_int) c_int;
extern fn game_stat_name(i: c_int) ?[*:0]const u8;
extern fn game_uncovered() ?[*:0]const u8;
extern var game_stats: [64]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "sv_game: Zig and C do the same" {
    const runs = envInt("SV_FUZZ", 60);
    const nops = envInt("SV_OPS", 2000);
    const first = envInt("SV_FIRST", 0);
    const verbose = envInt("SV_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    botroutes.entities = noEntities; // (the C doesn't look for other route files)
    for (first..runs) |run| {
        if (0 < verbose) std.debug.print("scenario {d}\n", .{run});
        const r = game_run(cast(c_uint, run * 7919 + 1), cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const full = 60 <= runs - first and 2000 <= nops;
    var i: usize = 0;
    while (game_stat_name(cast(c_int, i))) |name| : (i += 1) {
        if (0 < verbose) std.debug.print("{s}: {d}\n", .{ name, game_stats[i] });
        if (full and game_stats[i] == 0) {
            std.debug.print("never tested: {s}\n", .{name});
            return error.NotCovered;
        }
    }
    if (full) if (game_uncovered()) |name| {
        std.debug.print("never answered: {s}\n", .{name});
        return error.NotCovered;
    };
}

test {
    _ = botroutes;
}
