//! The bot library's debug drawing (be_aas_debug.c): lines, crosses, arrows,
//! boxes and polygons shown through the engine for bot_developer and the
//! botlib test commands: areas, faces, reachabilities, a flood of a cluster.
//!
//! Faults of the C, fixed here and in the C (tested in aas_test.zig):
//!  - AAS_ShowFace, AAS_ShowFacePolygon, AAS_ShowArea and AAS_ShowAreaPolygons
//!    printed that a face or edge was out of range, then used it.
//!  - AAS_ShowFacePolygon put a face's points in 128 with no bound.
//!  - AAS_DrawPlaneCross and AAS_ShowBoundingBox, with all the debug lines in
//!    use, showed lines they had not been given.
//!  - AAS_FloodAreas never freed what it marked the areas in.
//!  - AAS_ShowReachableAreas took any area number.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

const MAX_DEBUGLINES = 1024;
const MAX_DEBUGPOLYGONS = 8192;

export var debuglines: [MAX_DEBUGLINES]c_int = @splat(0);
export var debuglinevisible: [MAX_DEBUGLINES]c_int = @splat(0);
export var numdebuglines: c_int = 0;
var debugpolygons: [MAX_DEBUGPOLYGONS]c_int = @splat(0);

const Vec = [*c]f32;

fn w() *c.aas_t {
    return &c.aasworld;
}

/// a C array of aasworld's as a Zig one (its items not allowzero)
fn many(p: anytype) [*]@typeInfo(@TypeOf(p)).pointer.child {
    return @ptrCast(p);
}

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

fn at(i: c_int) usize {
    return cast(usize, i);
}

/// abs() of an int as x86 has it: INT_MIN stays INT_MIN
fn iabs(x: c_int) c_int {
    return if (x < 0) 0 -% x else x;
}

fn copy(from: anytype, to: anytype) void {
    to[0] = from[0];
    to[1] = from[1];
    to[2] = from[2];
}

fn ma(v: anytype, s: f32, b: anytype, o: anytype) void {
    o[0] = v[0] + b[0] * s;
    o[1] = v[1] + b[1] * s;
    o[2] = v[2] + b[2] * s;
}

fn vertex(n: c_int) Vec {
    return &many(w().vertexes)[at(n)];
}

export fn AAS_ClearShownPolygons() void {
    for (&debugpolygons) |*p| {
        if (p.* != 0) c.botimport.DebugPolygonDelete.?(p.*);
        p.* = 0;
    }
}

export fn AAS_ShowPolygon(color: c_int, numpoints: c_int, points: [*c]c.vec3_t) void {
    for (&debugpolygons) |*p| {
        if (p.* == 0) {
            p.* = c.botimport.DebugPolygonCreate.?(color, numpoints, points);
            break;
        }
    }
}

export fn AAS_ClearShownDebugLines() void {
    for (&debuglines, &debuglinevisible) |*l, *v| {
        if (l.* == 0) continue;
        c.botimport.DebugLineDelete.?(l.*);
        l.* = 0;
        v.* = c.qfalse;
    }
}

export fn AAS_DebugLine(start: Vec, end: Vec, color: c_int) void {
    for (&debuglines, &debuglinevisible) |*l, *v| {
        if (l.* == 0) {
            l.* = c.botimport.DebugLineCreate.?();
            v.* = c.qfalse;
            numdebuglines += 1;
        }
        if (v.* == 0) {
            c.botimport.DebugLineShow.?(l.*, start, end, color);
            v.* = c.qtrue;
            return;
        }
    }
}

export fn AAS_PermanentLine(start: Vec, end: Vec, color: c_int) void {
    const line = c.botimport.DebugLineCreate.?();
    c.botimport.DebugLineShow.?(line, start, end, color);
}

export fn AAS_DrawPermanentCross(origin: Vec, size: f32, color: c_int) void {
    for (0..3) |i| {
        var start: [3]f32 = undefined;
        var end: [3]f32 = undefined;
        copy(origin, &start);
        start[i] += size;
        copy(origin, &end);
        end[i] -= size;
        AAS_DebugLine(&start, &end, color);
        const debugline = c.botimport.DebugLineCreate.?();
        c.botimport.DebugLineShow.?(debugline, &start, &end, color);
    }
}

