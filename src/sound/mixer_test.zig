//! src/sound/mixer.zig against the C it replaces (snd_dma.c, snd_dmahd.c
//! and the files they call, built with their globals renamed ref_* by
//! test/snd_ref.c): both run the same random scenarios through their
//! soundInterface_t (test/snd_ref_stubs.c: sounds and music made up from
//! their names, a clock, the device's ring), and after every operation
//! the device's ring, the sound clocks, the channels, the looping sounds,
//! the sounds (with their resampled data when they load), what each
//! printed, what each gave the video recorder and the errors must be the
//! same.  SND_FUZZ=n runs n scenarios (60); built ReleaseSafe whatever
//! the build's mode, as the mixing is most of the time.  To chase a
//! failure: SND_FIRST=k starts at scenario k, SND_VERBOSE=1 names each
//! scenario, SND_VERBOSE=2 each operation too.
const std = @import("std");
const cast = @import("cast").cast;
const mixer = @import("mixer.zig");

comptime {
    _ = mixer;
}

const Digest = extern struct {
    ring: u32,
    painted: c_int,
    soundtime: c_int,
    rawend: c_int,
    channels: u32,
    loops: u32,
    sounds: u32,
    prints: u32,
    avi: u32,
    err: u32,
    op: c_int,
};

extern fn snd_set_zig_state(channels: *anyopaque, loops: *anyopaque, numLoops: *c_int, loopSounds: *anyopaque, known: *anyopaque, numSfx: *c_int, allocated: *c_int) void;
extern fn snd_run(side: c_int, seed: u32, nops: c_int, out: [*]Digest) c_int;
extern var ref_g_voltable: [256]f32;

fn fuzzCount(default: usize) usize {
    const s = std.c.getenv("SND_FUZZ") orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

const NOPS = 400;

test "the mixer matches snd_dma.c and snd_dmahd.c" {
    snd_set_zig_state(&mixer.s_channels, &mixer.loop_channels, &mixer.numLoopChannels, &mixer.loopSounds, &mixer.s_knownSfx, &mixer.s_numSfx, &mixer.allocatedSoundMemory);
    const ref = try std.testing.allocator.alloc(Digest, NOPS + 2);
    defer std.testing.allocator.free(ref);
    const zig = try std.testing.allocator.alloc(Digest, NOPS + 2);
    defer std.testing.allocator.free(zig);

    var ops: usize = 0;
    var errors: usize = 0;
    var painted_ops: usize = 0;
    const runs = fuzzCount(60);
    const first: usize = if (std.c.getenv("SND_FIRST")) |s| std.fmt.parseInt(usize, std.mem.span(s), 10) catch 0 else 0;
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (std.c.getenv("SND_VERBOSE") != null) std.debug.print("run {d} seed {d}\n", .{ run, seed });
        const n = snd_run(0, seed, NOPS, ref.ptr);
        const m = snd_run(1, seed, NOPS, zig.ptr);
        try std.testing.expectEqual(n, m);
        for (ref[0..cast(usize, n)], zig[0..cast(usize, m)]) |a, b| {
            if (!std.meta.eql(a, b)) {
                std.debug.print("seed {d}, op {d}: C {any}\n                Zig {any}\n", .{ seed, a.op, a, b });
                return error.TestExpectedEqual;
            }
            if (a.err != 0) errors += 1;
            if (a.ring != 0) painted_ops += 1;
        }
        ops += cast(usize, n);
    }
    std.debug.print("mixer: {d} scenarios, {d} operations the same ({d} with the ring, {d} errors)\n", .{ runs, ops, painted_ops, errors });

    // the distance-volume curve, bit for bit (both sides have started)
    for (ref_g_voltable, mixer.voltable, 0..) |a, b, i| {
        if (@as(u32, @bitCast(a)) != @as(u32, @bitCast(b))) {
            std.debug.print("voltable[{d}]: C {e}, Zig {e}\n", .{ i, a, b });
            return error.TestExpectedEqual;
        }
    }
}

test "the ring is written in the device's format" {
    // 8-bit mono, which the C couldn't write: a full-scale left, silent
    // right pair is half scale in mono.
    var ring: [64]u8 = undefined;
    @memset(&ring, 0x55);
    const saved = mixer.dma;
    defer mixer.dma = saved;
    mixer.dma = .{ .channels = 1, .samples = 64, .submission_chunk = 1, .samplebits = 8, .speed = 22050, .buffer = &ring };
    try std.testing.expectEqual(@as(u8, 128 + 63), mixer.testTransfer(.{ .left = 32767 << 8, .right = 0 }, 3, 5)[3]);
    try std.testing.expectEqual(@as(u8, 0x55), ring[2]);
    try std.testing.expectEqual(@as(u8, 0x55), ring[8]);
}
