//! The back end: carries out a frame's list of commands (commands.zig).  Has
//! the surfaces of a view gathered into batches, one for each shader, and
//! draws 2D pictures, cinematics and the debug views.  Replaces
//! code/renderer/tr_backend.c, which stays in the tree as the reference of
//! backend_test.zig (test/r_backend_ref.c).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const arcs = @import("arc.zig");
const glow = @import("glow.zig");
const arrow = @import("arrow.zig");
const soft = @import("soft.zig");
const states = @import("states.zig");

pub export var backEndData: [c.SMP_FRAMES][*c]c.backEndData_t = @splat(null);
pub export var backEnd: c.backEndState_t = std.mem.zeroes(c.backEndState_t);

const tess = &c.tess;
const tr = &c.tr;

inline fn at(n: c_int) usize {
    return cast(usize, n);
}

inline fn float(n: c_int) f32 {
    return cast(f32, n);
}

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// Draws the batch, if there is one
fn endBatch() void {
    if (tess.numIndexes != 0) c.RB_EndSurface();
}

// ---- a view ----------------------------------------------------------------

/// The last view of the world, until it is smoothed, sharpened and glows
var unfinished: ?struct {
    at: [4]c_int,
    /// where the sun is, one unit away: right, up and ahead; null without one
    sun: ?[3]f32 = null,
    /// how far right and up the view goes, one unit ahead
    slope: [2]f32 = undefined,
    /// null in a view that isn't of the world as it is
    camera: ?c.gpuCamera_t = null,
    /// drawn with fewer pixels than the window has (r_supersample)
    small: bool = false,
} = null;

/// r_edgeAA, r_sharpen, r_bloom and r_sunShafts: once the world is drawn, and before what is
/// above it, as text and icons would change too
fn finishView() void {
    const last = unfinished orelse return;
    unfinished = null;
    const v = last.at;
    const mode = c.r_edgeAA.*.integer;
    if (mode != 0) c.rhi.Smooth.?(mode, v[0], v[1], v[2], v[3]);
    if (!last.small) sharpenView(v);
    const strength = c.r_bloom.*.value;
    if (0 < strength) c.rhi.Bloom.?(v[0], v[1], v[2], v[3], strength, c.r_bloomThreshold.*.value);
    const light = c.r_sunShafts.*.value;
    if (0 < light) if (last.camera) |*camera| c.rhi.Shafts.?(v[0], v[1], v[2], v[3], if (last.sun) |*sun| sun else null, &last.slope, camera, light);
    if (!last.small) return;
    // the glow and the light are soft anyway; what is sharper has to be as fine
    // as the window
    c.rhi.Enlarge.?(v[0], v[1], v[2], v[3]);
    sharpenView(v);
}

fn sharpenView(v: [4]c_int) void {
    const amount = c.r_sharpen.*.value;
    if (0 < amount) c.rhi.Sharpen.?(v[0], v[1], v[2], v[3], amount);
}

/// For r_sunShafts: the view that was just drawn, and where the sun is in it,
/// if the sky's picture has one (sun.zig), some sky was drawn, and it isn't
/// behind the viewer
fn findSun() void {
    const view = if (unfinished) |*v| v else return;
    const o = &backEnd.viewParms.@"or";
    view.slope = .{ 1 / backEnd.viewParms.projectionMatrix[0], 1 / backEnd.viewParms.projectionMatrix[5] };
    view.camera = .{ .axis = o.axis, .origin = o.origin, .time = backEnd.refdef.time };
    const to = tr.sunSeen;
    if (backEnd.skyRenderedThisView == 0 or (to[0] == 0 and to[1] == 0 and to[2] == 0)) return;
    const axis = &o.axis;
    const sun = [3]f32{ -dot(to, axis[1]), dot(to, axis[2]), dot(to, axis[0]) };
    if (!(0.05 < sun[2])) return;
    view.sun = sun;
}

