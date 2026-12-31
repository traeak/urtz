//! A second thread that does one thing at a time for the one that owns it, and
//! sleeps in between.  Whose turn it is decides who may touch what they share:
//! from give() until wait(), or until done() says so, it's the helper's.
const std = @import("std");
const c = @import("c");

pub const Helper = struct {
    thread: ?std.Thread = null,
    /// raised to have it work, and once it is done
    go: ?*c.SDL_Semaphore = null,
    over: ?*c.SDL_Semaphore = null,
    /// has been given something that hasn't been waited for (the owner's)
    given: bool = false,
    turn: std.atomic.Value(Turn) = .init(.owner),

    const Turn = enum(u8) { owner, helper, leave };

    /// false if there can't be one.  `h` must stay where it is until stop()
    pub fn start(h: *Helper, comptime work: fn () void) bool {
        std.debug.assert(h.thread == null);
        h.* = .{};
        h.go = c.SDL_CreateSemaphore(0);
        h.over = c.SDL_CreateSemaphore(0);
        const run = struct {
            fn f(self: *Helper) void {
                // what SDL keeps for a thread, such as its last error
                defer c.SDL_CleanupTLS();
                while (true) {
                    c.SDL_WaitSemaphore(self.go);
                    if (self.turn.load(.acquire) == .leave) return;
                    work();
                    self.turn.store(.owner, .release);
                    c.SDL_SignalSemaphore(self.over);
                }
            }
        }.f;
        if (h.go != null and h.over != null) h.thread = std.Thread.spawn(.{}, run, .{h}) catch null;
        if (h.thread == null) h.free();
        return h.thread != null;
    }

    pub fn running(h: *const Helper) bool {
        return h.thread != null;
    }

    /// Has it work, which it must not be doing
    pub fn give(h: *Helper) void {
        std.debug.assert(!h.given and h.thread != null);
        h.given = true;
        h.turn.store(.helper, .release);
        c.SDL_SignalSemaphore(h.go);
    }

    /// Whether it has done what it was given, if anything
    pub fn done(h: *const Helper) bool {
        return !h.given or h.turn.load(.acquire) == .owner;
    }

    /// Until it is done
    pub fn wait(h: *Helper) void {
        if (!h.given) return;
        c.SDL_WaitSemaphore(h.over);
        std.debug.assert(h.turn.load(.acquire) == .owner);
        h.given = false;
    }

    /// The same, but not for longer than `msec`; whether it is done
    pub fn waitFor(h: *Helper, msec: i32) bool {
        if (!h.given) return true;
        if (!c.SDL_WaitSemaphoreTimeout(h.over, msec)) return false;
        std.debug.assert(h.turn.load(.acquire) == .owner);
        h.given = false;
        return true;
    }

    /// Ends it, once it is done
    pub fn stop(h: *Helper) void {
        const thread = h.thread orelse return;
        h.wait();
        h.turn.store(.leave, .release);
        c.SDL_SignalSemaphore(h.go);
        thread.join();
        h.free();
    }

    fn free(h: *Helper) void {
        for ([_]?*c.SDL_Semaphore{ h.go, h.over }) |s| if (s) |x| c.SDL_DestroySemaphore(x);
        h.* = .{};
    }
};

