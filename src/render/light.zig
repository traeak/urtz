//! What lights reach models: the map's light grid and dynamic lights, for an
//! entity as a whole and for the surfaces of moving parts of the map.
//! Replaces code/renderer/tr_light.c, which stays in the tree as the
//! reference of world_test.zig (test/r_world_ref.c).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");

const Vec3 = [3]f32;
const Entity = c.trRefEntity_t;

extern var r_ambientScale: *c.cvar_t;
extern var r_directedScale: *c.cvar_t;
extern var r_debugLight: *c.cvar_t;

/// C's (int) as x86 does it: what doesn't fit, and NaN, is the lowest int.
fn toInt(x: f32) c_int {
    return if (-2147483648.0 <= x and x < 2147483648.0) cast(c_int, x) else std.math.minInt(c_int);
}

fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn scaled(v: Vec3, s: f32) Vec3 {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}

/// v + s * dir
fn along(v: Vec3, s: f32, dir: Vec3) Vec3 {
    return .{ v[0] + dir[0] * s, v[1] + dir[1] * s, v[2] + dir[2] * s };
}

/// The current view's lights
pub fn dlights() []c.dlight_t {
    const n: usize = cast(usize, std.math.clamp(c.tr.refdef.num_dlights, 0, c.MAX_DLIGHTS));
    return if (n == 0) &.{} else c.tr.refdef.dlights[0..n];
}

/// Where lights are in an entity's space, for the front end (below) and the
/// back end (before it lights surfaces)
pub export fn R_TransformDlights(count: c_int, dl: [*c]c.dlight_t, space: *const c.orientationr_t) void {
    if (count <= 0) return;
    for (dl[0..cast(usize, count)]) |*l| {
        const from = sub(l.origin, space.origin);
        for (&l.transformed, space.axis) |*to, axis| to.* = dot(from, axis);
    }
}

/// The lights that reach a moving part of the map, in the current entity's
/// space, one bit for each; its surfaces have them all until they are checked
pub fn dlightBmodel(bmodel: *const c.bmodel_t) c_int {
    const lights = dlights();
    R_TransformDlights(cast(c_int, lights.len), lights.ptr, &c.tr.@"or");

    var mask: u32 = 0;
    for (lights, 0..) |*l, i| {
        for (l.transformed, bmodel.bounds[0], bmodel.bounds[1]) |x, lo, hi| {
            if (l.radius < x - hi or l.radius < lo - x) break;
        } else mask |= @as(u32, 1) << @intCast(i);
    }
    const bits: c_int = @bitCast(mask);
    c.tr.currentEntity.*.needDlights = @intFromBool(mask != 0);

    if (0 < bmodel.numSurfaces) for (bmodel.firstSurface[0..cast(usize, bmodel.numSurfaces)]) |*surf| {
        setLights(surf, bits);
    };
    return bits;
}

/// Gives a surface these lights, if it can be lit.  One that has none and gets
/// none isn't looked at, if that is known of it (at_hand.zig)
pub fn setLights(surf: *c.msurface_t, bits: c_int) void {
    const mark = @as(c_int, 1) << @intCast(c.tr.smpFrame);
    if (surf.face != 0 and bits == 0 and surf.lit & mark == 0) return;
    const to = surfaceLights(surf.data) orelse return;
    if (to.* != bits) to.* = bits;
    surf.lit = if (bits != 0) surf.lit | mark else surf.lit & ~mark;
}

/// Where a surface has its lights, if it can be lit
pub fn surfaceLights(data: [*c]c.surfaceType_t) ?*c_int {
    const frame: usize = cast(usize, c.tr.smpFrame);
    return switch (data.*) {
        c.SF_FACE => &@as(*c.srfSurfaceFace_t, @ptrCast(@alignCast(data))).dlightBits[frame],
        c.SF_GRID => &@as(*c.srfGridMesh_t, @ptrCast(@alignCast(data))).dlightBits[frame],
        c.SF_TRIANGLES => &@as(*c.srfTriangles_t, @ptrCast(@alignCast(data))).dlightBits[frame],
        else => null,
    };
}

// ---- the light of a place --------------------------------------------------

/// Parts that are to be lit alike, or sink into the ground, have a place of
/// their own for it
fn lightOrigin(e: *const c.refEntity_t) Vec3 {
    return if (e.renderfx & c.RF_LIGHTING_ORIGIN != 0) e.lightingOrigin else e.origin;
}

