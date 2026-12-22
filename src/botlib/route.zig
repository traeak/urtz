//! The bot library's route finding (was code/botlib/be_aas_route.c): travel
//! times between areas through the AAS clusters and the portals between them,
//! kept in caches per goal area and travel flags, oldest freed first when
//! memory runs low.  The rest of the bot library (be_aas_*.c, be_ai_*.c) is
//! still C and calls these by their C names.
//!
//! Faults of the C fixed here and in it (the reference of route_test.zig):
//!  - a route to or from an area in no cluster used cluster 0's cache table,
//!    which has no entries, so the caches of cluster 1 (or what follows the
//!    table) were read and written;
//!  - an area's cache was updated through any portal and any area of no
//!    cluster that a reachability led to, though their number in the cluster
//!    was another cluster's (or 0), so their times and exits took the place
//!    of another area's;
//!  - the route cache file (maps/<map>.rcd) couldn't be read back: each cache
//!    was read with its first 4 bytes, its type, as its size (so a block of 0
//!    or 1 bytes was written past); its reachabilities were put two bytes
//!    off, its links in the list by time were the pointers of the program
//!    that wrote it and its size wasn't counted; the sizes, areas, clusters
//!    and exits in the file weren't checked, a short read wasn't noticed, the
//!    file wasn't closed when it was refused and the message for a file that
//!    isn't one named no file;
//!  - through portals, a route asked for without an origin (as the
//!    alternative routes do) gave back a reachability from the caller's stack
//!    and failed when that was negative;
//!  - the update of an area's cache read the travel times of its start area
//!    from a 128 entry array by the number of links into it;
//!  - AAS_NearestHideArea used the update fields, sized for the largest
//!    cluster, by area number, and kept a buffer sized for the first map.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

const Cache = c.aas_routingcache_t;
const CacheP = [*c]Cache;
const Update = c.aas_routingupdate_t;
const Vec = [*c]f32;

const DISTANCEFACTOR_CROUCH: f32 = 1.3; // crouch speed = 100
const DISTANCEFACTOR_SWIM: f32 = 1; // should be 0.66, swim speed = 150
const DISTANCEFACTOR_WALK: f32 = 0.33; // walk speed = 300
const MAX_REACHABILITYPASSAREAS = 32;

/// The route cache file's header, followed by numportalcache and then
/// numareacache caches as they are in memory
const RouteCacheHeader = extern struct {
    ident: c_int,
    version: c_int,
    numareas: c_int,
    numclusters: c_int,
    areacrc: c_int,
    clustercrc: c_int,
    numportalcache: c_int,
    numareacache: c_int,
};
const RCID: c_int = ('C' << 24) + ('R' << 16) + ('E' << 8) + 'M';
const RCVERSION = 2;

var numareacacheupdates: c_int = 0;
var numportalcacheupdates: c_int = 0;
var routingcachesize: c_int = 0;
var max_routingcachesize: c_int = 0;
/// Entries of aasworld.areaupdate (the most reachability areas of a cluster)
var areaupdates: usize = 0;

// ---- aasworld's arrays, with their lengths ------------------------------

fn idx(i: anytype) usize {
    return cast(usize, i);
}

fn w() *c.aas_t {
    return &c.aasworld;
}

fn settings(n: c_int) *c.aas_areasettings_t {
    return &w().areasettings[0..idx(w().numareasettings)][idx(n)];
}

fn area(n: c_int) *c.aas_area_t {
    return &w().areas[0..idx(w().numareas)][idx(n)];
}

fn reachability(n: c_int) *c.aas_reachability_t {
    return &w().reachability[0..idx(w().reachabilitysize)][idx(n)];
}

fn portal(n: c_int) *c.aas_portal_t {
    return &w().portals[0..idx(w().numportals)][idx(n)];
}

fn cluster(n: c_int) *c.aas_cluster_t {
    return &w().clusters[0..idx(w().numclusters)][idx(n)];
}

fn portalIndex(n: c_int) c_int {
    return w().portalindex[0..idx(w().portalindexsize)][idx(n)];
}

fn reversed(n: c_int) *c.aas_reversedreachability_t {
    return &w().reversedreachability[0..idx(w().numareas)][idx(n)];
}

/// The caches of a cluster, one list for each of its areas
fn clusterCache(n: c_int) []CacheP {
    return w().clusterareacache[0..idx(w().numclusters)][idx(n)][0..idx(cluster(n).numareas)];
}

fn portalCache() []CacheP {
    return w().portalcache[0..idx(w().numareas)];
}

fn areaUpdate(n: c_int) *Update {
    return &w().areaupdate[0..areaupdates][idx(n)];
}

fn portalUpdate(n: c_int) *Update {
    return &w().portalupdate[0 .. idx(w().numportals) + 1][idx(n)];
}

/// Travel times of an area's l-th reachability from each link into it
fn areaTravelTimes(areanum: c_int, l: c_int) []u16 {
    const n = pad(reversed(areanum).numlinks);
    const rows = w().areatraveltimes[0..idx(w().numareas)][idx(areanum)];
    return rows[0..idx(settings(areanum).numreachableareas)][idx(l)][0..n];
}

fn pad(n: c_int) usize {
    const y = @sizeOf(c_long);
    return (idx(n) + y - 1) & ~@as(usize, y - 1);
}

fn numTravelTimes(cache: *const Cache) usize {
    return (idx(cache.size) - @sizeOf(Cache)) / 3;
}

fn travelTimes(cache: *Cache) []u16 {
    const p: [*]u16 = @ptrCast(&cache.traveltimes);
    return p[0..numTravelTimes(cache)];
}

fn reachabilities(cache: *Cache) []u8 {
    return cache.reachabilities[0..numTravelTimes(cache)];
}

fn getCleared(comptime T: type, n: usize) [*c]T {
    return @ptrCast(@alignCast(c.GetClearedMemory(cast(c_ulong, n * @sizeOf(T)))));
}

fn free(p: anytype) void {
    c.FreeMemory(@ptrCast(p));
}

fn print(kind: c_int, comptime fmt: []const u8, args: anytype) void {
    @call(.auto, c.botimport.Print.?, .{ kind, @as([*c]u8, @constCast(fmt.ptr)) } ++ args);
}

// ---- C's arithmetic ------------------------------------------------------

/// (int) of a float as x86's cvttss2si: past an int (or NaN) it is INT_MIN
fn toInt(f: f32) c_int {
    if (-2147483648.0 <= f and f < 2147483648.0) return cast(c_int, f);
    return std.math.minInt(c_int);
}

/// A float stored into an unsigned short (through an int, as on x86)
fn toShort(f: f32) u16 {
    return @truncate(@as(c_uint, @bitCast(toInt(f))));
}

/// An int stored into an unsigned short
fn short(i: c_int) u16 {
    return @truncate(@as(c_uint, @bitCast(i)));
}

/// q_shared.h's VectorLength (a float's sum, sqrt in double)
fn length(v: [3]f32) f32 {
    const sum = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
    return cast(f32, @sqrt(@as(f64, sum)));
}

fn sub(a: Vec, b: Vec) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn copy(from: Vec, to: Vec) void {
    to[0] = from[0];
    to[1] = from[1];
    to[2] = from[2];
}

// ---- the routing ---------------------------------------------------------

export fn AAS_RoutingInfo() void {
    print(c.PRT_MESSAGE, "%d area cache updates\n", .{numareacacheupdates});
    print(c.PRT_MESSAGE, "%d portal cache updates\n", .{numportalcacheupdates});
    print(c.PRT_MESSAGE, "%d bytes routing cache\n", .{routingcachesize});
}

/// The number of the area in the cluster; the area is in it or is one of
/// its portals
export fn AAS_ClusterAreaNum(clusternum: c_int, areanum: c_int) c_int {
    const s = settings(areanum);
    if (0 < s.cluster) return s.clusterareanum;
    const p = portal(-s.cluster);
    return p.clusterareanum[@intFromBool(p.frontcluster != clusternum)];
}

