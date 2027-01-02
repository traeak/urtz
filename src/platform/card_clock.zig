//! r_fasterResponse: a graphics card with little to do lowers its clock, and then takes longer for each
//! frame, so what the player does is seen later.  With it an AMD card on Linux stays at the middle one of the
//! clocks its driver has for measuring, while a match is played in a window that has the focus.
//!
//! The driver (amdgpu, AMDGPU_CTX_OP_SET_STABLE_PSTATE) lets any program ask for that, one at a time, and goes
//! back to choosing the clock itself once the program lets go of it, which ending in any way does.  It is for
//! the whole card.  Off unless the player turns it on; nothing else here changes a card's clock.
const std = @import("std");
const builtin = @import("builtin");

pub const can = builtin.os.tag == .linux;

/// What an ioctl reads and writes, and its number: both ways, its size, 'd' and which one
fn request(comptime T: type, comptime which: u32) u32 {
    return 3 << 30 | @sizeOf(T) << 16 | 'd' << 8 | which;
}

/// drm_version, of which only the driver's name is asked for
const Version = extern struct {
    numbers: [3]c_int = @splat(0),
    name_len: usize = 0,
    name: ?[*]u8 = null,
    date_len: usize = 0,
    date: ?[*]u8 = null,
    text_len: usize = 0,
    text: ?[*]u8 = null,
};
const get_version = request(Version, 0);

/// drm_amdgpu_ctx: what is asked for; the answer takes its place
const Context = extern struct { op: u32, flags: u32 = 0, id: u32 = 0, priority: i32 = 0 };
const do_context = request(Context, 0x40 + 2);
const op_new = 1;
const op_hold = 6;
/// Neither the lowest nor the highest: that takes twice the power for little more
const middle = 1;

const nodes = 16;

/// `Sys`: open, close and ioctl, which the tests have their own of
fn Holder(comptime Sys: type) type {
    return struct {
        const Self = @This();
        held: ?c_int = null,
        /// it didn't work; not tried again until the setting is turned on anew
        failed: bool = false,

        pub const Result = enum { same, held, let_go, failed };

        /// Called each frame
        pub fn frame(h: *Self, on: bool, playing: bool) Result {
            if (!on) h.failed = false;
            if (!on or !playing) return if (h.release()) .let_go else .same;
            if (h.held != null or h.failed) return .same;
            h.held = take();
            h.failed = h.held == null;
            return if (h.failed) .failed else .held;
        }

        pub fn release(h: *Self) bool {
            const fd = h.held orelse return false;
            h.held = null;
            Sys.close(fd); // (and with it the context, and the clock)
            return true;
        }

        fn take() ?c_int {
            const fd = only() orelse return null;
            var new: Context = .{ .op = op_new };
            if (Sys.ioctl(fd, do_context, &new)) {
                // (the answer begins with the context's number)
                var hold: Context = .{ .op = op_hold, .flags = middle, .id = new.op };
                if (Sys.ioctl(fd, do_context, &hold)) return fd;
            }
            Sys.close(fd);
            return null;
        }

        /// The AMD card, if there is just one: of several, which one draws isn't known
        fn only() ?c_int {
            var found: ?c_int = null;
            for (0..nodes) |i| {
                const fd = Sys.open(@intCast(i)) orelse continue;
                if (amd(fd)) {
                    if (found) |other| {
                        Sys.close(other);
                        Sys.close(fd);
                        return null;
                    }
                    found = fd;
                } else Sys.close(fd);
            }
            return found;
        }

        fn amd(fd: c_int) bool {
            var name: [16]u8 = undefined;
            var v: Version = .{ .name_len = name.len, .name = &name };
            return Sys.ioctl(fd, get_version, &v) and v.name_len <= name.len and std.mem.eql(u8, name[0..v.name_len], "amdgpu");
        }
    };
}

const System = struct {
    fn open(node: u32) ?c_int {
        var buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "/dev/dri/renderD{d}", .{128 + node}, 0) catch unreachable;
        const fd = std.c.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true });
        return if (fd < 0) null else fd;
    }
    fn close(fd: c_int) void {
        _ = std.c.close(fd);
    }
    fn ioctl(fd: c_int, which: u32, arg: *anyopaque) bool {
        return std.c.ioctl(fd, @bitCast(which), arg) == 0;
    }
};

var holder: Holder(System) = .{};

