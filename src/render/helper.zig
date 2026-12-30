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
    /// how long the work takes without the helper, on average; 0: not known yet.
    /// The helper's own time says less: it also waits for the card in the middle
    alone: u64 = 0,
    /// so many frames, one odd one in a few aside, spoke for a change
    streak: u32 = 0,
    /// so many times longer than usual before the helper is tried again
    caution: u32 = 1,
    /// frames since the last change
    since: u32 = 0,

    const patience = 20;
    const most_caution = 64;

    /// A frame's work took so long, and then the card or the screen was waited
    /// for so long.  `idle`: how long the main thread had nothing to do before
    /// that, as it waited for the helper or for the next frame's time.
    /// `straight`: without the helper the card has less to do for a frame, as
    /// that can go straight into the window
    pub fn saw(o: *Overlap, work: u64, waited: u64, idle: u64, straight: bool) void {
        o.since +|= 1;
        if (!o.on) o.alone = if (o.alone == 0) work else (o.alone * 15 + work) / 16;
        // Without the helper, its work would fit into the wait, and leave some
        // of it; that some is what keeps it from going to and fro.  If the card
        // gains by it too, fitting is enough, and into all that the main thread
        // waits.  Going to and fro is then up to `caution`: how much more the
        // card has to do with the helper shows only once it is tried, so what
        // didn't last is tried again ever later.
        const unused = if (straight) waited + idle else waited;
        // (three quarters: on small computers the two threads and the card share
        // more than this knows of)
        const change = if (!o.on)
            unused < if (straight) work / 4 else work / 8
        else if (straight and o.alone != 0) o.alone / 4 * 3 <= unused else work + work / 4 <= unused;
        o.streak = if (change) o.streak + 1 else o.streak -| 2;
        if (o.streak < if (o.on or !straight) patience else patience * o.caution) return;
        const lasted = patience * 50 <= o.since;
        const caution = if (!o.on) o.caution else if (lasted) 1 else @min(o.caution * 2, most_caution);
        // (first worked out: what is assigned here is written field by field)
        const on = !o.on;
        o.* = .{ .on = on, .alone = o.alone, .caution = caution };
    }
};

test "frames overlap only if the processor is the limit" {
    // main thread, helper's work, graphics card; what must come of it, if anything
    const cases = [_]struct { [3]u64, ?bool }{
        .{ .{ 500, 600, 100 }, true },
        .{ .{ 500, 600, 1099 }, true }, // more frames with it
        .{ .{ 500, 600, 1400 }, false },
        .{ .{ 500, 600, 4000 }, false },
        .{ .{ 2000, 100, 1500 }, true },
        .{ .{ 500, 600, 1200 }, null }, // either will do
    };
    for (cases) |case| for ([_]bool{ true, false }) |first| {
        const own, const work, const card = case[0];
        var o: Overlap = .{ .on = first };
        var changes: u32 = 0;
        for (0..1000) |i| {
            const before = o.on;
            // now and then a frame that is unlike the others
            const slow: u64 = if (i % 15 == 0) 3000 else 0;
            const busy = if (o.on) @max(own, work) else own + work;
            o.saw(work, (card + slow) -| busy, 0, false);
            changes += @intFromBool(before != o.on);
        }
        try std.testing.expect(changes <= 1);
        if (case[1]) |want| try std.testing.expectEqual(want, o.on);
    };
}

test "frames that can go straight into the window seldom get the helper for nothing" {
    // main thread, helper's work, graphics card without and with the copy, how
    // long the helper waits for the card; whether the helper is better
    const cases = [_]struct { [5]u64, bool }{
        .{ .{ 5000, 3000, 8300, 9100, 0 }, false }, // the card is the limit
        .{ .{ 5000, 3300, 8250, 9100, 0 }, false }, // both are
        .{ .{ 5000, 1800, 8300, 9100, 2400 }, false }, // Oaks on an Intel HD 5500
        .{ .{ 5000, 3000, 2000, 2700, 0 }, true }, // the processor is
        .{ .{ 5000, 3000, 6000, 6700, 0 }, true },
    };
    for (cases) |case| for ([_]bool{ true, false }) |first| {
        const own, const work, const card, const more, const stuck = case[0];
        var o: Overlap = .{ .on = first, .alone = if (first) work else 0 };
        var helped: u32 = 0;
        const frames = 20000;
        for (0..frames) |i| {
            const slow: u64 = if (i % 15 == 0) 3000 else 0;
            const took = if (o.on) work + stuck else work;
            helped += @intFromBool(o.on);
            if (o.on) {
                const helper = took -| own;
                o.saw(took, (more + slow) -| @max(own, took), helper, true);
            } else o.saw(took, (card + slow) -| (own + work), 0, true);
        }
        if (case[1]) try std.testing.expect(frames * 9 / 10 < helped) else try std.testing.expect(helped < frames / 10);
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