export fn AAS_InitTravelFlagFromType() void {
    const t = &w().travelflagfortype;
    for (t) |*f| f.* = c.TFL_INVALID;
    t[c.TRAVEL_INVALID] = c.TFL_INVALID;
    t[c.TRAVEL_WALK] = c.TFL_WALK;
    t[c.TRAVEL_CROUCH] = c.TFL_CROUCH;
    t[c.TRAVEL_BARRIERJUMP] = c.TFL_BARRIERJUMP;
    t[c.TRAVEL_JUMP] = c.TFL_JUMP;
    t[c.TRAVEL_LADDER] = c.TFL_LADDER;
    t[c.TRAVEL_WALKOFFLEDGE] = c.TFL_WALKOFFLEDGE;
    t[c.TRAVEL_SWIM] = c.TFL_SWIM;
    t[c.TRAVEL_WATERJUMP] = c.TFL_WATERJUMP;
    t[c.TRAVEL_TELEPORT] = c.TFL_TELEPORT;
    t[c.TRAVEL_ELEVATOR] = c.TFL_ELEVATOR;
    t[c.TRAVEL_ROCKETJUMP] = c.TFL_ROCKETJUMP;
    t[c.TRAVEL_BFGJUMP] = c.TFL_BFGJUMP;
    t[c.TRAVEL_GRAPPLEHOOK] = c.TFL_GRAPPLEHOOK;
    t[c.TRAVEL_DOUBLEJUMP] = c.TFL_DOUBLEJUMP;
    t[c.TRAVEL_RAMPJUMP] = c.TFL_RAMPJUMP;
    t[c.TRAVEL_STRAFEJUMP] = c.TFL_STRAFEJUMP;
    t[c.TRAVEL_JUMPPAD] = c.TFL_JUMPPAD;
    t[c.TRAVEL_FUNCBOB] = c.TFL_FUNCBOB;
}

fn travelFlagForType(traveltype: c_int) c_int {
    const t = traveltype & c.TRAVELTYPE_MASK;
    if (t < 0 or c.MAX_TRAVELTYPES <= t) return c.TFL_INVALID;
    return w().travelflagfortype[idx(t)];
}

export fn AAS_TravelFlagForType_inline(traveltype: c_int) c_int {
    return travelFlagForType(traveltype);
}

export fn AAS_TravelFlagForType(traveltype: c_int) c_int {
    return travelFlagForType(traveltype);
}

export fn AAS_UnlinkCache(cache: CacheP) void {
    if (cache.*.time_next != null) cache.*.time_next.*.time_prev = cache.*.time_prev else w().newestcache = cache.*.time_prev;
    if (cache.*.time_prev != null) cache.*.time_prev.*.time_next = cache.*.time_next else w().oldestcache = cache.*.time_next;
    cache.*.time_next = null;
    cache.*.time_prev = null;
}

export fn AAS_LinkCache(cache: CacheP) void {
    if (w().newestcache != null) {
        w().newestcache.*.time_next = cache;
        cache.*.time_prev = w().newestcache;
    } else {
        w().oldestcache = cache;
        cache.*.time_prev = null;
    }
    cache.*.time_next = null;
    w().newestcache = cache;
}

export fn AAS_FreeRoutingCache(cache: CacheP) void {
    AAS_UnlinkCache(cache);
    routingcachesize -= cache.*.size;
    free(cache);
}

fn freeList(list: *CacheP) void {
    var cache = list.*;
    while (cache != null) {
        const next = cache.*.next;
        AAS_FreeRoutingCache(cache);
        cache = next;
    }
    list.* = null;
}

export fn AAS_RemoveRoutingCacheInCluster(clusternum: c_int) void {
    if (w().clusterareacache == null) return;
    for (clusterCache(clusternum)) |*list| freeList(list);
}

export fn AAS_RemoveRoutingCacheUsingArea(areanum: c_int) void {
    const clusternum = settings(areanum).cluster;
    if (0 < clusternum) {
        // all the cache of the area's cluster
        AAS_RemoveRoutingCacheInCluster(clusternum);
    } else {
        // a portal's: of both its clusters
        AAS_RemoveRoutingCacheInCluster(portal(-clusternum).frontcluster);
        AAS_RemoveRoutingCacheInCluster(portal(-clusternum).backcluster);
    }
    // and all portal cache
    for (portalCache()) |*list| freeList(list);
}

export fn AAS_EnableRoutingArea(areanum: c_int, enable: c_int) c_int {
    if (areanum <= 0 or w().numareas <= areanum) {
        if (c.bot_developer != 0) print(c.PRT_ERROR, "AAS_EnableRoutingArea: areanum %d out of range\n", .{areanum});
        return 0;
    }
    const s = settings(areanum);
    const flags = s.areaflags & c.AREA_DISABLED;
    if (enable < 0) return @intFromBool(flags == 0);
    if (enable != 0) s.areaflags &= ~@as(c_int, c.AREA_DISABLED) else s.areaflags |= c.AREA_DISABLED;
    // the status changed: remove all routing cache involving the area
    if (flags != s.areaflags & c.AREA_DISABLED) AAS_RemoveRoutingCacheUsingArea(areanum);
    return @intFromBool(flags == 0);
}

export fn AAS_RoutingTime() f32 {
    return c.AAS_Time();
}

export fn AAS_GetAreaContentsTravelFlags(areanum: c_int) c_int {
    const s = settings(areanum);
    const contents = s.contents;
    var tfl: c_int = 0;
    if (contents & c.AREACONTENTS_WATER != 0)
        tfl |= c.TFL_WATER
    else if (contents & c.AREACONTENTS_SLIME != 0)
        tfl |= c.TFL_SLIME
    else if (contents & c.AREACONTENTS_LAVA != 0)
        tfl |= c.TFL_LAVA
    else
        tfl |= c.TFL_AIR;
    if (contents & c.AREACONTENTS_DONOTENTER != 0) tfl |= c.TFL_DONOTENTER;
    if (contents & c.AREACONTENTS_NOTTEAM1 != 0) tfl |= c.TFL_NOTTEAM1;
    if (contents & c.AREACONTENTS_NOTTEAM2 != 0) tfl |= c.TFL_NOTTEAM2;
    if (s.areaflags & c.AREA_BRIDGE != 0) tfl |= c.TFL_BRIDGE;
    return tfl;
}

fn contentsTravelFlags(areanum: c_int) c_int {
    return w().areacontentstravelflags[0..idx(w().numareas)][idx(areanum)];
}

export fn AAS_AreaContentsTravelFlags_inline(areanum: c_int) c_int {
    return contentsTravelFlags(areanum);
}

export fn AAS_AreaContentsTravelFlags(areanum: c_int) c_int {
    return contentsTravelFlags(areanum);
}

export fn AAS_InitAreaContentsTravelFlags() void {
    if (w().areacontentstravelflags != null) free(w().areacontentstravelflags);
    w().areacontentstravelflags = getCleared(c_int, idx(w().numareas));
    var i: c_int = 0;
    while (i < w().numareas) : (i += 1) w().areacontentstravelflags[idx(i)] = AAS_GetAreaContentsTravelFlags(i);
}

export fn AAS_CreateReversedReachability() void {
    if (w().reversedreachability != null) free(w().reversedreachability);
    const numareas = idx(w().numareas);
    const nlinks = idx(w().reachabilitysize);
    const ptr: [*]u8 = @ptrCast(c.GetClearedMemory(cast(c_ulong, numareas * @sizeOf(c.aas_reversedreachability_t) +
        nlinks * @sizeOf(c.aas_reversedlink_t))));
    w().reversedreachability = @ptrCast(@alignCast(ptr));
    // the links after the areas
    const links: [*]c.aas_reversedlink_t = @ptrCast(@alignCast(ptr + numareas * @sizeOf(c.aas_reversedreachability_t)));
    var next: usize = 0;
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        const s = settings(i);
        if (128 <= s.numreachableareas) print(c.PRT_WARNING, "area %d has more than 128 reachabilities\n", .{i});
        var n: c_int = 0;
        while (n < s.numreachableareas and n < 128) : (n += 1) {
            const reach = reachability(s.firstreachablearea + n);
            const revlink = &links[0..nlinks][next];
            next += 1;
            revlink.areanum = i;
            revlink.linknum = s.firstreachablearea + n;
            const rev = reversed(reach.areanum);
            revlink.next = rev.first;
            rev.first = revlink;
            rev.numlinks += 1;
        }
    }
}