/// n lines that are free (made when there are none), now marked shown;
/// false (and none taken) when there aren't that many
fn takeLines(comptime n: usize, lines: *[n]c_int) bool {
    var j: usize = 0;
    var line: usize = 0;
    while (j < n and line < MAX_DEBUGLINES) : (line += 1) {
        if (debuglines[line] == 0) {
            debuglines[line] = c.botimport.DebugLineCreate.?();
            lines[j] = debuglines[line];
            j += 1;
            debuglinevisible[line] = c.qtrue;
            numdebuglines += 1;
        } else if (debuglinevisible[line] == 0) {
            lines[j] = debuglines[line];
            j += 1;
            debuglinevisible[line] = c.qtrue;
        }
    }
    return j == n;
}

export fn AAS_DrawPlaneCross(point: Vec, normal: Vec, dist: f32, @"type": c_int, color: c_int) void {
    var start1: [3]f32 = undefined;
    var end1: [3]f32 = undefined;
    var start2: [3]f32 = undefined;
    var end2: [3]f32 = undefined;
    copy(point, &start1);
    copy(point, &end1);
    copy(point, &start2);
    copy(point, &end2);
    const n0 = at(@mod(@"type", 3));
    const n1 = at(@mod(@"type" + 1, 3));
    const n2 = at(@mod(@"type" + 2, 3));
    start1[n1] -= 6;
    start1[n2] -= 6;
    end1[n1] += 6;
    end1[n2] += 6;
    start2[n1] += 6;
    start2[n2] -= 6;
    end2[n1] -= 6;
    end2[n2] += 6;
    start1[n0] = (dist - (start1[n1] * normal[n1] + start1[n2] * normal[n2])) / normal[n0];
    end1[n0] = (dist - (end1[n1] * normal[n1] + end1[n2] * normal[n2])) / normal[n0];
    start2[n0] = (dist - (start2[n1] * normal[n1] + start2[n2] * normal[n2])) / normal[n0];
    end2[n0] = (dist - (end2[n1] * normal[n1] + end2[n2] * normal[n2])) / normal[n0];
    var lines: [2]c_int = undefined;
    if (!takeLines(2, &lines)) return;
    c.botimport.DebugLineShow.?(lines[0], &start1, &end1, color);
    c.botimport.DebugLineShow.?(lines[1], &start2, &end2, color);
}

export fn AAS_ShowBoundingBox(origin: Vec, mins: Vec, maxs: Vec) void {
    var corners: [8][3]f32 = undefined;
    corners[0] = .{ origin[0] + maxs[0], origin[1] + maxs[1], origin[2] + maxs[2] };
    corners[1] = .{ origin[0] + mins[0], origin[1] + maxs[1], origin[2] + maxs[2] };
    corners[2] = .{ origin[0] + mins[0], origin[1] + mins[1], origin[2] + maxs[2] };
    corners[3] = .{ origin[0] + maxs[0], origin[1] + mins[1], origin[2] + maxs[2] };
    for (0..4) |i| {
        corners[4 + i] = corners[i];
        corners[4 + i][2] = origin[2] + mins[2];
    }
    for (0..4) |i| {
        var lines: [3]c_int = undefined;
        if (!takeLines(3, &lines)) return;
        c.botimport.DebugLineShow.?(lines[0], &corners[i], &corners[(i + 1) & 3], c.LINECOLOR_RED);
        c.botimport.DebugLineShow.?(lines[1], &corners[4 + i], &corners[4 + ((i + 1) & 3)], c.LINECOLOR_RED);
        c.botimport.DebugLineShow.?(lines[2], &corners[i], &corners[4 + i], c.LINECOLOR_RED);
    }
}

fn faceInRange(facenum: c_int) bool {
    if (0 <= facenum and facenum < w().numfaces) return true;
    c.botimport.Print.?(c.PRT_ERROR, str("facenum %d out of range\n"), facenum);
    return false;
}

fn edgeInRange(edgenum: c_int) bool {
    if (0 <= edgenum and edgenum < w().numedges) return true;
    c.botimport.Print.?(c.PRT_ERROR, str("edgenum %d out of range\n"), edgenum);
    return false;
}

