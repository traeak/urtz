//! Flares: the glare of bright lights, in the eye of the viewer.  They have
//! nearly the same size on the screen at any distance, but get weaker, and fade
//! in and out as something gets in front of them; so they are remembered from
//! frame to frame, for each view (the world, a mirror).  Whether one is seen,
//! the depth buffer tells after the view is drawn.  Replaces
//! code/renderer/tr_flares.c, which stays in the tree as the reference of
//! sky_test.zig (test/r_sky_ref.c).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");

const Vec3 = [3]f32;
const tess = &c.tess;
const backEnd = &c.backEnd;

const Flare = struct {
    next: ?*Flare = null,
    /// The view it belongs to, and what shines
    surface: ?*anyopaque = null,
    scene: c_int = 0,
    in_portal: c.qboolean = 0,

    added_frame: c_int = 0,
    fog: c_int = 0,
    origin: Vec3 = @splat(0),
    color: Vec3 = @splat(0),
    window: [2]c_int = .{ 0, 0 },
    eye_z: f32 = 0,

    /// Since when it has been seen, or not
    visible: bool = false,
    fade_time: c_int = 0,
    /// Nothing is in front of it now
    clear: bool = false,
    intensity: f32 = 0,

    fn ofThisView(f: *const Flare) bool {
        const view = &backEnd.viewParms;
        return f.scene == view.frameSceneNum and f.in_portal == view.isPortal;
    }

    /// For the depth test, whose answers come some frames later: by then it may
    /// have been taken out and made again, as each one is that isn't seen
    fn id(f: *const Flare) u32 {
        const Of = extern struct { surface: usize, scene: c_int, in_portal: c.qboolean };
        const of: Of = .{ .surface = @intFromPtr(f.surface), .scene = f.scene, .in_portal = f.in_portal };
        return @truncate(std.hash.Wyhash.hash(0, std.mem.asBytes(&of)));
    }

    /// The surface isn't there any more
    fn old(f: *const Flare) bool {
        return f.added_frame < backEnd.viewParms.frameCount -% 1;
    }
};

const max_flares = 128;
var flares: [max_flares]Flare = @splat(.{});
var active: ?*Flare = null;
/// None before the first map
var free: ?*Flare = null;

/// How fast they get weaker with the distance (r_flareCoeff)
var falloff: c_int = 0;

/// C's (int) of a float as x86 does it
fn toInt(x: f32) c_int {
    if (!(-2147483648.0 <= x and x < 2147483648.0)) return std.math.minInt(c_int);
    return cast(c_int, x);
}

inline fn float(n: c_int) f32 {
    return cast(f32, n);
}

/// A new map
pub export fn R_ClearFlares() void {
    active = null;
    free = null;
    for (&flares) |*f| {
        f.* = .{ .next = free };
        free = f;
    }
}

/// A surface that shines is in the view
pub export fn RB_AddFlare(surface: ?*anyopaque, fog: c_int, point: *const Vec3, color: *const Vec3, normal: ?*const Vec3) void {
    const view = &backEnd.viewParms;
    backEnd.pc.c_flareAdds +%= 1;

    // weaker as it turns away from the viewer, and none from behind
    var facing: f32 = 1;
    if (normal) |n| if (n[0] != 0 or n[1] != 0 or n[2] != 0) {
        const o = view.@"or".origin;
        var to_viewer: Vec3 = .{ o[0] - point[0], o[1] - point[1], o[2] - point[2] };
        c.VectorNormalizeFast(&to_viewer);
        facing = to_viewer[0] * n[0] + to_viewer[1] * n[1] + to_viewer[2] * n[2];
        if (facing < 0) return;
    };

    var eye: [4]f32 = undefined;
    var clip: [4]f32 = undefined;
    c.R_TransformModelToClip(point, &backEnd.@"or".modelMatrix, &view.projectionMatrix, &eye, &clip);
    for (clip[0..3]) |x| {
        if (clip[3] <= x or x <= -clip[3]) return; // not on the screen
    }
    var normalized: [4]f32 = undefined;
    var window: [4]f32 = undefined;
    c.R_TransformClipToWindow(&clip, view, &normalized, &window);
    // (by rounding)
    if (window[0] < 0 or float(view.viewportWidth) <= window[0] or
        window[1] < 0 or float(view.viewportHeight) <= window[1]) return;

    const f = find(surface) orelse create(surface) orelse return;
    if (f.added_frame != view.frameCount -% 1) {
        f.visible = false;
        f.fade_time = backEnd.refdef.time -% 2000;
    }
    f.added_frame = view.frameCount;
    f.fog = fog;
    f.origin = point.*;
    f.color = .{ color[0] * facing, color[1] * facing, color[2] * facing };
    f.window = .{ toInt(float(view.viewportX) + window[0]), toInt(float(view.viewportY) + window[1]) };
    f.eye_z = eye[2];
}

fn find(surface: ?*anyopaque) ?*Flare {
    var it = active;
    while (it) |f| : (it = f.next) {
        if (f.surface == surface and f.ofThisView()) return f;
    }
    return null;
}

fn create(surface: ?*anyopaque) ?*Flare {
    const f = free orelse return null;
    free = f.next;
    f.next = active;
    active = f;
    f.surface = surface;
    f.scene = backEnd.viewParms.frameSceneNum;
    f.in_portal = backEnd.viewParms.isPortal;
    f.added_frame = -1;
    return f;
}