export fn AAS_AreaTravelTime(areanum: c_int, start: Vec, end: Vec) c_ushort {
    var dist = length(sub(start, end));
    if (c.AAS_AreaCrouch(areanum) != 0)
        dist *= DISTANCEFACTOR_CROUCH
    else if (c.AAS_AreaSwim(areanum) != 0)
        dist *= DISTANCEFACTOR_SWIM
    else
        dist *= DISTANCEFACTOR_WALK;
    var intdist = toInt(dist);
    // never zero
    if (intdist <= 0) intdist = 1;
    return short(intdist);
}

export fn AAS_CalculateAreaTravelTimes() void {
    if (w().areatraveltimes != null) free(w().areatraveltimes);
    const numareas = idx(w().numareas);
    // the size of all of them
    var size: usize = numareas * @sizeOf([*c][*c]u16);
    var i: c_int = 0;
    while (i < w().numareas) : (i += 1) {
        const n = idx(settings(i).numreachableareas);
        size += n * @sizeOf([*c]u16);
        size += n * pad(reversed(i).numlinks) * @sizeOf(u16);
    }
    var ptr: [*]u8 = @ptrCast(c.GetClearedMemory(cast(c_ulong, size)));
    w().areatraveltimes = @ptrCast(@alignCast(ptr));
    ptr += numareas * @sizeOf([*c][*c]u16);
    i = 0;
    while (i < w().numareas) : (i += 1) {
        const rev = reversed(i);
        const s = settings(i);
        w().areatraveltimes[idx(i)] = @ptrCast(@alignCast(ptr));
        ptr += idx(s.numreachableareas) * @sizeOf([*c]u16);
        var l: c_int = 0;
        while (l < s.numreachableareas) : (l += 1) {
            w().areatraveltimes[idx(i)][idx(l)] = @ptrCast(@alignCast(ptr));
            ptr += pad(rev.numlinks) * @sizeOf(u16);
            const reach = reachability(s.firstreachablearea + l);
            const times = areaTravelTimes(i, l);
            var n: usize = 0;
            var revlink = rev.first;
            while (revlink != null) : ({
                revlink = revlink.*.next;
                n += 1;
            }) {
                times[n] = AAS_AreaTravelTime(i, &reachability(revlink.*.linknum).end, &reach.start);
            }
        }
    }
}

export fn AAS_PortalMaxTravelTime(portalnum: c_int) c_int {
    const p = portal(portalnum);
    const rev = reversed(p.areanum);
    var maxt: c_int = 0;
    var l: c_int = 0;
    while (l < settings(p.areanum).numreachableareas) : (l += 1) {
        const times = areaTravelTimes(p.areanum, l);
        var n: usize = 0;
        var revlink = rev.first;
        while (revlink != null) : ({
            revlink = revlink.*.next;
            n += 1;
        }) {
            maxt = @max(maxt, times[n]);
        }
    }
    return maxt;
}

export fn AAS_InitPortalMaxTravelTimes() void {
    if (w().portalmaxtraveltimes != null) free(w().portalmaxtraveltimes);
    w().portalmaxtraveltimes = getCleared(c_int, idx(w().numportals));
    var i: c_int = 0;
    while (i < w().numportals) : (i += 1) w().portalmaxtraveltimes[idx(i)] = AAS_PortalMaxTravelTime(i);
}

fn portalMaxTravelTime(portalnum: c_int) c_int {
    return w().portalmaxtraveltimes[0..idx(w().numportals)][idx(portalnum)];
}

/// Unlinks a cache from the lists of its cluster's area or of its portal
fn unlinkFromList(cache: CacheP) void {
    const list = if (cache.*.type == c.CACHETYPE_AREA)
        &clusterCache(cache.*.cluster)[idx(AAS_ClusterAreaNum(cache.*.cluster, cache.*.areanum))]
    else
        &portalCache()[idx(cache.*.areanum)];
    if (cache.*.prev != null) cache.*.prev.*.next = cache.*.next else list.* = cache.*.next;
    if (cache.*.next != null) cache.*.next.*.prev = cache.*.prev;
}

export fn AAS_FreeOldestCache() c_int {
    var cache = w().oldestcache;
    while (cache != null) : (cache = cache.*.time_next) {
        // never area cache leading towards a portal
        if (cache.*.type == c.CACHETYPE_AREA and settings(cache.*.areanum).cluster < 0) continue;
        break;
    }
    if (cache == null) return c.qfalse;
    unlinkFromList(cache);
    AAS_FreeRoutingCache(cache);
    return c.qtrue;
}

export fn AAS_AllocRoutingCache(numtraveltimes: c_int) CacheP {
    const n = idx(numtraveltimes);
    const size: c_int = cast(c_int, @sizeOf(Cache) + n * @sizeOf(u16) + n * @sizeOf(u8));
    routingcachesize += size;
    const cache = getCleared(u8, idx(size));
    const p: CacheP = @ptrCast(@alignCast(cache));
    p.*.reachabilities = cache + @sizeOf(Cache) + n * @sizeOf(u16);
    p.*.size = size;
    return p;
}

export fn AAS_FreeAllClusterAreaCache() void {
    if (w().clusterareacache == null) return;
    var i: c_int = 0;
    while (i < w().numclusters) : (i += 1) {
        for (clusterCache(i)) |*list| freeList(list);
    }
    free(w().clusterareacache);
    w().clusterareacache = null;
}

export fn AAS_InitClusterAreaCache() void {
    var size: usize = 0;
    var i: c_int = 0;
    while (i < w().numclusters) : (i += 1) size += idx(cluster(i).numareas);
    // for every cluster a list for each of its areas
    const numclusters = idx(w().numclusters);
    var ptr: [*]u8 = @ptrCast(c.GetClearedMemory(cast(c_ulong, numclusters * @sizeOf([*c][*c]Cache) + size * @sizeOf([*c]Cache))));
    w().clusterareacache = @ptrCast(@alignCast(ptr));
    ptr += numclusters * @sizeOf([*c][*c]Cache);
    i = 0;
    while (i < w().numclusters) : (i += 1) {
        w().clusterareacache[idx(i)] = @ptrCast(@alignCast(ptr));
        ptr += idx(cluster(i).numareas) * @sizeOf([*c]Cache);
    }
}

export fn AAS_FreeAllPortalCache() void {
    if (w().portalcache == null) return;
    for (portalCache()) |*list| freeList(list);
    free(w().portalcache);
    w().portalcache = null;
}

export fn AAS_InitPortalCache() void {
    w().portalcache = getCleared(CacheP, idx(w().numareas));
}

export fn AAS_InitRoutingUpdate() void {
    if (w().areaupdate != null) free(w().areaupdate);
    var most: c_int = 0;
    var i: c_int = 0;
    while (i < w().numclusters) : (i += 1) most = @max(most, cluster(i).numreachabilityareas);
    areaupdates = idx(most);
    w().areaupdate = getCleared(Update, areaupdates);
    if (w().portalupdate != null) free(w().portalupdate);
    w().portalupdate = getCleared(Update, idx(w().numportals) + 1);
}

export fn AAS_CreateAllRoutingCache() void {
    w().initialized = c.qtrue;
    print(c.PRT_MESSAGE, "AAS_CreateAllRoutingCache\n", .{});
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) {
        if (c.AAS_AreaReachability(i) == 0) continue;
        var j: c_int = 1;
        while (j < w().numareas) : (j += 1) {
            if (i == j) continue;
            if (c.AAS_AreaReachability(j) == 0) continue;
            _ = AAS_AreaTravelTimeToGoalArea(i, &area(i).center, j, c.TFL_DEFAULT);
        }
    }
    w().initialized = c.qfalse;
}

