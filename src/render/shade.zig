//! Drawing a batch of triangles with a shader: its stages, then dynamic
//! lights, then fog, sent below the seam (tr_rhi.h) as rhiDraw_ts.  The
//! surfaces (tr_surface.c and others) put the batch into `tess` between
//! RB_BeginSurface and RB_EndSurface.  Replaces code/renderer/tr_shade.c,
//! which stays in the tree as the reference of shade_test.zig
//! (test/r_shade_ref.c); what is done to the vertexes is in shade_calc.zig.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const calc = @import("shade_calc.zig");
const layers = @import("layers.zig");
const relief = @import("relief.zig");
const soft = @import("soft.zig");
const still = @import("still.zig");
const states = @import("states.zig");

/// The batch, the C's too
pub export var tess: c.shaderCommands_t = std.mem.zeroes(c.shaderCommands_t);

/// What every draw of the batch shares
var base: c.rhiDraw_t = std.mem.zeroes(c.rhiDraw_t);

/// rhiDraw_t.sameIndexes of the last draws
var last_indexes: c_uint = 0;

/// For draws with indexes that none had before
fn newIndexes() c_uint {
    last_indexes = @max(last_indexes +% 1, 1);
    return last_indexes;
}

fn initDraw(polygon_offset: c.qboolean) void {
    const swapped = c.backEnd.currentEntity.*.e.renderfx & c.RF_SWAPCULL != 0;

    base = std.mem.zeroes(c.rhiDraw_t);
    base.cullType = states.cull(tess.shader, c.backEnd.projection2D != 0, swapped);
    base.polygonOffset = polygon_offset;
    base.numVertexes = tess.numVertexes;
    base.numIndexes = tess.numIndexes;
    base.indexes = &tess.indexes;
    base.sameIndexes = newIndexes();
    base.xyz = &tess.xyz[0];
    base.xyzStride = @sizeOf([4]f32);
    base.color = @splat(1);

    const ent = c.backEnd.currentEntity;
    if (c.backEnd.projection2D != 0) return;
    base.soft = soft.distance(&ent.*.e);
    base.shine = tess.shader.*.shine;
    base.map = @intFromBool(ent == &c.tr.worldEntity or
        (ent.*.e.reType == c.RT_MODEL and c.R_GetModelByHandle(ent.*.e.hModel).*.type == c.MOD_BRUSH));
    base.entity = castsShadow(ent);
    base.entityIndexes = still.model_indexes;
}

/// 1 + the number of the entity, if it has a player's shadow and nothing else
/// is in the batch; 0 if not
fn castsShadow(ent: *const c.trRefEntity_t) c_int {
    if (!(0 < c.r_playerShadows.*.value) or tess.shader.*.entityMergable != 0) return 0;
    if (ent == &c.tr.worldEntity or ent.e.reType != c.RT_MODEL or ent.e.renderfx & c.RF_LIGHTING_ORIGIN == 0) return 0;
    const refdef = &c.backEnd.refdef;
    const n = (@intFromPtr(ent) -% @intFromPtr(refdef.entities)) / @sizeOf(c.trRefEntity_t);
    return if (n < cast(usize, @max(refdef.num_entities, 0))) cast(c_int, n + 1) else 0;
}

fn setTexture(d: *c.rhiDraw_t, unit: usize, image: [*c]c.image_t, st: *const [2]f32, stride: c_int) void {
    d.image[unit] = image;
    d.st[unit] = st;
    d.stStride[unit] = stride;
}