/// `drawn_by`: the graphics card's name, as its Vulkan driver has it
pub fn frame(on: bool, playing: bool, drawn_by: [*:0]const u8) Holder(System).Result {
    if (!can) return .same;
    return holder.frame(on, playing and std.mem.find(u8, std.mem.span(drawn_by), "AMD") != null);
}

pub fn release() void {
    if (can) _ = holder.release();
}

// ---- tests -----------------------------------------------------------------------

const testing = std.testing;

const Fake = struct {
    /// the drivers of the nodes there are
    var drivers: []const []const u8 = &.{};
    var busy = false;
    var opened: [nodes]bool = @splat(false);
    var clock: u32 = 0;
    var calls: usize = 0;

    fn open(node: u32) ?c_int {
        calls += 1;
        if (drivers.len <= node) return null;
        opened[node] = true;
        return @intCast(node);
    }
    fn close(fd: c_int) void {
        std.debug.assert(opened[@intCast(fd)]);
        opened[@intCast(fd)] = false;
        clock = 0;
    }
    fn ioctl(fd: c_int, which: u32, arg: *anyopaque) bool {
        std.debug.assert(opened[@intCast(fd)]);
        if (which == get_version) {
            const v: *Version = @ptrCast(@alignCast(arg));
            const name = drivers[@intCast(fd)];
            const n = @min(name.len, v.name_len);
            @memcpy(v.name.?[0..n], name[0..n]);
            v.name_len = name.len;
            return true;
        }
        std.debug.assert(which == do_context);
        const x: *Context = @ptrCast(@alignCast(arg));
        switch (x.op) {
            op_new => x.* = .{ .op = 5 },
            op_hold => {
                std.debug.assert(x.id == 5);
                if (busy) return false;
                clock = x.flags;
            },
            else => unreachable,
        }
        return true;
    }
    fn count() usize {
        var n: usize = 0;
        for (opened) |o| n += @intFromBool(o);
        return n;
    }
};

test "the numbers are the kernel's" {
    if (can) for ([_]*const anyopaque{ &System.open, &System.close, &System.ioctl }) |f| std.mem.doNotOptimizeAway(f); // (only built)
    try testing.expectEqual(0xc0106442, do_context);
    if (@sizeOf(usize) == 8) try testing.expectEqual(0xc0406400, get_version);
}

test "held only while it is on and a match is played" {
    Fake.drivers = &.{ "i915", "amdgpu" };
    Fake.busy = false;
    var h: Holder(Fake) = .{};
    Fake.calls = 0;
    for ([_][2]bool{ .{ false, false }, .{ false, true }, .{ true, false } }) |x| try testing.expectEqual(.same, h.frame(x[0], x[1]));
    try testing.expectEqual(0, Fake.calls); // and nothing is even looked at
    for ([_][2]bool{ .{ true, false }, .{ false, true } }) |over| {
        try testing.expectEqual(.held, h.frame(true, true));
        try testing.expectEqual(middle, Fake.clock);
        try testing.expectEqual(1, Fake.count());
        try testing.expectEqual(.same, h.frame(true, true));
        try testing.expectEqual(.let_go, h.frame(over[0], over[1]));
        try testing.expectEqual(0, Fake.clock);
        try testing.expectEqual(0, Fake.count());
    }
}

test "not with another card, with two, or while another program has it" {
    const none: []const []const u8 = &.{};
    for ([_][]const []const u8{ none, &.{"i915"}, &.{"a driver with a long name"}, &.{ "amdgpu", "amdgpu" }, &.{"amdgpu"} }) |drivers| {
        Fake.drivers = drivers;
        Fake.busy = true;
        var h: Holder(Fake) = .{};
        try testing.expectEqual(.failed, h.frame(true, true));
        const calls = Fake.calls;
        try testing.expectEqual(.same, h.frame(true, true));
        try testing.expectEqual(.same, h.frame(true, false));
        try testing.expectEqual(.same, h.frame(true, true));
        try testing.expectEqual(calls, Fake.calls); // once is enough
        try testing.expectEqual(0, Fake.count());
        try testing.expectEqual(0, Fake.clock);
    }
    Fake.busy = false; // turned off and on again
    var h: Holder(Fake) = .{ .failed = true };
    _ = h.frame(false, true);
    try testing.expectEqual(.held, h.frame(true, true));
    try testing.expect(h.release());
}