fn routeCacheName(name: *[c.MAX_QPATH]u8) void {
    _ = c.Com_sprintf(name, c.MAX_QPATH, @constCast("maps/%s.rcd"), &w().mapname);
}

fn areaCrc() c_int {
    return c.CRC_ProcessString(@ptrCast(w().areas), cast(c_int, @sizeOf(c.aas_area_t) * idx(w().numareas)));
}

fn clusterCrc() c_int {
    return c.CRC_ProcessString(@ptrCast(w().clusters), cast(c_int, @sizeOf(c.aas_cluster_t) * idx(w().numclusters)));
}

export fn AAS_WriteRouteCache() void {
    var numportalcache: c_int = 0;
    for (portalCache()) |list| {
        var cache = list;
        while (cache != null) : (cache = cache.*.next) numportalcache += 1;
    }
    var numareacache: c_int = 0;
    var i: c_int = 0;
    while (i < w().numclusters) : (i += 1) {
        for (clusterCache(i)) |list| {
            var cache = list;
            while (cache != null) : (cache = cache.*.next) numareacache += 1;
        }
    }
    var filename: [c.MAX_QPATH]u8 = undefined;
    routeCacheName(&filename);
    var fp: c.fileHandle_t = 0;
    _ = c.botimport.FS_FOpenFile.?(&filename, &fp, c.FS_WRITE);
    if (fp == 0) {
        c.AAS_Error(@constCast("Unable to open file: %s\n"), @as([*c]u8, &filename));
        return;
    }
    var header: RouteCacheHeader = .{
        .ident = RCID,
        .version = RCVERSION,
        .numareas = w().numareas,
        .numclusters = w().numclusters,
        .areacrc = areaCrc(),
        .clustercrc = clusterCrc(),
        .numportalcache = numportalcache,
        .numareacache = numareacache,
    };
    _ = c.botimport.FS_Write.?(&header, @sizeOf(RouteCacheHeader), fp);
    var totalsize: c_int = 0;
    for (portalCache()) |list| {
        var cache = list;
        while (cache != null) : (cache = cache.*.next) {
            _ = c.botimport.FS_Write.?(cache, cache.*.size, fp);
            totalsize += cache.*.size;
        }
    }
    i = 0;
    while (i < w().numclusters) : (i += 1) {
        for (clusterCache(i)) |list| {
            var cache = list;
            while (cache != null) : (cache = cache.*.next) {
                _ = c.botimport.FS_Write.?(cache, cache.*.size, fp);
                totalsize += cache.*.size;
            }
        }
    }
    c.botimport.FS_FCloseFile.?(fp);
    print(c.PRT_MESSAGE, "\nroute cache written to %s\n", .{@as([*c]u8, &filename)});
    print(c.PRT_MESSAGE, "written %d bytes of routing cache\n", .{totalsize});
}

/// The next cache of a route cache file, of the size it says if that is one
/// of a cache of at most most travel times; null at its end or past it
fn readCache(fp: c.fileHandle_t, most: c_int) CacheP {
    // the cache as it was in memory: its size after its type and time
    const head_len = @offsetOf(Cache, "size") + @sizeOf(c_int);
    var head: [head_len]u8 = undefined;
    if (c.botimport.FS_Read.?(&head, head_len, fp) != head_len) return null;
    const size = std.mem.bytesToValue(c_int, head[@offsetOf(Cache, "size")..]);
    if (size < @sizeOf(Cache) or @rem(size - @sizeOf(Cache), 3) != 0) return null;
    if (most < @divTrunc(size - @sizeOf(Cache), 3)) return null;
    const bytes: [*]u8 = @ptrCast(c.GetMemory(cast(c_ulong, size)));
    const cache: CacheP = @ptrCast(@alignCast(bytes));
    @memcpy(bytes[0..head_len], &head);
    const rest = size - head_len;
    if (c.botimport.FS_Read.?(bytes + head_len, rest, fp) != rest) {
        free(cache);
        return null;
    }
    const n = numTravelTimes(cache);
    cache.*.reachabilities = bytes + @sizeOf(Cache) + n * @sizeOf(u16);
    cache.*.prev = null;
    cache.*.next = null;
    cache.*.time_prev = null;
    cache.*.time_next = null;
    return cache;
}

/// Whether the exits a read cache gives for the area are its own
fn exitOk(areanum: c_int, exit: u8) bool {
    return exit == 0 or exit < settings(areanum).numreachableareas;
}

/// Whether a cache read for the portal routing is one the routing makes
fn portalCacheOk(cache: *Cache) bool {
    if (cache.areanum <= 0 or w().numareas <= cache.areanum) return false;
    if (numTravelTimes(cache) != idx(w().numportals)) return false;
    for (reachabilities(cache), 0..) |exit, p| {
        if (p == 0) continue;
        if (!exitOk(portal(cast(c_int, p)).areanum, exit)) return false;
    }
    return true;
}

/// Whether a cache read for an area of a cluster is one the routing makes;
/// areas has each cluster's areas by their number in it
fn areaCacheOk(cache: *Cache, areas: [*c][*c]c_int) bool {
    if (cache.areanum <= 0 or w().numareas <= cache.areanum) return false;
    if (cache.cluster <= 0 or w().numclusters <= cache.cluster) return false;
    const s = settings(cache.areanum);
    if (0 < s.cluster) {
        if (s.cluster != cache.cluster) return false;
    } else {
        const p = portal(-s.cluster);
        if (p.frontcluster != cache.cluster and p.backcluster != cache.cluster) return false;
    }
    const cl = cluster(cache.cluster);
    if (cl.numareas <= AAS_ClusterAreaNum(cache.cluster, cache.areanum)) return false;
    if (numTravelTimes(cache) != idx(cl.numreachabilityareas)) return false;
    for (reachabilities(cache), 0..) |exit, k| {
        const a = areas[idx(cache.cluster)][k];
        if (a != 0 and !exitOk(a, exit)) return false;
    }
    return true;
}

/// Each cluster's areas by their number in it (for the checks of the
/// caches read), in one block
fn clusterAreas() [*c][*c]c_int {
    var size: usize = 0;
    var i: c_int = 0;
    while (i < w().numclusters) : (i += 1) size += idx(cluster(i).numareas);
    const numclusters = idx(w().numclusters);
    var ptr: [*]u8 = @ptrCast(c.GetClearedMemory(cast(c_ulong, numclusters * @sizeOf([*c]c_int) + size * @sizeOf(c_int))));
    const areas: [*c][*c]c_int = @ptrCast(@alignCast(ptr));
    ptr += numclusters * @sizeOf([*c]c_int);
    i = 0;
    while (i < w().numclusters) : (i += 1) {
        areas[idx(i)] = @ptrCast(@alignCast(ptr));
        ptr += idx(cluster(i).numareas) * @sizeOf(c_int);
    }
    i = 1;
    while (i < w().numareas) : (i += 1) {
        const s = settings(i);
        if (0 < s.cluster) {
            areas[idx(s.cluster)][0..idx(cluster(s.cluster).numareas)][idx(s.clusterareanum)] = i;
        } else if (s.cluster < 0) {
            const p = portal(-s.cluster);
            if (0 < p.frontcluster and p.clusterareanum[0] < cluster(p.frontcluster).numareas)
                areas[idx(p.frontcluster)][idx(p.clusterareanum[0])] = i;
            if (0 < p.backcluster and p.clusterareanum[1] < cluster(p.backcluster).numareas)
                areas[idx(p.backcluster)][idx(p.clusterareanum[1])] = i;
        }
    }
    return areas;
}

/// Frees the caches in the lists (not the lists)
fn freeAllCaches() void {
    for (portalCache()) |*list| freeList(list);
    var i: c_int = 0;
    while (i < w().numclusters) : (i += 1) {
        for (clusterCache(i)) |*list| freeList(list);
    }
}