/// r_textureDetail: grain up close for the texture of the map that this stage
/// draws, if it is one that stays in place and isn't seen through
fn setDetail(d: *c.rhiDraw_t, stage: *const c.shaderStage_t) void {
    const amount = c.r_textureDetail.*.value * 0.12; // (1 is meant to look right)
    if (!(0 < amount) or d.map == 0 or d.stateBits & c.GLS_ATEST_BITS != 0 or tess.shader.*.noGrain != 0) return;
    switch (d.stateBits & (c.GLS_SRCBLEND_BITS | c.GLS_DSTBLEND_BITS)) {
        0, c.GLS_SRCBLEND_ONE | c.GLS_DSTBLEND_ZERO => {},
        // onto a lightmap drawn before it
        c.GLS_SRCBLEND_DST_COLOR | c.GLS_DSTBLEND_ZERO, c.GLS_SRCBLEND_ZERO | c.GLS_DSTBLEND_SRC_COLOR => {},
        else => return,
    }
    for (&stage.bundle, [2]f32{ amount, -amount }, 0..) |*bundle, signed, unit| {
        const image = d.image[unit]; // (what is drawn of an animation)
        if (image == null or image.*.mipmap == 0) continue;
        if (bundle.isLightmap != 0 or bundle.isVideoMap != 0 or bundle.tcGen != c.TCGEN_TEXTURE or 0 < bundle.numTexMods) continue;
        d.detail = signed;
        d.detailSize = .{ image.*.uploadWidth, image.*.uploadHeight };
        return;
    }
}

fn draw(d: *const c.rhiDraw_t) void {
    c.rhi.Draw.?(d);
}

/// The image of a stage now: a video's, or the one of an animation
fn animatedImage(bundle: *const c.textureBundle_t) [*c]c.image_t {
    if (bundle.isVideoMap != 0) {
        _ = c.ri.CIN_RunCinematic.?(bundle.videoMapHandle);
        c.ri.CIN_UploadCinematic.?(bundle.videoMapHandle);
        return c.tr.scratchImage[cast(usize, bundle.videoMapHandle)];
    }
    if (bundle.numImageAnimations <= 1) return bundle.image[0];

    // through the size of the wave tables, so animations line up exactly with
    // waves of the same frequency
    const index = calc.toInt(tess.shaderTime * bundle.imageAnimationSpeed * c.FUNCTABLE_SIZE) >> c.FUNCTABLE_SIZE2;
    // below 0 with a shader's time offset
    return bundle.image[cast(usize, @rem(@max(index, 0), bundle.numImageAnimations))];
}

export fn RB_BeginSurface(shader: *c.shader_t, fogNum: c_int) void {
    const state: *c.shader_t = if (shader.remappedShader != null) shader.remappedShader else shader;
    tess.numIndexes = 0;
    tess.numVertexes = 0;
    tess.shader = state;
    tess.fogNum = fogNum;
    tess.dlightBits = 0; // the surfaces add theirs
    tess.xstages = &state.stages;
    tess.numPasses = state.numUnfoggedPasses;
    tess.currentStageIteratorFunc = state.optimalStageIteratorFunc;

    tess.shaderTime = c.backEnd.refdef.floatTime - state.timeOffset;
    if (state.clampTime != 0 and state.clampTime <= tess.shaderTime) tess.shaderTime = state.clampTime;
    still.begin();
}

// ---- the stages ------------------------------------------------------------

fn fogColor() calc.Color {
    return @bitCast(c.tr.world.*.fogs[cast(usize, tess.fogNum)].colorInt);
}

