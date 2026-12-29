//! The preset "Low" of the System menu's page "Quality" (`r_preset 1`), for slow
//! computers: each setting that system_menu.zig has a `low` for gets it, and what
//! the player had is kept in the cvar `own`, from which "My Own" (0) brings it
//! back.  `own` is saved with the settings, so that also works days later, and it
//! says whether the preset is in effect: what the player changes afterwards stays.

const std = @import("std");
const system_menu = @import("system_menu.zig");

pub const preset = "r_preset";
pub const own = "r_ownGraphics";

const settings = system_menu.quality ++ system_menu.effects;
/// of a value that is kept ("0.350000" is what menus write)
const longest = 16;
/// "name value " for each
const room = blk: {
    var n: usize = 0;
    for (settings) |s| {
        if (s.low != null) n += s.cvar.len + longest + 2;
    }
    break :blk n;
};

comptime {
    // a line of q3config.cfg, by Cvar_WriteVariables
    std.debug.assert(room + own.len + 10 < 1024);
}

/// Between frames, and before the renderer reads its settings: sees to it that
/// they are as `r_preset` says.  `cvars` has `get`, null for one that isn't there
/// (the renderer will make it, and its default is as low as it gets), and `set`.
/// True if it changed them.
pub fn check(cvars: anytype) bool {
    const on = isOn(cvars.get(preset) orelse "");
    const kept = cvars.get(own) orelse "";
    if (on == (kept.len != 0)) return false;
    if (on) lower(cvars) else restore(cvars, kept);
    return true;
}

fn isOn(value: []const u8) bool {
    return (std.fmt.parseFloat(f32, value) catch 0) != 0;
}

fn lower(cvars: anytype) void {
    var buf: [room + 1]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (settings) |s| {
        if (s.low == null) continue;
        const value = cvars.get(s.cvar) orelse continue;
        if (!keepable(value)) continue;
        w.print("{s} {s} ", .{ s.cvar, value }) catch unreachable;
    }
    // (never empty, which would be "not in effect")
    if (w.end == 0) w.writeByte(' ') catch unreachable;
    w.writeByte(0) catch unreachable;
    cvars.set(own, buf[0 .. w.end - 1 :0]);
    for (settings) |s| {
        const low = s.low orelse continue;
        if (cvars.get(s.cvar) != null) cvars.set(s.cvar, low);
    }
}

fn keepable(value: []const u8) bool {
    if (value.len == 0 or longest < value.len) return false;
    for (value) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '-' and ch != '+') return false;
    return true;
}

fn restore(cvars: anytype, kept: []const u8) void {
    // (setting it frees what `kept` is in)
    var buf: [1024]u8 = undefined;
    const n = @min(kept.len, buf.len);
    @memcpy(buf[0..n], kept[0..n]);
    cvars.set(own, "");
    var words = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
    while (words.next()) |name| {
        const value = words.next() orelse return;
        if (!keepable(value)) continue;
        // only what is the preset's to change
        const s = for (settings) |s| {
            if (s.low != null and std.ascii.eqlIgnoreCase(s.cvar, name)) break s;
        } else continue;
        var z: [longest + 1]u8 = undefined;
        cvars.set(s.cvar, std.fmt.bufPrintSentinel(&z, "{s}", .{value}, 0) catch unreachable);
    }
}

// ---- tests -----------------------------------------------------------------

const testing = std.testing;

const Fake = struct {
    map: std.StringHashMapUnmanaged([:0]u8) = .empty,

    fn get(f: *Fake, name: []const u8) ?[:0]const u8 {
        return f.map.get(name);
    }
    fn set(f: *Fake, name: [:0]const u8, value: [:0]const u8) void {
        const e = f.map.getOrPut(testing.allocator, name) catch unreachable;
        const new = testing.allocator.dupeSentinel(u8, value, 0) catch unreachable;
        // as the engine does, so that what is freed shows
        if (e.found_existing) testing.allocator.free(e.value_ptr.*);
        e.value_ptr.* = new;
    }
    fn deinit(f: *Fake) void {
        var it = f.map.valueIterator();
        while (it.next()) |v| testing.allocator.free(v.*);
        f.map.deinit(testing.allocator);
    }
    fn is(f: *Fake, name: []const u8, value: []const u8) !void {
        try testing.expectEqualStrings(value, f.get(name) orelse return error.Missing);
    }
};

test "low, and back to what it was" {
    var f: Fake = .{};
    defer f.deinit();
    f.set(preset, "0");
    f.set(own, "");
    for (settings) |s| if (s.low != null) f.set(s.cvar, "0.350000");
    f.set("r_gamma", "1.75");
    try testing.expect(!check(&f));

    f.set(preset, "1");
    try testing.expect(check(&f));
    for (settings) |s| if (s.low) |low| try f.is(s.cvar, low);
    try f.is("r_gamma", "1.75");

    // the next frames and starts leave alone what the player changes
    f.set("r_bloom", "2");
    try testing.expect(!check(&f));
    try f.is("r_bloom", "2");

    f.set(preset, "0");
    try testing.expect(check(&f));
    for (settings) |s| if (s.low != null) try f.is(s.cvar, "0.350000");
    try f.is(own, "");
    try testing.expect(!check(&f));
}

test "what isn't there yet, and what can't be kept" {
    var f: Fake = .{};
    defer f.deinit();
    f.set(preset, "1");
    try testing.expect(check(&f)); // no setting at all: once is enough
    try testing.expect(f.get("r_bloom") == null);
    try testing.expect(!check(&f));
    f.set(preset, "0");
    try testing.expect(check(&f));

    f.set("r_bloom", "1; quit");
    f.set("r_shine", "123456789012345678901234567890");
    f.set("r_ssao", "1");
    f.set(preset, "1");
    try testing.expect(check(&f));
    try f.is(own, "r_ssao 1 ");
    try f.is("r_shine", "0");
}

test "kept settings from a file someone changed" {
    var f: Fake = .{};
    defer f.deinit();
    f.set(preset, "0");
    f.set("r_bloom", "0");
    f.set("name", "x");
    f.set(own, "name y R_BLOOM 2 r_shine \"; r_gamma 3 r_ssao");
    try testing.expect(check(&f));
    try f.is("name", "x");
    try f.is("r_bloom", "2");
    try testing.expect(f.get("r_shine") == null and f.get("r_gamma") == null and f.get("r_ssao") == null);
}

test "each low value is one that its row of the menu shows" {
    var n: usize = 0;
    for (settings) |s| {
        const low = s.low orelse continue;
        n += 1;
        var quoted = std.mem.tokenizeScalar(u8, s.list, '"');
        const found = while (quoted.next()) |_| {
            const value = quoted.next() orelse break false;
            if (std.mem.eql(u8, std.mem.trim(u8, value, " "), low)) break true;
        } else false;
        if (!found) {
            std.debug.print("{s} {s}\n", .{ s.cvar, low });
            return error.NotInMenu;
        }
    }
    try testing.expectEqual(19, n);
}
