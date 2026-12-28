//! Differential test: the Zig TGA, BMP, PCX and PNG loaders (src/image)
//! against the C loaders of code/renderer/tr_image.c they replaced (kept
//! in test/image_ref_loaders.c, run by test/image_ref.c).
//!
//! Generated files of every kind each loader takes (TGA types 2, 3 and 10
//! at every depth, RLE packets across rows; BMP 8/24/32 bit; PCX runs; PNG
//! every colour type and bit depth, every filter, Adam7, PLTE, tRNS, split
//! IDATs, stored and compressed), then damaged copies: truncated, bytes
//! flipped, headers changed.  Both must give the same pixels, or fail the
//! same way with the same message.  Only damage the C survives is made:
//! where it read or wrote out of bounds or looped (see png.zig, bmp.zig,
//! pcx.zig) the Zig loader is tested on its own.
//!
//! IMAGE_CORPUS=dir loads every .tga, .png, .bmp and .pcx in dir/*.pk3
//! both ways, and times both.
const std = @import("std");
const cast = @import("cast").cast;
const root = @import("root.zig");
const common = @import("common.zig");
const pk3 = @import("pk3");
const flate = std.compress.flate;

extern fn ref_load(format: c_int, name: [*:0]const u8, data: [*]const u8, len: c_int, pic: *?[*]u8, w: *c_int, h: *c_int, msg: *[*:0]const u8, levels: *c_int) c_int;
extern fn ref_free(p: ?*anyopaque) void;
extern fn ref_set_slack(bytes: c_int) void;

const gpa = std.testing.allocator;
const Format = root.Format;

const print_all = 1;
const print_developer = 2;
const print_warning = 4;

const Options = struct {
    /// Compare only RGB: the RGB 8-bit tRNS fix (png.zig) changes alpha.
    rgb_only: bool = false,
};

const Outcome = enum { loaded, dropped, no_image };

const Tally = struct {
    loaded: usize = 0,
    dropped: usize = 0,
    no_image: usize = 0,

    fn add(t: *Tally, o: Outcome) void {
        switch (o) {
            .loaded => t.loaded += 1,
            .dropped => t.dropped += 1,
            .no_image => t.no_image += 1,
        }
    }
};

/// Loads `data` both ways; they must agree.
fn compare(format: Format, data: []const u8, opt: Options) !Outcome {
    const name = "textures/test/image";
    var pic: ?[*]u8 = null;
    var w: c_int = 0;
    var h: c_int = 0;
    var msg: [*:0]const u8 = "";
    var levels: c_int = 0;
    // Slack for what the C reads past the end of the file: up to the
    // image's pixel data (TGA, BMP, PCX); PNG stays in bounds.
    ref_set_slack(cast(c_int, @min(65536 + 8 * headerPixels(format, data), 1 << 25)));
    defer ref_set_slack(1 << 25);
    const r = ref_load(@backingInt(format), name, data.ptr, cast(c_int, data.len), &pic, &w, &h, &msg, &levels);
    defer ref_free(pic);

    var rep: common.Report = .{ .name = name };
    const got = root.load(format, gpa, gpa, data, &rep);
    defer if (got) |img| gpa.free(img.pixels) else |_| {};
    errdefer std.debug.print("{s}: C {d} '{s}' levels {d}; Zig {any} {t} '{s}'\n", .{ @tagName(format), r, msg, levels, got, rep.failure, rep.msg });

    switch (r) {
        1 => {
            const img = try got;
            try std.testing.expectEqual(cast(u32, w), img.width);
            try std.testing.expectEqual(cast(u32, h), img.height);
            const ref = pic.?[0..img.pixels.len];
            if (opt.rgb_only) {
                for (0..img.pixels.len / 4) |i| try std.testing.expectEqualSlices(u8, ref[i * 4 ..][0..3], img.pixels[i * 4 ..][0..3]);
            } else {
                if (!std.mem.eql(u8, ref, img.pixels)) {
                    const at = std.mem.indexOfDiff(u8, ref, img.pixels).?;
                    std.debug.print("{d}x{d}: first difference at pixel {d}, byte {d}: C {d} Zig {d}\n", .{ w, h, at / 4, at % 4, ref[at], img.pixels[at] });
                    return error.PixelsDiffer;
                }
            }
            try std.testing.expectEqual(levels & print_warning != 0, rep.flags.top_down);
            try std.testing.expect(levels & ~@as(c_int, print_warning) == 0);
            return .loaded;
        },
        -1 => {
            try std.testing.expectError(error.Failed, got);
            try std.testing.expectEqual(common.Failure.drop, rep.failure);
            try std.testing.expectEqualStrings(std.mem.span(msg), rep.msg);
            return .dropped;
        },
        else => {
            try std.testing.expectError(error.Failed, got);
            const want: c_int = switch (rep.failure) {
                .print => print_all,
                .print_developer => print_developer,
                .silent => 0,
                .drop => return error.DroppedInsteadOfNoImage,
            };
            try std.testing.expectEqual(want, levels);
            try std.testing.expectEqualStrings(std.mem.span(msg), rep.msg);
            return .no_image;
        },
    }
}

/// Loads with the Zig loader alone.
fn zigLoad(format: Format, data: []const u8, rep: *common.Report) common.Error!common.Image {
    rep.* = .{ .name = "textures/test/image" };
    return root.load(format, gpa, gpa, data, rep);
}

// ---- TGA ------------------------------------------------------------------

const Tga = struct {
    type: u8,
    bits: u8,
    w: u16,
    h: u16,
    id_len: u8 = 0,
    top_down: bool = false,
};

/// Pixel values with repeats, so that runs happen.
fn pixelStream(r: std.Random, out: []u8, bytes: usize) void {
    var i: usize = 0;
    while (i < out.len) {
        const n = @min(out.len - i, bytes * (1 + r.uintLessThan(usize, 6)));
        if (bytes <= i and r.boolean()) {
            for (0..n) |k| out[i + k] = out[i - bytes + k % bytes];
        } else r.bytes(out[i..][0..n]);
        i += n;
    }
}

