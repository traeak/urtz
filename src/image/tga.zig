//! Targa loading, replacing LoadTGA of code/renderer/tr_image.c with the
//! same pixels and the same errors.  Types 2 (RGB), 3 (grey) and 10 (RLE
//! RGB), 24 or 32 bits (8 for grey), stored bottom-up; a top-down header is
//! loaded bottom-up too, with a warning, as before.  LoadTGA never checked
//! the file's length and read on past its end; here data past the end
//! reads as zeros and the load warns that the file is truncated.
const std = @import("std");
const cast = @import("cast").cast;
const common = @import("common.zig");
const Report = common.Report;

pub fn load(gpa: std.mem.Allocator, data: []const u8, rep: *Report) common.Error!common.Image {
    const id_length = common.at(data, 0);
    const colormap_type = common.at(data, 1);
    const image_type = common.at(data, 2);
    const columns: u32 = common.le16(data, 12);
    const rows: u32 = common.le16(data, 14);
    const pixel_size = common.at(data, 16);
    const attributes = common.at(data, 17);

    if (image_type != 2 and image_type != 10 and image_type != 3) {
        return rep.fail(.drop, "LoadTGA: Only type 2 (RGB), 3 (gray), and 10 (RGB) TGA images supported\n", .{});
    }
    if (colormap_type != 0) return rep.fail(.drop, "LoadTGA: colormaps not supported\n", .{});
    if (pixel_size != 32 and pixel_size != 24 and image_type != 3) {
        return rep.fail(.drop, "LoadTGA: Only 32 or 24 bit images supported (no colormaps)\n", .{});
    }
    const bytes = @as(u64, columns) * rows * 4;
    if (columns == 0 or rows == 0 or 0x7FFFFFFF < bytes) {
        return rep.fail(.drop, "LoadTGA: {s} has an invalid image size\n", .{rep.name});
    }
    // LoadTGA found this out in its pixel loop.
    const legal = if (image_type == 10) pixel_size == 24 or pixel_size == 32 else pixel_size == 8 or pixel_size == 24 or pixel_size == 32;
    if (!legal) return rep.fail(.drop, "LoadTGA: illegal pixel_size '{d}' in file '{s}'\n", .{ pixel_size, rep.name });

    const out = try gpa.alloc(u8, cast(usize, bytes));
    errdefer gpa.free(out);
    var in: common.Reader = .{ .data = data, .pos = 18 + @as(usize, id_length) };
    const stride = columns * 4;
    const size = pixel_size / 8;

    if (image_type == 2 or image_type == 3) {
        const pad = try gpa.alloc(u8, columns * size);
        defer gpa.free(pad);
        var row = rows;
        while (0 < row) {
            row -= 1;
            convert(size, in.take(columns * size, pad), out[row * stride ..][0..stride]);
        }
    } else {
        // Run-length packets, which may run on from one row into the next.
        var pad: [128 * 4]u8 = undefined;
        var rgba = [4]u8{ 0, 0, 0, 0xff };
        var row: i64 = @as(i64, rows) - 1;
        rows: while (0 <= row) : (row -= 1) {
            var pix: usize = cast(usize, row * stride);
            var column: u32 = 0;
            while (column < columns) {
                const header = in.byte();
                const count = 1 + @as(u32, header & 0x7f);
                const run = header & 0x80 != 0;
                const src = in.take(if (run) size else count * size, &pad);
                if (run) convert(size, src, &rgba);
                for (0..count) |k| {
                    if (!run) convert(size, src[k * size ..][0..size], &rgba);
                    @memcpy(out[pix..][0..4], &rgba);
                    pix += 4;
                    column += 1;
                    if (column == columns) {
                        column = 0;
                        if (row == 0) continue :rows; // the rest of the packet is dropped
                        row -= 1;
                        pix = cast(usize, row * stride);
                    }
                }
            }
        }
    }

    if (attributes & 0x20 != 0) rep.flags.top_down = true;
    if (in.past_end) rep.flags.truncated = true;
    return .{ .width = columns, .height = rows, .pixels = out };
}

/// Stored pixels (grey, BGR or BGRA: `size` bytes each) to RGBA.
fn convert(size: usize, src: []const u8, dst: []u8) void {
    switch (size) {
        inline 1, 3, 4 => |n| for (0..dst.len / 4) |i| {
            const s = src[i * n ..][0..n];
            dst[i * 4 ..][0..4].* = switch (n) {
                1 => .{ s[0], s[0], s[0], 0xff },
                3 => .{ s[2], s[1], s[0], 0xff },
                else => .{ s[2], s[1], s[0], s[3] },
            };
        },
        else => unreachable,
    }
}
