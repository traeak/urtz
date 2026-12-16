//! Model loading: replaces code/renderer/tr_model.c (kept as the test's
//! reference).  RE_RegisterModel finds a model by name in tr.models or
//! loads it, with up to three levels of detail (name.md3, name_1.md3,
//! name_2.md3), onto the hunk; R_LerpTag and R_ModelBounds read loaded
//! models for the game.  What touches the rest of the renderer (tr, shaders,
//! files, the hunk, ri) is C, in code/renderer/tr_model_glue.c.
//!
//! The same files give the same models, registering the same shaders, with
//! the same messages.  tr_model.c trusted the counts and offsets of a file;
//! the renderer follows them when it draws.  Now a model whose data does
//! not lie inside the file, or that the renderer would read out of bounds,
//! is refused with a warning (as a model of the wrong version was):
//!   * the header and its end offset must lie in the file (the whole of
//!     ofsEnd bytes was copied from a file of any length);
//!   * frames, tags, surfaces, and each surface's shaders, triangles,
//!     texture coordinates and vertexes, for every frame of the model, must
//!     lie inside it; counts must not be negative, and a surface must move
//!     on to the next by at least its own size;
//!   * triangle indexes must name a vertex of their surface;
//!   * names (surfaces, shaders, tags) are cut to 63 characters if the file
//!     does not end them;
//!   * a level of detail with fewer frames than the most detailed one is
//!     replaced by the next more detailed one (frames are checked against
//!     the most detailed level only, when an entity is drawn).
//! Also:
//!   * levels of detail are filled from the most detailed one loaded, so the
//!     renderer always finds one: tr_model.c could leave an empty level for
//!     it (name_1.md3 alone, or name.md3 with name_2.md3), or copy one that
//!     failed to load into the levels after it;
//!   * a model that failed keeps no data;
//!   * MD4 models are refused: none was ever made for the game, and drawing
//!     one followed offsets from the file and the entity's frame unchecked;
//!   * R_LerpTag takes a frame below 0 as frame 0 (it read before the tags).
const std = @import("std");

const MAX_QPATH = 64;
pub const MD3_MAX_LODS = 3;
pub const MAX_MOD_KNOWN = 1024;
const SHADER_MAX_VERTEXES = 1000;
const SHADER_MAX_INDEXES = 6 * SHADER_MAX_VERTEXES;
const MD3_IDENT: i32 = ('3' << 24) + ('P' << 16) + ('D' << 8) + 'I';
const MD3_VERSION = 15;
const MD4_IDENT: i32 = ('4' << 24) + ('P' << 16) + ('D' << 8) + 'I';
pub const SF_MD3: i32 = 6;

const PRINT_ALL = 0;
const PRINT_WARNING = 2;

pub const ModType = struct {
    pub const bad: c_int = 0;
    pub const brush: c_int = 1;
    pub const mesh: c_int = 2;
    pub const md4: c_int = 3;
};

pub const Md3Frame = extern struct {
    bounds: [2][3]f32,
    localOrigin: [3]f32,
    radius: f32,
    name: [16]u8,
};

pub const Md3Tag = extern struct {
    name: [MAX_QPATH]u8,
    origin: [3]f32,
    axis: [3][3]f32,
};

pub const Md3Surface = extern struct {
    ident: i32,
    name: [MAX_QPATH]u8,
    flags: i32,
    numFrames: i32,
    numShaders: i32,
    numVerts: i32,
    numTriangles: i32,
    ofsTriangles: i32,
    ofsShaders: i32,
    ofsSt: i32,
    ofsXyzNormals: i32,
    ofsEnd: i32,
};

pub const Md3Shader = extern struct {
    name: [MAX_QPATH]u8,
    shaderIndex: i32,
};

pub const Md3Header = extern struct {
    ident: i32,
    version: i32,
    name: [MAX_QPATH]u8,
    flags: i32,
    numFrames: i32,
    numTags: i32,
    numSurfaces: i32,
    numSkins: i32,
    ofsFrames: i32,
    ofsTags: i32,
    ofsSurfaces: i32,
    ofsEnd: i32,
};

