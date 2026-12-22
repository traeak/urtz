//! The bot library's AAS sampling (be_aas_sample.c): which area a point is
//! in, box traces and area traces through the AAS BSP tree, faces a point is
//! in, and the links that put entities into the areas they touch.  The rest
//! of the bot library, still C, calls these by their C names.
//!
//! Faults of the C, fixed here and in the C (tested in move_test.zig):
//!  - AAS_PointReachabilityAreaIndex took a portal's front cluster and then
//!    read the portal again by the minus of that cluster, before the portals;
//!  - AAS_InitAASLinkHeap with no links (max_aaslinks 0 or less) wrote the
//!    first and the one before the first of an empty heap.
//! Kept as the C does them: a trace's fraction divides by zero for a line of
//! no length that hits an entity.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

const Vec = [*c]f32;
const Link = c.aas_link_t;
const LinkP = [*c]Link;
const Trace = c.aas_trace_t;

const BBOX_NORMAL_EPSILON: f64 = 0.001;
const TRACEPLANE_EPSILON: f64 = 0.125;
/// Entries of a trace's stack and of a link's
const TRACESTACK = 127;
const LINKSTACK = 128;

const TraceStack = struct {
    start: [3]f32,
    end: [3]f32,
    planenum: c_int,
    nodenum: c_int,
};

export var numaaslinks: c_int = 0;

// ---- aasworld's arrays, with their lengths ------------------------------

fn idx(i: anytype) usize {
    return cast(usize, i);
}

fn w() *c.aas_t {
    return &c.aasworld;
}

fn node(n: c_int) *c.aas_node_t {
    return &w().nodes[0..idx(w().numnodes)][idx(n)];
}

fn plane(n: c_int) *c.aas_plane_t {
    return &w().planes[0..idx(w().numplanes)][idx(n)];
}

fn settings(n: c_int) *c.aas_areasettings_t {
    return &w().areasettings[0..idx(w().numareasettings)][idx(n)];
}

fn area(n: c_int) *c.aas_area_t {
    return &w().areas[0..idx(w().numareas)][idx(n)];
}

fn face(n: c_int) *c.aas_face_t {
    return &w().faces[0..idx(w().numfaces)][idx(n)];
}

fn faceIndex(n: c_int) c_int {
    return w().faceindex[0..idx(w().faceindexsize)][idx(n)];
}

fn edge(n: c_int) *c.aas_edge_t {
    return &w().edges[0..idx(w().numedges)][idx(n)];
}

fn edgeIndex(n: c_int) c_int {
    return w().edgeindex[0..idx(w().edgeindexsize)][idx(n)];
}

fn vertex(n: c_int) Vec {
    return &w().vertexes[0..idx(w().numvertexes)][idx(n)];
}

fn portal(n: c_int) *c.aas_portal_t {
    return &w().portals[0..idx(w().numportals)][idx(n)];
}

fn cluster(n: c_int) *c.aas_cluster_t {
    return &w().clusters[0..idx(w().numclusters)][idx(n)];
}

fn linked(n: c_int) *LinkP {
    return &w().arealinkedentities[0..idx(w().numareas)][idx(n)];
}

/// abs() of an int, as C's (INT_MIN stays)
fn iabs(i: c_int) c_int {
    return if (i < 0) -%i else i;
}

fn print(kind: c_int, comptime fmt: []const u8, args: anytype) void {
    @call(.auto, c.botimport.Print.?, .{ kind, @as([*c]u8, @constCast(fmt.ptr)) } ++ args);
}

fn dot(a: anytype, b: anytype) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// q_shared.h's VectorLength (a float's sum, sqrt in double)
fn length(v: [3]f32) f32 {
    const sum = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
    return cast(f32, @sqrt(@as(f64, sum)));
}

fn copy(from: anytype, to: anytype) void {
    to[0] = from[0];
    to[1] = from[1];
    to[2] = from[2];
}

fn sub(a: anytype, b: anytype) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

// ---- presence, the link heap ----------------------------------------------

