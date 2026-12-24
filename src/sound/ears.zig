//! s_headphones: what each ear hears of a sound from any direction, as measured
//! on a dummy head (ears.bin, which tools/kemar.py makes).  What tells front
//! from behind and above from below on headphones is how the head and the outer
//! ears change the treble, so that goes through the direction's filters; the
//! bass, which goes around the head, only comes later at the far ear.
//!
//! The mixer paints what lies ahead of the device again and again, so nothing
//! here remembers samples: a sound as heard from one place is a function of the
//! position in the sound.  Where that place changes, one fades into the other.
const std = @import("std");
const cast = @import("cast").cast;

const vec3 = [3]f32;

const heights = 14; // from 40 degrees below, every 10
const sides = 37; // from ahead over the right to behind, every 5
const measured_taps = 64;
const measured_rate = 44100;
/// where in the measured filters the sound arrives
const measured_lead = 4;
const max_taps = 144;
const table = @embedFile("ears.bin");
const entry = 2 * (1 + measured_taps);

comptime {
    std.debug.assert(table.len == heights * sides * 2 * entry);
}

/// The sound arrives at this ear later by so many samples, and is filtered so
const Ear = struct { delay: f32, taps: [max_taps]f32 };
/// At the device's rate: height, side, left or right
var ears: [heights][sides][2]Ear = undefined;
var rate: c_int = 0;
var taps: usize = 0;
var lead: usize = 0;

/// The filters for this rate
pub fn prepare(speed: c_int) void {
    if (speed == rate or speed <= 0) return;
    rate = speed;
    const step = @as(f64, measured_rate) / cast(f64, speed);
    const length = @ceil(measured_taps / step / 8) * 8;
    taps = if (max_taps < length) max_taps else cast(usize, length);
    lead = cast(usize, @round(measured_lead / step));
    for (&ears, 0..) |*height, i| for (height, 0..) |*side, j| for (side, 0..) |*ear, e| {
        const at = ((i * sides + j) * 2 + e) * entry;
        ear.delay = cast(f32, cast(f64, value(at)) / 256 / step);
        ear.taps = @splat(0);
        for (ear.taps[0..taps], 0..) |*tap, n| tap.* = resampled(at + 2, cast(f64, n) * step, step);
    };
}

fn value(at: usize) i16 {
    return std.mem.readInt(i16, table[at..][0..2], .little);
}

/// A measured filter at any time (in its samples), for a rate `step` times lower
fn resampled(at: usize, time: f64, step: f64) f32 {
    if (step == 1) return cast(f32, cast(f64, value(at + 2 * cast(usize, time))) / 8192);
    const cut = @min(1, 1 / step);
    const width = 16 / cut;
    var sum: f64 = 0;
    for (0..measured_taps) |k| {
        const x = time - cast(f64, k);
        if (width <= @abs(x)) continue;
        const a = std.math.pi * x * cut;
        const sinc = if (@abs(a) < 1e-9) 1 else @sin(a) / a;
        sum += cast(f64, value(at + 2 * k)) / 8192 * sinc * (0.5 + 0.5 * @cos(std.math.pi * x / width));
    }
    return cast(f32, sum * cut * step);
}

/// A sound as it is heard from one place
pub const Heard = struct {
    on: bool = false,
    /// where it comes from: ahead, left, up; a unit vector
    from: vec3 = .{ 1, 0, 0 },
    /// 0 inside the head, where it has no direction, to 1
    away: f32 = 0,
    treble: f32 = 0,
    bass: f32 = 0,
    /// samples, for the way here
    delay: c_int = 0,

    fn same(a: Heard, b: Heard) bool {
        return std.meta.eql(a, b);
    }
};

/// Samples after which a sound has ended for the ears too
pub fn tail(heard: Heard) c_int {
    return heard.delay +| cast(c_int, 2 * max_taps);
}

/// Both ears' filters for a direction
fn filters(heard: Heard) [2]Ear {
    const up = std.math.clamp(heard.from[2], -1, 1);
    const height = std.math.clamp((std.math.radiansToDegrees(std.math.asin(up)) + 40) / 10, 0, heights - 1);
    const side = std.math.clamp(std.math.radiansToDegrees(std.math.atan2(@abs(heard.from[1]), heard.from[0])) / 5, 0, sides - 1);
    const i = @min(cast(usize, @floor(height)), heights - 2);
    const j = @min(cast(usize, @floor(side)), sides - 2);
    const t = height - cast(f32, i);
    const s = side - cast(f32, j);
    const parts = [4]f32{ (1 - t) * (1 - s), (1 - t) * s, t * (1 - s), t * s };
    // measured for sounds from the right; from the left it is the other way round
    const left: usize = if (0 < heard.from[1]) 1 else 0;
    var both: [2]Ear = undefined;
    for (&both, [2]usize{ left, 1 - left }) |*out, e| {
        const four = [4]*const Ear{ &ears[i][j][e], &ears[i][j + 1][e], &ears[i + 1][j][e], &ears[i + 1][j + 1][e] };
        out.delay = 0;
        out.taps = @splat(0);
        for (four, parts) |ear, part| {
            out.delay += ear.delay * part * heard.away;
            for (out.taps[0..taps], ear.taps[0..taps]) |*o, tap| o.* += tap * part * heard.away;
        }
        out.taps[lead] += 1 - heard.away;
    }
    return both;
}

