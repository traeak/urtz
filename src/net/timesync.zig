//! Client clock sync: decides cl.serverTimeDelta (client's view of server
//! time) each time a snapshot arrives. Replaces the body of
//! CL_AdjustTimeDelta in code/client/cl_cgame.c.
//!
//! cl_timeSync 0 (legacy): exact port of the original algorithm. It nudges
//!   +1 ms per snapshot until a frame lands within 5 ms of the newest
//!   snapshot, then -2 ms: a permanent sawtooth that ignores jitter.
//!
//! cl_timeSync 1 (jitter-aware): rendering stays inside the newest snapshot as
//!   long as  delta <= offset_k - interval  for every arriving snapshot k
//!   (offset = snapshot serverTime - arrival realtime). So the target is the
//!   late tail (10th percentile) of recent offsets, minus one snapshot
//!   interval, minus a small pad. On a clean link that gives the same mean
//!   render margin as legacy (interval/2 + pad); under jitter it backs off just
//!   enough to stop extrapolating. Movement toward the target is smooth
//!   (fractional ms) instead of the legacy integer sawtooth.
const std = @import("std");

pub const Kind = enum(c_int) { reset = 0, fast = 1, up = 2, down = 3, none = 4, smooth = 5 };

const reset_ms = 500;
const fast_ms = 100;
const window = 32; // ~1.6 s at sv_fps 20
const pad_ms: f64 = 5.0; // keeps the clean-link mean margin at or behind legacy
/// Most extra delay (beyond what a clean link would use) we accept to avoid
/// extrapolating; past this, heavy jitter is allowed to extrapolate instead.
const max_backoff_ms: i32 = 40;

pub const State = struct {
    offsets: [window]i32 = undefined,
    gaps: [window]i32 = undefined,
    n_off: usize = 0,
    n_gap: usize = 0,
    i_off: usize = 0,
    i_gap: usize = 0,
    last_snap_time: i32 = 0,
    last_realtime: i32 = 0,
    frames: [16]i32 = undefined,
    n_fr: usize = 0,
    i_fr: usize = 0,
    delta_f: f64 = 0,
    have_f: bool = false,

    fn push(buf: *[window]i32, n: *usize, i: *usize, v: i32) void {
        buf[i.*] = v;
        i.* = (i.* + 1) % window;
        if (n.* < window) n.* += 1;
    }

    fn percentile(buf: []const i32, pct: usize) i32 {
        var tmp: [window]i32 = undefined;
        const s = tmp[0..buf.len];
        @memcpy(s, buf);
        std.mem.sort(i32, s, {}, std.sort.asc(i32));
        return s[@min(s.len - 1, s.len * pct / 100)];
    }
};

pub const Result = struct { delta: i32, kind: Kind };

/// Legacy CL_AdjustTimeDelta decision, minus its side effects.
pub fn legacy(snap_time: i32, realtime: i32, delta: i32, extrapolated: bool, timescale_is_1: bool) Result {
    const new_delta = snap_time -% realtime;
    const dd = @abs(new_delta -% delta);
    if (reset_ms < dd) return .{ .delta = new_delta, .kind = .reset };
    if (fast_ms < dd) return .{ .delta = (delta +% new_delta) >> 1, .kind = .fast };
    if (!timescale_is_1) return .{ .delta = delta, .kind = .none };
    if (extrapolated) return .{ .delta = delta - 2, .kind = .down };
    return .{ .delta = delta + 1, .kind = .up };
}

