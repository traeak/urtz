//! The renderer's images: finding and loading them, resizing, mipmaps, the
//! brightness tables, and the images the renderer makes itself.  Replaces
//! code/renderer/tr_image.c, which stays in the tree as the reference of
//! image_test.zig (test/r_image_ref.c).
//!
//! With r_exactTextures 0 the same files give the same pixels, sent in the same
//! order, with the same messages; otherwise a picture whose sides aren't powers
//! of two isn't resized to such any more.  Where tr_image.c could be sent out of bounds or had no defined
//! result, this is defined instead:
//!   * a picture over the size limit and so narrow that halving it would
//!     leave no width or height (16384x1) was halved forever; it stays a
//!     pixel wide;
//!   * R_FogFactor of a NaN distance, which indexed the fog table with
//!     whatever the conversion gave, is 0, and of an infinite one 1;
//!   * an r_intensity too large for an int made the texture black (on x86);
//!     it makes it as bright as it gets;
//!   * R_DeleteTextures also empties the table of names, which pointed to
//!     images that were gone until R_InitImages cleared it.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const relief = @import("relief.zig");

const Pixel = [4]u8;

extern fn pow(x: f64, y: f64) f64; // libm's, as the C used: tables to the last bit

// src/image
extern fn IMG_Load(format: Format, name: [*:0]const u8, data: [*c]const u8, len: c_int, malloc: ?*const fn (c_int) callconv(.c) ?*anyopaque, free: ?*const fn (?*anyopaque) callconv(.c) void, pic: *?[*]u8, width: *c_int, height: *c_int, msg: *[*:0]const u8) c_int;
extern fn JPG_Info(data: [*c]const u8, len: c_int, width: *c_int, height: *c_int) ?[*:0]const u8;
extern fn JPG_Decode(data: [*c]const u8, len: c_int, out: [*]u8) ?[*:0]const u8;
extern fn JPG_Encode(out: [*]u8, out_size: c_int, quality: c_int, width: c_int, height: c_int, rgba: [*]const u8) c_int;

var intensity_table: [256]u8 = @splat(0);
var gamma_table: [256]u8 = @splat(0);

var filter_min: c_int = c.GL_LINEAR_MIPMAP_NEAREST;
var filter_max: c_int = c.GL_LINEAR;

/// the images by a hash of their names
var by_name: [1024]?*c.image_t = @splat(null);

fn hashOf(name: [*:0]const u8) usize {
    var hash: i64 = 0;
    for (std.mem.span(name), 0..) |ch, i| {
        if (ch == '.') break; // without the extension
        const letter: i8 = @bitCast(if (ch == '\\') '/' else std.ascii.toLower(ch));
        hash +%= @as(i64, letter) *% cast(i64, i + 119);
    }
    return @as(u10, @truncate(@as(u64, @bitCast(hash))));
}

/// A float as an int; what doesn't fit is the nearest that does, NaN is 0.
fn toInt(x: f64) c_int {
    return std.math.lossyCast(c_int, x);
}

// ---- the list of images ----------------------------------------------------

fn images() []const [*c]c.image_t {
    return c.tr.images[0..cast(usize, c.tr.numImages)];
}

export fn R_TextureMode(string: [*:0]const u8) void {
    const Mode = struct { [*:0]const u8, c_int, c_int };
    const modes = [_]Mode{
        .{ "GL_NEAREST", c.GL_NEAREST, c.GL_NEAREST },
        .{ "GL_LINEAR", c.GL_LINEAR, c.GL_LINEAR },
        .{ "GL_NEAREST_MIPMAP_NEAREST", c.GL_NEAREST_MIPMAP_NEAREST, c.GL_NEAREST },
        .{ "GL_LINEAR_MIPMAP_NEAREST", c.GL_LINEAR_MIPMAP_NEAREST, c.GL_LINEAR },
        .{ "GL_NEAREST_MIPMAP_LINEAR", c.GL_NEAREST_MIPMAP_LINEAR, c.GL_NEAREST },
        .{ "GL_LINEAR_MIPMAP_LINEAR", c.GL_LINEAR_MIPMAP_LINEAR, c.GL_LINEAR },
    };
    var i: usize = 0;
    while (i < modes.len and c.Q_stricmp(modes[i][0], string) != 0) i += 1;

    // trilinear is not for a voodoo, whose driver can't
    if (i == 5 and c.glConfig.hardwareType == c.GLHW_3DFX_2D3D) {
        c.ri.Printf.?(c.PRINT_ALL, "Refusing to set trilinear on a voodoo.\n");
        i = 3;
    }
    if (i == modes.len) {
        c.ri.Printf.?(c.PRINT_ALL, "bad filter name\n");
        return;
    }
    filter_min = modes[i][1];
    filter_max = modes[i][2];

    for (images()) |image| {
        if (image.*.mipmap != 0) c.rhi.ImageSetFilter.?(image, filter_min, filter_max);
    }
}

