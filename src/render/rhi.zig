//! The renderer's side of the seam to the graphics hardware (tr_rhi.h): turns
//! what it draws with, the GLS_* bits and images, into the plain structs of
//! tr_gpu.h for gpu.zig.  Replaces code/renderer/tr_rhi_gpu.c, which stays in
//! the tree as the reference of backend_test.zig (test/r_backend_ref.c).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const relief = @import("relief.zig");

pub export var rhi: c.rhiApi_t = std.mem.zeroes(c.rhiApi_t);

/// For r_rhiStats
var calls: [c.RHI_CALL_COUNT]c_ulong = @splat(0);
var draws: [c.RHI_SRC_COUNT]c_ulong = @splat(0);

fn count(call: c_uint) void {
    calls[call] +%= 1;
}

// ---- what the bits mean ----------------------------------------------------

fn blendFactor(bits: c_ulong) u8 {
    return switch (bits) {
        c.GLS_SRCBLEND_ZERO, c.GLS_DSTBLEND_ZERO => c.GPU_BF_ZERO,
        c.GLS_SRCBLEND_ONE, c.GLS_DSTBLEND_ONE => c.GPU_BF_ONE,
        c.GLS_DSTBLEND_SRC_COLOR => c.GPU_BF_SRC_COLOR,
        c.GLS_DSTBLEND_ONE_MINUS_SRC_COLOR => c.GPU_BF_ONE_MINUS_SRC_COLOR,
        c.GLS_SRCBLEND_SRC_ALPHA, c.GLS_DSTBLEND_SRC_ALPHA => c.GPU_BF_SRC_ALPHA,
        c.GLS_SRCBLEND_ONE_MINUS_SRC_ALPHA, c.GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA => c.GPU_BF_ONE_MINUS_SRC_ALPHA,
        c.GLS_SRCBLEND_DST_COLOR => c.GPU_BF_DST_COLOR,
        c.GLS_SRCBLEND_ONE_MINUS_DST_COLOR => c.GPU_BF_ONE_MINUS_DST_COLOR,
        c.GLS_SRCBLEND_DST_ALPHA, c.GLS_DSTBLEND_DST_ALPHA => c.GPU_BF_DST_ALPHA,
        c.GLS_SRCBLEND_ONE_MINUS_DST_ALPHA, c.GLS_DSTBLEND_ONE_MINUS_DST_ALPHA => c.GPU_BF_ONE_MINUS_DST_ALPHA,
        c.GLS_SRCBLEND_ALPHA_SATURATE => c.GPU_BF_SRC_ALPHA_SATURATE,
        else => {
            c.ri.Error.?(c.ERR_DROP, "GPUR_BlendFactor: invalid blend bits 0x%lx\n", bits);
            unreachable; // Error doesn't return
        },
    };
}

/// Mirrors turn the order of the corners around
fn cull(cull_type: c_int) u8 {
    if (cull_type == c.CT_TWO_SIDED) return c.GPU_CULL_NONE;
    const back = (cull_type == c.CT_BACK_SIDED) != (c.backEnd.viewParms.isMirror != 0);
    return if (back) c.GPU_CULL_BACK else c.GPU_CULL_FRONT;
}

fn texEnv(env: c_int) u8 {
    return switch (env) {
        c.GL_MODULATE => c.GPU_ENV_MODULATE,
        c.GL_ADD => c.GPU_ENV_ADD,
        c.GL_REPLACE => c.GPU_ENV_REPLACE,
        c.GL_DECAL => c.GPU_ENV_DECAL,
        c.RHI_ENV_LAYERS => c.GPU_ENV_LAYERS,
        else => {
            c.ri.Error.?(c.ERR_DROP, "GPUR_TexEnv: invalid env '%d'\n", env);
            unreachable; // Error doesn't return
        },
    };
}