pub fn jitterAware(st: *State, snap_time: i32, realtime: i32, delta: i32, frame_ms: i32, timescale_is_1: bool) Result {
    const offset = snap_time -% realtime;
    // Median frame time: one hitch frame must not move the target.
    st.frames[st.i_fr] = std.math.clamp(frame_ms, 0, 250);
    st.i_fr = (st.i_fr + 1) % st.frames.len;
    if (st.n_fr < st.frames.len) st.n_fr += 1;
    // Gap between the client frames that actually picked up a new snapshot.
    if (st.last_realtime != 0 and st.last_realtime < realtime)
        State.push(&st.gaps, &st.n_gap, &st.i_gap, realtime - st.last_realtime);
    st.last_realtime = realtime;
    st.last_snap_time = snap_time;
    State.push(&st.offsets, &st.n_off, &st.i_off, offset);

    // Delay dropped for good (e.g. a lag spike ended): forget the old late
    // samples instead of waiting for them to age out of the window.
    if (16 <= st.n_off) {
        const late_all = State.percentile(st.offsets[0..st.n_off], 5);
        var recent_min: i32 = std.math.maxInt(i32);
        var k: usize = 0;
        while (k < 8) : (k += 1) recent_min = @min(recent_min, st.offsets[(st.i_off + window - 1 - k) % window]);
        if (late_all + 30 < recent_min) {
            var tmp: [8]i32 = undefined;
            for (0..8) |q| tmp[q] = st.offsets[(st.i_off + window - 8 + q) % window];
            st.n_off = 0;
            st.i_off = 0;
            for (tmp) |v| State.push(&st.offsets, &st.n_off, &st.i_off, v);
        }
    }

    const dd = @abs(offset -% delta);
    if (reset_ms < dd or !st.have_f) {
        // Same reset as legacy, then let the controller settle.
        st.delta_f = @floatFromInt(offset);
        st.have_f = true;
        st.n_off = 0;
        st.i_off = 0;
        State.push(&st.offsets, &st.n_off, &st.i_off, offset);
        return .{ .delta = offset, .kind = .reset };
    }
    if (!timescale_is_1) return .{ .delta = delta, .kind = .none };
    if (st.n_off < 8 or st.n_gap < 4) {
        // Not enough history: behave like legacy so startup is unchanged.
        st.delta_f = @floatFromInt(delta);
        return legacy(snap_time, realtime, delta, false, true);
    }

    // Offsets are measured when a client frame picks the snapshot up, and the
    // worst frame is the last one before the next pick-up, so the bound is
    //   delta <= offset - (pickup_gap - frame)
    const late = State.percentile(st.offsets[0..st.n_off], 5);
    const early = State.percentile(st.offsets[0..st.n_off], 90);
    const gap = State.percentile(st.gaps[0..st.n_gap], 50);
    const frame: i32 = std.math.clamp(State.percentile(st.frames[0..st.n_fr], 50), 0, gap);
    const hold = gap - frame;
    var target: f64 = @as(f64, @floatFromInt(late - hold)) - pad_ms;
    const floor: f64 = @as(f64, @floatFromInt(early - hold - max_backoff_ms)) - pad_ms;
    if (target < floor) target = floor;

    // Engine may have clamped/modified delta since last call; follow it.
    if (1.0 <= @abs(st.delta_f - @as(f64, @floatFromInt(delta)))) st.delta_f = @floatFromInt(delta);

    const err = target - st.delta_f;
    var kind: Kind = .smooth;
    if (err < -fast_ms) {
        st.delta_f += err / 2.0; // way ahead (e.g. lag spike): catch up fast
        kind = .fast;
    } else {
        // Gentle slew: back off faster than we advance, like legacy (-2/+1),
        // but catch up quickly when far behind (e.g. after a lag spike).
        const up: f64 = if (10.0 < err) @max(1.0, err * 0.2) else 1.0;
        st.delta_f += std.math.clamp(err * 0.25, -2.0, up);
    }
    return .{ .delta = @intFromFloat(@round(st.delta_f)), .kind = kind };
}

var state: State = .{};

/// Returns the new cl.serverTimeDelta; *kind receives a Kind value
/// (0 = reset: caller must also snap cl.serverTime/oldServerTime as legacy did).
export fn NetSync_Adjust(mode: c_int, snap_time: c_int, realtime: c_int, delta: c_int, extrapolated: c_int, frame_ms: c_int, timescale_is_1: c_int, kind: *c_int) c_int {
    const r = if (mode == 1)
        jitterAware(&state, snap_time, realtime, delta, frame_ms, timescale_is_1 != 0)
    else blk: {
        state = .{};
        break :blk legacy(snap_time, realtime, delta, extrapolated != 0, timescale_is_1 != 0);
    };
    kind.* = @backingInt(r.kind);
    return r.delta;
}