/// Texels of the images drawn this frame
export fn R_SumOfUsedImages() c_int {
    var total: c_int = 0;
    for (images()) |image| {
        if (image.*.frameUsed == c.tr.frameCount) total +%= image.*.uploadWidth *% image.*.uploadHeight;
    }
    return total;
}

export fn R_ImageList_f() void {
    const print = c.ri.Printf.?;
    print(c.PRINT_ALL, "\n      -w-- -h-- -mm- -TMU- -if-- wrap --name-------\n");
    var texels: c_int = 0;
    for (images(), 0..) |image, i| {
        const m = image.*;
        texels +%= m.uploadWidth *% m.uploadHeight;
        print(c.PRINT_ALL, "%4i: %4i %4i  %s   %d   ", cast(c_int, i), m.uploadWidth, m.uploadHeight, @as([*:0]const u8, if (m.mipmap != 0) "yes" else "no "), m.TMU);
        print(c.PRINT_ALL, @as([*:0]const u8, switch (m.internalFormat) {
            1 => "I    ",
            2 => "IA   ",
            3 => "RGB  ",
            4 => "RGBA ",
            c.GL_RGBA8 => "RGBA8",
            c.GL_RGB8 => "RGB8",
            c.GL_RGB4_S3TC => "S3TC ",
            c.GL_RGBA4 => "RGBA4",
            c.GL_RGB5 => "RGB5 ",
            else => "???? ",
        }));
        switch (m.wrapClampMode) {
            c.GL_REPEAT => print(c.PRINT_ALL, "rept "),
            c.GL_CLAMP => print(c.PRINT_ALL, "clmp "),
            else => print(c.PRINT_ALL, "%4i ", m.wrapClampMode),
        }
        print(c.PRINT_ALL, " %s\n", @as([*c]const u8, &image.*.imgName));
    }
    print(c.PRINT_ALL, " ---------\n");
    print(c.PRINT_ALL, " %i total texels (not including mipmaps)\n", texels);
    print(c.PRINT_ALL, " %i total images\n\n", c.tr.numImages);
}

// ---- pixels ----------------------------------------------------------------

/// To another size; only filtered properly down to half the original.  Each
/// pixel is the average of four, a quarter in from the edges of its source.
fn resample(in: [*]const Pixel, in_width: usize, in_height: usize, out: [*]Pixel, out_width: usize, out_height: usize) void {
    const max_width = 2048;
    if (max_width < out_width) {
        c.ri.Error.?(c.ERR_DROP, "ResampleTexture: max width");
        unreachable;
    }
    var left: [max_width]u32 = undefined;
    var right: [max_width]u32 = undefined;
    const step: u32 = cast(u32, in_width * 0x10000 / out_width);
    for (left[0..out_width], right[0..out_width], 0..) |*l, *r, i| {
        const at = cast(u32, i) *% step;
        l.* = ((step >> 2) +% at) >> 16;
        r.* = (3 * (step >> 2) +% at) >> 16;
    }
    for (0..out_height) |y| {
        const row1 = in + in_width * sourceRow(y, 0.25, in_height, out_height);
        const row2 = in + in_width * sourceRow(y, 0.75, in_height, out_height);
        for (out[y * out_width ..][0..out_width], left[0..out_width], right[0..out_width]) |*o, l, r| {
            for (0..4) |k| o[k] = cast(u8, (@as(u32, row1[l][k]) + row1[r][k] + row2[l][k] + row2[r][k]) >> 2);
        }
    }
}

fn sourceRow(y: usize, offset: f64, in_height: usize, out_height: usize) usize {
    return cast(usize, (cast(f64, y) + offset) * cast(f64, in_height) / cast(f64, out_height));
}

/// Brightens a texture by r_intensity, and by r_gamma if the card has no
/// gamma ramps; `only_gamma` for what is drawn without mipmaps (2D).
fn lightScale(pixels: []Pixel, only_gamma: bool) void {
    const ramps = c.glConfig.deviceSupportsGamma != 0;
    if (only_gamma and ramps) return;
    for (pixels) |*p| {
        for (p[0..3]) |*v| {
            const x = if (only_gamma) v.* else intensity_table[v.*];
            v.* = if (ramps) x else gamma_table[x];
        }
    }
}

/// Halves a texture in place with a 4x4 filter (r_simpleMipMaps 0).  One
/// that is a single pixel wide or high keeps its first pixels.
fn mipMapFiltered(in: [*]Pixel, width: usize, height: usize) void {
    const out_width = width >> 1;
    const out_height = height >> 1;
    const size = out_width * out_height;
    const temp: [*]Pixel = @ptrCast(c.ri.Hunk_AllocateTempMemory.?(cast(c_int, size * 4)).?);
    const weights = [4]u32{ 1, 2, 2, 1 };
    for (0..out_height) |y| {
        for (0..out_width) |x| {
            var total: [4]u32 = @splat(0);
            for (weights, 0..) |wy, dy| {
                const row = in + ((2 * y + dy -% 1) & (height - 1)) * width;
                for (weights, 0..) |wx, dx| {
                    const p = row[(2 * x + dx -% 1) & (width - 1)];
                    for (&total, p) |*t, v| t.* += wy * wx * v;
                }
            }
            for (&temp[y * out_width + x], total) |*o, t| o.* = cast(u8, t / 36);
        }
    }
    @memcpy(in[0..size], temp[0..size]);
    c.ri.Hunk_FreeTempMemory.?(temp);
}