pub const BModel = extern struct {
    bounds: [2][3]f32,
    firstSurface: ?*anyopaque,
    numSurfaces: c_int,
};

pub const Model = extern struct {
    name: [MAX_QPATH]u8,
    type: c_int,
    index: c_int,
    dataSize: c_int,
    bmodel: ?*BModel,
    md3: [MD3_MAX_LODS]?*Md3Header,
    md4: ?*anyopaque,
    numLods: c_int,
};

pub const Orientation = extern struct {
    origin: [3]f32,
    axis: [3][3]f32,
};

extern fn R_ModelTable() [*]?*Model;
extern fn R_ModelCount() *c_int;
extern fn R_ModelShaderIndex(name: [*:0]const u8) c_int;
extern fn R_ModelAlloc(size: c_int) ?*anyopaque;
extern fn R_ModelReadFile(name: [*:0]const u8, buf: *?[*]u8) c_int;
extern fn R_ModelFreeFile(buf: [*]u8) void;
extern fn R_ModelPrint(level: c_int, msg: [*:0]const u8) void;
extern fn R_ModelComPrint(msg: [*:0]const u8) void;
extern fn R_ModelError(msg: [*:0]const u8) noreturn;
extern fn R_SyncRenderThread() void;
extern fn VectorNormalize(v: *[3]f32) f32;

// ---- helpers ----------------------------------------------------------------

fn format(buf: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0) catch {
        buf[buf.len - 1] = 0;
        return buf[0 .. buf.len - 1 :0];
    };
}

fn print(level: c_int, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    R_ModelPrint(level, format(&buf, fmt, args).ptr);
}

fn warn(comptime fmt: []const u8, args: anytype) void {
    print(PRINT_WARNING, fmt, args);
}

/// The file being loaded, freed before a drop (ri.Error does not return).
var file_buffer: ?[*]u8 = null;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [1024]u8 = undefined;
    const msg = format(&buf, fmt, args);
    if (file_buffer) |b| R_ModelFreeFile(b);
    file_buffer = null;
    R_ModelError(msg.ptr);
}

/// printf's %8i.
fn width8(buf: *[16]u8, v: c_int) []const u8 {
    var tmp: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable;
    const n = @max(s.len, 8);
    @memset(buf[0 .. n - s.len], ' ');
    @memcpy(buf[n - s.len .. n], s);
    return buf[0..n];
}

fn cstr(s: []const u8) []const u8 {
    return std.mem.sliceTo(s, 0);
}

/// A struct at a byte offset of data that may not be aligned for it.
fn at(comptime T: type, base: [*]u8, off: i64) *align(1) T {
    return @ptrCast(base + @as(usize, @intCast(off)));
}

/// Whether n items of size bytes at off lie in [0, end).
fn fits(off: i64, n: i64, size: i64, end: i64) bool {
    if (off < 0 or n < 0) return false;
    return @as(i128, off) + @as(i128, n) * size <= end;
}

/// Whether the files' little-endian numbers need swapping here (not on any
/// platform the game runs on; the loops that only swap are skipped, which
/// matters for big models in a debug build).
const swapped = @import("builtin").cpu.arch.endian() != .little;

fn le32(p: *align(1) i32) void {
    p.* = std.mem.littleToNative(i32, p.*);
}

fn leF(p: *align(1) f32) void {
    p.* = @bitCast(std.mem.littleToNative(u32, @bitCast(p.*)));
}

fn le16(p: *align(1) i16) void {
    p.* = std.mem.littleToNative(i16, p.*);
}

fn leF3(v: *align(1) [3]f32) void {
    for (v) |*f| leF(f);
}

/// Ends a name the file did not end.
fn terminate(name: []u8) void {
    if (std.mem.indexOfScalar(u8, name, 0) == null) name[name.len - 1] = 0;
}

/// Q_strlwr in the C locale.
fn lower(s: []u8) void {
    for (s) |*c| {
        if (c.* == 0) return;
        if ('A' <= c.* and c.* <= 'Z') c.* += 'a' - 'A';
    }
}

