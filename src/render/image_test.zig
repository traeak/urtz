//! The renderer's images (image.zig) vs. the C they replaced
//! (code/renderer/tr_image.c, through test/r_image_ref.c): the same calls give
//! the same calls below the seam with the same pixels, the same messages,
//! files read, image_t and tables, and change the caller's pixels alike.
//!
//! R_IMAGE_FUZZ=n runs n random scenarios (300).  IMAGE_CORPUS=dir also finds
//! every image of dir/*.pk3 both ways.
const std = @import("std");
const cast = @import("cast").cast;
const pk3 = @import("pk3");
comptime {
    _ = @import("image.zig");
    _ = @import("image"); // IMG_Load and JPG_*, for both sides
}

const testing = std.testing;
const gpa = testing.allocator;

const Op = enum(c_int) { init, create, find, mode, sum, list, colors, delete, gamma, save, savebuf, fogtable, fog };

extern fn i_files_clear() void;
extern fn i_file(name: [*:0]const u8, data: [*]const u8, len: c_int) void;
extern fn i_cvar(i: c_int, value: f32) void;
extern fn i_config(max_size: c_int, color_bits: c_int, gamma: c_int, s3tc: c_int, voodoo: c_int, aniso: c_int, max_aniso: c_int) void;
extern fn i_reset() void;
extern fn i_call(ref: c_int, op: Op, name: ?[*:0]const u8, pic: ?[*]const u8, size: c_int, a: c_int, b: c_int, c: c_int, d: c_int, e: c_int, f: ?[*]const f32) void;
extern fn i_log(len: *usize) [*]const u8;
extern fn i_used(frame: c_int) void;
extern fn i_num_images() c_int;
extern fn JPG_Encode(out: [*]u8, out_size: c_int, quality: c_int, width: c_int, height: c_int, rgba: [*]const u8) c_int;

const Cvar = enum(c_int) { picmip, round_down, color_mips, simple_mips, texture_bits, overbright, intensity, gamma, max_aniso, exact };
const wraps = [_]c_int{ 0x2900, 0x2901, 0x812F };

const Args = struct {
    name: ?[*:0]const u8 = null,
    pic: ?[]const u8 = null,
    a: c_int = 0,
    b: c_int = 0,
    c: c_int = 0,
    d: c_int = 0,
    e: c_int = 0,
    f: ?[]const f32 = null,
};

fn set(v: Cvar, value: f32) void {
    i_cvar(@backingInt(v), value);
}

fn defaults() void {
    i_files_clear();
    for ([_]f32{ 0, 1, 0, 1, 0, 0, 1, 1, 16, 0 }, 0..) |v, i| i_cvar(cast(c_int, i), v);
    i_config(8192, 24, 1, 0, 0, 1, 16);
    i_reset();
}

fn one(ref: c_int, op: Op, x: Args) []const u8 {
    i_call(ref, op, x.name, if (x.pic) |p| p.ptr else null, if (x.pic) |p| cast(c_int, p.len) else 0, x.a, x.b, x.c, x.d, x.e, if (x.f) |f| f.ptr else null);
    var len: usize = 0;
    const p = i_log(&len);
    return p[0..len];
}

/// Calls both sides and compares; the log is the port's
var last: std.ArrayList(u8) = .empty;
fn both(op: Op, x: Args) ![]const u8 {
    last.clearRetainingCapacity();
    try last.appendSlice(std.heap.c_allocator, one(1, op, x));
    const got = one(0, op, x);
    for ([_][]const u8{ "WRITE PAST", "BAD FREE", "NEGATIVE" }) |bad| {
        if (std.mem.find(u8, got, bad) != null) {
            std.debug.print("{t} {s}: {s}\n", .{ op, x.name orelse "", got });
            return error.Memory;
        }
    }
    if (!std.mem.eql(u8, last.items, got)) {
        const at = std.mem.findDiff(u8, last.items, got).?;
        const from = at -| 300;
        std.debug.print("{t} {s} {d} {d} {d} {d} {x}\n--- C:\n{s}\n--- Zig:\n{s}\n", .{
            op,                                               x.name orelse "",                   x.a, x.b, x.c, x.d, x.e,
            last.items[from..@min(last.items.len, at + 300)], got[from..@min(got.len, at + 300)],
        });
        return error.Different;
    }
    return got;
}