export fn AAS_ReadRouteCache() c_int {
    var filename: [c.MAX_QPATH]u8 = undefined;
    routeCacheName(&filename);
    var fp: c.fileHandle_t = 0;
    _ = c.botimport.FS_FOpenFile.?(&filename, &fp, c.FS_READ);
    if (fp == 0) return c.qfalse;
    defer c.botimport.FS_FCloseFile.?(fp);
    var header: RouteCacheHeader = undefined;
    if (c.botimport.FS_Read.?(&header, @sizeOf(RouteCacheHeader), fp) != @sizeOf(RouteCacheHeader)) return c.qfalse;
    if (header.ident != RCID) {
        c.AAS_Error(@constCast("%s is not a route cache dump\n"), @as([*c]u8, &filename));
        return c.qfalse;
    }
    if (header.version != RCVERSION) {
        c.AAS_Error(@constCast("route cache dump has wrong version %d, should be %d"), header.version, @as(c_int, RCVERSION));
        return c.qfalse;
    }
    if (header.numareas != w().numareas) return c.qfalse;
    if (header.numclusters != w().numclusters) return c.qfalse;
    if (header.areacrc != areaCrc()) return c.qfalse;
    if (header.clustercrc != clusterCrc()) return c.qfalse;
    // all the portal cache
    var i: c_int = 0;
    while (i < header.numportalcache) : (i += 1) {
        const cache = readCache(fp, w().numportals);
        if (cache == null or !portalCacheOk(cache)) return refuse(cache, &filename);
        cache.*.type = c.CACHETYPE_PORTAL;
        const list = &portalCache()[idx(cache.*.areanum)];
        cache.*.next = list.*;
        if (list.* != null) list.*.*.prev = cache;
        list.* = cache;
        routingcachesize += cache.*.size;
        AAS_LinkCache(cache);
    }
    // all the cluster area cache
    var most: c_int = 0;
    i = 0;
    while (i < w().numclusters) : (i += 1) most = @max(most, cluster(i).numreachabilityareas);
    const areas = clusterAreas();
    defer free(areas);
    i = 0;
    while (i < header.numareacache) : (i += 1) {
        const cache = readCache(fp, most);
        if (cache == null or !areaCacheOk(cache, areas)) return refuse(cache, &filename);
        cache.*.type = c.CACHETYPE_AREA;
        const list = &clusterCache(cache.*.cluster)[idx(AAS_ClusterAreaNum(cache.*.cluster, cache.*.areanum))];
        cache.*.next = list.*;
        if (list.* != null) list.*.*.prev = cache;
        list.* = cache;
        routingcachesize += cache.*.size;
        AAS_LinkCache(cache);
    }
    return c.qtrue;
}

/// A route cache file found wrong: what was read of it is let go
fn refuse(cache: CacheP, filename: *[c.MAX_QPATH]u8) c_int {
    if (cache != null) free(cache);
    freeAllCaches();
    print(c.PRT_WARNING, "%s: broken route cache, not used\n", .{@as([*c]u8, filename)});
    return c.qfalse;
}

export fn AAS_InitReachabilityAreas() void {
    if (w().reachabilityareas != null) free(w().reachabilityareas);
    if (w().reachabilityareaindex != null) free(w().reachabilityareaindex);
    const size = idx(w().reachabilitysize);
    w().reachabilityareas = getCleared(c.aas_reachabilityareas_t, size);
    w().reachabilityareaindex = getCleared(c_int, size * MAX_REACHABILITYPASSAREAS);
    const index = w().reachabilityareaindex[0 .. size * MAX_REACHABILITYPASSAREAS];
    var numreachareas: c_int = 0;
    var i: c_int = 0;
    while (i < w().reachabilitysize) : (i += 1) {
        const reach = reachability(i);
        var areas: [MAX_REACHABILITYPASSAREAS]c_int = undefined;
        var start: [3]f32 = undefined;
        var end: [3]f32 = undefined;
        const numareas: c_int = switch (reach.traveltype & c.TRAVELTYPE_MASK) {
            // the areas from start to end
            c.TRAVEL_BARRIERJUMP, c.TRAVEL_WATERJUMP => blk: {
                copy(&reach.start, &end);
                end[2] = reach.end[2];
                break :blk c.AAS_TraceAreas(&reach.start, &end, &areas, null, MAX_REACHABILITYPASSAREAS);
            },
            c.TRAVEL_WALKOFFLEDGE => blk: {
                copy(&reach.end, &start);
                start[2] = reach.start[2];
                break :blk c.AAS_TraceAreas(&start, &reach.end, &areas, null, MAX_REACHABILITYPASSAREAS);
            },
            c.TRAVEL_GRAPPLEHOOK => c.AAS_TraceAreas(&reach.start, &reach.end, &areas, null, MAX_REACHABILITYPASSAREAS),
            // jumps, elevators, bobbing and the rest: none in between
            else => 0,
        };
        w().reachabilityareas[idx(i)].firstarea = numreachareas;
        w().reachabilityareas[idx(i)].numareas = numareas;
        for (areas[0..idx(numareas)]) |a| {
            index[idx(numreachareas)] = a;
            numreachareas += 1;
        }
    }
}

export fn AAS_InitRouting() void {
    AAS_InitTravelFlagFromType();
    AAS_InitAreaContentsTravelFlags();
    // the routing update fields
    AAS_InitRoutingUpdate();
    // reversed reachability links, used by the routing update
    AAS_CreateReversedReachability();
    AAS_InitClusterAreaCache();
    AAS_InitPortalCache();
    // the travel times within the areas
    AAS_CalculateAreaTravelTimes();
    // the most time through each portal
    AAS_InitPortalMaxTravelTimes();
    // the areas the reachabilities go through
    AAS_InitReachabilityAreas();
    numareacacheupdates = 0;
    numportalcacheupdates = 0;
    routingcachesize = 0;
    max_routingcachesize = 1024 * toInt(c.LibVarValue(@constCast("max_routingcache"), @constCast("4096")));
    // any routing cache saved
    _ = AAS_ReadRouteCache();
}

fn freeField(p: anytype) void {
    if (p.* != null) free(p.*);
    p.* = null;
}

export fn AAS_FreeRoutingCaches() void {
    AAS_FreeAllClusterAreaCache();
    AAS_FreeAllPortalCache();
    freeField(&w().areatraveltimes);
    freeField(&w().portalmaxtraveltimes);
    freeField(&w().reversedreachability);
    freeField(&w().areaupdate);
    freeField(&w().portalupdate);
    freeField(&w().reachabilityareas);
    freeField(&w().reachabilityareaindex);
    freeField(&w().areacontentstravelflags);
}

/// Adds an update to the end of the list (a B+ tree sorted on travel time
/// would make for faster updates)
fn append(start: *[*c]Update, end: *[*c]Update, update: *Update) void {
    if (update.inlist != 0) return;
    update.next = null;
    update.prev = end.*;
    if (end.* != null) end.*.*.next = update else start.* = update;
    end.* = update;
    update.inlist = c.qtrue;
}

/// The first update of the list, taken off it
fn take(start: *[*c]Update, end: *[*c]Update) *Update {
    const update: *Update = start.*;
    if (update.next != null) update.next.*.prev = null else end.* = null;
    start.* = update.next;
    update.inlist = c.qfalse;
    return update;
}

