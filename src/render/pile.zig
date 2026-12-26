//! What has been handed to the graphics card since a frame was last shown.  SDL
//! clears away what is done only then, or when it is waited for: until that it
//! keeps a fence and the memory for each upload.  With NVIDIA's driver a fence
//! holds a file open, and while a map loads there are thousands of uploads.

const std = @import("std");

pub const Pile = struct {
    count: u32 = 0,
    bytes: u64 = 0,

    pub const most_count = 64;
    pub const most_bytes = 32 << 20;

    pub fn add(p: *Pile, bytes: u32) void {
        p.count += 1;
        p.bytes += bytes;
    }

    /// Whether to wait for the card, and so have it cleared away
    pub fn high(p: *const Pile) bool {
        return most_count <= p.count or most_bytes <= p.bytes;
    }

    pub fn clear(p: *Pile) void {
        p.* = .{};
    }
};

const testing = std.testing;

test "many small ones" {
    var p: Pile = .{};
    for (1..Pile.most_count) |_| {
        p.add(4);
        try testing.expect(!p.high());
    }
    p.add(4);
    try testing.expect(p.high());
    p.clear();
    try testing.expectEqual(Pile{}, p);
}

test "a few large ones" {
    var p: Pile = .{};
    p.add(Pile.most_bytes / 2);
    p.add(Pile.most_bytes / 2 - 1);
    try testing.expect(!p.high());
    p.add(1);
    try testing.expect(p.high());
}

test "more bytes than fit in 32 bits" {
    var p: Pile = .{};
    p.add(std.math.maxInt(u32));
    p.add(std.math.maxInt(u32));
    try testing.expect(p.high());
}
