//! A Vulkan library of our own between SDL and the real one, for two things SDL
//! has no switch for.
//!
//! The first is a single bit.  SDL (3.4.22) makes every texture one that can be copied from.  A depth buffer
//! with several samples a pixel never is by the game, and with that bit AMD's
//! drivers don't draw into it as fast as they could: at 3440x1440 with eight
//! samples that costs 10 to 20% of the frames.  SDL asks a library of the
//! program's choice for Vulkan's functions.  This one hands out the real ones, all
//! but vkCreateImage, which leaves the bit out there, and those that would miss it.
//!
//! SDL itself does copy such a depth buffer, seldom: textures share blocks of
//! memory, and one with several holes is emptied into others (its
//! VULKAN_INTERNAL_DefragmentMemory).  The new depth buffer is then cleared
//! instead, so what is drawn in the rest of that one frame may show through walls.
//!
//! The second is a copy.  What a program writes gets to a buffer that is drawn from
//! by a copy on the graphics card.  Where that has the processor's memory (most
//! laptops) the copy is for nothing: of a frame's 1.6 MB it took an Intel HD 5500
//! 0.6 ms.  While the program says so (urt_vulkan_straight), such a copy is only
//! noted, and what would be drawn from the one buffer is drawn from the other.  The
//! program must draw from it in the same command buffer only; SDL keeps what is
//! copied from as long as that is in use.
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

/// VkBufferCreateInfo
const BufferInfo = extern struct {
    s_type: c_int = 12,
    next: ?*const anyopaque = null,
    flags: u32 = 0,
    size: u64 = 0,
    usage: u32 = 0,
    sharing_mode: c_int = 0,
    queue_family_count: u32 = 0,
    queue_families: ?[*]const u32 = null,
};
const buffer_copied = 0x01 | 0x02; // VK_BUFFER_USAGE_TRANSFER_SRC_BIT and _DST_BIT
const buffer_drawn_from = 0x40 | 0x80; // VK_BUFFER_USAGE_INDEX_BUFFER_BIT and _VERTEX_BUFFER_BIT

/// VkBufferCopy
const Part = extern struct { from: u64, to: u64, size: u64 };

/// The start of VkPhysicalDeviceProperties, which is 824 bytes long
const Properties = extern struct {
    api: u32,
    driver: u32,
    vendor: u32,
    device: u32,
    kind: c_int,
    rest: [2028]u8,
};