export fn AAS_UpdateAreaRoutingCache(areacache: CacheP) void {
    numareacacheupdates += 1;
    const numreachabilityareas = cluster(areacache.*.cluster).numreachabilityareas;
    w().frameroutingupdates += 1;
    const badtravelflags = ~areacache.*.travelflags;
    const times = travelTimes(areacache);
    const exits = reachabilities(areacache);
    var clusterareanum = AAS_ClusterAreaNum(areacache.*.cluster, areacache.*.areanum);
    if (numreachabilityareas <= clusterareanum) return;
    var start: [*c]Update = areaUpdate(clusterareanum);
    var end: [*c]Update = start;
    start.*.areanum = areacache.*.areanum;
    // (from the start area itself no travel time within it)
    start.*.areatraveltimes = null;
    start.*.tmptraveltime = toShort(areacache.*.starttraveltime);
    times[idx(clusterareanum)] = toShort(areacache.*.starttraveltime);
    start.*.next = null;
    start.*.prev = null;
    while (start != null) {
        const cur = take(&start, &end);
        // all reversed reachability links
        var i: usize = 0;
        var revlink = reversed(cur.areanum).first;
        while (revlink != null) : ({
            revlink = revlink.*.next;
            i += 1;
        }) {
            const linknum = revlink.*.linknum;
            const reach = reachability(linknum);
            // an undesired travel type
            if (travelFlagForType(reach.traveltype) & badtravelflags != 0) continue;
            // not allowed into the next area
            if (settings(reach.areanum).areaflags & c.AREA_DISABLED != 0) continue;
            // the next area has a travel flag not allowed
            if (contentsTravelFlags(reach.areanum) & badtravelflags != 0) continue;
            // the area the reversed link leads to
            const nextareanum = revlink.*.areanum;
            const nextcluster = settings(nextareanum).cluster;
            // don't leave the cluster: an area of another, a portal not of
            // this one or an area of none would take the place of one of
            // this cluster's areas in the cache
            if (0 < nextcluster and nextcluster != areacache.*.cluster) continue;
            if (nextcluster == 0) continue;
            if (nextcluster < 0) {
                const p = portal(-nextcluster);
                if (p.frontcluster != areacache.*.cluster and p.backcluster != areacache.*.cluster) continue;
            }
            clusterareanum = AAS_ClusterAreaNum(areacache.*.cluster, nextareanum);
            if (numreachabilityareas <= clusterareanum) continue;
            // the time so far, through the current area and the reachability
            const within: c_int = if (cur.areatraveltimes != null) cur.areatraveltimes[i] else 0;
            const t = short(@as(c_int, cur.tmptraveltime) + within + reach.traveltime);
            const k = idx(clusterareanum);
            if (times[k] == 0 or t < times[k]) {
                const first = settings(nextareanum).firstreachablearea;
                times[k] = t;
                exits[k] = @truncate(@as(c_uint, @bitCast(linknum - first)));
                const next = areaUpdate(clusterareanum);
                next.areanum = nextareanum;
                next.tmptraveltime = t;
                next.areatraveltimes = areaTravelTimes(nextareanum, linknum - first).ptr;
                append(&start, &end, next);
            }
        }
    }
}

export fn AAS_GetAreaRoutingCache(clusternum: c_int, areanum: c_int, travelflags: c_int) CacheP {
    const list = &clusterCache(clusternum)[idx(AAS_ClusterAreaNum(clusternum, areanum))];
    // the cache with these travel flags
    var cache = list.*;
    while (cache != null) : (cache = cache.*.next) {
        if (cache.*.travelflags == travelflags) break;
    }
    if (cache == null) {
        cache = AAS_AllocRoutingCache(cluster(clusternum).numreachabilityareas);
        cache.*.cluster = clusternum;
        cache.*.areanum = areanum;
        copy(&area(areanum).center, &cache.*.origin);
        cache.*.starttraveltime = 1;
        cache.*.travelflags = travelflags;
        cache.*.prev = null;
        cache.*.next = list.*;
        if (list.* != null) list.*.*.prev = cache;
        list.* = cache;
        AAS_UpdateAreaRoutingCache(cache);
    } else {
        AAS_UnlinkCache(cache);
    }
    // accessed now
    cache.*.time = AAS_RoutingTime();
    cache.*.type = c.CACHETYPE_AREA;
    AAS_LinkCache(cache);
    return cache;
}

export fn AAS_UpdatePortalRoutingCache(portalcache: CacheP) void {
    numportalcacheupdates += 1;
    const times = travelTimes(portalcache);
    var start: [*c]Update = portalUpdate(w().numportals);
    var end: [*c]Update = start;
    start.*.cluster = portalcache.*.cluster;
    start.*.areanum = portalcache.*.areanum;
    start.*.tmptraveltime = toShort(portalcache.*.starttraveltime);
    // a portal to start from: its own time
    const clusternum = settings(portalcache.*.areanum).cluster;
    if (clusternum < 0) times[idx(-clusternum)] = toShort(portalcache.*.starttraveltime);
    start.*.next = null;
    start.*.prev = null;
    while (start != null) {
        const cur = take(&start, &end);
        const cl = cluster(cur.cluster);
        const cache = AAS_GetAreaRoutingCache(cur.cluster, cur.areanum, portalcache.*.travelflags);
        const cachetimes = travelTimes(cache);
        // all portals of the cluster
        var i: c_int = 0;
        while (i < cl.numportals) : (i += 1) {
            const portalnum = portalIndex(cl.firstportal + i);
            const p = portal(portalnum);
            // the portal of the current update
            if (p.areanum == cur.areanum) continue;
            const clusterareanum = AAS_ClusterAreaNum(cur.cluster, p.areanum);
            if (cl.numreachabilityareas <= clusterareanum) continue;
            var t = cachetimes[idx(clusterareanum)];
            if (t == 0) continue;
            t +%= cur.tmptraveltime;
            const k = idx(portalnum);
            if (times[k] == 0 or t < times[k]) {
                times[k] = t;
                const next = portalUpdate(portalnum);
                next.cluster = if (p.frontcluster == cur.cluster) p.backcluster else p.frontcluster;
                next.areanum = p.areanum;
                // and the time through the portal area itself
                next.tmptraveltime = short(@as(c_int, t) + portalMaxTravelTime(portalnum));
                append(&start, &end, next);
            }
        }
    }
}

export fn AAS_GetPortalRoutingCache(clusternum: c_int, areanum: c_int, travelflags: c_int) CacheP {
    const list = &portalCache()[idx(areanum)];
    var cache = list.*;
    while (cache != null) : (cache = cache.*.next) {
        if (cache.*.travelflags == travelflags) break;
    }
    if (cache == null) {
        cache = AAS_AllocRoutingCache(w().numportals);
        cache.*.cluster = clusternum;
        cache.*.areanum = areanum;
        copy(&area(areanum).center, &cache.*.origin);
        cache.*.starttraveltime = 1;
        cache.*.travelflags = travelflags;
        cache.*.prev = null;
        cache.*.next = list.*;
        if (list.* != null) list.*.*.prev = cache;
        list.* = cache;
        AAS_UpdatePortalRoutingCache(cache);
    } else {
        AAS_UnlinkCache(cache);
    }
    cache.*.time = AAS_RoutingTime();
    cache.*.type = c.CACHETYPE_PORTAL;
    AAS_LinkCache(cache);
    return cache;
}

