//! The part of the picture that the players' shadows are in: one box around all
//! of them, as each is put on the picture only once.
const std = @import("std");

/// Left, top, right and bottom, the last two not in it
pub const Box = [4]i32;

pub fn around(before: ?Box, new: Box) Box {
    const b = before orelse return new;
    return .{ @min(b[0], new[0]), @min(b[1], new[1]), @max(b[2], new[2]), @max(b[3], new[3]) };
}

/// `box`, of a mask of size `mask`, in the scene, and within `part` of that; null
/// if nothing is.  The mask is read between its pixels, so what is beside the
/// box can still get a little of it
pub fn inScene(box: Box, mask: [2]u32, scene: [2]u32, part: Box) ?Box {
    var out: Box = undefined;
    for (0..2) |i| {
        const low: i64 = @divFloor(@as(i64, box[i] - 1) * scene[i], mask[i]);
        const high: i64 = -@divFloor(-@as(i64, box[i + 2] + 1) * scene[i], mask[i]);
        out[i] = @intCast(@max(low, part[i]));
        out[i + 2] = @intCast(@min(high, part[i + 2]));
        if (out[i + 2] <= out[i]) return null;
    }
    return out;
}

const testing = std.testing;

test "one box around all" {
    const one = around(null, .{ 10, 20, 30, 40 });
    try testing.expectEqual(Box{ 10, 20, 30, 40 }, one);
    try testing.expectEqual(Box{ 5, 20, 30, 90 }, around(one, .{ 5, 60, 8, 90 }));
}

test "as large as the mask: a pixel more on each side, within the part" {
    const size = [2]u32{ 640, 480 };
    try testing.expectEqual(Box{ 9, 19, 31, 41 }, inScene(.{ 10, 20, 30, 40 }, size, size, .{ 0, 0, 640, 480 }).?);
    try testing.expectEqual(Box{ 0, 0, 640, 480 }, inScene(.{ 0, 0, 640, 480 }, size, size, .{ 0, 0, 640, 480 }).?);
    try testing.expectEqual(Box{ 15, 19, 25, 41 }, inScene(.{ 10, 20, 30, 40 }, size, size, .{ 15, 0, 25, 480 }).?);
    try testing.expectEqual(null, inScene(.{ 10, 20, 30, 40 }, size, size, .{ 31, 0, 640, 480 }));
}

test "a larger scene, and a smaller one: rounded outwards" {
    try testing.expectEqual(Box{ 18, 38, 62, 82 }, inScene(.{ 10, 20, 30, 40 }, .{ 640, 480 }, .{ 1280, 960 }, .{ 0, 0, 1280, 960 }).?);
    try testing.expectEqual(Box{ 6, 12, 21, 28 }, inScene(.{ 10, 20, 30, 40 }, .{ 640, 480 }, .{ 427, 320 }, .{ 0, 0, 427, 320 }).?);
}
