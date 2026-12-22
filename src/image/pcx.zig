//! PCX loading, replacing LoadPCX and LoadPCX32 of code/renderer/tr_image.c:
//! 8-bit run-length coded files up to 1024x1024 with a 256-colour palette
//! at the end, as RGBA.  The same pixels and outcomes; but where LoadPCX
//! let a run go past the end of a row (which only the last row survived,
//! by writing past the end of its buffer), runs stop at the row's end, and
//! a file shorter than its palette or header is read as if zero-padded
//! instead of from memory before or after it.
const std = @import("std");
const cast = @import("cast").cast;
const common = @import("common.zig");
const Report = common.Report;

pub fn load(gpa: std.mem.Allocator, scratch: std.mem.Allocator, data: []const u8, rep: *Report) common.Error!common.Image {
    const xmax: u32 = common.le16(data, 8);
    const ymax: u32 = common.le16(data, 10);
    if (common.at(data, 0) != 0x0a or common.at(data, 1) != 5 or common.at(data, 2) != 1 or
        common.at(data, 3) != 8 or 1024 <= xmax or 1024 <= ymax)
    {
        return rep.fail(.print, "Bad pcx file {s} ({d} x {d}) ({d} x {d})\n", .{ rep.name, xmax + 1, ymax + 1, xmax, ymax });
    }
    const w = xmax + 1;
    const h = ymax + 1;
    const indices = try scratch.alloc(u8, w * h);
    defer scratch.free(indices);

    var in: common.Reader = .{ .data = data, .pos = 128 };
    for (0..h) |y| {
        const line = indices[y * w ..][0..w];
        var x: usize = 0;
        while (x < w) {
            var value = in.byte();
            var run: usize = 1;
            if (value & 0xC0 == 0xC0) {
                run = value & 0x3F;
                value = in.byte();
            }
            const n = @min(run, w - x);
            @memset(line[x..][0..n], value);
            x += n;
        }
    }
    if (data.len < in.pos) return rep.fail(.print_developer, "PCX file {s} was malformed", .{rep.name});

    const out = try gpa.alloc(u8, w * h * 4);
    const palette = cast(i64, data.len) - 768;
    for (indices, 0..) |p, i| {
        for (0..3) |c| {
            const at = palette + @as(i64, p) * 3 + cast(i64, c);
            out[i * 4 + c] = if (0 <= at) data[cast(usize, at)] else 0;
        }
        out[i * 4 + 3] = 0xff;
    }
    return .{ .width = w, .height = h, .pixels = out };
}