/// Whether a frame's work is done by a helper while the next one is prepared.
/// That is worth it if the processor is what frames wait for.  If it's the
/// graphics card, or the screen, frames only queue up for it, and what the
/// player does is seen a frame later for nothing.
pub const Overlap = struct {
    on: bool = false,
    /// whether that is only tried out: how long a frame took before is `before`
    trying: bool = false,
    before: u64 = 0,
    /// how long the last frames took
    times: [trial]u64 = @splat(0),
    /// how long the work takes without the helper, on average; 0: not known yet.
    /// The helper's own time says less: it also waits for the card in the middle
    alone: u64 = 0,
    /// so many frames, one odd one in a few aside, spoke for a change
    streak: u32 = 0,
    /// so many times longer than usual before the other way is tried again
    caution: u32 = 1,
    /// frames since the last change
    since: u32 = 0,

    const patience = 20;
    const most_caution = 64;
    /// How many frames something is tried for, but for the first, in which those
    /// before still come to an end
    const trial = 24;
    const settling = 4;

    pub const Frame = struct {
        /// how long its work took, and then the card or the screen was waited for
        work: u64,
        waited: u64,
        /// how long the main thread had nothing to do before that, as it waited
        /// for the helper or for the next frame's time
        idle: u64,
        /// from the frame before to this one
        whole: u64,
        /// without the helper the card has less to do for a frame, as that can
        /// go straight into the window
        straight: bool,
    };

    pub fn saw(o: *Overlap, f: Frame) void {
        o.since +|= 1;
        o.times[o.since % trial] = f.whole;
        if (!o.on) o.alone = if (o.alone == 0) f.work else (o.alone * 15 + f.work) / 16;
        if (o.since < settling + trial) return;

        // How much there is to wait doesn't say enough: getting the window's
        // image takes its time even if the card has nothing to do, and how much
        // more that has to do with the helper shows only with it.  So what
        // counts is which way there are more frames, by enough to matter
        if (o.trying) {
            const now = o.usual();
            const with, const without = if (o.on) .{ now, o.before } else .{ o.before, now };
            const best = with < without / 20 * 19;
            o.trying = false;
            // (what was right is looked at again ever later)
            if (best == o.on) o.caution = 1 else o.change(best, false, @min(o.caution * 2, most_caution));
            return;
        }
        if (!o.on) {
            // its work wouldn't fit into the time that there is nothing to do
            const speaks = f.waited + f.idle < f.work;
            o.streak = if (speaks) o.streak + 1 else o.streak -| 2;
            if (patience * o.caution <= o.streak) o.change(true, true, o.caution);
            return;
        }
        // It would, and leave some of that; if the card gains by it, too, nearly
        // fitting is enough
        const enough = if (f.straight and o.alone != 0) o.alone / 4 * 3 else f.work + f.work / 4;
        o.streak = if (enough <= f.waited + f.idle) o.streak + 1 else o.streak -| 2;
        if (patience <= o.streak) {
            o.change(false, false, if (patience * 50 <= o.since) 1 else @min(o.caution * 2, most_caution));
        } else if (patience * 10 * o.caution <= o.since) o.change(false, true, o.caution);
    }

    /// How long a frame took lately: without the longest quarter, the odd ones
    fn usual(o: *const Overlap) u64 {
        var sorted = o.times;
        std.mem.sort(u64, &sorted, {}, std.sort.asc(u64));
        var sum: u64 = 0;
        for (sorted[0 .. trial / 4 * 3]) |t| sum += t;
        return sum / (trial / 4 * 3);
    }

    fn change(o: *Overlap, on: bool, trying: bool, caution: u32) void {
        // (first worked out: what is assigned here is written field by field)
        const before = o.usual();
        o.* = .{ .on = on, .trying = trying, .before = before, .alone = if (on) o.alone else 0, .caution = caution };
    }
};

test "frames overlap only if the processor is the limit" {
    // main thread, helper's work, graphics card, what getting the window's image
    // takes anyway; what must come of it, if anything
    const cases = [_]struct { [4]u64, ?bool }{
        .{ .{ 500, 600, 100, 0 }, true },
        .{ .{ 500, 600, 1000, 0 }, true }, // more frames with it
        .{ .{ 500, 600, 1400, 0 }, false },
        .{ .{ 500, 600, 4000, 0 }, false },
        .{ .{ 2000, 300, 1500, 0 }, true },
        .{ .{ 2000, 50, 1500, 0 }, null }, // either will do
        .{ .{ 300, 200, 100, 90 }, true }, // Austria on an RX 6500 XT
    };
    for (cases) |case| for ([_]bool{ true, false }) |first| {
        const own, const work, const card, const least = case[0];
        var o: Overlap = .{ .on = first, .since = 9999 };
        var helped: u32 = 0;
        const frames = 20000;
        for (0..frames) |i| {
            // now and then a frame that is unlike the others
            const slow: u64 = if (i % 15 == 0) 3000 else 0;
            const busy = if (o.on) @max(own, work) else own + work;
            const waited = @max((card + slow) -| busy, least);
            helped += @intFromBool(o.on);
            o.saw(.{ .work = work, .waited = waited, .idle = if (o.on) work -| own else 0, .whole = busy + waited, .straight = false });
        }
        if (case[1]) |want| try std.testing.expect(if (want) frames * 9 / 10 < helped else helped < frames / 20);
    };
}