fn has(log: []const u8, what: []const u8) !void {
    if (std.mem.find(u8, log, what) == null) {
        std.debug.print("no \"{s}\" in:\n{s}\n", .{ what, log[0..@min(log.len, 2000)] });
        return error.Missing;
    }
}

fn pixels(r: std.Random, n: usize) ![]u8 {
    const p = try gpa.alloc(u8, n * 4);
    r.bytes(p);
    const alpha = r.uintLessThan(u32, 4);
    if (alpha != 0) {
        for (0..n) |i| p[i * 4 + 3] = 255;
        if (alpha == 1) p[r.uintLessThan(usize, n) * 4 + 3] = 254; // a single one counts
    }
    return p;
}

// ---- files -----------------------------------------------------------------

fn tga(r: std.Random, w: u16, h: u16) ![]u8 {
    const bytes: usize = if (r.boolean()) 4 else 3;
    const d = try gpa.alloc(u8, 18 + @as(usize, w) * h * bytes);
    r.bytes(d);
    @memset(d[0..18], 0);
    d[2] = 2;
    std.mem.writeInt(u16, d[12..14], w, .little);
    std.mem.writeInt(u16, d[14..16], h, .little);
    d[16] = cast(u8, bytes * 8);
    d[17] = if (r.uintLessThan(u32, 8) == 0) 0x20 else 0; // says it is top-down
    return d;
}

fn jpg(r: std.Random, w: u16, h: u16) ![]u8 {
    const p = try pixels(r, @as(usize, w) * h);
    defer gpa.free(p);
    const buf = try gpa.alloc(u8, @as(usize, w) * h * 4 + 4096);
    defer gpa.free(buf);
    const n = JPG_Encode(buf.ptr, cast(c_int, buf.len), 90, w, h, p.ptr);
    return gpa.dupe(u8, buf[0..cast(usize, n)]);
}

fn bmp(r: std.Random, w: u16, h: u16) ![]u8 {
    const size = 54 + @as(usize, w) * h * 4;
    const d = try gpa.alloc(u8, size);
    r.bytes(d);
    @memset(d[0..54], 0);
    d[0..2].* = "BM".*;
    std.mem.writeInt(u32, d[2..6], cast(u32, size), .little);
    d[10] = 54;
    d[14] = 40;
    std.mem.writeInt(u32, d[18..22], w, .little);
    std.mem.writeInt(u32, d[22..26], h, .little);
    d[26] = 1;
    d[28] = 32;
    return d;
}

const exts = [_][]const u8{ "tga", "jpg", "jpeg", "png", "pcx", "bmp" };

// ---- tests -----------------------------------------------------------------

/// Whether the size limit halves one side to nothing
fn halvedAway(size: [2]c_int, picmip: f32, down: bool, limit: c_int) bool {
    var s: [2]u32 = undefined;
    for (&s, size) |*v, n| {
        const up = std.math.ceilPowerOfTwoAssert(u32, cast(u32, n));
        v.* = if (down and n < up) up >> 1 else up;
    }
    const resized = s[0] != size[0] or s[1] != size[1];
    if (resized and 2048 < s[0]) return false; // refused before that
    for (&s) |*v| v.* = @max(v.* >> @intFromFloat(picmip), 1);
    while (limit < @max(s[0], s[1])) for (&s) |*v| {
        v.* >>= 1;
    };
    return @min(s[0], s[1]) == 0;
}

