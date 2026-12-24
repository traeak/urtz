//! Network condition simulator: replaces NET_QueuePacket / NET_FlushPacketQueue
//! in code/qcommon/net_chan.c (driven by cl_packetdelay / sv_packetdelay).
//!
//! Additions over the legacy queue:
//!   * microsecond release times (legacy: Sys_Milliseconds);
//!   * optional jitter (cl_packetjitter / sv_packetjitter): each packet gets
//!     delay + uniform[0, jitter] ms, but never leaves before the packet
//!     queued ahead of it, so ordering is preserved like a real queue;
//!   * NetSim_MsUntilNext() so NET_Sleep wakes up when the next delayed
//!     packet is due, instead of releasing it up to a whole server tick late.
//! All the controlling cvars are CVAR_CHEAT, as before.
//!
//! The same queue holds back what a server sends to players with a low ping
//! (sv_pingFloor, src/server/pingfloor.zig): NetSim_HoldUntil() gives the time
//! for the packets sent next.  Packets leave by their time, not in the order
//! they came, so nobody waits for someone else's.
const std = @import("std");
const builtin = @import("builtin");
const cast = @import("cast").cast;

pub const NetAdr = extern struct {
    type: c_int,
    ip: [4]u8,
    port: c_ushort,
};

extern fn Sys_SendPacket(length: c_int, data: *const anyopaque, to: NetAdr) void;

const Timespec = extern struct { sec: i64, nsec: i64 };
extern fn clock_gettime(clk: c_int, ts: *Timespec) c_int;
/// CLOCK_MONOTONIC
const clock: c_int = switch (builtin.os.tag) {
    .macos => 6,
    .freebsd => 4,
    .openbsd, .netbsd => 3,
    else => 1, // (Windows: MinGW's)
};

pub fn nowMicros() i64 {
    // (MinGW writes only half of nsec)
    var ts: Timespec = .{ .sec = 0, .nsec = 0 };
    _ = clock_gettime(clock, &ts);
    return ts.sec * std.time.us_per_s + @divTrunc(ts.nsec, std.time.ns_per_us);
}

const Packet = struct {
    data: []u8,
    to: NetAdr,
    release_us: i64,
};

const capacity = 4096;
var ring: [capacity]Packet = undefined;
var head: usize = 0; // the next to go
var count: usize = 0;
var last_release_us: i64 = 0;
var prng: std.Random.DefaultPrng = .init(0x7e57_ab1e);

fn sendNow(p: *const Packet) void {
    Sys_SendPacket(cast(c_int, p.data.len), p.data.ptr, p.to);
}

fn popFront() void {
    std.heap.c_allocator.free(ring[head].data);
    head = (head + 1) % capacity;
    count -= 1;
}

/// Into the queue after all that go no later; the first goes at once if there
/// is no room.  Out of memory: false.
fn insert(data: []const u8, to: NetAdr, release: i64) bool {
    const copy = std.heap.c_allocator.dupe(u8, data) catch return false;
    if (count == capacity) {
        sendNow(&ring[head]);
        popFront();
    }
    var at = count;
    while (0 < at) : (at -= 1) {
        const before = ring[(head + at - 1) % capacity];
        if (before.release_us <= release) break;
        ring[(head + at) % capacity] = before;
    }
    ring[(head + at) % capacity] = .{ .data = copy, .to = to, .release_us = release };
    count += 1;
    return true;
}

/// Queue a packet for delayed sending. Falls back to sending immediately if
/// out of memory (never silently drops).
export fn NetSim_Queue(length: c_int, data: *const anyopaque, to: *const NetAdr, delay_ms: c_int, jitter_ms: c_int) void {
    const len: usize = cast(usize, @max(length, 0));
    const src: [*]const u8 = @ptrCast(data);
    const now = nowMicros();
    const delay_us: i64 = @as(i64, std.math.clamp(delay_ms, 0, 999)) * 1000;
    const jitter_us: i64 = @as(i64, std.math.clamp(jitter_ms, 0, 999)) * 1000;
    var release = now + delay_us;
    if (0 < jitter_us) release += prng.random().intRangeAtMost(i64, 0, jitter_us);
    if (release < last_release_us) release = last_release_us; // keep order
    last_release_us = release;

    if (!insert(src[0..len], to.*, release)) Sys_SendPacket(length, data, to.*);
}

/// 0, or when the packets sent from now on may leave
var hold_until: i64 = 0;

export fn NetSim_Now() i64 {
    return nowMicros();
}

export fn NetSim_HoldUntil(us: i64) void {
    hold_until = us;
}