fn isRgb(internal_format: c_int) bool {
    return switch (internal_format) {
        3, c.GL_RGB, c.GL_RGB4, c.GL_RGB5, c.GL_RGB8, c.GL_RGB_S3TC, c.GL_RGB4_S3TC => true,
        else => false,
    };
}

fn number(image: [*c]const c.image_t) c_int {
    return @bitCast(image.*.texnum);
}

fn texture(image: [*c]c.image_t) c_int {
    const it = if (image == null) c.tr.defaultImage else image;
    it.*.frameUsed = c.tr.frameCount;
    return number(it);
}

// ---- the view --------------------------------------------------------------

fn setViewport(x: c_int, y: c_int, w: c_int, h: c_int) callconv(.c) void {
    count(c.RHI_CALL_SETVIEWPORT);
    c.UrtGpu_SetViewport(x, y, w, h);
}

fn setProjection(m: [*c]const f32) callconv(.c) void {
    count(c.RHI_CALL_SETPROJECTION);
    c.UrtGpu_SetProjection(m);
}

fn setModelView(m: [*c]const f32) callconv(.c) void {
    count(c.RHI_CALL_SETMODELVIEW);
    c.UrtGpu_SetModelView(m);
}

fn setDepthRange(near: f32, far: f32) callconv(.c) void {
    count(c.RHI_CALL_SETDEPTHRANGE);
    c.UrtGpu_SetDepthRange(near, far);
}

fn setClipPlane(plane: [*c]const f64) callconv(.c) void {
    count(c.RHI_CALL_SETCLIPPLANE);
    c.UrtGpu_SetClipPlane(plane);
}

fn cleared(bits: c_int) c_int {
    var what: c_int = 0;
    if (bits & c.GL_COLOR_BUFFER_BIT != 0) what |= c.GPU_CLEAR_COLOR;
    if (bits & c.GL_DEPTH_BUFFER_BIT != 0) what |= c.GPU_CLEAR_DEPTH;
    if (bits & c.GL_STENCIL_BUFFER_BIT != 0) what |= c.GPU_CLEAR_STENCIL;
    return what;
}

fn clear(bits: c_int, color: [*c]const f32) callconv(.c) void {
    count(c.RHI_CALL_CLEAR);
    const what = cleared(bits);
    if (what != 0) c.UrtGpu_Clear(what, color);
}

fn prepareClear(bits: c_int) callconv(.c) void {
    const what = cleared(bits);
    if (what != 0) c.UrtGpu_PrepareClear(what);
}

fn prepareEffects(which: c_int) callconv(.c) void {
    c.UrtGpu_PrepareEffects(which);
}

fn readPixels(x: c_int, y: c_int, w: c_int, h: c_int, components: c_int, out: [*c]u8) callconv(.c) void {
    count(c.RHI_CALL_READPIXELS);
    c.UrtGpu_ReadPixels(x, y, w, h, components, out);
}

// ---- drawing ---------------------------------------------------------------

