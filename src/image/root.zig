//! The renderer's image decoders: JPEG (jpeg.zig, its own C ABI) and TGA,
//! BMP, PCX and PNG behind IMG_Load, which replaced LoadTGA, LoadBMP,
//! LoadPCX32 and LoadPNG in code/renderer/tr_image.c.
const std = @import("std");
const cast = @import("cast").cast;
const common = @import("common.zig");

comptime {
    _ = @import("jpeg.zig");
}

pub const tga = @import("tga.zig");
pub const bmp = @import("bmp.zig");
pub const pcx = @import("pcx.zig");
pub const png = @import("png.zig");

pub const Format = enum(c_int) { tga, bmp, pcx, png };

/// Loads `data` as `format` into memory from `gpa`; for a failed load,
/// `rep` says how the C loader would have ended it.
pub fn load(format: Format, gpa: std.mem.Allocator, scratch: std.mem.Allocator, data: []const u8, rep: *common.Report) common.Error!common.Image {
    return switch (format) {
        .tga => tga.load(gpa, data, rep),
        .bmp => bmp.load(gpa, data, rep),
        .pcx => pcx.load(gpa, scratch, data, rep),
        .png => png.load(gpa, scratch, data, rep),
    };
}

/// ri.Malloc and ri.Free as an Allocator, for the images handed to C.
const CAlloc = struct {
    malloc_fn: *const fn (c_int) callconv(.c) ?*anyopaque,
    free_fn: *const fn (?*anyopaque) callconv(.c) void,

    fn allocator(a: *const CAlloc) std.mem.Allocator {
        return .{ .ptr = @constCast(a), .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, _: std.mem.Alignment, _: usize) ?[*]u8 {
        const a: *const CAlloc = @ptrCast(@alignCast(ctx));
        if (std.math.maxInt(c_int) < len) return null;
        return @ptrCast(a.malloc_fn(cast(c_int, len)));
    }

    fn free(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        const a: *const CAlloc = @ptrCast(@alignCast(ctx));
        a.free_fn(memory.ptr);
    }
};

/// Decodes `data` (a file named `name`) to RGBA in memory from `malloc`.
/// Returns its warnings (common.Flags: 1 truncated, 2 a top-down TGA) or,
/// with *msg set, how it failed (common.Failure, negative).
export fn IMG_Load(
    format: Format,
    name: [*:0]const u8,
    data: [*]const u8,
    len: c_int,
    malloc: *const fn (c_int) callconv(.c) ?*anyopaque,
    free: *const fn (?*anyopaque) callconv(.c) void,
    pic: *?[*]u8,
    width: *c_int,
    height: *c_int,
    msg: *[*:0]const u8,
) c_int {
    const ca: CAlloc = .{ .malloc_fn = malloc, .free_fn = free };
    // One message at a time: images load on the main thread.
    const S = struct {
        var rep: common.Report = undefined;
    };
    S.rep = .{ .name = std.mem.span(name) };
    pic.* = null;
    msg.* = "";
    const img = load(format, ca.allocator(), std.heap.c_allocator, data[0..cast(usize, @max(len, 0))], &S.rep) catch |e| {
        if (e == error.OutOfMemory) {
            msg.* = "out of memory";
            return @backingInt(common.Failure.silent);
        }
        msg.* = S.rep.msg.ptr;
        return @backingInt(S.rep.failure);
    };
    pic.* = img.pixels.ptr;
    width.* = cast(c_int, img.width);
    height.* = cast(c_int, img.height);
    return @bitCast(S.rep.flags);
}
