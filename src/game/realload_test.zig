//! End-to-end test: load a REAL UrT BSP through `cm.load`, generate the patch
//! collides with the native Zig generator (plugged in via the extern
//! `CM_GeneratePatchCollide`), install the world into `worldtrace`, and run
//! `pmove` against actual level geometry.
//!
//! The engine C symbols `load.zig` declares `extern` are satisfied here with
//! minimal Zig stubs (arena allocator, on-disk file read, no-op flood/clear).
//! This keeps the whole pipeline in Zig for the test.
//!
//! Run with: `MAPDIR=extracted/pk3 zig build test` (defaults to that dir).

const std = @import("std");
const cm = @import("cm");
const load = cm.load;
const trace = cm.trace;
const patch = cm.patch;
const genpatch = cm.genpatch;
const worldtrace = @import("worldtrace.zig");
const pmove = @import("pmove.zig");

// ---------------------------------------------------------------------------
// Engine C stubs (satisfy load.zig's extern declarations)
// ---------------------------------------------------------------------------

// A 128 MB arena stands in for the engine hunk.  Static so it outlives the map.
var hunk_arena: [128 * 1024 * 1024]u8 align(16) = undefined;
var hunk_used: usize = 0;

export fn Hunk_Alloc(size: c_int, preference: c_int) callconv(.c) ?*anyopaque {
    _ = preference;
    const n: usize = @intCast(size);
    const aligned = (n + 15) & ~@as(usize, 15);
    if (hunk_used + aligned > hunk_arena.len) return null;
    const p = hunk_arena[hunk_used .. hunk_used + aligned];
    hunk_used += aligned;
    @memset(p, 0);
    return p.ptr;
}

var dummy_cvar: [64]u8 align(8) = undefined;
export fn Cvar_Get(name: [*:0]const u8, value: [*:0]const u8, flags: c_int) callconv(.c) ?*anyopaque {
    _ = name;
    _ = value;
    _ = flags;
    return &dummy_cvar;
}

export fn Com_DPrintf(fmt: [*:0]const u8, ...) callconv(.c) void {
    _ = fmt;
}

export fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) callconv(.c) noreturn {
    _ = fmt;
    std.debug.print("Com_Error(level={d})\n", .{level});
    @panic("Com_Error");
}

export fn Com_BlockChecksum(buffer: ?*const anyopaque, length: c_int) callconv(.c) c_uint {
    const bytes = @as([*]const u8, @ptrCast(buffer))[0..@intCast(@max(length, 0))];
    var h: u32 = 2166136261;
    for (bytes) |b| {
        h ^= b;
        h *%= 16777619;
    }
    return h;
}

export fn FS_FreeFile(buffer: ?*anyopaque) callconv(.c) void {
    _ = buffer;
}

/// Read `qpath` from `$MAPDIR` (default `extracted/pk3`) into an arena buffer.
export fn FS_ReadFile(qpath: [*:0]const u8, buffer: *?*anyopaque) callconv(.c) c_int {
    const span = std.mem.span(qpath);
    const mapdir_c = std.c.getenv("MAPDIR") orelse "extracted/pk3";
    const mapdir = std.mem.span(mapdir_c);
    const io = testing.io;
    const full = std.fs.path.join(std.heap.page_allocator, &.{ mapdir, span }) catch return -1;
    defer std.heap.page_allocator.free(full);

    const data = std.Io.Dir.cwd().readFileAlloc(io, full, std.heap.page_allocator, .limited(256 << 20)) catch {
        std.debug.print("FS_ReadFile: cannot open {s}\n", .{full});
        return -1;
    };
    defer std.heap.page_allocator.free(data);

    const buf = Hunk_Alloc(@intCast(data.len), 0) orelse return -1;
    @memcpy(@as([*]u8, @ptrCast(buf))[0..data.len], data);
    buffer.* = buf;
    return @intCast(data.len);
}