export fn AAS_ShowFace(facenum: c_int) void {
    var color: c_int = c.LINECOLOR_YELLOW;
    if (!faceInRange(facenum)) return;
    const face = &many(w().faces)[at(facenum)];
    var i: c_int = 0;
    while (i < face.numedges) : (i += 1) {
        const edgenum = iabs(w().edgeindex[at(face.firstedge + i)]);
        if (!edgeInRange(edgenum)) return;
        const edge = &many(w().edges)[at(edgenum)];
        color = switch (color) {
            c.LINECOLOR_RED => c.LINECOLOR_GREEN,
            c.LINECOLOR_GREEN => c.LINECOLOR_BLUE,
            c.LINECOLOR_BLUE => c.LINECOLOR_YELLOW,
            else => c.LINECOLOR_RED,
        };
        AAS_DebugLine(vertex(edge.v[0]), vertex(edge.v[1]), color);
    }
    const plane = &many(w().planes)[at(face.planenum)];
    const edgenum = iabs(w().edgeindex[at(face.firstedge)]);
    if (!edgeInRange(edgenum)) return;
    const edge = &many(w().edges)[at(edgenum)];
    var start: [3]f32 = undefined;
    var end: [3]f32 = undefined;
    copy(vertex(edge.v[0]), &start);
    ma(&start, 20, plane.normal, &end);
    AAS_DebugLine(&start, &end, c.LINECOLOR_RED);
}

export fn AAS_ShowFacePolygon(facenum: c_int, color: c_int, flip: c_int) void {
    var points: [128]c.vec3_t = undefined;
    var numpoints: usize = 0;
    if (!faceInRange(facenum)) return;
    const face = &many(w().faces)[at(facenum)];
    const n: usize = cast(usize, @max(0, @min(face.numedges, points.len)));
    for (0..n) |k| {
        const i: c_int = cast(c_int, if (flip != 0) at(face.numedges) - 1 - k else k);
        const edgenum = w().edgeindex[at(face.firstedge + i)];
        const edge = &many(w().edges)[at(iabs(edgenum))];
        copy(vertex(edge.v[@intFromBool(edgenum < 0)]), &points[numpoints]);
        numpoints += 1;
    }
    AAS_ShowPolygon(color, cast(c_int, numpoints), &points);
}

/// The area's faces (only those on the ground or a ladder): false when
/// the area is out of range
fn areaInRange(areanum: c_int) bool {
    if (0 <= areanum and areanum < w().numareas) return true;
    c.botimport.Print.?(c.PRT_ERROR, str("area %d out of range [0, %d]\n"), areanum, w().numareas);
    return false;
}

export fn AAS_ShowArea(areanum: c_int, groundfacesonly: c_int) void {
    var areaedges: [MAX_DEBUGLINES]c_int = undefined;
    var numareaedges: usize = 0;
    var color: c_int = 0;
    if (!areaInRange(areanum)) return;
    const area = &many(w().areas)[at(areanum)];
    var i: c_int = 0;
    while (i < area.numfaces) : (i += 1) {
        const facenum = iabs(w().faceindex[at(area.firstface + i)]);
        if (!faceInRange(facenum)) return;
        const face = &many(w().faces)[at(facenum)];
        if (groundfacesonly != 0 and face.faceflags & (c.FACE_GROUND | c.FACE_LADDER) == 0) continue;
        var j: c_int = 0;
        while (j < face.numedges) : (j += 1) {
            const edgenum = iabs(w().edgeindex[at(face.firstedge + j)]);
            if (!edgeInRange(edgenum)) return;
            if (std.mem.indexOfScalar(c_int, areaedges[0..numareaedges], edgenum) == null and numareaedges < MAX_DEBUGLINES) {
                areaedges[numareaedges] = edgenum;
                numareaedges += 1;
            }
        }
    }
    for (areaedges[0..numareaedges]) |edgenum| {
        var line: usize = 0;
        while (line < MAX_DEBUGLINES) : (line += 1) {
            if (debuglines[line] == 0) {
                debuglines[line] = c.botimport.DebugLineCreate.?();
                debuglinevisible[line] = c.qfalse;
                numdebuglines += 1;
            }
            if (debuglinevisible[line] == 0) break;
        }
        if (MAX_DEBUGLINES <= line) return;
        const edge = &many(w().edges)[at(edgenum)];
        color = switch (color) {
            c.LINECOLOR_RED => c.LINECOLOR_BLUE,
            c.LINECOLOR_BLUE => c.LINECOLOR_GREEN,
            c.LINECOLOR_GREEN => c.LINECOLOR_YELLOW,
            else => c.LINECOLOR_RED,
        };
        c.botimport.DebugLineShow.?(debuglines[line], vertex(edge.v[0]), vertex(edge.v[1]), color);
        debuglinevisible[line] = c.qtrue;
    }
}