fn makeTga(r: std.Random, t: Tga) ![]u8 {
    var f: std.ArrayList(u8) = .empty;
    errdefer f.deinit(gpa);
    var head: [18]u8 = @splat(0);
    head[0] = t.id_len;
    head[2] = t.type;
    std.mem.writeInt(u16, head[12..14], t.w, .little);
    std.mem.writeInt(u16, head[14..16], t.h, .little);
    head[16] = t.bits;
    head[17] = if (t.top_down) 0x20 else 0;
    try f.appendSlice(gpa, &head);
    for (0..t.id_len) |_| try f.append(gpa, r.int(u8));
    const bytes = t.bits / 8;
    const px = try gpa.alloc(u8, @as(usize, t.w) * t.h * bytes);
    defer gpa.free(px);
    pixelStream(r, px, bytes);
    if (t.type != 10) {
        try f.appendSlice(gpa, px);
    } else {
        // Packets of up to 128 pixels over the whole stream, across rows.
        const n = px.len / bytes;
        var i: usize = 0;
        while (i < n) {
            var run: usize = 1;
            while (i + run < n and run < 128 and std.mem.eql(u8, px[i * bytes ..][0..bytes], px[(i + run) * bytes ..][0..bytes])) run += 1;
            if (1 < run) {
                try f.append(gpa, cast(u8, 0x80 | (run - 1)));
                try f.appendSlice(gpa, px[i * bytes ..][0..bytes]);
                i += run;
            } else {
                var lit: usize = 1;
                while (i + lit < n and lit < 128 and (n <= i + lit + 1 or !std.mem.eql(u8, px[(i + lit) * bytes ..][0..bytes], px[(i + lit + 1) * bytes ..][0..bytes]))) lit += 1;
                try f.append(gpa, cast(u8, lit - 1));
                try f.appendSlice(gpa, px[i * bytes ..][0 .. lit * bytes]);
                i += lit;
            }
        }
        // A last packet may run on past the image; LoadTGA drops the rest.
        if (r.boolean()) {
            try f.append(gpa, @as(u8, 0x80) | r.int(u7));
            for (0..bytes) |_| try f.append(gpa, r.int(u8));
        }
    }
    return f.toOwnedSlice(gpa);
}

fn randomTga(r: std.Random) Tga {
    const kinds = [_][2]u8{ .{ 2, 24 }, .{ 2, 32 }, .{ 3, 8 }, .{ 3, 24 }, .{ 3, 32 }, .{ 10, 24 }, .{ 10, 32 } };
    const k = kinds[r.uintLessThan(usize, kinds.len)];
    return .{
        .type = k[0],
        .bits = k[1],
        .w = r.intRangeAtMost(u16, 1, 70),
        .h = r.intRangeAtMost(u16, 1, 40),
        .id_len = if (r.boolean()) r.int(u8) else 0,
        .top_down = r.uintLessThan(u8, 4) == 0,
    };
}

/// The image size a header claims, as far as the C loaders read by it.
fn headerPixels(format: Format, data: []const u8) u64 {
    return switch (format) {
        .tga => @as(u64, common.le16(data, 12)) * common.le16(data, 14),
        .bmp => @as(u64, @abs(@as(i32, @bitCast(common.le32(data, 18))))) * @abs(@as(i32, @bitCast(common.le32(data, 22)))),
        .pcx => (@as(u64, common.le16(data, 8)) + 1) * (@as(u64, common.le16(data, 10)) + 1),
        .png => 0,
    };
}

/// The damage the C loaders survive: header sizes stay small.
fn smallEnough(format: Format, data: []const u8) bool {
    return headerPixels(format, data) <= 1 << 20;
}

fn damage(r: std.Random, format: Format, data: []u8, head: usize) []u8 {
    switch (r.uintLessThan(u8, 3)) {
        0 => return data[0..r.uintLessThan(usize, data.len + 1)],
        1 => {
            const at = r.uintLessThan(usize, @min(head, data.len));
            data[at] = r.int(u8);
        },
        else => for (0..1 + r.uintLessThan(usize, 4)) |_| {
            data[r.uintLessThan(usize, data.len)] ^= @as(u8, 1) << r.int(u3);
        },
    }
    if (!smallEnough(format, data)) data[r.uintLessThan(usize, data.len)] = 0;
    return data;
}

test "TGA: every type and depth, RLE across rows, as LoadTGA" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    var t: Tally = .{};
    for (0..1500) |_| {
        const f = try makeTga(r, randomTga(r));
        defer gpa.free(f);
        t.add(try compare(.tga, f, .{}));
    }
    try std.testing.expectEqual(@as(usize, 1500), t.loaded);
}

test "TGA: errors and damaged files, as LoadTGA" {
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();
    // Each refusal.
    const cases = [_]struct { Tga, []const u8 }{
        .{ .{ .type = 1, .bits = 24, .w = 4, .h = 4 }, "LoadTGA: Only type 2 (RGB), 3 (gray), and 10 (RGB) TGA images supported\n" },
        .{ .{ .type = 2, .bits = 16, .w = 4, .h = 4 }, "LoadTGA: Only 32 or 24 bit images supported (no colormaps)\n" },
        .{ .{ .type = 3, .bits = 16, .w = 4, .h = 4 }, "LoadTGA: illegal pixel_size '16' in file 'textures/test/image'\n" },
        .{ .{ .type = 2, .bits = 24, .w = 0, .h = 4 }, "LoadTGA: textures/test/image has an invalid image size\n" },
        .{ .{ .type = 10, .bits = 24, .w = 4, .h = 0 }, "LoadTGA: textures/test/image has an invalid image size\n" },
    };
    for (cases) |c| {
        const f = try makeTga(r, c[0]);
        defer gpa.free(f);
        try std.testing.expectEqual(Outcome.dropped, try compare(.tga, f, .{}));
        var rep: common.Report = undefined;
        try std.testing.expectError(error.Failed, zigLoad(.tga, f, &rep));
        try std.testing.expectEqualStrings(c[1], rep.msg);
    }
    {
        const f = try makeTga(r, .{ .type = 2, .bits = 24, .w = 4, .h = 4 });
        defer gpa.free(f);
        f[1] = 1;
        try std.testing.expectEqual(Outcome.dropped, try compare(.tga, f, .{}));
    }
    var t: Tally = .{};
    for (0..3000) |_| {
        const f = try makeTga(r, randomTga(r));
        defer gpa.free(f);
        t.add(try compare(.tga, damage(r, .tga, f, 18), .{}));
    }
    std.debug.print("TGA damaged: {d} loaded, {d} dropped\n", .{ t.loaded, t.dropped });
    try std.testing.expect(0 < t.loaded and 0 < t.dropped);
}

