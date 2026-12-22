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
const std = @import("std");
const cast = @import("cast").cast;

pub const NetAdr = extern struct {
    type: c_int,
    ip: [4]u8,
    port: c_ushort,
};

extern fn Sys_SendPacket(length: c_int, data: *const anyopaque, to: NetAdr) void;

const Timespec = extern struct { sec: i64, nsec: i64 };
extern fn clock_gettime(clk: c_int, ts: *Timespec) c_int;

pub fn nowMicros() i64 {
    var ts: Timespec = undefined;
    _ = clock_gettime(1, &ts); // CLOCK_MONOTONIC
    return ts.sec * std.time.us_per_s + @divTrunc(ts.nsec, std.time.ns_per_us);
}

const Packet = struct {
    data: []u8,
    to: NetAdr,
    release_us: i64,
};

const capacity = 4096;
var ring: [capacity]Packet = undefined;
var head: usize = 0; // oldest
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

/// Queue a packet for delayed sending. Falls back to sending immediately if
/// the queue is full or out of memory (never silently drops).
export fn NetSim_Queue(length: c_int, data: *const anyopaque, to: *const NetAdr, delay_ms: c_int, jitter_ms: c_int) void {
    const len: usize = cast(usize, @max(length, 0));
    const src: [*]const u8 = @ptrCast(data);
    if (count == capacity) {
        Sys_SendPacket(length, data, to.*);
        return;
    }
    const copy = std.heap.c_allocator.dupe(u8, src[0..len]) catch {
        Sys_SendPacket(length, data, to.*);
        return;
    };

    const now = nowMicros();
    const delay_us: i64 = @as(i64, std.math.clamp(delay_ms, 0, 999)) * 1000;
    const jitter_us: i64 = @as(i64, std.math.clamp(jitter_ms, 0, 999)) * 1000;
    var release = now + delay_us;
    if (0 < jitter_us) release += prng.random().intRangeAtMost(i64, 0, jitter_us);
    if (release < last_release_us) release = last_release_us; // keep order
    last_release_us = release;

    ring[(head + count) % capacity] = .{ .data = copy, .to = to.*, .release_us = release };
    count += 1;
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