fn computeColors(stage: *const c.shaderStage_t) void {
    const colors = calc.colors();
    const vertex_colors = tess.vertexColors[0..colors.len];
    const light = c.tr.identityLight;

    switch (stage.rgbGen) {
        c.CGEN_IDENTITY => @memset(colors, @splat(255)),
        c.CGEN_LIGHTING_DIFFUSE => calc.diffuseColor(),
        c.CGEN_EXACT_VERTEX => @memcpy(colors, vertex_colors),
        c.CGEN_CONST => @memset(colors, stage.constantColor),
        c.CGEN_VERTEX => if (light == 1) @memcpy(colors, vertex_colors) else for (colors, vertex_colors) |*to, v| {
            to.* = calc.dimmed(v, light);
        },
        // the alpha stays what the stage before left
        c.CGEN_ONE_MINUS_VERTEX => for (colors, vertex_colors) |*to, v| {
            const inverted: calc.Color = .{ 255 - v[0], 255 - v[1], 255 - v[2], to[3] };
            to.* = if (light == 1) inverted else calc.dimmed(inverted, light);
        },
        c.CGEN_FOG => @memset(colors, fogColor()),
        c.CGEN_WAVEFORM => calc.waveColor(&stage.rgbWave),
        c.CGEN_ENTITY => calc.colorFromEntity(false),
        c.CGEN_ONE_MINUS_ENTITY => calc.colorFromEntity(true),
        // CGEN_IDENTITY_LIGHTING
        else => @memset(colors, @splat(@truncate(@as(c_uint, @bitCast(c.tr.identityLightByte))))),
    }

    switch (stage.alphaGen) {
        // where the colour has not set it already
        c.AGEN_IDENTITY => if (stage.rgbGen != c.CGEN_IDENTITY and (stage.rgbGen != c.CGEN_VERTEX or light != 1)) calc.setAlpha(255),
        c.AGEN_CONST => if (stage.rgbGen != c.CGEN_CONST) calc.setAlpha(stage.constantColor[3]),
        c.AGEN_WAVEFORM => calc.waveAlpha(&stage.alphaWave),
        c.AGEN_LIGHTING_SPECULAR => calc.specularAlpha(),
        c.AGEN_ENTITY => calc.alphaFromEntity(false),
        c.AGEN_ONE_MINUS_ENTITY => calc.alphaFromEntity(true),
        c.AGEN_VERTEX => if (stage.rgbGen != c.CGEN_VERTEX) for (colors, vertex_colors) |*to, v| {
            to[3] = v[3];
        },
        c.AGEN_ONE_MINUS_VERTEX => for (colors, vertex_colors) |*to, v| {
            to[3] = 255 - v[3];
        },
        c.AGEN_PORTAL => {
            const eye = c.backEnd.viewParms.@"or".origin;
            const range = tess.shader.*.portalRange;
            for (colors, tess.xyz[0..colors.len]) |*to, p| {
                const v: [3]f32 = .{ p[0] - eye[0], p[1] - eye[1], p[2] - eye[2] };
                const len = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]) / range;
                to[3] = if (len < 0) 0 else if (1 < len) 255 else calc.toByte(len * 255);
            }
        },
        else => {}, // AGEN_SKIP
    }

    if (tess.fogNum != 0) switch (stage.adjustColorsForFog) {
        c.ACFF_MODULATE_RGB => calc.modulateByFog(colors, true, false),
        c.ACFF_MODULATE_ALPHA => calc.modulateByFog(colors, false, true),
        c.ACFF_MODULATE_RGBA => calc.modulateByFog(colors, true, true),
        else => {},
    };
}

/// Where a stage's texture coordinates are
const Coords = struct { st: *const [2]f32, stride: c_int };