/// What a pipeline is made of, and nothing else yet
fn stateOf(d: *const c.rhiDraw_t) c.gpuDraw_t {
    const bits = d.stateBits;

    var g = std.mem.zeroes(c.gpuDraw_t);
    if (bits & (c.GLS_SRCBLEND_BITS | c.GLS_DSTBLEND_BITS) != 0) {
        g.blend = 1;
        g.srcBlend = blendFactor(bits & c.GLS_SRCBLEND_BITS);
        g.dstBlend = blendFactor(bits & c.GLS_DSTBLEND_BITS);
    }
    g.depthTest = @intFromBool(bits & c.GLS_DEPTHTEST_DISABLE == 0);
    g.depthWrite = @intFromBool(bits & c.GLS_DEPTHMASK_TRUE != 0);
    g.depthEqual = @intFromBool(bits & c.GLS_DEPTHFUNC_EQUAL != 0);
    g.lineMode = @intFromBool(bits & c.GLS_POLYMODE_LINE != 0);
    g.alphaTest = switch (bits & c.GLS_ATEST_BITS) {
        c.GLS_ATEST_GT_0 => c.GPU_ATEST_GT_0,
        c.GLS_ATEST_LT_80 => c.GPU_ATEST_LT_80,
        c.GLS_ATEST_GE_80 => c.GPU_ATEST_GE_80,
        else => c.GPU_ATEST_NONE,
    };
    g.lineList = @intFromBool(d.primitive == c.RHI_PRIM_LINES);
    g.stencil = switch (d.stencil) {
        c.RHI_STENCIL_INCR => c.GPU_STENCIL_INCR,
        c.RHI_STENCIL_DECR => c.GPU_STENCIL_DECR,
        c.RHI_STENCIL_NONZERO => c.GPU_STENCIL_NONZERO,
        else => c.GPU_STENCIL_OFF,
    };
    g.cull = cull(d.cullType);
    g.polygonOffset = @intFromBool(d.polygonOffset != 0);
    g.soft = d.soft;
    g.light = d.light;
    g.detail = d.detail;
    g.relief = d.relief;
    if (d.image[1] != null) g.texEnv = texEnv(d.texEnv1);
    return g;
}

fn draw(d: [*c]const c.rhiDraw_t) callconv(.c) void {
    count(c.RHI_CALL_DRAW);
    draws[d.*.source] +%= 1;

    var g = stateOf(d);
    g.numVertexes = d.*.numVertexes;
    g.numIndexes = d.*.numIndexes;
    g.indexes = d.*.indexes;
    g.sameIndexes = d.*.sameIndexes;
    g.xyz = d.*.xyz;
    g.xyzStride = d.*.xyzStride;
    g.colors = d.*.colors;
    g.color = d.*.color;
    g.normals = d.*.normals;
    g.modelLight = d.*.modelLight;
    g.shine = d.*.shine;
    g.detailSize = d.*.detailSize;
    if (d.*.relief[3] != 0) for (&g.reliefTex, d.*.reliefImage) |*to, image| {
        to.* = if (image == null) -1 else texture(image);
    };
    g.map = @intFromBool(d.*.map != 0);
    g.shadow = d.*.shadow;
    g.entity = d.*.entity;
    g.entityIndexes = d.*.entityIndexes;
    g.stored = @intCast(d.*.stored);
    g.storedFirst = d.*.storedFirst;

    g.tex[0] = texture(d.*.image[0]);
    g.st[0] = d.*.st[0];
    g.stStride[0] = d.*.stStride[0];
    if (d.*.image[1] != null) {
        g.tex[1] = texture(d.*.image[1]);
        g.st[1] = d.*.st[1];
        g.stStride[1] = d.*.stStride[1];
    }
    c.UrtGpu_Draw(&g);
}

fn storeMap(num: c_int, vertexes: ?*const anyopaque) callconv(.c) c.qboolean {
    return @intFromBool(c.UrtGpu_StoreMap(num, vertexes) != 0);
}

fn storeModels(num: c_int, vertexes: ?*const anyopaque) callconv(.c) c.qboolean {
    return @intFromBool(c.UrtGpu_StoreModels(num, vertexes) != 0);
}

fn prepare(d: [*c]const c.rhiDraw_t) callconv(.c) void {
    c.UrtGpu_Prepare(&stateOf(d));
}

fn testDepth(num: c_int, points: [*c]const c.rhiDepthTest_t, visible: [*c]c.qboolean) callconv(.c) void {
    count(c.RHI_CALL_TESTDEPTH);
    const at_once = 64;
    var done: usize = 0;
    const all: usize = cast(usize, @max(num, 0));
    while (done < all) {
        const n: usize = @min(all - done, at_once);
        var p: [at_once]c.gpuDepthTest_t = undefined;
        var v: [at_once]c_int = undefined;
        for (p[0..n], points[done..][0..n]) |*to, from| to.* = .{ .x = from.x, .y = from.y, .depth = from.depth, .id = from.id };
        c.UrtGpu_TestDepth(cast(c_int, n), &p, &v);
        for (visible[done..][0..n], v[0..n]) |*to, seen| to.* = @intFromBool(seen != 0);
        done += n;
    }
}