/// Finds out which flares of this view have something in front of them, or had
/// a frame or two ago.  All at once, as each time is a pass of its own
fn testDepth() void {
    const m = &backEnd.viewParms.projectionMatrix;
    var tested: [max_flares]*Flare = undefined;
    var places: [max_flares]c.rhiDepthTest_t = undefined;
    var n: usize = 0;
    var it = active;
    while (it) |f| : (it = f.next) {
        if (f.old() or !f.ofThisView()) continue;
        // what is up to 24 units in front of it doesn't hide it
        f.clear = true;
        const dist = -f.eye_z - 24;
        if (dist <= 0) continue;
        const depth = ((m[14] - m[10] * dist) / dist + 1) * 0.5;
        if (depth <= 0) continue; // nothing is drawn that close
        places[n] = .{ .x = f.window[0], .y = f.window[1], .depth = if (depth < 1) depth else 1, .id = f.id() };
        tested[n] = f;
        n += 1;
    }
    if (n == 0) return;
    var visible: [max_flares]c.qboolean = undefined;
    c.rhi.TestDepth.?(cast(c_int, n), &places, &visible);
    for (tested[0..n], visible[0..n]) |f, seen| f.clear = seen != 0;
}

fn fade(f: *Flare) void {
    backEnd.pc.c_flareTests +%= 1;
    const time = backEnd.refdef.time;
    if (f.clear != f.visible) {
        f.visible = f.clear;
        f.fade_time = time -% 1;
    }
    const part = float(time -% f.fade_time) / 1000.0 * c.r_flareFade.*.value;
    const intensity = if (f.visible) part else 1 - part;
    f.intensity = if (intensity < 0) 0 else if (1 < intensity) 1 else intensity;
}

/// What is too bright is as bright as it gets
fn toByte(x: f32) u8 {
    return cast(u8, std.math.clamp(toInt(x), 0, 255));
}

fn draw(f: *const Flare) void {
    backEnd.pc.c_flareRenders +%= 1;

    const distance = if (-1 < f.eye_z) 1 else -f.eye_z;
    const size = float(backEnd.viewParms.viewportWidth) * (c.r_flareSize.*.value / 640.0 + 8 / distance);
    // the part of all directions from the light that the flare takes on the
    // screen; 1 at no distance
    const coeff = float(falloff);
    const factor: f32 = cast(f32, @as(f64, distance) + @as(f64, size) * @sqrt(cast(f64, falloff)));
    const intensity = f.intensity * (coeff * size * size / (factor * factor));

    var in_fog: [4]u8 = @splat(255);
    if (c.tr.world != null and f.fog < c.tr.world.*.numfogs) {
        tess.numVertexes = 1;
        tess.xyz[0][0..3].* = f.origin;
        tess.fogNum = f.fog;
        c.RB_CalcModulateColorsByFog(&in_fog);
        if (in_fog[0] == 0 and in_fog[1] == 0 and in_fog[2] == 0) return;
    }
    var color: [4]u8 = @splat(255);
    for (color[0..3], f.color, in_fog[0..3]) |*to, x, fog| to.* = toByte(x * intensity * cast(f32, fog));

    c.RB_BeginSurface(c.tr.flareShader, f.fog);
    const x = float(f.window[0]);
    const y = float(f.window[1]);
    tess.xyz[0][0..3].* = .{ x - size, y - size, 0 };
    tess.xyz[1][0..3].* = .{ x - size, y + size, 0 };
    tess.xyz[2][0..3].* = .{ x + size, y + size, 0 };
    tess.xyz[3][0..3].* = .{ x + size, y - size, 0 };
    for (tess.texCoords[0..4], [4][2]f32{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 } }) |*st, corner| st[0] = corner;
    tess.vertexColors[0..4].* = @splat(color);
    tess.indexes[0..6].* = .{ 0, 1, 2, 0, 2, 3 };
    tess.numVertexes = 4;
    tess.numIndexes = 6;
    c.RB_EndSurface();
}

/// After each view, above it.  (Better would be after all of them, but the
/// next view clears the depth buffer.  So something in front of a mirror
/// doesn't dim the flares in it)
pub export fn RB_RenderFlares() void {
    if (c.r_flares.*.integer == 0) return;
    if (c.r_flareCoeff.*.modified != 0) {
        const wanted = c.r_flareCoeff.*.value;
        falloff = if (wanted == 0) comptime std.fmt.parseInt(c_int, c.FLARE_STDCOEFF, 10) catch unreachable else toInt(wanted);
        c.r_flareCoeff.*.modified = c.qfalse;
    }

    // no entity has a part in this
    backEnd.currentEntity = &c.tr.worldEntity;
    backEnd.@"or" = backEnd.viewParms.world;
    testDepth();

    var any = false;
    var link = &active;
    while (link.*) |f| {
        const mine = f.ofThisView();
        f.intensity = 0;
        if (mine and !f.old()) fade(f);
        if (f.intensity != 0) any = true;
        // out go the old ones and those that have faded out
        if (f.old() or (mine and f.intensity == 0)) {
            link.* = f.next;
            f.next = free;
            free = f;
        } else link = &f.next;
    }
    if (!any) return;

    // the pixels of the view
    const view = &backEnd.viewParms;
    const w = float(view.viewportWidth);
    const h = float(view.viewportHeight);
    if (view.isPortal != 0) c.rhi.SetClipPlane.?(null);
    c.rhi.SetProjection.?(&[16]f32{
        2 / w,                                0,                                    0,              0,
        0,                                    2 / h,                                0,              0,
        0,                                    0,                                    -1.0 / 99999.0, 0,
        -(2 * float(view.viewportX) + w) / w, -(2 * float(view.viewportY) + h) / h, 0,              1,
    });
    c.rhi.SetModelView.?(&[16]f32{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    });
    var it = active;
    while (it) |f| : (it = f.next) {
        if (f.ofThisView() and f.intensity != 0) draw(f);
    }
    c.rhi.SetProjection.?(&view.projectionMatrix);
    c.rhi.SetModelView.?(&view.world.modelMatrix);
}