pub export fn AAS_PresenceTypeBoundingBox(presencetype: c_int, mins: Vec, maxs: Vec) void {
    const boxmins = [3][3]f32{ .{ 0, 0, 0 }, .{ -15, -15, -24 }, .{ -15, -15, -24 } };
    const boxmaxs = [3][3]f32{ .{ 0, 0, 0 }, .{ 15, 15, 32 }, .{ 15, 15, 8 } };
    var index: usize = undefined;
    if (presencetype == c.PRESENCE_NORMAL) {
        index = 1;
    } else if (presencetype == c.PRESENCE_CROUCH) {
        index = 2;
    } else {
        print(c.PRT_FATAL, "AAS_PresenceTypeBoundingBox: unknown presence type\n", .{});
        index = 2;
    }
    copy(boxmins[index], mins);
    copy(boxmaxs[index], maxs);
}

/// (int) of a float as x86's cvttss2si: past an int (or NaN) it is INT_MIN
fn toInt(f: f32) c_int {
    if (-2147483648.0 <= f and f < 2147483648.0) return cast(c_int, f);
    return std.math.minInt(c_int);
}

export fn AAS_InitAASLinkHeap() void {
    var max_aaslinks = w().linkheapsize;
    // if there's no link heap present
    if (w().linkheap == null) {
        max_aaslinks = toInt(c.LibVarValue(@constCast("max_aaslinks"), @constCast("6144")));
        if (max_aaslinks < 0) max_aaslinks = 0;
        w().linkheapsize = max_aaslinks;
        w().linkheap = @ptrCast(@alignCast(c.GetHunkMemory(cast(c_ulong, idx(max_aaslinks) * @sizeOf(Link)))));
    }
    numaaslinks = max_aaslinks;
    // no links: none free (the C wrote the first and the one before it)
    if (max_aaslinks <= 0) {
        w().freelinks = null;
        return;
    }
    // link the links on the heap
    const heap = w().linkheap[0..idx(max_aaslinks)];
    const n = heap.len;
    for (heap, 0..) |*l, i| {
        l.prev_ent = if (i == 0) null else &heap[i - 1];
        l.next_ent = if (i + 1 == n) null else &heap[i + 1];
    }
    // pointer to the first free link
    w().freelinks = &heap[0];
}

export fn AAS_FreeAASLinkHeap() void {
    if (w().linkheap != null) c.FreeMemory(@ptrCast(w().linkheap));
    w().linkheap = null;
    w().linkheapsize = 0;
}

export fn AAS_AllocAASLink() LinkP {
    const link = w().freelinks;
    if (link == null) {
        if (c.bot_developer != 0) print(c.PRT_FATAL, "empty aas link heap\n", .{});
        return null;
    }
    w().freelinks = w().freelinks.*.next_ent;
    if (w().freelinks != null) w().freelinks.*.prev_ent = null;
    numaaslinks -= 1;
    return link;
}

export fn AAS_DeAllocAASLink(link: LinkP) void {
    if (w().freelinks != null) w().freelinks.*.prev_ent = link;
    link.*.prev_ent = null;
    link.*.next_ent = w().freelinks;
    link.*.prev_area = null;
    link.*.next_area = null;
    w().freelinks = link;
    numaaslinks += 1;
}

export fn AAS_InitAASLinkedEntities() void {
    if (w().loaded == 0) return;
    if (w().arealinkedentities != null) c.FreeMemory(@ptrCast(w().arealinkedentities));
    w().arealinkedentities = @ptrCast(@alignCast(c.GetClearedHunkMemory(cast(c_ulong, idx(w().numareas) * @sizeOf(LinkP)))));
}

export fn AAS_FreeAASLinkedEntities() void {
    if (w().arealinkedentities != null) c.FreeMemory(@ptrCast(w().arealinkedentities));
    w().arealinkedentities = null;
}

// ---- points --------------------------------------------------------------

pub export fn AAS_PointAreaNum(point: Vec) c_int {
    if (w().loaded == 0) {
        print(c.PRT_ERROR, "AAS_PointAreaNum: aas not loaded\n", .{});
        return 0;
    }
    // start with node 1 because node zero is a dummy used for solid leafs
    var nodenum: c_int = 1;
    while (0 < nodenum) {
        const n = node(nodenum);
        const p = plane(n.planenum);
        const dist = dot(point, p.normal) - p.dist;
        nodenum = if (0 < dist) n.children[0] else n.children[1];
    }
    return -nodenum;
}

