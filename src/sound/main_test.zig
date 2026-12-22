//! src/sound/main.zig against code/client/snd_main.c (built with its
//! globals renamed ref_* by test/sndmain_ref.c, its OpenAL branch
//! removed): both run the same random scenarios (test/sndmain_ref_stubs.c:
//! S_Init with sound on or off and a fake mixer that fails, or leaves a
//! function out; every S_* call, with and without the mixer; the play,
//! music, s_list, s_stop and s_info commands), and after every operation
//! what reached the mixer, the cvars, the commands and the codecs, what
//! was printed, the errors and the cvars each side holds must be the same.
const std = @import("std");
const cast = @import("cast").cast;
const main = @import("main.zig");

comptime {
    _ = main;
}

const Digest = extern struct { trace: u32, err: u32, vars: u32, op: c_int };

extern fn sndmain_run(side: c_int, seed: u32, nops: c_int, out: [*]Digest) c_int;

const NOPS = 400;

test "the sound entry points match snd_main.c" {
    var ref: [NOPS]Digest = undefined;
    var zig: [NOPS]Digest = undefined;
    var errors: usize = 0;
    var calls: usize = 0;
    const runs = 200;
    for (0..runs) |run| {
        const seed: u32 = cast(u32, run * 104729 + 11);
        _ = sndmain_run(0, seed, NOPS, &ref);
        _ = sndmain_run(1, seed, NOPS, &zig);
        for (ref, zig) |a, b| {
            if (!std.meta.eql(a, b)) {
                std.debug.print("seed {d}, op {d}: C {any}\n                Zig {any}\n", .{ seed, a.op, a, b });
                return error.TestExpectedEqual;
            }
            if (a.err != 0) errors += 1;
            if (a.trace != 0) calls += 1;
        }
    }
    std.debug.print("snd_main: {d} scenarios, {d} operations the same ({d} with calls, {d} errors)\n", .{ runs, runs * NOPS, calls, errors });
}