fn computeTexCoords(stage: *const c.shaderStage_t) [2]Coords {
    const n = calc.count();
    var where: [2]Coords = undefined;
    for (&where, &tess.svars.texcoords) |*w, *texcoords| w.* = .{ .st = &texcoords[0], .stride = @sizeOf([2]f32) };
    for (&stage.bundle, &tess.svars.texcoords, &where) |*bundle, *texcoords, *w| {
        const st = texcoords[0..n];
        // as they are in the batch: not copied
        if (bundle.numTexMods <= 0 and (bundle.tcGen == c.TCGEN_TEXTURE or bundle.tcGen == c.TCGEN_LIGHTMAP)) {
            w.* = .{ .st = &tess.texCoords[0][if (bundle.tcGen == c.TCGEN_TEXTURE) 0 else 1], .stride = @sizeOf([2][2]f32) };
            continue;
        }
        switch (bundle.tcGen) {
            c.TCGEN_IDENTITY => @memset(st, @splat(0)),
            c.TCGEN_TEXTURE => for (st, tess.texCoords[0..n]) |*to, from| {
                to.* = from[0];
            },
            c.TCGEN_LIGHTMAP => for (st, tess.texCoords[0..n]) |*to, from| {
                to.* = from[1];
            },
            c.TCGEN_VECTOR => {
                const s = bundle.tcGenVectors[0];
                const t = bundle.tcGenVectors[1];
                for (st, tess.xyz[0..n]) |*to, v| to.* = .{
                    v[0] * s[0] + v[1] * s[1] + v[2] * s[2],
                    v[0] * t[0] + v[1] * t[1] + v[2] * t[2],
                };
            },
            c.TCGEN_FOG => calc.fogTexCoords(st),
            c.TCGEN_ENVIRONMENT_MAPPED => calc.environmentTexCoords(st),
            c.TCGEN_BAD => {
                // a bundle that isn't used, and so is the next; or a stage after
                // one that r_detailTextures 0 left out, which shader.zig passes over
                w.* = .{ .st = &tess.texCoords[0][if (bundle.isLightmap != 0) 1 else 0], .stride = @sizeOf([2][2]f32) };
                return where;
            },
            else => {},
        }

        if (bundle.numTexMods <= 0) continue;
        for (bundle.texMods[0..cast(usize, bundle.numTexMods)]) |*mod| {
            switch (mod.type) {
                c.TMOD_NONE => break,
                c.TMOD_TURBULENT => calc.turbulent(&mod.wave, st),
                c.TMOD_ENTITY_TRANSLATE => calc.scroll(c.backEnd.currentEntity.*.e.shaderTexCoord, st),
                c.TMOD_SCROLL => calc.scroll(mod.scroll, st),
                c.TMOD_SCALE => calc.scale(mod.scale, st),
                c.TMOD_STRETCH => calc.stretch(&mod.wave, st),
                c.TMOD_TRANSFORM => calc.transform(mod.matrix, mod.translate, st),
                c.TMOD_ROTATE => calc.rotate(mod.rotateSpeed, st),
                else => {
                    c.ri.Error.?(c.ERR_DROP, "ERROR: unknown texmod '%d' in shader '%s'\n", mod.type, &tess.shader.*.name);
                    unreachable; // Error doesn't return
                },
            }
        }
    }
    return where;
}

/// Whether the GPU can work out this stage's colours: the light on the entity
/// and nothing else, and the place of a second texture free for the normals
fn litOnGpu(stage: *const c.shaderStage_t) bool {
    return c.r_modelLight.*.integer != 0 and stage.rgbGen == c.CGEN_LIGHTING_DIFFUSE and
        (stage.alphaGen == c.AGEN_IDENTITY or stage.alphaGen == c.AGEN_SKIP) and
        stage.bundle[1].image[0] == null and
        (tess.fogNum == 0 or stage.adjustColorsForFog == c.ACFF_NONE);
}

fn setModelLight(d: *c.rhiDraw_t, light: *const c.gpuModelLight_t) void {
    d.colors = null;
    d.normals = &tess.normal[0];
    d.modelLight = light;
}

/// The same from the vertexes that the card has (still.zig)
fn drawStored() void {
    for (tess.xstages[0..c.MAX_SHADER_STAGES], 0..) |p, i| {
        if (p == null) break;
        const stage: *const c.shaderStage_t = p;
        var d = base;
        d.stateBits = stage.stateBits;
        d.source = c.RHI_SRC_STAGE;
        d.image[0] = animatedImage(&stage.bundle[0]);
        if (stage.bundle[1].image[0] != null) {
            d.source = c.RHI_SRC_MULTITEX;
            d.image[1] = animatedImage(&stage.bundle[1]);
            d.texEnv1 = tess.shader.*.multitextureEnv;
        }
        still.from(&d, i);
        setDetail(&d, stage);
        relief.set(&d, stage);
        draw(&d);
    }
}