test "sizes and settings" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    const sizes = [_][2]c_int{
        .{ 1, 1 },     .{ 1, 2 },    .{ 2, 1 },    .{ 1, 64 },    .{ 64, 1 },   .{ 3, 5 },    .{ 8, 8 },
        .{ 128, 128 }, .{ 33, 64 },  .{ 64, 33 },  .{ 100, 300 }, .{ 256, 16 }, .{ 2048, 2 }, .{ 2047, 3 },
        .{ 2049, 3 },  .{ 4096, 1 }, .{ 3, 5000 }, .{ 4097, 2 },  .{ 2, 8192 },
    };
    for (sizes) |size| {
        const pic = try pixels(r, cast(usize, size[0] * size[1]));
        defer gpa.free(pic);
        for ([_]f32{ 0, 1, 2, 5, 16 }) |picmip| for ([_]c_int{ 8192, 64, 1 }) |limit| for (0..32) |bits| {
            defaults();
            set(.picmip, picmip);
            set(.round_down, cast(f32, bits & 1));
            set(.simple_mips, cast(f32, bits >> 1 & 1));
            set(.color_mips, cast(f32, bits >> 2 & 1));
            set(.intensity, 1.4);
            set(.gamma, 1.3);
            i_config(limit, 24, cast(c_int, bits >> 3 & 1), 0, 0, 1, 16);
            _ = try both(.colors, .{});
            const x: Args = .{ .name = "a.tga", .pic = pic, .a = size[0], .b = size[1], .c = cast(c_int, bits >> 4 & 1), .d = 1, .e = wraps[1] };
            if (halvedAway(size, picmip, bits & 1 != 0, limit)) {
                try has(one(0, .create, x), "image a.tga"); // the C never returns
            } else {
                _ = try both(.create, x);
            }
        };
    }
    // 4096 wide after rounding up
    defaults();
    set(.round_down, 0);
    const pic = try pixels(r, 2049);
    defer gpa.free(pic);
    try has(try both(.create, .{ .name = "wide", .pic = pic, .a = 2049, .b = 1, .e = wraps[0] }), "max width");
}

test "textures in their own size" {
    const levels = struct {
        fn of(size: [2]c_int, picmip: f32, simple: f32, limit: c_int, pic: []const u8, buf: []u8) ![]const u8 {
            defaults();
            set(.exact, 1);
            set(.picmip, picmip);
            set(.simple_mips, simple);
            i_config(limit, 24, 1, 0, 0, 1, 16);
            _ = one(0, .colors, .{});
            const log = one(0, .create, .{ .name = "a", .pic = pic, .a = size[0], .b = size[1], .c = 1, .d = 1, .e = wraps[1] });
            for ([_][]const u8{ "WRITE PAST", "BAD FREE", "NEGATIVE", "max width" }) |bad| try testing.expect(std.mem.find(u8, log, bad) == null);
            var out: std.Io.Writer = .fixed(buf);
            var lines = std.mem.splitScalar(u8, log, '\n');
            while (lines.next()) |line| if (std.mem.startsWith(u8, line, "level")) try out.print("{s}\n", .{line});
            return out.buffered();
        }
    }.of;
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    var buf: [4096]u8 = undefined;
    for ([_][2]c_int{ .{ 1, 1 }, .{ 1, 7 }, .{ 7, 1 }, .{ 3, 5 }, .{ 6, 9 }, .{ 100, 300 }, .{ 473, 473 }, .{ 2049, 3 }, .{ 5000, 2 }, .{ 640, 1 } }) |size| {
        const pic = try pixels(r, cast(usize, size[0] * size[1]));
        defer gpa.free(pic);
        for ([_]f32{ 0, 1, 3, 16 }) |picmip| for ([_]c_int{ 8192, 64, 1 }) |limit| for ([_]f32{ 0, 1 }) |simple| {
            const text = try levels(size, picmip, simple, limit, pic, &buf);
            var w = @max(size[0] >> @intFromFloat(picmip), 1);
            var h = @max(size[1] >> @intFromFloat(picmip), 1);
            while (limit < @max(w, h)) {
                w = @max(w >> 1, 1);
                h = @max(h >> 1, 1);
            }
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (true) {
                var want: [32]u8 = undefined;
                try has(lines.next().?, try std.fmt.bufPrint(&want, "{d}x{d}", .{ w, h }));
                if (w == 1 and h == 1) break;
                w = @max(w >> 1, 1);
                h = @max(h >> 1, 1);
            }
            try testing.expectEqualStrings("", lines.next().?);
        };
    }
    // no pixel is left out of the next level
    for ([_]f32{ 0, 1 }) |simple| for (0..6 * 10) |i| {
        var flat: [6 * 10 * 4]u8 = @splat(100);
        var before: [4096]u8 = undefined;
        const plain = try levels(.{ 6, 10 }, 0, simple, 8192, &flat, &before);
        flat[i * 4] = 255;
        const text = try levels(.{ 6, 10 }, 0, simple, 8192, &flat, &buf);
        var a = std.mem.splitScalar(u8, plain, '\n');
        var b = std.mem.splitScalar(u8, text, '\n');
        for (0..2) |_| try testing.expect(!std.mem.eql(u8, a.next().?, b.next().?));
    };
    // powers of two are as before
    const pic = try pixels(r, 64 * 16);
    defer gpa.free(pic);
    for ([_]f32{ 0, 1 }) |simple| {
        defaults();
        set(.exact, 1);
        set(.simple_mips, simple);
        _ = try both(.colors, .{});
        _ = try both(.create, .{ .name = "b", .pic = pic, .a = 64, .b = 16, .c = 1, .d = 1, .e = wraps[1] });
    }
}