test "TGA: a truncated file and a top-down one are flagged" {
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    const f = try makeTga(r, .{ .type = 10, .bits = 32, .w = 9, .h = 9, .top_down = true });
    defer gpa.free(f);
    var rep: common.Report = undefined;
    const whole = try zigLoad(.tga, f, &rep);
    gpa.free(whole.pixels);
    try std.testing.expect(rep.flags.top_down and !rep.flags.truncated);
    const cut = try zigLoad(.tga, f[0 .. f.len / 2], &rep);
    gpa.free(cut.pixels);
    try std.testing.expect(rep.flags.truncated);
}

// ---- BMP ------------------------------------------------------------------

fn makeBmp(r: std.Random, bits: u16, w: i32, h: i32) ![]u8 {
    const pixels: usize = @as(usize, @abs(w)) * @abs(h);
    const palette: usize = if (bits == 8) 1024 else 0;
    const len = 54 + palette + pixels * (bits / 8);
    const f = try gpa.alloc(u8, len);
    r.bytes(f);
    f[0] = 'B';
    f[1] = 'M';
    std.mem.writeInt(u32, f[2..6], cast(u32, len), .little);
    std.mem.writeInt(u32, f[10..14], cast(u32, 54 + palette), .little);
    std.mem.writeInt(u32, f[14..18], 40, .little);
    std.mem.writeInt(i32, f[18..22], w, .little);
    std.mem.writeInt(i32, f[22..26], h, .little);
    std.mem.writeInt(u16, f[26..28], 1, .little);
    std.mem.writeInt(u16, f[28..30], bits, .little);
    std.mem.writeInt(u32, f[30..34], 0, .little);
    return f;
}

test "BMP: 8, 24 and 32 bit, as LoadBMP in a 32-bit build" {
    var prng: std.Random.DefaultPrng = .init(4);
    const r = prng.random();
    for (0..600) |i| {
        const bits: u16 = ([_]u16{ 8, 24, 32 })[i % 3];
        const w = r.intRangeAtMost(i32, 1, 50);
        var h = r.intRangeAtMost(i32, 1, 50);
        if (r.uintLessThan(u8, 4) == 0) h = -h;
        const f = try makeBmp(r, bits, w, h);
        defer gpa.free(f);
        try std.testing.expectEqual(Outcome.loaded, try compare(.bmp, f, .{}));
    }
}

test "BMP: errors and damaged files, as LoadBMP" {
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    const n = "textures/test/image";
    const Edit = struct { at: usize, v: u32, size: u8 };
    const cases = [_]struct { Edit, []const u8 }{
        .{ .{ .at = 0, .v = 'X' | 'Y' << 8, .size = 2 }, "LoadBMP: only Windows-style BMP files supported (" ++ n ++ ")\n" },
        .{ .{ .at = 2, .v = 7, .size = 4 }, "LoadBMP: header size does not match file size (7 vs. 246) (" ++ n ++ ")\n" },
        .{ .{ .at = 30, .v = 1, .size = 4 }, "LoadBMP: only uncompressed BMP files supported (" ++ n ++ ")\n" },
        .{ .{ .at = 28, .v = 4, .size = 2 }, "LoadBMP: monochrome and 4-bit BMP files not supported (" ++ n ++ ")\n" },
        .{ .{ .at = 18, .v = 0, .size = 4 }, "LoadBMP: " ++ n ++ " has an invalid image size\n" },
        .{ .{ .at = 18, .v = 0x10000, .size = 4 }, "LoadBMP: " ++ n ++ " has an invalid image size\n" },
        .{ .{ .at = 28, .v = 12, .size = 2 }, "LoadBMP: illegal pixel_size '12' in file '" ++ n ++ "'\n" },
    };
    for (cases) |c| {
        const f = try makeBmp(r, 24, 8, 8);
        defer gpa.free(f);
        const e = c[0];
        for (0..e.size) |k| f[e.at + k] = @truncate(e.v >> @intCast(k * 8));
        if (e.at == 18 and e.v == 0x10000) std.mem.writeInt(u32, f[22..26], 0x10000, .little);
        try std.testing.expectEqual(Outcome.dropped, try compare(.bmp, f, .{}));
        var rep: common.Report = undefined;
        try std.testing.expectError(error.Failed, zigLoad(.bmp, f, &rep));
        try std.testing.expectEqualStrings(c[1], rep.msg);
    }
    var t: Tally = .{};
    for (0..3000) |i| {
        const bits: u16 = ([_]u16{ 8, 24, 32 })[i % 3];
        const f = try makeBmp(r, bits, r.intRangeAtMost(i32, 1, 30), r.intRangeAtMost(i32, -30, 30) | 1);
        defer gpa.free(f);
        var d = damage(r, .bmp, f, 54);
        // Truncated with the size field to match: reads past the end.
        if (6 <= d.len and r.boolean()) std.mem.writeInt(u32, d[2..6], cast(u32, d.len), .little);
        if (!smallEnough(.bmp, d)) continue;
        // 16-bit is decoded from the file; LoadBMP read its own output.
        if (common.le16(d, 28) == 16) d[28] = 24;
        t.add(try compare(.bmp, d, .{}));
    }
    std.debug.print("BMP damaged: {d} loaded, {d} dropped\n", .{ t.loaded, t.dropped });
    try std.testing.expect(0 < t.loaded and 0 < t.dropped);
}

