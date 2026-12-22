//! The MD5 of a file, as the client's GUID (cl_guid) is made: Zig
//! replacement for code/qcommon/md5.c, on std.crypto's MD5.
//!
//! Exports Com_MD5File with the C ABI and the output of the C: the
//! upper-case hex digest of prefix followed by the file's first length
//! bytes (the whole file when length is 0 or more than it has), in a
//! static buffer, or "" when the file is missing or empty.  The reading
//! keeps the C's quirk: a read shorter than the 2048-byte buffer ends it.
const std = @import("std");
const cast = @import("cast").cast;

extern fn FS_SV_FOpenFileRead(filename: [*:0]const u8, fp: *c_int) c_int;
extern fn FS_Read2(buffer: ?*anyopaque, len: c_int, f: c_int) c_int;
extern fn FS_FCloseFile(f: c_int) void;

var final: [33]u8 = @splat(0);

pub export fn Com_MD5File(fn_: [*:0]const u8, length_in: c_int, prefix: ?[*]const u8, prefix_len: c_int) [*:0]u8 {
    final[0] = 0;
    var f: c_int = 0;
    const filelen = FS_SV_FOpenFileRead(fn_, &f);
    if (f == 0) return @ptrCast(&final);
    if (filelen < 1) {
        FS_FCloseFile(f);
        return @ptrCast(&final);
    }
    const length = if (filelen < length_in or length_in == 0) filelen else length_in;

    var md5 = std.crypto.hash.Md5.init(.{});
    if (prefix_len != 0 and prefix.?[0] != 0) md5.update(prefix.?[0..cast(usize, prefix_len)]);

    var buffer: [2048]u8 = undefined;
    var total: c_int = 0;
    while (true) {
        var r = FS_Read2(&buffer, buffer.len, f);
        if (r < 1) break;
        if (length < r + total) r = length - total;
        total += r;
        md5.update(buffer[0..cast(usize, r)]);
        if (r < buffer.len or length <= total) break;
    }
    FS_FCloseFile(f);

    var digest: [16]u8 = undefined;
    md5.final(&digest);
    _ = std.fmt.bufPrint(final[0..32], "{X}", .{&digest}) catch unreachable;
    final[32] = 0;
    return @ptrCast(&final);
}

// ---- the differential test: md5.c (renamed ref_Com_MD5File) reads the same
// in-memory file through test/md5_ref.c's FS stubs ----

extern fn ref_Com_MD5File(fn_: [*:0]const u8, length: c_int, prefix: ?[*]const u8, prefix_len: c_int) [*:0]u8;
extern fn md5_ref_set_file(data: ?[*]const u8, len: c_int, chunk: c_int) void;

test "the digest of a known string" {
    md5_ref_set_file("abc", 3, 2048);
    try std.testing.expectEqualStrings("900150983CD24FB0D6963F7D28E17F72", std.mem.span(Com_MD5File("qkey", 0, null, 0)));
}

test "same as md5.c for lengths, prefixes, short reads and missing files" {
    var prng = std.Random.DefaultPrng.init(0x5eed_3d5);
    const rnd = prng.random();
    var data: [9000]u8 = undefined;
    rnd.bytes(&data);
    var expected: [33]u8 = undefined;
    var cases: usize = 0;
    for (0..4000) |iter| {
        const len: c_int = switch (iter % 6) {
            0 => 0,
            1 => rnd.intRangeAtMost(c_int, 1, 64),
            2 => 2048 * rnd.intRangeAtMost(c_int, 1, 4) + rnd.intRangeAtMost(c_int, -1, 1),
            else => rnd.intRangeAtMost(c_int, 1, data.len),
        };
        // 0: no file; else the most a read returns (2048, or short reads)
        const chunk: c_int = switch (iter % 5) {
            0 => if (iter % 3 == 0) 0 else 2048,
            1 => rnd.intRangeAtMost(c_int, 1, 2047),
            else => 2048,
        };
        const length: c_int = switch (iter % 4) {
            0 => 0,
            1 => rnd.intRangeAtMost(c_int, 1, 4096),
            2 => len,
            else => rnd.intRangeAtMost(c_int, 1, 12000),
        };
        const prefix: []const u8 = switch (iter % 3) {
            0 => "",
            1 => "a prefix",
            else => "\x00skipped",
        };
        const plen: c_int = if (iter % 7 == 0) 0 else cast(c_int, prefix.len);
        const p: ?[*]const u8 = if (plen == 0 and iter % 2 == 0) null else prefix.ptr;

        md5_ref_set_file(&data, len, chunk);
        @memcpy(&expected, ref_Com_MD5File("qkey", length, p, plen)[0..33]);
        md5_ref_set_file(&data, len, chunk);
        const got = Com_MD5File("qkey", length, p, plen);
        try std.testing.expectEqualStrings(std.mem.sliceTo(&expected, 0), std.mem.span(got));
        cases += 1;
    }
    try std.testing.expectEqual(4000, cases);
}