export fn AAS_AreaRouteToGoalArea(areanum: c_int, origin: Vec, goalareanum: c_int, travelflags_in: c_int, traveltime: *c_int, reachnum: *c_int) c_int {
    var travelflags = travelflags_in;
    if (w().initialized == 0) return c.qfalse;
    if (areanum == goalareanum) {
        traveltime.* = 1;
        reachnum.* = 0;
        return c.qtrue;
    }
    if (areanum <= 0 or w().numareas <= areanum) {
        if (c.bot_developer != 0) print(c.PRT_ERROR, "AAS_AreaTravelTimeToGoalArea: areanum %d out of range\n", .{areanum});
        return c.qfalse;
    }
    if (goalareanum <= 0 or w().numareas <= goalareanum) {
        if (c.bot_developer != 0) print(c.PRT_ERROR, "AAS_AreaTravelTimeToGoalArea: goalareanum %d out of range\n", .{goalareanum});
        return c.qfalse;
    }
    // an area in no cluster: no route (and cluster 0 has no caches)
    if (settings(areanum).cluster == 0 or settings(goalareanum).cluster == 0) return c.qfalse;
    // keep the routing cache from growing too large
    while (c.AvailableMemory() < 1 * 1024 * 1024) {
        if (AAS_FreeOldestCache() == 0) break;
    }
    if (c.AAS_AreaDoNotEnter(areanum) != 0 or c.AAS_AreaDoNotEnter(goalareanum) != 0) travelflags |= c.TFL_DONOTENTER;
    var clusternum = settings(areanum).cluster;
    var goalclusternum = settings(goalareanum).cluster;
    if (clusternum < 0 and 0 < goalclusternum) {
        // the area is a portal of the goal area's cluster
        const p = portal(-clusternum);
        if (p.frontcluster == goalclusternum or p.backcluster == goalclusternum) clusternum = goalclusternum;
    } else if (0 < clusternum and goalclusternum < 0) {
        // the goal area is a portal of the area's cluster
        const p = portal(-goalclusternum);
        if (p.frontcluster == clusternum or p.backcluster == clusternum) goalclusternum = clusternum;
    }
    // both in the same cluster (there might be a shorter route through
    // another, but we don't care)
    if (0 < clusternum and 0 < goalclusternum and clusternum == goalclusternum) {
        const areacache = AAS_GetAreaRoutingCache(clusternum, goalareanum, travelflags);
        const clusterareanum = AAS_ClusterAreaNum(clusternum, areanum);
        // not a reachability area
        if (cluster(clusternum).numreachabilityareas <= clusterareanum) return 0;
        const k = idx(clusterareanum);
        const t = travelTimes(areacache)[k];
        if (t != 0) {
            reachnum.* = settings(areanum).firstreachablearea + reachabilities(areacache)[k];
            if (origin == null) {
                traveltime.* = t;
                return c.qtrue;
            }
            const reach = reachability(reachnum.*);
            traveltime.* = @as(c_int, t) + AAS_AreaTravelTime(areanum, origin, &reach.start);
            return c.qtrue;
        }
    }
    clusternum = settings(areanum).cluster;
    goalclusternum = settings(goalareanum).cluster;
    // a portal for the goal: taken as in its front cluster
    if (goalclusternum < 0) goalclusternum = portal(-goalclusternum).frontcluster;
    const portalcache = AAS_GetPortalRoutingCache(goalclusternum, goalareanum, travelflags);
    const portaltimes = travelTimes(portalcache);
    // the area is a portal: straight from the portal cache
    if (clusternum < 0) {
        traveltime.* = portaltimes[idx(-clusternum)];
        reachnum.* = settings(areanum).firstreachablearea + reachabilities(portalcache)[idx(-clusternum)];
        return c.qtrue;
    }
    var besttime: u16 = 0;
    var bestreachnum: c_int = -1;
    const cl = cluster(clusternum);
    // the portal of the area's cluster towards the goal area
    var i: c_int = 0;
    while (i < cl.numportals) : (i += 1) {
        const portalnum = portalIndex(cl.firstportal + i);
        // the goal can't be reached from the portal
        if (portaltimes[idx(portalnum)] == 0) continue;
        const p = portal(portalnum);
        const areacache = AAS_GetAreaRoutingCache(clusternum, p.areanum, travelflags);
        const clusterareanum = AAS_ClusterAreaNum(clusternum, areanum);
        if (cl.numreachabilityareas <= clusterareanum) continue;
        const k = idx(clusterareanum);
        const areatime = travelTimes(areacache)[k];
        // the portal can't be reached from the area
        if (areatime == 0) continue;
        // from the portal to the goal plus towards the portal, plus the most
        // time through the portal area (which reachability led into it isn't
        // known)
        var t = portaltimes[idx(portalnum)] +% areatime;
        t = short(@as(c_int, t) + portalMaxTravelTime(portalnum));
        reachnum.* = settings(areanum).firstreachablearea + reachabilities(areacache)[k];
        if (origin != null) {
            const reach = reachability(reachnum.*);
            t +%= AAS_AreaTravelTime(areanum, origin, &reach.start);
        }
        if (besttime == 0 or t < besttime) {
            bestreachnum = reachnum.*;
            besttime = t;
        }
    }
    if (bestreachnum < 0) return c.qfalse;
    reachnum.* = bestreachnum;
    traveltime.* = besttime;
    return c.qtrue;
}

pub export fn AAS_AreaTravelTimeToGoalArea(areanum: c_int, origin: Vec, goalareanum: c_int, travelflags: c_int) c_int {
    var traveltime: c_int = 0;
    var reachnum: c_int = 0;
    if (AAS_AreaRouteToGoalArea(areanum, origin, goalareanum, travelflags, &traveltime, &reachnum) != 0) return traveltime;
    return 0;
}

export fn AAS_AreaReachabilityToGoalArea(areanum: c_int, origin: Vec, goalareanum: c_int, travelflags: c_int) c_int {
    var traveltime: c_int = 0;
    var reachnum: c_int = 0;
    if (AAS_AreaRouteToGoalArea(areanum, origin, goalareanum, travelflags, &traveltime, &reachnum) != 0) return reachnum;
    return 0;
}

/// Predicts the route and stops on one of the stop events.  The time of each
/// step is taken from the start (areanum, origin), as the C does.
export fn AAS_PredictRoute(route: *c.aas_predictroute_t, areanum: c_int, origin: Vec, goalareanum: c_int, travelflags: c_int, maxareas: c_int, maxtime: c_int, stopevent: c_int, stopcontents: c_int, stoptfl: c_int, stopareanum: c_int) c_int {
    route.stopevent = c.RSE_NONE;
    route.endarea = goalareanum;
    route.endcontents = 0;
    route.endtravelflags = 0;
    copy(origin, &route.endpos);
    route.time = 0;
    var curareanum = areanum;
    var curorigin: [3]f32 = .{ origin[0], origin[1], origin[2] };
    var i: c_int = 0;
    while (curareanum != goalareanum and (maxareas == 0 or i < maxareas) and i < w().numareas) : (i += 1) {
        const reachnum = AAS_AreaReachabilityToGoalArea(curareanum, &curorigin, goalareanum, travelflags);
        if (reachnum == 0) {
            route.stopevent = c.RSE_NOROUTE;
            return c.qfalse;
        }
        const reach = reachability(reachnum);
        if (stopevent & c.RSE_USETRAVELTYPE != 0) {
            if (travelFlagForType(reach.traveltype) & stoptfl != 0) {
                route.stopevent = c.RSE_USETRAVELTYPE;
                route.endarea = curareanum;
                route.endcontents = settings(curareanum).contents;
                route.endtravelflags = travelFlagForType(reach.traveltype);
                copy(&reach.start, &route.endpos);
                return c.qtrue;
            }
            if (contentsTravelFlags(reach.areanum) & stoptfl != 0) {
                route.stopevent = c.RSE_USETRAVELTYPE;
                route.endarea = reach.areanum;
                route.endcontents = settings(reach.areanum).contents;
                route.endtravelflags = contentsTravelFlags(reach.areanum);
                copy(&reach.end, &route.endpos);
                route.time += AAS_AreaTravelTime(areanum, origin, &reach.start);
                route.time += reach.traveltime;
                return c.qtrue;
            }
        }
        const reachareas = &w().reachabilityareas[0..idx(w().reachabilitysize)][idx(reachnum)];
        var j: c_int = 0;
        while (j < reachareas.numareas + 1) : (j += 1) {
            const testareanum = if (reachareas.numareas <= j)
                reach.areanum
            else
                w().reachabilityareaindex[0 .. idx(w().reachabilitysize) * MAX_REACHABILITYPASSAREAS][idx(reachareas.firstarea + j)];
            if (stopevent & c.RSE_ENTERCONTENTS != 0) {
                if (settings(testareanum).contents & stopcontents != 0) {
                    route.stopevent = c.RSE_ENTERCONTENTS;
                    route.endarea = testareanum;
                    route.endcontents = settings(testareanum).contents;
                    copy(&reach.end, &route.endpos);
                    route.time += AAS_AreaTravelTime(areanum, origin, &reach.start);
                    route.time += reach.traveltime;
                    return c.qtrue;
                }
            }
            if (stopevent & c.RSE_ENTERAREA != 0) {
                if (testareanum == stopareanum) {
                    route.stopevent = c.RSE_ENTERAREA;
                    route.endarea = testareanum;
                    route.endcontents = settings(testareanum).contents;
                    copy(&reach.start, &route.endpos);
                    return c.qtrue;
                }
            }
        }
        route.time += AAS_AreaTravelTime(areanum, origin, &reach.start);
        route.time += reach.traveltime;
        route.endarea = reach.areanum;
        route.endcontents = settings(reach.areanum).contents;
        route.endtravelflags = travelFlagForType(reach.traveltype);
        copy(&reach.end, &route.endpos);
        curareanum = reach.areanum;
        curorigin = reach.end;
        if (maxtime != 0 and maxtime < route.time) break;
    }
    if (curareanum != goalareanum) return c.qfalse;
    return c.qtrue;
}