/// r_mergeLayers: the first three stages in one draw, if they are what
/// layers.zig looks for and nothing else is in the way
fn drawLayers() bool {
    if (c.r_mergeLayers.*.integer == 0 or !layers.are(tess.xstages[0..c.MAX_SHADER_STAGES])) return false;
    if (base.map != 0 or base.soft != 0 or c.r_lightmap.*.integer != 0) return false;
    const under: *const c.shaderStage_t = tess.xstages[0];
    const shine: *const c.shaderStage_t = tess.xstages[1];
    if (tess.fogNum != 0) for (tess.xstages[0..layers.count]) |s| if (s.*.adjustColorsForFog != c.ACFF_NONE) return false;

    var d = base;
    d.stateBits = under.stateBits;
    d.source = c.RHI_SRC_MULTITEX;
    d.texEnv1 = c.RHI_ENV_LAYERS;
    setTexture(&d, 0, animatedImage(&under.bundle[0]), &tess.texCoords[0][0], @sizeOf([2][2]f32));
    var light: c.gpuModelLight_t = undefined;
    const by = if (litOnGpu(under)) layers.moved(shine) else null;
    if (by) |speed| {
        light = calc.modelLight();
        light.eye = c.backEnd.@"or".viewOrigin ++ [1]f32{1};
        light.moved[0..2].* = calc.scrolled(speed);
        setModelLight(&d, &light);
        d.image[1] = animatedImage(&shine.bundle[0]);
    } else {
        computeColors(under);
        d.colors = &tess.svars.colors[0];
        const coords = computeTexCoords(shine)[0];
        setTexture(&d, 1, animatedImage(&shine.bundle[0]), coords.st, coords.stride);
    }
    draw(&d);
    return true;
}

fn drawStages() void {
    const done: usize = if (drawLayers()) layers.count else 0;
    var no_colors = done != 0; // of the stage before: the GPU has made them
    for (tess.xstages[done..c.MAX_SHADER_STAGES]) |p| {
        if (p == null) break;
        const stage: *const c.shaderStage_t = p;
        const on_gpu = litOnGpu(stage);
        if (!on_gpu) {
            // which leaves the alpha as it was
            if (no_colors and stage.rgbGen == c.CGEN_ONE_MINUS_VERTEX) calc.setAlpha(255);
            computeColors(stage);
        }
        no_colors = on_gpu;
        const coords = computeTexCoords(stage);

        const first = &stage.bundle[0];
        const second = &stage.bundle[1];
        var d = base;
        d.stateBits = stage.stateBits;
        d.colors = &tess.svars.colors[0];
        if (second.image[0] != null) {
            // two textures at once: multiplied, or added
            d.source = c.RHI_SRC_MULTITEX;
            setTexture(&d, 0, animatedImage(first), coords[0].st, coords[0].stride);
            setTexture(&d, 1, animatedImage(second), coords[1].st, coords[1].stride);
            d.texEnv1 = if (c.r_lightmap.*.integer != 0) c.GL_REPLACE else tess.shader.*.multitextureEnv;
        } else {
            d.source = c.RHI_SRC_STAGE;
            // r_lightmap with the light in the vertexes: without the texture
            const vertex_light = (c.r_vertexLight.*.integer != 0 and c.r_uiFullScreen.*.integer == 0) or
                c.glConfig.hardwareType == c.GLHW_PERMEDIA2;
            const bare = first.vertexLightmap != 0 and vertex_light and c.r_lightmap.*.integer != 0;
            setTexture(&d, 0, if (bare) c.tr.whiteImage else animatedImage(first), coords[0].st, coords[0].stride);
        }
        var light: c.gpuModelLight_t = undefined;
        if (on_gpu) {
            light = calc.modelLight();
            setModelLight(&d, &light);
        }
        setDetail(&d, stage);
        relief.set(&d, stage);
        draw(&d);

        // allow skipping out to show just lightmaps during development
        if (c.r_lightmap.*.integer != 0 and (first.isLightmap != 0 or second.isLightmap != 0 or first.vertexLightmap != 0)) break;
    }
}

// ---- lights and fog --------------------------------------------------------

