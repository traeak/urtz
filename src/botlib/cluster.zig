//! The bot library's AAS clustering (be_aas_cluster.c): areas the bots can
//! walk between are grouped into clusters, split at portal areas (doors,
//! narrow ways, found from the areas' faces, or set in the map), and every
//! area numbered within its cluster for the routing's tables.
//!
//! Faults of the C, fixed here and in the C (tested in aas_test.zig):
//!  - AAS_CheckAreaForPossiblePortals kept the faces on either side of a
//!    possible portal in arrays of 1024 on the stack with no bound: a big
//!    enough group of areas wrote past them.  More faces than that is no
//!    portal now.
//!  - AAS_InitClustering tried again for ever when the clusters could not be
//!    found for a reason that taking a portal away does not change (an area
//!    out of range, a cluster running into another, too many clusters): the
//!    server hung loading the map.  It gives up now, and the AAS is unloaded.
//!  - its memory/CPU figure overflowed an int on a big map (it wraps now).

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

const AAS_MAX_PORTALS = 65536;
const AAS_MAX_PORTALINDEXSIZE = 65536;
const AAS_MAX_CLUSTERS = 65536;
const MAX_PORTALAREAS = 1024;

/// the faces don't flood a cluster, only the reachabilities
const nofaceflood = true;

/// a portal was taken away while the clusters were looked for
var portal_removed = false;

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

fn settings(areanum: c_int) *c.aas_areasettings_t {
    return &many(w().areasettings)[at(areanum)];
}

fn faceOf(area: *const c.aas_area_t, i: c_int) *c.aas_face_t {
    return &many(w().faces)[at(iabs(w().faceindex[at(area.firstface + i)]))];
}

fn reachOf(areanum: c_int, i: c_int) *c.aas_reachability_t {
    return &many(w().reachability)[at(settings(areanum).firstreachablearea + i)];
}

fn isPortal(areanum: c_int) bool {
    return settings(areanum).contents & c.AREACONTENTS_CLUSTERPORTAL != 0;
}

export fn AAS_RemoveClusterAreas() void {
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) settings(i).cluster = 0;
}

export fn AAS_ClearCluster(clusternum: c_int) void {
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        if (settings(i).cluster == clusternum) settings(i).cluster = 0;
    }
}

export fn AAS_RemovePortalsClusterReference(clusternum: c_int) void {
    var p: c_int = 1;
    while (p < w().numportals) : (p += 1) {
        const portal = &many(w().portals)[at(p)];
        if (portal.frontcluster == clusternum) portal.frontcluster = 0;
        if (portal.backcluster == clusternum) portal.backcluster = 0;
    }
}

export fn AAS_UpdatePortal(areanum: c_int, clusternum: c_int) c_int {
    var portalnum: c_int = 1;
    while (portalnum < w().numportals) : (portalnum += 1) {
        if (w().portals[at(portalnum)].areanum == areanum) break;
    }
    if (portalnum == w().numportals) {
        c.AAS_Error(str("no portal of area %d"), areanum);
        return c.qtrue;
    }
    const portal = &many(w().portals)[at(portalnum)];
    if (portal.frontcluster == clusternum) return c.qtrue;
    if (portal.backcluster == clusternum) return c.qtrue;
    if (portal.frontcluster == 0) {
        portal.frontcluster = clusternum;
    } else if (portal.backcluster == 0) {
        portal.backcluster = clusternum;
    } else {
        settings(areanum).contents &= ~@as(c_int, c.AREACONTENTS_CLUSTERPORTAL);
        portal_removed = true;
        c.Log_Write(str("portal area %d is seperating more than two clusters\r\n"), areanum);
        return c.qfalse;
    }
    if (AAS_MAX_PORTALINDEXSIZE <= w().portalindexsize) {
        c.AAS_Error(str("AAS_MAX_PORTALINDEXSIZE"));
        return c.qtrue;
    }
    settings(areanum).cluster = -portalnum;
    const cluster = &many(w().clusters)[at(clusternum)];
    w().portalindex[at(cluster.firstportal + cluster.numportals)] = portalnum;
    w().portalindexsize += 1;
    cluster.numportals += 1;
    return c.qtrue;
}