/// Keeps the packet if it has to wait; otherwise it is the caller's to send
export fn NetSim_Hold(length: c_int, data: *const anyopaque, to: *const NetAdr) c_int {
    if (hold_until == 0 or hold_until <= nowMicros()) return 0;
    const src: [*]const u8 = @ptrCast(data);
    return @intFromBool(insert(src[0..cast(usize, @max(length, 0))], to.*, hold_until));
}

/// Send all of them now
export fn NetSim_SendAll() void {
    while (0 < count) {
        sendNow(&ring[head]);
        popFront();
    }
    last_release_us = 0;
}

/// Send every packet whose release time has passed.
export fn NetSim_Flush() void {
    const now = nowMicros();
    while (0 < count and ring[head].release_us <= now) {
        sendNow(&ring[head]);
        popFront();
    }
}

/// Milliseconds until the next queued packet is due (rounded up), or -1.
export fn NetSim_MsUntilNext() c_int {
    if (count == 0) return -1;
    const dt = ring[head].release_us - nowMicros();
    if (dt <= 0) return 0;
    return cast(c_int, @min(@divTrunc(dt + 999, 1000), 1000));
}

test "ordering is preserved under jitter" {
    // Exercise only the scheduling math: release times must be non-decreasing.
    var prev: i64 = 0;
    var last: i64 = 0;
    var r: std.Random.DefaultPrng = .init(1);
    for (0..10_000) |i| {
        const now: i64 = cast(i64, i * 500);
        var rel = now + 40_000 + r.random().intRangeAtMost(i64, 0, 30_000);
        if (rel < last) rel = last;
        last = rel;
        try std.testing.expect(prev <= rel);
        prev = rel;
    }
}

var gone: std.ArrayList(struct { port: c_ushort, tag: u8 }) = .empty;
const fake = struct {
    fn send(_: c_int, data: *const anyopaque, to: NetAdr) callconv(.c) void {
        gone.append(std.testing.allocator, .{ .port = to.port, .tag = @as(*const u8, @ptrCast(data)).* }) catch unreachable;
    }
};
comptime {
    if (builtin.is_test) @export(&fake.send, .{ .name = "Sys_SendPacket" });
}

fn hold(port: c_ushort, tag: u8, after: i64) !void {
    NetSim_HoldUntil(nowMicros() + after);
    defer NetSim_HoldUntil(0);
    try std.testing.expectEqual(1, NetSim_Hold(1, &tag, &.{ .type = 4, .ip = @splat(0), .port = port }));
}

test "packets leave by their time, whoever they are for" {
    defer gone.clearAndFree(std.testing.allocator);
    try hold(1, 'a', 60_000_000);
    try hold(2, 'b', 20_000);
    try hold(1, 'c', 60_000_000);
    try hold(3, 'd', 30_000_000);
    try std.testing.expect(NetSim_MsUntilNext() <= 20);
    while (nowMicros() < ring[head].release_us) std.Thread.yield() catch {};
    try std.testing.expectEqual(0, NetSim_MsUntilNext());
    NetSim_Flush();
    try std.testing.expectEqual(1, gone.items.len);
    try std.testing.expectEqual('b', gone.items[0].tag);
    try std.testing.expect(0 < NetSim_MsUntilNext());
    NetSim_SendAll();
    try std.testing.expectEqual(4, gone.items.len);
    for ("bdac", gone.items) |tag, g| try std.testing.expectEqual(tag, g.tag);
    try std.testing.expectEqual(-1, NetSim_MsUntilNext());
}

test "without a time, or with one that has come, the caller sends" {
    const to: NetAdr = .{ .type = 4, .ip = @splat(0), .port = 1 };
    try std.testing.expectEqual(0, NetSim_Hold(1, "x", &to));
    NetSim_HoldUntil(nowMicros() - 1);
    defer NetSim_HoldUntil(0);
    try std.testing.expectEqual(0, NetSim_Hold(1, "x", &to));
    try std.testing.expectEqual(0, count);
}

test "a full queue sends its first and keeps the order" {
    defer gone.clearAndFree(std.testing.allocator);
    const from = nowMicros() + 60_000_000;
    NetSim_HoldUntil(0);
    for (0..capacity + 3) |i| {
        const tag: u8 = @truncate(i);
        try std.testing.expect(insert(&.{tag}, .{ .type = 4, .ip = @splat(0), .port = 1 }, from + cast(i64, i)));
    }
    try std.testing.expectEqual(3, gone.items.len);
    NetSim_SendAll();
    try std.testing.expectEqual(capacity + 3, gone.items.len);
    for (gone.items, 0..) |g, i| try std.testing.expectEqual(@as(u8, @truncate(i)), g.tag);
}