test "BMP: 16 bit" {
    var prng: std.Random.DefaultPrng = .init(6);
    const f = try makeBmp(prng.random(), 16, 2, 1);
    defer gpa.free(f);
    std.mem.writeInt(u16, f[54..56], 0x7fff, .little); // white, bottom-left
    std.mem.writeInt(u16, f[56..58], 31 << 10 | 1 << 5 | 2, .little);
    var rep: common.Report = undefined;
    const img = try zigLoad(.bmp, f, &rep);
    defer gpa.free(img.pixels);
    try std.testing.expectEqualSlices(u8, &.{ 248, 248, 248, 255, 248, 8, 16, 255 }, img.pixels);
}

// ---- PCX ------------------------------------------------------------------

fn makePcx(r: std.Random, w: u16, h: u16, overrun: bool) ![]u8 {
    var f: std.ArrayList(u8) = .empty;
    errdefer f.deinit(gpa);
    var head: [128]u8 = @splat(0);
    head[0] = 0x0a;
    head[1] = 5;
    head[2] = 1;
    head[3] = 8;
    std.mem.writeInt(u16, head[8..10], w - 1, .little);
    std.mem.writeInt(u16, head[10..12], h - 1, .little);
    head[65] = 1;
    std.mem.writeInt(u16, head[66..68], w, .little);
    try f.appendSlice(gpa, &head);
    for (0..h) |_| {
        var x: usize = 0;
        while (x < w) {
            const v = r.int(u8);
            var run = @min(r.intRangeAtMost(usize, 1, 63), w - x);
            if (overrun and r.uintLessThan(u8, 8) == 0) run = r.intRangeAtMost(usize, 0, 63);
            if (run == 1 and v < 0xC0 and r.boolean()) {
                try f.append(gpa, v);
            } else {
                try f.append(gpa, cast(u8, 0xC0 | run));
                try f.append(gpa, v);
            }
            x += @max(run, 0);
            if (run == 0) continue;
        }
    }
    try f.append(gpa, 0x0c);
    for (0..768) |_| try f.append(gpa, r.int(u8));
    return f.toOwnedSlice(gpa);
}

test "PCX: runs, as LoadPCX32" {
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    for (0..800) |i| {
        // Runs past the end of a row (the last row's too, which LoadPCX
        // wrote past its buffer).
        const f = try makePcx(r, r.intRangeAtMost(u16, 1, 90), r.intRangeAtMost(u16, 1, 40), i % 2 == 1);
        defer gpa.free(f);
        try std.testing.expectEqual(Outcome.loaded, try compare(.pcx, f, .{}));
    }
}

test "PCX: errors and damaged files, as LoadPCX32" {
    var prng: std.Random.DefaultPrng = .init(8);
    const r = prng.random();
    var t: Tally = .{};
    for (0..3000) |_| {
        const f = try makePcx(r, r.intRangeAtMost(u16, 1, 40), r.intRangeAtMost(u16, 1, 40), true);
        defer gpa.free(f);
        const d = damage(r, .pcx, f, 128);
        // LoadPCX read its palette from before the file if it was shorter.
        if (d.len < 768 and !badPcxHeader(d)) continue;
        t.add(try compare(.pcx, d, .{}));
    }
    std.debug.print("PCX damaged: {d} loaded, {d} no image\n", .{ t.loaded, t.no_image });
    try std.testing.expect(0 < t.loaded and 0 < t.no_image);

    const f = try makePcx(r, 1100, 2, false);
    defer gpa.free(f);
    var rep: common.Report = undefined;
    try std.testing.expectError(error.Failed, zigLoad(.pcx, f, &rep));
    try std.testing.expectEqualStrings("Bad pcx file textures/test/image (1100 x 2) (1099 x 1)\n", rep.msg);
    const short = f[0..200];
    std.mem.writeInt(u16, short[8..10], 999, .little);
    try std.testing.expectError(error.Failed, zigLoad(.pcx, short, &rep));
    try std.testing.expectEqualStrings("PCX file textures/test/image was malformed", rep.msg);
}

fn badPcxHeader(d: []const u8) bool {
    return common.at(d, 0) != 0x0a or common.at(d, 1) != 5 or common.at(d, 2) != 1 or common.at(d, 3) != 8 or
        1024 <= common.le16(d, 8) or 1024 <= common.le16(d, 10);
}

// ---- PNG ------------------------------------------------------------------

const Png = struct {
    colour: u8,
    depth: u8,
    w: u32,
    h: u32,
    interlaced: bool = false,
    palette: u16 = 0,
    trns: ?[]const u8 = null,
    stored: bool = false,
    /// Extra chunks before and after the PLTE (none zero-length).
    extras: bool = false,
};

fn chunk(f: *std.ArrayList(u8), @"type": *const [4]u8, data: []const u8) !void {
    var n: [4]u8 = undefined;
    std.mem.writeInt(u32, &n, cast(u32, data.len), .big);
    try f.appendSlice(gpa, &n);
    try f.appendSlice(gpa, @"type");
    try f.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(@"type");
    crc.update(data);
    std.mem.writeInt(u32, &n, crc.final(), .big);
    try f.appendSlice(gpa, &n);
}

fn components(colour: u8) u32 {
    return switch (colour) {
        0, 3 => 1,
        2 => 3,
        4 => 2,
        else => 4,
    };
}

