//! The bot library's AAS file (be_aas_file.c): loading a map's .aas into
//! aasworld (lump by lump, the header's lumps scrambled in version 5) and
//! writing it back out after the reachabilities and clusters are worked out.
//!
//! Faults of the C, fixed here and in the C (tested in aas_test.zig):
//!  - a lump's offset and length were taken from the file as they were: a
//!    negative length allocated length + 1 bytes (nothing, or all of memory)
//!    and read a negative count; one past the file's end read nothing into a
//!    cleared block.  Lumps outside the file now fail the load.
//!  - a file shorter than its header was read into a header partly not set.
//!  - writing swapped aasworld's data to little endian in place and left it
//!    so (only a big-endian machine would see it): it is swapped back.  (A
//!    box's mins and maxs, floats, went through LittleLong there, an int.)

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

extern fn atoi(s: [*c]const u8) c_int;

fn w() *c.aas_t {
    return &c.aasworld;
}

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

fn le(x: c_int) c_int {
    return std.mem.littleToNative(c_int, x);
}

fn leF(f: f32) f32 {
    return @bitCast(std.mem.littleToNative(u32, @bitCast(f)));
}

fn items(p: anytype, n: c_int) []@typeInfo(@TypeOf(p)).pointer.child {
    if (n <= 0) return &.{};
    const base: [*]@typeInfo(@TypeOf(p)).pointer.child = @ptrCast(p);
    return base[0..cast(usize, n)];
}

export fn AAS_SwapAASData() void {
    const a = w();
    for (items(a.bboxes, a.numbboxes)) |*b| {
        b.presencetype = le(b.presencetype);
        b.flags = le(b.flags);
        for (0..3) |j| {
            b.mins[j] = leF(b.mins[j]);
            b.maxs[j] = leF(b.maxs[j]);
        }
    }
    for (items(a.vertexes, a.numvertexes)) |*v| {
        for (v) |*x| x.* = leF(x.*);
    }
    for (items(a.planes, a.numplanes)) |*p| {
        for (&p.normal) |*x| x.* = leF(x.*);
        p.dist = leF(p.dist);
        p.type = le(p.type);
    }
    for (items(a.edges, a.numedges)) |*e| {
        e.v[0] = le(e.v[0]);
        e.v[1] = le(e.v[1]);
    }
    for (items(a.edgeindex, a.edgeindexsize)) |*x| x.* = le(x.*);
    for (items(a.faces, a.numfaces)) |*f| {
        f.planenum = le(f.planenum);
        f.faceflags = le(f.faceflags);
        f.numedges = le(f.numedges);
        f.firstedge = le(f.firstedge);
        f.frontarea = le(f.frontarea);
        f.backarea = le(f.backarea);
    }
    for (items(a.faceindex, a.faceindexsize)) |*x| x.* = le(x.*);
    for (items(a.areas, a.numareas)) |*ar| {
        ar.areanum = le(ar.areanum);
        ar.numfaces = le(ar.numfaces);
        ar.firstface = le(ar.firstface);
        for (0..3) |j| {
            ar.mins[j] = leF(ar.mins[j]);
            ar.maxs[j] = leF(ar.maxs[j]);
            ar.center[j] = leF(ar.center[j]);
        }
    }
    for (items(a.areasettings, a.numareasettings)) |*s| {
        s.contents = le(s.contents);
        s.areaflags = le(s.areaflags);
        s.presencetype = le(s.presencetype);
        s.cluster = le(s.cluster);
        s.clusterareanum = le(s.clusterareanum);
        s.numreachableareas = le(s.numreachableareas);
        s.firstreachablearea = le(s.firstreachablearea);
    }
    for (items(a.reachability, a.reachabilitysize)) |*r| {
        r.areanum = le(r.areanum);
        r.facenum = le(r.facenum);
        r.edgenum = le(r.edgenum);
        for (0..3) |j| {
            r.start[j] = leF(r.start[j]);
            r.end[j] = leF(r.end[j]);
        }
        r.traveltype = le(r.traveltype);
        r.traveltime = std.mem.littleToNative(c_ushort, r.traveltime);
    }
    for (items(a.nodes, a.numnodes)) |*n| {
        n.planenum = le(n.planenum);
        n.children[0] = le(n.children[0]);
        n.children[1] = le(n.children[1]);
    }
    for (items(a.portals, a.numportals)) |*p| {
        p.areanum = le(p.areanum);
        p.frontcluster = le(p.frontcluster);
        p.backcluster = le(p.backcluster);
        p.clusterareanum[0] = le(p.clusterareanum[0]);
        p.clusterareanum[1] = le(p.clusterareanum[1]);
    }
    for (items(a.portalindex, a.portalindexsize)) |*x| x.* = le(x.*);
    for (items(a.clusters, a.numclusters)) |*cl| {
        cl.numareas = le(cl.numareas);
        cl.numreachabilityareas = le(cl.numreachabilityareas);
        cl.numportals = le(cl.numportals);
        cl.firstportal = le(cl.firstportal);
    }
}