/// Halves a texture in place
fn mipMap(in: [*]Pixel, width: usize, height: usize) void {
    if (!std.math.isPowerOfTwo(width) or !std.math.isPowerOfTwo(height)) return mipMapAny(in, width, height);
    if (c.r_simpleMipMaps.*.integer == 0) return mipMapFiltered(in, width, height);
    if (width == 1 and height == 1) return;

    const w = width >> 1;
    const h = height >> 1;
    if (w == 0 or h == 0) {
        for (0..w + h) |i| {
            const a = in[2 * i];
            const b = in[2 * i + 1];
            for (&in[i], a, b) |*o, p, q| o.* = cast(u8, (@as(u32, p) + q) >> 1);
        }
        return;
    }
    for (0..h) |y| {
        const row1 = in + 2 * y * width;
        const row2 = row1 + width;
        for (0..w) |x| {
            const p: [4]Pixel = .{ row1[2 * x], row1[2 * x + 1], row2[2 * x], row2[2 * x + 1] };
            for (&in[y * w + x], 0..) |*o, k| o.* = cast(u8, (@as(u32, p[0][k]) + p[1][k] + p[2][k] + p[3][k]) >> 2);
        }
    }
}

/// The pixels of a side that is `size` long that go into one of half the
/// length, and how much of each.  One of odd length has two and a half or so
/// for each (Guthe and Heckbert's way), so that nothing is lost at its end;
/// `smooth` takes one more on both sides, as mipMapFiltered does.
const Taps = struct {
    first: usize,
    weights: [5]f32 = @splat(0),
    n: usize,

    fn of(size: usize, i: usize, smooth: bool) Taps {
        const half = size >> 1;
        var box: [3]f32 = .{ 1, 0, 0 };
        if (size % 2 == 0) {
            box = .{ 0.5, 0.5, 0 };
        } else if (1 < size) {
            const all = cast(f32, size);
            box = .{ cast(f32, half - i) / all, cast(f32, half) / all, cast(f32, i + 1) / all };
        }
        var t: Taps = .{ .first = 2 * i, .n = if (size % 2 == 0) 2 else @min(size, 3) };
        if (!smooth) {
            t.weights[0..3].* = box;
            return t;
        }
        for (box, 0..) |w, k| for (t.weights[k..][0..3]) |*o| {
            o.* += w / 3;
        };
        t.first += size - 1; // (the pixel before; they wrap around)
        t.n += 2;
        return t;
    }
};

/// Halves a texture of any size in place
fn mipMapAny(in: [*]Pixel, width: usize, height: usize) void {
    const w = @max(width >> 1, 1);
    const h = @max(height >> 1, 1);
    const smooth = c.r_simpleMipMaps.*.integer == 0;
    const temp: [*]Pixel = @ptrCast(c.ri.Hunk_AllocateTempMemory.?(cast(c_int, w * h * 4)).?);
    for (0..h) |y| {
        const down = Taps.of(height, y, smooth);
        for (temp[y * w ..][0..w], 0..) |*o, x| {
            const across = Taps.of(width, x, smooth);
            var sum: @Vector(4, f32) = @splat(0.5);
            for (down.weights[0..down.n], down.first..) |wy, sy| {
                const row = in + (sy % height) * width;
                for (across.weights[0..across.n], across.first..) |wx, sx| {
                    const p: @Vector(4, u8) = row[sx % width];
                    sum += @as(@Vector(4, f32), @floatFromInt(p)) * @as(@Vector(4, f32), @splat(wx * wy));
                }
            }
            const top: @Vector(4, f32) = @splat(255);
            o.* = @as(@Vector(4, u8), @intFromFloat(@min(sum, top)));
        }
    }
    @memcpy(in[0 .. w * h], temp[0 .. w * h]);
    c.ri.Hunk_FreeTempMemory.?(temp);
}

/// r_colorMipLevels: tints each mip level
fn blendOver(pixels: []Pixel, blend: Pixel) void {
    const inverse: u32 = 255 - @as(u32, blend[3]);
    for (pixels) |*p| {
        for (p[0..3], blend[0..3]) |*v, b| v.* = cast(u8, (v.* * inverse + @as(u32, b) * blend[3]) >> 9);
    }
}

