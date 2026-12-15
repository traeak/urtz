//! What the image loaders (tga.zig, bmp.zig, pcx.zig, png.zig) share: the
//! outcome of a load, as the C loaders they replace reported it, and a
//! reader that cannot run off its data.
const std = @import("std");

pub const Image = struct {
    width: u32,
    height: u32,
    /// RGBA, from the caller's allocator.
    pixels: []u8,
};

/// How a failed load ends, as each C loader ended it.
pub const Failure = enum(c_int) {
    /// ri.Error( ERR_DROP, msg ): LoadTGA and LoadBMP.
    drop = -1,
    /// ri.Printf( PRINT_ALL, msg ), no image: LoadPCX's bad header.
    print = -2,
    /// ri.Printf( PRINT_DEVELOPER, msg ), no image: a malformed PCX.
    print_developer = -3,
    /// No image and no message: LoadPNG.
    silent = -4,
};

/// Warnings of a load that worked.
pub const Flags = packed struct(u32) {
    /// The pixel data ended early; the rest read as zeros.
    truncated: bool = false,
    /// A TGA declared itself top-down; it is loaded bottom-up regardless,
    /// as before.
    top_down: bool = false,
    _: u30 = 0,
};

pub const Report = struct {
    name: []const u8,
    flags: Flags = .{},
    failure: Failure = .silent,
    msg_buf: [512]u8 = undefined,
    msg: [:0]const u8 = "",

    pub fn fail(r: *Report, how: Failure, comptime fmt: []const u8, args: anytype) error{Failed} {
        r.failure = how;
        r.msg = std.fmt.bufPrintSentinel(&r.msg_buf, fmt, args, 0) catch blk: {
            r.msg_buf[r.msg_buf.len - 1] = 0;
            break :blk r.msg_buf[0 .. r.msg_buf.len - 1 :0];
        };
        return error.Failed;
    }
};

pub const Error = error{ Failed, OutOfMemory };

/// Reads bytes in order; past the end of the data it reads zeros and
/// remembers that it did (the C loaders read whatever followed the file).
pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,
    past_end: bool = false,

    /// The next `n` bytes: from the data, or copied to `pad` (at least `n`
    /// long) and zero-filled where the data ends.
    pub fn take(r: *Reader, n: usize, pad: []u8) []const u8 {
        if (r.pos <= r.data.len and n <= r.data.len - r.pos) {
            defer r.pos += n;
            return r.data[r.pos..][0..n];
        }
        r.past_end = true;
        const have = if (r.pos < r.data.len) r.data.len - r.pos else 0;
        if (0 < have) @memcpy(pad[0..have], r.data[r.pos..]);
        @memset(pad[have..n], 0);
        r.pos +|= n;
        return pad[0..n];
    }

    pub fn byte(r: *Reader) u8 {
        const b = at(r.data, r.pos);
        if (r.data.len <= r.pos) r.past_end = true;
        r.pos +|= 1;
        return b;
    }
};

/// data[i], or 0 past the end.
pub fn at(data: []const u8, i: usize) u8 {
    return if (i < data.len) data[i] else 0;
}

pub fn le16(data: []const u8, i: usize) u16 {
    return @as(u16, at(data, i)) | @as(u16, at(data, i + 1)) << 8;
}

pub fn le32(data: []const u8, i: usize) u32 {
    return @as(u32, le16(data, i)) | @as(u32, le16(data, i + 2)) << 16;
}
