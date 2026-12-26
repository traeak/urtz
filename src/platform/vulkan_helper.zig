//! A Vulkan library of our own between SDL and the real one, for a single bit.
//!
//! SDL (3.4.22) makes every texture one that can be copied from.  A depth buffer
//! with several samples a pixel never is by the game, and with that bit AMD's
//! drivers don't draw into it as fast as they could: at 3440x1440 with eight
//! samples that costs 10 to 20% of the frames.  SDL has no switch for it, but
//! asks a library of the program's choice for Vulkan's functions.  This one hands
//! out the real ones, all but vkCreateImage, which leaves the bit out there, and
//! those that would miss it.
//!
//! SDL itself does copy such a depth buffer, seldom: textures share blocks of
//! memory, and one with several holes is emptied into others (its
//! VULKAN_INTERNAL_DefragmentMemory).  The new depth buffer is then cleared
//! instead, so what is drawn in the rest of that one frame may show through walls.
//!
//! gpu.zig loads it from the program's folder; without it SDL loads Vulkan as
//! ever.  It must not be part of the program: vkGetInstanceProcAddr exported from
//! there would take the place of the one in the drivers and layers.
const std = @import("std");
const builtin = @import("builtin");

const Function = ?*const fn () callconv(.c) void;
const GetProc = *const fn (?*anyopaque, [*:0]const u8) callconv(.c) Function;
const Handle = ?*anyopaque;

/// VkImageCreateInfo
const ImageInfo = extern struct {
    s_type: c_int = 14,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    image_type: c_int = 1,
    format: c_int = 0,
    extent: [3]u32 = .{ 1, 1, 1 },
    mip_levels: u32 = 1,
    array_layers: u32 = 1,
    samples: u32 = 1,
    tiling: c_int = 0,
    usage: u32 = 0,
    sharing_mode: c_int = 0,
    queue_family_count: u32 = 0,
    queue_families: ?[*]const u32 = null,
    initial_layout: c_int = 0,
};
const copied_from = 0x01; // VK_IMAGE_USAGE_TRANSFER_SRC_BIT
const depth_target = 0x20; // VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT

/// VkImageMemoryBarrier
const Barrier = extern struct {
    s_type: c_int = 45,
    next: ?*const anyopaque = null,
    access: [2]u32 = .{ 0, 0 },
    old_layout: c_int,
    new_layout: c_int,
    queue_families: [2]u32 = .{ 0, 0 },
    image: u64,
    range: Range = .{},
};
const copy_source = 6; // VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL
const general = 1; // VK_IMAGE_LAYOUT_GENERAL, for which no bit is needed

/// VkImageSubresourceRange
const Range = extern struct { aspects: u32 = 0, mip: u32 = 0, mips: u32 = 1, layer: u32 = 0, layers: u32 = 1 };
/// VkImageSubresourceLayers
const Layers = extern struct { aspects: u32, mip: u32, layer: u32, layers: u32 };
/// VkImageCopy
const Copy = extern struct { from: Layers, from_offset: [3]i32, to: Layers, to_offset: [3]i32, extent: [3]u32 };
/// VkClearDepthStencilValue
const Clear = extern struct { depth: f32, stencil: u32 };

/// The real ones
var instance_proc: ?GetProc = null;
var device_proc: ?GetProc = null;
var real: struct {
    vkCreateImage: ?*const fn (Handle, *const ImageInfo, ?*const anyopaque, *u64) callconv(.c) c_int = null,
    vkDestroyImage: ?*const fn (Handle, u64, ?*const anyopaque) callconv(.c) void = null,
    vkCmdPipelineBarrier: ?*const fn (Handle, u32, u32, u32, u32, ?*const anyopaque, u32, ?*const anyopaque, u32, ?[*]const Barrier) callconv(.c) void = null,
    vkCmdCopyImage: ?*const fn (Handle, u64, c_int, u64, c_int, u32, [*]const Copy) callconv(.c) void = null,
    vkCmdClearDepthStencilImage: ?*const fn (Handle, u64, c_int, *const Clear, u32, [*]const Range) callconv(.c) void = null,
} = .{};
/// Something was asked for that could use an image in ways not looked after here
var unknown = false;