test "brightness" {
    for ([_]f32{ -1, 0, 0.3, 0.5, 0.77, 1, 1.0001, 1.2, 1.5, 2, 2.2, 3, 3.5, 100, std.math.nan(f32) }) |gamma| {
        for ([_]f32{ -2, 0, 1, 1.01, 1.5, 2, 7.3, 255, 100000 }) |intensity| for ([_]f32{ -1, 0, 1, 2, 9 }) |over| {
            for ([_]c_int{ 0, 16, 24, 32 }) |bits| for (0..2) |ramps| {
                defaults();
                set(.gamma, gamma);
                set(.intensity, intensity);
                set(.overbright, over);
                i_config(8192, bits, cast(c_int, ramps), 0, 0, 0, 0);
                _ = try both(.colors, .{});
                var all: [256 * 4]u8 = undefined;
                for (&all, 0..) |*v, i| v.* = @truncate(if (i % 4 == 3) 255 else i / 4);
                _ = try both(.gamma, .{ .pic = &all });
                _ = try both(.create, .{ .name = "x", .pic = &all, .a = 16, .b = 16, .c = 1, .e = wraps[1] });
            };
        };
    }
}

test "fog" {
    defaults();
    _ = try both(.fogtable, .{});
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();
    const edges = [_]f32{ -1e30, -1, 0, 1e-9, 1.0 / 512.0, 0.002, 0.1249, 0.125, 0.126953125, 0.13, 1, 2, 1e30, 1.0 / 32.0, 31.0 / 32.0, 0.96875, 0.5, -std.math.inf(f32) };
    var f: [edges.len * edges.len][2]f32 = undefined;
    for (&f, 0..) |*p, i| p.* = .{ edges[i / edges.len], edges[i % edges.len] };
    _ = try both(.fog, .{ .a = f.len, .f = @ptrCast(&f) });
    for (0..2000) |_| {
        for (&f) |*p| p.* = .{ r.float(f32) * 0.2 - 0.02, r.float(f32) * 1.2 - 0.1 };
        _ = try both(.fog, .{ .a = f.len, .f = @ptrCast(&f) });
    }
}

test "the renderer's own images" {
    for ([_]f32{ 0, 1 }) |down| for ([_]f32{ 0, 3 }) |picmip| for ([_]f32{ 0, 1, 2 }) |over| for ([_]f32{ 0, 16, 32 }) |bits| {
        defaults();
        set(.round_down, down);
        set(.picmip, picmip);
        set(.overbright, over);
        set(.texture_bits, bits);
        _ = try both(.fogtable, .{});
        try has(try both(.init, .{}), "image *default 72x72");
        try has(try both(.list, .{}), " 37 total images");
    };
}