/// From the eight points of the map's light grid around the entity
fn gridLighting(ent: *Entity) void {
    const world = c.tr.world;
    const from = sub(lightOrigin(&ent.e), world.*.lightGridOrigin);
    const bounds = world.*.lightGridBounds;
    var pos: [3]c_int = undefined;
    var frac: Vec3 = undefined;
    for (&pos, &frac, from, world.*.lightGridInverseSize, bounds) |*p, *f, x, inverse, n| {
        const v = x * inverse;
        p.* = toInt(@floor(v));
        f.* = v - cast(f32, p.*);
        p.* = @max(@min(p.*, n - 1), 0);
    }
    const step = [3]usize{ 8, 8 * cast(usize, bounds[0]), 8 * cast(usize, bounds[0]) * cast(usize, bounds[1]) };
    const first = cast(usize, pos[0]) * step[0] + cast(usize, pos[1]) * step[1] + cast(usize, pos[2]) * step[2];

    var ambient: Vec3 = @splat(0);
    var directed: Vec3 = @splat(0);
    var direction: Vec3 = @splat(0);
    var total: f32 = 0;
    corners: for (0..8) |i| {
        var factor: f32 = 1;
        var at = first;
        for (0..3) |j| {
            if (i >> @intCast(j) & 1 != 0) {
                if (bounds[j] - 1 <= pos[j]) continue :corners; // past the grid's end
                factor *= frac[j];
                at += step[j];
            } else {
                factor *= 1 - frac[j];
            }
        }
        const data = world.*.lightGridData[at..][0..8].*;
        if (data[0] | data[1] | data[2] == 0) continue; // in a wall
        total += factor;
        for (&ambient, data[0..3]) |*to, x| to.* += factor * cast(f32, x);
        for (&directed, data[3..6]) |*to, x| to.* += factor * cast(f32, x);

        const quarter = c.FUNCTABLE_SIZE / 4;
        const lng = @as(usize, data[6]) * (c.FUNCTABLE_SIZE / 256);
        const lat = @as(usize, data[7]) * (c.FUNCTABLE_SIZE / 256);
        const sin = &c.tr.sinTable;
        direction = along(direction, factor, .{
            sin[(lat + quarter) & c.FUNCTABLE_MASK] * sin[lng],
            sin[lat] * sin[lng],
            sin[(lng + quarter) & c.FUNCTABLE_MASK],
        });
    }
    // make up for those left out
    if (0 < total and @as(f64, total) < 0.99) {
        total = 1 / total;
        ambient = scaled(ambient, total);
        directed = scaled(directed, total);
    }
    ent.ambientLight = scaled(ambient, r_ambientScale.value);
    ent.directedLight = scaled(directed, r_directedScale.value);
    _ = c.VectorNormalize2(&direction, &ent.lightDir);
}

/// r_debugLight, for the player's weapon
fn logLight(ent: *const Entity) void {
    if (ent.e.renderfx & c.RF_FIRST_PERSON == 0) return;
    const strongest = struct {
        fn f(light: Vec3) c_int {
            const red = toInt(light[0]);
            if (cast(f32, red) < light[1]) return toInt(light[1]);
            if (cast(f32, red) < light[2]) return toInt(light[2]);
            return red;
        }
    }.f;
    c.ri.Printf.?(c.PRINT_ALL, "amb:%i  dir:%i\n", strongest(ent.ambientLight), strongest(ent.directedLight));
}

/// The light of an entity, once for all its surfaces
pub export fn R_SetupEntityLighting(refdef: *const c.trRefdef_t, ent: *Entity) void {
    if (ent.lightingCalculated != 0) return;
    ent.lightingCalculated = c.qtrue;
    const tr = &c.tr;

    // menus have only dynamic lights
    if (refdef.rdflags & c.RDF_NOWORLDMODEL == 0 and tr.world.*.lightGridData != null) {
        gridLighting(ent);
    } else {
        ent.ambientLight = @splat(tr.identityLight * 150);
        ent.directedLight = @splat(tr.identityLight * 150);
        ent.lightDir = tr.sunDirection;
    }
    // everything has some light
    for (&ent.ambientLight) |*x| x.* += tr.identityLight * 32;

    const origin = lightOrigin(&ent.e);
    var light_dir = scaled(ent.lightDir, @sqrt(dot(ent.directedLight, ent.directedLight)));
    if (0 < refdef.num_dlights) for (refdef.dlights[0..cast(usize, refdef.num_dlights)]) |*l| {
        var dir = sub(l.origin, origin);
        const distance = c.VectorNormalize(&dir);
        const near = if (distance < 16) 16 else distance; // or it gets too strong
        const strength = 16 * (l.radius * l.radius) / (near * near);
        ent.directedLight = along(ent.directedLight, strength, l.color);
        light_dir = along(light_dir, strength, dir);
    };

    const most: f32 = cast(f32, tr.identityLightByte);
    for (&ent.ambientLight) |*x| {
        if (most < x.*) x.* = most;
    }
    if (r_debugLight.integer != 0) logLight(ent);

    var bytes: [4]u8 = .{ 0, 0, 0, 255 };
    for (bytes[0..3], ent.ambientLight) |*to, x| to.* = @truncate(@as(c_uint, @bitCast(toInt(x))));
    ent.ambientLightInt = @bitCast(bytes);

    // into the entity's space
    _ = c.VectorNormalize(&light_dir);
    for (&ent.lightDir, ent.e.axis) |*to, axis| to.* = dot(light_dir, axis);
}

/// The grid's light at a point, for the game; false if there is none
pub export fn R_LightForPoint(point: *const Vec3, ambient: *Vec3, directed: *Vec3, dir: *Vec3) c_int {
    if (c.tr.world == null or c.tr.world.*.lightGridData == null) return c.qfalse;
    var ent = std.mem.zeroes(Entity);
    ent.e.origin = point.*;
    gridLighting(&ent);
    ambient.* = ent.ambientLight;
    directed.* = ent.directedLight;
    dir.* = ent.lightDir;
    return c.qtrue;
}