export fn AAS_PointReachabilityAreaIndex(origin: Vec) c_int {
    if (w().initialized == 0) return 0;
    if (origin == null) {
        var index: c_int = 0;
        var i: c_int = 0;
        while (i < w().numclusters) : (i += 1) index += cluster(i).numreachabilityareas;
        return index;
    }
    var areanum = AAS_PointAreaNum(origin);
    if (areanum == 0 or c.AAS_AreaReachability(areanum) == 0) return 0;
    var clusternum = settings(areanum).cluster;
    areanum = settings(areanum).clusterareanum;
    if (clusternum < 0) {
        const p = portal(-clusternum);
        clusternum = p.frontcluster;
        areanum = p.clusterareanum[0];
    }
    var index: c_int = 0;
    var i: c_int = 0;
    while (i < clusternum) : (i += 1) index += cluster(i).numreachabilityareas;
    return index + areanum;
}

export fn AAS_AreaCluster(areanum: c_int) c_int {
    if (areanum <= 0 or w().numareas <= areanum) {
        print(c.PRT_ERROR, "AAS_AreaCluster: invalid area number\n", .{});
        return 0;
    }
    return settings(areanum).cluster;
}

export fn AAS_AreaPresenceType(areanum: c_int) c_int {
    if (w().loaded == 0) return 0;
    if (areanum <= 0 or w().numareas <= areanum) {
        print(c.PRT_ERROR, "AAS_AreaPresenceType: invalid area number\n", .{});
        return 0;
    }
    return settings(areanum).presencetype;
}

pub export fn AAS_PointPresenceType(point: Vec) c_int {
    if (w().loaded == 0) return 0;
    const areanum = AAS_PointAreaNum(point);
    if (areanum == 0) return c.PRESENCE_NONE;
    return settings(areanum).presencetype;
}

export fn AAS_BoxOriginDistanceFromPlane(normal: Vec, mins: Vec, maxs: Vec, side: c_int) f32 {
    var v1: [3]f32 = undefined;
    for (0..3) |i| {
        const n: f64 = normal[i];
        // the point of the box that would be one of the first to collide
        v1[i] = if (BBOX_NORMAL_EPSILON < n)
            (if (side != 0) maxs[i] else mins[i])
        else if (n < -BBOX_NORMAL_EPSILON)
            (if (side != 0) mins[i] else maxs[i])
        else
            0;
    }
    const v2 = [3]f32{ -normal[0], -normal[1], -normal[2] };
    return dot(v1, v2);
}

export fn AAS_AreaEntityCollision(areanum: c_int, start: Vec, end: Vec, presencetype: c_int, passent: c_int, trace: *Trace) c.qboolean {
    var boxmins: [3]f32 = undefined;
    var boxmaxs: [3]f32 = undefined;
    AAS_PresenceTypeBoundingBox(presencetype, &boxmins, &boxmaxs);
    var bsptrace = std.mem.zeroes(c.bsp_trace_t);
    bsptrace.fraction = 1;
    var collision = false;
    var link = linked(areanum).*;
    while (link != null) : (link = link.*.next_ent) {
        // ignore the pass entity
        if (link.*.entnum == passent) continue;
        if (c.AAS_EntityCollision(link.*.entnum, start, &boxmins, &boxmaxs, end, c.CONTENTS_SOLID | c.CONTENTS_PLAYERCLIP, &bsptrace) != 0)
            collision = true;
    }
    if (!collision) return c.qfalse;
    trace.startsolid = bsptrace.startsolid;
    trace.ent = bsptrace.ent;
    copy(bsptrace.endpos, &trace.endpos);
    trace.area = 0;
    trace.planenum = 0;
    return c.qtrue;
}

// ---- traces --------------------------------------------------------------