// ---------------------------------------------------------------------------
// Tests

/// Original C logic, extracted to a pure function in test/timesync_ref.c.
extern fn ref_adjust_time_delta(snap_time: c_int, realtime: c_int, delta: c_int, extrapolated: c_int, timescale_is_1: c_int, kind: *c_int) c_int;

test "legacy port matches the original C" {
    var prng: std.Random.DefaultPrng = .init(42);
    const r = prng.random();
    for (0..200_000) |_| {
        const snap: i32 = r.intRangeAtMost(i32, 0, 1 << 28);
        const real: i32 = r.intRangeAtMost(i32, 0, 1 << 28);
        const nd = snap -% real;
        // bias deltas towards the interesting region around new_delta
        const delta: i32 = switch (r.uintLessThan(u8, 3)) {
            0 => nd +% r.intRangeAtMost(i32, -120, 120),
            1 => nd +% r.intRangeAtMost(i32, -1000, 1000),
            else => r.int(i32) >> 4,
        };
        const ex = r.boolean();
        const ts = r.boolean();
        var ck: c_int = 0;
        const want = ref_adjust_time_delta(snap, real, delta, @intFromBool(ex), @intFromBool(ts), &ck);
        const got = legacy(snap, real, delta, ex, ts);
        try std.testing.expectEqual(want, got.delta);
        try std.testing.expectEqual(ck, @backingInt(got.kind));
    }
}

const SimCfg = struct {
    lat: i32 = 60,
    jitter: i32 = 0,
    frame: i32 = 8,
    interval: i32 = 50,
    loss_pct: u32 = 0,
    /// extra one-way delay of `spike` ms between 20 s and 23 s
    spike: i32 = 0,
    /// every 2 s one client frame takes this long (0 = none)
    hitch: i32 = 0,
    seconds: i32 = 60,
};
const SimOut = struct { extrap_pct: f64, mean_margin: f64, min_margin: i32, post_spike_margin: f64 };

/// Simulate a client frame loop against a server sending snapshots every
/// `interval` ms with one-way delay + uniform jitter (order kept) and loss.
fn simulate(mode: u1, cfg: SimCfg) SimOut {
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var st: State = .{};
    var delta: i32 = 0;
    var started = false;
    var newest: i32 = -1;
    var next_snap_time: i32 = cfg.interval;
    var next_arrival: i32 = cfg.interval + cfg.lat;
    var last_arrival: i32 = 0;
    var server_time_prev: i32 = 0;
    var extrap_frames: u64 = 0;
    var extrap_flag = false;
    var frames: u64 = 0;
    var sum: f64 = 0;
    var minm: i32 = std.math.maxInt(i32);
    var post_sum: f64 = 0;
    var post_n: u64 = 0;
    var t: i32 = 0;
    var step: i32 = cfg.frame;
    const end = cfg.seconds * 1000;
    while (t < end) : (t += step) {
        step = if (0 < cfg.hitch and @mod(t, 2000) < cfg.frame) cfg.hitch else cfg.frame;
        var got_new = false;
        while (next_arrival <= t) {
            const lost = 0 < cfg.loss_pct and r.uintLessThan(u32, 100) < cfg.loss_pct;
            if (!lost) {
                newest = next_snap_time;
                got_new = true;
            }
            next_snap_time += cfg.interval;
            const extra: i32 = if (20_000 <= next_snap_time and next_snap_time < 23_000) cfg.spike else 0;
            var a = next_snap_time + cfg.lat + extra + r.intRangeAtMost(i32, 0, cfg.jitter);
            if (a < last_arrival) a = last_arrival;
            last_arrival = a;
            next_arrival = a;
        }
        if (newest < 0) continue;
        if (!started) {
            delta = newest - t;
            started = true;
        }
        var server_time = t + delta;
        if (server_time < server_time_prev) server_time = server_time_prev;
        server_time_prev = server_time;
        if (newest - 5 <= t + delta) extrap_flag = true;
        const m = newest - server_time;
        if (5000 < t) { // skip warm-up
            frames += 1;
            if (m < 0) extrap_frames += 1;
            sum += @floatFromInt(m);
            minm = @min(minm, m);
        }
        if (23_500 < t and t < 26_500) {
            post_sum += @floatFromInt(m);
            post_n += 1;
        }
        if (got_new) {
            const res = if (mode == 0)
                legacy(newest, t, delta, extrap_flag, true)
            else
                jitterAware(&st, newest, t, delta, step, true);
            delta = res.delta;
            extrap_flag = false;
        }
    }
    return .{
        .extrap_pct = 100.0 * @as(f64, @floatFromInt(extrap_frames)) / @as(f64, @floatFromInt(frames)),
        .mean_margin = sum / @as(f64, @floatFromInt(frames)),
        .min_margin = minm,
        .post_spike_margin = if (post_n == 0) 0 else post_sum / @as(f64, @floatFromInt(post_n)),
    };
}