/// The lumps in the order of the file: the lump, aasworld's array and count
const Lump = struct { lump: c_int, ptr: []const u8, num: []const u8 };
const lumps = [_]Lump{
    .{ .lump = c.AASLUMP_BBOXES, .ptr = "bboxes", .num = "numbboxes" },
    .{ .lump = c.AASLUMP_VERTEXES, .ptr = "vertexes", .num = "numvertexes" },
    .{ .lump = c.AASLUMP_PLANES, .ptr = "planes", .num = "numplanes" },
    .{ .lump = c.AASLUMP_EDGES, .ptr = "edges", .num = "numedges" },
    .{ .lump = c.AASLUMP_EDGEINDEX, .ptr = "edgeindex", .num = "edgeindexsize" },
    .{ .lump = c.AASLUMP_FACES, .ptr = "faces", .num = "numfaces" },
    .{ .lump = c.AASLUMP_FACEINDEX, .ptr = "faceindex", .num = "faceindexsize" },
    .{ .lump = c.AASLUMP_AREAS, .ptr = "areas", .num = "numareas" },
    .{ .lump = c.AASLUMP_AREASETTINGS, .ptr = "areasettings", .num = "numareasettings" },
    .{ .lump = c.AASLUMP_REACHABILITY, .ptr = "reachability", .num = "reachabilitysize" },
    .{ .lump = c.AASLUMP_NODES, .ptr = "nodes", .num = "numnodes" },
    .{ .lump = c.AASLUMP_PORTALS, .ptr = "portals", .num = "numportals" },
    .{ .lump = c.AASLUMP_PORTALINDEX, .ptr = "portalindex", .num = "portalindexsize" },
    .{ .lump = c.AASLUMP_CLUSTERS, .ptr = "clusters", .num = "numclusters" },
};

fn Elem(comptime field: []const u8) type {
    return @typeInfo(@TypeOf(@field(c.aasworld, field))).pointer.child;
}

fn freeArray(comptime field: []const u8) void {
    if (@field(w(), field)) |p| c.FreeMemory(p);
    @field(w(), field) = null;
}

export fn AAS_DumpAASData() void {
    inline for (lumps) |l| {
        @field(w(), l.num) = 0;
        freeArray(l.ptr);
    }
    w().loaded = c.qfalse;
    w().initialized = c.qfalse;
    w().savefile = c.qfalse;
}

export fn AAS_LoadAASLump(fp: c.fileHandle_t, offset: c_int, length: c_int, lastoffset: *c_int, size: c_int) ?[*]u8 {
    if (length == 0) return @ptrCast(c.GetClearedHunkMemory(cast(c_ulong, size + 1)));
    if (offset != lastoffset.*) {
        c.botimport.Print.?(c.PRT_WARNING, str("AAS file not sequentially read\n"));
        if (c.botimport.FS_Seek.?(fp, offset, c.FS_SEEK_SET) != 0) {
            c.AAS_Error(str("can't seek to aas lump\n"));
            AAS_DumpAASData();
            c.botimport.FS_FCloseFile.?(fp);
            return null;
        }
    }
    const buf: [*]u8 = @ptrCast(c.GetClearedHunkMemory(cast(c_ulong, length + 1)));
    _ = c.botimport.FS_Read.?(buf, length, fp);
    lastoffset.* += length;
    return buf;
}

export fn AAS_DData(data: [*]u8, size: c_int) void {
    var i: c_int = 0;
    while (i < size) : (i += 1) {
        const k: u8 = @truncate(@as(c_uint, @bitCast(i)));
        data[cast(usize, i)] ^= k *% 119;
    }
}

fn header8(h: *c.aas_header_t) [*]u8 {
    return @as([*]u8, @ptrCast(h)) + 8;
}

const header_rest: c_int = @sizeOf(c.aas_header_t) - 8;