test "filters, the list, the sum, and too many" {
    defaults();
    _ = try both(.init, .{});
    const names = [_][*:0]const u8{ "GL_NEAREST", "gl_linear", "GL_NEAREST_MIPMAP_NEAREST", "GL_LINEAR_MIPMAP_NEAREST", "GL_NEAREST_MIPMAP_LINEAR", "GL_LINEAR_MIPMAP_LINEAR", "", "GL_CUBIC" };
    for (0..2) |voodoo| {
        i_config(8192, 24, 1, 0, cast(c_int, voodoo), 1, 4);
        for (names) |n| {
            _ = try both(.mode, .{ .name = n });
            _ = try both(.create, .{ .name = n, .pic = &(@as([64]u8, @splat(7))), .a = 4, .b = 4, .c = 1, .e = wraps[2] });
        }
    }
    i_used(5);
    try has(try both(.sum, .{}), "sum 16\n");
    _ = try both(.list, .{});

    const dot: [4]u8 = .{ 1, 2, 3, 4 };
    var buf: [32]u8 = undefined;
    while (i_num_images() < 2048) {
        _ = try both(.create, .{ .name = try std.fmt.bufPrintSentinel(&buf, "dot{d}", .{i_num_images()}, 0), .pic = &dot, .a = 1, .b = 1, .e = wraps[0] });
    }
    try has(try both(.create, .{ .name = "one more", .pic = &dot, .a = 1, .b = 1, .e = wraps[0] }), "MAX_DRAWIMAGES hit");
    _ = try both(.delete, .{});
    try has(try both(.init, .{}), "image *white 8x8");
    const long: [64:0]u8 = @splat('n');
    try has(try both(.create, .{ .name = &long, .pic = &dot, .a = 1, .b = 1, .e = wraps[0] }), "is too long");
    _ = try both(.create, .{ .name = long[1..], .pic = &dot, .a = 1, .b = 1, .e = wraps[0] });
}

test "long names" {
    defaults();
    _ = try both(.init, .{});
    var prng: std.Random.DefaultPrng = .init(3);
    const data = try tga(prng.random(), 4, 4);
    defer gpa.free(data);
    const q: [80:0]u8 = @splat('q');
    for (50..80) |n| for ([_][]const u8{ "", ".tga", ".jpg", ".xyz", ".tga.png", "/a.b/c.tga" }) |ext| {
        var buf: [128]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ q[0..n], ext }, 0);
        i_files_clear();
        _ = try both(.find, .{ .name = name, .e = wraps[1] });
        var cut: [80]u8 = undefined;
        i_files_clear();
        i_file(try std.fmt.bufPrintSentinel(&cut, "{s}.tga", .{q[0..@min(n, 63)]}, 0), data.ptr, cast(c_int, data.len));
        _ = try both(.find, .{ .name = name, .e = wraps[1] });
    };
}

test "what has no result in C" {
    defaults();
    _ = try both(.init, .{});
    _ = try both(.fogtable, .{});
    const nan = std.math.nan(f32);
    try has(one(0, .fog, .{ .a = 1, .f = &.{ nan, 0.5 } }), "00000000 ");
    try has(one(0, .fog, .{ .a = 1, .f = &.{ std.math.inf(f32), 1.0 / 32.0 } }), "3f800000 ");

    // an intensity beyond an int is as bright as it gets
    set(.intensity, 1e30);
    _ = one(0, .colors, .{});
    const bright = one(0, .create, .{ .name = "dim", .pic = &.{ 1, 0, 9, 255 }, .a = 1, .b = 1, .c = 1, .e = wraps[1] });
    const copy = try gpa.dupe(u8, bright);
    defer gpa.free(copy);
    set(.intensity, 255);
    _ = one(0, .colors, .{});
    const at = std.mem.find(u8, copy, "1x1 ").?;
    try has(one(0, .create, .{ .name = "dim", .pic = &.{ 1, 0, 9, 255 }, .a = 1, .b = 1, .c = 1, .e = wraps[1] }), copy[at..][0..20]);

    // names are forgotten with their images
    _ = one(0, .delete, .{});
    try has(one(0, .find, .{ .name = "dim", .e = wraps[1] }), "no image");
}

