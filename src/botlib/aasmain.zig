//! The bot library's AAS world (be_aas_main.c): aasworld itself, loading a
//! map's AAS and BSP data, the frame that finishes the working out of the
//! reachabilities and clusters (and writes the file when it changed), and
//! shutting it all down.  AAS_Error, printf-like, is C (l_varargs.c).
//!
//! Faults of the C, fixed here and in the C (tested in aas_test.zig):
//!  - AAS_Error printed its formatted text as the format of a print (a % in
//!    a file name was read as one), after vsprintf'ing it into 1024 bytes
//!    without a bound.
//!  - a clustering that could not finish (aas_cluster.zig) left the frame
//!    calling it again for ever: the map's AAS is unloaded instead.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

export var aasworld: c.aas_t = std.mem.zeroes(c.aas_t);
var saveroutingcache: ?*c.libvar_t = null;

fn w() *c.aas_t {
    return &aasworld;
}

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

/// (int) of a float as x86's cvttss2si: past an int (or NaN) it is INT_MIN
fn toInt(f: f32) c_int {
    if (-2147483648.0 <= f and f < 2147483648.0) return cast(c_int, f);
    return std.math.minInt(c_int);
}

export fn AAS_StringFromIndex(indexname: [*c]u8, stringindex: [*c][*c]u8, numindexes: c_int, index: c_int) [*c]u8 {
    if (w().indexessetup == 0) {
        c.botimport.Print.?(c.PRT_ERROR, str("%s: index %d not setup\n"), indexname, index);
        return str("");
    }
    if (index < 0 or numindexes <= index) {
        c.botimport.Print.?(c.PRT_ERROR, str("%s: index %d out of range\n"), indexname, index);
        return str("");
    }
    const s = stringindex[cast(usize, index)];
    if (s == null) {
        if (index != 0) c.botimport.Print.?(c.PRT_ERROR, str("%s: reference to unused index %d\n"), indexname, index);
        return str("");
    }
    return s;
}

export fn AAS_IndexFromString(indexname: [*c]u8, stringindex: [*c][*c]u8, numindexes: c_int, string: [*c]u8) c_int {
    if (w().indexessetup == 0) {
        c.botimport.Print.?(c.PRT_ERROR, str("%s: index not setup \"%s\"\n"), indexname, string);
        return 0;
    }
    var i: c_int = 0;
    while (i < numindexes) : (i += 1) {
        const s = stringindex[cast(usize, i)];
        if (s == null) continue;
        if (c.Q_stricmp(s, string) == 0) return i;
    }
    return 0;
}

export fn AAS_ModelFromIndex(index: c_int) [*c]u8 {
    return AAS_StringFromIndex(str("ModelFromIndex"), &w().configstrings[c.CS_MODELS], c.MAX_MODELS, index);
}

export fn AAS_IndexFromModel(modelname: [*c]u8) c_int {
    return AAS_IndexFromString(str("IndexFromModel"), &w().configstrings[c.CS_MODELS], c.MAX_MODELS, modelname);
}

export fn AAS_UpdateStringIndexes(numconfigstrings: c_int, configstrings: [*c][*c]u8) void {
    var i: c_int = 0;
    while (i < numconfigstrings) : (i += 1) {
        const s = configstrings[cast(usize, i)];
        if (s == null) continue;
        const len = std.mem.len(s);
        const copy: [*]u8 = @ptrCast(c.GetMemory(cast(c_ulong, len + 1)));
        @memcpy(copy[0 .. len + 1], s[0 .. len + 1]);
        w().configstrings[cast(usize, i)] = copy;
    }
    w().indexessetup = c.qtrue;
}

export fn AAS_Loaded() c_int {
    return w().loaded;
}

export fn AAS_Initialized() c_int {
    return w().initialized;
}

export fn AAS_SetInitialized() void {
    w().initialized = c.qtrue;
    c.botimport.Print.?(c.PRT_MESSAGE, str("AAS initialized.\n"));
}

export fn AAS_ContinueInit(time: f32) void {
    if (w().loaded == 0) return;
    if (w().initialized != 0) return;
    if (c.AAS_ContinueInitReachability(time) != 0) return;
    c.AAS_InitClustering();
    if (w().loaded == 0) return;
    if (w().savefile != 0 or toInt(c.LibVarGetValue(str("forcewrite"))) != 0) {
        if (toInt(c.LibVarValue(str("aasoptimize"), str("0"))) != 0) c.AAS_Optimize();
        if (c.AAS_WriteAASFile(&w().filename) != 0) {
            c.botimport.Print.?(c.PRT_MESSAGE, str("%s written succesfully\n"), &w().filename);
        } else {
            c.botimport.Print.?(c.PRT_ERROR, str("couldn't write %s\n"), &w().filename);
        }
    }
    c.AAS_InitRouting();
    AAS_SetInitialized();
}

