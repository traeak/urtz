//! src/client/avi.zig against code/client/cl_avi.c (built with its
//! functions renamed ref_* by test/avi_ref.c, its bugs fixed as the Zig's
//! header says): both run the same random scenarios (test/avi_ref_stubs.c:
//! recordings opened, fed pictures and sound of every size, and closed, at
//! every frame rate, sound format and length of name; run past 2 GB; the
//! disk full at any write, files that won't open), and after every
//! operation every engine call and byte written, the errors, what came
//! back, the recording's state and the files must be the same.  Every
//! finished file is also read back as an AVI, and no file or block may be
//! left when there's no recording.
//!
//! AVI_FUZZ=n runs n scenarios (200) of AVI_OPS operations (600).  To chase
//! a failure: AVI_FIRST=k starts at scenario k, AVI_VERBOSE=1 names each
//! scenario, 2 each operation, 3 every call.
const std = @import("std");
const cast = @import("cast").cast;
const avi = @import("avi.zig");

export fn zig_avi_data() *anyopaque {
    return @ptrCast(&avi.afd);
}
export fn zig_avi_data_size() c_int {
    return @sizeOf(avi.FileData);
}
export fn zig_avi_pcm() *c_int {
    return &avi.bytesInBuffer;
}

extern fn avi_malloc(size: usize) callconv(.c) ?*anyopaque;
extern fn avi_free(p: ?*anyopaque) callconv(.c) void;
extern fn avi_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn avi_unmarked() ?[*:0]const u8;
extern var avi_stats: [16]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "cl_avi: Zig and C record the same" {
    avi.allocate = &avi_malloc;
    avi.free = &avi_free;
    const runs = envInt("AVI_FUZZ", 200);
    const nops = envInt("AVI_OPS", 600);
    const first = envInt("AVI_FIRST", 0);
    const verbose = envInt("AVI_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d} seed {d}\n", .{ run, seed });
        const r = avi_run(seed, cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const s = avi_stats;
    std.debug.print("cl_avi: {d} scenarios, {d} operations the same ({d} errors; {d} pictures, {d} sounds, {d} files read back)\n", .{ runs - first, s[0], s[1], s[2], s[4], s[3] });
    if (first == 0 and 50 <= runs) {
        if (avi_unmarked()) |path| {
            std.debug.print("no scenario took the path with \"{s}\"\n", .{path});
            return error.Uncovered;
        }
    }
}