/// The filtered scanlines of an image (pass by pass for Adam7), random
/// samples with a share of `special` pixels (a tRNS colour, say).
fn rawImage(r: std.Random, p: Png, special: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const bits = components(p.colour) * p.depth;
    const bpp = @max(1, bits / 8);
    const passes: []const [4]u32 = if (p.interlaced)
        &.{ .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 }, .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 } }
    else
        &.{.{ 0, 0, 1, 1 }};
    for (passes) |ps| {
        const pw = if (ps[0] < p.w) (p.w - ps[0] + ps[2] - 1) / ps[2] else 0;
        const ph = if (ps[1] < p.h) (p.h - ps[1] + ps[3] - 1) / ps[3] else 0;
        if (pw == 0) continue;
        const len = (pw * bits + 7) / 8;
        const prev = try gpa.alloc(u8, len);
        defer gpa.free(prev);
        @memset(prev, 0);
        const line = try gpa.alloc(u8, len);
        defer gpa.free(line);
        for (0..ph) |y| {
            r.bytes(line);
            if (special) |s| if (8 <= bits) {
                var x: usize = 0;
                while (x + bpp <= len) : (x += bpp) if (r.uintLessThan(u8, 3) == 0) @memcpy(line[x..][0..bpp], s[0..bpp]);
            };
            if (p.colour == 3 and 0 < p.palette and bits == 8) for (line) |*b| {
                b.* = cast(u8, b.* % @min(p.palette + 2, 256)); // mostly in the palette
            };
            const filter = r.uintLessThan(u8, 5);
            try out.append(gpa, filter);
            for (line, 0..) |v, i| {
                const a: u8 = if (bpp <= i) line[i - bpp] else 0;
                const b: u8 = if (0 < y) prev[i] else 0;
                const c: u8 = if (bpp <= i and 0 < y) prev[i - bpp] else 0;
                const pred: u8 = switch (filter) {
                    0 => 0,
                    1 => a,
                    2 => b,
                    3 => cast(u8, (@as(u16, a) + b) / 2),
                    else => paeth(a, b, c),
                };
                try out.append(gpa, v -% pred);
            }
            @memcpy(prev, line);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn zlib(r: std.Random, raw: []const u8, stored: bool) ![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, 1024);
    errdefer aw.deinit();
    if (stored) {
        try aw.writer.writeAll(&.{ 0x78, 0x01 });
        var i: usize = 0;
        while (true) {
            const n = @min(raw.len - i, r.intRangeAtMost(usize, 1, 65535));
            const last = i + n == raw.len;
            try aw.writer.writeByte(@intFromBool(last));
            try aw.writer.writeInt(u16, cast(u16, n), .little);
            try aw.writer.writeInt(u16, ~cast(u16, n), .little);
            try aw.writer.writeAll(raw[i..][0..n]);
            i += n;
            if (last) break;
        }
        try aw.writer.writeInt(u32, std.hash.Adler32.hash(raw), .big);
    } else {
        var window: [flate.max_window_len]u8 = undefined;
        const levels = [_]flate.Compress.Options{ .level_1, .level_4, .level_6, .level_9 };
        var c = try flate.Compress.init(&aw.writer, &window, .zlib, levels[r.uintLessThan(usize, levels.len)]);
        try c.writer.writeAll(raw);
        try c.finish();
    }
    return aw.toOwnedSlice();
}

fn makePng(r: std.Random, p: Png) ![]u8 {
    var f: std.ArrayList(u8) = .empty;
    errdefer f.deinit(gpa);
    try f.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], p.w, .big);
    std.mem.writeInt(u32, ihdr[4..8], p.h, .big);
    ihdr[8] = p.depth;
    ihdr[9] = p.colour;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = @intFromBool(p.interlaced);
    try chunk(&f, "IHDR", &ihdr);
    if (p.extras) try chunk(&f, "gAMA", &.{ 0, 1, 0x86, 0xa0 });
    if (0 < p.palette) {
        const pal = try gpa.alloc(u8, @as(usize, p.palette) * 3);
        defer gpa.free(pal);
        r.bytes(pal);
        try chunk(&f, "PLTE", pal);
    }
    if (p.extras) try chunk(&f, "tEXt", "Comment\x00made by image_test.zig");
    if (p.trns) |t| try chunk(&f, "tRNS", t);
    const raw = try rawImage(r, p, if (p.trns) |t| (if (p.depth == 8 and p.colour != 3) narrow(t) else t) else null);
    defer gpa.free(raw);
    const z = try zlib(r, raw, p.stored);
    defer gpa.free(z);
    // One IDAT or several.
    var i: usize = 0;
    while (i < z.len) {
        const n = if (r.boolean()) z.len - i else @min(z.len - i, r.intRangeAtMost(usize, 1, 64));
        try chunk(&f, "IDAT", z[i..][0..n]);
        i += n;
    }
    try chunk(&f, "IEND", "");
    return f.toOwnedSlice(gpa);
}

/// A 16-bit-per-sample tRNS colour as 8-bit samples (the low bytes).
fn narrow(t: []const u8) []const u8 {
    const S = struct {
        threadlocal var buf: [3]u8 = undefined;
    };
    for (0..t.len / 2) |i| S.buf[i] = t[i * 2 + 1];
    return S.buf[0 .. t.len / 2];
}

fn randomPng(r: std.Random, trns_buf: *[256]u8) Png {
    const kinds = [_][2]u8{
        .{ 0, 1 }, .{ 0, 2 }, .{ 0, 4 }, .{ 0, 8 }, .{ 0, 16 }, .{ 2, 8 }, .{ 2, 16 }, .{ 3, 1 },
        .{ 3, 2 }, .{ 3, 4 }, .{ 3, 8 }, .{ 4, 8 }, .{ 4, 16 }, .{ 6, 8 }, .{ 6, 16 },
    };
    const k = kinds[r.uintLessThan(usize, kinds.len)];
    var p: Png = .{
        .colour = k[0],
        .depth = k[1],
        .w = r.intRangeAtMost(u32, 1, 70),
        .h = r.intRangeAtMost(u32, 1, 40),
        .interlaced = r.boolean(),
        .stored = r.uintLessThan(u8, 4) == 0,
        .extras = r.boolean(),
    };
    if (p.interlaced and p.w < 5) p.w += 5; // see "PNG: Adam7 of small images"
    if (p.colour == 3) p.palette = r.intRangeAtMost(u16, 1, @min(256, @as(u16, 1) << @intCast(p.depth)));
    if (r.boolean()) {
        r.bytes(trns_buf);
        switch (p.colour) {
            0 => {
                if (p.depth < 16) {
                    trns_buf[0] = 0;
                    trns_buf[1] &= cast(u8, (@as(u16, 1) << @intCast(p.depth)) - 1);
                }
                p.trns = trns_buf[0..2];
            },
            2 => p.trns = trns_buf[0..6],
            3 => p.trns = trns_buf[0..r.intRangeAtMost(usize, 1, p.palette)],
            else => {},
        }
    }
    return p;
}

