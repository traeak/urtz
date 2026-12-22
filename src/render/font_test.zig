//! Fonts (font.zig) vs. the C they replaced (code/renderer/tr_font.c, through
//! test/r_font_ref.c): the same fonts to the last byte, from the same calls;
//! nothing is written when there is none, and no file is kept.
//!
//! BSP_CORPUS=dir also loads every fonts/*.dat of dir/*.pk3.  R_FONT_FUZZ=n:
//! n random games (2000).
const std = @import("std");
const cast = @import("cast").cast;
const testing = std.testing;
const c = @import("renderer_c");
const pk3 = @import("pk3");
const font = @import("font.zig");

const Font = c.fontInfo_t;
const size = @sizeOf(Font);
const gpa = testing.allocator;

extern fn ref_RE_RegisterFont(name: ?[*:0]const u8, point_size: c_int, out: ?*align(1) Font) void;
extern fn ref_R_InitFreeType() void;
extern fn ref_R_DoneFreeType() void;
extern fn f_reset() void;
extern fn f_clear_log() void;
extern fn f_log() [*:0]const u8;
extern fn f_files_out() c_int;
extern fn f_file(name: [*:0]const u8, data: [*]const u8, len: c_int) void;

fn reset() void {
    f_reset();
    font.R_InitFreeType();
    ref_R_InitFreeType();
}

fn addFile(points: i32, data: []const u8) !void {
    var name: [64]u8 = undefined;
    f_file(try std.fmt.bufPrintSentinel(&name, "fonts/fontImage_{d}.dat", .{points}, 0), data.ptr, cast(c_int, data.len));
}

/// With an odd address, and something after it
const Room = extern struct { before: [1]u8, out: [size]u8, after: [32]u8 };
var rooms: [2]Room align(16) = undefined;

/// Both; the font, if there is one
fn both(points: c_int) !?*align(1) const Font {
    var log: [2][]u8 = undefined;
    for (&rooms, &log, 0..) |*room, *l, ref| {
        @memset(std.mem.asBytes(room), 0xa5);
        f_clear_log();
        const out: *align(1) Font = @ptrCast(&room.out);
        if (ref == 1) ref_RE_RegisterFont("a", points, out) else font.RE_RegisterFont("a", points, out);
        try testing.expectEqual(0, f_files_out());
        l.* = try gpa.dupe(u8, std.mem.span(f_log()));
    }
    defer for (log) |l| gpa.free(l);
    try testing.expectEqualStrings(log[1], log[0]);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&rooms[1]), std.mem.asBytes(&rooms[0]));
    try testing.expect(std.mem.allEqual(u8, &rooms[0].after, 0xa5) and rooms[0].before[0] == 0xa5);
    return if (std.mem.allEqual(u8, &rooms[0].out, 0xa5)) null else @ptrCast(&rooms[0].out);
}

/// Letters in two pictures
fn plain(points: i32) [size]u8 {
    var f = std.mem.zeroes(Font);
    for (&f.glyphs, 0..) |*g, i| {
        g.height = points;
        g.xSkip = cast(c_int, i);
        g.s = cast(f32, i) / 256;
        g.glyph = 77;
        _ = std.fmt.bufPrint(&g.shaderName, "fonts/fontImage_{d}_{d}.tga", .{ i / 200, points }) catch unreachable;
    }
    f.glyphScale = 48.0 / cast(f32, points);
    @memcpy(f.name[0..6], "Roboto");
    return std.mem.toBytes(f);
}

test "a font" {
    reset();
    try addFile(20, &plain(20));
    try addFile(12, &plain(12));
    const f = (try both(20)).?;
    try testing.expectEqualStrings("fonts/fontImage_20.dat", std.mem.sliceTo(&f.name, 0));
    try testing.expectEqual(65, f.glyphs[65].xSkip);
    try testing.expectEqual(48.0 / 20.0, f.glyphScale);
    // each picture's shader, the last character's too (the C left it 77)
    try testing.expectEqual(f.glyphs[0].glyph, f.glyphs[199].glyph);
    try testing.expectEqual(f.glyphs[200].glyph, f.glyphs[255].glyph);
    try testing.expect(f.glyphs[255].glyph != 77 and f.glyphs[0].glyph != f.glyphs[255].glyph);
    // again: out of memory
    try testing.expect(try both(20) != null);
    try testing.expectEqualStrings("sync\n", std.mem.span(f_log()));
    // no size is 12
    for ([_]c_int{ 0, -5, std.math.minInt(c_int) }) |n| {
        try testing.expectEqualStrings("fonts/fontImage_12.dat", std.mem.sliceTo(&(try both(n)).?.name, 0));
    }
}

test "no font: nothing is written" {
    reset();
    var data: [2 * size]u8 = undefined;
    for ([_]usize{ 0, size }) |at| data[at..][0..size].* = plain(30);
    for ([_]usize{ 0, 1, size - 1, size + 1, 2 * size }, 1..) |len, points| {
        try addFile(cast(i32, points), data[0..len]);
        try testing.expectEqual(null, try both(cast(c_int, points)));
        try testing.expect(std.mem.find(u8, std.mem.span(f_log()), "FreeType code not available") != null);
    }
    try testing.expectEqual(null, try both(std.math.maxInt(c_int)));
}