fn smooth(mode: c_int, x: c_int, y: c_int, w: c_int, h: c_int) callconv(.c) void {
    count(c.RHI_CALL_SMOOTH);
    c.UrtGpu_Smooth(mode, x, y, w, h);
}

fn enterSmall() callconv(.c) c.qboolean {
    return @intFromBool(c.UrtGpu_EnterSmall() != 0);
}

fn enlarge(x: c_int, y: c_int, w: c_int, h: c_int) callconv(.c) void {
    c.UrtGpu_Enlarge(x, y, w, h);
}

fn sharpen(x: c_int, y: c_int, w: c_int, h: c_int, amount: f32) callconv(.c) void {
    count(c.RHI_CALL_SHARPEN);
    c.UrtGpu_Sharpen(x, y, w, h, amount);
}

fn bloom(x: c_int, y: c_int, w: c_int, h: c_int, strength: f32, threshold: f32) callconv(.c) void {
    count(c.RHI_CALL_BLOOM);
    c.UrtGpu_Bloom(x, y, w, h, strength, threshold);
}

fn shafts(x: c_int, y: c_int, w: c_int, h: c_int, sun: [*c]const f32, slope: [*c]const f32, camera: [*c]const c.gpuCamera_t, strength: f32) callconv(.c) void {
    count(c.RHI_CALL_SHAFTS);
    c.UrtGpu_Shafts(x, y, w, h, sun, slope, camera, strength);
}

fn shadowOf(entity: c_int, shadow: c_int, sizes: [*c]const c_int, num: c_int) callconv(.c) c.qboolean {
    return @intFromBool(c.UrtGpu_ShadowOf(entity, shadow, sizes, num) != 0);
}

fn shadows(num: c_int, list: [*c]const c.gpuShadow_t) callconv(.c) void {
    count(c.RHI_CALL_SHADOWS);
    c.UrtGpu_Shadows(num, list);
}

fn occlude(x: c_int, y: c_int, w: c_int, h: c_int, strength: f32, radius: f32, soft: c.qboolean, shine: f32) callconv(.c) void {
    count(c.RHI_CALL_OCCLUDE);
    c.UrtGpu_Occlude(x, y, w, h, strength, radius, cast(c_int, soft), shine);
}

// ---- images ----------------------------------------------------------------

fn imageLevel(image: [*c]c.image_t, level: c_int, internal_format: c_int, w: c_int, h: c_int, rgba: [*c]const u8) callconv(.c) void {
    count(c.RHI_CALL_IMAGELEVEL);
    if (level == 0) c.UrtGpu_ImageBlocks(@intFromBool(c.r_compressTextures.*.integer != 0 and forBlocks(image)));
    c.UrtGpu_ImageLevel(number(image), cast(c_int, image.*.mipmap), level, @intFromBool(isRgb(internal_format)), w, h, rgba);
}

/// Whether a picture may be kept in blocks: not the renderer's own, nor a
/// relief's numbers.  Nor what isn't repeated, which skies are: in their
/// smooth colours the blocks can be seen.
fn forBlocks(image: *const c.image_t) bool {
    const name = std.mem.sliceTo(&image.imgName, 0);
    return image.wrapClampMode == c.GL_REPEAT and !std.mem.startsWith(u8, name, "*") and !std.mem.endsWith(u8, name, relief.ending);
}

/// Only cinematics change an image, and they have no alpha
fn imageSubLevel(image: [*c]c.image_t, w: c_int, h: c_int, rgba: [*c]const u8) callconv(.c) void {
    count(c.RHI_CALL_IMAGESUBLEVEL);
    c.UrtGpu_ImageSubLevel(number(image), 1, w, h, rgba);
}