const mip_colors = [16]Pixel{
    .{ 0, 0, 0, 0 },
    .{ 255, 0, 0, 128 },
    .{ 0, 255, 0, 128 },
    .{ 0, 0, 255, 128 },
    .{ 255, 0, 0, 128 },
    .{ 0, 255, 0, 128 },
    .{ 0, 0, 255, 128 },
    .{ 255, 0, 0, 128 },
    .{ 0, 255, 0, 128 },
    .{ 0, 0, 255, 128 },
    .{ 255, 0, 0, 128 },
    .{ 0, 255, 0, 128 },
    .{ 0, 0, 255, 128 },
    .{ 255, 0, 0, 128 },
    .{ 0, 255, 0, 128 },
    .{ 0, 0, 255, 128 },
};

// ---- creating images -------------------------------------------------------

/// The smallest power of two that holds `size`, or with r_roundImagesDown
/// the largest that fits in it.
fn powerOfTwo(size: usize) usize {
    var n: usize = 1;
    while (n < size) n <<= 1;
    return if (c.r_roundImagesDown.*.integer != 0 and size < n) n >> 1 else n;
}

fn internalFormat(pixels: []const Pixel) c_int {
    const bits = c.r_texturebits.*.integer;
    for (pixels) |p| {
        if (p[3] != 255) return if (bits == 16) c.GL_RGBA4 else if (bits == 32) c.GL_RGBA8 else 4;
    }
    if (c.glConfig.textureCompression == c.TC_S3TC) return c.GL_RGB4_S3TC;
    return if (bits == 16) c.GL_RGB5 else if (bits == 32) c.GL_RGB8 else 3;
}

/// Sends `pic` to the card with its mip levels, in its own size, or with
/// r_exactTextures 0 resized to powers of two, which the cards of 1999 needed.
/// A picture that is only made smaller is made smaller in place.
fn upload(image: *c.image_t, pic: [*]Pixel, lightmap: bool) void {
    const mipmap = image.mipmap != 0;
    var data = pic;
    var width: usize = cast(usize, image.width);
    var height: usize = cast(usize, image.height);
    const exact = c.r_exactTextures.*.integer != 0;
    var w = if (exact) width else powerOfTwo(width);
    var h = if (exact) height else powerOfTwo(height);

    var resampled: ?[*]Pixel = null;
    if (w != width or h != height) {
        resampled = @ptrCast(c.ri.Hunk_AllocateTempMemory.?(cast(c_int, w * h * 4)).?);
        resample(data, width, height, resampled.?, w, h);
        data = resampled.?;
        width = w;
        height = h;
    }

    if (image.allowPicmip != 0) {
        const shift: u5 = @truncate(@as(c_uint, @bitCast(c.r_picmip.*.integer)));
        w >>= shift;
        h >>= shift;
    }
    w = @max(w, 1);
    h = @max(h, 1);
    // both at once, so that there is no half mip to resample
    const limit: usize = cast(usize, c.glConfig.maxTextureSize);
    while (limit < w or limit < h) {
        w = @max(w >> 1, 1);
        h = @max(h >> 1, 1);
    }

    const scaled: [*]Pixel = @ptrCast(c.ri.Hunk_AllocateTempMemory.?(cast(c_int, w * h * 4)).?);
    image.internalFormat = if (lightmap) 3 else internalFormat(data[0 .. width * height]);
    image.uploadWidth = cast(c_int, w);
    image.uploadHeight = cast(c_int, h);

    if (w == width and h == height and !mipmap) {
        sendLevel(image, 0, w, h, data);
    } else {
        while (w < width or h < height) {
            mipMap(data, width, height);
            width = @max(width >> 1, 1);
            height = @max(height >> 1, 1);
        }
        @memcpy(scaled[0 .. width * height], data[0 .. width * height]);
        // (the numbers of a relief are no colours)
        if (!std.mem.endsWith(u8, std.mem.sliceTo(&image.imgName, 0), relief.ending)) lightScale(scaled[0 .. w * h], !mipmap);
        sendLevel(image, 0, w, h, scaled);

        var level: usize = 0;
        while (mipmap and (1 < w or 1 < h)) {
            mipMap(scaled, w, h);
            w = @max(w >> 1, 1);
            h = @max(h >> 1, 1);
            level += 1;
            if (c.r_colorMipLevels.*.integer != 0) blendOver(scaled[0 .. w * h], mip_colors[level]);
            sendLevel(image, level, w, h, scaled);
        }
    }

    const anisotropic = c.textureFilterAnisotropic != 0;
    if (mipmap) {
        const wanted = c.r_ext_max_anisotropy.*.integer;
        const aniso = if (wanted < 1) 1 else @min(wanted, c.maxAnisotropy);
        c.rhi.ImageFilter.?(image, filter_min, filter_max, if (anisotropic) aniso else 0);
    } else {
        c.rhi.ImageFilter.?(image, c.GL_LINEAR, c.GL_LINEAR, @intFromBool(anisotropic));
    }

    c.ri.Hunk_FreeTempMemory.?(scaled);
    if (resampled) |r| c.ri.Hunk_FreeTempMemory.?(r);
}

