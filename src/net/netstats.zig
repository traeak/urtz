//! Network timing telemetry (cl_netstats / sv_netstats). Prints one line
//! every 5 seconds so runs under different conditions can be compared.
//!
//! Client line:
//!   snaps      snapshots received; interval mean/sd/max in ms (arrival jitter)
//!   margin     cl.snap.serverTime - cl.serverTime per frame, ms: how far
//!              behind the newest snapshot we render (negative = extrapolating)
//!   extrap     % of frames rendered past the newest snapshot (margin < 0)
//!   sync       CL_AdjustTimeDelta corrections: reset / fast / +1 / -2
//! Server line:
//!   ticks      server frames run; interval mean/sd/max in ms (wall clock)
const std = @import("std");
const netsim = @import("netsim.zig");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;

const report_us: i64 = 5 * std.time.us_per_s;

const Running = struct {
    n: u64 = 0,
    sum: f64 = 0,
    sumsq: f64 = 0,
    min: f64 = std.math.inf(f64),
    max: f64 = -std.math.inf(f64),

    fn add(self: *Running, x: f64) void {
        self.n += 1;
        self.sum += x;
        self.sumsq += x * x;
        self.min = @min(self.min, x);
        self.max = @max(self.max, x);
    }
    fn mean(self: Running) f64 {
        return if (self.n == 0) 0 else self.sum / @as(f64, @floatFromInt(self.n));
    }
    fn sd(self: Running) f64 {
        if (self.n < 2) return 0;
        const m = self.mean();
        const v = self.sumsq / @as(f64, @floatFromInt(self.n)) - m * m;
        return @sqrt(@max(v, 0));
    }
};

fn emit(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch return;
    Com_Printf("%s", s.ptr);
}

// ---- client ------------------------------------------------------------------

const Client = struct {
    window_start_us: i64 = 0,
    last_snap_us: i64 = 0,
    interval: Running = .{},
    margin: Running = .{},
    frames: u64 = 0,
    extrap: u64 = 0,
    sync: [6]u64 = .{ 0, 0, 0, 0, 0, 0 },
};
var cl: Client = .{};

/// A new snapshot was parsed (called from CL_SetCGameTime when newSnapshots).
export fn NetStats_ClientSnapshot() void {
    const now = netsim.nowMicros();
    if (cl.last_snap_us != 0) cl.interval.add(@as(f64, @floatFromInt(now - cl.last_snap_us)) / 1000.0);
    cl.last_snap_us = now;
}

/// kind: 0 reset, 1 fast, 2 slow +1, 3 slow -2 (extrapolation nudge), 5 smooth.
export fn NetStats_ClientSync(kind: c_int) void {
    if (0 <= kind and kind < 6) cl.sync[@intCast(kind)] += 1;
}

/// Once per client frame after cl.serverTime is set.
export fn NetStats_ClientFrame(snap_server_time: c_int, server_time: c_int, extrapolated: c_int, enabled: c_int) void {
    if (enabled == 0) {
        cl = .{};
        return;
    }
    const now = netsim.nowMicros();
    if (cl.window_start_us == 0) cl.window_start_us = now;
    _ = extrapolated;
    cl.frames += 1;
    // Count frames rendered past the newest snapshot (true extrapolation),
    // not the engine's within-5ms flag.
    if (snap_server_time - server_time < 0) cl.extrap += 1;
    cl.margin.add(@floatFromInt(snap_server_time - server_time));

    if (report_us <= now - cl.window_start_us) {
        const pct = if (cl.frames == 0) 0 else 100.0 * @as(f64, @floatFromInt(cl.extrap)) / @as(f64, @floatFromInt(cl.frames));
        emit("netstats cl: snaps {d} interval {d:.1}/{d:.1}/{d:.1} margin {d:.1}/{d:.1}/{d:.0} extrap {d:.1}% sync {d}/{d}/{d}/{d}/{d}\n", .{
            cl.interval.n + 1, cl.interval.mean(), cl.interval.sd(),                           if (cl.interval.n == 0) 0 else cl.interval.max,
            cl.margin.mean(),  cl.margin.sd(),     if (cl.margin.n == 0) 0 else cl.margin.min, pct,
            cl.sync[0],        cl.sync[1],         cl.sync[2],                                 cl.sync[3],
            cl.sync[5],
        });
        const last = cl.last_snap_us;
        cl = .{ .window_start_us = now, .last_snap_us = last };
    }
}

// ---- server ------------------------------------------------------------------

const Server = struct {
    window_start_us: i64 = 0,
    last_tick_us: i64 = 0,
    interval: Running = .{},
};
var sv: Server = .{};

/// Once per server frame actually run (SV_Frame past the sleep check).
export fn NetStats_ServerTick(enabled: c_int) void {
    if (enabled == 0) {
        sv = .{};
        return;
    }
    const now = netsim.nowMicros();
    if (sv.window_start_us == 0) sv.window_start_us = now;
    if (sv.last_tick_us != 0) sv.interval.add(@as(f64, @floatFromInt(now - sv.last_tick_us)) / 1000.0);
    sv.last_tick_us = now;
    if (report_us <= now - sv.window_start_us) {
        emit("netstats sv: ticks {d} interval {d:.2}/{d:.2}/{d:.2}\n", .{
            sv.interval.n, sv.interval.mean(), sv.interval.sd(), if (sv.interval.n == 0) 0 else sv.interval.max,
        });
        sv = .{ .window_start_us = now, .last_tick_us = now };
    }
}