/// Clears the view's part of the window and sets its camera
fn beginView() void {
    const view = &backEnd.viewParms;
    const no_world = backEnd.refdef.rdflags & c.RDF_NOWORLDMODEL != 0;
    backEnd.projection2D = c.qfalse;
    if (no_world) finishView() else {
        const place = [4]c_int{ view.viewportX, view.viewportY, view.viewportWidth, view.viewportHeight };
        // (one that is seen through a portal has the same place)
        if (unfinished) |*before| if (before.small and !std.mem.eql(c_int, &before.at, &place)) finishView();
        unfinished = .{ .at = place, .small = c.rhi.EnterSmall.?() != 0 };
    }
    c.rhi.SetProjection.?(&view.projectionMatrix);
    c.rhi.SetViewport.?(view.viewportX, view.viewportY, view.viewportWidth, view.viewportHeight);

    c.rhi.Clear.?(states.viewClears(!no_world), &[4]f32{ 0, 0, 0, 1 });

    // a teleport is on its way: a flicker
    backEnd.isHyperspace = @intFromBool(backEnd.refdef.rdflags & c.RDF_HYPERSPACE != 0);
    if (backEnd.isHyperspace != 0) {
        const grey = float(backEnd.refdef.time & 255) / 255.0;
        c.rhi.Clear.?(c.GL_COLOR_BUFFER_BIT, &[4]f32{ grey, grey, grey, 1 });
        return;
    }
    backEnd.skyRenderedThisView = c.qfalse; // without it there is no sun

    // nothing in front of a portal
    if (view.isPortal == 0) return c.rhi.SetClipPlane.?(null);
    const normal = view.portalPlane.normal;
    const o = &view.@"or";
    c.rhi.SetClipPlane.?(&[4]f64{
        dot(o.axis[0], normal),
        dot(o.axis[1], normal),
        dot(o.axis[2], normal),
        dot(normal, o.origin) - view.portalPlane.dist,
    });
}

/// r_gunScale: how large the player's weapon is in this view
fn gunScale() f32 {
    if (backEnd.refdef.rdflags & c.RDF_NOWORLDMODEL != 0) return 1;
    const scale = c.r_gunScale.*.value;
    if (!(c.GUN_SCALE_MIN <= scale)) return c.GUN_SCALE_MIN;
    return @min(scale, 1);
}

/// r_ssao: less light where the opaque surfaces of the view meet.  `soft`: for
/// r_softSmoke, how far they are is needed for what is drawn next.  `shines`:
/// for r_shine, what shiny ones reflect
fn occludeView(dark: bool, soften: bool, shines: bool) void {
    const view = &backEnd.viewParms;
    c.rhi.Occlude.?(view.viewportX, view.viewportY, view.viewportWidth, view.viewportHeight, if (dark) c.r_ssao.*.value else 0, c.r_ssaoRadius.*.value, @intFromBool(soften), if (shines) c.r_shine.*.value else 0);
}

/// Whether the view may have something that r_softSmoke makes fade
fn hasSoft() bool {
    if (!(0 < c.r_softSmoke.*.value)) return false;
    const refdef = &backEnd.refdef;
    if (refdef.num_entities <= 0) return false;
    for (refdef.entities[0..at(refdef.num_entities)]) |*ent| if (soft.isSoft(&ent.e)) return true;
    return false;
}

fn addSurface(surf: *const c.drawSurf_t) void {
    c.rb_surfaceTable[surf.surface.*].?(surf.surface);
}