test "random scenarios" {
    const runs = if (std.c.getenv("R_IMAGE_FUZZ")) |s| try std.fmt.parseInt(u64, std.mem.span(s), 10) else 300;
    const names: [12][:0]const u8 = .{ "a", "textures/b.tga", "textures\\B.TGA", "c.jpg", "d.x/c.png", "*white", "*lightmap0", "e.bmp", "f.jpeg", "g.pcx", "c.xyz", "h.PNG" };
    for (0..runs) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        defaults();
        set(.picmip, cast(f32, r.uintLessThan(u32, 5)));
        set(.round_down, cast(f32, r.uintLessThan(u32, 2)));
        set(.color_mips, cast(f32, r.uintLessThan(u32, 4) / 3));
        set(.simple_mips, cast(f32, r.uintLessThan(u32, 2)));
        set(.texture_bits, cast(f32, r.uintLessThan(u32, 3) * 16));
        set(.overbright, cast(f32, r.uintLessThan(u32, 4)));
        set(.intensity, r.float(f32) * 3);
        set(.gamma, r.float(f32) * 4);
        set(.max_aniso, cast(f32, r.uintLessThan(u32, 20)));
        i_config(([_]c_int{ 8192, 2048, 128 })[r.uintLessThan(usize, 3)], ([_]c_int{ 16, 24 })[r.uintLessThan(usize, 2)], @intFromBool(r.boolean()), @intFromBool(r.boolean()), @intFromBool(r.boolean()), @intFromBool(r.boolean()), r.intRangeAtMost(c_int, 0, 16));
        _ = try both(.fogtable, .{});
        _ = try both(.init, .{});

        // some files, some damaged, some not what their name says
        for (names) |n| {
            if (r.uintLessThan(u32, 3) == 0) continue;
            const w = r.intRangeAtMost(u16, 3, 150); // 3: see halvedAway
            const h = r.intRangeAtMost(u16, 3, 150);
            const kind = r.uintLessThan(u32, 4);
            const made = try switch (kind) {
                0 => tga(r, w, h),
                1 => jpg(r, w, h),
                2 => bmp(r, w, h),
                else => pixels(r, 200),
            };
            defer gpa.free(made);
            var data = try arena.allocator().dupe(u8, made);
            if (r.uintLessThan(u32, 5) == 0) data = data[0..r.uintLessThan(usize, data.len)];
            const base = n[0 .. std.mem.findScalar(u8, n, '.') orelse n.len];
            const ext = if (kind < 3 and r.uintLessThan(u32, 6) != 0) ([_][]const u8{ "tga", "jpg", "bmp" })[kind] else exts[r.uintLessThan(usize, exts.len)];
            const name = try std.fmt.allocPrintSentinel(arena.allocator(), "{s}.{s}", .{ base, ext }, 0);
            i_file(name, data.ptr, cast(c_int, data.len));
        }

        for (0..40) |_| {
            const name = names[r.uintLessThan(usize, names.len)].ptr;
            const mip: c_int = @intFromBool(r.boolean());
            const picmip: c_int = @intFromBool(r.boolean());
            const wrap = wraps[r.uintLessThan(usize, 3)];
            switch (r.uintLessThan(u32, 16)) {
                0...7 => _ = try both(.find, .{ .name = name, .c = mip, .d = picmip, .e = wrap }),
                8...10 => {
                    const w = r.intRangeAtMost(u16, 3, 140);
                    const h = r.intRangeAtMost(u16, 3, 140);
                    const p = try pixels(r, @as(usize, w) * h);
                    defer gpa.free(p);
                    _ = try both(.create, .{ .name = name, .pic = p, .a = w, .b = h, .c = mip, .d = picmip, .e = wrap });
                },
                11 => _ = try both(.mode, .{ .name = ([_][*:0]const u8{ "GL_NEAREST", "GL_LINEAR_MIPMAP_LINEAR", "what" })[r.uintLessThan(usize, 3)] }),
                12 => {
                    i_used(r.intRangeAtMost(c_int, 0, 3));
                    _ = try both(.sum, .{});
                    _ = try both(.list, .{});
                },
                13 => {
                    set(.gamma, r.float(f32) * 4);
                    _ = try both(.colors, .{});
                },
                14 => {
                    const w = r.intRangeAtMost(u16, 1, 50);
                    const h = r.intRangeAtMost(u16, 1, 50);
                    const p = try pixels(r, @as(usize, w) * h);
                    defer gpa.free(p);
                    const op: Op = if (r.boolean()) .save else .savebuf;
                    _ = try both(op, .{ .name = "shot.jpg", .pic = p, .a = w, .b = h, .c = r.intRangeAtMost(c_int, 1, 100) });
                },
                else => if (r.uintLessThan(u32, 4) == 0) {
                    _ = try both(.delete, .{});
                    _ = try both(.init, .{});
                },
            }
        }
    }
    i_reset();
}