fn sendLevel(image: *c.image_t, level: usize, w: usize, h: usize, pixels: [*]const Pixel) void {
    c.rhi.ImageLevel.?(image, cast(c_int, level), image.internalFormat, cast(c_int, w), cast(c_int, h), @ptrCast(pixels));
}

/// The only way images are made.  `pic` is RGBA, and may be changed (upload).
export fn R_CreateImage(name: [*:0]const u8, pic: [*]const u8, width: c_int, height: c_int, mipmap: c.qboolean, allow_picmip: c.qboolean, wrap_clamp: c_int) ?*c.image_t {
    const len = std.mem.len(name);
    if (c.MAX_QPATH <= len) {
        c.ri.Error.?(c.ERR_DROP, "R_CreateImage: \"%s\" is too long\n", name);
        unreachable;
    }
    const lightmap = std.mem.startsWith(u8, name[0..len], "*lightmap");
    if (c.tr.numImages == c.MAX_DRAWIMAGES) {
        c.ri.Error.?(c.ERR_DROP, "R_CreateImage: MAX_DRAWIMAGES hit\n");
        unreachable;
    }

    const image: *c.image_t = @ptrCast(@alignCast(c.ri.Hunk_Alloc.?(@sizeOf(c.image_t), c.h_low).?));
    c.tr.images[cast(usize, c.tr.numImages)] = image;
    image.texnum = cast(c_uint, 1024 + c.tr.numImages);
    c.tr.numImages += 1;

    image.mipmap = mipmap;
    image.allowPicmip = allow_picmip;
    @memcpy(image.imgName[0 .. len + 1], name[0 .. len + 1]);
    image.width = width;
    image.height = height;
    image.wrapClampMode = wrap_clamp;
    image.TMU = @intFromBool(lightmap); // lightmaps are the second texture

    upload(image, @ptrCast(@constCast(pic)), lightmap);
    c.rhi.ImageWrap.?(image, wrap_clamp);

    const slot = &by_name[hashOf(name)];
    image.next = slot.*;
    slot.* = image;
    return image;
}

// ---- image files -----------------------------------------------------------

/// The order is that of IMG_Load's formats
const Format = enum(c_int) { tga, bmp, pcx, png };

const Picture = struct { pixels: [*]u8, width: c_int, height: c_int };

/// What to try, in this order, for a name whose own file isn't there
const loaders = [_]struct { ext: [*:0]const u8, load: *const fn ([*:0]const u8) ?Picture }{
    .{ .ext = "tga", .load = loaderOf(.tga) },
    .{ .ext = "jpg", .load = loadJpeg },
    .{ .ext = "jpeg", .load = loadJpeg },
    .{ .ext = "png", .load = loaderOf(.png) },
    .{ .ext = "pcx", .load = loaderOf(.pcx) },
    .{ .ext = "bmp", .load = loaderOf(.bmp) },
};

fn loaderOf(comptime format: Format) *const fn ([*:0]const u8) ?Picture {
    return &struct {
        fn load(name: [*:0]const u8) ?Picture {
            return loadFile(format, name);
        }
    }.load;
}

/// A damaged TGA or BMP drops to the menu; a PCX or PNG is no image, and the
/// next format is tried.
fn loadFile(format: Format, name: [*:0]const u8) ?Picture {
    var buffer: ?*anyopaque = null;
    const len = c.ri.FS_ReadFile.?(name, &buffer);
    const file = buffer orelse return null;

    var pic: ?[*]u8 = null;
    var width: c_int = 0;
    var height: c_int = 0;
    var msg: [*:0]const u8 = "";
    const result = IMG_Load(format, name, @ptrCast(file), len, c.ri.Malloc, c.ri.Free, &pic, &width, &height, &msg);
    c.ri.FS_FreeFile.?(file);

    // src/image/common.zig's Failure
    switch (result) {
        -1 => {
            c.ri.Error.?(c.ERR_DROP, "%s", msg);
            unreachable;
        },
        -2 => c.ri.Printf.?(c.PRINT_ALL, "%s", msg),
        -3 => c.ri.Printf.?(c.PRINT_DEVELOPER, "%s", msg),
        else => {},
    }
    if (result < 0) return null;
    // and its Flags
    if (result & 1 != 0) c.ri.Printf.?(c.PRINT_WARNING, "WARNING: %s is truncated, its missing pixels read as zeros\n", name);
    if (result & 2 != 0) c.ri.Printf.?(c.PRINT_WARNING, "WARNING: '%s' TGA file header declares top-down image, ignoring\n", name);
    return .{ .pixels = pic orelse return null, .width = width, .height = height };
}