export fn AAS_FloodClusterAreas_r(areanum: c_int, clusternum: c_int) c_int {
    if (areanum <= 0 or w().numareas <= areanum) {
        c.AAS_Error(str("AAS_FloodClusterAreas_r: areanum out of range"));
        return c.qfalse;
    }
    const s = settings(areanum);
    if (0 < s.cluster) {
        if (s.cluster == clusternum) return c.qtrue;
        c.AAS_Error(str("cluster %d touched cluster %d at area %d\r\n"), clusternum, s.cluster, areanum);
        return c.qfalse;
    }
    if (isPortal(areanum)) return AAS_UpdatePortal(areanum, clusternum);
    s.cluster = clusternum;
    s.clusterareanum = w().clusters[at(clusternum)].numareas;
    w().clusters[at(clusternum)].numareas += 1;
    if (!nofaceflood) {
        const area = &many(w().areas)[at(areanum)];
        var i: c_int = 0;
        while (i < area.numfaces) : (i += 1) {
            const face = faceOf(area, i);
            const other = if (face.frontarea == areanum) face.backarea else face.frontarea;
            if (other != 0 and AAS_FloodClusterAreas_r(other, clusternum) == 0) return c.qfalse;
        }
    }
    var i: c_int = 0;
    while (i < s.numreachableareas) : (i += 1) {
        const next = reachOf(areanum, i).areanum;
        if (next == 0) continue;
        if (AAS_FloodClusterAreas_r(next, clusternum) == 0) return c.qfalse;
    }
    return c.qtrue;
}

export fn AAS_FloodClusterAreasUsingReachabilities(clusternum: c_int) c_int {
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        if (settings(i).cluster != 0) continue;
        if (isPortal(i)) continue;
        var j: c_int = 0;
        while (j < settings(i).numreachableareas) : (j += 1) {
            const areanum = reachOf(i, j).areanum;
            if (isPortal(areanum)) continue;
            if (settings(areanum).cluster != 0) {
                if (AAS_FloodClusterAreas_r(i, clusternum) == 0) return c.qfalse;
                i = 0;
                break;
            }
        }
    }
    return c.qtrue;
}

export fn AAS_NumberClusterPortals(clusternum: c_int) void {
    const cluster = &many(w().clusters)[at(clusternum)];
    var i: c_int = 0;
    while (i < cluster.numportals) : (i += 1) {
        const portal = &many(w().portals)[at(w().portalindex[at(cluster.firstportal + i)])];
        const side: usize = if (portal.frontcluster == clusternum) 0 else 1;
        portal.clusterareanum[side] = cluster.numareas;
        cluster.numareas += 1;
    }
}

/// The cluster's portals that have reachabilities (or not) numbered on
fn numberPortals(clusternum: c_int, with: bool) void {
    const cluster = &many(w().clusters)[at(clusternum)];
    var i: c_int = 0;
    while (i < cluster.numportals) : (i += 1) {
        const portal = &many(w().portals)[at(w().portalindex[at(cluster.firstportal + i)])];
        if ((c.AAS_AreaReachability(portal.areanum) != 0) != with) continue;
        const side: usize = if (portal.frontcluster == clusternum) 0 else 1;
        portal.clusterareanum[side] = cluster.numareas;
        cluster.numareas += 1;
        if (with) cluster.numreachabilityareas += 1;
    }
}

/// The cluster's areas that have reachabilities (or not) numbered on
fn numberAreas(clusternum: c_int, with: bool) void {
    const cluster = &many(w().clusters)[at(clusternum)];
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        if (settings(i).cluster != clusternum) continue;
        if ((c.AAS_AreaReachability(i) != 0) != with) continue;
        settings(i).clusterareanum = cluster.numareas;
        cluster.numareas += 1;
        if (with) cluster.numreachabilityareas += 1;
    }
}

export fn AAS_NumberClusterAreas(clusternum: c_int) void {
    w().clusters[at(clusternum)].numareas = 0;
    w().clusters[at(clusternum)].numreachabilityareas = 0;
    numberAreas(clusternum, true);
    numberPortals(clusternum, true);
    numberAreas(clusternum, false);
    numberPortals(clusternum, false);
}

export fn AAS_FindClusters() c_int {
    AAS_RemoveClusterAreas();
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        if (settings(i).cluster != 0) continue;
        if (nofaceflood and settings(i).numreachableareas == 0) continue;
        if (isPortal(i)) continue;
        if (AAS_MAX_CLUSTERS <= w().numclusters) {
            c.AAS_Error(str("AAS_MAX_CLUSTERS"));
            return c.qfalse;
        }
        const cluster = &many(w().clusters)[at(w().numclusters)];
        cluster.numareas = 0;
        cluster.numreachabilityareas = 0;
        cluster.firstportal = w().portalindexsize;
        cluster.numportals = 0;
        if (AAS_FloodClusterAreas_r(i, w().numclusters) == 0) return c.qfalse;
        if (AAS_FloodClusterAreasUsingReachabilities(w().numclusters) == 0) return c.qfalse;
        AAS_NumberClusterAreas(w().numclusters);
        w().numclusters += 1;
    }
    return c.qtrue;
}

