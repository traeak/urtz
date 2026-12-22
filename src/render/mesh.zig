//! Adding MD3 models to the scene, ported from code/renderer/tr_mesh.c: the
//! level of detail an entity is drawn at, culling it against the view, the
//! fog it is in and the shader of each of its surfaces. The rest of the
//! renderer (the view, the world's fogs, shaders, skins, lighting, ri) is
//! reached through code/renderer/tr_mesh_glue.c.
//!
//! The same as tr_mesh.c, with these differences:
//!   * a skin number below 0 picks from the surface's shaders counting
//!     from the end (tr_mesh.c read before them: its `%` keeps the sign);
//!   * a level of detail too large for an int (a projection that divides
//!     by 0, say) is clamped like any other; tr_mesh.c's conversion was
//!     undefined, and x86 gave the most detailed level;
//!   * r_lodbias is added without overflowing;
//!   * no more of a skin's surfaces are read than skin_t holds;
//!   * with no world loaded, no fog is looked for (RE_RenderScene refuses
//!     that case before it gets here).
//! What the loader (model.zig) guarantees is relied on: every level of
//! detail is there and has at least lod 0's frames, and surfaces, frames
//! and shader indexes lie inside the model.
const std = @import("std");
const cast = @import("cast").cast;
const md3 = @import("md3.zig");

const MAX_QPATH = 64;
const MD3_MAX_SURFACES = 32;

const PRINT_DEVELOPER = 1;

const RF_THIRD_PERSON = 2;
const RF_DEPTHHACK = 8;
const RF_NOSHADOW = 64;
const RF_SHADOW_PLANE = 256;
const RF_WRAP_FRAMES = 512;
const RDF_NOWORLDMODEL = 1;

pub const CULL_IN: c_int = 0;
pub const CULL_CLIP: c_int = 1;
pub const CULL_OUT: c_int = 2;

/// refEntity_t, from tr_types.h: the first part of trRefEntity_t.
pub const RefEntity = extern struct {
    reType: c_int,
    renderfx: c_int,
    hModel: c_int,
    lightingOrigin: [3]f32,
    shadowPlane: f32,
    axis: [3][3]f32,
    nonNormalizedAxes: c_int,
    origin: [3]f32,
    frame: c_int,
    oldorigin: [3]f32,
    oldframe: c_int,
    backlerp: f32,
    skinNum: c_int,
    customSkin: c_int,
    customShader: c_int,
    shaderRGBA: [4]u8,
    shaderTexCoord: [2]f32,
    shaderTime: f32,
    radius: f32,
    rotation: f32,
};

pub const SkinSurface = extern struct {
    name: [MAX_QPATH]u8,
    shader: ?*Shader,
};

pub const Skin = extern struct {
    name: [MAX_QPATH]u8,
    numSurfaces: c_int,
    surfaces: [MD3_MAX_SURFACES]?*SkinSurface,
};

/// tr_mesh_glue.c's meshView_t.
pub const MeshView = extern struct {
    axis0: [3]f32,
    origin: [3]f32,
    projection: [16]f32,
    isPortal: c_int,
    rdflags: c_int,
    numFogs: c_int,
    lodscale: f32,
    lodbias: c_int,
    shadows: c_int,
    numSkins: c_int,
};

comptime {
    // meshView_t: 29 four-byte fields, so no padding to differ.
    std.debug.assert(@sizeOf(MeshView) == 29 * 4);
}

const Shader = opaque {};