/// The plane hit going into a leaf the trace can't be in (solid or of
/// another presence): where it stopped, and the plane facing the start
fn hit(trace: *Trace, s: *TraceStack, start: Vec, end: Vec, areanum: c_int) void {
    var v1: [3]f32 = .{ 0, 0, 0 };
    // no epsilons: the points are the same when both are the start point
    if (s.start[0] == start[0] and s.start[1] == start[1] and s.start[2] == start[2]) {
        trace.startsolid = c.qtrue;
        trace.fraction = 0.0;
    } else {
        trace.startsolid = c.qfalse;
        v1 = sub(end, start);
        const v2 = sub(&s.start, start);
        const len = length(v2);
        trace.fraction = len / c.VectorNormalize(&v1);
        for (0..3) |i| s.start[i] = cast(f32, @as(f64, s.start[i]) + @as(f64, v1[i]) * -0.125);
    }
    copy(s.start, &trace.endpos);
    trace.ent = 0;
    trace.area = areanum;
    trace.planenum = s.planenum;
    // always take the plane with normal facing towards the trace start
    if (0 < dot(v1, plane(trace.planenum).normal)) trace.planenum ^= 1;
}

pub export fn AAS_TraceClientBBox(start: Vec, end: Vec, presencetype: c_int, passent: c_int) Trace {
    var trace = std.mem.zeroes(Trace);
    if (w().loaded == 0) return trace;

    var stack: [TRACESTACK]TraceStack = undefined;
    var sp: usize = 0;
    // we start with the whole line on the stack, at the root of the tree
    copy(start, &stack[0].start);
    copy(end, &stack[0].end);
    stack[0].planenum = 0;
    stack[0].nodenum = 1;
    sp = 1;

    while (true) {
        // the trace stack is empty: the line ended up in areas, nothing hit
        if (sp == 0) {
            trace.startsolid = c.qfalse;
            trace.fraction = 1.0;
            copy(end, &trace.endpos);
            trace.ent = 0;
            trace.area = 0;
            trace.planenum = 0;
            return trace;
        }
        sp -= 1;
        const s = &stack[sp];
        const nodenum = s.nodenum;
        // an area
        if (nodenum < 0) {
            // can't enter the area because it hasn't got the right presence type
            if (settings(-nodenum).presencetype & presencetype == 0) {
                hit(&trace, s, start, end, -nodenum);
                return trace;
            }
            if (0 <= passent) {
                if (AAS_AreaEntityCollision(-nodenum, &s.start, &s.end, presencetype, passent, &trace) != 0) {
                    if (trace.startsolid == 0) {
                        const v1 = sub(end, start);
                        const v2 = sub(&trace.endpos, start);
                        trace.fraction = length(v2) / length(v1);
                    }
                    return trace;
                }
            }
            trace.lastarea = -nodenum;
            continue;
        }
        // a solid leaf
        if (nodenum == 0) {
            hit(&trace, s, start, end, 0);
            return trace;
        }
        const n = node(nodenum);
        const cur_start = s.start;
        const cur_end = s.end;
        const p = plane(n.planenum);
        var front = dot(cur_start, p.normal) - p.dist;
        const back = dot(cur_end, p.normal) - p.dist;
        // the whole line in front: only the front child
        if (0 <= front and 0 <= back) {
            s.nodenum = n.children[0];
            sp += 1;
            if (TRACESTACK <= sp) {
                print(c.PRT_ERROR, "AAS_TraceBoundingBox: stack overflow\n", .{});
                return trace;
            }
        } else if (front < 0 and back < 0) {
            s.nodenum = n.children[1];
            sp += 1;
            if (TRACESTACK <= sp) {
                print(c.PRT_ERROR, "AAS_TraceBoundingBox: stack overflow\n", .{});
                return trace;
            }
        } else {
            // both sides of the node
            const tmpplanenum = s.planenum;
            if (front == back) front -= 0.001;
            // the split point, TRACEPLANE_EPSILON on the near side
            const fb: f64 = front - back;
            var frac: f32 = if (front < 0)
                cast(f32, (@as(f64, front) + TRACEPLANE_EPSILON) / fb)
            else
                cast(f32, (@as(f64, front) - TRACEPLANE_EPSILON) / fb);
            if (frac < 0) {
                frac = 0.001;
            } else if (1 < frac) {
                frac = 0.999;
            }
            var cur_mid: [3]f32 = undefined;
            for (0..3) |i| cur_mid[i] = cur_start[i] + (cur_end[i] - cur_start[i]) * frac;
            const side: usize = @intFromBool(front < 0);
            // first the end part of the line (its end still on the stack)
            s.start = cur_mid;
            s.planenum = n.planenum;
            s.nodenum = n.children[1 - side];
            sp += 1;
            if (TRACESTACK <= sp) {
                print(c.PRT_ERROR, "AAS_TraceBoundingBox: stack overflow\n", .{});
                return trace;
            }
            // then the part near the start, which goes first
            const t = &stack[sp];
            t.start = cur_start;
            t.end = cur_mid;
            t.planenum = tmpplanenum;
            t.nodenum = n.children[side];
            sp += 1;
            if (TRACESTACK <= sp) {
                print(c.PRT_ERROR, "AAS_TraceBoundingBox: stack overflow\n", .{});
                return trace;
            }
        }
    }
}

