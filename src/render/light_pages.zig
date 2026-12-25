//! r_mergeLightmaps: a map's light textures (lightmaps), 128 texels on a side
//! each, put together on a few larger pages.  Surfaces that differ only in
//! which of them they use then have the same shader, and are drawn at once.
//!
//! Around each is a border that repeats its outermost texels, so that the
//! filter finds there what clamping gave it.
const std = @import("std");
const cast = @import("cast").cast;

/// A light texture's texels on a side
pub const size = 128;
const border = 1;
const step = size + 2 * border;

pub const Pixel = [4]u8;
pub const Tile = [size * size]Pixel;

/// What every page is like.  Its sides are powers of two: images.zig resizes
/// any others.
pub const Layout = struct {
    width: usize,
    height: usize,

    /// The smallest page that has room for `n`, or the largest there may be
    pub fn init(n: usize, largest: usize) ?Layout {
        var l: Layout = .{ .width = 256, .height = 256 };
        if (largest < l.width) return null;
        while (l.room() < n) {
            // (wide, then square again)
            if (l.width == l.height) {
                if (largest < 2 * l.width) break;
                l.width *= 2;
            } else l.height *= 2;
        }
        return l;
    }

    /// How many fit on a page
    pub fn room(l: Layout) usize {
        return (l.width / step) * (l.height / step);
    }

    pub fn pages(l: Layout, n: usize) usize {
        return (n + l.room() - 1) / l.room();
    }

    /// The first texel of the `i`th on its page
    fn corner(l: Layout, i: usize) [2]usize {
        const at = i % l.room();
        const across = l.width / step;
        return .{ at % across * step + border, at / across * step + border };
    }

    /// Puts the `i`th on its page, border and all
    pub fn put(l: Layout, page: []Pixel, i: usize, tile: *const Tile) void {
        const at = l.corner(i);
        for (0..step) |y| {
            const row = tile[(std.math.clamp(y, border, size + border - 1) - border) * size ..][0..size];
            const to = page[(at[1] - border + y) * l.width + at[0] - border ..][0..step];
            @memset(to[0..border], row[0]);
            @memcpy(to[border..][0..size], row);
            @memset(to[border + size ..], row[size - 1]);
        }
    }

    /// Where on its page a place on the `i`th is
    pub fn place(l: Layout, i: usize, st: [2]f32) [2]f32 {
        const at = l.corner(i);
        return .{
            (cast(f32, at[0]) + st[0] * size) / cast(f32, l.width),
            (cast(f32, at[1]) + st[1] * size) / cast(f32, l.height),
        };
    }
};

/// Past the edges the border isn't enough (and NaN is nowhere)
pub fn within(st: [2]f32) bool {
    return 0 <= st[0] and st[0] <= 1 and 0 <= st[1] and st[1] <= 1;
}

const testing = std.testing;

/// What a card's linear filter gives, clamped to the edges
fn sample(pixels: []const Pixel, width: usize, height: usize, st: [2]f32) [3]f32 {
    const x = @as(f64, st[0]) * cast(f64, width) - 0.5;
    const y = @as(f64, st[1]) * cast(f64, height) - 0.5;
    var sum: [3]f64 = @splat(0);
    for ([2]f64{ 0, 1 }) |dy| for ([2]f64{ 0, 1 }) |dx| {
        const by = @abs(1 - dx - (x - @floor(x))) * @abs(1 - dy - (y - @floor(y)));
        const px: usize = cast(usize, std.math.clamp(@floor(x) + dx, 0, cast(f64, width - 1)));
        const py: usize = cast(usize, std.math.clamp(@floor(y) + dy, 0, cast(f64, height - 1)));
        for (&sum, pixels[py * width + px][0..3]) |*s, v| s.* += by * cast(f64, v);
    };
    return .{ cast(f32, sum[0]), cast(f32, sum[1]), cast(f32, sum[2]) };
}

test "a place on a page looks as it did on its own texture" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for ([_]struct { usize, usize, usize }{ .{ 1, 2048, 1 }, .{ 3, 2048, 1 }, .{ 10, 2048, 1 }, .{ 11, 512, 2 }, .{ 5, 256, 5 } }) |case| {
        const n, const largest, const want_pages = case;
        const l = Layout.init(n, largest).?;
        try testing.expectEqual(want_pages, l.pages(n));
        const tiles = try gpa.alloc(Tile, n);
        defer gpa.free(tiles);
        for (tiles) |*t| for (t) |*p| {
            p.* = @bitCast(r.int(u32));
        };
        const pages = try gpa.alloc([]Pixel, l.pages(n));
        defer gpa.free(pages);
        for (pages) |*p| p.* = try gpa.alloc(Pixel, l.width * l.height);
        defer for (pages) |p| gpa.free(p);
        for (tiles, 0..) |*t, i| l.put(pages[i / l.room()], i, t);
        for (tiles, 0..) |*t, i| for (0..600) |k| {
            var st: [2]f32 = .{ r.float(f32), r.float(f32) };
            // the edges too
            if (k % 4 == 1) st[k / 4 % 2] = cast(f32, k / 8 % 2);
            if (k % 40 == 2) st = .{ cast(f32, k / 40 % 2), cast(f32, k / 80 % 2) };
            try testing.expect(within(st));
            const a = sample(t, size, size, st);
            const b = sample(pages[i / l.room()], l.width, l.height, l.place(i, st));
            for (a, b) |x, y| try testing.expectApproxEqAbs(x, y, 0.1);
        };
    }
}

test "the page that is chosen" {
    for ([_]struct { usize, usize, usize }{ .{ 1, 256, 256 }, .{ 2, 512, 256 }, .{ 3, 512, 256 }, .{ 9, 512, 512 }, .{ 21, 1024, 512 }, .{ 49, 1024, 1024 }, .{ 50, 2048, 1024 }, .{ 225, 2048, 2048 }, .{ 256, 2048, 2048 } }) |want| {
        const l = Layout.init(want[0], 2048).?;
        try testing.expectEqual([2]usize{ want[1], want[2] }, [2]usize{ l.width, l.height });
    }
    try testing.expectEqual(null, Layout.init(1, 128));
    try testing.expect(!within(.{ -0.001, 0.5 }) and !within(.{ 0.5, 1.001 }) and !within(.{ std.math.nan(f32), 0 }));
}