/// The images without the bit; 0 is a free place.  They are made and drawn into
/// on different threads
var images: [16]std.atomic.Value(u64) = @splat(.init(0));

fn known(image: u64) ?*std.atomic.Value(u64) {
    if (image == 0) return null;
    for (&images) |*i| if (i.load(.acquire) == image) return i;
    return null;
}

fn remember(image: u64) bool {
    for (&images) |*i| if (i.cmpxchgStrong(0, image, .acq_rel, .monotonic) == null) return true;
    return false;
}

/// All that has to be there to do without the bit
fn ready() bool {
    return !unknown and real.vkDestroyImage != null and real.vkCmdPipelineBarrier != null and
        real.vkCmdCopyImage != null and real.vkCmdClearDepthStencilImage != null;
}

fn usageOf(info: *const ImageInfo) u32 {
    const many = info.samples != 1;
    return if (many and info.usage & depth_target != 0) info.usage & ~@as(u32, copied_from) else info.usage;
}

const ours = struct {
    fn vkCreateImage(device: Handle, info: *const ImageInfo, allocator: ?*const anyopaque, image: *u64) callconv(.c) c_int {
        const create = real.vkCreateImage.?;
        var changed = info.*;
        changed.usage = usageOf(info);
        if (changed.usage == info.usage or !ready()) return create(device, info, allocator, image);
        const result = create(device, &changed, allocator, image);
        if (result != 0 or remember(image.*)) return result;
        // no place is free
        real.vkDestroyImage.?(device, image.*, allocator);
        return create(device, info, allocator, image);
    }

    fn vkDestroyImage(device: Handle, image: u64, allocator: ?*const anyopaque) callconv(.c) void {
        // before it is gone: its number may be another's right after
        if (known(image)) |i| i.store(0, .release);
        real.vkDestroyImage.?(device, image, allocator);
    }

    fn vkCmdPipelineBarrier(buffer: Handle, from: u32, to: u32, flags: u32, memories: u32, memory: ?*const anyopaque, buffers: u32, buffer_barriers: ?*const anyopaque, count: u32, barriers: ?[*]const Barrier) callconv(.c) void {
        const barrier = real.vkCmdPipelineBarrier.?;
        const list = if (barriers) |b| b[0..count] else &.{};
        for (list) |b| {
            if (concerns(b)) break;
        } else return barrier(buffer, from, to, flags, memories, memory, buffers, buffer_barriers, count, barriers);
        // one after the other is as good (SDL has only one at a time)
        if (memories != 0 or buffers != 0) barrier(buffer, from, to, flags, memories, memory, buffers, buffer_barriers, 0, null);
        for (list) |b| {
            var changed = b;
            if (concerns(b)) {
                if (b.old_layout == copy_source) changed.old_layout = general;
                if (b.new_layout == copy_source) changed.new_layout = general;
            }
            barrier(buffer, from, to, flags, 0, null, 0, null, 1, @ptrCast(&changed));
        }
    }

    fn concerns(b: Barrier) bool {
        return (b.old_layout == copy_source or b.new_layout == copy_source) and known(b.image) != null;
    }

    fn vkCmdCopyImage(buffer: Handle, from: u64, from_layout: c_int, to: u64, to_layout: c_int, count: u32, regions: [*]const Copy) callconv(.c) void {
        if (known(from) == null) return real.vkCmdCopyImage.?(buffer, from, from_layout, to, to_layout, count, regions);
        const far: Clear = .{ .depth = 1, .stencil = 0 };
        for (regions[0..count]) |r| {
            const range: Range = .{ .aspects = r.to.aspects, .mip = r.to.mip, .layer = r.to.layer, .layers = r.to.layers };
            real.vkCmdClearDepthStencilImage.?(buffer, to, to_layout, &far, 1, @ptrCast(&range));
        }
    }
};