export fn AAS_LoadAASFile(filename: [*c]u8) c_int {
    var fp: c.fileHandle_t = 0;
    var header: c.aas_header_t = std.mem.zeroes(c.aas_header_t);

    c.botimport.Print.?(c.PRT_MESSAGE, str("trying to load %s\n"), filename);
    AAS_DumpAASData();
    const filelen = c.botimport.FS_FOpenFile.?(filename, &fp, c.FS_READ);
    if (fp == 0) {
        c.AAS_Error(str("can't open %s\n"), filename);
        return c.BLERR_CANNOTOPENAASFILE;
    }
    _ = c.botimport.FS_Read.?(&header, @sizeOf(c.aas_header_t), fp);
    var lastoffset: c_int = @sizeOf(c.aas_header_t);
    header.ident = le(header.ident);
    if (filelen < @sizeOf(c.aas_header_t) or header.ident != c.AASID) {
        c.AAS_Error(str("%s is not an AAS file\n"), filename);
        c.botimport.FS_FCloseFile.?(fp);
        return c.BLERR_WRONGAASFILEID;
    }
    header.version = le(header.version);
    if (header.version != c.AASVERSION_OLD and header.version != c.AASVERSION) {
        c.AAS_Error(str("aas file %s is version %i, not %i\n"), filename, header.version, @as(c_int, c.AASVERSION));
        c.botimport.FS_FCloseFile.?(fp);
        return c.BLERR_WRONGAASFILEVERSION;
    }
    if (header.version == c.AASVERSION) AAS_DData(header8(&header), header_rest);
    w().bspchecksum = atoi(c.LibVarGetString(str("sv_mapChecksum")));
    if (le(header.bspchecksum) != w().bspchecksum) {
        c.AAS_Error(str("aas file %s is out of date\n"), filename);
        c.botimport.FS_FCloseFile.?(fp);
        return c.BLERR_WRONGAASFILEVERSION;
    }
    inline for (lumps) |l| {
        const T = Elem(l.ptr);
        const offset = le(header.lumps[cast(usize, l.lump)].fileofs);
        const length = le(header.lumps[cast(usize, l.lump)].filelen);
        if (length < 0 or (length != 0 and (offset < 0 or filelen < offset or filelen - offset < length))) {
            c.AAS_Error(str("aas file %s has a lump outside it\n"), filename);
            AAS_DumpAASData();
            c.botimport.FS_FCloseFile.?(fp);
            return c.BLERR_CANNOTREADAASLUMP;
        }
        const p = AAS_LoadAASLump(fp, offset, length, &lastoffset, @sizeOf(T));
        @field(w(), l.ptr) = @ptrCast(@alignCast(p));
        @field(w(), l.num) = @divTrunc(length, @as(c_int, @sizeOf(T)));
        if (@field(w(), l.num) != 0 and p == null) return c.BLERR_CANNOTREADAASLUMP;
    }
    AAS_SwapAASData();
    w().loaded = c.qtrue;
    c.botimport.FS_FCloseFile.?(fp);
    return c.BLERR_NOERROR;
}

var write_offset: c_int = 0;

export fn AAS_WriteAASLump(fp: c.fileHandle_t, h: *c.aas_header_t, lumpnum: c_int, data: ?*anyopaque, length: c_int) c_int {
    const lump = &h.lumps[cast(usize, lumpnum)];
    lump.fileofs = le(write_offset);
    lump.filelen = le(length);
    if (0 < length) _ = c.botimport.FS_Write.?(data, length, fp);
    write_offset +%= length;
    return c.qtrue;
}

export fn AAS_WriteAASFile(filename: [*c]u8) c.qboolean {
    var header: c.aas_header_t = std.mem.zeroes(c.aas_header_t);
    var fp: c.fileHandle_t = 0;

    c.botimport.Print.?(c.PRT_MESSAGE, str("writing %s\n"), filename);
    AAS_SwapAASData();
    defer AAS_SwapAASData();
    header.ident = le(c.AASID);
    header.version = le(c.AASVERSION);
    header.bspchecksum = le(w().bspchecksum);
    _ = c.botimport.FS_FOpenFile.?(filename, &fp, c.FS_WRITE);
    if (fp == 0) {
        c.botimport.Print.?(c.PRT_ERROR, str("error opening %s\n"), filename);
        return c.qfalse;
    }
    _ = c.botimport.FS_Write.?(&header, @sizeOf(c.aas_header_t), fp);
    write_offset = @sizeOf(c.aas_header_t);
    inline for (lumps) |l| {
        const n = @field(w(), l.num);
        _ = AAS_WriteAASLump(fp, &header, l.lump, @field(w(), l.ptr), n *% @as(c_int, @sizeOf(Elem(l.ptr))));
    }
    _ = c.botimport.FS_Seek.?(fp, 0, c.FS_SEEK_SET);
    AAS_DData(header8(&header), header_rest);
    _ = c.botimport.FS_Write.?(&header, @sizeOf(c.aas_header_t), fp);
    c.botimport.FS_FCloseFile.?(fp);
    return c.qtrue;
}