extern fn R_MeshView(v: *MeshView) void;
extern fn R_MeshModel() *md3.Model;
extern fn R_MeshFogBounds(i: c_int) *const [2][3]f32;
extern fn R_MeshCounters() *[6]c_int;
extern fn R_MeshShader(handle: c_int) *Shader;
extern fn R_MeshModelShader(index: c_int) *Shader;
extern fn R_MeshSpecialShader(which: c_int) *Shader;
extern fn R_MeshShaderOpaque(sh: *const Shader) c_int;
extern fn R_MeshShaderIsDefault(sh: *const Shader) c_int;
extern fn R_MeshShaderName(sh: *const Shader) [*:0]const u8;
extern fn R_MeshSkin(handle: c_int) *Skin;
extern fn R_MeshLighting(ent: *RefEntity) void;
extern fn R_MeshPrint(level: c_int, msg: [*:0]const u8) void;
extern fn R_CullLocalPointAndRadius(origin: *const [3]f32, radius: f32) c_int;
extern fn R_CullLocalBox(bounds: *const [2][3]f32) c_int;
extern fn R_AddDrawSurf(surface: *anyopaque, shader: *Shader, fogIndex: c_int, dlightMap: c_int) void;
extern fn RadiusFromBounds(mins: *const [3]f32, maxs: *const [3]f32) f32;

fn print(level: c_int, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch blk: {
        buf[buf.len - 1] = 0;
        break :blk buf[0 .. buf.len - 1 :0];
    };
    R_MeshPrint(level, msg.ptr);
}

fn cstr(s: []const u8) []const u8 {
    return s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len];
}

fn bytes(h: *md3.Md3Header) [*]u8 {
    return @ptrCast(h);
}

fn frameOf(h: *md3.Md3Header, n: c_int) *align(1) md3.Md3Frame {
    const off: usize = cast(usize, @as(i64, h.ofsFrames) + @as(i64, n) * @sizeOf(md3.Md3Frame));
    return @ptrCast(bytes(h) + off);
}

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// The radius's height on screen, 0 when behind the eye; at most 1.
fn projectRadius(v: *const MeshView, r: f32, location: [3]f32) f32 {
    const c = dot(v.axis0, v.origin);
    const dist = dot(v.axis0, location) - c;
    if (dist <= 0) return 0;

    const p = [3]f32{ 0, @abs(r), -dist };
    const m = &v.projection;
    const projected1 = p[0] * m[1] + p[1] * m[5] + p[2] * m[9] + m[13];
    const projected3 = p[0] * m[3] + p[1] * m[7] + p[2] * m[11] + m[15];
    var pr = projected1 / projected3;
    if (1.0 < pr) pr = 1.0;
    return pr;
}

/// (int) of a float, as tr_mesh.c's myftol, with what C left undefined
/// (not a number, or too large) given an answer: 0, or the nearest int.
fn ftol(f: f32) i64 {
    if (std.math.isNan(f)) return 0;
    if (f <= -2147483648.0) return std.math.minInt(c_int);
    if (2147483647.0 <= f) return std.math.maxInt(c_int);
    return cast(i64, f);
}

fn computeLod(v: *const MeshView, model: *md3.Model, ent: *const RefEntity) c_int {
    const n: i64 = model.numLods;
    var lod: i64 = 0;
    if (2 <= n) {
        // multiple LODs exist, so compute projected bounding sphere
        // and use that as a criteria for selecting LOD
        const frame = frameOf(model.md3[0].?, ent.frame);
        const b = frame.bounds;
        const radius = RadiusFromBounds(&b[0], &b[1]);

        var flod: f32 = 0; // object intersects near view plane, e.g. view weapon
        const projected = projectRadius(v, radius, ent.origin);
        if (projected != 0) {
            var lodscale = v.lodscale;
            if (20 < lodscale) lodscale = 20;
            flod = 1.0 - projected * lodscale;
        }
        flod *= cast(f32, model.numLods);
        lod = std.math.clamp(ftol(flod), 0, n - 1);
    }
    lod += v.lodbias;
    if (n <= lod) lod = n - 1;
    if (lod < 0) lod = 0;
    return cast(c_int, lod);
}