/// The surfaces are sorted: those with the same shader, fog and entity follow
/// each other
fn drawSurfaces(surfs: []const c.drawSurf_t) void {
    const refdef = &backEnd.refdef;
    const time = refdef.floatTime; // entities have times of their own
    beginView();
    // darkened between the opaque surfaces and smoke, glass and the like
    const in_world = refdef.rdflags & (c.RDF_NOWORLDMODEL | c.RDF_HYPERSPACE) == 0;
    const dark = in_world and 0 < c.r_ssao.*.value;
    const soften = in_world and hasSoft();
    const shadows = in_world and 0 < c.r_playerShadows.*.value and backEnd.viewParms.isPortal == 0;
    const shines = in_world and 0 < c.r_shine.*.value and backEnd.viewParms.isPortal == 0;
    var occlude = dark or soften or shadows or shines;
    backEnd.currentEntity = &tr.worldEntity;
    backEnd.pc.c_surfaces +%= cast(c_int, surfs.len);

    var old_shader: [*c]c.shader_t = null;
    var old_fog: c_int = -1;
    var old_lit: c_int = 0;
    var old_entity: c_int = -1;
    var old_sort: c_uint = std.math.maxInt(c_uint);
    var close = false;
    const scale = gunScale();
    for (surfs) |*surf| {
        if (surf.sort == old_sort) {
            addSurface(surf);
            continue;
        }
        old_sort = surf.sort;
        var shader: [*c]c.shader_t = undefined;
        var entity: c_int = undefined;
        var fog: c_int = undefined;
        var lit: c_int = undefined;
        c.R_DecomposeSort(surf.sort, &entity, &shader, &fog, &lit);

        // some shaders take many entities in a batch, such as smoke
        if (shader != old_shader or fog != old_fog or lit != old_lit or
            (entity != old_entity and shader.*.entityMergable == 0))
        {
            if (old_shader != null) c.RB_EndSurface();
            if (occlude and c.SS_SEE_THROUGH < shader.*.sort) {
                occlude = false;
                if (shadows) c.RB_PlayerShadows();
                occludeView(dark, soften, shines);
            }
            c.RB_BeginSurface(shader, fog);
            old_shader = shader;
            old_fog = fog;
            old_lit = lit;
        }

        if (entity != old_entity) {
            old_entity = entity;
            const is_close = entity != c.ENTITYNUM_WORLD and refdef.entities[at(entity)].e.renderfx & c.RF_DEPTHHACK != 0;
            // smoke of the weapon's isn't as large as other smoke in its batch
            if (is_close != close and scale != 1 and tess.numIndexes != 0) {
                c.RB_EndSurface();
                c.RB_BeginSurface(shader, fog);
            }
            if (entity != c.ENTITYNUM_WORLD) {
                const ent = &refdef.entities[at(entity)];
                backEnd.currentEntity = ent;
                refdef.floatTime = time - ent.e.shaderTime;
                c.R_RotateForEntity(ent, &backEnd.viewParms, &backEnd.@"or");
                if (ent.needDlights != 0) c.R_TransformDlights(refdef.num_dlights, refdef.dlights, &backEnd.@"or");
            } else {
                backEnd.currentEntity = &tr.worldEntity;
                refdef.floatTime = time;
                backEnd.@"or" = backEnd.viewParms.world;
                c.R_TransformDlights(refdef.num_dlights, refdef.dlights, &backEnd.@"or");
            }
            // the batch has the time of its last entity
            tess.shaderTime = refdef.floatTime - tess.shader.*.timeOffset;
            c.rhi.SetModelView.?(&backEnd.@"or".modelMatrix);
            if (is_close != close) {
                close = is_close;
                setClose(close, scale);
            }
        }
        addSurface(surf);
    }
    refdef.floatTime = time;
    if (old_shader != null) c.RB_EndSurface();
    if (occlude and (dark or shadows or shines)) {
        if (shadows) c.RB_PlayerShadows();
        occludeView(dark, false, shines);
    }

    c.rhi.SetModelView.?(&backEnd.viewParms.world.modelMatrix);
    if (close) setClose(false, scale);
    if (in_world) findSun();
    c.RB_ShadowFinish();
    c.RB_RenderFlares();
}

/// The player's weapon doesn't poke into walls, and can be smaller: its picture
/// shrinks towards the middle of the view's lower edge, which it comes from
fn setClose(close: bool, scale: f32) void {
    c.rhi.SetDepthRange.?(0, if (close) 0.3 else 1);
    if (scale == 1) return;
    var m = backEnd.viewParms.projectionMatrix;
    if (close) for (0..4) |i| {
        const column = m[4 * i ..][0..4];
        column[0] = column[0] * scale;
        column[1] = column[1] * scale - column[3] * (1 - scale);
    };
    c.rhi.SetProjection.?(&m);
}