test "frames that can go straight into the window seldom get the helper for nothing" {
    // main thread, helper's work, graphics card without and with the copy, how
    // long the helper waits for the card, what getting the window's image takes
    // anyway; whether the helper is better
    const cases = [_]struct { [6]u64, bool }{
        .{ .{ 5000, 3000, 8300, 9100, 0, 0 }, false }, // the card is the limit
        .{ .{ 5000, 3300, 8250, 9100, 0, 0 }, false }, // both are
        .{ .{ 5000, 1800, 8300, 9100, 2400, 0 }, false }, // Oaks on an Intel HD 5500
        .{ .{ 5000, 3000, 2000, 2700, 0, 0 }, true }, // the processor is
        .{ .{ 5000, 3000, 6000, 6700, 0, 0 }, true },
        .{ .{ 3000, 2000, 2500, 3300, 0, 900 }, true }, // Austria on an RX 6500 XT
        .{ .{ 3000, 2000, 8300, 11200, 0, 900 }, false }, // and at 3840x2160
        .{ .{ 1700, 330, 2700, 3000, 400, 100 }, false }, // Austria on that Intel at 1280x720
        .{ .{ 1100, 240, 800, 900, 100, 80 }, true }, // and at 320x180
    };
    for (cases) |case| for ([_]bool{ true, false }) |first| {
        const own, const work, const card, const more, const stuck, const least = case[0];
        var o: Overlap = .{ .on = first, .alone = if (first) work else 0, .since = 9999 };
        var helped: u32 = 0;
        const frames = 20000;
        for (0..frames) |i| {
            const slow: u64 = if (i % 15 == 0) 3000 else 0;
            // (after loading a map the first frames take long, on all sides)
            const heavy: u64 = if (i < 200) 90000 / (i + 1) else 0;
            const took = (if (o.on) work + stuck else work) + heavy;
            helped += @intFromBool(o.on);
            const busy = if (o.on) @max(own, took) else own + work;
            const waited = @max((if (o.on) more + slow else card + slow) -| busy, least);
            o.saw(.{ .work = took, .waited = waited, .idle = if (o.on) took -| own else 0, .whole = busy + waited, .straight = true });
        }
        if (case[1]) try std.testing.expect(frames * 9 / 10 < helped) else try std.testing.expect(helped < frames / 20);
    };
}

test "the helper goes if frames take longer with it for whatever reason" {
    // two threads that share a core's speed or the memory's, say
    for ([_]bool{ true, false }) |straight| {
        var o: Overlap = .{ .on = true, .alone = 3000, .since = 9999 };
        var helped: u32 = 0;
        for (0..20000) |_| {
            helped += @intFromBool(o.on);
            o.saw(.{ .work = 3000, .waited = 100, .idle = 0, .whole = if (o.on) 9000 else 8000, .straight = straight });
        }
        try std.testing.expect(helped < 1000);
    }
}

test "with a frame rate that is kept, the helper is of no use" {
    for ([_]bool{ true, false }) |straight| for ([_]bool{ true, false }) |first| {
        var o: Overlap = .{ .on = first, .alone = if (first) 2000 else 0, .since = 9999 };
        var helped: u32 = 0;
        for (0..20000) |_| {
            helped += @intFromBool(o.on);
            const busy: u64 = if (o.on) 3000 else 5000;
            // (the time until the next frame is spent before it, mostly)
            o.saw(.{ .work = 2000, .waited = 100, .idle = 10000 - 100 - busy, .whole = 10000, .straight = straight });
        }
        try std.testing.expect(helped < 1000);
    };
}

var box: struct { in: u32 = 0, sum: u64 = 0, count: u32 = 0, slow: bool = false } = .{};

fn addUp() void {
    if (box.slow) c.SDL_Delay(30);
    box.sum += box.in;
    box.count += 1;
}

test "it does all it is given, once and in turn" {
    var h: Helper = .{};
    try std.testing.expect(h.done());
    h.wait(); // nothing to wait for
    h.stop();
    for (0..3) |round| {
        box = .{};
        try std.testing.expect(h.start(addUp));
        for (0..20000) |i| {
            box.in = @intCast(i);
            h.give();
            switch (i % 3) {
                0 => h.wait(),
                1 => while (!h.waitFor(1)) {},
                else => {
                    while (!h.done()) std.atomic.spinLoopHint();
                    try std.testing.expectEqual(i + 1, box.count);
                    h.wait();
                },
            }
            try std.testing.expectEqual(i + 1, box.count);
        }
        try std.testing.expectEqual(20000 * 19999 / 2, box.sum);
        if (round == 1) { // it is ended while it works
            box.slow = true;
            h.give();
            try std.testing.expect(!h.waitFor(1));
            h.stop();
            try std.testing.expectEqual(20001, box.count);
        } else h.stop();
        try std.testing.expect(!h.running());
    }
}
