//! The bot library's AAS optimizing (be_aas_optimize.c): before the file is
//! written (aasoptimize 1), the geometry the bots no longer need is dropped:
//! only the ladder faces stay, with their edges and vertexes, renumbered,
//! and the reachabilities' faces and edges with them.
//!
//! Faults of the C, fixed here and in the C (tested in aas_test.zig):
//!  - a vertex is known as kept by its new number, and the first one's is 0:
//!    it is kept again each time an edge uses it before another vertex is,
//!    so one more vertex than the map has could be written past the array
//!    (there is room for it now; the files written are the same).
//!  - so too an edge 0 that a face used (or a face 0 that was a ladder),
//!    one past the edges (faces).

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

const Optimized = struct {
    numvertexes: c_int = 0,
    vertexes: [*]c.aas_vertex_t = undefined,
    numedges: c_int = 0,
    edges: [*]c.aas_edge_t = undefined,
    edgeindexsize: c_int = 0,
    edgeindex: [*]c.aas_edgeindex_t = undefined,
    numfaces: c_int = 0,
    faces: [*]c.aas_face_t = undefined,
    faceindexsize: c_int = 0,
    faceindex: [*]c.aas_faceindex_t = undefined,
    numareas: c_int = 0,
    areas: [*]c.aas_area_t = undefined,
    vertexoptimizeindex: [*]c_int = undefined,
    edgeoptimizeindex: [*]c_int = undefined,
    faceoptimizeindex: [*]c_int = undefined,
};

fn w() *c.aas_t {
    return &c.aasworld;
}

/// a C array of aasworld's as a Zig one (its items not allowzero)
fn many(p: anytype) [*]@typeInfo(@TypeOf(p)).pointer.child {
    return @ptrCast(p);
}

fn at(i: c_int) usize {
    return cast(usize, i);
}

/// abs() of an int as x86 has it: INT_MIN stays INT_MIN
fn iabs(x: c_int) c_int {
    return if (x < 0) 0 -% x else x;
}

fn signed(n: c_int, like: c_int) c_int {
    return if (0 < like) n else -n;
}

fn optimizeEdge(o: *Optimized, edgenum: c_int) c_int {
    const edge = &many(w().edges)[at(iabs(edgenum))];
    var optedgenum = o.edgeoptimizeindex[at(iabs(edgenum))];
    if (optedgenum != 0) return signed(optedgenum, edgenum);
    const optedge = &o.edges[at(o.numedges)];
    for (0..2) |i| {
        const v = at(edge.v[i]);
        if (o.vertexoptimizeindex[v] != 0) {
            optedge.v[i] = o.vertexoptimizeindex[v];
        } else {
            o.vertexes[at(o.numvertexes)] = w().vertexes[v];
            optedge.v[i] = o.numvertexes;
            o.vertexoptimizeindex[v] = o.numvertexes;
            o.numvertexes += 1;
        }
    }
    o.edgeoptimizeindex[at(iabs(edgenum))] = o.numedges;
    optedgenum = o.numedges;
    o.numedges += 1;
    return signed(optedgenum, edgenum);
}

fn keepFace(face: *const c.aas_face_t) bool {
    return face.faceflags & c.FACE_LADDER != 0;
}

fn optimizeFace(o: *Optimized, facenum: c_int) c_int {
    const face = &many(w().faces)[at(iabs(facenum))];
    if (!keepFace(face)) return 0;
    var optfacenum = o.faceoptimizeindex[at(iabs(facenum))];
    if (optfacenum != 0) return signed(optfacenum, facenum);
    const optface = &o.faces[at(o.numfaces)];
    optface.* = face.*;
    optface.numedges = 0;
    optface.firstedge = o.edgeindexsize;
    var i: c_int = 0;
    while (i < face.numedges) : (i += 1) {
        const edgenum = w().edgeindex[at(face.firstedge + i)];
        const optedgenum = optimizeEdge(o, edgenum);
        if (optedgenum != 0) {
            o.edgeindex[at(optface.firstedge + optface.numedges)] = optedgenum;
            optface.numedges += 1;
            o.edgeindexsize += 1;
        }
    }
    o.faceoptimizeindex[at(iabs(facenum))] = o.numfaces;
    optfacenum = o.numfaces;
    o.numfaces += 1;
    return signed(optfacenum, facenum);
}