export fn AAS_StartFrame(time: f32) c_int {
    w().time = time;
    c.AAS_UnlinkInvalidEntities();
    c.AAS_InvalidateEntities();
    AAS_ContinueInit(time);
    w().frameroutingupdates = 0;
    if (c.bot_developer != 0) {
        if (c.LibVarGetValue(str("showcacheupdates")) != 0) {
            c.AAS_RoutingInfo();
            c.LibVarSet(str("showcacheupdates"), str("0"));
        }
        if (c.LibVarGetValue(str("showmemoryusage")) != 0) {
            c.PrintUsedMemorySize();
            c.LibVarSet(str("showmemoryusage"), str("0"));
        }
        if (c.LibVarGetValue(str("memorydump")) != 0) {
            c.PrintMemoryLabels();
            c.LibVarSet(str("memorydump"), str("0"));
        }
    }
    if (saveroutingcache.?.value != 0) {
        c.AAS_WriteRouteCache();
        c.LibVarSet(str("saveroutingcache"), str("0"));
    }
    w().numframes +%= 1;
    return c.BLERR_NOERROR;
}

export fn AAS_Time() f32 {
    return w().time;
}

export fn AAS_ProjectPointOntoVector(point: [*c]f32, vStart: [*c]f32, vEnd: [*c]f32, vProj: [*c]f32) void {
    var pVec: [3]f32 = undefined;
    var vec: [3]f32 = undefined;
    for (0..3) |i| {
        pVec[i] = point[i] - vStart[i];
        vec[i] = vEnd[i] - vStart[i];
    }
    _ = c.VectorNormalize(&vec);
    const d = pVec[0] * vec[0] + pVec[1] * vec[1] + pVec[2] * vec[2];
    for (0..3) |i| vProj[i] = vStart[i] + vec[i] * d;
}

export fn AAS_LoadFiles(mapname: [*c]const u8) c_int {
    var aasfile: [c.MAX_PATH]u8 = undefined;
    c.Q_strncpyz(&w().mapname, mapname, @sizeOf(@TypeOf(w().mapname)));
    c.AAS_ResetEntityLinks();
    _ = c.AAS_LoadBSPFile();
    _ = c.Com_sprintf(&aasfile, c.MAX_PATH, str("maps/%s.aas"), mapname);
    const errnum = c.AAS_LoadAASFile(&aasfile);
    if (errnum != c.BLERR_NOERROR) return errnum;
    c.botimport.Print.?(c.PRT_MESSAGE, str("loaded %s\n"), &aasfile);
    // strncpy: the name, then zeros to MAX_PATH
    const n = std.mem.indexOfScalar(u8, &aasfile, 0) orelse aasfile.len;
    @memcpy(w().filename[0..n], aasfile[0..n]);
    @memset(w().filename[n..], 0);
    return c.BLERR_NOERROR;
}

export fn AAS_LoadMap(mapname: [*c]const u8) c_int {
    if (mapname == null) return 0;
    w().initialized = c.qfalse;
    c.AAS_FreeRoutingCaches();
    const errnum = AAS_LoadFiles(mapname);
    if (errnum != c.BLERR_NOERROR) {
        w().loaded = c.qfalse;
        return errnum;
    }
    c.AAS_InitSettings();
    c.AAS_InitAASLinkHeap();
    c.AAS_InitAASLinkedEntities();
    c.AAS_InitReachability();
    c.AAS_InitAlternativeRouting();
    return 0;
}

export fn AAS_Setup() c_int {
    w().maxclients = toInt(c.LibVarValue(str("maxclients"), str("128")));
    w().maxentities = toInt(c.LibVarValue(str("maxentities"), str("1024")));
    saveroutingcache = c.LibVar(str("saveroutingcache"), str("0"));
    if (w().entities) |e| c.FreeMemory(e);
    const n: c_ulong = @bitCast(@as(c_long, w().maxentities));
    w().entities = @ptrCast(@alignCast(c.GetClearedHunkMemory(n *% @sizeOf(c.aas_entity_t))));
    c.AAS_InvalidateEntities();
    w().numframes = 0;
    return c.BLERR_NOERROR;
}

export fn AAS_Shutdown() void {
    c.AAS_ShutdownAlternativeRouting();
    c.AAS_DumpBSPData();
    c.AAS_FreeRoutingCaches();
    c.AAS_FreeAASLinkHeap();
    c.AAS_FreeAASLinkedEntities();
    c.AAS_DumpAASData();
    if (w().entities) |e| c.FreeMemory(e);
    w().* = std.mem.zeroes(c.aas_t);
    w().initialized = c.qfalse;
    c.botimport.Print.?(c.PRT_MESSAGE, str("AAS shutdown.\n"));
}
