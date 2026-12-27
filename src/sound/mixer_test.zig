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

// ---- s_headphones, which the C doesn't have --------------------------------------

extern fn snd_stage(speed: c_int, samples: c_int) void;
extern fn snd_clock(msec: c_int, dmapos: c_int) void;
extern fn Cvar_Set(name: [*:0]const u8, value: [*:0]const u8) void;

const vec3 = [3]f32;
const ahead = [3]vec3{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };

/// The mixer with one sound, and a device that plays what it mixes
const Stage = struct {
    const ring = 65536;
    const step = 1024; // pairs from one mix to the next

    si: mixer.SoundInterface = undefined,
    speed: c_int,
    played: usize = 0,
    out: std.ArrayListUnmanaged([2]i16) = .empty,
    data: []i16,

    /// `sound`: length samples of treble, then of bass
    fn init(speed: c_int, on: bool, sound: []i16) !Stage {
        snd_stage(speed, ring);
        Cvar_Set("s_headphones", if (on) "1" else "0");
        var stage: Stage = .{ .speed = speed, .data = sound };
        // (the clock is kept from one start to the next, as in the C)
        mixer.gst_buffers = 0;
        mixer.gst_oldsamplepos = 0;
        mixer.mix_lastsoundtime = 0;
        mixer.mix_lastTime = 0;
        try std.testing.expect(mixer.S_Base_Init(&stage.si) != 0);
        mixer.s_soundMuted = 0;
        mixer.loopSounds = std.mem.zeroes(@TypeOf(mixer.loopSounds));
        mixer.s_knownSfx[0] = std.mem.zeroes(mixer.Sfx);
        mixer.s_knownSfx[0].soundData = sound.ptr;
        mixer.s_knownSfx[0].soundLength = cast(c_int, sound.len / 2);
        mixer.s_knownSfx[0].inMemory = 1;
        mixer.s_numSfx = 1;
        return stage;
    }

    fn deinit(stage: *Stage) void {
        stage.si.StopAllSounds.?();
        mixer.s_knownSfx[0] = std.mem.zeroes(mixer.Sfx); // whose memory isn't the mixer's
        stage.si.Shutdown.?();
        stage.out.deinit(std.testing.allocator);
    }

    /// Mixes for this listener, then plays up to the next mix
    fn mix(stage: *Stage, axis: *const [3]vec3, water: bool) !void {
        stage.played += step;
        snd_clock(cast(c_int, stage.played * 1000 / cast(usize, stage.speed)), cast(c_int, stage.played * 2 % ring));
        stage.si.Respatialize.?(0, &.{ 0, 0, 0 }, axis, @intFromBool(water));
        stage.si.Update.?();
        const buffer: [*]align(1) const i16 = @ptrCast(mixer.dma.buffer.?);
        for (0..step) |i| {
            const at = (stage.played + i) * 2 % ring;
            try stage.out.append(std.testing.allocator, .{ buffer[at], buffer[at + 1] });
        }
    }
};

/// What is heard of a sound once it plays, from `from`
fn hearFrom(speed: c_int, on: bool, water: bool, from: vec3, sound: []i16) ![][2]i16 {
    var stage = try Stage.init(speed, on, sound);
    defer stage.deinit();
    stage.si.StartSound.?(&from, 1, 0, 0);
    for (0..24) |_| try stage.mix(&ahead, water);
    return stage.out.toOwnedSlice(std.testing.allocator);
}

fn noise(length: usize) ![]i16 {
    const sound = try std.testing.allocator.alloc(i16, length * 2);
    var random = std.Random.DefaultPrng.init(1);
    for (sound[0..length]) |*s| s.* = random.random().intRangeAtMost(i16, -8000, 8000);
    @memset(sound[length..], 0);
    return sound;
}

/// The power of one ear between two frequencies, in dB
fn power(heard: []const [2]i16, ear: usize, speed: f64, low: f64, high: f64) f64 {
    const size = 512;
    var sum: f64 = 0;
    var n: usize = 0;
    while ((n + 1) * size <= heard.len) : (n += 1) {
        var k: f64 = @ceil(low * size / speed);
        while (k * speed / size < high) : (k += 3) {
            var re: f64 = 0;
            var im: f64 = 0;
            for (heard[n * size ..][0..size], 0..) |pair, i| {
                const x = cast(f64, i);
                const window = 0.5 - 0.5 * @cos(2 * std.math.pi * x / size);
                re += cast(f64, pair[ear]) * window * @cos(2 * std.math.pi * k * x / size);
                im += cast(f64, pair[ear]) * window * @sin(2 * std.math.pi * k * x / size);
            }
            sum += re * re + im * im;
        }
    }
    return 10 * std.math.log10(sum + 1e-9);
}

