//! src/server/bans.zig: bans whose time is over
const std = @import("std");
const testing = std.testing;
const c = @import("server_c");
const bans = @import("bans.zig");

test "whose time is over is taken off" {
    const never: u32 = 0xffffffff;
    var list = [_]bans.Ban{
        .{ .address = 0x0100007f, .ends = never, .port = 0 },
        .{ .address = 1, .ends = 99, .port = 7 },
        .{ .address = 2, .ends = 100, .port = 0 },
        .{ .address = 3, .ends = 101, .port = 0 },
        .{ .address = -1, .ends = 5, .port = 0 },
        .{ .address = 0, .ends = 0, .port = 0 }, // never used
        .{ .address = -2, .ends = 0x80000000, .port = 0 }, // (the game compares them unsigned)
    };
    bans.expire(&list, 100);
    const want = [_]i32{ 0x0100007f, -1, 2, 3, -1, -1, -2 };
    for (list, want) |ban, address| try testing.expectEqual(address, ban.address);
    try testing.expectEqual(99, list[1].ends); // and nothing else changes
    try testing.expectEqual(7, list[1].port);
    bans.expire(&list, 0); // a new year
    try testing.expectEqual(2, list[2].address);
}

test "the minute of the year" {
    var now = std.mem.zeroes(c.qtime_t);
    now.tm_yday = 2;
    now.tm_hour = 3;
    now.tm_min = 4;
    now.tm_sec = 59;
    try testing.expectEqual(2 * 1440 + 3 * 60 + 4, bans.minute(&now));
}

test "once a server frame, and at once in a new game" {
    bans.forget();
    try testing.expect(bans.due(0));
    try testing.expect(!bans.due(0));
    try testing.expect(bans.due(50));
    try testing.expect(!bans.due(50));
    bans.restart();
    try testing.expect(bans.due(50));
}

test "only the version of the game that is known is changed" {
    var code: [500000]u8 = @splat(0);
    code[445579] = 8;
    std.mem.writeInt(i32, code[445580..][0..4], 252067, .little);
    bans.fixGame(&code, 1);
    try testing.expect(!bans.is(bans.call));
    try testing.expectEqual(252067, std.mem.readInt(i32, code[445580..][0..4], .little));
    bans.fixGame(&code, 0x5a001c44);
    try testing.expect(bans.is(bans.call));
    try testing.expect(!bans.is(bans.call + 1));
    try testing.expectEqual(-701, std.mem.readInt(i32, code[445580..][0..4], .little));
    bans.forget();
    try testing.expect(!bans.is(bans.call));
}