fn loadJpeg(name: [*:0]const u8) ?Picture {
    var buffer: ?*anyopaque = null;
    const len = c.ri.FS_ReadFile.?(name, &buffer);
    const file = buffer orelse return null;

    var width: c_int = 0;
    var height: c_int = 0;
    if (JPG_Info(@ptrCast(file), len, &width, &height)) |err| {
        c.ri.FS_FreeFile.?(file);
        c.ri.Error.?(c.ERR_DROP, "LoadJPG: %s: %s\n", name, err);
        unreachable;
    }
    const pixels = @as(c_uint, @bitCast(width)) *% @as(c_uint, @bitCast(height));
    if (0x1FFFFFFF < pixels) { // four bytes each have to fit an int
        c.ri.FS_FreeFile.?(file);
        c.ri.Error.?(c.ERR_DROP, "LoadJPG: %s has an invalid image size: %dx%d*4=%u\n", name, width, height, pixels *% 4);
        unreachable;
    }
    const out: [*]u8 = @ptrCast(c.ri.Malloc.?(cast(c_int, pixels * 4)).?);
    const failed = JPG_Decode(@ptrCast(file), len, out);
    c.ri.FS_FreeFile.?(file);
    if (failed) |err| {
        c.ri.Free.?(out);
        c.ri.Error.?(c.ERR_DROP, "LoadJPG: %s: %s\n", name, err);
        unreachable;
    }
    return .{ .pixels = out, .width = width, .height = height };
}

/// Loads `name`, or if there is no such file, one with the same name in
/// another format.
fn loadImage(name: [*:0]const u8) ?Picture {
    const full = std.mem.span(name);
    var local: [c.MAX_QPATH - 1:0]u8 = @splat(0);
    const len = @min(full.len, local.len);
    @memcpy(local[0..len], full[0..len]);
    var base: []const u8 = local[0..len];

    var missing = false;
    const ext = c.COM_GetExtension(&local);
    if (ext[0] != 0) {
        for (loaders) |l| {
            if (c.Q_stricmp(ext, l.ext) != 0) continue;
            if (l.load(&local)) |pic| return pic;
            missing = true;
            base = base[0 .. std.mem.findScalar(u8, base, '.') orelse base.len];
            break;
        }
    }

    for (loaders) |l| {
        var buf: [c.MAX_QPATH + 8]u8 = undefined;
        const other = std.fmt.bufPrintSentinel(&buf, "{s}.{s}", .{ base, l.ext }, 0) catch unreachable;
        const pic = l.load(other) orelse continue;
        if (missing) c.ri.Printf.?(c.PRINT_DEVELOPER, "WARNING: %s not present, using %s instead\n", name, other.ptr);
        return pic;
    }
    return null;
}

/// Finds or loads an image; null if there is none, not the default image.
export fn R_FindImageFile(name_in: ?[*:0]const u8, mipmap: c.qboolean, allow_picmip: c.qboolean, wrap_clamp: c_int) ?*c.image_t {
    const name = name_in orelse return null;

    var found = by_name[hashOf(name)];
    while (found) |image| : (found = image.next) {
        if (std.mem.orderZ(u8, name, @ptrCast(&image.imgName)) != .eq) continue;
        // the white image goes with anything
        if (std.mem.orderZ(u8, name, "*white") != .eq) {
            if (image.mipmap != mipmap) c.ri.Printf.?(c.PRINT_DEVELOPER, "WARNING: reused image %s with mixed mipmap parm\n", name);
            if (image.allowPicmip != allow_picmip) c.ri.Printf.?(c.PRINT_DEVELOPER, "WARNING: reused image %s with mixed allowPicmip parm\n", name);
            if (image.wrapClampMode != wrap_clamp) c.ri.Printf.?(c.PRINT_ALL, "WARNING: reused image %s with mixed glWrapClampMode parm\n", name);
        }
        return image;
    }

    const pic = loadImage(name) orelse return null;
    const image = R_CreateImage(name, pic.pixels, pic.width, pic.height, mipmap, allow_picmip, wrap_clamp);
    c.ri.Free.?(pic.pixels);
    return image;
}

/// For sun.zig: how bright each of `size` by `size` parts of an image is, 0 to
/// 1, and its brightest pixel; false if it isn't there or is smaller
export fn R_ImageBrightness(name: [*:0]const u8, size: c_int, out: [*]f32, peaks: [*]f32) bool {
    const pic = loadImage(name) orelse return false;
    defer c.ri.Free.?(pic.pixels);
    const n = cast(usize, size);
    const w = cast(usize, pic.width);
    const h = cast(usize, pic.height);
    if (w < n or h < n) return false;
    const pixels: [*]const Pixel = @ptrCast(pic.pixels);
    for (0..n) |y| for (0..n) |x| {
        const rows = [2]usize{ y * h / n, (y + 1) * h / n };
        const columns = [2]usize{ x * w / n, (x + 1) * w / n };
        var sum: f32 = 0;
        var peak: f32 = 0;
        for (rows[0]..rows[1]) |row| for (pixels[row * w ..][columns[0]..columns[1]]) |p| {
            const rgb = [3]f32{ cast(f32, p[0]), cast(f32, p[1]), cast(f32, p[2]) };
            const b = @max(rgb[0], rgb[1], rgb[2]) / 2 + (rgb[0] + rgb[1] + rgb[2]) / 6;
            sum += b;
            peak = @max(peak, b);
        };
        peaks[y * n + x] = peak / 255;
        out[y * n + x] = sum / cast(f32, (rows[1] - rows[0]) * (columns[1] - columns[0]) * 255);
    };
    return true;
}