// ---- 2D --------------------------------------------------------------------

/// The window's pixels, from the top left
fn begin2D() void {
    finishView();
    backEnd.projection2D = c.qtrue;
    const w = c.glConfig.vidWidth;
    const h = c.glConfig.vidHeight;
    c.rhi.SetViewport.?(0, 0, w, h);
    c.rhi.SetProjection.?(&[16]f32{
        2.0 / float(w), 0,               0,  0,
        0,              -2.0 / float(h), 0,  0,
        0,              0,               -2, 0,
        -1,             1,               -1, 1,
    });
    c.rhi.SetModelView.?(&[16]f32{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    });
    c.rhi.SetClipPlane.?(null);
    backEnd.refdef.time = c.ri.Milliseconds.?();
    backEnd.refdef.floatTime = float(backEnd.refdef.time) * 0.001;
}

/// C's (byte) of a float as x86 does it: the low byte of the int, and 0 for
/// what no int can hold
fn toByte(x: f32) u8 {
    if (!(-2147483648.0 <= x and x < 2147483648.0)) return 0;
    return @truncate(@as(u32, @bitCast(cast(i32, x))));
}

fn stretchPic(cmd: *align(1) const c.stretchPicCommand_t) void {
    if (backEnd.projection2D == 0) begin2D();
    // (an empty batch is the last one of a view: its fog, entity and time are
    // not this picture's)
    if (cmd.shader != tess.shader or tess.numIndexes == 0) {
        endBatch();
        backEnd.currentEntity = &backEnd.entity2D;
        c.RB_BeginSurface(cmd.shader, 0);
    }
    c.RB_CheckOverflow(4, 6);
    const n = at(tess.numVertexes);
    const first: c.glIndex_t = cast(c_uint, n);
    tess.indexes[at(tess.numIndexes)..][0..6].* = .{ first + 3, first, first + 2, first + 2, first, first + 1 };
    tess.numVertexes += 4;
    tess.numIndexes += 6;

    tess.vertexColors[n..][0..4].* = @splat(backEnd.color2D);
    const x = [2]f32{ cmd.x, cmd.x + cmd.w };
    const y = [2]f32{ cmd.y, cmd.y + cmd.h };
    const s = [2]f32{ cmd.s1, cmd.s2 };
    const t = [2]f32{ cmd.t1, cmd.t2 };
    for (tess.xyz[n..][0..4], tess.texCoords[n..][0..4], [4][2]u1{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }) |*xyz, *st, corner| {
        xyz[0..3].* = .{ x[corner[0]], y[corner[1]], 0 };
        st[0] = .{ s[corner[0]], t[corner[1]] };
    }
}

fn drawArc(cmd: *align(1) const c.arcCommand_t) void {
    const arc: arcs.Arc = .{ .center = cmd.center, .toward = cmd.toward, .half = cmd.half, .inner = cmd.inner, .outer = cmd.outer };
    const columns = arcs.columns(arc);
    if (columns == 0) return;
    if (backEnd.projection2D == 0) begin2D();
    if (cmd.shader != tess.shader or tess.numIndexes == 0) {
        endBatch();
        backEnd.currentEntity = &backEnd.entity2D;
        c.RB_BeginSurface(cmd.shader, 0);
    }
    c.RB_CheckOverflow(arcs.most_points, arcs.most_indexes);
    const first = at(tess.numVertexes);
    for (0..columns) |column| for (0..arcs.rings) |ring| {
        const point = arcs.point(arc, column, ring);
        const n = first + column * arcs.rings + ring;
        tess.xyz[n][0..3].* = .{ point.at[0], point.at[1], 0 };
        tess.texCoords[n][0] = .{ 0, 0 };
        tess.vertexColors[n] = backEnd.color2D;
        tess.vertexColors[n][3] = toByte(float(backEnd.color2D[3]) * point.alpha);
        if (column + 1 == columns or ring + 1 == arcs.rings) continue;
        for (arcs.corners(column, ring)) |corner| {
            tess.indexes[at(tess.numIndexes)] = cast(c_uint, first + corner);
            tess.numIndexes += 1;
        }
    };
    tess.numVertexes += cast(c_int, columns * arcs.rings);
}

