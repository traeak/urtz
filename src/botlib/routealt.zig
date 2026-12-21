//! The bot library's alternative routes (was code/botlib/be_aas_routealt.c):
//! goals in groups of areas that are on the way from a start to a goal
//! without being on the shortest route, for bots to vary their way.
//!
//! A fault of the C fixed here and in it (the reference of route_test.zig):
//! with room for no goals it wrote one.
const std = @import("std");
const c = @import("botlib_c");
const route = @import("route.zig");

const MidRangeArea = extern struct {
    valid: c_int,
    starttime: c_ushort,
    goaltime: c_ushort,
};

var midrangeareas: [*c]MidRangeArea = null;
var clusterareas: [*c]c_int = null;
var numclusterareas: c_int = 0;

fn idx(i: anytype) usize {
    return @intCast(i);
}

fn w() *c.aas_t {
    return &c.aasworld;
}

fn midrange() []MidRangeArea {
    return midrangeareas[0..idx(w().numareas)];
}

fn area(n: c_int) *c.aas_area_t {
    return &w().areas[0..idx(w().numareas)][idx(n)];
}

/// Takes the mid range areas joined to the area into clusterareas
export fn AAS_AltRoutingFloodCluster_r(areanum: c_int) void {
    clusterareas[0..idx(w().numareas)][idx(numclusterareas)] = areanum;
    numclusterareas += 1;
    // no longer a mid range area
    midrange()[idx(areanum)].valid = c.qfalse;
    // through the faces of the area to the others
    const a = area(areanum);
    var i: c_int = 0;
    while (i < a.numfaces) : (i += 1) {
        const facenum = w().faceindex[0..idx(w().faceindexsize)][idx(a.firstface + i)];
        const face = &w().faces[0..idx(w().numfaces)][@abs(facenum)];
        // the area at the other side
        const otherareanum = if (face.frontarea == areanum) face.backarea else face.frontarea;
        if (otherareanum == 0) continue;
        // not a mid range area
        if (midrange()[idx(otherareanum)].valid == 0) continue;
        AAS_AltRoutingFloodCluster_r(otherareanum);
    }
}

export fn AAS_AlternativeRouteGoals(start: [*c]f32, startareanum: c_int, goal: [*c]f32, goalareanum: c_int, travelflags: c_int, altroutegoals: [*c]c.aas_altroutegoal_t, maxaltroutegoals: c_int, @"type": c_int) c_int {
    _ = goal;
    if (startareanum == 0 or goalareanum == 0) return 0;
    // the travel time towards the goal area
    const goaltraveltime = route.AAS_AreaTravelTimeToGoalArea(startareanum, start, goalareanum, travelflags);
    @memset(midrange(), std.mem.zeroes(MidRangeArea));
    var numaltroutegoals: c_int = 0;
    var nummidrangeareas: c_int = 0;
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        const contents = w().areasettings[0..idx(w().numareasettings)][idx(i)].contents;
        if (@"type" & c.ALTROUTEGOAL_ALL == 0) {
            if (!(@"type" & c.ALTROUTEGOAL_CLUSTERPORTALS != 0 and contents & c.AREACONTENTS_CLUSTERPORTAL != 0)) {
                if (!(@"type" & c.ALTROUTEGOAL_VIEWPORTALS != 0 and contents & c.AREACONTENTS_VIEWPORTAL != 0)) continue;
            }
        }
        // no reachabilities
        if (c.AAS_AreaReachability(i) == 0) continue;
        // from the start area to the area
        const starttime = route.AAS_AreaTravelTimeToGoalArea(startareanum, start, i, travelflags);
        if (starttime == 0) continue;
        // further than the shortest route to the goal
        if (@as(f32, 1.1) * @as(f32, @floatFromInt(goaltraveltime)) < @as(f32, @floatFromInt(starttime))) continue;
        // from the area to the goal area
        const goaltime = route.AAS_AreaTravelTimeToGoalArea(i, null, goalareanum, travelflags);
        if (goaltime == 0) continue;
        if (@as(f32, 0.8) * @as(f32, @floatFromInt(goaltraveltime)) < @as(f32, @floatFromInt(goaltime))) continue;
        // a mid range area
        const m = &midrange()[idx(i)];
        m.valid = c.qtrue;
        m.starttime = @truncate(@as(c_uint, @bitCast(starttime)));
        m.goaltime = @truncate(@as(c_uint, @bitCast(goaltime)));
        c.Log_Write(@constCast("%d midrange area %d"), nummidrangeareas, i);
        nummidrangeareas += 1;
    }
    i = 1;
    while (i < w().numareas) : (i += 1) {
        if (midrange()[idx(i)].valid == 0) continue;
        // no more goals than room for them
        if (maxaltroutegoals <= numaltroutegoals) break;
        // the areas of one group, through which another route could go
        numclusterareas = 0;
        AAS_AltRoutingFloodCluster_r(i);
        const areas = clusterareas[0..idx(numclusterareas)];
        // its 'center' (VectorScale by a double)
        var mid: [3]f32 = .{ 0, 0, 0 };
        for (areas) |a| {
            for (&mid, area(a).center) |*m, v| m.* += v;
        }
        const scale = 1.0 / @as(f64, @floatFromInt(numclusterareas));
        for (&mid) |*m| m.* = @floatCast(@as(f64, m.*) * scale);
        // the area closest to it
        var bestdist: f32 = 999999;
        var bestareanum: c_int = 0;
        for (areas) |a| {
            const cen = area(a).center;
            const dir: [3]f32 = .{ mid[0] - cen[0], mid[1] - cen[1], mid[2] - cen[2] };
            const sum = dir[0] * dir[0] + dir[1] * dir[1] + dir[2] * dir[2];
            const dist: f32 = @floatCast(@sqrt(@as(f64, sum)));
            if (dist < bestdist) {
                bestdist = dist;
                bestareanum = a;
            }
        }
        // a goal for another route
        const g = &altroutegoals[idx(numaltroutegoals)];
        g.origin = area(bestareanum).center;
        g.areanum = bestareanum;
        const best = midrange()[idx(bestareanum)];
        g.starttraveltime = best.starttime;
        g.goaltraveltime = best.goaltime;
        g.extratraveltime = @truncate(@as(c_uint, @bitCast(@as(c_int, best.starttime) + best.goaltime - goaltraveltime)));
        numaltroutegoals += 1;
    }
    return numaltroutegoals;
}

export fn AAS_InitAlternativeRouting() void {
    const numareas = idx(w().numareas);
    if (midrangeareas != null) c.FreeMemory(midrangeareas);
    midrangeareas = @ptrCast(@alignCast(c.GetMemory(@intCast(numareas * @sizeOf(MidRangeArea)))));
    if (clusterareas != null) c.FreeMemory(clusterareas);
    clusterareas = @ptrCast(@alignCast(c.GetMemory(@intCast(numareas * @sizeOf(c_int)))));
}

export fn AAS_ShutdownAlternativeRouting() void {
    if (midrangeareas != null) c.FreeMemory(midrangeareas);
    midrangeareas = null;
    if (clusterareas != null) c.FreeMemory(clusterareas);
    clusterareas = null;
    numclusterareas = 0;
}