/// tr_mesh.c's R_ComputeLOD (exported for the test: nothing else calls it
/// since tr_animation.c went).
export fn R_ComputeLOD(ent: *RefEntity) callconv(.c) c_int {
    var v: MeshView = undefined;
    R_MeshView(&v);
    return computeLod(&v, R_MeshModel(), ent);
}

/// (A model's frames need not be aligned: C is given a copy.)
fn sphereCull(f: *align(1) const md3.Md3Frame) c_int {
    const origin = f.localOrigin;
    return R_CullLocalPointAndRadius(&origin, f.radius);
}

fn cullModel(header: *md3.Md3Header, ent: *const RefEntity) c_int {
    const counts = R_MeshCounters();
    const new = frameOf(header, ent.frame);
    const old = frameOf(header, ent.oldframe);

    // cull bounding sphere ONLY if this is not an upscaled entity
    if (ent.nonNormalizedAxes == 0) {
        if (ent.frame == ent.oldframe) {
            switch (sphereCull(new)) {
                CULL_OUT => {
                    counts[2] += 1;
                    return CULL_OUT;
                },
                CULL_IN => {
                    counts[0] += 1;
                    return CULL_IN;
                },
                CULL_CLIP => counts[1] += 1,
                else => {},
            }
        } else {
            const sphere = sphereCull(new);
            const sphere_old = if (new == old) sphere else sphereCull(old);
            if (sphere == sphere_old) {
                if (sphere == CULL_OUT) {
                    counts[2] += 1;
                    return CULL_OUT;
                } else if (sphere == CULL_IN) {
                    counts[0] += 1;
                    return CULL_IN;
                } else {
                    counts[1] += 1;
                }
            }
        }
    }

    // calculate a bounding box in the current coordinate system
    var bounds: [2][3]f32 = undefined;
    for (0..3) |i| {
        bounds[0][i] = if (old.bounds[0][i] < new.bounds[0][i]) old.bounds[0][i] else new.bounds[0][i];
        bounds[1][i] = if (new.bounds[1][i] < old.bounds[1][i]) old.bounds[1][i] else new.bounds[1][i];
    }
    switch (R_CullLocalBox(&bounds)) {
        CULL_IN => {
            counts[3] += 1;
            return CULL_IN;
        },
        CULL_CLIP => {
            counts[4] += 1;
            return CULL_CLIP;
        },
        else => {
            counts[5] += 1;
            return CULL_OUT;
        },
    }
}

fn computeFogNum(v: *const MeshView, header: *md3.Md3Header, ent: *const RefEntity) c_int {
    if (v.rdflags & RDF_NOWORLDMODEL != 0) return 0;

    // FIXME: non-normalized axis issues
    const frame = frameOf(header, ent.frame);
    const r = frame.radius;
    var o: [3]f32 = undefined;
    for (0..3) |j| o[j] = ent.origin[j] + frame.localOrigin[j];
    var i: c_int = 1;
    fogs: while (i < v.numFogs) : (i += 1) {
        const b = R_MeshFogBounds(i);
        for (0..3) |j| {
            if (b[1][j] <= o[j] - r) continue :fogs;
            if (o[j] + r <= b[0][j]) continue :fogs;
        }
        return i;
    }
    return 0;
}