export fn AAS_CreatePortals() void {
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        if (!isPortal(i)) continue;
        if (AAS_MAX_PORTALS <= w().numportals) {
            c.AAS_Error(str("AAS_MAX_PORTALS"));
            return;
        }
        const portal = &many(w().portals)[at(w().numportals)];
        portal.areanum = i;
        portal.frontcluster = 0;
        portal.backcluster = 0;
        w().numportals += 1;
    }
}

export fn AAS_ConnectedAreas_r(areanums: [*c]c_int, numareas: c_int, connectedareas: [*c]c_int, curarea: c_int) void {
    connectedareas[at(curarea)] = c.qtrue;
    const cur = areanums[at(curarea)];
    const area = &many(w().areas)[at(cur)];
    var i: c_int = 0;
    while (i < area.numfaces) : (i += 1) {
        const face = faceOf(area, i);
        if (face.faceflags & c.FACE_SOLID != 0) continue;
        const other = if (face.frontarea != cur) face.frontarea else face.backarea;
        var j: c_int = 0;
        while (j < numareas) : (j += 1) {
            if (areanums[at(j)] == other) break;
        }
        if (j == numareas) continue;
        if (connectedareas[at(j)] != 0) continue;
        AAS_ConnectedAreas_r(areanums, numareas, connectedareas, j);
    }
}

export fn AAS_ConnectedAreas(areanums: [*c]c_int, numareas: c_int) c.qboolean {
    var connectedareas: [MAX_PORTALAREAS]c_int = @splat(0);
    if (numareas < 1) return c.qfalse;
    if (numareas == 1) return c.qtrue;
    AAS_ConnectedAreas_r(areanums, numareas, &connectedareas, 0);
    for (connectedareas[0..at(numareas)]) |done| {
        if (done == 0) return c.qfalse;
    }
    return c.qtrue;
}

export fn AAS_GetAdjacentAreasWithLessPresenceTypes_r(areanums: [*c]c_int, numareas_in: c_int, curareanum: c_int) c_int {
    var numareas = numareas_in;
    areanums[at(numareas)] = curareanum;
    numareas += 1;
    const area = &many(w().areas)[at(curareanum)];
    const presencetype = settings(curareanum).presencetype;
    var i: c_int = 0;
    while (i < area.numfaces) : (i += 1) {
        const face = faceOf(area, i);
        if (face.faceflags & c.FACE_SOLID != 0) continue;
        const other = if (face.frontarea != curareanum) face.frontarea else face.backarea;
        const otherpresencetype = settings(other).presencetype;
        if (presencetype & ~otherpresencetype == 0 or otherpresencetype & ~presencetype != 0) continue;
        var j: c_int = 0;
        while (j < numareas) : (j += 1) {
            if (other == areanums[at(j)]) break;
        }
        if (j != numareas) continue;
        if (MAX_PORTALAREAS <= numareas) {
            c.AAS_Error(str("MAX_PORTALAREAS"));
            return numareas;
        }
        numareas = AAS_GetAdjacentAreasWithLessPresenceTypes_r(areanums, numareas, other);
    }
    return numareas;
}

/// One side of a possible portal: its plane, faces and the areas beyond
const Side = struct {
    planenum: c_int = -1,
    faces: [MAX_PORTALAREAS]c_int = undefined,
    numfaces: c_int = 0,
    areas: [MAX_PORTALAREAS]c_int = undefined,
    numareas: c_int = 0,

    /// false when it has no more room
    fn add(s: *Side, facenum: c_int, otherareanum: c_int) bool {
        if (MAX_PORTALAREAS <= s.numfaces) return false;
        s.faces[at(s.numfaces)] = facenum;
        s.numfaces += 1;
        for (s.areas[0..at(s.numareas)]) |a| {
            if (a == otherareanum) return true;
        }
        s.areas[at(s.numareas)] = otherareanum;
        s.numareas += 1;
        return true;
    }
};