fn deviceProc(device: Handle, name: [*:0]const u8) callconv(.c) Function {
    const get = device_proc orelse return null;
    const found = get(device, name);
    if (found == null) return null;
    inline for (.{ "vkCreateImage", "vkDestroyImage", "vkCmdPipelineBarrier", "vkCmdCopyImage" }) |wrapped| {
        if (is(name, wrapped)) {
            @field(real, wrapped) = @ptrCast(found);
            if (real.vkCmdClearDepthStencilImage == null or is(name, "vkCmdCopyImage"))
                real.vkCmdClearDepthStencilImage = @ptrCast(get(device, "vkCmdClearDepthStencilImage"));
            return @ptrCast(&@field(ours, wrapped));
        }
    }
    if (is(name, "vkGetDeviceProcAddr")) return @ptrCast(&deviceProc);
    // what a later SDL may turn to
    for ([_][]const u8{ "vkCmdPipelineBarrier2", "vkCmdPipelineBarrier2KHR", "vkCmdCopyImage2", "vkCmdCopyImage2KHR" }) |other|
        if (is(name, other)) {
            unknown = true;
        };
    return found;
}

fn instanceProc(instance: Handle, name: [*:0]const u8) callconv(.c) Function {
    if (instance_proc == null) instance_proc = load();
    const found = (instance_proc orelse return null)(instance, name);
    if (is(name, "vkGetInstanceProcAddr")) return @ptrCast(&instanceProc);
    if (found == null) return null;
    if (is(name, "vkGetDeviceProcAddr")) {
        device_proc = @ptrCast(found);
        return @ptrCast(&deviceProc);
    }
    return found;
}

fn is(name: [*:0]const u8, what: []const u8) bool {
    return std.mem.eql(u8, std.mem.span(name), what);
}

const windows = struct {
    extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(library: *anyopaque, name: [*:0]const u8) callconv(.winapi) Function;
};

/// Its library stays loaded, as long as the program runs
fn load() ?GetProc {
    const name = "vkGetInstanceProcAddr";
    if (builtin.os.tag == .windows) {
        const library = windows.LoadLibraryA("vulkan-1.dll") orelse return null;
        return @ptrCast(windows.GetProcAddress(library, name) orelse return null);
    }
    const library = std.c.dlopen("libvulkan.so.1", .{ .NOW = true }) orelse return null;
    return @ptrCast(@alignCast(std.c.dlsym(library, name) orelse return null));
}