fn drawGlow(cmd: *align(1) const c.glowCommand_t) void {
    const toward: [2]f32 = cmd.toward;
    if (backEnd.projection2D == 0) begin2D();
    if (cmd.shader != tess.shader or tess.numIndexes == 0) {
        endBatch();
        backEnd.currentEntity = &backEnd.entity2D;
        c.RB_BeginSurface(cmd.shader, 0);
    }
    c.RB_CheckOverflow(glow.most_points, glow.most_indexes);
    const first = at(tess.numVertexes);
    const size = [2]f32{ float(c.glConfig.vidWidth), float(c.glConfig.vidHeight) };
    for (0..glow.columns) |column| for (0..glow.rings) |ring| {
        const point = glow.point(toward, size, column, ring);
        const n = first + column * glow.rings + ring;
        tess.xyz[n][0..3].* = .{ point.at[0], point.at[1], 0 };
        tess.texCoords[n][0] = .{ 0, 0 };
        tess.vertexColors[n] = backEnd.color2D;
        tess.vertexColors[n][3] = toByte(float(backEnd.color2D[3]) * point.alpha);
        if (column + 1 == glow.columns or ring + 1 == glow.rings or !glow.seen(toward, column)) continue;
        for (glow.corners(column, ring)) |corner| {
            tess.indexes[at(tess.numIndexes)] = cast(c_uint, first + corner);
            tess.numIndexes += 1;
        }
    };
    tess.numVertexes += glow.most_points;
}

fn drawArrow(cmd: *align(1) const c.arrowCommand_t) void {
    if (backEnd.projection2D == 0) begin2D();
    if (cmd.shader != tess.shader or tess.numIndexes == 0) {
        endBatch();
        backEnd.currentEntity = &backEnd.entity2D;
        c.RB_BeginSurface(cmd.shader, 0);
    }
    c.RB_CheckOverflow(arrow.most_points, arrow.corners.len);
    const first = at(tess.numVertexes);
    const points = arrow.points(cmd.toward, .{ float(c.glConfig.vidWidth), float(c.glConfig.vidHeight) });
    for (points, first..) |point, n| {
        tess.xyz[n][0..3].* = .{ point.at[0], point.at[1], 0 };
        tess.texCoords[n][0] = .{ 0, 0 };
        tess.vertexColors[n] = backEnd.color2D;
        tess.vertexColors[n][3] = toByte(float(backEnd.color2D[3]) * point.alpha);
    }
    for (arrow.corners) |corner| {
        tess.indexes[at(tess.numIndexes)] = cast(c_uint, first + corner);
        tess.numIndexes += 1;
    }
    tess.numVertexes += arrow.most_points;
}

/// An image on a part of the window, above everything
fn drawImage(source: c_uint, image: [*c]c.image_t, x: [2]f32, y: [2]f32, s: [2]f32, t: [2]f32, color: [4]f32) void {
    const indexes = [6]c.glIndex_t{ 0, 1, 2, 0, 2, 3 };
    const xyz = [4][4]f32{ .{ x[0], y[0], 0, 0 }, .{ x[1], y[0], 0, 0 }, .{ x[1], y[1], 0, 0 }, .{ x[0], y[1], 0, 0 } };
    const st = [4][2]f32{ .{ s[0], t[0] }, .{ s[1], t[0] }, .{ s[1], t[1] }, .{ s[0], t[1] } };
    var d = std.mem.zeroes(c.rhiDraw_t);
    d.source = source;
    d.stateBits = c.GLS_DEPTHTEST_DISABLE | c.GLS_SRCBLEND_SRC_ALPHA | c.GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
    d.cullType = c.CT_TWO_SIDED;
    d.numVertexes = 4;
    d.numIndexes = 6;
    d.indexes = &indexes;
    d.xyz = &xyz[0];
    d.xyzStride = @sizeOf([4]f32);
    d.color = color;
    d.image[0] = image;
    d.st[0] = &st[0];
    d.stStride[0] = @sizeOf([2]f32);
    c.rhi.Draw.?(&d);
}