/// Some edge of the front's faces is one of the back's
fn sidesShareEdge(front: *const Side, back: *const Side) bool {
    for (front.faces[0..at(front.numfaces)]) |ff| {
        const frontface = &many(w().faces)[at(ff)];
        var fen: c_int = 0;
        while (fen < frontface.numedges) : (fen += 1) {
            const frontedgenum = iabs(w().edgeindex[at(frontface.firstedge + fen)]);
            for (back.faces[0..at(back.numfaces)]) |bf| {
                const backface = &many(w().faces)[at(bf)];
                var ben: c_int = 0;
                while (ben < backface.numedges) : (ben += 1) {
                    if (frontedgenum == iabs(w().edgeindex[at(backface.firstedge + ben)])) return true;
                }
            }
        }
    }
    return false;
}

export fn AAS_CheckAreaForPossiblePortals(areanum: c_int) c_int {
    if (isPortal(areanum)) return 0;
    if (settings(areanum).areaflags & c.AREA_GROUNDED == 0) return 0;
    var areanums: [MAX_PORTALAREAS]c_int = undefined;
    var numareafrontfaces: [MAX_PORTALAREAS]c_int = @splat(0);
    var numareabackfaces: [MAX_PORTALAREAS]c_int = @splat(0);
    var front: Side = .{};
    var back: Side = .{};
    const numareas = AAS_GetAdjacentAreasWithLessPresenceTypes_r(&areanums, 0, areanum);
    for (0..at(numareas)) |i| {
        const area = &many(w().areas)[at(areanums[i])];
        var j: c_int = 0;
        while (j < area.numfaces) : (j += 1) {
            const facenum = iabs(w().faceindex[at(area.firstface + j)]);
            const face = &many(w().faces)[at(facenum)];
            if (face.faceflags & c.FACE_SOLID != 0) continue;
            // a face between two of the areas
            var k: usize = 0;
            while (k < at(numareas)) : (k += 1) {
                if (k == i) continue;
                if (face.frontarea == areanums[k] or face.backarea == areanums[k]) break;
            }
            if (k != at(numareas)) continue;
            const other = if (face.frontarea == areanums[i]) face.backarea else face.frontarea;
            if (isPortal(other)) return 0;
            const faceplanenum = face.planenum & ~@as(c_int, 1);
            if (front.planenum < 0 or faceplanenum == front.planenum) {
                front.planenum = faceplanenum;
                if (!front.add(facenum, other)) return 0;
                numareafrontfaces[i] += 1;
            } else if (back.planenum < 0 or faceplanenum == back.planenum) {
                back.planenum = faceplanenum;
                if (!back.add(facenum, other)) return 0;
                numareabackfaces[i] += 1;
            } else {
                return 0;
            }
        }
    }
    for (0..at(numareas)) |i| {
        if (numareafrontfaces[i] == 0 or numareabackfaces[i] == 0) return 0;
    }
    if (AAS_ConnectedAreas(&front.areas, front.numareas) == 0) return 0;
    if (AAS_ConnectedAreas(&back.areas, back.numareas) == 0) return 0;
    if (sidesShareEdge(&front, &back)) return 0;
    for (areanums[0..at(numareas)]) |a| {
        settings(a).contents |= c.AREACONTENTS_CLUSTERPORTAL;
        settings(a).contents |= c.AREACONTENTS_ROUTEPORTAL;
        c.Log_Write(str("possible portal: %d\r\n"), a);
    }
    return numareas;
}

export fn AAS_FindPossiblePortals() void {
    var numpossibleportals: c_int = 0;
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) numpossibleportals += AAS_CheckAreaForPossiblePortals(i);
    c.botimport.Print.?(c.PRT_MESSAGE, str("\r%6d possible portal areas\n"), numpossibleportals);
}

export fn AAS_RemoveAllPortals() void {
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) settings(i).contents &= ~@as(c_int, c.AREACONTENTS_CLUSTERPORTAL);
}

export fn AAS_TestPortals() c_int {
    var i: c_int = 1;
    while (i < w().numportals) : (i += 1) {
        const portal = &many(w().portals)[at(i)];
        if (portal.frontcluster == 0) {
            settings(portal.areanum).contents &= ~@as(c_int, c.AREACONTENTS_CLUSTERPORTAL);
            c.Log_Write(str("portal area %d has no front cluster\r\n"), portal.areanum);
            return c.qfalse;
        }
        if (portal.backcluster == 0) {
            settings(portal.areanum).contents &= ~@as(c_int, c.AREACONTENTS_CLUSTERPORTAL);
            c.Log_Write(str("portal area %d has no back cluster\r\n"), portal.areanum);
            return c.qfalse;
        }
    }
    return c.qtrue;
}