fn optimizeArea(o: *Optimized, areanum: c_int) void {
    const area = &many(w().areas)[at(areanum)];
    const optarea = &o.areas[at(areanum)];
    optarea.* = area.*;
    optarea.numfaces = 0;
    optarea.firstface = o.faceindexsize;
    var i: c_int = 0;
    while (i < area.numfaces) : (i += 1) {
        const facenum = w().faceindex[at(area.firstface + i)];
        const optfacenum = optimizeFace(o, facenum);
        if (optfacenum != 0) {
            o.faceindex[at(optarea.firstface + optarea.numfaces)] = optfacenum;
            optarea.numfaces += 1;
            o.faceindexsize += 1;
        }
    }
}

fn cleared(comptime T: type, n: c_int, extra: c_int) [*]T {
    const count: c_ulong = @bitCast(@as(c_long, n) + extra);
    return @ptrCast(@alignCast(c.GetClearedMemory(count *% @sizeOf(T))));
}

fn alloc(o: *Optimized) void {
    const a = w();
    o.vertexes = cleared(c.aas_vertex_t, a.numvertexes, 1);
    o.numvertexes = 0;
    o.edges = cleared(c.aas_edge_t, a.numedges, 1);
    o.numedges = 1; // edge zero is a dummy
    o.edgeindex = cleared(c.aas_edgeindex_t, a.edgeindexsize, 0);
    o.edgeindexsize = 0;
    o.faces = cleared(c.aas_face_t, a.numfaces, 1);
    o.numfaces = 1; // face zero is a dummy
    o.faceindex = cleared(c.aas_faceindex_t, a.faceindexsize, 0);
    o.faceindexsize = 0;
    o.areas = cleared(c.aas_area_t, a.numareas, 0);
    o.numareas = a.numareas;
    o.vertexoptimizeindex = cleared(c_int, a.numvertexes, 0);
    o.edgeoptimizeindex = cleared(c_int, a.numedges, 0);
    o.faceoptimizeindex = cleared(c_int, a.numfaces, 0);
}

fn store(o: *Optimized) void {
    const a = w();
    if (a.vertexes != null) c.FreeMemory(a.vertexes);
    a.vertexes = o.vertexes;
    a.numvertexes = o.numvertexes;
    if (a.edges != null) c.FreeMemory(a.edges);
    a.edges = o.edges;
    a.numedges = o.numedges;
    if (a.edgeindex != null) c.FreeMemory(a.edgeindex);
    a.edgeindex = o.edgeindex;
    a.edgeindexsize = o.edgeindexsize;
    if (a.faces != null) c.FreeMemory(a.faces);
    a.faces = o.faces;
    a.numfaces = o.numfaces;
    if (a.faceindex != null) c.FreeMemory(a.faceindex);
    a.faceindex = o.faceindex;
    a.faceindexsize = o.faceindexsize;
    if (a.areas != null) c.FreeMemory(a.areas);
    a.areas = o.areas;
    a.numareas = o.numareas;
    c.FreeMemory(o.vertexoptimizeindex);
    c.FreeMemory(o.edgeoptimizeindex);
    c.FreeMemory(o.faceoptimizeindex);
}

export fn AAS_Optimize() void {
    var o: Optimized = .{};
    alloc(&o);
    var i: c_int = 1;
    while (i < w().numareas) : (i += 1) optimizeArea(&o, i);
    i = 0;
    while (i < w().reachabilitysize) : (i += 1) {
        const r = &many(w().reachability)[at(i)];
        switch (r.traveltype & c.TRAVELTYPE_MASK) {
            c.TRAVEL_ELEVATOR, c.TRAVEL_JUMPPAD, c.TRAVEL_FUNCBOB => continue,
            else => {},
        }
        r.facenum = signed(o.faceoptimizeindex[at(iabs(r.facenum))], if (r.facenum < 0) -1 else 1);
        r.edgenum = signed(o.edgeoptimizeindex[at(iabs(r.edgenum))], if (r.edgenum < 0) -1 else 1);
    }
    store(&o);
    c.botimport.Print.?(c.PRT_MESSAGE, @constCast("AAS data optimized.\n"));
}