/// Adds the light of each dynamic light that touches the batch
fn drawDlights() void {
    const n = calc.count();
    var clip_bits: [c.SHADER_MAX_VERTEXES]u8 = undefined;
    var st: [c.SHADER_MAX_VERTEXES][2]f32 = undefined;
    var colors: [c.SHADER_MAX_VERTEXES]calc.Color = undefined;
    var hit: [c.SHADER_MAX_INDEXES]c.glIndex_t = undefined;

    // A vertex that faces away has the strength of the vertex before it, even
    // of the light before: it shows where its triangle has one that doesn't
    var modulate: f32 = 0;
    const backs = c.r_dlightBacks.*.integer != 0;

    const num_lights: usize = cast(usize, @max(c.backEnd.refdef.num_dlights, 0));
    for (0..num_lights) |l| {
        if (tess.dlightBits & @as(c_int, 1) << @truncate(l) == 0) continue;
        const dl = &c.backEnd.refdef.dlights[l];
        const origin = dl.transformed;
        const radius = dl.radius;
        const scale = 1 / radius;
        const light: [3]f32 = .{ dl.color[0] * 255, dl.color[1] * 255, dl.color[2] * 255 };

        for (tess.xyz[0..n], tess.normal[0..n], clip_bits[0..n], st[0..n], colors[0..n]) |v, normal, *clip_bit, *to, *color| {
            const dist: [3]f32 = .{ origin[0] - v[0], origin[1] - v[1], origin[2] - v[2] };
            const s = 0.5 + dist[0] * scale;
            const t = 0.5 + dist[1] * scale;
            var clip: u8 = 0;
            if (!backs and dist[0] * normal[0] + dist[1] * normal[1] + dist[2] * normal[2] < 0) {
                clip = 63;
            } else {
                if (s < 0) clip |= 1 else if (1 < s) clip |= 2;
                if (t < 0) clip |= 4 else if (1 < t) clip |= 8;
                // weaker with height
                if (radius < dist[2]) {
                    clip |= 16;
                    modulate = 0;
                } else if (dist[2] < -radius) {
                    clip |= 32;
                    modulate = 0;
                } else {
                    const up = @abs(dist[2]);
                    modulate = if (up < radius * 0.5) 1 else 2 * (radius - up) * scale;
                }
            }
            to.* = .{ s, t };
            clip_bit.* = clip;
            color.* = calc.toColor(light, modulate, 255);
        }
        c.backEnd.pc.c_dlightVertexes +%= tess.numVertexes;

        // the triangles that are not all on one side of the light
        var num: usize = 0;
        var i: usize = 0;
        while (i < tess.numIndexes) : (i += 3) {
            const tri = tess.indexes[i..][0..3];
            if (clip_bits[tri[0]] & clip_bits[tri[1]] & clip_bits[tri[2]] != 0) continue;
            hit[num..][0..3].* = tri.*;
            num += 3;
        }
        if (num == 0) continue;

        var d = base;
        d.source = c.RHI_SRC_DLIGHT;
        d.entity = 0;
        d.numIndexes = cast(c_int, num);
        d.indexes = &hit;
        d.sameIndexes = newIndexes();
        d.colors = &colors[0];
        setTexture(&d, 0, c.tr.dlightImage, &st[0], @sizeOf([2]f32));
        d.stateBits = states.light(dl.additive != 0);
        draw(&d);
        c.backEnd.pc.c_totalIndexes +%= d.numIndexes;
        c.backEnd.pc.c_dlightIndexes +%= d.numIndexes;
    }
}