fn table() []?*Model {
    return R_ModelTable()[0..MAX_MOD_KNOWN];
}

fn count() c_int {
    return R_ModelCount().*;
}

// ---- the model table --------------------------------------------------------

export fn R_GetModelByHandle(index: c_int) callconv(.c) ?*Model {
    // out of range gets the default model
    if (index < 1 or count() <= index) return table()[0];
    return table()[@intCast(index)];
}

export fn R_AllocModel() callconv(.c) ?*Model {
    const n = R_ModelCount();
    if (n.* == MAX_MOD_KNOWN) return null;
    const mod: *Model = @ptrCast(@alignCast(R_ModelAlloc(@sizeOf(Model)).?));
    mod.index = n.*;
    table()[@intCast(n.*)] = mod;
    n.* += 1;
    return mod;
}

export fn R_ModelInit() callconv(.c) void {
    // leave a space for the NULL model
    R_ModelCount().* = 0;
    const mod = R_AllocModel().?;
    mod.type = ModType.bad;
}

/// Loads a model by name; 0 if it does not load.  A model that fails keeps
/// its place in the table, so that it is not looked for again.
export fn RE_RegisterModel(name_c: ?[*:0]const u8) callconv(.c) c_int {
    const name_p = name_c orelse {
        print(PRINT_ALL, "RE_RegisterModel: NULL name\n", .{});
        return 0;
    };
    const name = std.mem.span(name_p);
    if (name.len == 0) {
        print(PRINT_ALL, "RE_RegisterModel: NULL name\n", .{});
        return 0;
    }
    if (MAX_QPATH <= name.len) {
        R_ModelComPrint("Model name exceeds MAX_QPATH\n");
        return 0;
    }

    // search the currently loaded models
    var h: c_int = 1;
    while (h < count()) : (h += 1) {
        const mod = table()[@intCast(h)].?;
        if (std.mem.eql(u8, cstr(&mod.name), name)) {
            if (mod.type == ModType.bad) return 0;
            return h;
        }
    }

    const mod = R_AllocModel() orelse {
        warn("RE_RegisterModel: R_AllocModel() failed for '{s}'\n", .{name});
        return 0;
    };
    @memcpy(mod.name[0..name.len], name);
    @memset(mod.name[name.len..], 0);

    // make sure the render thread is stopped
    R_SyncRenderThread();

    mod.numLods = 0;

    // the name up to its first '.'; the extension is always md3
    const base = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];

    var loaded_count: c_int = 0;
    var lod: c_int = MD3_MAX_LODS - 1;
    while (0 <= lod) : (lod -= 1) {
        var path_buf: [MAX_QPATH + 20]u8 = undefined;
        const path = if (lod != 0)
            format(&path_buf, "{s}_{d}.md3", .{ base, lod })
        else
            format(&path_buf, "{s}.md3", .{base});

        var buf: ?[*]u8 = null;
        const len = R_ModelReadFile(path.ptr, &buf);
        const data = buf orelse continue;
        const file = data[0..@intCast(@max(len, 0))];

        const ident: i32 = if (file.len < 4) 0 else std.mem.readInt(i32, file[0..4], .little);
        file_buffer = data;
        const loaded = if (ident == MD3_IDENT)
            loadMd3(mod, @intCast(lod), file, name)
        else if (ident == MD4_IDENT) blk: {
            warn("RE_RegisterModel: {s} is an MD4 model, which is not supported\n", .{name});
            break :blk false;
        } else {
            warn("RE_RegisterModel: unknown fileid for {s}\n", .{name});
            file_buffer = null;
            R_ModelFreeFile(data);
            return failed(mod);
        };
        file_buffer = null;
        R_ModelFreeFile(data);

        if (!loaded) {
            // (a level that did not load keeps nothing)
            mod.md3[@intCast(lod)] = null;
            if (lod == 0) return failed(mod);
            break;
        }
        mod.numLods += 1;
        loaded_count += 1;
    }

    if (loaded_count == 0) return failed(mod);

    // Each level up to the least detailed one loaded has a model: the next
    // less detailed one where its own did not load (in case r_lodbias
    // changes on the fly).
    var top: usize = 0;
    for (mod.md3, 0..) |m, k| {
        if (m != null) top = k;
    }
    var k = top;
    while (0 < k) {
        k -= 1;
        if (mod.md3[k] == null) mod.md3[k] = mod.md3[k + 1];
    }
    // Frames are checked against the most detailed level only.
    const frames = mod.md3[0].?.numFrames;
    for (1..top + 1) |l| {
        if (mod.md3[l].?.numFrames < frames) {
            warn("RE_RegisterModel: {s} has fewer frames at level of detail {d} than at 0\n", .{ name, l });
            mod.md3[l] = mod.md3[l - 1];
        }
    }
    mod.numLods = @intCast(top + 1);
    return mod.index;
}