// ---- writing JPEGs, of pictures bottom up, as they are read back -----------

export fn SaveJPG(filename: [*:0]const u8, quality: c_int, width: c_int, height: c_int, rgba: [*]const u8) void {
    const size = width * height * 4 + 1024; // the headers alone are about 600 bytes
    const out: [*]u8 = @ptrCast(c.ri.Hunk_AllocateTempMemory.?(size).?);
    const len = JPG_Encode(out, size, quality, width, height, rgba);
    if (len != 0) {
        c.ri.FS_WriteFile.?(filename, out, len);
    } else {
        c.ri.Printf.?(c.PRINT_WARNING, "SaveJPG: %s did not fit in %d bytes\n", filename, size);
    }
    c.ri.Hunk_FreeTempMemory.?(out);
}

/// Into `buffer` of width * height * 4 bytes; the length, 0 if it didn't fit
export fn SaveJPGToBuffer(buffer: [*]u8, quality: c_int, width: c_int, height: c_int, rgba: [*]const u8) c_int {
    return JPG_Encode(buffer, width * height * 4, quality, width, height, rgba);
}

// ---- the renderer's own images ---------------------------------------------

/// The light of a dynamic light: it falls off with the square of the distance
fn createDlightImage() void {
    const size = 16;
    var data: [size][size]Pixel = undefined;
    for (&data, 0..) |*row, y| {
        for (row, 0..) |*p, x| {
            const dx = size / 2 - 0.5 - cast(f32, x);
            const dy = size / 2 - 0.5 - cast(f32, y);
            const b: i32 = cast(i32, 4000 / (dx * dx + dy * dy));
            const v: u8 = if (b < 75) 0 else cast(u8, @min(b, 255));
            p.* = .{ v, v, v, 255 };
        }
    }
    c.tr.dlightImage = R_CreateImage("*dlight", @ptrCast(&data), size, size, c.qfalse, c.qfalse, c.GL_CLAMP);
}

export fn R_InitFogTable() void {
    for (&c.tr.fogTable, 0..) |*d, i| {
        d.* = cast(f32, pow(cast(f32, i) / (c.FOG_TABLE_SIZE - 1), 0.5));
    }
}

/// How dense fog is, 0 to 1: `s` is the distance, `t` the depth.  For the
/// texels of the fog image, and for the vertexes of transparent shaders.
export fn R_FogFactor(distance: f32, t: f32) f32 {
    var s: f32 = cast(f32, @as(f64, distance) - 1.0 / 512.0);
    if (!(0 <= s)) return 0; // NaN too
    if (t < 1.0 / 32.0) return 0;
    if (t < 31.0 / 32.0) s *= (t - 1.0 / 32.0) / (30.0 / 32.0);
    s *= 8; // leaves a lot of clamp range
    if (!(s <= 1)) s = 1;
    return c.tr.fogTable[cast(usize, s * (c.FOG_TABLE_SIZE - 1))];
}

fn createFogImage() void {
    const width = 256;
    const height = 32;
    const data: *[height][width]Pixel = @ptrCast(c.ri.Hunk_AllocateTempMemory.?(width * height * 4).?);
    for (data, 0..) |*row, y| {
        for (row, 0..) |*p, x| {
            const d = R_FogFactor((cast(f32, x) + 0.5) / width, (cast(f32, y) + 0.5) / height);
            p.* = .{ 255, 255, 255, cast(u8, 255 * d) };
        }
    }
    c.tr.fogImage = R_CreateImage("*fog", @ptrCast(data), width, height, c.qfalse, c.qfalse, c.GL_CLAMP);
    c.ri.Hunk_FreeTempMemory.?(data);
}

const default_size = 72;
const Default = [default_size][default_size]Pixel;

/// Red, white and blue bands in a box, so that the mapping can be seen
fn createDefaultImage() void {
    const bands = [3]Pixel{ .{ 255, 0, 0, 255 }, .{ 255, 255, 255, 255 }, .{ 0, 0, 255, 255 } };
    const line: Pixel = .{ 255, 100, 0, 255 };
    const half = default_size / 2;
    var data: Default = undefined;
    for (&data, 0..) |*row, y| {
        for (row, 0..) |*p, x| p.* = if (onLine(x, half) or onLine(y, half)) line else bands[y / 12 % 3];
    }
    c.tr.defaultImage = R_CreateImage("*default", @ptrCast(&data), default_size, default_size, c.qtrue, c.qfalse, c.GL_REPEAT);
}

