//! src/client/cinematic.zig against code/client/cl_cin.c (built with its
//! globals renamed ref_* by test/cin_ref.c, its bugs fixed as the Zig's
//! header says): both run the same random scenarios (test/cin_ref_stubs.c:
//! RoQ files, whole, damaged and made up, played, run, drawn, uploaded,
//! stopped and closed through every CIN_* and SCR_* call and the
//! "cinematic" command, with the client state, the card's limits, the
//! clock and the cvars changing under them), and after every operation
//! what was drawn, uploaded and played, every filesystem call, what was
//! printed, the errors, what came back, the client state, s_rawend, the
//! clock and the files open must be the same.
//!
//! CIN_FUZZ=n runs n scenarios (400).  CIN_CORPUS=dir adds every .roq
//! under dir to the fixtures.  To chase a failure: CIN_FIRST=k starts at
//! scenario k, CIN_VERBOSE=1 names each scenario, 2 each operation and
//! what it did.
const std = @import("std");
const cast = @import("cast").cast;
const cinematic = @import("cinematic.zig");

comptime {
    _ = cinematic;
}

export fn cin_zig_reset() void {
    cinematic.testReset();
}

const Digest = extern struct { trace: u32, err: u32, ret: c_int, state: c_int, rawend: c_int, clock: c_int, open: c_int, op: c_int };

extern fn cin_add_fixture(name: [*:0]const u8, data: [*]const u8, len: c_int) void;
extern fn cin_run(side: c_int, seed: u32, nops: c_int, out: [*]Digest) c_int;
extern fn cin_set_verbose(v: c_int) void;

// made with ffmpeg's roqvideo and roq_dpcm encoders
const fixtures = .{
    .{ "mono32x48.roq", @embedFile("testdata/mono32x48.roq") },
    .{ "mono512.roq", @embedFile("testdata/mono512.roq") },
    .{ "silent128x64.roq", @embedFile("testdata/silent128x64.roq") },
    .{ "silent512x256.roq", @embedFile("testdata/silent512x256.roq") },
    .{ "stereo256.roq", @embedFile("testdata/stereo256.roq") },
};

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

fn addCorpus(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(entry.basename), ".roq")) continue;
        if (95 < entry.path.len) continue;
        const data = try entry.dir.readFileAlloc(io, entry.basename, gpa, .limited(64 << 20));
        defer gpa.free(data);
        cin_add_fixture(entry.path.ptr, data.ptr, cast(c_int, data.len));
        count += 1;
    }
    return count;
}

const NOPS = 300;

test "the cinematics match cl_cin.c" {
    const gpa = std.testing.allocator;
    inline for (fixtures) |f| cin_add_fixture(f[0], f[1].ptr, f[1].len);
    var corpus: usize = 0;
    if (std.c.getenv("CIN_CORPUS")) |dir| corpus = try addCorpus(gpa, std.testing.io, std.mem.span(dir));
    cin_set_verbose(cast(c_int, envInt("CIN_VERBOSE", 0)));

    const ref = try gpa.alloc(Digest, NOPS);
    defer gpa.free(ref);
    const zig = try gpa.alloc(Digest, NOPS);
    defer gpa.free(zig);

    const runs = envInt("CIN_FUZZ", 400);
    const first = envInt("CIN_FIRST", 0);
    var draws: usize = 0;
    var errors: usize = 0;
    var played: usize = 0;
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 6271 + 5);
        if (std.c.getenv("CIN_VERBOSE") != null) std.debug.print("run {d} seed {d}\n", .{ run, seed });
        _ = cin_run(0, seed, NOPS, ref.ptr);
        if (std.c.getenv("CIN_VERBOSE") != null) std.debug.print("-- zig\n", .{});
        _ = cin_run(1, seed, NOPS, zig.ptr);
        if (ref[NOPS - 1].open != 0) {
            std.debug.print("run {d} seed {d}: {d} files open after CIN_CloseAllVideos\n", .{ run, seed, ref[NOPS - 1].open });
            return error.TestUnexpectedResult;
        }
        for (ref, zig) |a, b| {
            if (!std.meta.eql(a, b)) {
                std.debug.print("run {d} seed {d}, op {d}: C {any}\n                Zig {any}\n", .{ run, seed, a.op, a, b });
                return error.TestExpectedEqual;
            }
            if (a.err != 0) errors += 1;
            if (a.trace != 0) draws += 1;
            if (0 <= a.ret) played += 1;
        }
    }
    std.debug.print("cinematics: {d} scenarios, {d} operations the same ({d} with calls, {d} errors; {d} corpus files)\n", .{ runs - first, (runs - first) * NOPS, draws, errors, corpus });
    _ = &played;
}