export fn AAS_BridgeWalkable(areanum: c_int) c_int {
    _ = areanum;
    return c.qfalse;
}

export fn AAS_ReachabilityFromNum(num: c_int, reach: *c.aas_reachability_t) void {
    if (w().initialized == 0 or num < 0 or w().reachabilitysize <= num) {
        reach.* = std.mem.zeroes(c.aas_reachability_t);
        return;
    }
    reach.* = reachability(num).*;
}

export fn AAS_NextAreaReachability(areanum: c_int, reachnum_in: c_int) c_int {
    var reachnum = reachnum_in;
    if (w().initialized == 0) return 0;
    if (areanum <= 0 or w().numareas <= areanum) {
        print(c.PRT_ERROR, "AAS_NextAreaReachability: areanum %d out of range\n", .{areanum});
        return 0;
    }
    const s = settings(areanum);
    if (reachnum == 0) return s.firstreachablearea;
    if (reachnum < s.firstreachablearea) {
        print(c.PRT_FATAL, "AAS_NextAreaReachability: reachnum < settings->firstreachableara", .{});
        return 0;
    }
    reachnum += 1;
    if (s.firstreachablearea + s.numreachableareas <= reachnum) return 0;
    return reachnum;
}

export fn AAS_NextModelReachability(num_in: c_int, modelnum: c_int) c_int {
    var num = num_in;
    if (num <= 0)
        num = 1
    else if (w().reachabilitysize <= num)
        return 0
    else
        num += 1;
    var i = num;
    while (i < w().reachabilitysize) : (i += 1) {
        const reach = reachability(i);
        const t = reach.traveltype & c.TRAVELTYPE_MASK;
        if (t == c.TRAVEL_ELEVATOR) {
            if (reach.facenum == modelnum) return i;
        } else if (t == c.TRAVEL_FUNCBOB) {
            if (reach.facenum & 0x0000FFFF == modelnum) return i;
        }
    }
    return 0;
}

/// q_shared.h's random()
fn random() f32 {
    return cast(f32, c.rand() & 0x7fff) / @as(f32, 0x7fff);
}

export fn AAS_RandomGoalArea(areanum: c_int, travelflags: c_int, goalareanum: *c_int, goalorigin: Vec) c_int {
    // no reachabilities
    if (c.AAS_AreaReachability(areanum) == 0) return c.qfalse;
    var n = toInt(cast(f32, w().numareas) * random());
    var i: c_int = 0;
    while (i < w().numareas) : (i += 1) {
        if (n <= 0) n = 1;
        if (w().numareas <= n) n = 1;
        if (c.AAS_AreaReachability(n) != 0) {
            const t = AAS_AreaTravelTimeToGoalArea(areanum, &area(areanum).center, n, travelflags);
            // reachable
            if (0 < t) {
                if (c.AAS_AreaSwim(n) != 0) {
                    goalareanum.* = n;
                    copy(&area(n).center, goalorigin);
                    return c.qtrue;
                }
                var start: [3]f32 = area(n).center;
                if (c.AAS_PointAreaNum(&start) == 0)
                    c.Log_Write(@constCast("area %d center %f %f %f in solid?"), n, @as(f64, start[0]), @as(f64, start[1]), @as(f64, start[2]));
                var end = start;
                end[2] -= 300;
                var trace = c.AAS_TraceClientBBox(&start, &end, c.PRESENCE_CROUCH, -1);
                if (trace.startsolid == 0 and trace.fraction < 1 and c.AAS_PointAreaNum(&trace.endpos) == n) {
                    if (300 < c.AAS_AreaGroundFaceArea(n)) {
                        goalareanum.* = n;
                        copy(&trace.endpos, goalorigin);
                        return c.qtrue;
                    }
                }
            }
        }
        n += 1;
    }
    return c.qfalse;
}

export fn AAS_AreaVisible(srcarea: c_int, destarea: c_int) c_int {
    _ = srcarea;
    _ = destarea;
    return c.qfalse;
}

export fn DistancePointToLine(v1: Vec, v2: Vec, point: Vec) f32 {
    var p2: [3]f32 = undefined;
    c.AAS_ProjectPointOntoVector(point, v1, v2, &p2);
    return length(sub(point, &p2));
}

export fn AAS_NearestHideArea(srcnum: c_int, origin: Vec, areanum: c_int, enemynum: c_int, enemyorigin: Vec, enemyareanum: c_int, travelflags: c_int) c_int {
    _ = srcnum;
    _ = enemynum;
    const numareas = idx(w().numareas);
    const hidetraveltimes = getCleared(u16, numareas)[0..numareas];
    defer free(hidetraveltimes.ptr);
    // the routing over all areas: update fields for each
    const updates = getCleared(Update, numareas)[0..numareas];
    defer free(updates.ptr);
    var besttraveltime: u16 = 0;
    var bestarea: c_int = 0;
    // taken as visible
    const startVisible = true;
    const badtravelflags = ~travelflags;
    var start: [*c]Update = &updates[idx(areanum)];
    var end: [*c]Update = start;
    start.*.areanum = areanum;
    copy(origin, &start.*.start);
    start.*.tmptraveltime = 0;
    start.*.next = null;
    start.*.prev = null;
    while (start != null) {
        const cur = take(&start, &end);
        // all reachabilities of the area
        const s = settings(cur.areanum);
        var i: c_int = 0;
        while (i < s.numreachableareas) : (i += 1) {
            const reach = reachability(s.firstreachablearea + i);
            // an undesired travel type
            if (travelFlagForType(reach.traveltype) & badtravelflags != 0) continue;
            if (contentsTravelFlags(reach.areanum) & badtravelflags != 0) continue;
            const nextareanum = reach.areanum;
            // not into the enemy's area
            if (nextareanum == enemyareanum) continue;
            // the time so far, through the current area and the reachability
            var t = short(@as(c_int, cur.tmptraveltime) + AAS_AreaTravelTime(cur.areanum, &cur.start, &reach.start) + reach.traveltime);
            // keep away from the enemy
            var p: [3]f32 = undefined;
            c.AAS_ProjectPointOntoVector(enemyorigin, &cur.start, &reach.end, &p);
            var j: usize = 0;
            while (j < 3) : (j += 1) {
                if ((cur.start[j] < p[j] and reach.end[j] < p[j]) or
                    (p[j] < cur.start[j] and p[j] < reach.end[j])) break;
            }
            const v2 = if (j < 3) sub(enemyorigin, &reach.end) else sub(enemyorigin, &p);
            const dist2 = length(v2);
            // never through the enemy
            if (dist2 < 40) continue;
            const dist1 = length(sub(enemyorigin, &cur.start));
            if (dist2 < dist1) t = toShort(cast(f32, t) + (dist1 - dist2) * 10);
            // not seen at the start: don't move into the enemy's view
            if (!startVisible and AAS_AreaVisible(enemyareanum, nextareanum) != 0) continue;
            if (besttraveltime != 0 and besttraveltime <= t) continue;
            const k = idx(nextareanum);
            if (hidetraveltimes[k] == 0 or t < hidetraveltimes[k]) {
                // the next area can't be seen from the enemy's
                if (AAS_AreaVisible(enemyareanum, nextareanum) == 0) {
                    besttraveltime = t;
                    bestarea = nextareanum;
                }
                hidetraveltimes[k] = t;
                const next = &updates[k];
                next.areanum = nextareanum;
                next.tmptraveltime = t;
                // where the area was entered
                copy(&reach.end, &next.start);
                append(&start, &end, next);
            }
        }
    }
    return bestarea;
}