/// A sound's samples: `length` with the bass taken out, then that bass
pub const Source = struct {
    data: [*]const i16,
    length: usize,
    loops: bool,

    /// Those from `at` on, silence around a sound that doesn't loop
    fn read(source: Source, bass: bool, at: i64, out: []f32) void {
        const length = cast(i64, source.length);
        const data = source.data + if (bass) source.length else 0;
        var n: usize = 0;
        while (n < out.len) {
            var from = at + cast(i64, n);
            if (source.loops) from = @mod(from, length);
            const left = cast(i64, out.len - n);
            if (from < 0 or length <= from) {
                const silent = if (from < 0) @min(left, -from) else left;
                @memset(out[n..][0..cast(usize, silent)], 0);
                n += cast(usize, silent);
                continue;
            }
            const some = cast(usize, @min(left, length - from));
            for (out[n..][0..some], data[cast(usize, from)..][0..some]) |*o, sample| o.* = cast(f32, sample);
            n += some;
        }
    }
};

const block = 256;
/// What is painted further ahead than this is painted again before it plays,
/// unless the game stalls: there the treble goes without its filters, which
/// are most of the work
const filtered = 16 * block;
const Lane = @Vector(8, f32);

/// Adds block samples of the sound, from `at` on
fn hear(heard: Heard, both: *const [2]Ear, source: Source, at: i64, filter: bool, out: *[2][block]f32) void {
    for (both, out) |*ear, *sum| {
        const from = at - heard.delay - cast(i64, @round(ear.delay));
        if (!source.loops and (cast(i64, source.length + max_taps) <= from or from + block <= 0)) continue; // silent
        if (heard.treble != 0 and !filter) {
            var samples: [block]f32 = undefined;
            source.read(false, from - cast(i64, lead), &samples);
            for (sum, samples) |*o, sample| o.* += sample * heard.treble;
        }
        if (heard.treble != 0 and filter) {
            var samples: [max_taps + block]f32 = undefined;
            source.read(false, from - cast(i64, taps), samples[0 .. taps + block]);
            var n: usize = 0;
            while (n < block) : (n += 8) {
                var heard_now: Lane = @splat(0);
                for (ear.taps[0..taps], 0..) |tap, k| {
                    const then: Lane = samples[n + taps - k ..][0..8].*;
                    heard_now += then * @as(Lane, @splat(tap));
                }
                sum[n..][0..8].* = @as(Lane, sum[n..][0..8].*) + heard_now * @as(Lane, @splat(heard.treble));
            }
        }
        if (heard.bass != 0) {
            var samples: [block]f32 = undefined;
            source.read(true, from - cast(i64, lead), &samples);
            for (sum, samples) |*o, sample| o.* += sample * heard.bass;
        }
    }
}

/// Adds the sound from `at` on to the pairs of `out`, as heard `now`.  What was
/// painted last was as heard `before`: the first samples go from that to this.
pub fn paint(now: Heard, before: Heard, source: Source, at: i64, volume: f32, out: [][2]c_int) void {
    if (source.length == 0) return;
    const both = filters(now);
    const fades = before.on and !before.same(now);
    const old = if (fades) filters(before) else undefined;
    var done: usize = 0;
    while (done < out.len) : (done += block) {
        var sum: [2][block]f32 = @splat(@splat(0));
        const here = at + cast(i64, done);
        hear(now, &both, source, here, done < filtered, &sum);
        if (fades and done == 0) {
            var was: [2][block]f32 = @splat(@splat(0));
            hear(before, &old, source, here, true, &was);
            for (&sum, &was) |*s, *w| for (s, w, 0..) |*o, then, i| {
                const t = (cast(f32, i) + 0.5) / block;
                o.* = then + (o.* - then) * t;
            };
        }
        const some = @min(block, out.len - done);
        for (out[done..][0..some], sum[0][0..some], sum[1][0..some]) |*pair, l, r| {
            pair[0] +%= cast(c_int, std.math.clamp(l * volume, -1e9, 1e9));
            pair[1] +%= cast(c_int, std.math.clamp(r * volume, -1e9, 1e9));
        }
    }
}