test "no name, nowhere to write to" {
    reset();
    try addFile(12, &plain(12));
    for ([_]*const @TypeOf(ref_RE_RegisterFont){ &ref_RE_RegisterFont, &font.RE_RegisterFont }) |f| {
        var out: Font = undefined;
        f_clear_log();
        f(null, 12, &out);
        try testing.expectEqualStrings("print 0 RE_RegisterFont: called with empty name\n", std.mem.span(f_log()));
        f("a", 12, null);
    }
}

test "all six stay there for who asks again, a seventh doesn't fit" {
    reset();
    for (1..8) |n| try addFile(cast(i32, n * 10), &plain(cast(i32, n * 10)));
    for (1..7) |n| try testing.expect(try both(cast(c_int, n * 10)) != null);
    try testing.expectEqual(null, try both(70));
    try testing.expect(std.mem.find(u8, std.mem.span(f_log()), "Too many fonts") != null);
    // (the C had none of them any more)
    for (1..7) |n| try testing.expect(try both(cast(c_int, n * 10)) != null);
    for ([_]bool{ false, true }) |start| {
        // a new renderer
        if (start) {
            font.R_InitFreeType();
            ref_R_InitFreeType();
        } else {
            font.R_DoneFreeType();
            ref_R_DoneFreeType();
        }
        try testing.expect(try both(70) != null);
        try testing.expect(std.mem.find(u8, std.mem.span(f_log()), "read") != null);
    }
}

test "names that don't end" {
    reset();
    var data = plain(20);
    const f: *align(1) Font = @ptrCast(&data);
    for (&f.glyphs) |*g| {
        @memset(&g.shaderName, 'x');
        g.height = 0x79797979;
    }
    @memset(&f.name, 'z');
    try addFile(20, &data);
    const got = (try both(20)).?;
    const cut: [31]u8 = @splat('x');
    try testing.expectEqualStrings(&cut, std.mem.sliceTo(&got.glyphs[0].shaderName, 0));
    try testing.expect(std.mem.find(u8, std.mem.span(f_log()), "xy") == null);
}

test "random games" {
    const times = if (std.c.getenv("R_FONT_FUZZ")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 2000;
    var some: usize = 0;
    var none: usize = 0;
    for (0..times) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        errdefer std.debug.print("seed {d}\n", .{seed});
        reset();
        for (1..10) |n| {
            var data: [size]u8 = undefined;
            if (r.boolean()) r.bytes(&data) else data = plain(cast(i32, n));
            for (0..r.uintLessThan(usize, 40)) |_| data[r.uintLessThan(usize, size)] = r.int(u8);
            const less: usize = if (r.uintLessThan(u8, 8) == 0) 1 + r.uintLessThan(usize, 9) else 0;
            try addFile(cast(i32, n), data[0 .. size - less]);
        }
        for (0..12) |_| {
            if (try both(cast(c_int, 1 + r.uintLessThan(u8, 10))) == null) none += 1 else some += 1;
            if (r.uintLessThan(u8, 20) == 0) {
                font.R_DoneFreeType();
                ref_R_DoneFreeType();
            }
        }
    }
    if (std.c.getenv("R_FONT_FUZZ") != null) std.debug.print("{d} games: {d} fonts, {d} times none\n", .{ times, some, none });
    try testing.expect(times * 4 < some and times < none);
}

test "corpus (BSP_CORPUS=dir of pk3s): the game's fonts" {
    const dir_path = std.c.getenv("BSP_CORPUS") orelse return error.SkipZigTest;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, std.mem.span(dir_path), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var path: [4096]u8 = undefined;
    var found: usize = 0;
    while (try it.next(io)) |ent| {
        if (!std.ascii.endsWithIgnoreCase(ent.name, ".pk3")) continue;
        const arc = pk3.open(try std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ dir_path, ent.name }, 0)) orelse return error.BadPk3;
        defer pk3.close(arc);
        for (arc.entries, 0..) |entry, i| {
            const start = "fonts/fontImage_";
            if (!std.ascii.startsWithIgnoreCase(entry.name, start) or !std.ascii.endsWithIgnoreCase(entry.name, ".dat")) continue;
            const points = try std.fmt.parseInt(i32, entry.name[start.len .. entry.name.len - 4], 10);
            const data = try gpa.alloc(u8, entry.uncompressed);
            defer gpa.free(data);
            const f = try pk3.openFile(arc, i);
            defer pk3.closeFile(f);
            var got: usize = 0;
            while (got < data.len) {
                const n = try f.read(data[got..]);
                if (n == 0) return error.ShortRead;
                got += n;
            }
            reset();
            try addFile(points, data);
            const loaded = (try both(points)).?;
            // all but the shaders and the name are the file's
            const file: *align(1) const Font = @ptrCast(data.ptr);
            try testing.expectEqual(file.glyphScale, loaded.glyphScale);
            for (file.glyphs, loaded.glyphs) |a, b| {
                var want = a;
                want.glyph = b.glyph;
                try testing.expectEqualSlices(u8, std.mem.asBytes(&want), std.mem.asBytes(&b));
            }
            found += 1;
        }
    }
    std.debug.print("corpus: {d} fonts\n", .{found});
    try testing.expect(0 < found);
}