/// The real ones
var instance_proc: ?GetProc = null;
var device_proc: ?GetProc = null;
var real: struct {
    vkCreateImage: ?*const fn (Handle, *const ImageInfo, ?*const anyopaque, *u64) callconv(.c) c_int = null,
    vkDestroyImage: ?*const fn (Handle, u64, ?*const anyopaque) callconv(.c) void = null,
    vkCmdPipelineBarrier: ?*const fn (Handle, u32, u32, u32, u32, ?*const anyopaque, u32, ?*const anyopaque, u32, ?[*]const Barrier) callconv(.c) void = null,
    vkCmdCopyImage: ?*const fn (Handle, u64, c_int, u64, c_int, u32, [*]const Copy) callconv(.c) void = null,
    vkCmdClearDepthStencilImage: ?*const fn (Handle, u64, c_int, *const Clear, u32, [*]const Range) callconv(.c) void = null,
    vkCreateDevice: ?*const fn (Handle, *const anyopaque, ?*const anyopaque, *Handle) callconv(.c) c_int = null,
    vkGetPhysicalDeviceProperties: ?*const fn (Handle, *Properties) callconv(.c) void = null,
    vkCreateBuffer: ?*const fn (Handle, *const BufferInfo, ?*const anyopaque, *u64) callconv(.c) c_int = null,
    vkDestroyBuffer: ?*const fn (Handle, u64, ?*const anyopaque) callconv(.c) void = null,
    vkCmdCopyBuffer: ?*const fn (Handle, u64, u64, u32, [*]const Part) callconv(.c) void = null,
    vkCmdBindVertexBuffers: ?*const fn (Handle, u32, u32, [*]const u64, [*]const u64) callconv(.c) void = null,
    vkCmdBindIndexBuffer: ?*const fn (Handle, u64, u64, c_int) callconv(.c) void = null,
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

/// The graphics card has the processor's memory
var shared = false;
/// Something was asked for that could draw from a buffer in ways not looked after here
var bound_otherwise = false;
/// What this thread has copied is only drawn from, in the same command buffer
threadlocal var straight = false;

/// The copies that weren't made: what is drawn from `to` is in `from`, `at` bytes on
const Skipped = struct { to: u64 = 0, from: u64 = 0, at: u64 = 0, buffer: Handle = null };
const skipped = struct {
    var list: [32]Skipped = @splat(.{});
    var used: usize = 0;
    var held: std.atomic.Value(bool) = .init(false);
    /// How many there were, and how often one was drawn from elsewhere, where
    /// nobody knows what is there
    var count: u32 = 0;
    var astray: u32 = 0;

    fn hold() void {
        while (held.swap(true, .acquire)) std.atomic.spinLoopHint();
    }
    fn release() void {
        held.store(false, .release);
    }

    fn put(new: Skipped) bool {
        hold();
        defer release();
        const at = for (list[0..used], 0..) |s, i| {
            if (s.to == new.to) break i;
        } else used;
        if (at == list.len) return false;
        list[at] = new;
        used = @max(used, at + 1);
        count +%= 1;
        return true;
    }

    /// (a buffer that is gone: its number may be another's right after)
    fn forget(buffer: u64) void {
        hold();
        defer release();
        var i: usize = 0;
        while (i < used) {
            if (list[i].to == buffer or list[i].from == buffer) {
                used -= 1;
                list[i] = list[used];
            } else i += 1;
        }
    }

    fn find(to: u64, buffer: Handle) ?Skipped {
        hold();
        defer release();
        for (list[0..used]) |s| if (s.to == to) {
            if (s.buffer != buffer) astray +%= 1;
            return s;
        };
        return null;
    }
};

/// Whether copies can be left out
fn canSkip() bool {
    return shared and !bound_otherwise and real.vkDestroyBuffer != null and real.vkCreateBuffer != null and
        real.vkCmdBindVertexBuffers != null and real.vkCmdBindIndexBuffer != null;
}

/// Until it is called with 0, what this thread has SDL copy from one buffer to
/// another is only drawn from, and in the same command buffer.  Whether that
/// makes a difference here
fn urt_vulkan_straight(on: c_int) callconv(.c) c_int {
    straight = on != 0;
    return @intFromBool(canSkip());
}

/// How many copies were left out, and how often one would have been needed
fn urt_vulkan_counts(out: *[2]u32) callconv(.c) void {
    skipped.hold();
    defer skipped.release();
    out.* = .{ skipped.count, skipped.astray };
}

const ours = struct {
    fn vkCreateDevice(physical: Handle, info: *const anyopaque, allocator: ?*const anyopaque, device: *Handle) callconv(.c) c_int {
        shared = false;
        if (real.vkGetPhysicalDeviceProperties) |get| {
            var properties: Properties align(16) = undefined;
            properties.kind = 0;
            get(physical, &properties);
            // VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU, and _CPU
            shared = properties.kind == 1 or properties.kind == 4;
        }
        return real.vkCreateDevice.?(physical, info, allocator, device);
    }

    fn vkCreateBuffer(device: Handle, info: *const BufferInfo, allocator: ?*const anyopaque, buffer: *u64) callconv(.c) c_int {
        var changed = info.*;
        // what is only for copying may be drawn from now
        if (shared and info.usage != 0 and info.usage & ~@as(u32, buffer_copied) == 0) changed.usage |= buffer_drawn_from;
        return real.vkCreateBuffer.?(device, &changed, allocator, buffer);
    }

    fn vkDestroyBuffer(device: Handle, buffer: u64, allocator: ?*const anyopaque) callconv(.c) void {
        if (buffer != 0) skipped.forget(buffer);
        real.vkDestroyBuffer.?(device, buffer, allocator);
    }

    fn vkCmdCopyBuffer(buffer: Handle, from: u64, to: u64, count: u32, parts: [*]const Part) callconv(.c) void {
        if (straight and count == 1 and parts[0].to == 0 and canSkip() and
            skipped.put(.{ .to = to, .from = from, .at = parts[0].from, .buffer = buffer })) return;
        skipped.forget(to);
        real.vkCmdCopyBuffer.?(buffer, from, to, count, parts);
    }

    fn vkCmdBindVertexBuffers(buffer: Handle, first: u32, count: u32, buffers: [*]const u64, offsets: [*]const u64) callconv(.c) void {
        const bind = real.vkCmdBindVertexBuffers.?;
        for (0..count) |i| {
            const s = skipped.find(buffers[i], buffer) orelse {
                bind(buffer, first + @as(u32, @intCast(i)), 1, buffers + i, offsets + i);
                continue;
            };
            bind(buffer, first + @as(u32, @intCast(i)), 1, @ptrCast(&s.from), &.{offsets[i] + s.at});
        }
    }

    fn vkCmdBindIndexBuffer(buffer: Handle, indexes: u64, offset: u64, kind: c_int) callconv(.c) void {
        const s: Skipped = skipped.find(indexes, buffer) orelse .{ .from = indexes };
        real.vkCmdBindIndexBuffer.?(buffer, s.from, offset + s.at, kind);
    }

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
    inline for (.{ "vkCreateBuffer", "vkDestroyBuffer", "vkCmdCopyBuffer", "vkCmdBindVertexBuffers", "vkCmdBindIndexBuffer" }) |wrapped| {
        if (is(name, wrapped)) {
            @field(real, wrapped) = @ptrCast(found);
            return @ptrCast(&@field(ours, wrapped));
        }
    }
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
    for ([_][]const u8{ "vkCmdBindVertexBuffers2", "vkCmdBindVertexBuffers2EXT", "vkCmdBindIndexBuffer2", "vkCmdBindIndexBuffer2KHR" }) |other|
        if (is(name, other)) {
            bound_otherwise = true;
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
    if (is(name, "vkCreateDevice")) {
        real.vkCreateDevice = @ptrCast(found);
        real.vkGetPhysicalDeviceProperties = @ptrCast(instance_proc.?(instance, "vkGetPhysicalDeviceProperties"));
        return @ptrCast(&ours.vkCreateDevice);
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
    if (!builtin.is_test) {
        @export(&instanceProc, .{ .name = "vkGetInstanceProcAddr" });
        @export(&urt_vulkan_straight, .{ .name = "urt_vulkan_straight" });
        @export(&urt_vulkan_counts, .{ .name = "urt_vulkan_counts" });
    }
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
    var kind: c_int = 1;
    var buffer_usage: u32 = 0;
    var next_buffer: u64 = 500;
    var copied: u32 = 0;
    /// place, buffer and offset of what was bound; the place of the indexes is 99
    var bound: [4][3]u64 = undefined;
    var binds: usize = 0;

    fn vkCreateDevice(_: Handle, _: *const anyopaque, _: ?*const anyopaque, _: *Handle) callconv(.c) c_int {
        return 7;
    }
    fn vkGetPhysicalDeviceProperties(_: Handle, out: *Properties) callconv(.c) void {
        out.kind = kind;
    }
    fn vkCreateBuffer(_: Handle, asked: *const BufferInfo, _: ?*const anyopaque, out: *u64) callconv(.c) c_int {
        buffer_usage = asked.usage;
        next_buffer += 1;
        out.* = next_buffer;
        return 0;
    }
    fn vkDestroyBuffer(_: Handle, buffer: u64, _: ?*const anyopaque) callconv(.c) void {
        destroyed = buffer;
    }
    fn vkCmdCopyBuffer(_: Handle, _: u64, _: u64, count: u32, _: [*]const Part) callconv(.c) void {
        copied += count;
    }
    fn vkCmdBindVertexBuffers(_: Handle, first: u32, count: u32, buffers: [*]const u64, offsets: [*]const u64) callconv(.c) void {
        for (0..count) |i| {
            bound[binds] = .{ first + i, buffers[i], offsets[i] };
            binds += 1;
        }
    }
    fn vkCmdBindIndexBuffer(_: Handle, buffer: u64, offset: u64, _: c_int) callconv(.c) void {
        bound[binds] = .{ 99, buffer, offset };
        binds += 1;
    }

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
        inline for (.{ "vkCreateImage", "vkDestroyImage", "vkCmdPipelineBarrier", "vkCmdCopyImage", "vkCmdClearDepthStencilImage", "vkCreateDevice", "vkGetPhysicalDeviceProperties", "vkCreateBuffer", "vkDestroyBuffer", "vkCmdCopyBuffer", "vkCmdBindVertexBuffers", "vkCmdBindIndexBuffer" }) |n|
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
        bound_otherwise = false;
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

/// The same for buffers, on a card of this kind (VkPhysicalDeviceType)
const Buffers = struct {
    destroy: @typeInfo(@TypeOf(real.vkDestroyBuffer)).optional.child,
    create: @typeInfo(@TypeOf(real.vkCreateBuffer)).optional.child,
    copy: @typeInfo(@TypeOf(real.vkCmdCopyBuffer)).optional.child,
    vertexes: @typeInfo(@TypeOf(real.vkCmdBindVertexBuffers)).optional.child,
    indexes: @typeInfo(@TypeOf(real.vkCmdBindIndexBuffer)).optional.child,

    fn start(kind: c_int, missing: []const u8) !Buffers {
        _ = Fake.start(missing);
        Fake.kind = kind;
        Fake.copied = 0;
        Fake.binds = 0;
        skipped.used = 0;
        skipped.count = 0;
        skipped.astray = 0;
        straight = false;
        var device: Handle = null;
        const make: @typeInfo(@TypeOf(real.vkCreateDevice)).optional.child = @ptrCast(instanceProc(null, "vkCreateDevice").?);
        try testing.expectEqual(7, make(null, &Fake.next_buffer, null, &device));
        return .{
            .create = @ptrCast(deviceProc(null, "vkCreateBuffer").?),
            .destroy = @ptrCast(deviceProc(null, "vkDestroyBuffer").?),
            .copy = @ptrCast(deviceProc(null, "vkCmdCopyBuffer").?),
            .vertexes = @ptrCast(deviceProc(null, "vkCmdBindVertexBuffers").?),
            .indexes = @ptrCast(deviceProc(null, "vkCmdBindIndexBuffer") orelse &Fake.other),
        };
    }
    fn buffer(b: Buffers, usage: u32) u64 {
        var out: u64 = 0;
        _ = b.create(null, &.{ .size = 64, .usage = usage }, null, &out);
        return out;
    }
};
const one: Handle = @ptrFromInt(8);
const two: Handle = @ptrFromInt(16);

test "with memory of its own, a card gets its buffers and copies as SDL asks" {
    for ([_]c_int{ 0, 2, 3 }) |kind| {
        const b = try Buffers.start(kind, "");
        const from = b.buffer(3);
        try testing.expectEqual(3, Fake.buffer_usage);
        try testing.expectEqual(0, urt_vulkan_straight(1));
        b.copy(one, from, 900, 1, &.{.{ .from = 0, .to = 0, .size = 64 }});
        b.vertexes(one, 0, 1, &.{900}, &.{4});
        try testing.expectEqual(1, Fake.copied);
        try testing.expectEqual([3]u64{ 0, 900, 4 }, Fake.bound[0]);
    }
}

test "with the processor's memory, what was written is drawn from where it is" {
    for ([_]c_int{ 1, 4 }) |kind| {
        const b = try Buffers.start(kind, "");
        const from = b.buffer(3);
        try testing.expectEqual(0xc3, Fake.buffer_usage);
        const to = b.buffer(0x83);
        try testing.expectEqual(0x83, Fake.buffer_usage); // (what isn't only for copies stays)
        _ = b.buffer(0x13);
        try testing.expectEqual(0x13, Fake.buffer_usage);
        try testing.expectEqual(1, urt_vulkan_straight(1));
        b.copy(one, from, to, 1, &.{.{ .from = 256, .to = 0, .size = 64 }});
        _ = urt_vulkan_straight(0);
        try testing.expectEqual(0, Fake.copied);
        b.vertexes(one, 2, 3, &.{ 77, to, 78 }, &.{ 1, 32, 3 });
        b.indexes(one, to, 8, 1);
        try testing.expectEqual([4][3]u64{ .{ 2, 77, 1 }, .{ 3, from, 288 }, .{ 4, 78, 3 }, .{ 99, from, 264 } }, Fake.bound);
        Fake.binds = 0;
        b.indexes(one, 79, 8, 1);
        try testing.expectEqual([3]u64{ 99, 79, 8 }, Fake.bound[0]);
        var counts: [2]u32 = undefined;
        urt_vulkan_counts(&counts);
        try testing.expectEqual([2]u32{ 1, 0 }, counts);
        // elsewhere it isn't known what is there
        b.vertexes(two, 0, 1, &.{to}, &.{0});
        urt_vulkan_counts(&counts);
        try testing.expectEqual([2]u32{ 1, 1 }, counts);
    }
}

test "a copy is made when the program doesn't say so, or it is more than one can stand for" {
    const b = try Buffers.start(1, "");
    b.copy(one, 5, 6, 1, &.{.{ .from = 0, .to = 0, .size = 64 }});
    try testing.expectEqual(1, Fake.copied);
    _ = urt_vulkan_straight(1);
    b.copy(one, 5, 6, 1, &.{.{ .from = 0, .to = 4, .size = 64 }});
    b.copy(one, 5, 6, 2, &.{ .{ .from = 0, .to = 0, .size = 4 }, .{ .from = 8, .to = 4, .size = 4 } });
    try testing.expectEqual(4, Fake.copied);
    try testing.expectEqual(0, skipped.count);
    // one that is made ends one that was left out before
    b.copy(one, 5, 6, 1, &.{.{ .from = 0, .to = 0, .size = 64 }});
    _ = urt_vulkan_straight(0);
    b.copy(one, 7, 6, 1, &.{.{ .from = 0, .to = 0, .size = 64 }});
    b.vertexes(one, 0, 1, &.{6}, &.{0});
    try testing.expectEqual([3]u64{ 0, 6, 0 }, Fake.bound[0]);
}

test "the last copy counts, and none of a buffer that is gone" {
    const b = try Buffers.start(1, "");
    _ = urt_vulkan_straight(1);
    for ([_]u64{ 20, 21, 22 }) |from| b.copy(one, from, 6, 1, &.{.{ .from = 0, .to = 0, .size = 64 }});
    b.copy(one, 30, 7, 1, &.{.{ .from = 0, .to = 0, .size = 64 }});
    try testing.expectEqual(2, skipped.used);
    b.vertexes(one, 0, 2, &.{ 6, 7 }, &.{ 0, 0 });
    try testing.expectEqual([2][3]u64{ .{ 0, 22, 0 }, .{ 1, 30, 0 } }, Fake.bound[0..2].*);
    b.destroy(null, 22, null);
    b.destroy(null, 7, null);
    try testing.expectEqual(7, Fake.destroyed);
    try testing.expectEqual(0, skipped.used);
    Fake.binds = 0;
    b.vertexes(one, 0, 2, &.{ 6, 7 }, &.{ 0, 0 });
    try testing.expectEqual([2][3]u64{ .{ 0, 6, 0 }, .{ 1, 7, 0 } }, Fake.bound[0..2].*);
}

test "copies are made when there is no room to note more, or not all that is needed" {
    const b = try Buffers.start(1, "");
    _ = urt_vulkan_straight(1);
    for (0..skipped.list.len + 3) |i| b.copy(one, 5, 100 + i, 1, &.{.{ .from = 0, .to = 0, .size = 64 }});
    try testing.expectEqual(3, Fake.copied);
    b.vertexes(one, 0, 2, &.{ 100 + skipped.list.len - 1, 100 + skipped.list.len }, &.{ 0, 0 });
    try testing.expectEqual(5, Fake.bound[0][1]);
    try testing.expectEqual(100 + skipped.list.len, Fake.bound[1][1]);

    const less = try Buffers.start(1, "vkCmdBindIndexBuffer");
    try testing.expectEqual(0, urt_vulkan_straight(1));
    less.copy(one, 5, 6, 1, &.{.{ .from = 0, .to = 0, .size = 64 }});
    try testing.expectEqual(1, Fake.copied);
    // the kind of card isn't known
    _ = try Buffers.start(1, "vkGetPhysicalDeviceProperties");
    try testing.expectEqual(0, urt_vulkan_straight(1));
}

test "copies are made for one who may draw in ways that aren't known here" {
    for ([_][*:0]const u8{ "vkCmdBindVertexBuffers2", "vkCmdBindVertexBuffers2EXT", "vkCmdBindIndexBuffer2", "vkCmdBindIndexBuffer2KHR" }) |later| {
        const b = try Buffers.start(1, "");
        _ = deviceProc(null, later);
        try testing.expectEqual(0, urt_vulkan_straight(1));
        b.copy(one, 5, 6, 1, &.{.{ .from = 0, .to = 0, .size = 64 }});
        try testing.expectEqual(1, Fake.copied);
        // and the depth buffer's bit has nothing to do with it
        try testing.expect(!unknown);
    }
}

test "what one thread says isn't meant for another's copies" {
    const b = try Buffers.start(1, "");
    _ = urt_vulkan_straight(1);
    const other = try std.Thread.spawn(.{}, struct {
        fn run(x: Buffers) void {
            x.copy(two, 5, 6, 1, &.{.{ .from = 0, .to = 0, .size = 64 }});
        }
    }.run, .{b});
    other.join();
    try testing.expectEqual(1, Fake.copied);
}

test "other functions are the real ones, and what isn't there isn't" {
    _ = Fake.start("");
    try testing.expectEqual(@as(Function, &Fake.other), instanceProc(null, "vkCreateInstance"));
    try testing.expectEqual(@as(Function, &Fake.other), deviceProc(null, "vkCreateFence"));
    try testing.expectEqual(null, instanceProc(null, "vkNothing"));
    try testing.expectEqual(null, deviceProc(null, "vkNothing"));
    try testing.expectEqual(@as(Function, @ptrCast(&instanceProc)), instanceProc(null, "vkGetInstanceProcAddr"));
    try testing.expectEqual(@as(Function, @ptrCast(&deviceProc)), deviceProc(null, "vkGetDeviceProcAddr"));
}
