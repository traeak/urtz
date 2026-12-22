//! src/sound/codec.zig against the C it replaces (snd_codec.c,
//! snd_codec_wav.c and snd_codec_ogg.c, built with their globals renamed
//! ref_* by test/codec_ref.c): both run the same random scenarios
//! (test/codec_ref_stubs.c: an in-memory filesystem of loose and pk3
//! files, WAVs with every kind of header, damaged copies of the Ogg files
//! in src/sound/testdata, made with ffmpeg), loading and streaming sounds under many names, and
//! after every operation what came back, the info, the samples, what each
//! printed, every filesystem and zone call and the errors must be the same.
//! Neither may raise a fatal error or leave a file open or memory held.
//!
//! CODEC_FUZZ=n runs n scenarios (100).  SND_CORPUS=dir adds every .wav
//! and .ogg under dir (an extracted pk3, say) to each scenario's files.
//! To chase a failure: CODEC_FIRST=k starts at scenario k, CODEC_VERBOSE=1
//! names each scenario and prints errors, CODEC_VERBOSE=2 each operation
//! and what it printed.
const std = @import("std");
const cast = @import("cast").cast;
const codec = @import("codec.zig");

comptime {
    _ = codec;
}

const Digest = extern struct {
    ret: u32,
    info: u32,
    data: u32,
    prints: u32,
    trace: u32,
    err: u32,
    open: c_int,
    live: c_int,
    op: c_int,
};

extern fn codec_add_file(name: [*:0]const u8, data: [*]const u8, len: c_int, pk3: c_int) void;
extern fn codec_run(side: c_int, seed: u32, nops: c_int, out: [*]Digest) c_int;
extern fn codec_fatal_count() c_int;

const fixtures = .{
    .{ "music/mono22k.ogg", @embedFile("testdata/mono22k.ogg") },
    .{ "music/stereo44k.ogg", @embedFile("testdata/stereo44k.ogg") },
    .{ "sound/short11k.ogg", @embedFile("testdata/short11k.ogg") },
};

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

/// SND_CORPUS's .wav and .ogg files, as loose files and in a pk3 by turns.
fn addCorpus(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const ext = std.fs.path.extension(entry.basename);
        if (!std.ascii.eqlIgnoreCase(ext, ".wav") and !std.ascii.eqlIgnoreCase(ext, ".ogg")) continue;
        if (95 < entry.path.len) continue;
        const data = try entry.dir.readFileAlloc(io, entry.basename, gpa, .limited(64 << 20));
        defer gpa.free(data);
        codec_add_file(entry.path.ptr, data.ptr, cast(c_int, data.len), cast(c_int, count & 1));
        count += 1;
        if (900 <= count) break;
    }
    return count;
}

const NOPS = 300;

test "the codecs match snd_codec.c, snd_codec_wav.c and snd_codec_ogg.c" {
    const gpa = std.testing.allocator;
    inline for (fixtures, 0..) |f, i| codec_add_file(f[0], f[1].ptr, f[1].len, i & 1);
    var corpus: usize = 0;
    if (std.c.getenv("SND_CORPUS")) |dir| corpus = try addCorpus(gpa, std.testing.io, std.mem.span(dir));

    const ref = try gpa.alloc(Digest, NOPS);
    defer gpa.free(ref);
    const zig = try gpa.alloc(Digest, NOPS);
    defer gpa.free(zig);

    const runs = envInt("CODEC_FUZZ", 100);
    const first = envInt("CODEC_FIRST", 0);
    var ops: usize = 0;
    var loaded: usize = 0;
    var prints: usize = 0;
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 3);
        if (std.c.getenv("CODEC_VERBOSE") != null) std.debug.print("run {d} seed {d}\n", .{ run, seed });
        const n = codec_run(0, seed, NOPS, ref.ptr);
        const m = codec_run(1, seed, NOPS, zig.ptr);
        try std.testing.expectEqual(n, m);
        try std.testing.expect(0 <= n);
        for (ref[0..cast(usize, n)], zig[0..cast(usize, m)]) |a, b| {
            if (!std.meta.eql(a, b)) {
                std.debug.print("seed {d}, op {d}: C {any}\n                Zig {any}\n", .{ seed, a.op, a, b });
                return error.TestExpectedEqual;
            }
            if (a.open != 0 or a.live != 0) {
                std.debug.print("seed {d}, op {d}: {d} files open, {d} allocations held\n", .{ seed, a.op, a.open, a.live });
                return error.TestUnexpectedResult;
            }
            if (a.ret == 1) loaded += 1;
            if (a.prints != 0) prints += 1;
        }
        ops += cast(usize, n);
    }
    try std.testing.expectEqual(@as(c_int, 0), codec_fatal_count());
    std.debug.print("codecs: {d} scenarios, {d} operations the same ({d} loaded or opened, {d} printed; {d} corpus files)\n", .{ runs - first, ops, loaded, prints, corpus });
}