// ---- cinematics ------------------------------------------------------------

/// A video's next picture into its image
pub export fn RE_UploadCinematic(w: c_int, h: c_int, cols: c_int, rows: c_int, data: [*c]const u8, client: c_int, dirty: c.qboolean) void {
    _ = w;
    _ = h;
    const image = tr.scratchImage[at(client)];
    if (cols != image.*.width or rows != image.*.height) {
        image.*.width = cols;
        image.*.uploadWidth = cols;
        image.*.height = rows;
        image.*.uploadHeight = rows;
        c.rhi.ImageLevel.?(image, 0, c.GL_RGB8, cols, rows, data);
        c.rhi.ImageFilter.?(image, c.GL_LINEAR, c.GL_LINEAR, 0);
        c.rhi.ImageWrap.?(image, c.GL_CLAMP);
    } else if (dirty != 0) {
        c.rhi.ImageSubLevel.?(image, cols, rows, data);
    }
}

fn isPowerOfTwo(n: c_int) bool {
    return 0 < n and n & (n - 1) == 0;
}

/// Draws a video's picture now, after all that was asked for before it
pub export fn RE_StretchRaw(x: c_int, y: c_int, w: c_int, h: c_int, cols: c_int, rows: c_int, data: [*c]const u8, client: c_int, dirty: c.qboolean) void {
    if (tr.registered == 0) return;
    c.R_SyncRenderThread();
    endBatch();

    const timed = c.r_speeds.*.integer != 0;
    const start = if (timed) c.ri.Milliseconds.?() else 0;
    if (!isPowerOfTwo(cols) or !isPowerOfTwo(rows)) {
        c.ri.Error.?(c.ERR_DROP, "Draw_StretchRaw: size not a power of 2: %i by %i", cols, rows);
        unreachable; // Error doesn't return
    }
    RE_UploadCinematic(w, h, cols, rows, data, client, dirty);
    if (timed) c.ri.Printf.?(c.PRINT_ALL, "cinematic upload %i, %i: %i msec\n", cols, rows, c.ri.Milliseconds.?() -% start);

    begin2D();
    const light = tr.identityLight;
    const s = [2]f32{ 0.5 / float(cols), (float(cols) - 0.5) / float(cols) };
    const t = [2]f32{ 0.5 / float(rows), (float(rows) - 0.5) / float(rows) };
    drawImage(c.RHI_SRC_MISC, tr.scratchImage[at(client)], .{ float(x), float(x +% w) }, .{ float(y), float(y +% h) }, s, t, .{ light, light, light, 1 });
}

// ---- for debugging ---------------------------------------------------------

/// Two points for each line, in the space of the current modelview matrix
pub export fn RB_DrawDebugLines(num_lines: c_int, xyz: [*c]const [4]f32, color: *const [4]f32, state_bits: c_ulong) void {
    const max = c.SHADER_MAX_VERTEXES;
    const indexes = comptime indexes: {
        @setEvalBranchQuota(max * 4);
        var list: [max * 2]c.glIndex_t = undefined;
        for (&list, 0..) |*to, i| to.* = i;
        break :indexes list;
    };
    const points = @min(num_lines, max) * 2;
    var d = std.mem.zeroes(c.rhiDraw_t);
    d.source = c.RHI_SRC_DEBUG;
    d.primitive = c.RHI_PRIM_LINES;
    d.stateBits = state_bits;
    d.cullType = c.CT_TWO_SIDED;
    d.numVertexes = points;
    d.numIndexes = points;
    d.indexes = &indexes;
    d.xyz = @ptrCast(xyz);
    d.xyzStride = @sizeOf([4]f32);
    d.color = color.*;
    d.image[0] = tr.whiteImage;
    c.rhi.Draw.?(&d);
}