export fn AAS_ShowAreaPolygons(areanum: c_int, color: c_int, groundfacesonly: c_int) void {
    if (!areaInRange(areanum)) return;
    const area = &many(w().areas)[at(areanum)];
    var i: c_int = 0;
    while (i < area.numfaces) : (i += 1) {
        const facenum = iabs(w().faceindex[at(area.firstface + i)]);
        if (!faceInRange(facenum)) return;
        const face = &many(w().faces)[at(facenum)];
        if (groundfacesonly != 0 and face.faceflags & (c.FACE_GROUND | c.FACE_LADDER) == 0) continue;
        AAS_ShowFacePolygon(facenum, color, @intFromBool(face.frontarea != areanum));
    }
}

export fn AAS_DrawCross(origin: Vec, size: f32, color: c_int) void {
    for (0..3) |i| {
        var start: [3]f32 = undefined;
        var end: [3]f32 = undefined;
        copy(origin, &start);
        start[i] += size;
        copy(origin, &end);
        end[i] -= size;
        AAS_DebugLine(&start, &end, color);
    }
}

export fn AAS_PrintTravelType(traveltype: c_int) void {
    _ = traveltype;
}

export fn AAS_DrawArrow(start: Vec, end: Vec, linecolor: c_int, arrowcolor: c_int) void {
    var dir: [3]f32 = undefined;
    var cross: [3]f32 = undefined;
    var p1: [3]f32 = undefined;
    var p2: [3]f32 = undefined;
    const up = [3]f32{ 0, 0, 1 };
    for (0..3) |i| dir[i] = end[i] - start[i];
    _ = c.VectorNormalize(&dir);
    const dot = dir[0] * up[0] + dir[1] * up[1] + dir[2] * up[2];
    if (0.99 < @as(f64, dot) or @as(f64, dot) < -0.99) {
        cross = .{ 1, 0, 0 };
    } else {
        cross[0] = dir[1] * up[2] - dir[2] * up[1];
        cross[1] = dir[2] * up[0] - dir[0] * up[2];
        cross[2] = dir[0] * up[1] - dir[1] * up[0];
    }
    ma(end, -6, &dir, &p1);
    p2 = p1;
    ma(&p1, 6, &cross, &p1);
    ma(&p2, -6, &cross, &p2);
    AAS_DebugLine(start, end, linecolor);
    AAS_DebugLine(&p1, end, arrowcolor);
    AAS_DebugLine(&p2, end, arrowcolor);
}

/// dir: the horizontal direction from start to end, made a unit
fn flatDir(reach: *const c.aas_reachability_t, dir: *[3]f32) void {
    for (0..3) |i| dir[i] = reach.end[i] - reach.start[i];
    dir[2] = 0;
    _ = c.VectorNormalize(dir);
}

export fn AAS_ShowReachability(reach: *c.aas_reachability_t) void {
    var dir: [3]f32 = undefined;
    var cmdmove: [3]f32 = undefined;
    var velocity: [3]f32 = undefined;
    var speed: f32 = undefined;
    var move: c.aas_clientmove_t = undefined;
    AAS_ShowAreaPolygons(reach.areanum, 5, c.qtrue);
    AAS_DrawArrow(&reach.start, &reach.end, c.LINECOLOR_BLUE, c.LINECOLOR_YELLOW);
    const travel = reach.traveltype & c.TRAVELTYPE_MASK;
    if (travel == c.TRAVEL_JUMP or travel == c.TRAVEL_WALKOFFLEDGE) {
        _ = c.AAS_HorizontalVelocityForJump(c.aassettings.phys_jumpvel, &reach.start, &reach.end, &speed);
        flatDir(reach, &dir);
        for (0..3) |i| velocity[i] = dir[i] * speed;
        cmdmove = .{ 0, 0, c.aassettings.phys_jumpvel };
        _ = c.AAS_PredictClientMovement(&move, -1, &reach.start, c.PRESENCE_NORMAL, c.qtrue, &velocity, &cmdmove, 3, 30, 0.1, c.SE_HITGROUND | c.SE_ENTERWATER | c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE, 0, c.qtrue);
        if (travel == c.TRAVEL_JUMP) {
            c.AAS_JumpReachRunStart(reach, &dir);
            AAS_DrawCross(&dir, 4, c.LINECOLOR_BLUE);
        }
    } else if (travel == c.TRAVEL_ROCKETJUMP) {
        const zvel = c.AAS_RocketJumpZVelocity(&reach.start);
        _ = c.AAS_HorizontalVelocityForJump(zvel, &reach.start, &reach.end, &speed);
        flatDir(reach, &dir);
        for (0..3) |i| cmdmove[i] = dir[i] * speed;
        velocity = .{ 0, 0, zvel };
        _ = c.AAS_PredictClientMovement(&move, -1, &reach.start, c.PRESENCE_NORMAL, c.qtrue, &velocity, &cmdmove, 30, 30, 0.1, c.SE_ENTERWATER | c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE | c.SE_TOUCHJUMPPAD | c.SE_HITGROUNDAREA, reach.areanum, c.qtrue);
    } else if (travel == c.TRAVEL_JUMPPAD) {
        cmdmove = .{ 0, 0, 0 };
        flatDir(reach, &dir);
        const horizontal: f32 = cast(f32, reach.edgenum);
        for (0..3) |i| velocity[i] = dir[i] * horizontal;
        velocity[2] = cast(f32, reach.facenum);
        _ = c.AAS_PredictClientMovement(&move, -1, &reach.start, c.PRESENCE_NORMAL, c.qtrue, &velocity, &cmdmove, 30, 30, 0.1, c.SE_ENTERWATER | c.SE_ENTERSLIME | c.SE_ENTERLAVA | c.SE_HITGROUNDDAMAGE | c.SE_TOUCHJUMPPAD | c.SE_HITGROUNDAREA, reach.areanum, c.qtrue);
    }
}