fn failed(mod: *Model) c_int {
    // kept, so that the name is not looked for again; but with no data
    mod.type = ModType.bad;
    mod.md3 = @splat(null);
    mod.numLods = 0;
    return 0;
}

/// More than any model has (the format's limit is 32).
const MAX_SURFACES = 256;

const Region = struct {
    // (wide enough for any count times any size)
    start: i128,
    len: i128,

    fn lessThan(_: void, a: Region, b: Region) bool {
        return a.start < b.start;
    }
};

/// Checks, before anything is written, that every part of the model the
/// renderer reads lies inside it and that no two parts overlap (loading
/// writes into each part, which would change another already checked).
/// Surfaces are checked up to the first one tr_model.c drops the load at,
/// for having too many vertexes or triangles: that one is left for the
/// load to drop at, as tr_model.c did, after the surfaces before it.
fn checkLayout(mem: [*]const u8, hdr: *const Md3Header, size: i64, name: []const u8) bool {
    var regions: [3 + 5 * MAX_SURFACES]Region = undefined;
    var n: usize = 0;
    regions[n] = .{ .start = 0, .len = @sizeOf(Md3Header) };
    regions[n + 1] = .{ .start = hdr.ofsFrames, .len = @as(i128, hdr.numFrames) * @sizeOf(Md3Frame) };
    regions[n + 2] = .{ .start = hdr.ofsTags, .len = @as(i128, hdr.numTags) * hdr.numFrames * @sizeOf(Md3Tag) };
    n += 3;

    var off: i64 = hdr.ofsSurfaces;
    for (0..@intCast(hdr.numSurfaces)) |_| {
        if (!fits(off, 1, @sizeOf(Md3Surface), size)) {
            warn("R_LoadMD3: {s} has a surface outside the file\n", .{name});
            return false;
        }
        regions[n] = .{ .start = off, .len = @sizeOf(Md3Surface) };
        n += 1;
        const field = struct {
            fn get(p: [*]const u8, o: i64, comptime f: []const u8) i32 {
                return std.mem.readInt(i32, (p + @as(usize, @intCast(o)) + @offsetOf(Md3Surface, f))[0..4], .little);
            }
        }.get;
        const verts = field(mem, off, "numVerts");
        const tris = field(mem, off, "numTriangles");
        const shaders = field(mem, off, "numShaders");
        const sframes = field(mem, off, "numFrames");
        const ofs_end = field(mem, off, "ofsEnd");
        // (where tr_model.c drops the load)
        if (SHADER_MAX_VERTEXES < verts or SHADER_MAX_INDEXES < @as(i64, tris) * 3) break;

        const end = size - off;
        const frames = @max(sframes, hdr.numFrames);
        const parts = [_]Region{
            .{ .start = field(mem, off, "ofsShaders"), .len = @as(i128, shaders) * @sizeOf(Md3Shader) },
            .{ .start = field(mem, off, "ofsTriangles"), .len = @as(i128, tris) * 12 },
            .{ .start = field(mem, off, "ofsSt"), .len = @as(i128, verts) * 8 },
            .{ .start = field(mem, off, "ofsXyzNormals"), .len = @as(i128, verts) * frames * 8 },
        };
        var ok = 0 <= verts and 0 <= tris and 0 <= shaders and 0 <= sframes and
            @sizeOf(Md3Surface) <= ofs_end and ofs_end <= end;
        for (parts) |part| ok = ok and 0 <= part.start and 0 <= part.len and part.start + part.len <= end;
        if (!ok) {
            warn("R_LoadMD3: {s} has a surface with data outside the file\n", .{name});
            return false;
        }
        for (parts) |part| {
            regions[n] = .{ .start = off + part.start, .len = part.len };
            n += 1;
        }
        off += ofs_end;
    }

    std.mem.sort(Region, regions[0..n], {}, Region.lessThan);
    var reach: i128 = 0;
    for (regions[0..n]) |region| {
        if (region.len == 0) continue;
        if (region.start < reach) {
            warn("R_LoadMD3: {s} has parts that overlap\n", .{name});
            return false;
        }
        reach = region.start + region.len;
    }
    return true;
}

