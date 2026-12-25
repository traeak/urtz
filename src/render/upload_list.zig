//! A list that is written straight into the memory the GPU copies from, so
//! that a frame's geometry is written once.  That memory may be uncached
//! (write-combined): only write to it, from its start on, and don't read it.
const std = @import("std");
const cast = @import("cast").cast;

/// `Memory`: where the memory comes from, with
///   const Buffer
///   fn create(bytes: u32) ?Buffer
///   fn map(Buffer) ?[*]u8         other memory than what the GPU still reads
///   fn unmap(Buffer) void
///   fn release(Buffer) void       the GPU may still read it
pub fn UploadList(comptime T: type, comptime Memory: type, comptime least: u32) type {
    return struct {
        const Self = @This();

        buffer: ?Memory.Buffer = null,
        /// while it's written
        map: ?[*]T = null,
        /// in items
        cap: u32 = 0,
        len: u32 = 0,

        /// Room for `n` more, all of which are to be written; null without memory
        pub fn add(self: *Self, n: u32) ?[]T {
            if (n == 0) return &.{};
            const need = std.math.add(u32, self.len, n) catch return null;
            if (self.cap < need) {
                if (!self.grow(need)) return null;
            } else if (self.map == null) self.map = mapped(self.buffer.?) orelse return null;
            const room = self.map.?[self.len..need];
            self.len = need;
            return room;
        }

        pub fn append(self: *Self, items: []const T) bool {
            const room = self.add(cast(u32, items.len)) orelse return false;
            @memcpy(room, items);
            return true;
        }

        pub fn bytes(self: *const Self) u32 {
            return self.len * @sizeOf(T);
        }

        /// Before the GPU is told to copy it.  Then clear() starts the next
        pub fn finish(self: *Self) void {
            if (self.map != null) Memory.unmap(self.buffer.?);
            self.map = null;
        }

        /// (what is mapped stays so: the GPU was told nothing about it)
        pub fn clear(self: *Self) void {
            self.len = 0;
        }

        pub fn deinit(self: *Self) void {
            self.finish();
            if (self.buffer) |b| Memory.release(b);
            self.* = .{};
        }

        fn mapped(b: Memory.Buffer) ?[*]T {
            return @ptrCast(@alignCast(Memory.map(b) orelse return null));
        }

        /// Without memory for more, it stays as it is
        fn grow(self: *Self, need: u32) bool {
            const most = std.math.maxInt(u32) / @sizeOf(T);
            if (most < need) return false;
            const cap = @min(@max(self.cap *| 2, least, need), most);
            const buffer = Memory.create(cap * @sizeOf(T)) orelse return false;
            const map = mapped(buffer) orelse {
                Memory.release(buffer);
                return false;
            };
            // reads what may be uncached, but seldom: it doubles
            if (self.map) |old| @memcpy(map[0..self.len], old[0..self.len]);
            const len = self.len;
            self.deinit();
            self.* = .{ .buffer = buffer, .map = map, .cap = cap, .len = len };
            return true;
        }
    };
}

/// Memory that notices what is not allowed with the GPU's
const Fake = struct {
    const Buffer = *Block;
    const Block = struct { data: []align(16) u8, mapped: bool };
    var live: u32 = 0;
    var made: u32 = 0;
    var fail_create = false;
    var fail_map = false;

    fn create(size: u32) ?Buffer {
        if (fail_create) return null;
        const b = std.testing.allocator.create(Block) catch return null;
        b.* = .{ .data = std.testing.allocator.alignedAlloc(u8, .@"16", size) catch unreachable, .mapped = false };
        live += 1;
        made += 1;
        return b;
    }
    fn map(b: Buffer) ?[*]u8 {
        if (fail_map) return null;
        std.debug.assert(!b.mapped);
        b.mapped = true;
        @memset(b.data, 0xAA); // what was there before is lost
        return b.data.ptr;
    }
    fn unmap(b: Buffer) void {
        std.debug.assert(b.mapped);
        b.mapped = false;
    }
    fn release(b: Buffer) void {
        std.debug.assert(!b.mapped);
        std.testing.allocator.free(b.data);
        std.testing.allocator.destroy(b);
        live -= 1;
    }
};

test "what is written is there when it has grown, frame after frame" {
    var list: UploadList(u32, Fake, 4) = .{};
    var random = std.Random.DefaultPrng.init(7);
    for (0..200) |frame| {
        var wrote: std.ArrayListUnmanaged(u32) = .empty;
        defer wrote.deinit(std.testing.allocator);
        for (0..random.random().uintLessThan(usize, 20)) |_| {
            var items: [40]u32 = undefined;
            const some = items[0..random.random().uintLessThan(usize, 1 + @min(frame, 39))];
            for (some) |*x| x.* = random.random().int(u32);
            try std.testing.expect(list.append(some));
            try wrote.appendSlice(std.testing.allocator, some);
        }
        try std.testing.expectEqual(wrote.items.len * 4, list.bytes());
        if (list.buffer) |b| try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(wrote.items), b.data[0..list.bytes()]);
        // now and then nothing is drawn: it stays mapped
        if (random.random().boolean()) list.finish();
        list.clear();
    }
    try std.testing.expect(Fake.made < 12);
    try std.testing.expectEqual(1, Fake.live);
    list.deinit();
    list.deinit();
    try std.testing.expectEqual(0, Fake.live);
}

test "without memory for more, what is there stays" {
    var list: UploadList(u32, Fake, 4) = .{};
    defer list.deinit();
    try std.testing.expect(list.append(&.{ 1, 2, 3 }));
    Fake.fail_create = true;
    try std.testing.expect(!list.append(&.{ 4, 5 }));
    Fake.fail_create = false;
    Fake.fail_map = true;
    try std.testing.expect(!list.append(&.{ 4, 5 }));
    Fake.fail_map = false;
    try std.testing.expectEqual(null, list.add(std.math.maxInt(u32)));
    try std.testing.expectEqual(null, list.add(std.math.maxInt(u32) / 4));
    try std.testing.expect(list.append(&.{4}));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, list.map.?[0..list.len]);
    // and when it can't be mapped again
    list.finish();
    list.clear();
    Fake.fail_map = true;
    try std.testing.expect(!list.append(&.{5}));
    Fake.fail_map = false;
    try std.testing.expect(list.append(&.{5}));
    try std.testing.expectEqual(1, list.len);
}