export fn AAS_CountForcedClusterPortals() void {
    var num: c_int = 0;
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        if (!isPortal(i)) continue;
        c.Log_Write(str("area %d is a forced portal area\r\n"), i);
        num += 1;
    }
    c.botimport.Print.?(c.PRT_MESSAGE, str("%6d forced portal areas\n"), num);
}

export fn AAS_CreateViewPortals() void {
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        if (isPortal(i)) settings(i).contents |= c.AREACONTENTS_VIEWPORTAL;
    }
}

export fn AAS_SetViewPortalsAsClusterPortals() void {
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        if (settings(i).contents & c.AREACONTENTS_VIEWPORTAL != 0) settings(i).contents |= c.AREACONTENTS_CLUSTERPORTAL;
    }
}

fn toInt(f: f32) c_int {
    if (-2147483648.0 <= f and f < 2147483648.0) return cast(c_int, f);
    return std.math.minInt(c_int);
}

fn replace(comptime field: []const u8, comptime T: type, count: c_ulong) void {
    if (@field(w(), field) != null) c.FreeMemory(@field(w(), field));
    @field(w(), field) = @ptrCast(@alignCast(c.GetClearedMemory(count * @sizeOf(T))));
}

export fn AAS_InitClustering() void {
    if (w().loaded == 0) return;
    if (1 <= w().numclusters) {
        if (toInt(c.LibVarGetValue(str("forceclustering"))) == 0 and
            toInt(c.LibVarGetValue(str("forcereachability"))) == 0) return;
    }
    AAS_SetViewPortalsAsClusterPortals();
    AAS_CountForcedClusterPortals();
    AAS_RemoveClusterAreas();
    AAS_FindPossiblePortals();
    AAS_CreateViewPortals();
    replace("portals", c.aas_portal_t, AAS_MAX_PORTALS);
    replace("portalindex", c.aas_portalindex_t, AAS_MAX_PORTALINDEXSIZE);
    replace("clusters", c.aas_cluster_t, AAS_MAX_CLUSTERS);
    var removedPortalAreas: c_int = 0;
    c.botimport.Print.?(c.PRT_MESSAGE, str("\r%6d removed portal areas"), removedPortalAreas);
    while (true) {
        c.botimport.Print.?(c.PRT_MESSAGE, str("\r%6d"), removedPortalAreas);
        w().numportals = 1; // portal 0 is a dummy
        w().portalindexsize = 0;
        w().numclusters = 1; // cluster 0 is a dummy
        AAS_CreatePortals();
        removedPortalAreas += 1;
        portal_removed = false;
        if (AAS_FindClusters() == 0) {
            if (portal_removed) continue;
            c.botimport.Print.?(c.PRT_MESSAGE, str("\n"));
            c.AAS_Error(str("the clusters of %s can't be found\n"), &w().filename);
            w().loaded = c.qfalse;
            return;
        }
        if (AAS_TestPortals() == 0) continue;
        break;
    }
    c.botimport.Print.?(c.PRT_MESSAGE, str("\n"));
    w().savefile = c.qtrue;
    var i: c_int = 1;
    while (i < w().numportals) : (i += 1) {
        c.Log_Write(str("portal %d: area %d\r\n"), i, w().portals[at(i)].areanum);
    }
    c.botimport.Print.?(c.PRT_MESSAGE, str("%6d portals created\n"), w().numportals);
    c.botimport.Print.?(c.PRT_MESSAGE, str("%6d clusters created\n"), w().numclusters);
    i = 1;
    while (i < w().numclusters) : (i += 1) {
        c.botimport.Print.?(c.PRT_MESSAGE, str("cluster %d has %d reachability areas\n"), i, w().clusters[at(i)].numreachabilityareas);
    }
    var numreachabilityareas: c_int = 0;
    var total: c_int = 0;
    i = 0;
    while (i < w().numclusters) : (i += 1) {
        const n = w().clusters[at(i)].numreachabilityareas;
        numreachabilityareas +%= n;
        total +%= n *% n;
    }
    total +%= numreachabilityareas *% w().numportals;
    c.botimport.Print.?(c.PRT_MESSAGE, str("%6i total reachability areas\n"), numreachabilityareas);
    c.botimport.Print.?(c.PRT_MESSAGE, str("%6i AAS memory/CPU usage (the lower the better)\n"), total *% 3);
}