/// Loads one level of detail of an MD3 file; false (with a warning) if it
/// cannot be.
fn loadMd3(mod: *Model, lod: usize, file: []u8, name: []const u8) bool {
    if (file.len < @sizeOf(Md3Header)) {
        warn("R_LoadMD3: {s} is too short ({d} bytes)\n", .{ name, file.len });
        return false;
    }
    const version = std.mem.readInt(i32, file[4..8], .little);
    if (version != MD3_VERSION) {
        warn("R_LoadMD3: {s} has wrong version ({d} should be {d})\n", .{ name, version, MD3_VERSION });
        return false;
    }

    mod.type = ModType.mesh;
    const size = std.mem.readInt(i32, file[@offsetOf(Md3Header, "ofsEnd")..][0..4], .little);
    if (size < @sizeOf(Md3Header) or file.len < size) {
        warn("R_LoadMD3: {s} has a bad size ({d}, in a file of {d} bytes)\n", .{ name, size, file.len });
        return false;
    }
    mod.dataSize +%= size;
    const mem: [*]u8 = @ptrCast(R_ModelAlloc(size).?);
    @memcpy(mem[0..@intCast(size)], file[0..@intCast(size)]);
    const hdr: *Md3Header = @ptrCast(@alignCast(mem));
    mod.md3[lod] = hdr;

    inline for (.{ "ident", "version", "numFrames", "numTags", "numSurfaces", "ofsFrames", "ofsTags", "ofsSurfaces", "ofsEnd" }) |f| le32(&@field(hdr, f));

    if (hdr.numFrames < 1) {
        warn("R_LoadMD3: {s} has no frames\n", .{name});
        return false;
    }
    if (!fits(hdr.ofsFrames, hdr.numFrames, @sizeOf(Md3Frame), size)) {
        warn("R_LoadMD3: {s} has frames outside the file\n", .{name});
        return false;
    }
    if (hdr.numTags < 0 or !fits(hdr.ofsTags, @as(i64, hdr.numTags) * hdr.numFrames, @sizeOf(Md3Tag), size)) {
        warn("R_LoadMD3: {s} has tags outside the file\n", .{name});
        return false;
    }
    if (hdr.numSurfaces < 0 or MAX_SURFACES < hdr.numSurfaces) {
        warn("R_LoadMD3: {s} has a bad number of surfaces ({d})\n", .{ name, hdr.numSurfaces });
        return false;
    }
    if (!checkLayout(mem, hdr, size, name)) return false;

    // swap all the frames
    if (swapped) for (0..@intCast(hdr.numFrames)) |i| {
        const frame = at(Md3Frame, mem, hdr.ofsFrames + @as(i64, @intCast(i)) * @sizeOf(Md3Frame));
        leF(&frame.radius);
        leF3(&frame.bounds[0]);
        leF3(&frame.bounds[1]);
        leF3(&frame.localOrigin);
    };

    // swap all the tags
    for (0..@intCast(@as(i64, hdr.numTags) * hdr.numFrames)) |i| {
        const tag = at(Md3Tag, mem, hdr.ofsTags + @as(i64, @intCast(i)) * @sizeOf(Md3Tag));
        if (swapped) {
            leF3(&tag.origin);
            for (&tag.axis) |*a| leF3(a);
        }
        terminate(&tag.name);
    }

    // swap all the surfaces
    var off: i64 = hdr.ofsSurfaces;
    for (0..@intCast(hdr.numSurfaces)) |_| {
        if (!fits(off, 1, @sizeOf(Md3Surface), size)) {
            warn("R_LoadMD3: {s} has a surface outside the file\n", .{name});
            return false;
        }
        const surf = at(Md3Surface, mem, off);
        inline for (.{ "ident", "flags", "numFrames", "numShaders", "numTriangles", "ofsTriangles", "numVerts", "ofsShaders", "ofsSt", "ofsXyzNormals", "ofsEnd" }) |f| le32(&@field(surf, f));

        if (SHADER_MAX_VERTEXES < surf.numVerts) {
            fail("R_LoadMD3: {s} has more than {d} verts on a surface ({d})", .{ name, SHADER_MAX_VERTEXES, surf.numVerts });
        }
        if (SHADER_MAX_INDEXES < @as(i64, surf.numTriangles) * 3) {
            fail("R_LoadMD3: {s} has more than {d} triangles on a surface ({d})", .{ name, SHADER_MAX_INDEXES / 3, surf.numTriangles });
        }

        // Everything the renderer reads of the surface, for every frame of
        // the model, lies inside it.
        const end = size - off;
        const frames = @max(surf.numFrames, hdr.numFrames);
        if (surf.numVerts < 0 or surf.numFrames < 0 or
            !fits(surf.ofsShaders, surf.numShaders, @sizeOf(Md3Shader), end) or
            !fits(surf.ofsTriangles, surf.numTriangles, 12, end) or
            !fits(surf.ofsSt, surf.numVerts, 8, end) or
            !fits(surf.ofsXyzNormals, @as(i64, surf.numVerts) * frames, 8, end) or
            surf.ofsEnd < @sizeOf(Md3Surface) or end < surf.ofsEnd)
        {
            warn("R_LoadMD3: {s} has a surface with data outside the file\n", .{name});
            return false;
        }

        // change to surface identifier
        surf.ident = SF_MD3;

        // lowercase the surface name so skin compares are faster
        terminate(&surf.name);
        lower(&surf.name);

        // strip off a trailing _1 or _2
        // this is a crutch for q3data being a mess
        const j = cstr(&surf.name).len;
        if (2 < j and surf.name[j - 2] == '_') surf.name[j - 2] = 0;

        // register the shaders
        const sbase = mem + @as(usize, @intCast(off));
        for (0..@intCast(surf.numShaders)) |s| {
            const sh = at(Md3Shader, sbase, surf.ofsShaders + @as(i64, @intCast(s)) * @sizeOf(Md3Shader));
            terminate(&sh.name);
            sh.shaderIndex = R_ModelShaderIndex(@ptrCast(&sh.name));
        }

        // swap all the triangles
        for (0..@intCast(@as(i64, surf.numTriangles) * 3)) |i| {
            const index = at(i32, sbase, surf.ofsTriangles + @as(i64, @intCast(i)) * 4);
            le32(index);
            if (index.* < 0 or surf.numVerts <= index.*) {
                warn("R_LoadMD3: {s} has a triangle with a vertex out of range ({d})\n", .{ name, index.* });
                return false;
            }
        }

        // swap all the ST
        if (swapped) for (0..@intCast(@as(i64, surf.numVerts) * 2)) |i| {
            leF(at(f32, sbase, surf.ofsSt + @as(i64, @intCast(i)) * 4));
        };

        // swap all the XyzNormals
        if (swapped) for (0..@intCast(@as(i64, surf.numVerts) * surf.numFrames * 4)) |i| {
            le16(at(i16, sbase, surf.ofsXyzNormals + @as(i64, @intCast(i)) * 2));
        };

        // find the next surface
        off += surf.ofsEnd;
    }
    return true;
}