test "PNG: every colour type, depth, filter, Adam7, PLTE and tRNS, as LoadPNG" {
    var prng: std.Random.DefaultPrng = .init(9);
    const r = prng.random();
    var trns: [256]u8 = undefined;
    for (0..2500) |_| {
        const p = randomPng(r, &trns);
        const f = try makePng(r, p);
        defer gpa.free(f);
        const rgb8_trns = p.colour == 2 and p.depth == 8 and p.trns != null;
        try std.testing.expectEqual(Outcome.loaded, try compare(.png, f, .{ .rgb_only = rgb8_trns }));
        if (rgb8_trns) try checkRgbTrns(f, p.trns.?);
    }
}

/// RGB 8-bit tRNS: transparent exactly where the colour is (LoadPNG
/// compared blue with the wrong byte).
fn checkRgbTrns(f: []const u8, t: []const u8) !void {
    var rep: common.Report = undefined;
    const img = try zigLoad(.png, f, &rep);
    defer gpa.free(img.pixels);
    var hits: usize = 0;
    for (0..img.pixels.len / 4) |i| {
        const px = img.pixels[i * 4 ..][0..4];
        const match = px[0] == t[1] and px[1] == t[3] and px[2] == t[5];
        try std.testing.expectEqual(@as(u8, if (match) 0 else 255), px[3]);
        hits += @intFromBool(match);
    }
}

test "PNG: damaged files, as LoadPNG" {
    var prng: std.Random.DefaultPrng = .init(10);
    const r = prng.random();
    var trns: [256]u8 = undefined;
    var t: Tally = .{};
    for (0..4000) |_| {
        var p = randomPng(r, &trns);
        if (p.colour == 2 and p.depth == 8) p.trns = null;
        const f = try makePng(r, p);
        defer gpa.free(f);
        // Only inside chunk data (a broken chunk length could send LoadPNG
        // backwards or round in circles), or cut short anywhere.
        var d = f;
        if (r.uintLessThan(u8, 4) == 0) {
            d = f[0..r.uintLessThan(usize, f.len)];
        } else {
            for (0..1 + r.uintLessThan(usize, 3)) |_| {
                const at = 33 + r.uintLessThan(usize, f.len - 33 - 12);
                if (!insideChunkData(f, at)) continue;
                f[at] ^= @as(u8, 1) << r.int(u3);
            }
        }
        t.add(try compare(.png, d, .{}));
    }
    std.debug.print("PNG damaged: {d} loaded, {d} no image\n", .{ t.loaded, t.no_image });
    try std.testing.expect(0 < t.loaded and 0 < t.no_image);
}

/// `at` is in the data or CRC of a chunk other than IHDR.
fn insideChunkData(f: []const u8, at: usize) bool {
    var pos: usize = 8;
    while (pos + 8 <= f.len) {
        const len = std.mem.readInt(u32, f[pos..][0..4], .big);
        if (pos + 8 <= at and at < pos + 12 + len) return !std.mem.eql(u8, f[pos + 4 ..][0..4], "IHDR");
        pos += 12 + len;
    }
    return false;
}

test "PNG: header refusals, as LoadPNG" {
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    var trns: [256]u8 = undefined;
    for (0..2000) |i| {
        const p = randomPng(r, &trns);
        const f = try makePng(r, p);
        defer gpa.free(f);
        // IHDR fields: depth, colour type, compression, filter, interlace;
        // or a size of 0; or the signature.
        switch (i % 4) {
            0 => f[24 + r.uintLessThan(usize, 5)] = r.uintLessThan(u8, 18),
            1 => @memset(f[16 + 4 * r.uintLessThan(usize, 2) ..][0..4], 0),
            2 => f[r.uintLessThan(usize, 8)] ^= 0x20,
            else => f[12 + r.uintLessThan(usize, 4)] ^= 0x20, // IHDR's type
        }
        if (1 << 22 < std.mem.readInt(u32, f[16..20], .big) * @as(u64, std.mem.readInt(u32, f[20..24], .big))) continue;
        _ = try compare(.png, f, .{});
    }
}

test "PNG: a header that claims another size" {
    var prng: std.Random.DefaultPrng = .init(12);
    const r = prng.random();
    for (0..60) |i| {
        const p: Png = .{ .colour = 6, .depth = 8, .w = 1 + @as(u32, @intCast(i)), .h = 5, .stored = i % 2 == 0 };
        const f = try makePng(r, p);
        defer gpa.free(f);
        // no more memory than that much data could fill
        const room = try gpa.alloc(u8, f.len * 1100);
        defer gpa.free(room);
        for ([_]u32{ 5, 4, 6, 0x1FFFFFFF / p.w }) |h| {
            std.mem.writeInt(u32, f[20..24], h, .big);
            var scratch: std.heap.FixedBufferAllocator = .init(room);
            var rep: common.Report = .{ .name = "height.png" };
            const got = @import("png.zig").load(gpa, scratch.allocator(), f, &rep);
            if (h == 5) {
                // one row, so that what is missing is only pixels
                const row = try makePng(r, .{ .colour = 6, .depth = 8, .w = p.w, .h = 1 });
                defer gpa.free(row);
                std.mem.writeInt(u32, row[16..20], p.w + 1, .big);
                try std.testing.expectError(error.Failed, @import("png.zig").load(gpa, scratch.allocator(), row, &rep));
            }
            if (h == 5) gpa.free((try got).pixels) else try std.testing.expectError(error.Failed, got);
        }
    }
}