pub export fn AAS_TraceAreas(start: Vec, end: Vec, areas: [*c]c_int, points: [*c]c.vec3_t, maxareas: c_int) c_int {
    var numareas: c_int = 0;
    areas[0] = 0;
    if (w().loaded == 0) return numareas;

    var stack: [TRACESTACK]TraceStack = undefined;
    copy(start, &stack[0].start);
    copy(end, &stack[0].end);
    stack[0].planenum = 0;
    stack[0].nodenum = 1;
    var sp: usize = 1;

    while (true) {
        if (sp == 0) return numareas;
        sp -= 1;
        const s = &stack[sp];
        const nodenum = s.nodenum;
        // an area
        if (nodenum < 0) {
            areas[idx(numareas)] = -nodenum;
            if (points != null) copy(s.start, &points[idx(numareas)]);
            numareas += 1;
            if (maxareas <= numareas) return numareas;
            continue;
        }
        // a solid leaf
        if (nodenum == 0) continue;
        const n = node(nodenum);
        const cur_start = s.start;
        const cur_end = s.end;
        const p = plane(n.planenum);
        const front = dot(cur_start, p.normal) - p.dist;
        const back = dot(cur_end, p.normal) - p.dist;
        if (0 < front and 0 < back) {
            s.nodenum = n.children[0];
            sp += 1;
            if (TRACESTACK <= sp) {
                print(c.PRT_ERROR, "AAS_TraceAreas: stack overflow\n", .{});
                return numareas;
            }
        } else if (front <= 0 and back <= 0) {
            s.nodenum = n.children[1];
            sp += 1;
            if (TRACESTACK <= sp) {
                print(c.PRT_ERROR, "AAS_TraceAreas: stack overflow\n", .{});
                return numareas;
            }
        } else {
            const tmpplanenum = s.planenum;
            var frac = front / (front - back);
            if (frac < 0) {
                frac = 0;
            } else if (1 < frac) {
                frac = 1;
            }
            var cur_mid: [3]f32 = undefined;
            for (0..3) |i| cur_mid[i] = cur_start[i] + (cur_end[i] - cur_start[i]) * frac;
            const side: usize = @intFromBool(front < 0);
            s.start = cur_mid;
            s.planenum = n.planenum;
            s.nodenum = n.children[1 - side];
            sp += 1;
            if (TRACESTACK <= sp) {
                print(c.PRT_ERROR, "AAS_TraceAreas: stack overflow\n", .{});
                return numareas;
            }
            const t = &stack[sp];
            t.start = cur_start;
            t.end = cur_mid;
            t.planenum = tmpplanenum;
            t.nodenum = n.children[side];
            sp += 1;
            if (TRACESTACK <= sp) {
                print(c.PRT_ERROR, "AAS_TraceAreas: stack overflow\n", .{});
                return numareas;
            }
        }
    }
}

// ---- faces ---------------------------------------------------------------

fn cross(a: [3]f32, b: anytype) [3]f32 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