// ---- for the game -----------------------------------------------------------

export fn R_Modellist_f() callconv(.c) void {
    var total: c_int = 0;
    var i: c_int = 1;
    while (i < count()) : (i += 1) {
        const mod = table()[@intCast(i)].?;
        var lods: c_int = 1;
        for (1..MD3_MAX_LODS) |j| {
            if (mod.md3[j] != null and mod.md3[j] != mod.md3[j - 1]) lods += 1;
        }
        var w: [16]u8 = undefined;
        print(PRINT_ALL, "{s} : ({d}) {s}\n", .{ width8(&w, mod.dataSize), lods, cstr(&mod.name) });
        total +%= mod.dataSize;
    }
    var w: [16]u8 = undefined;
    print(PRINT_ALL, "{s} : Total models\n", .{width8(&w, total)});
}

/// The tag of that name in a frame (the last one past them, the first one
/// below them).
fn getTag(hdr: *Md3Header, frame_in: c_int, tag_name: []const u8) ?*align(1) Md3Tag {
    var frame = frame_in;
    // it is possible to have a bad frame while changing models, so don't error
    if (hdr.numFrames <= frame) frame = hdr.numFrames - 1;
    if (frame < 0) frame = 0;
    const mem: [*]u8 = @ptrCast(hdr);
    for (0..@intCast(hdr.numTags)) |i| {
        const tag = at(Md3Tag, mem, hdr.ofsTags + (@as(i64, frame) * hdr.numTags + @as(i64, @intCast(i))) * @sizeOf(Md3Tag));
        if (std.mem.eql(u8, cstr(&tag.name), tag_name)) return tag;
    }
    return null;
}