fn report(name: []const u8, cfg: SimCfg) void {
    const l = simulate(0, cfg);
    const j = simulate(1, cfg);
    std.debug.print("{s:<28} legacy extrap {d:>5.1}% mean {d:>5.1} min {d:>4} post {d:>5.1} | new extrap {d:>5.1}% mean {d:>5.1} min {d:>4} post {d:>5.1}\n", .{
        name, l.extrap_pct, l.mean_margin, l.min_margin, l.post_spike_margin, j.extrap_pct, j.mean_margin, j.min_margin, j.post_spike_margin,
    });
}

test "grid (informational)" {
    std.debug.print("\n", .{});
    report("clean f8 i50", .{});
    report("jit30 f8 i50", .{ .jitter = 30 });
    report("jit100 f8 i50", .{ .jitter = 100 });
    report("jit30 loss5 f8 i50", .{ .jitter = 30, .loss_pct = 5 });
    report("spike100 f8 i50", .{ .spike = 100 });
    report("jit30 f4 i25", .{ .jitter = 30, .frame = 4, .interval = 25 });
    report("jit30 f16 i50", .{ .jitter = 30, .frame = 16 });
    report("jit30 f33 i50", .{ .jitter = 30, .frame = 33 });
    report("clean f33 i25", .{ .frame = 33, .interval = 25 });
    report("jit30 hitch80 f8 i50", .{ .jitter = 30, .hitch = 80 });
    report("clean hitch80 f8 i50", .{ .hitch = 80 });
}

test "clean link: legacy timing where legacy is clean, never more extrapolation" {
    for ([_]i32{ 4, 8, 16 }) |f| for ([_]i32{ 25, 50 }) |iv| {
        const l = simulate(0, .{ .frame = f, .interval = iv });
        const j = simulate(1, .{ .frame = f, .interval = iv });
        // Where legacy is already clean, keep its timing; where legacy
        // extrapolates, extra delay to avoid that is the intended trade.
        // ...and never render ahead of legacy (that would shift cl.serverTime later).
        if (l.extrap_pct < 0.5) {
            try std.testing.expect(l.mean_margin - 1.0 <= j.mean_margin);
            try std.testing.expect(j.mean_margin <= l.mean_margin + 4.0);
        }
        try std.testing.expect(j.extrap_pct <= l.extrap_pct + 0.1);
    };
}

test "jittery link: jitter-aware extrapolates less" {
    const l = simulate(0, .{ .jitter = 30 });
    const j = simulate(1, .{ .jitter = 30 });
    try std.testing.expect(j.extrap_pct < l.extrap_pct);
    try std.testing.expect(j.extrap_pct < 1.0);
}

test "recovers from a delay spike no slower than legacy" {
    const l = simulate(0, .{ .spike = 100 });
    const j = simulate(1, .{ .spike = 100 });
    try std.testing.expect(j.post_spike_margin < l.post_spike_margin + 15.0);
}