/// Whether the point is inside the edges of the face, seen along the normal
fn insideEdges(f: *const c.aas_face_t, pnormal: anytype, point: Vec, epsilon: f32) bool {
    var i: c_int = 0;
    while (i < f.numedges) : (i += 1) {
        const edgenum = edgeIndex(f.firstedge + i);
        const e = edge(iabs(edgenum));
        // the first vertex of the edge
        const first: usize = @intFromBool(edgenum < 0);
        const v0 = vertex(e.v[first]);
        const edgevec = sub(vertex(e.v[1 - first]), v0);
        const pointvec = sub(point, v0);
        // a vector inside the face orthogonal to the edge and the normal
        const sepnormal = cross(edgevec, pnormal);
        if (dot(pointvec, sepnormal) < -epsilon) return false;
    }
    return true;
}

export fn AAS_InsideFace(f: *c.aas_face_t, pnormal: Vec, point: Vec, epsilon: f32) c.qboolean {
    if (w().loaded == 0) return c.qfalse;
    return @intFromBool(insideEdges(f, pnormal, point, epsilon));
}

pub export fn AAS_PointInsideFace(facenum: c_int, point: Vec, epsilon: f32) c.qboolean {
    if (w().loaded == 0) return c.qfalse;
    const f = face(facenum);
    return @intFromBool(insideEdges(f, &plane(f.planenum).normal, point, epsilon));
}

export fn AAS_AreaGroundFace(areanum: c_int, point: Vec) [*c]c.aas_face_t {
    if (w().loaded == 0) return null;
    const a = area(areanum);
    var i: c_int = 0;
    while (i < a.numfaces) : (i += 1) {
        const f = face(iabs(faceIndex(a.firstface + i)));
        // a ground face
        if (f.faceflags & c.FACE_GROUND != 0) {
            // the up or down normal
            const normal: [3]f32 = if (plane(f.planenum).normal[2] < 0) .{ -0.0, -0.0, -1 } else .{ 0, 0, 1 };
            if (insideEdges(f, normal, point, 0.01)) return f;
        }
    }
    return null;
}

export fn AAS_FacePlane(facenum: c_int, normal: Vec, dist: *f32) void {
    const p = plane(face(facenum).planenum);
    copy(p.normal, normal);
    dist.* = p.dist;
}

export fn AAS_TraceEndFace(trace: *Trace) [*c]c.aas_face_t {
    if (w().loaded == 0) return null;
    // started in solid: no face was hit
    if (trace.startsolid != 0) return null;
    // the last area the trace was in
    const a = area(trace.lastarea);
    var i: c_int = 0;
    while (i < a.numfaces) : (i += 1) {
        const f = face(iabs(faceIndex(a.firstface + i)));
        // a face in the plane of the trace's end
        if (f.planenum & ~@as(c_int, 1) == trace.planenum & ~@as(c_int, 1)) {
            if (insideEdges(f, &plane(f.planenum).normal, &trace.endpos, 0.01)) return f;
        }
    }
    return null;
}

export fn AAS_BoxOnPlaneSide2(absmins: Vec, absmaxs: Vec, p: *c.aas_plane_t) c_int {
    var corners: [2][3]f32 = undefined;
    for (0..3) |i| {
        if (p.normal[i] < 0) {
            corners[0][i] = absmins[i];
            corners[1][i] = absmaxs[i];
        } else {
            corners[1][i] = absmins[i];
            corners[0][i] = absmaxs[i];
        }
    }
    const dist1 = dot(p.normal, corners[0]) - p.dist;
    const dist2 = dot(p.normal, corners[1]) - p.dist;
    var sides: c_int = 0;
    if (0 <= dist1) sides = 1;
    if (dist2 < 0) sides |= 2;
    return sides;
}

// ---- entity links --------------------------------------------------------

export fn AAS_UnlinkFromAreas(areas: LinkP) void {
    var link = areas;
    while (link != null) {
        // the next area the entity is linked in
        const nextlink = link.*.next_area;
        // out of the list of this area
        if (link.*.prev_ent != null) {
            link.*.prev_ent.*.next_ent = link.*.next_ent;
        } else {
            linked(link.*.areanum).* = link.*.next_ent;
        }
        if (link.*.next_ent != null) link.*.next_ent.*.prev_ent = link.*.prev_ent;
        AAS_DeAllocAASLink(link);
        link = nextlink;
    }
}