fn readEntry(arc: *pk3.Archive, i: usize, size: usize) ![]u8 {
    const data = try gpa.alloc(u8, size);
    errdefer gpa.free(data);
    const f = try pk3.openFile(arc, i);
    defer pk3.closeFile(f);
    var got: usize = 0;
    while (got < data.len) {
        const n = try f.read(data[got..]);
        if (n == 0) break;
        got += n;
    }
    if (got != data.len) return error.ShortRead;
    return data;
}

test "corpus (IMAGE_CORPUS=dir of pk3s)" {
    const dir_path = std.c.getenv("IMAGE_CORPUS") orelse return error.SkipZigTest;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, std.mem.span(dir_path), .{ .iterate = true });
    defer dir.close(io);
    var prng: std.Random.DefaultPrng = .init(4);
    const r = prng.random();
    var found: usize = 0;
    var loaded: usize = 0;
    var it = dir.iterate();
    var path: [4096]u8 = undefined;
    while (try it.next(io)) |ent| {
        if (!std.ascii.endsWithIgnoreCase(ent.name, ".pk3")) continue;
        const full = try std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ dir_path, ent.name }, 0);
        const arc = pk3.open(full) orelse {
            std.debug.print("cannot open {s}\n", .{ent.name});
            continue;
        };
        defer pk3.close(arc);
        for (arc.entries, 0..) |entry, i| {
            const ext = for (exts) |e| {
                if (std.ascii.endsWithIgnoreCase(entry.name, e) and e.len < entry.name.len and entry.name[entry.name.len - e.len - 1] == '.') break e;
            } else continue;
            const data = readEntry(arc, i, entry.uncompressed) catch continue;
            defer gpa.free(data);
            defaults();
            set(.picmip, cast(f32, r.uintLessThan(u32, 3)));
            set(.round_down, cast(f32, r.uintLessThan(u32, 2)));
            set(.simple_mips, cast(f32, @min(r.uintLessThan(u32, 4), 1)));
            set(.intensity, 1.2);
            i_config(8192, 24, @intFromBool(r.boolean()), 0, 0, 1, 16);
            _ = try both(.colors, .{});
            var name: [16]u8 = undefined;
            const n = try std.fmt.bufPrintSentinel(&name, "pic.{s}", .{ext}, 0);
            i_file(n, data.ptr, cast(c_int, data.len));
            errdefer std.debug.print("{s}: {s}\n", .{ ent.name, entry.name });
            // as files name it, or by another format's name
            const log = try both(.find, .{ .name = if (r.boolean()) n else "pic", .c = @intFromBool(r.uintLessThan(u32, 4) != 0), .d = 1, .e = wraps[1] });
            found += 1;
            if (std.mem.find(u8, log, "\nimage pic") != null) loaded += 1;
        }
    }
    i_reset();
    std.debug.print("{d} images, {d} loaded, the same both ways\n", .{ found, loaded });
}