/// By how many samples the right ear hears it later than the left
fn later(heard: []const [2]i16) i64 {
    var best: f64 = -1;
    var at: i64 = 0;
    var by: i64 = -60;
    while (by <= 60) : (by += 1) {
        var sum: f64 = 0;
        for (100..heard.len - 100) |i| sum += cast(f64, heard[i][0]) * cast(f64, heard[cast(usize, cast(i64, i) + by)][1]);
        if (best < sum) {
            best = sum;
            at = by;
        }
    }
    return at;
}

const middle = 4096; // where the noise is under way

extern fn S_HowLoud(entity: c_int, entchannel: c_int, from: *vec3) f32;

test "how loud a sound is, for the hints on the screen" {
    const sound = try noise(200000);
    defer std.testing.allocator.free(sound);
    var stage = try Stage.init(44100, false, sound);
    defer stage.deinit();
    try stage.mix(&.{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, false);
    var from: vec3 = undefined;
    try std.testing.expectEqual(0, S_HowLoud(3, 5, &from)); // none yet
    var before: f32 = 2;
    for ([_]f32{ 100, 500, 900, 1700 }, 3..) |far, entity| {
        const e = cast(c_int, entity);
        stage.si.StartSound.?(&.{ 0, far, 0 }, e, 5, 0);
        const loud = S_HowLoud(e, 5, &from);
        try std.testing.expect(loud < before);
        try std.testing.expectEqual(far, from[1]);
        before = loud;
        try std.testing.expectEqual(0, S_HowLoud(e, 2, &from)); // another channel
    }
    try std.testing.expectEqual(0, before); // past where it can be heard
    // recorded quieter, as silenced shots are
    stage.si.StartSound.?(&.{ 0, 300, 0 }, 8, 5, 0);
    const loud = S_HowLoud(8, 5, &from);
    for (sound) |*s| s.* = @divTrunc(s.*, 6);
    const silenced = S_HowLoud(8, 5, &from);
    try std.testing.expect(0 < silenced and silenced + 0.4 < loud);
    stage.si.StartSound.?(&.{ 0, 100, 0 }, 0, 5, 0); // the listener's own
    try std.testing.expectEqual(0, S_HowLoud(0, 5, &from));
}

extern fn S_SoundName(sfx: c_int) [*:0]const u8;

test "a sound's file, for the hints on the screen" {
    const sound = try noise(2000);
    defer std.testing.allocator.free(sound);
    var stage = try Stage.init(44100, false, sound);
    defer stage.deinit();
    const name = "sound/player/male/breathin1.wav";
    @memcpy(mixer.s_knownSfx[0].soundName[0..name.len], name);
    try std.testing.expectEqualStrings(name, std.mem.span(S_SoundName(0)));
    for ([_]c_int{ -1, 1, 1 << 30 }) |none| try std.testing.expectEqualStrings("", std.mem.span(S_SoundName(none)));
}

test "headphones: a sound from the left is louder and earlier at the left ear, at any rate" {
    const sound = try noise(20000);
    defer std.testing.allocator.free(sound);
    for ([_]c_int{ 22050, 44100, 48000 }) |speed| {
        const left = try hearFrom(speed, true, false, .{ 0, 500, 0 }, sound);
        defer std.testing.allocator.free(left);
        const right = try hearFrom(speed, true, false, .{ 0, -500, 0 }, sound);
        defer std.testing.allocator.free(right);
        const part = left[middle..][0..8192];
        const rate = cast(f64, speed);
        try std.testing.expect(power(part, 1, rate, 2000, 8000) + 8 < power(part, 0, rate, 2000, 8000));
        // about 0.7 ms
        const by = cast(f64, later(part)) / rate * 1000;
        try std.testing.expect(0.5 < by and by < 0.9);
        // and from the right just the other way round
        for (left, right) |l, r| try std.testing.expectEqual([2]i16{ l[1], l[0] }, r);
    }
}

test "headphones: ahead, behind and above sound different, not just louder" {
    const sound = try noise(20000);
    defer std.testing.allocator.free(sound);
    var treble: [3]f64 = undefined;
    var high: [3]f64 = undefined;
    for ([_]vec3{ .{ 500, 0, 0 }, .{ -500, 0, 0 }, .{ 350, 0, 350 } }, 0..) |from, i| {
        const heard = try hearFrom(44100, true, false, from, sound);
        defer std.testing.allocator.free(heard);
        const part = heard[middle..][0..8192];
        const base = power(part, 0, 44100, 500, 2000);
        treble[i] = power(part, 0, 44100, 3000, 6000) - base;
        high[i] = power(part, 0, 44100, 6000, 8000) - base;
        try std.testing.expect(@abs(power(part, 0, 44100, 500, 16000) - power(part, 1, 44100, 500, 16000)) < 0.5);
    }
    try std.testing.expect(treble[1] + 2 < treble[0]); // duller behind
    try std.testing.expect(high[0] + 6 < high[2]); // the notch ahead goes with height
}

test "headphones: turning makes no clicks" {
    // a tone going round and round, which the listener turns under
    const period = 100;
    const sound = try std.testing.allocator.alloc(i16, period * 40);
    defer std.testing.allocator.free(sound);
    for (sound, 0..) |*s, i| s.* = if (i < period * 20) cast(i16, 8000 * @sin(2 * std.math.pi * cast(f64, i) / period)) else 0;
    var stage = try Stage.init(44100, true, sound);
    defer stage.deinit();
    var steady: i32 = 0;
    var turning: i32 = 0;
    for (0..200) |n| {
        const angle = if (n < 100) 1 else 1 + cast(f32, n - 100) * 0.12; // a turn in 1.2 s
        const s = @sin(angle);
        const c = @cos(angle);
        stage.si.ClearLoopingSounds.?(0);
        stage.si.AddLoopingSound.?(5, &.{ 300, 0, 0 }, &.{ 0, 0, 0 }, 0);
        const from = stage.out.items.len;
        try stage.mix(&.{ .{ c, s, 0 }, .{ -s, c, 0 }, .{ 0, 0, 1 } }, false);
        if (n < 20) continue;
        for (stage.out.items[from - 2 ..][0..Stage.step], stage.out.items[from - 1 ..][0..Stage.step], stage.out.items[from..][0..Stage.step]) |a, b, c2| {
            for (a, b, c2) |x, y, z| {
                const bend = cast(i32, @abs(@as(i32, x) - 2 * @as(i32, y) + z));
                if (n < 100) steady = @max(steady, bend) else turning = @max(turning, bend);
            }
        }
    }
    try std.testing.expect(0 < steady);
    if (steady * 3 < turning) {
        std.debug.print("bends: {d} still, {d} turning\n", .{ steady, turning });
        return error.Clicks;
    }
}

test "headphones: your own sounds stay as they are, and water keeps the bass" {
    const sound = try noise(20000);
    defer std.testing.allocator.free(sound);
    var own: [2][][2]i16 = undefined;
    for (&own, [_]bool{ false, true }) |*o, on| {
        var stage = try Stage.init(44100, on, sound);
        defer stage.deinit();
        stage.si.StartSound.?(null, 0, 0, 0);
        for (0..24) |_| try stage.mix(&ahead, false);
        o.* = try stage.out.toOwnedSlice(std.testing.allocator);
    }
    defer for (own) |o| std.testing.allocator.free(o);
    try std.testing.expectEqualSlices([2]i16, own[0], own[1]);
    try std.testing.expect(0 < power(own[0][middle..][0..8192], 0, 44100, 500, 2000));

    // only the treble is noise here
    const air = try hearFrom(44100, true, false, .{ 100, 0, 0 }, sound);
    defer std.testing.allocator.free(air);
    const water = try hearFrom(44100, true, true, .{ 100, 0, 0 }, sound);
    defer std.testing.allocator.free(water);
    try std.testing.expect(power(water[middle..][0..8192], 0, 44100, 500, 8000) + 12 < power(air[middle..][0..8192], 0, 44100, 500, 8000));
}

extern var snd_odd_rate: c_int;

test "music with nothing in it to play is stopped, not looked for forever" {
    const sound = try noise(100);
    defer std.testing.allocator.free(sound);
    var stage = try Stage.init(44100, false, sound);
    defer stage.deinit();
    Cvar_Set("s_musicvolume", "1");
    defer Cvar_Set("s_musicvolume", "0");
    for ([_][*:0]const u8{ "music/nothing.wav", "music/24bit.wav" }) |name| {
        stage.si.StartBackgroundTrack.?(name, name);
        try std.testing.expect(mixer.s_backgroundStream != null);
        try stage.mix(&ahead, false);
        try std.testing.expectEqual(null, mixer.s_backgroundStream);
    }
    // what can be played goes round
    stage.si.StartBackgroundTrack.?("music/a.wav", "music/a.wav");
    for (0..400) |_| try stage.mix(&ahead, false);
    try std.testing.expect(mixer.s_backgroundStream != null);
}

test "a sound whose memory is taken while it plays falls silent" {
    const sound = try noise(200_000);
    defer std.testing.allocator.free(sound);
    defer Cvar_Set("dmaHD_mixer", "10");
    for ([_][*:0]const u8{ "10", "11", "20", "21", "30" }) |kind| {
        var stage = try Stage.init(44100, false, sound);
        defer stage.deinit();
        Cvar_Set("dmaHD_mixer", kind);
        stage.si.StartLocalSound.?(0, 1);
        for (0..3) |_| try stage.mix(&ahead, false);
        var loud = false;
        for (stage.out.items) |s| loud = loud or s[0] != 0;
        try std.testing.expect(loud);
        mixer.s_knownSfx[0].soundData = null;
        // (a fifth of a second was mixed ahead)
        for (0..12) |_| try stage.mix(&ahead, false);
        for (stage.out.items[stage.out.items.len - Stage.step ..]) |s| try std.testing.expectEqual([2]i16{ 0, 0 }, s);
    }
}

test "starting the sound again and again keeps nothing of before" {
    snd_stage(44100, Stage.ring);
    var si: mixer.SoundInterface = undefined;
    var first: [2]c_int = undefined;
    var buf: [32]u8 = undefined;
    for (0..50) |round| {
        try std.testing.expect(mixer.S_Base_Init(&si) != 0);
        si.BeginRegistration.?();
        for (0..100) |i| _ = si.RegisterSound.?(try std.fmt.bufPrintSentinel(&buf, "sound/again/{d}.wav", .{i}, 0), 0);
        const now = [2]c_int{ mixer.s_numSfx, mixer.allocatedSoundMemory };
        if (round == 0) first = now;
        try std.testing.expectEqual(first, now);
        try std.testing.expect(100 < now[0] and 0 < now[1]);
        si.StartLocalSound.?(1, 1);
        si.Shutdown.?();
        try std.testing.expectEqual([2]c_int{ 0, 0 }, [2]c_int{ mixer.s_numSfx, mixer.allocatedSoundMemory });
        for (&mixer.s_channels) |*ch| try std.testing.expectEqual(null, ch.thesfx);
    }
}

test "a sound at a rate that can't be is refused, not written past its memory" {
    const sound = try noise(100);
    defer std.testing.allocator.free(sound);
    var stage = try Stage.init(44100, false, sound);
    defer stage.deinit();
    defer snd_odd_rate = -99;
    var refused: usize = 0;
    var name: [32]u8 = undefined;
    const rates = [_]c_int{ 0, -1, -44100, 1, 3, 11025, std.math.maxInt(c_int) };
    for (rates, 0..) |rate, i| for (0..6) |k| {
        snd_odd_rate = rate;
        const handle = stage.si.RegisterSound.?(try std.fmt.bufPrintSentinel(&name, "sound/odd/r{d}_{d}.wav", .{ i, k }, 0), 0);
        const sfx = &mixer.s_knownSfx[cast(usize, mixer.s_numSfx - 1)];
        _ = handle;
        if (sfx.defaultSound != 0) {
            try std.testing.expectEqual(null, sfx.soundData);
            refused += @intFromBool(0 < rate);
        } else {
            try std.testing.expect(0 < rate and sfx.soundData != null);
            std.c.free(sfx.soundData);
        }
        sfx.* = std.mem.zeroes(mixer.Sfx);
        mixer.s_numSfx = 1;
    };
    // some of the long ones at a sample a second were too long
    try std.testing.expect(0 < refused and refused < 4 * 6);
}