comptime {
    if (!builtin.is_test) @export(&instanceProc, .{ .name = "vkGetInstanceProcAddr" });
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

/// A driver that notes what it is told
const Fake = struct {
    var info: ImageInfo = .{};
    var next_image: u64 = 100;
    var destroyed: u64 = 0;
    var barrier: Barrier = undefined;
    var history: [8]Barrier = undefined;
    var told: usize = 0;
    var copies: u32 = 0;
    var cleared: struct { image: u64 = 0, layout: c_int = 0, value: Clear = .{ .depth = 0, .stencil = 9 }, range: Range = .{} } = .{};
    var without: []const u8 = "";

    fn vkCreateImage(_: Handle, asked: *const ImageInfo, _: ?*const anyopaque, out: *u64) callconv(.c) c_int {
        info = asked.*;
        next_image += 1;
        out.* = next_image;
        return 0;
    }
    fn vkDestroyImage(_: Handle, image: u64, _: ?*const anyopaque) callconv(.c) void {
        destroyed = image;
    }
    fn vkCmdPipelineBarrier(_: Handle, _: u32, _: u32, _: u32, _: u32, _: ?*const anyopaque, _: u32, _: ?*const anyopaque, count: u32, list: ?[*]const Barrier) callconv(.c) void {
        if (count != 0) barrier = list.?[0];
        history[told % history.len] = barrier;
        told += 1;
    }
    fn vkCmdCopyImage(_: Handle, _: u64, _: c_int, _: u64, _: c_int, count: u32, _: [*]const Copy) callconv(.c) void {
        copies += count;
    }
    fn vkCmdClearDepthStencilImage(_: Handle, image: u64, layout: c_int, value: *const Clear, _: u32, ranges: [*]const Range) callconv(.c) void {
        cleared = .{ .image = image, .layout = layout, .value = value.*, .range = ranges[0] };
    }
    fn other() callconv(.c) void {}

    fn get(_: Handle, name: [*:0]const u8) callconv(.c) Function {
        if (is(name, "vkNothing") or is(name, without)) return null;
        inline for (.{ "vkCreateImage", "vkDestroyImage", "vkCmdPipelineBarrier", "vkCmdCopyImage", "vkCmdClearDepthStencilImage" }) |n|
            if (is(name, n)) return @ptrCast(&@field(Fake, n));
        if (is(name, "vkGetDeviceProcAddr")) return @ptrCast(&get);
        return &other;
    }

    /// What SDL has after it asked for its functions, the way it does
    const Sdl = struct {
        create: @typeInfo(@TypeOf(real.vkCreateImage)).optional.child,
        destroy: @typeInfo(@TypeOf(real.vkDestroyImage)).optional.child,
        barrier: @typeInfo(@TypeOf(real.vkCmdPipelineBarrier)).optional.child,
        copy: @typeInfo(@TypeOf(real.vkCmdCopyImage)).optional.child,

        fn image(sdl: Sdl, samples: u32, usage: u32) u64 {
            var out: u64 = 0;
            _ = sdl.create(null, &.{ .samples = samples, .usage = usage }, null, &out);
            return out;
        }
        fn move(sdl: Sdl, image_: u64, old: c_int, new: c_int) Barrier {
            const b = [1]Barrier{.{ .old_layout = old, .new_layout = new, .image = image_, .access = .{ 3, 4 } }};
            sdl.barrier(null, 1, 2, 0, 0, null, 0, null, 1, &b);
            return Fake.barrier;
        }
    };
    fn start(missing: []const u8) Sdl {
        for (&images) |*i| i.store(0, .monotonic);
        real = .{};
        unknown = false;
        copies = 0;
        cleared = .{};
        without = missing;
        instance_proc = &get;
        device_proc = null;
        const of: GetProc = @ptrCast(instanceProc(null, "vkGetDeviceProcAddr").?);
        return .{
            .create = @ptrCast(of(null, "vkCreateImage").?),
            .destroy = @ptrCast(of(null, "vkDestroyImage").?),
            .barrier = @ptrCast(of(null, "vkCmdPipelineBarrier").?),
            .copy = @ptrCast(of(null, "vkCmdCopyImage").?),
        };
    }
};

test "only a depth buffer with several samples loses the bit, and only that" {
    for ([_]u32{ 1, 2, 4, 8 }) |samples| for (0..256) |usage| {
        const info: ImageInfo = .{ .samples = samples, .usage = @intCast(usage) };
        const kept = samples == 1 or usage & 0x20 == 0;
        try testing.expectEqual(if (kept) info.usage else info.usage & 0xfe, usageOf(&info));
    };
}

test "what SDL asks for reaches the driver, all but the bit" {
    const sdl = Fake.start("");
    const families = [_]u32{ 3, 4 };
    const info: ImageInfo = .{ .next = &families, .flags = 9, .format = 130, .extent = .{ 3440, 1440, 1 }, .samples = 8, .usage = 0x23, .queue_family_count = 2, .queue_families = &families, .initial_layout = 6 };
    var out: u64 = 0;
    try testing.expectEqual(0, sdl.create(null, &info, null, &out));
    try testing.expectEqual(Fake.next_image, out);
    var expected = info;
    expected.usage = 0x22;
    try testing.expectEqual(expected, Fake.info);
    try testing.expectEqual(0x23, info.usage); // SDL's own isn't changed
    sdl.destroy(null, out, null);
    try testing.expectEqual(out, Fake.destroyed);
}

test "a depth buffer that SDL moves is cleared at its new place, and never a source" {
    const sdl = Fake.start("");
    const old = sdl.image(4, 0x23);
    const new = sdl.image(4, 0x23);
    try testing.expectEqual(general, sdl.move(old, 3, copy_source).new_layout);
    const back = sdl.move(old, copy_source, 3);
    try testing.expectEqual(general, back.old_layout);
    try testing.expectEqual(3, back.new_layout);
    try testing.expectEqual([2]u32{ 3, 4 }, back.access);
    const both: Layers = .{ .aspects = 6, .mip = 0, .layer = 0, .layers = 1 };
    const regions = [1]Copy{.{ .from = both, .from_offset = @splat(0), .to = both, .to_offset = @splat(0), .extent = .{ 640, 360, 1 } }};
    sdl.copy(null, old, copy_source, new, 7, 1, &regions);
    try testing.expectEqual(0, Fake.copies);
    try testing.expectEqual(new, Fake.cleared.image);
    try testing.expectEqual(7, Fake.cleared.layout);
    try testing.expectEqual(Clear{ .depth = 1, .stencil = 0 }, Fake.cleared.value);
    try testing.expectEqual(Range{ .aspects = 6 }, Fake.cleared.range);
}

test "other images are moved and copied as ever, also one with the number of an old depth buffer" {
    const sdl = Fake.start("");
    const depth = sdl.image(8, 0x23);
    const colour = sdl.image(8, 0x13);
    const both: Layers = .{ .aspects = 1, .mip = 0, .layer = 0, .layers = 1 };
    const regions = [1]Copy{.{ .from = both, .from_offset = @splat(0), .to = both, .to_offset = @splat(0), .extent = .{ 640, 360, 1 } }};
    sdl.destroy(null, depth, null);
    for ([_]u64{ colour, depth }, 1..) |image, n| {
        try testing.expectEqual(copy_source, sdl.move(image, 2, copy_source).new_layout);
        try testing.expectEqual(copy_source, sdl.move(image, copy_source, 2).old_layout);
        sdl.copy(null, image, copy_source, 5, 7, 1, &regions);
        try testing.expectEqual(@as(u32, @intCast(n)), Fake.copies);
        try testing.expectEqual(0, Fake.cleared.image);
    }
}

test "barriers that come together are all there, and only the depth buffer's changes" {
    const sdl = Fake.start("");
    const depth = sdl.image(8, 0x23);
    const list = [3]Barrier{ .{ .old_layout = 2, .new_layout = copy_source, .image = 5 }, .{ .old_layout = 3, .new_layout = copy_source, .image = depth }, .{ .old_layout = 1, .new_layout = 2, .image = 6 } };
    Fake.told = 0;
    sdl.barrier(null, 1, 2, 0, 0, null, 1, &list, 3, &list);
    try testing.expectEqual(4, Fake.told); // the buffer's first
    for (list, Fake.history[1..4], 0..) |b, got, i| {
        var expected = b;
        if (i == 1) expected.new_layout = general;
        try testing.expectEqual(expected, got);
    }
    Fake.told = 0;
    sdl.barrier(null, 1, 2, 0, 0, null, 0, null, 1, list[2..].ptr);
    try testing.expectEqual(1, Fake.told);
    try testing.expectEqual(list[2], Fake.barrier);
}

test "the bit stays when there is no room to remember, or not all that is needed" {
    const sdl = Fake.start("");
    var list: [images.len]u64 = undefined;
    for (&list) |*i| {
        i.* = sdl.image(8, 0x23);
        try testing.expectEqual(0x22, Fake.info.usage);
    }
    _ = sdl.image(8, 0x23);
    try testing.expectEqual(0x23, Fake.info.usage);
    sdl.destroy(null, list[7], null);
    _ = sdl.image(8, 0x23);
    try testing.expectEqual(0x22, Fake.info.usage);

    _ = Fake.start("vkCmdClearDepthStencilImage").image(8, 0x23);
    try testing.expectEqual(0x23, Fake.info.usage);
    for ([_][*:0]const u8{ "vkCmdPipelineBarrier2", "vkCmdCopyImage2KHR" }) |later| {
        const newer = Fake.start("");
        _ = deviceProc(null, later);
        _ = newer.image(8, 0x23);
        try testing.expectEqual(0x23, Fake.info.usage);
    }
}

test "other functions are the real ones, and what isn't there isn't" {
    _ = Fake.start("");
    try testing.expectEqual(@as(Function, &Fake.other), instanceProc(null, "vkCreateInstance"));
    try testing.expectEqual(@as(Function, &Fake.other), deviceProc(null, "vkCreateBuffer"));
    try testing.expectEqual(null, instanceProc(null, "vkNothing"));
    try testing.expectEqual(null, deviceProc(null, "vkNothing"));
    try testing.expectEqual(@as(Function, @ptrCast(&instanceProc)), instanceProc(null, "vkGetInstanceProcAddr"));
    try testing.expectEqual(@as(Function, @ptrCast(&deviceProc)), deviceProc(null, "vkGetDeviceProcAddr"));
}