fn clearTag(tag: *Orientation) void {
    tag.axis = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    tag.origin = @splat(0);
}

export fn R_LerpTag(tag: *Orientation, handle: c_int, start_frame: c_int, end_frame: c_int, frac: f32, tag_name_c: [*:0]const u8) callconv(.c) c_int {
    const tag_name = std.mem.span(tag_name_c);
    const model = R_GetModelByHandle(handle).?;
    const hdr = model.md3[0] orelse {
        clearTag(tag);
        return 0;
    };
    const start = getTag(hdr, start_frame, tag_name);
    const end = getTag(hdr, end_frame, tag_name);
    if (start == null or end == null) {
        clearTag(tag);
        return 0;
    }
    const front_lerp = frac;
    const back_lerp = 1.0 - frac;
    for (0..3) |i| {
        tag.origin[i] = start.?.origin[i] * back_lerp + end.?.origin[i] * front_lerp;
        tag.axis[0][i] = start.?.axis[0][i] * back_lerp + end.?.axis[0][i] * front_lerp;
        tag.axis[1][i] = start.?.axis[1][i] * back_lerp + end.?.axis[1][i] * front_lerp;
        tag.axis[2][i] = start.?.axis[2][i] * back_lerp + end.?.axis[2][i] * front_lerp;
    }
    _ = VectorNormalize(&tag.axis[0]);
    _ = VectorNormalize(&tag.axis[1]);
    _ = VectorNormalize(&tag.axis[2]);
    return 1;
}

export fn R_ModelBounds(handle: c_int, mins: *[3]f32, maxs: *[3]f32) callconv(.c) void {
    const model = R_GetModelByHandle(handle).?;
    if (model.bmodel) |b| {
        mins.* = b.bounds[0];
        maxs.* = b.bounds[1];
        return;
    }
    const hdr = model.md3[0] orelse {
        mins.* = @splat(0);
        maxs.* = @splat(0);
        return;
    };
    const frame = at(Md3Frame, @ptrCast(hdr), hdr.ofsFrames);
    mins.* = frame.bounds[0];
    maxs.* = frame.bounds[1];
}

comptime {
    std.debug.assert(@sizeOf(Md3Header) == 108 and @sizeOf(Md3Surface) == 108 and @sizeOf(Md3Tag) == 112 and @sizeOf(Md3Frame) == 56 and @sizeOf(Md3Shader) == 68);
}