var shown_reach: c.aas_reachability_t = std.mem.zeroes(c.aas_reachability_t);
var shown_index: c_int = 0;
var shown_lastareanum: c_int = 0;
var shown_lasttime: f32 = 0;

export fn AAS_ShowReachableAreas(areanum: c_int) void {
    if (areanum != shown_lastareanum) {
        shown_index = 0;
        shown_lastareanum = areanum;
    }
    if (areanum < 0 or w().numareasettings <= areanum) return;
    const s = &many(w().areasettings)[at(areanum)];
    if (s.numreachableareas == 0) return;
    if (s.numreachableareas <= shown_index) shown_index = 0;
    if (1.5 < c.AAS_Time() - shown_lasttime) {
        shown_reach = w().reachability[at(s.firstreachablearea + shown_index)];
        shown_index += 1;
        shown_lasttime = c.AAS_Time();
        AAS_PrintTravelType(shown_reach.traveltype & c.TRAVELTYPE_MASK);
        c.botimport.Print.?(c.PRT_MESSAGE, str("\n"));
    }
    AAS_ShowReachability(&shown_reach);
}

export fn AAS_FloodAreas_r(areanum: c_int, cluster: c_int, done: [*c]c_int) void {
    AAS_ShowAreaPolygons(areanum, 1, c.qtrue);
    const area = &many(w().areas)[at(areanum)];
    const s = &many(w().areasettings)[at(areanum)];
    var i: c_int = 0;
    while (i < area.numfaces) : (i += 1) {
        const face = &many(w().faces)[at(iabs(w().faceindex[at(area.firstface + i)]))];
        const next = if (face.frontarea == areanum) face.backarea else face.frontarea;
        floodTo(next, cluster, done);
    }
    i = 0;
    while (i < s.numreachableareas) : (i += 1) {
        floodTo(w().reachability[at(s.firstreachablearea + i)].areanum, cluster, done);
    }
}

fn floodTo(next: c_int, cluster: c_int, done: [*c]c_int) void {
    if (next == 0) return;
    if (done[at(next)] != 0) return;
    done[at(next)] = c.qtrue;
    if (w().areasettings[at(next)].contents & c.AREACONTENTS_VIEWPORTAL != 0) return;
    if (c.AAS_AreaCluster(next) != cluster) return;
    AAS_FloodAreas_r(next, cluster, done);
}

export fn AAS_FloodAreas(origin: Vec) void {
    const n: c_ulong = @bitCast(@as(c_long, w().numareas));
    const done: [*c]c_int = @ptrCast(@alignCast(c.GetClearedMemory(n *% @sizeOf(c_int))));
    const areanum = c.AAS_PointAreaNum(origin);
    const cluster = c.AAS_AreaCluster(areanum);
    AAS_FloodAreas_r(areanum, cluster, done);
    c.FreeMemory(done);
}