fn onLine(i: usize, half: usize) bool {
    return i == 0 or i == half - 1 or i == half or i == default_size - 1;
}

fn createBuiltinImages() void {
    createDefaultImage();

    // white, instead of drawing without a texture
    var data: Default = @splat(@splat(@splat(255)));
    c.tr.whiteImage = R_CreateImage("*white", @ptrCast(&data), 8, 8, c.qfalse, c.qfalse, c.GL_REPEAT);

    // the part of full colour that overbright bits leave, for default lightmaps
    const v: u8 = @truncate(@as(c_uint, @bitCast(c.tr.identityLightByte)));
    data = @splat(@splat(.{ v, v, v, 255 }));
    c.tr.identityLightImage = R_CreateImage("*identityLight", @ptrCast(&data), 8, 8, c.qfalse, c.qfalse, c.GL_REPEAT);

    // for cinematics
    for (&c.tr.scratchImage) |*image| {
        image.* = R_CreateImage("*scratch", @ptrCast(&data), default_size, default_size, c.qfalse, c.qtrue, c.GL_CLAMP);
    }

    createDlightImage();
    createFogImage();
}

// ---- brightness ------------------------------------------------------------

export fn R_GammaCorrect(buffer: [*]u8, size: c_int) void {
    if (size <= 0) return;
    for (buffer[0..cast(usize, size)]) |*v| v.* = gamma_table[v.*];
}

/// From r_overBrightBits, r_intensity and r_gamma
export fn R_SetColorMappings() void {
    // two bits in 24 bit colour, one in 16, none without gamma ramps to make up for them
    const most: c_int = if (c.glConfig.deviceSupportsGamma == 0) 0 else if (16 < c.glConfig.colorBits) 2 else 1;
    const shift = @max(@min(c.r_overBrightBits.*.integer, most), 0);
    c.tr.overbrightBits = shift;
    c.tr.identityLight = 1.0 / cast(f32, @as(c_int, 1) << @intCast(shift));
    c.tr.identityLightByte = cast(c_int, 255 * c.tr.identityLight);

    if (c.r_intensity.*.value <= 1) c.ri.Cvar_Set.?("r_intensity", "1");
    if (c.r_gamma.*.value < 0.5) {
        c.ri.Cvar_Set.?("r_gamma", "0.5");
    } else if (3 < c.r_gamma.*.value) {
        c.ri.Cvar_Set.?("r_gamma", "3.0");
    }

    const gamma = c.r_gamma.*.value;
    for (&gamma_table, 0..) |*v, i| {
        const x: f32 = cast(f32, i);
        const y: c_int = if (gamma == 1) cast(c_int, i) else toInt(255 * pow(x / 255, 1 / gamma) + 0.5);
        v.* = cast(u8, @min(@max(@min(y, 255), 0) << @intCast(shift), 255));
    }
    for (&intensity_table, 0..) |*v, i| {
        v.* = cast(u8, @max(@min(toInt(cast(f32, i) * c.r_intensity.*.value), 255), 0));
    }

    if (c.glConfig.deviceSupportsGamma != 0) c.GLimp_SetGamma(&gamma_table, &gamma_table, &gamma_table);
}

// ---- start and end ---------------------------------------------------------

export fn R_InitImages() void {
    by_name = @splat(null);
    R_SetColorMappings();
    createBuiltinImages();
}

export fn R_DeleteTextures() void {
    c.rhi.DeleteAllImages.?();
    c.tr.images = @splat(null);
    c.tr.numImages = 0;
    by_name = @splat(null);
}

// ---- tests -----------------------------------------------------------------

test "each pixel counts the same in the half-sized picture" {
    for ([_]usize{ 1, 2, 3, 4, 5, 6, 7, 12, 25, 100, 473 }) |size| for ([_]bool{ false, true }) |smooth| {
        var got: [473]f32 = @splat(0);
        const half = @max(size >> 1, 1);
        for (0..half) |i| {
            const t = Taps.of(size, i, smooth);
            var all: f32 = 0;
            var middle: f32 = 0;
            for (t.weights[0..t.n], t.first..) |w, at| {
                try std.testing.expect(0 <= w);
                got[at % size] += w;
                all += w;
                middle += w * cast(f32, at);
            }
            try std.testing.expectApproxEqAbs(1, all, 0.0001);
            // around the middle of what it stands for
            const wraps = if (smooth) cast(f32, size) else 0;
            const place = (cast(f32, i) + 0.5) * cast(f32, size) / cast(f32, half) - 0.5;
            try std.testing.expectApproxEqAbs(place + wraps, middle, 0.3);
        }
        const each = cast(f32, half) / cast(f32, size);
        for (got[0..size]) |g| try std.testing.expectApproxEqAbs(each, g, 0.001);
    };
}