test "PNG: what LoadPNG got wrong" {
    var prng: std.Random.DefaultPrng = .init(12);
    const r = prng.random();
    var rep: common.Report = undefined;
    // Zero-length chunks before the image data (LoadPNG's chunk walk read
    // their CRC as the next chunk).
    {
        var trns: [256]u8 = undefined;
        var p = randomPng(r, &trns);
        p.trns = null;
        p.extras = false;
        const f = try makePng(r, p);
        defer gpa.free(f);
        var g: std.ArrayList(u8) = .empty;
        defer g.deinit(gpa);
        try g.appendSlice(gpa, f[0..33]);
        try chunk(&g, "sRGB", "");
        try chunk(&g, "tEXt", "");
        try g.appendSlice(gpa, f[33..]);
        const want = try zigLoad(.png, f, &rep);
        defer gpa.free(want.pixels);
        const got = try zigLoad(.png, g.items, &rep);
        defer gpa.free(got.pixels);
        try std.testing.expectEqualSlices(u8, want.pixels, got.pixels);
    }
    // Files that took LoadPNG out of bounds: refused.
    {
        const p: Png = .{ .colour = 3, .depth = 8, .w = 4, .h = 4, .palette = 300 };
        const f = try makePng(r, p);
        defer gpa.free(f);
        try std.testing.expectError(error.Failed, zigLoad(.png, f, &rep));
    }
    {
        // 65536 x 65536: width * height * 4 wrapped to 0 in LoadPNG.
        const f = try makePng(r, .{ .colour = 0, .depth = 8, .w = 1, .h = 1 });
        defer gpa.free(f);
        std.mem.writeInt(u32, f[16..20], 65536, .big);
        std.mem.writeInt(u32, f[20..24], 65536, .big);
        try std.testing.expectError(error.Failed, zigLoad(.png, f, &rep));
    }
    {
        // IDAT of 5 bytes; a chunk length of 0xFFFFFFF4.
        var g: std.ArrayList(u8) = .empty;
        defer g.deinit(gpa);
        const f = try makePng(r, .{ .colour = 0, .depth = 8, .w = 1, .h = 1 });
        defer gpa.free(f);
        try g.appendSlice(gpa, f[0..33]);
        try chunk(&g, "IDAT", "\x78\x01\x01\x00\x00");
        try chunk(&g, "IEND", "");
        try std.testing.expectError(error.Failed, zigLoad(.png, g.items, &rep));
        std.mem.writeInt(u32, f[33..37], 0xFFFFFFF4, .big);
        try std.testing.expectError(error.Failed, zigLoad(.png, f, &rep));
        std.mem.writeInt(u32, f[33..37], 0x7FFFFFFC, .big);
        try std.testing.expectError(error.Failed, zigLoad(.png, f, &rep));
    }
}

/// A PNG of `px` (w x h samples of `bits` bits, packed in u32s), filter 0.
fn packPng(r: std.Random, w: u32, h: u32, colour: u8, bits: u6, px: []const u32, interlaced: bool, pal: *const [48]u8) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    const passes: []const [4]u32 = if (interlaced)
        &.{ .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 }, .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 } }
    else
        &.{.{ 0, 0, 1, 1 }};
    for (passes) |ps| {
        var y = ps[1];
        while (y < h) : (y += ps[3]) {
            if (w <= ps[0]) break;
            try raw.append(gpa, 0);
            var acc: u64 = 0;
            var n: u32 = 0;
            var x = ps[0];
            while (x < w) : (x += ps[2]) {
                acc = acc << bits | px[y * w + x];
                n += bits;
                while (8 <= n) : (n -= 8) try raw.append(gpa, @truncate(acc >> @intCast(n - 8)));
            }
            if (0 < n) try raw.append(gpa, @truncate(acc << @intCast(8 - n)));
        }
    }
    const z = try zlib(r, raw.items, r.boolean());
    defer gpa.free(z);
    var f: std.ArrayList(u8) = .empty;
    errdefer f.deinit(gpa);
    try f.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var ihdr = [13]u8{ 0, 0, 0, 0, 0, 0, 0, 0, if (bits == 32) 8 else bits, colour, 0, 0, @intFromBool(interlaced) };
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    try chunk(&f, "IHDR", &ihdr);
    if (colour == 3) try chunk(&f, "PLTE", pal);
    try chunk(&f, "IDAT", z);
    try chunk(&f, "IEND", "");
    return f.toOwnedSlice(gpa);
}

test "PNG: Adam7 decodes as the plain image, small ones too" {
    // LoadPNG decoded Adam7 images under 5 pixels wide from the wrong place
    // (a pass with no columns still took a filter byte a row); from 5 up,
    // it is the reference.
    var prng: std.Random.DefaultPrng = .init(13);
    const r = prng.random();
    var rep: common.Report = undefined;
    const kinds = [_]struct { u8, u6 }{ .{ 0, 8 }, .{ 3, 4 }, .{ 0, 1 }, .{ 6, 32 } };
    for (kinds) |k| for (1..12) |w| for (1..12) |h| {
        const px = try gpa.alloc(u32, w * h);
        defer gpa.free(px);
        for (px) |*v| v.* = r.int(u32) >> @intCast(32 - @as(u6, k[1]));
        var pal: [48]u8 = undefined;
        r.bytes(&pal);
        const plain = try packPng(r, cast(u32, w), cast(u32, h), k[0], k[1], px, false, &pal);
        defer gpa.free(plain);
        const adam7 = try packPng(r, cast(u32, w), cast(u32, h), k[0], k[1], px, true, &pal);
        defer gpa.free(adam7);
        const a = try zigLoad(.png, plain, &rep);
        defer gpa.free(a.pixels);
        const b = try zigLoad(.png, adam7, &rep);
        defer gpa.free(b.pixels);
        try std.testing.expectEqualSlices(u8, a.pixels, b.pixels);
        try std.testing.expectEqual(Outcome.loaded, try compare(.png, plain, .{}));
        if (5 <= w) try std.testing.expectEqual(Outcome.loaded, try compare(.png, adam7, .{}));
    };
}