fn imageFilter(image: [*c]c.image_t, min: c_int, mag: c_int, anisotropy: c_int) callconv(.c) void {
    count(c.RHI_CALL_IMAGEFILTER);
    c.UrtGpu_ImageFilter(number(image), min, mag, anisotropy);
}

fn imageWrap(image: [*c]c.image_t, wrap: c_int) callconv(.c) void {
    count(c.RHI_CALL_IMAGEWRAP);
    c.UrtGpu_ImageWrap(number(image), @intFromBool(wrap != c.GL_REPEAT));
}

fn imageSetFilter(image: [*c]c.image_t, min: c_int, mag: c_int) callconv(.c) void {
    count(c.RHI_CALL_IMAGESETFILTER);
    c.UrtGpu_ImageFilter(number(image), min, mag, 0);
}

fn deleteAllImages() callconv(.c) void {
    count(c.RHI_CALL_DELETEALLIMAGES);
    c.UrtGpu_DeleteAllImages();
}

// ---- start and end ---------------------------------------------------------

pub export fn RHI_InitGPU() void {
    rhi = .{
        .name = "sdl_gpu",
        .SetViewport = &setViewport,
        .SetProjection = &setProjection,
        .SetModelView = &setModelView,
        .SetDepthRange = &setDepthRange,
        .SetClipPlane = &setClipPlane,
        .Clear = &clear,
        .ReadPixels = &readPixels,
        .Draw = &draw,
        .StoreMap = &storeMap,
        .StoreModels = &storeModels,
        .Prepare = &prepare,
        .PrepareClear = &prepareClear,
        .PrepareEffects = &prepareEffects,
        .TestDepth = &testDepth,
        .EnterSmall = &enterSmall,
        .Enlarge = &enlarge,
        .Smooth = &smooth,
        .Sharpen = &sharpen,
        .Bloom = &bloom,
        .Shafts = &shafts,
        .ShadowOf = &shadowOf,
        .Shadows = &shadows,
        .Occlude = &occlude,
        .ImageLevel = &imageLevel,
        .ImageSubLevel = &imageSubLevel,
        .ImageFilter = &imageFilter,
        .ImageWrap = &imageWrap,
        .ImageSetFilter = &imageSetFilter,
        .DeleteAllImages = &deleteAllImages,
    };
    c.UrtGpu_Configure(&.{ .offsetFactor = c.r_offsetFactor.*.value, .offsetUnits = c.r_offsetUnits.*.value });
}

/// r_rhiStats 1, when the renderer ends: what a test has really used
pub export fn RHI_PrintStats() void {
    const call_names = [c.RHI_CALL_COUNT][*:0]const u8{
        "SetViewport",     "SetProjection", "SetModelView", "SetDepthRange", "SetClipPlane",
        "Clear",           "ReadPixels",    "Draw",         "TestDepth",     "Smooth",
        "Sharpen",         "Bloom",         "Shafts",       "Shadows",       "Occlude",
        "ImageLevel",      "ImageSubLevel", "ImageFilter",  "ImageWrap",     "ImageSetFilter",
        "DeleteAllImages",
    };
    const source_names = [c.RHI_SRC_COUNT][*:0]const u8{
        "stage", "multitex", "vertexlit", "lightmapped", "fog", "dlight", "tris", "sky", "misc", "shadow", "debug",
    };
    const printf = c.ri.Printf.?;
    printf(c.PRINT_ALL, "rhi %s calls:", rhi.name);
    for (call_names, calls) |name, n| printf(c.PRINT_ALL, " %s=%lu", name, n);
    printf(c.PRINT_ALL, "\nrhi %s draws:", rhi.name);
    for (source_names, draws) |name, n| printf(c.PRINT_ALL, " %s=%lu", name, n);
    printf(c.PRINT_ALL, "\n");
}