/// r_dlightMode 1: the same lights, worked out for each pixel (q3.slang) from
/// its distance and the surface's normal.  It ends softly at the radius,
/// within which the surfaces were looked for.
///
/// Blending can at most double what is there, so a light that is to be
/// brighter (r_dlightBrightness) is drawn up to three times, each time with
/// the same part of it: (1 + x) three times is 1 + the light.
fn drawPixelDlights() void {
    const brightness = @max(@min(c.r_dlightBrightness.*.value, 7), 0);
    if (brightness == 0) return;
    const n = calc.count();
    var outside: [c.SHADER_MAX_VERTEXES]u8 = undefined;
    var normals: [c.SHADER_MAX_VERTEXES]calc.Color = undefined;
    var hit: [c.SHADER_MAX_INDEXES]c.glIndex_t = undefined;

    for (tess.normal[0..n], normals[0..n]) |normal, *to| {
        to[3] = 255;
        for (to[0..3], normal[0..3]) |*b, x| b.* = calc.toByte(@max(@min(x, 1), -1) * 127.5 + 127.5);
    }
    const no_coords = [2]f32{ 0, 0 };

    const num_lights: usize = cast(usize, @max(c.backEnd.refdef.num_dlights, 0));
    for (0..num_lights) |l| {
        if (tess.dlightBits & @as(c_int, 1) << @truncate(l) == 0) continue;
        const dl = &c.backEnd.refdef.dlights[l];
        const reach = dl.radius;

        for (tess.xyz[0..n], outside[0..n]) |v, *sides| {
            sides.* = 0;
            for (0..3) |k| {
                const dist = v[k] - dl.transformed[k];
                if (reach < dist) sides.* |= @as(u8, 1) << @intCast(k) else if (dist < -reach) sides.* |= @as(u8, 8) << @intCast(k);
            }
        }
        c.backEnd.pc.c_dlightVertexes +%= tess.numVertexes;

        // the triangles that are not all on one side of the light
        var num: usize = 0;
        var i: usize = 0;
        while (i < tess.numIndexes) : (i += 3) {
            const tri = tess.indexes[i..][0..3];
            if (outside[tri[0]] & outside[tri[1]] & outside[tri[2]] != 0) continue;
            hit[num..][0..3].* = tri.*;
            num += 3;
        }
        if (num == 0) continue;

        var d = base;
        d.source = c.RHI_SRC_DLIGHT;
        d.entity = 0;
        d.numIndexes = cast(c_int, num);
        d.indexes = &hit;
        d.sameIndexes = newIndexes();
        d.colors = &normals[0];
        const color: [3]f32 = .{ dl.color[0] * brightness, dl.color[1] * brightness, dl.color[2] * brightness };
        const most = @max(color[0], color[1], color[2]);
        const times: c_int = if (dl.additive != 0 or most <= 1) 1 else if (most <= 3) 2 else 3;
        d.color = color ++ [1]f32{1 / cast(f32, times)};
        d.light = dl.transformed ++ [1]f32{1 / reach};
        setTexture(&d, 0, c.tr.whiteImage, &no_coords, 0);
        relief.setLight(&d, tess.shader, &tess.texCoords[0][0], @sizeOf([2][2]f32));
        d.stateBits = states.light(dl.additive != 0);
        for (0..cast(usize, times)) |_| draw(&d);
        c.backEnd.pc.c_totalIndexes +%= d.numIndexes * times;
        c.backEnd.pc.c_dlightIndexes +%= d.numIndexes * times;
    }
}

/// Blends the fog over everything else
fn drawFog() void {
    @memset(calc.colors(), fogColor());
    calc.fogTexCoords(tess.svars.texcoords[0][0..calc.count()]);

    var d = base;
    d.source = c.RHI_SRC_FOG;
    d.entity = 0; // (it is there without)
    d.colors = &tess.svars.colors[0];
    setTexture(&d, 0, c.tr.fogImage, &tess.svars.texcoords[0][0], @sizeOf([2]f32));
    d.stateBits = states.fog(tess.shader);
    draw(&d);
}

fn drawLightsAndFog(not_lit: c_int) void {
    const shader = tess.shader;
    if (tess.dlightBits != 0 and states.takesLights(shader, not_lit)) {
        if (c.r_dlightMode.*.integer != 0) drawPixelDlights() else drawDlights();
    }
    if (tess.fogNum != 0 and shader.*.fogPass != 0) drawFog();
}

// ---- the iterators a shader is drawn by ------------------------------------

export fn RB_StageIteratorGeneric() void {
    calc.deform();
    initDraw(tess.shader.*.polygonOffset);
    if (still.on) return drawStored();
    drawStages();
    drawLightsAndFog(states.generic_not_lit);
}

/// One texture, lit by the entity's light
export fn RB_StageIteratorVertexLitTexture() void {
    initDraw(0);

    const stage = tess.xstages[0];
    var d = base;
    d.source = c.RHI_SRC_VERTEXLIT;
    d.stateBits = stage.*.stateBits;
    const light = calc.modelLight();
    if (c.r_modelLight.*.integer != 0) {
        setModelLight(&d, &light);
    } else {
        calc.diffuseColor();
        d.colors = &tess.svars.colors[0];
    }
    setTexture(&d, 0, animatedImage(&stage.*.bundle[0]), &tess.texCoords[0][0], @sizeOf([2][2]f32));
    draw(&d);
    drawLightsAndFog(0);
}