test "PNG: an empty PLTE or tRNS, as LoadPNG" {
    var prng: std.Random.DefaultPrng = .init(14);
    const r = prng.random();
    for ([_]u8{ 0, 2, 3 }) |colour| {
        const p: Png = .{ .colour = colour, .depth = 8, .w = 3, .h = 3, .palette = if (colour == 3) 4 else 0 };
        const f = try makePng(r, p);
        defer gpa.free(f);
        var g: std.ArrayList(u8) = .empty;
        defer g.deinit(gpa);
        try g.appendSlice(gpa, f[0..33]);
        if (colour == 3) {
            try chunk(&g, "PLTE", "");
            try std.testing.expectEqual(Outcome.no_image, try compare(.png, (try appendRest(&g, f)).items, .{}));
            g.clearRetainingCapacity();
            try g.appendSlice(gpa, f[0..33]);
            try chunk(&g, "PLTE", "\x01\x02\x03");
        }
        try chunk(&g, "tRNS", "");
        try std.testing.expectEqual(Outcome.no_image, try compare(.png, (try appendRest(&g, f)).items, .{}));
    }
}

/// `f` after its IHDR (and PLTE), appended to `g`.
fn appendRest(g: *std.ArrayList(u8), f: []const u8) !*std.ArrayList(u8) {
    var pos: usize = 33;
    if (std.mem.eql(u8, f[pos + 4 ..][0..4], "PLTE")) pos += 12 + std.mem.readInt(u32, f[pos..][0..4], .big);
    try g.appendSlice(gpa, f[pos..]);
    return g;
}

// ---- the game's images ------------------------------------------------------

test "corpus (IMAGE_CORPUS=dir of pk3s)" {
    const dir_path = std.c.getenv("IMAGE_CORPUS") orelse return error.SkipZigTest;
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, std.mem.span(dir_path), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    // Per format: files, loaded, nanoseconds C, nanoseconds Zig.
    var stats: [4][4]u64 = @splat(@splat(0));
    var tga_kinds: [256]u32 = @splat(0); // by type | top-down << 7
    var png_kinds: [256]u32 = @splat(0); // by colour type | interlaced << 7
    var path: [4096]u8 = undefined;
    while (try it.next(io)) |e| {
        if (!std.ascii.endsWithIgnoreCase(e.name, ".pk3")) continue;
        const p = try std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ dir_path, e.name }, 0);
        const arc = pk3.open(p) orelse return error.BadPk3;
        defer pk3.close(arc);
        for (arc.entries, 0..) |entry, i| {
            const format: Format = for ([_]struct { []const u8, Format }{
                .{ ".tga", .tga }, .{ ".png", .png }, .{ ".bmp", .bmp }, .{ ".pcx", .pcx },
            }) |x| {
                if (std.ascii.endsWithIgnoreCase(entry.name, x[0])) break x[1];
            } else continue;
            const data = try gpa.alloc(u8, entry.uncompressed);
            defer gpa.free(data);
            const file = try pk3.openFile(arc, i);
            defer pk3.closeFile(file);
            var got: usize = 0;
            while (got < data.len) {
                const n = try file.read(data[got..]);
                if (n == 0) break;
                got += n;
            }
            if (got != data.len or data.len == 0) continue;
            const s = &stats[cast(usize, @backingInt(format))];
            s[0] += 1;
            if (format == .tga) tga_kinds[data[2] & 0x7f | (data[17] & 0x20) << 2] += 1;
            if (format == .png and 28 < data.len) png_kinds[data[25] & 0x7f | (data[28] & 1) << 7] += 1;
            const opt: Options = .{ .rgb_only = format == .png and 25 < data.len and data[25] == 2 and data[24] == 8 };
            const outcome = compare(format, data, opt) catch |err| {
                std.debug.print("{s}: {s}\n", .{ e.name, entry.name });
                return err;
            };
            s[1] += @intFromBool(outcome == .loaded);
            // Timing, each side alone, the C without the test's slack.
            ref_set_slack(0);
            defer ref_set_slack(1 << 25);
            var t0 = std.Io.Timestamp.now(io, .awake);
            {
                var pic: ?[*]u8 = null;
                var w: c_int = 0;
                var h: c_int = 0;
                var msg: [*:0]const u8 = "";
                var levels: c_int = 0;
                _ = ref_load(@backingInt(format), "x", data.ptr, cast(c_int, data.len), &pic, &w, &h, &msg, &levels);
                ref_free(pic);
            }
            var t1 = std.Io.Timestamp.now(io, .awake);
            s[2] += cast(u64, t0.durationTo(t1).nanoseconds);
            t0 = t1;
            {
                var rep: common.Report = .{ .name = "x" };
                if (root.load(format, std.heap.c_allocator, std.heap.c_allocator, data, &rep)) |img| std.heap.c_allocator.free(img.pixels) else |_| {}
            }
            t1 = std.Io.Timestamp.now(io, .awake);
            s[3] += cast(u64, t0.durationTo(t1).nanoseconds);
        }
    }
    for (stats, 0..) |s, f| if (0 < s[0]) std.debug.print("{t}: {d} files, {d} loaded, C {d} ms, Zig {d} ms\n", .{
        @as(Format, @fromBackingInt(cast(c_int, f))), s[0], s[1], s[2] / 1_000_000, s[3] / 1_000_000,
    });
    for (tga_kinds, 0..) |n, k| if (0 < n) std.debug.print("  TGA type {d}{s}: {d}\n", .{ k & 0x7f, if (k & 0x80 != 0) " top-down" else "", n });
    for (png_kinds, 0..) |n, k| if (0 < n) std.debug.print("  PNG colour type {d}{s}: {d}\n", .{ k & 0x7f, if (k & 0x80 != 0) " Adam7" else "", n });
}
