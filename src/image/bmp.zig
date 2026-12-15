//! BMP loading, replacing LoadBMP of code/renderer/tr_image.c: uncompressed
//! 8 (palette), 16, 24 and 32 bit files, with its errors.
//!
//! LoadBMP read its header through `long`, which is 8 bytes on 64-bit
//! Linux and macOS: every field took the next one along as its high half,
//! so a 64-bit build refused any BMP whose data size field was set.  This
//! reads the fields as 32 bits, as 32-bit and Windows builds did, and keeps
//! what those did otherwise: rows are not padded to 4 bytes, the pixels
//! start right after the header (and palette) whatever the header says, and
//! a negative height (top-down) is loaded bottom-up.  16-bit files are
//! decoded (5 bits per channel); LoadBMP read them from its own output.
//! Data past the end of the file reads as zeros, with a warning.
const std = @import("std");
const common = @import("common.zig");
const Report = common.Report;

pub fn load(gpa: std.mem.Allocator, data: []const u8, rep: *Report) common.Error!common.Image {
    const file_size = common.le32(data, 2);
    const width = common.le32(data, 18);
    const height = common.le32(data, 22);
    const bits = common.le16(data, 28);
    const compression = common.le32(data, 30);

    if (common.at(data, 0) != 'B' and common.at(data, 1) != 'M') {
        return rep.fail(.drop, "LoadBMP: only Windows-style BMP files supported ({s})\n", .{rep.name});
    }
    if (file_size != data.len) {
        return rep.fail(.drop, "LoadBMP: header size does not match file size ({d} vs. {d}) ({s})\n", .{
            @as(i32, @bitCast(file_size)), data.len, rep.name,
        });
    }
    if (compression != 0) return rep.fail(.drop, "LoadBMP: only uncompressed BMP files supported ({s})\n", .{rep.name});
    if (bits < 8) return rep.fail(.drop, "LoadBMP: monochrome and 4-bit BMP files not supported ({s})\n", .{rep.name});

    // LoadBMP's checks, in its 32-bit arithmetic.
    const columns: i32 = @bitCast(width);
    var rows: i32 = @bitCast(height);
    if (rows < 0) rows = -%rows;
    const ucols: u32 = @bitCast(columns);
    const urows: u32 = @bitCast(rows);
    const num_pixels = ucols *% urows;
    if (columns <= 0 or rows == 0 or 0x1FFFFFFF < num_pixels or ((num_pixels *% 4) / ucols) / 4 != urows) {
        return rep.fail(.drop, "LoadBMP: {s} has an invalid image size\n", .{rep.name});
    }
    if (bits != 8 and bits != 16 and bits != 24 and bits != 32) {
        return rep.fail(.drop, "LoadBMP: illegal pixel_size '{d}' in file '{s}'\n", .{ bits, rep.name });
    }

    const out = try gpa.alloc(u8, @as(usize, num_pixels) * 4);
    const palette_at = 54;
    var in: common.Reader = .{ .data = data, .pos = if (bits == 8) palette_at + 1024 else palette_at };
    const stride = @as(usize, ucols) * 4;
    var row: usize = urows;
    while (0 < row) {
        row -= 1;
        const line = out[row * stride ..][0..stride];
        var p: usize = 0;
        while (p < stride) : (p += 4) {
            const px = line[p..][0..4];
            switch (bits) {
                8 => {
                    const i = palette_at + @as(usize, in.byte()) * 4; // B, G, R, unused
                    px.* = .{ common.at(data, i + 2), common.at(data, i + 1), common.at(data, i), 0xff };
                },
                16 => {
                    const lo = in.byte();
                    const v = @as(u16, in.byte()) << 8 | lo; // x1r5g5b5
                    px.* = .{ @truncate((v >> 10 & 31) << 3), @truncate((v >> 5 & 31) << 3), @truncate((v & 31) << 3), 0xff };
                },
                24 => {
                    const b = in.byte();
                    const g = in.byte();
                    const r = in.byte();
                    px.* = .{ r, g, b, 0xff };
                },
                else => {
                    const b = in.byte();
                    const g = in.byte();
                    const r = in.byte();
                    const a = in.byte();
                    px.* = .{ r, g, b, a };
                },
            }
        }
    }
    if (in.past_end) rep.flags.truncated = true;
    return .{ .width = ucols, .height = urows, .pixels = out };
}