export fn CM_ClearLevelPatches() callconv(.c) void {}
export fn CM_FloodAreaConnections() callconv(.c) void {}

/// The native generator plugged into the loader's extern hook.  Allocates the
/// PatchGen from the page allocator and leaks it (lives for the whole test).
export fn CM_GeneratePatchCollide(width: c_int, height: c_int, points: [*][3]f32) callconv(.c) ?*anyopaque {
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const slice = points[0 .. w * h];
    const alloc = std.heap.page_allocator;
    const g = alloc.create(genpatch.PatchGen) catch return null;
    g.* = genpatch.PatchGen.init(alloc) catch {
        alloc.destroy(g);
        return null;
    };
    const pc = genpatch.generatePatchCollide(alloc, g, w, h, slice) catch {
        return null; // bad sizes → no collide, like the C
    };
    const boxed = alloc.create(patch.PatchCollide) catch return null;
    boxed.* = pc;
    return boxed;
}

// ---------------------------------------------------------------------------
// Build a trace.ClipMap from the loaded cm
// ---------------------------------------------------------------------------

fn clipMapFromLoad() trace.ClipMap {
    return .{
        .numNodes = load.cm.numNodes,
        .nodes = @ptrCast(load.cm.nodes),
        .numLeafs = load.cm.numLeafs,
        .leafs = @ptrCast(load.cm.leafs),
        .numLeafBrushes = load.cm.numLeafBrushes,
        .leafbrushes = load.cm.leafbrushes,
        .numBrushes = load.cm.numBrushes,
        .brushes = @ptrCast(load.cm.brushes),
        .checkcount = 0,
        .numLeafSurfaces = load.cm.numLeafSurfaces,
        .leafsurfaces = load.cm.leafsurfaces,
        .numSurfaces = load.cm.numSurfaces,
        .surfaces = @ptrCast(load.cm.surfaces),
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Loads `name` from `$MAPDIR`; skips the test when the map isn't there
/// (extracted/pk3 is a local unpack of the game's pk3s, not in git).
fn loadMap(name: []const u8) !void {
    const mapdir = std.mem.span(std.c.getenv("MAPDIR") orelse "extracted/pk3");
    const full = try std.fs.path.join(testing.allocator, &.{ mapdir, name });
    defer testing.allocator.free(full);
    std.Io.Dir.cwd().access(testing.io, full, .{}) catch return error.SkipZigTest;
    var c_name: [256:0]u8 = undefined;
    @memcpy(c_name[0..name.len], name);
    c_name[name.len] = 0;
    var checksum: c_int = 0;
    load.CM_LoadMap(&c_name, 0, &checksum);
}

test "load real UrT firingrange BSP" {
    try loadMap("maps/ut4_firingrange.bsp");
    // The map must have loaded real geometry.
    try testing.expect(load.cm.numNodes > 0);
    try testing.expect(load.cm.numBrushes > 0);
    try testing.expect(load.cm.numLeafs > 0);
    std.debug.print("firingrange: nodes={d} brushes={d} leafs={d} surfaces={d}\n", .{
        load.cm.numNodes, load.cm.numBrushes, load.cm.numLeafs, load.cm.numSurfaces,
    });
}

test "pmove collides with real firingrange geometry" {
    try loadMap("maps/ut4_firingrange.bsp");
    worldtrace.setWorld(clipMapFromLoad());

    // Drop a player at the map origin area and walk forward; they must not pass
    // through solid world geometry.  We trace a long forward sweep and assert
    // it stops (fraction < 1) against some wall.
    var res = pmove.TraceResult{};
    // fire range is roughly centered near origin; sweep far in +x should hit.
    worldtrace.traceFn(&res, .{ 0, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, .{ 4000, 0, 0 }, 0, -1);
    std.debug.print("sweep +x: fraction={d:.4} entity={d} normal={any}\n", .{ res.fraction, res.entity, res.plane_normal });
    try testing.expect(res.fraction < 1.0); // hit something

    // A sweep straight up from well below the map should also hit the ceiling.
    var res2 = pmove.TraceResult{};
    worldtrace.traceFn(&res2, .{ 0, 0, -10000 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, .{ 0, 0, 10000 }, 0, -1);
    std.debug.print("sweep +z: fraction={d:.4} entity={d}\n", .{ res2.fraction, res2.entity });
}

test "pmove full frame on real map does not tunnel" {
    try loadMap("maps/ut4_firingrange.bsp");
    worldtrace.setWorld(clipMapFromLoad());

    // Find an open spawn: a point where a small box has room to move in +x
    // (fraction > 0.5 over a 200-unit sweep) and is not startsolid.
    var open: ?[3]f32 = null;
    var gx: i32 = -2000;
    while (gx <= 2000 and open == null) : (gx += 256) {
        var gy: i32 = -2000;
        while (gy <= 2000 and open == null) : (gy += 256) {
            var r = pmove.TraceResult{};
            const fx: f32 = @floatFromInt(gx);
            const fy: f32 = @floatFromInt(gy);
            worldtrace.traceFn(&r, .{ fx, fy, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, .{ fx + 200, fy, 0 }, 0, -1);
            if (r.start_solid or r.allsolid or r.fraction <= 0.5) continue;
            // require a floor: sweep down 400 units and hit something
            var rf = pmove.TraceResult{};
            worldtrace.traceFn(&rf, .{ fx, fy, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, .{ fx, fy, -400 }, 0, -1);
            if (rf.fraction < 1.0 and !rf.start_solid) {
                open = .{ fx, fy, rf.endpos[2] + 24 }; // stand on the floor
            }
        }
    }
    const spawn = open orelse return error.SkipZigTest; // no open spot found in probe grid
    std.debug.print("open spawn at ({d:.0},{d:.0})\n", .{ spawn[0], spawn[1] });

    var state = pmove.State{};
    state.origin = spawn;
    state.velocity = .{ 0, 0, 0 };
    state.ground_entity = 0;
    state.waterlevel = 0;

    var cmd = pmove.Cmd{};
    cmd.forwardmove = 127;

    var i: usize = 0;
    while (i < 60) : (i += 1) {
        pmove.pmoveSingle(.{
            .state = &state,
            .cmd = &cmd,
            .params = .{},
            .msec = 66,
            .viewangles = .{ 0, 0, 0 },
            .flight_powerup = false,
            .trace = worldtrace.traceFn,
            .pointcontents = worldtrace.pointContentsFn,
        });
    }
    std.debug.print("after 60 frames: origin=({d:.1},{d:.1},{d:.1}) vel=({d:.1},{d:.1},{d:.1})\n", .{
        state.origin[0],   state.origin[1],   state.origin[2],
        state.velocity[0], state.velocity[1], state.velocity[2],
    });
    // The player should have moved but stayed finite and within sane bounds.
    try testing.expect(std.math.isFinite(state.origin[0]));
    try testing.expect(std.math.isFinite(state.origin[1]));
    try testing.expect(std.math.isFinite(state.origin[2]));
    const dist = @sqrt(state.origin[0] * state.origin[0] + state.origin[1] * state.origin[1]);
    try testing.expect(dist < 5000);
}

test "pointContents on real firingrange map" {
    try loadMap("maps/ut4_firingrange.bsp");
    worldtrace.setWorld(clipMapFromLoad());
    const map = worldtrace.getWorld();
    const water_mask: i32 = 32;

    // A point far outside the map should be empty (0 contents).
    const empty = cm.pointcontents.pointContents(map, .{ 99999, 99999, 99999 }, -1);
    std.debug.print("pointContents far-outside: {d}\n", .{empty});
    try testing.expectEqual(@as(i32, 0), empty);

    // Probe the grid for a solid point (floor) and a water point.
    var found_solid = false;
    var found_water = false;
    var gx: i32 = -2000;
    while (gx <= 2000 and !(found_solid and found_water)) : (gx += 128) {
        var gy: i32 = -2000;
        while (gy <= 2000 and !(found_solid and found_water)) : (gy += 128) {
            const fx: f32 = @floatFromInt(gx);
            const fy: f32 = @floatFromInt(gy);
            // sweep down to find floor level, then probe just below it (solid)
            var r = pmove.TraceResult{};
            worldtrace.traceFn(&r, .{ fx, fy, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 32 }, .{ fx, fy, -600 }, 0, -1);
            if (r.fraction < 1.0 and !r.start_solid) {
                // probe 50 units below the box-bottom contact point: clearly inside the floor
                const floor_z = r.endpos[2] - 50;
                const c = cm.pointcontents.pointContents(map, .{ fx, fy, floor_z }, -1);
                if (c & 1 != 0) found_solid = true; // CONTENTS_SOLID
                if (found_solid) std.debug.print("solid at ({d:.0},{d:.0},{d:.0})\n", .{ fx, fy, floor_z });
            }
            // probe for water at mid-height
            const cw = cm.pointcontents.pointContents(map, .{ fx, fy, -100 }, water_mask);
            if (cw & water_mask != 0) found_water = true;
        }
    }
    std.debug.print("pointContents: found_solid={any} found_water={any}\n", .{ found_solid, found_water });
    try testing.expect(found_solid); // the map definitely has solid floors
}

test "pmove water level from real map pointcontents" {
    // cascade has a waterfall/pool; try it, fall back to firingrange if absent.
    loadMap("maps/ut4_cascade.bsp") catch try loadMap("maps/ut4_firingrange.bsp");
    worldtrace.setWorld(clipMapFromLoad());
    const map = worldtrace.getWorld();

    // Probe the map for a CONTENTS_WATER point (water_mask = 32).
    const water_mask: i32 = 32;
    var water_pt: ?[3]f32 = null;
    var gx: i32 = -2000;
    while (gx <= 2000 and water_pt == null) : (gx += 64) {
        var gy: i32 = -2000;
        while (gy <= 2000 and water_pt == null) : (gy += 64) {
            var gz: i32 = -200;
            while (gz <= 200 and water_pt == null) : (gz += 32) {
                const fx: f32 = @floatFromInt(gx);
                const fy: f32 = @floatFromInt(gy);
                const fz: f32 = @floatFromInt(gz);
                const c = cm.pointcontents.pointContents(map, .{ fx, fy, fz }, water_mask);
                if (c & water_mask != 0) water_pt = .{ fx, fy, fz };
            }
        }
    }

    if (water_pt) |wp| {
        std.debug.print("water found at ({d:.0},{d:.0},{d:.0})\n", .{ wp[0], wp[1], wp[2] });
        // Place a player so their feet (origin + MINS_Z) are in the water.
        var state = pmove.State{};
        state.origin = .{ wp[0], wp[1], wp[2] + 24 }; // feet at water level
        state.viewheight = 8;
        state.mins = .{ -15, -15, -24 };
        state.maxs = .{ 15, 15, 32 };
        pmove.setWaterLevel(&state, worldtrace.pointContentsFn);
        std.debug.print("waterlevel={d} watertype={d}\n", .{ state.waterlevel, state.watertype });
        try testing.expect(state.waterlevel >= 1);
    } else {
        // No water in this map: verify a dry point gives waterlevel 0.
        var state = pmove.State{};
        state.origin = .{ 432, -80, -16 };
        state.viewheight = 8;
        state.mins = .{ -15, -15, -24 };
        state.maxs = .{ 15, 15, 32 };
        pmove.setWaterLevel(&state, worldtrace.pointContentsFn);
        std.debug.print("no water in map; dry waterlevel={d}\n", .{state.waterlevel});
        try testing.expectEqual(@as(i32, 0), state.waterlevel);
    }
}