/// r_showImages: all of them, above the frame; 2 in their proportions
fn showImages() void {
    if (backEnd.projection2D == 0) begin2D();
    c.rhi.Clear.?(c.GL_COLOR_BUFFER_BIT, &[4]f32{ 0, 0, 0, 1 });
    const cell = [2]f32{ float(@divTrunc(c.glConfig.vidWidth, 20)), float(@divTrunc(c.glConfig.vidHeight, 15)) };
    if (tr.numImages <= 0) return;
    for (tr.images[0..at(tr.numImages)], 0..) |image, i| {
        const x = cast(f32, i % 20) * cell[0];
        const y = cast(f32, i / 20) * cell[1];
        var w, var h = cell;
        if (c.r_showImages.*.integer == 2) {
            w *= float(image.*.uploadWidth) / 512.0;
            h *= float(image.*.uploadHeight) / 512.0;
        }
        drawImage(c.RHI_SRC_DEBUG, image, .{ x, x + w }, .{ y, y + h }, .{ 0, 1 }, .{ 0, 1 }, @splat(1));
    }
}

// ---- the list --------------------------------------------------------------

/// The command there, which may be unaligned, and steps over it
fn take(comptime T: type, p: *[*]const u8) *align(1) const T {
    const cmd: *align(1) const T = @ptrCast(p.*);
    p.* += @sizeOf(T);
    return cmd;
}

pub export fn RB_ExecuteRenderCommands(list: *const anyopaque) void {
    const start = c.ri.Milliseconds.?();
    var p: [*]const u8 = @ptrCast(list);
    backEnd.smpFrame = @intFromBool(c.r_smp.*.integer != 0 and p != @as([*]const u8, &backEndData[0].*.commands.cmds));

    while (true) switch (std.mem.readInt(c_int, p[0..@sizeOf(c_int)], .native)) {
        c.RC_SET_COLOR => {
            const cmd = take(c.setColorCommand_t, &p);
            for (&backEnd.color2D, cmd.color) |*to, x| to.* = toByte(x * 255);
        },
        c.RC_STRETCH_PIC => stretchPic(take(c.stretchPicCommand_t, &p)),
        c.RC_ARC => drawArc(take(c.arcCommand_t, &p)),
        c.RC_GLOW => drawGlow(take(c.glowCommand_t, &p)),
        c.RC_ARROW => drawArrow(take(c.arrowCommand_t, &p)),
        c.RC_DRAW_SURFS => {
            const cmd = take(c.drawSurfsCommand_t, &p);
            endBatch();
            backEnd.refdef = cmd.refdef;
            backEnd.viewParms = cmd.viewParms;
            drawSurfaces(if (cmd.numDrawSurfs <= 0) &.{} else cmd.drawSurfs[0..at(cmd.numDrawSurfs)]);
        },
        c.RC_DRAW_BUFFER => {
            _ = take(c.drawBufferCommand_t, &p);
            // to see what isn't drawn
            if (c.r_clear.*.integer != 0) c.rhi.Clear.?(c.GL_COLOR_BUFFER_BIT | c.GL_DEPTH_BUFFER_BIT, &[4]f32{ 1, 0, 0.5, 1 });
        },
        c.RC_SWAP_BUFFERS => {
            _ = take(c.swapBuffersCommand_t, &p);
            endBatch();
            finishView();
            if (c.r_showImages.*.integer != 0) showImages();
            c.GLimp_EndFrame();
            backEnd.projection2D = c.qfalse;
        },
        c.RC_SCREENSHOT => {
            finishView();
            p = @ptrCast(c.RB_TakeScreenshotCmd(p));
        },
        c.RC_VIDEOFRAME => {
            finishView();
            p = @ptrCast(c.RB_TakeVideoFrameCmd(p));
        },
        else => break, // RC_END_OF_LIST
    };
    backEnd.pc.msec = c.ri.Milliseconds.?() -% start;
}

/// With r_smp, on a platform that can: until it is woken without a list
pub export fn RB_RenderThread() void {
    const active: *volatile c.qboolean = &c.renderThreadActive;
    while (c.GLimp_RendererSleep()) |list| {
        active.* = c.qtrue;
        RB_ExecuteRenderCommands(list);
        active.* = c.qfalse;
    }
}