/// A texture and its lightmap, at once
export fn RB_StageIteratorLightmappedMultitexture() void {
    initDraw(0);

    const stage = tess.xstages[0];
    var d = base;
    d.source = c.RHI_SRC_LIGHTMAPPED;
    d.stateBits = c.GLS_DEFAULT;
    d.colors = &tess.constantColor255[0];
    setTexture(&d, 0, animatedImage(&stage.*.bundle[0]), &tess.texCoords[0][0], @sizeOf([2][2]f32));
    setTexture(&d, 1, animatedImage(&stage.*.bundle[1]), &tess.texCoords[0][1], @sizeOf([2][2]f32));
    d.texEnv1 = if (c.r_lightmap.*.integer != 0) c.GL_REPLACE else c.GL_MODULATE;
    if (still.on) still.from(&d, 0);
    setDetail(&d, stage);
    relief.set(&d, stage);
    draw(&d);
    drawLightsAndFog(0);
}

// ---- debugging, and the end of a batch -------------------------------------

/// r_showtris: the triangles' outlines, over everything
fn drawTris() void {
    initDraw(0);
    var d = base;
    d.source = c.RHI_SRC_TRIS;
    d.stateBits = c.GLS_POLYMODE_LINE | c.GLS_DEPTHMASK_TRUE;
    d.image[0] = c.tr.whiteImage;
    c.rhi.SetDepthRange.?(0, 0);
    draw(&d);
    c.rhi.SetDepthRange.?(0, 1);
}

/// r_shownormals
fn drawNormals() void {
    const lines = struct {
        var xyz: [c.SHADER_MAX_VERTEXES * 2][4]f32 = @splat(@splat(0));
    };
    const white: [4]f32 = @splat(1);
    const n = calc.count();
    for (tess.xyz[0..n], tess.normal[0..n], 0..) |v, normal, i| {
        for (0..3) |k| {
            lines.xyz[i * 2][k] = v[k];
            lines.xyz[i * 2 + 1][k] = v[k] + normal[k] * 2;
        }
    }
    c.rhi.SetDepthRange.?(0, 0); // never occluded
    c.RB_DrawDebugLines(tess.numVertexes, &lines.xyz, &white, c.GLS_DEPTHMASK_TRUE);
    c.rhi.SetDepthRange.?(0, 1);
}

export fn RB_EndSurface() void {
    if (tess.numIndexes == 0) return;

    if (tess.indexes[c.SHADER_MAX_INDEXES - 1] != 0) {
        c.ri.Error.?(c.ERR_DROP, "RB_EndSurface() - SHADER_MAX_INDEXES hit");
        unreachable; // Error doesn't return
    }
    if (tess.xyz[c.SHADER_MAX_VERTEXES - 1][0] != 0) {
        c.ri.Error.?(c.ERR_DROP, "RB_EndSurface() - SHADER_MAX_VERTEXES hit");
        unreachable;
    }

    if (tess.shader == c.tr.shadowShader) {
        c.RB_ShadowTessEnd();
        return;
    }

    // for debugging of sort order issues, stop rendering after a given sort value
    const last_sort = c.r_debugSort.*.integer;
    if (last_sort != 0 and cast(f32, last_sort) < tess.shader.*.sort) return;

    const pc = &c.backEnd.pc;
    pc.c_shaders +%= 1;
    pc.c_vertexes +%= still.count();
    pc.c_indexes +%= tess.numIndexes;
    pc.c_totalIndexes +%= tess.numIndexes *% tess.numPasses;

    tess.currentStageIteratorFunc.?();

    if (c.r_showtris.*.integer != 0) drawTris();
    if (c.r_shownormals.*.integer != 0) drawNormals();

    // so we can tell we don't have any unclosed surfaces
    tess.numIndexes = 0;
}