fn surfaceShader(v: *const MeshView, ent: *const RefEntity, surface: *align(1) md3.Md3Surface) *Shader {
    if (ent.customShader != 0) return R_MeshShader(ent.customShader);

    if (0 < ent.customSkin and ent.customSkin < v.numSkins) {
        const skin = R_MeshSkin(ent.customSkin);
        const default = R_MeshSpecialShader(0);

        // match the surface name to something in the skin file
        var shader = default;
        const n: usize = cast(usize, std.math.clamp(skin.numSurfaces, 0, MD3_MAX_SURFACES));
        const name = cstr(&surface.name);
        for (skin.surfaces[0..n]) |s| {
            // the names have both been lowercased
            if (std.mem.eql(u8, cstr(&s.?.name), name)) {
                shader = s.?.shader.?;
                break;
            }
        }
        if (shader == default) {
            print(PRINT_DEVELOPER, "WARNING: no shader for surface {s} in skin {s}\n", .{ name, cstr(&skin.name) });
        } else if (R_MeshShaderIsDefault(shader) != 0) {
            print(PRINT_DEVELOPER, "WARNING: shader {s} in skin {s} not found\n", .{ std.mem.span(R_MeshShaderName(shader)), cstr(&skin.name) });
        }
        return shader;
    }

    if (surface.numShaders <= 0) return R_MeshSpecialShader(0);

    const base: [*]u8 = @ptrCast(surface);
    const k = @mod(ent.skinNum, surface.numShaders);
    const off: usize = cast(usize, @as(i64, surface.ofsShaders) + @as(i64, k) * @sizeOf(md3.Md3Shader));
    const md3_shader: *align(1) md3.Md3Shader = @ptrCast(base + off);
    return R_MeshModelShader(md3_shader.shaderIndex);
}

export fn R_AddMD3Surfaces(ent: *RefEntity) callconv(.c) void {
    var v: MeshView = undefined;
    R_MeshView(&v);
    const model = R_MeshModel();
    const e = ent;

    // don't add third_person objects if not in a portal
    const personal = e.renderfx & RF_THIRD_PERSON != 0 and v.isPortal == 0;

    const frames = model.md3[0].?.numFrames;
    if (e.renderfx & RF_WRAP_FRAMES != 0) {
        e.frame = @rem(e.frame, frames);
        e.oldframe = @rem(e.oldframe, frames);
    }

    // Validate the frames so there is no chance of a crash.
    // This will write directly into the entity structure, so
    // when the surfaces are rendered, they don't need to be
    // range checked again.
    if (frames <= e.frame or e.frame < 0 or frames <= e.oldframe or e.oldframe < 0) {
        print(PRINT_DEVELOPER, "R_AddMD3Surfaces: no such frame {d} to {d} for '{s}'\n", .{ e.oldframe, e.frame, cstr(&model.name) });
        e.frame = 0;
        e.oldframe = 0;
    }

    const lod = computeLod(&v, model, e);
    const header = model.md3[cast(usize, lod)].?;

    // cull the entire model if merged bounding box of both frames
    // is outside the view frustum.
    if (cullModel(header, e) == CULL_OUT) return;

    // set up lighting now that we know we aren't culled
    if (!personal or 1 < v.shadows) R_MeshLighting(ent);

    // see if we are in a fog volume
    const fog_num = computeFogNum(&v, header, e);

    // draw all surfaces
    var off: usize = cast(usize, header.ofsSurfaces);
    for (0..cast(usize, header.numSurfaces)) |_| {
        const surface: *align(1) md3.Md3Surface = @ptrCast(bytes(header) + off);
        const shader = surfaceShader(&v, e, surface);
        const opaque_ = R_MeshShaderOpaque(shader) != 0;

        // we will add shadows even if the main object isn't visible in the view

        // stencil shadows can't do personal models unless I polyhedron clip
        if (!personal and v.shadows == 2 and fog_num == 0 and e.renderfx & (RF_NOSHADOW | RF_DEPTHHACK) == 0 and opaque_) {
            R_AddDrawSurf(@ptrCast(surface), R_MeshSpecialShader(1), 0, 0);
        }

        // projection shadows work fine with personal models
        if (v.shadows == 3 and fog_num == 0 and e.renderfx & RF_SHADOW_PLANE != 0 and opaque_) {
            R_AddDrawSurf(@ptrCast(surface), R_MeshSpecialShader(2), 0, 0);
        }

        // don't add third_person objects if not viewing through a portal
        if (!personal) R_AddDrawSurf(@ptrCast(surface), shader, fog_num, 0);

        off += cast(usize, surface.ofsEnd);
    }
}