export fn AAS_AASLinkEntity(absmins: Vec, absmaxs: Vec, entnum: c_int) LinkP {
    if (w().loaded == 0) {
        print(c.PRT_ERROR, "AAS_LinkEntity: aas not loaded\n", .{});
        return null;
    }
    var areas: LinkP = null;
    var stack: [LINKSTACK]c_int = undefined;
    // node 1, the root of the tree (node zero is a dummy for solid leafs)
    stack[0] = 1;
    var sp: usize = 1;
    while (sp != 0) {
        sp -= 1;
        const nodenum = stack[sp];
        // an area
        if (nodenum < 0) {
            // the entity might be linked into it already: several node
            // children can point to the same area
            var link = linked(-nodenum).*;
            while (link != null) : (link = link.*.next_ent) {
                if (link.*.entnum == entnum) break;
            }
            if (link != null) continue;
            link = AAS_AllocAASLink();
            if (link == null) return areas;
            link.*.entnum = entnum;
            link.*.areanum = -nodenum;
            // into the entity's list of areas
            link.*.prev_area = null;
            link.*.next_area = areas;
            if (areas != null) areas.*.prev_area = link;
            areas = link;
            // into the area's list of entities
            const head = linked(-nodenum);
            link.*.prev_ent = null;
            link.*.next_ent = head.*;
            if (head.* != null) head.*.*.prev_ent = link;
            head.* = link;
            continue;
        }
        // a solid leaf
        if (nodenum == 0) continue;
        const n = node(nodenum);
        const side = AAS_BoxOnPlaneSide2(absmins, absmaxs, plane(n.planenum));
        if (side & 1 != 0) {
            stack[sp] = n.children[0];
            sp += 1;
        }
        if (LINKSTACK - 1 <= sp) {
            print(c.PRT_ERROR, "AAS_LinkEntity: stack overflow\n", .{});
            break;
        }
        if (side & 2 != 0) {
            stack[sp] = n.children[1];
            sp += 1;
        }
        if (LINKSTACK - 1 <= sp) {
            print(c.PRT_ERROR, "AAS_LinkEntity: stack overflow\n", .{});
            break;
        }
    }
    return areas;
}

export fn AAS_LinkEntityClientBBox(absmins: Vec, absmaxs: Vec, entnum: c_int, presencetype: c_int) LinkP {
    var mins: [3]f32 = undefined;
    var maxs: [3]f32 = undefined;
    AAS_PresenceTypeBoundingBox(presencetype, &mins, &maxs);
    var newabsmins = sub(absmins, maxs);
    var newabsmaxs = sub(absmaxs, mins);
    return AAS_AASLinkEntity(&newabsmins, &newabsmaxs, entnum);
}

export fn AAS_BBoxAreas(absmins: Vec, absmaxs: Vec, areas: [*c]c_int, maxareas: c_int) c_int {
    const linkedareas = AAS_AASLinkEntity(absmins, absmaxs, -1);
    var num: c_int = 0;
    var link = linkedareas;
    while (link != null) : (link = link.*.next_area) {
        areas[idx(num)] = link.*.areanum;
        num += 1;
        if (maxareas <= num) break;
    }
    AAS_UnlinkFromAreas(linkedareas);
    return num;
}

export fn AAS_AreaInfo(areanum: c_int, info: [*c]c.aas_areainfo_t) c_int {
    if (info == null) return 0;
    if (areanum <= 0 or w().numareas <= areanum) {
        print(c.PRT_ERROR, "AAS_AreaInfo: areanum %d out of range\n", .{areanum});
        return 0;
    }
    const s = settings(areanum);
    const a = area(areanum);
    info.*.cluster = s.cluster;
    info.*.contents = s.contents;
    info.*.flags = s.areaflags;
    info.*.presencetype = s.presencetype;
    copy(a.mins, &info.*.mins);
    copy(a.maxs, &info.*.maxs);
    copy(a.center, &info.*.center);
    return @sizeOf(c.aas_areainfo_t);
}

pub export fn AAS_PlaneFromNum(planenum: c_int) [*c]c.aas_plane_t {
    if (w().loaded == 0) return null;
    return plane(planenum);
}
