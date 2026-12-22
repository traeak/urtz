//! Differential test: model loading (model.zig) against code/renderer/tr_model.c
//! (test/r_model_ref.c), over stubs of the rest of the renderer that log
//! what each asks of it.
//!
//! Generated MD3 files (frames, tags, surfaces with shaders, triangles,
//! texture coordinates and vertexes, their parts in any order, with gaps,
//! unaligned, followed by other bytes; up to three levels of detail) are
//! registered both ways by a script of calls (registering under several
//! spellings, again, past the table; tags between frames; bounds; brush
//! models; the model list).  What each call returns, the log, and the model
//! table (each model's data byte for byte) must match, wherever tr_model.c
//! left models the renderer can draw.  Files tr_model.c refused (a wrong
//! version, no frames, too many vertexes or triangles, not a model) must be
//! refused the same way.
//!
//! Where tr_model.c did not (levels of detail missing or failed), damaged
//! files, every word of a file set to each boundary value, MD4 files and
//! frames below 0 go through the Zig side alone: the models it keeps must
//! pass a check of everything the renderer reads.  BSP_CORPUS=dir also
//! registers every model of dir/*.pk3 both ways.
const std = @import("std");
const cast = @import("cast").cast;
const pk3 = @import("pk3");
const m = @import("model.zig");

const testing = std.testing;
const gpa = testing.allocator;

extern fn m_files(n: c_int, names: [*]const [*:0]const u8, data: [*]const [*]const u8, lens: [*]const c_int) void;
extern fn m_reset(ref: c_int) void;
extern fn m_log() [*:0]const u8;
extern fn m_files_out() c_int;
extern fn m_call(ref: c_int, op: c_int, a: ?[*:0]const u8, i: c_int, j: c_int, k: c_int, f: f32) c_int;
extern fn m_drawable() c_int;
extern fn m_dump() [*:0]const u8;
extern fn m_num_models() c_int;
extern fn m_model(i: c_int) *m.Model;
extern const m_layout: [35]c_int;
extern const m_layout_len: c_int;

test "layout of tr_local.h and qfiles.h" {
    const M = m.Model;
    const H = m.Md3Header;
    const S = m.Md3Surface;
    const want = [_]usize{
        @sizeOf(M),                    @offsetOf(M, "type"),          @offsetOf(M, "index"),            @offsetOf(M, "dataSize"),
        @offsetOf(M, "bmodel"),        @offsetOf(M, "md3"),           @offsetOf(M, "md4"),              @offsetOf(M, "numLods"),
        @sizeOf(H),                    @offsetOf(H, "numFrames"),     @offsetOf(H, "ofsEnd"),           @sizeOf(S),
        @offsetOf(S, "numFrames"),     @offsetOf(S, "ofsXyzNormals"), @offsetOf(S, "ofsEnd"),           @sizeOf(m.Md3Tag),
        @offsetOf(m.Md3Tag, "origin"), @sizeOf(m.Md3Frame),           @offsetOf(m.Md3Frame, "radius"),  @sizeOf(m.Md3Shader),
        @sizeOf(m.BModel),             @sizeOf(m.Orientation),        @offsetOf(m.Orientation, "axis"),
    };
    const consts = [_]c_int{
        m.MAX_MOD_KNOWN,                              m.MD3_MAX_LODS,                               m.SF_MD3, m.ModType.bad, m.ModType.brush, m.ModType.mesh, m.ModType.md4, 1000, 6000,
        ('3' << 24) + ('P' << 16) + ('D' << 8) + 'I', ('4' << 24) + ('P' << 16) + ('D' << 8) + 'I', 15,
    };
    try testing.expectEqual(@as(c_int, want.len + consts.len), m_layout_len);
    for (want, m_layout[0..want.len], 0..) |a, c, i| {
        errdefer std.debug.print("layout entry {d}\n", .{i});
        try testing.expectEqual(a, cast(usize, c));
    }
    for (consts, m_layout[want.len..], 0..) |a, c, i| {
        errdefer std.debug.print("constant {d}\n", .{i});
        try testing.expectEqual(a, c);
    }
}

// ---- files ------------------------------------------------------------------------

const Files = struct {
    names: std.ArrayList([*:0]const u8) = .empty,
    data: std.ArrayList([*]const u8) = .empty,
    lens: std.ArrayList(c_int) = .empty,
    name_bufs: std.ArrayList([:0]u8) = .empty,
    data_bufs: std.ArrayList([]u8) = .empty,

    fn deinit(f: *Files) void {
        for (f.name_bufs.items) |o| gpa.free(o);
        for (f.data_bufs.items) |o| gpa.free(o);
        f.name_bufs.deinit(gpa);
        f.data_bufs.deinit(gpa);
        f.names.deinit(gpa);
        f.data.deinit(gpa);
        f.lens.deinit(gpa);
    }

    /// Adds a file; takes the data.
    fn add(f: *Files, name: []const u8, data: []u8) !void {
        const n = try gpa.dupeSentinel(u8, name, 0);
        try f.name_bufs.append(gpa, n);
        try f.data_bufs.append(gpa, data);
        try f.names.append(gpa, n.ptr);
        try f.data.append(gpa, data.ptr);
        try f.lens.append(gpa, cast(c_int, data.len));
    }

    fn apply(f: *const Files) void {
        m_files(cast(c_int, f.names.items.len), f.names.items.ptr, f.data.items.ptr, f.lens.items.ptr);
    }
};

// ---- an MD3 generator ------------------------------------------------------------------

const Shape = struct {
    frames: u32,
    tags: u32,
    tag_names: []const []const u8,
};

const tag_names = [_][]const u8{ "tag_weapon", "tag_head", "tag_torso", "tag_flash", "Tag_Upper" };
const surf_names = [_][]const u8{ "a_1", "h_head", "Body_1", "u_torso", "l_legs_2", "w_", "_x", "ab", "UPPER_case", "a_b_c" };
const shader_names = [_][]const u8{ "models/players/a/head.tga", "models/players/a/body", "models/missing.tga", "textures/x", "MODELS/Upper.jpg", "" };

const Gen = struct {
    r: std.Random,
    out: std.ArrayList(u8) = .empty,

    fn deinit(g: *Gen) void {
        g.out.deinit(gpa);
    }

    fn chance(g: *Gen, n: u32) bool {
        return g.r.uintLessThan(u32, n) == 0;
    }

    fn pad(g: *Gen) !void {
        if (g.chance(3)) try g.out.appendNTimes(gpa, 0xcd, g.r.uintLessThan(usize, 9));
    }

    fn put(g: *Gen, at: usize, comptime T: type, v: T) void {
        const U = if (T == f32) u32 else T;
        std.mem.writeInt(U, g.out.items[at..][0..@sizeOf(T)], @bitCast(v), .little);
    }

    fn word(g: *Gen, comptime T: type, v: T) !void {
        var b: [@sizeOf(T)]u8 = undefined;
        const U = if (T == f32) u32 else T;
        std.mem.writeInt(U, &b, @bitCast(v), .little);
        try g.out.appendSlice(gpa, &b);
    }

    fn name(g: *Gen, len: usize, s: []const u8) !void {
        var b: [64]u8 = @splat(0);
        @memcpy(b[0..@min(s.len, len - 1)], s[0..@min(s.len, len - 1)]);
        // (what follows the end of a name is not read)
        if (g.chance(4)) {
            for (b[@min(s.len, len - 1) + 1 .. len]) |*c| c.* = g.r.int(u8);
        }
        try g.out.appendSlice(gpa, b[0..len]);
    }

    fn float(g: *Gen) !void {
        const v: f32 = if (g.chance(20)) @bitCast(g.r.int(u32)) else (g.r.float(f32) - 0.5) * 200;
        try g.word(f32, v);
    }

    /// An MD3 file of this shape (all levels of a model share the tags).
    fn md3(g: *Gen, shape: Shape, version: i32) ![]u8 {
        g.out.clearRetainingCapacity();
        const nsurf = g.r.uintLessThan(u32, 5);
        try g.word(i32, ('3' << 24) + ('P' << 16) + ('D' << 8) + 'I');
        try g.word(i32, version);
        try g.name(64, "models/gen");
        try g.word(i32, g.r.int(i32)); // flags
        try g.word(i32, cast(i32, shape.frames));
        try g.word(i32, cast(i32, shape.tags));
        try g.word(i32, cast(i32, nsurf));
        try g.word(i32, g.r.int(i32)); // skins
        try g.out.appendNTimes(gpa, 0, 16); // offsets, below
        std.debug.assert(g.out.items.len == 108);

        // the parts in any order
        var order = [_]u8{ 0, 1, 2 };
        g.r.shuffle(u8, &order);
        for (order) |part| {
            try g.pad();
            const start: i32 = cast(i32, g.out.items.len);
            switch (part) {
                0 => {
                    g.put(92, i32, start);
                    for (0..shape.frames) |_| {
                        for (0..10) |_| try g.float();
                        try g.name(16, "frame");
                    }
                },
                1 => {
                    g.put(96, i32, start);
                    for (0..shape.frames) |_| for (0..shape.tags) |t| {
                        try g.name(64, shape.tag_names[t]);
                        for (0..12) |_| try g.float();
                    };
                },
                else => {
                    g.put(100, i32, start);
                    for (0..nsurf) |_| try g.surface(shape);
                },
            }
        }
        const end: i32 = cast(i32, g.out.items.len);
        g.put(104, i32, end);
        // other bytes after the end
        if (g.chance(5)) try g.out.appendNTimes(gpa, 0xee, g.r.uintLessThan(usize, 40));
        return gpa.dupe(u8, g.out.items);
    }

    fn surface(g: *Gen, shape: Shape) !void {
        const base = g.out.items.len;
        const verts: u32 = if (g.chance(10)) 0 else g.r.uintLessThan(u32, 40) + 1;
        const tris: u32 = if (verts == 0) 0 else g.r.uintLessThan(u32, 30);
        const shaders: u32 = g.r.uintLessThan(u32, 4);
        // a surface may have more frames than the model
        const frames: u32 = shape.frames + @as(u32, if (g.chance(8)) 1 else 0);
        try g.word(i32, g.r.int(i32)); // ident
        try g.name(64, surf_names[g.r.uintLessThan(usize, surf_names.len)]);
        try g.word(i32, g.r.int(i32)); // flags
        try g.word(i32, cast(i32, frames));
        try g.word(i32, cast(i32, shaders));
        try g.word(i32, cast(i32, verts));
        try g.word(i32, cast(i32, tris));
        try g.out.appendNTimes(gpa, 0, 20); // offsets, below
        var order = [_]u8{ 0, 1, 2, 3 };
        g.r.shuffle(u8, &order);
        for (order) |part| {
            try g.pad();
            const ofs: i32 = cast(i32, g.out.items.len - base);
            switch (part) {
                0 => {
                    g.put(base + 92, i32, ofs);
                    for (0..shaders) |_| {
                        try g.name(64, shader_names[g.r.uintLessThan(usize, shader_names.len)]);
                        try g.word(i32, g.r.int(i32));
                    }
                },
                1 => {
                    g.put(base + 88, i32, ofs);
                    for (0..tris * 3) |_| try g.word(i32, cast(i32, g.r.uintLessThan(u32, verts)));
                },
                2 => {
                    g.put(base + 96, i32, ofs);
                    for (0..verts * 2) |_| try g.float();
                },
                else => {
                    g.put(base + 100, i32, ofs);
                    for (0..verts * frames * 4) |_| try g.word(i16, g.r.int(i16));
                },
            }
        }
        try g.pad();
        g.put(base + 104, i32, cast(i32, g.out.items.len - base));
    }
};

/// What tr_model.c refused in its own way.
const Refusal = enum { none, version, no_frames, too_many_verts, too_many_tris, not_a_model, short };

fn refuse(g: *Gen, data: []u8, how: Refusal) void {
    switch (how) {
        .none => {},
        .version => std.mem.writeInt(i32, data[4..8], g.r.intRangeAtMost(i32, 14, 16) + 2, .little),
        .no_frames => std.mem.writeInt(i32, data[76..80], 0, .little),
        .too_many_verts, .too_many_tris => {
            // the first surface (if any)
            if (std.mem.readInt(i32, data[84..88], .little) == 0) return;
            const s: usize = cast(usize, std.mem.readInt(i32, data[100..104], .little));
            if (how == .too_many_verts) {
                std.mem.writeInt(i32, data[s + 80 ..][0..4], g.r.intRangeAtMost(i32, 1001, 1 << 30), .little);
            } else {
                std.mem.writeInt(i32, data[s + 84 ..][0..4], g.r.intRangeAtMost(i32, 2001, 1 << 29), .little);
            }
        },
        .not_a_model => data[0] = 'X',
        .short => {},
    }
}

// ---- scripts ---------------------------------------------------------------------------

const Op = enum(c_int) { register, lerp, bounds, list, brush, fill, begin };

const Call = struct {
    op: Op,
    a: ?[:0]const u8 = null,
    i: c_int = 0,
    j: c_int = 0,
    k: c_int = 0,
    f: f32 = 0,
};

const Run = struct {
    rets: std.ArrayList(c_int) = .empty,
    log: []u8 = &.{},
    dump: []u8 = &.{},
    drawable: bool = true,
    dropped: bool = false,

    fn deinit(r: *Run) void {
        r.rets.deinit(gpa);
        gpa.free(r.log);
        gpa.free(r.dump);
    }
};

/// Runs the calls on one side, from an empty renderer; a call's handle
/// argument (i) below -1000 means the handle the call that many back
/// returned.  Stops at a drop (the engine restarts the renderer).
fn runSide(ref: bool, calls: []const Call) !Run {
    m_reset(@intFromBool(ref));
    var run: Run = .{};
    errdefer run.deinit();
    for (calls) |c| {
        const ret = m_call(@intFromBool(ref), @backingInt(c.op), if (c.a) |x| x.ptr else null, c.i, c.j, c.k, c.f);
        try run.rets.append(gpa, ret);
        if (ret == -999999) {
            run.dropped = true;
            break;
        }
    }
    run.log = try gpa.dupe(u8, std.mem.span(m_log()));
    run.dump = try gpa.dupe(u8, std.mem.span(m_dump()));
    run.drawable = m_drawable() != 0;
    return run;
}

fn firstDifference(what: []const u8, a: []const u8, b: []const u8) void {
    var la = std.mem.splitScalar(u8, a, '\n');
    var lb = std.mem.splitScalar(u8, b, '\n');
    var line: usize = 0;
    var context: [4][]const u8 = @splat("");
    while (true) : (line += 1) {
        const x = la.next();
        const y = lb.next();
        if (x == null and y == null) return;
        if (x == null or y == null or !std.mem.eql(u8, x.?, y.?)) {
            std.debug.print("{s} differs at line {d}:\n", .{ what, line + 1 });
            for (context) |c| std.debug.print("    {s}\n", .{c[0..@min(c.len, 300)]});
            const cx: []const u8 = x orelse "<end>";
            const zy: []const u8 = y orelse "<end>";
            std.debug.print("  C:   {s}\n  Zig: {s}\n", .{ cx[0..@min(cx.len, 400)], zy[0..@min(zy.len, 400)] });
            return;
        }
        std.mem.copyForwards([]const u8, context[0..3], context[1..]);
        context[3] = x.?;
    }
}

const Outcome = enum { compared, undrawable };

/// Runs the calls both ways.  Where tr_model.c left models the renderer can
/// draw, the returns, the logs and the models must match; elsewhere only
/// the Zig side is checked.
fn compareRun(files: *const Files, calls: []const Call) !Outcome {
    files.apply();
    var c = try runSide(true, calls);
    defer c.deinit();
    var z = try runSide(false, calls);
    defer z.deinit();
    try testing.expectEqual(0, m_files_out());
    // (after a drop the engine restarts the renderer)
    if (!z.dropped) try checkInvariants();
    // (after a drop, the half-loaded model left is compared too)
    if (!c.drawable and !c.dropped) return .undrawable;
    errdefer {
        firstDifference("log", c.log, z.log);
        firstDifference("models", c.dump, z.dump);
    }
    try testing.expectEqualSlices(c_int, c.rets.items, z.rets.items);
    try testing.expect(std.mem.eql(u8, c.log, z.log));
    try testing.expect(std.mem.eql(u8, c.dump, z.dump));
    return .compared;
}

/// Runs the calls on the Zig side alone.
fn zigRun(files: *const Files, calls: []const Call) !void {
    files.apply();
    var z = try runSide(false, calls);
    defer z.deinit();
    try testing.expectEqual(0, m_files_out());
    if (!z.dropped) try checkInvariants();
}

/// What the renderer reads of a mesh model, as it reads it.
fn checkInvariants() !void {
    const n = m_num_models();
    try testing.expect(1 <= n and n <= m.MAX_MOD_KNOWN);
    var i: c_int = 0;
    while (i < n) : (i += 1) {
        const mod = m_model(i);
        try testing.expectEqual(i, mod.index);
        try testing.expect(std.mem.indexOfScalar(u8, &mod.name, 0) != null);
        if (mod.type != m.ModType.mesh) {
            if (mod.type == m.ModType.bad) for (mod.md3) |x| try testing.expect(x == null);
            continue;
        }
        try testing.expect(1 <= mod.numLods and mod.numLods <= m.MD3_MAX_LODS);
        const frames0 = mod.md3[0].?.numFrames;
        for (mod.md3, 0..) |hp, k| {
            const h = hp orelse {
                try testing.expect(mod.numLods <= k);
                continue;
            };
            try checkMd3(h, frames0);
        }
    }
}

fn inBlock(off: i64, n: i64, size: i64, end: i64) bool {
    return 0 <= off and 0 <= n and @as(i128, off) + @as(i128, n) * size <= end;
}

fn checkMd3(h: *m.Md3Header, frames0: i32) !void {
    const end: i64 = h.ofsEnd;
    const mem: [*]u8 = @ptrCast(h);
    try testing.expect(108 <= end);
    try testing.expect(1 <= h.numFrames and frames0 <= h.numFrames);
    try testing.expect(inBlock(h.ofsFrames, h.numFrames, 56, end));
    try testing.expect(0 <= h.numTags and inBlock(h.ofsTags, @as(i64, h.numTags) * h.numFrames, 112, end));
    for (0..cast(usize, @as(i64, h.numTags) * h.numFrames)) |t| {
        const off: usize = cast(usize, h.ofsTags + cast(i64, t) * 112);
        try testing.expect(std.mem.indexOfScalar(u8, mem[off..][0..64], 0) != null);
    }
    try testing.expect(0 <= h.numSurfaces);
    var off: i64 = h.ofsSurfaces;
    for (0..cast(usize, h.numSurfaces)) |_| {
        try testing.expect(inBlock(off, 1, 108, end));
        const s: *align(1) m.Md3Surface = @ptrCast(mem + cast(usize, off));
        const se = end - off;
        try testing.expectEqual(m.SF_MD3, s.ident);
        try testing.expect(std.mem.indexOfScalar(u8, &s.name, 0) != null);
        try testing.expect(0 <= s.numVerts and s.numVerts <= 1000);
        try testing.expect(0 <= s.numTriangles and s.numTriangles * 3 <= 6000);
        try testing.expect(inBlock(s.ofsShaders, s.numShaders, 68, se));
        try testing.expect(inBlock(s.ofsTriangles, s.numTriangles, 12, se));
        try testing.expect(inBlock(s.ofsSt, s.numVerts, 8, se));
        try testing.expect(inBlock(s.ofsXyzNormals, @as(i64, s.numVerts) * h.numFrames, 8, se));
        const sb = mem + cast(usize, off);
        for (0..cast(usize, s.numShaders)) |k| {
            const p: usize = cast(usize, s.ofsShaders + cast(i64, k) * 68);
            try testing.expect(std.mem.indexOfScalar(u8, sb[p..][0..64], 0) != null);
        }
        for (0..cast(usize, s.numTriangles * 3)) |k| {
            const p: usize = cast(usize, s.ofsTriangles + cast(i64, k) * 4);
            const idx = std.mem.readInt(i32, sb[p..][0..4], .little);
            try testing.expect(0 <= idx and idx < s.numVerts);
        }
        off += s.ofsEnd;
    }
}

// ---- generated models -------------------------------------------------------------------

const LodSet = enum { l0, l01, l012, l02, l1, l2, l12, fewer_frames, failed_lod };

const model_names = [_][]const u8{ "models/m0", "models/m1", "models/m2", "models/weapons/m3", "models/m4" };

/// A model of several levels; returns the refusal it was given.
fn genModel(g: *Gen, files: *Files, base: []const u8, set: LodSet, how: Refusal) !void {
    const tags = g.r.uintLessThan(u32, 4);
    var names: [4][]const u8 = undefined;
    for (&names) |*t| t.* = tag_names[g.r.uintLessThan(usize, tag_names.len)];
    const shape: Shape = .{ .frames = g.r.uintLessThan(u32, 4) + 1, .tags = tags, .tag_names = &names };
    const lods: []const u8 = switch (set) {
        .l0 => &.{0},
        .l01 => &.{ 0, 1 },
        .l012, .fewer_frames, .failed_lod => &.{ 0, 1, 2 },
        .l02 => &.{ 0, 2 },
        .l1 => &.{1},
        .l2 => &.{2},
        .l12 => &.{ 1, 2 },
    };
    for (lods) |lod| {
        var s = shape;
        if (set == .fewer_frames and lod == 2 and 1 < s.frames) s.frames -= 1;
        const data = try g.md3(s, 15);
        if (lod == 0) refuse(g, data, how);
        if (set == .failed_lod and lod == 1) refuse(g, data, .version);
        var path: [96]u8 = undefined;
        const p = if (lod == 0)
            try std.fmt.bufPrint(&path, "{s}.md3", .{base})
        else
            try std.fmt.bufPrint(&path, "{s}_{d}.md3", .{ base, lod });
        try files.add(p, data);
    }
}

fn genCase(r: std.Random, files: *Files, calls: *std.ArrayList(Call), names: *std.ArrayList([:0]u8), wild: bool) !void {
    var g: Gen = .{ .r = r };
    defer g.deinit();
    for (model_names) |base| {
        if (r.uintLessThan(u8, 6) == 0) continue; // no files
        const set: LodSet = if (wild)
            r.enumValue(LodSet)
        else switch (r.uintLessThan(u8, 10)) {
            0, 1, 2 => .l0,
            3, 4 => .l01,
            else => .l012,
        };
        const how: Refusal = if (r.uintLessThan(u8, 6) == 0) r.enumValue(Refusal) else .none;
        if (how == .short) {
            var path: [96]u8 = undefined;
            // (tr_model.c read the 4-byte ident of a shorter file)
            if (!wild) continue;
            try files.add(try std.fmt.bufPrint(&path, "{s}.md3", .{base}), try gpa.dupe(u8, "ID"));
            continue;
        }
        try genModel(&g, files, base, set, how);
    }

    const spellings = [_][]const u8{ "", ".md3", ".MD3", ".foo", ".md3.bak" };
    for (model_names) |base| for (spellings) |sp| {
        try names.append(gpa, try std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ base, sp }, 0));
    };
    try names.append(gpa, try gpa.dupeSentinel(u8, "", 0));
    try names.append(gpa, try gpa.dupeSentinel(u8, "models/nothere", 0));
    try names.append(gpa, try std.fmt.allocPrintSentinel(gpa, "models/{s}", .{"yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy"}, 0)); // 64 long

    var handles: std.ArrayList(c_int) = .empty;
    defer handles.deinit(gpa);
    for (0..r.uintLessThan(usize, 30) + 5) |_| {
        const call: Call = switch (r.uintLessThan(u8, 12)) {
            0...4 => .{ .op = .register, .a = names.items[r.uintLessThan(usize, names.items.len)] },
            5...7 => .{
                .op = .lerp,
                .a = tag_name_z[r.uintLessThan(usize, tag_name_z.len)],
                .i = -1001 - @as(c_int, r.uintLessThan(u8, 6)), // a recent register's handle
                .j = r.intRangeAtMost(c_int, 0, 6),
                .k = r.intRangeAtMost(c_int, 0, 6),
                .f = if (r.boolean()) r.float(f32) else cast(f32, r.intRangeAtMost(i8, -1, 2)),
            },
            8, 9 => .{ .op = .bounds, .i = if (r.boolean()) -1001 - @as(c_int, r.uintLessThan(u8, 6)) else (&[_]c_int{ -5, 0, 1024, 5000 })[r.uintLessThan(usize, 4)] },
            10 => .{ .op = .list },
            else => .{ .op = if (r.uintLessThan(u8, 40) == 0) .fill else .brush, .i = r.intRangeAtMost(c_int, 0, 99) },
        };
        try calls.append(gpa, call);
    }
}

const tag_name_z = [_][:0]const u8{ "tag_weapon", "tag_head", "tag_torso", "tag_flash", "Tag_Upper", "tag_none", "" };

test "generated models load as tr_model.c loads them" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    var compared: usize = 0;
    var dropped: usize = 0;
    var refused: usize = 0;
    for (0..1500) |case| {
        errdefer std.debug.print("case {d}\n", .{case});
        var files: Files = .{};
        defer files.deinit();
        var calls: std.ArrayList(Call) = .empty;
        defer calls.deinit(gpa);
        var names: std.ArrayList([:0]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        try genCase(r, &files, &calls, &names, false);
        try bindHandles(&files, calls.items, true);
        if (try compareRun(&files, calls.items) == .compared) compared += 1;
        const log = std.mem.span(m_log());
        if (std.mem.indexOf(u8, log, "-> dropped") != null) dropped += 1;
        if (std.mem.indexOf(u8, log, "wrong version") != null or std.mem.indexOf(u8, log, "no frames") != null) refused += 1;
    }
    std.debug.print("generated: {d} compared, {d} with a drop, {d} with a refusal\n", .{ compared, dropped, refused });
    try testing.expect(1490 < compared and 0 < dropped and 0 < refused);
}

/// Replaces handle references with the handles the reference side gave the
/// registers before them (run once to learn them).
fn bindHandles(files: *const Files, calls: []Call, ref: bool) !void {
    files.apply();
    m_reset(@intFromBool(ref));
    var got: std.ArrayList(c_int) = .empty;
    defer got.deinit(gpa);
    for (calls) |*c| {
        if (c.i < -1000 and (c.op == .lerp or c.op == .bounds)) {
            const back: usize = cast(usize, -1000 - c.i);
            c.i = if (back <= got.items.len) got.items[got.items.len - back] else 0;
        }
        const ret = m_call(@intFromBool(ref), @backingInt(c.op), if (c.a) |x| x.ptr else null, c.i, c.j, c.k, c.f);
        if (ret == -999999) break;
        if (c.op == .register) try got.append(gpa, ret);
    }
}

test "levels of detail tr_model.c left undrawable, damaged files, MD4: the Zig side" {
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();
    const n: usize = if (std.c.getenv("MODEL_FUZZ")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 3000;
    for (0..n) |case| {
        errdefer std.debug.print("case {d}\n", .{case});
        var files: Files = .{};
        defer files.deinit();
        var calls: std.ArrayList(Call) = .empty;
        defer calls.deinit(gpa);
        var names: std.ArrayList([:0]u8) = .empty;
        defer {
            for (names.items) |x| gpa.free(x);
            names.deinit(gpa);
        }
        try genCase(r, &files, &calls, &names, true);
        // damage some files
        for (files.data_bufs.items) |d| {
            switch (r.uintLessThan(u8, 4)) {
                0 => for (0..r.uintLessThan(usize, 6) + 1) |_| {
                    const at = r.uintLessThan(usize, d.len);
                    d[at] = r.int(u8);
                },
                1 => if (8 <= d.len) {
                    // a word, anywhere
                    const at = r.uintLessThan(usize, d.len - 3) & ~@as(usize, 3);
                    std.mem.writeInt(i32, d[at..][0..4], boundary[r.uintLessThan(usize, boundary.len)], .little);
                },
                2 => if (4 <= d.len and r.uintLessThan(u8, 4) == 0) {
                    @memcpy(d[0..4], "IDP4");
                },
                else => {},
            }
        }
        // negative frames, for the tags
        for (calls.items) |*c| {
            if (c.op == .lerp and r.boolean()) c.j = -r.intRangeAtMost(c_int, 1, 5);
        }
        try bindHandles(&files, calls.items, false);
        try zigRun(&files, calls.items);
    }
}

const boundary = [_]i32{ 0, 1, -1, 2, 3, 4, 7, 8, 12, 56, 64, 68, 107, 108, 109, 112, 1000, 1001, 2000, 2001, 4096, 0x7fffffff, -0x80000000, 0x40000000, -108 };

test "every word of a model set to each boundary value" {
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    var g: Gen = .{ .r = r };
    defer g.deinit();
    var names: [4][]const u8 = .{ "tag_a", "tag_b", "tag_c", "tag_d" };
    const shape: Shape = .{ .frames = 2, .tags = 2, .tag_names = &names };
    // a small model with two surfaces
    var orig: []u8 = undefined;
    while (true) {
        orig = try g.md3(shape, 15);
        if (std.mem.readInt(i32, orig[84..88], .little) == 2 and orig.len < 1500) break;
        gpa.free(orig);
    }
    defer gpa.free(orig);
    const calls = [_]Call{
        .{ .op = .register, .a = "models/b.md3" },
        .{ .op = .lerp, .a = "tag_a", .i = 1, .j = 0, .k = 1, .f = 0.5 },
        .{ .op = .lerp, .a = "tag_b", .i = 1, .j = 3, .k = -2, .f = 0.25 },
        .{ .op = .bounds, .i = 1 },
        .{ .op = .list },
    };
    var loads: usize = 0;
    var kept: usize = 0;
    var w: usize = 0;
    while (w + 4 <= orig.len) : (w += 4) {
        for (boundary) |v| {
            errdefer std.debug.print("word {d} = {d}\n", .{ w, v });
            var files: Files = .{};
            defer files.deinit();
            const d = try gpa.dupe(u8, orig);
            std.mem.writeInt(i32, d[w..][0..4], v, .little);
            try files.add("models/b.md3", d);
            try zigRun(&files, &calls);
            loads += 1;
            if (m_model(1).type == m.ModType.mesh) kept += 1;
        }
    }
    std.debug.print("boundary: {d} loads, {d} kept\n", .{ loads, kept });
}

test "a level of detail with fewer frames gives way to the more detailed one" {
    var prng: std.Random.DefaultPrng = .init(5);
    var g: Gen = .{ .r = prng.random() };
    defer g.deinit();
    var names: [4][]const u8 = .{ "tag_a", "tag_b", "tag_c", "tag_d" };
    var files: Files = .{};
    defer files.deinit();
    try files.add("models/f.md3", try g.md3(.{ .frames = 3, .tags = 1, .tag_names = &names }, 15));
    try files.add("models/f_1.md3", try g.md3(.{ .frames = 3, .tags = 1, .tag_names = &names }, 15));
    try files.add("models/f_2.md3", try g.md3(.{ .frames = 2, .tags = 1, .tag_names = &names }, 15));
    try zigRun(&files, &.{.{ .op = .register, .a = "models/f" }});
    const mod = m_model(1);
    try testing.expectEqual(m.ModType.mesh, mod.type);
    try testing.expectEqual(@as(c_int, 3), mod.numLods);
    try testing.expect(mod.md3[2] == mod.md3[1] and mod.md3[1] != mod.md3[0]);
    try testing.expect(std.mem.indexOf(u8, std.mem.span(m_log()), "fewer frames") != null);
}

test "registration begins as in tr_model.c" {
    var files: Files = .{};
    defer files.deinit();
    try testing.expectEqual(Outcome.compared, try compareRun(&files, &.{.{ .op = .begin }}));
    try testing.expect(std.mem.indexOf(u8, std.mem.span(m_log()), "config 1, viewCluster -1, registered 1") != null);
}

test "the model table full: refused, as tr_model.c" {
    var files: Files = .{};
    defer files.deinit();
    var prng: std.Random.DefaultPrng = .init(4);
    var g: Gen = .{ .r = prng.random() };
    defer g.deinit();
    var names: [4][]const u8 = .{ "tag_a", "tag_b", "tag_c", "tag_d" };
    try files.add("models/a.md3", try g.md3(.{ .frames = 1, .tags = 1, .tag_names = &names }, 15));
    const calls = [_]Call{ .{ .op = .fill }, .{ .op = .register, .a = "models/a.md3" }, .{ .op = .brush }, .{ .op = .list } };
    try testing.expectEqual(Outcome.compared, try compareRun(&files, &calls));
    try testing.expect(std.mem.indexOf(u8, std.mem.span(m_log()), "R_AllocModel() failed") != null);
}

// ---- the game's models --------------------------------------------------------------------

fn readEntry(arc: *pk3.Archive, i: usize, size: usize) ![]u8 {
    const data = try gpa.alloc(u8, size);
    errdefer gpa.free(data);
    const file = try pk3.openFile(arc, i);
    defer pk3.closeFile(file);
    var got: usize = 0;
    while (got < data.len) {
        const n = try file.read(data[got..]);
        if (n == 0) break;
        got += n;
    }
    if (got != data.len) return error.ShortRead;
    return data;
}

test "corpus (BSP_CORPUS=dir of pk3s)" {
    const dir_path = std.c.getenv("BSP_CORPUS") orelse return error.SkipZigTest;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, std.mem.span(dir_path), .{ .iterate = true });
    defer dir.close(io);

    var files: Files = .{};
    defer files.deinit();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    var it = dir.iterate();
    var path: [4096]u8 = undefined;
    while (try it.next(io)) |ent| {
        if (!std.ascii.endsWithIgnoreCase(ent.name, ".pk3")) continue;
        const full = try std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ dir_path, ent.name }, 0);
        const arc = pk3.open(full) orelse return error.BadPk3;
        defer pk3.close(arc);
        for (arc.entries, 0..) |entry, i| {
            if (!std.ascii.endsWithIgnoreCase(entry.name, ".md3")) continue;
            if (seen.contains(entry.name)) continue;
            try files.add(entry.name, try readEntry(arc, i, entry.uncompressed));
            try seen.put(gpa, files.name_bufs.items[files.name_bufs.items.len - 1], {});
        }
    }

    // Each model by its most detailed file's name, then its tags and bounds.
    var calls: std.ArrayList(Call) = .empty;
    defer calls.deinit(gpa);
    var models: usize = 0;
    var tag_bufs: std.ArrayList([:0]u8) = .empty;
    defer {
        for (tag_bufs.items) |t| gpa.free(t);
        tag_bufs.deinit(gpa);
    }
    for (files.name_bufs.items, files.data_bufs.items) |name, data| {
        if (lodOf(name)) |base| {
            var b: [256]u8 = undefined;
            if (seen.contains(try std.fmt.bufPrint(&b, "{s}.md3", .{base}))) continue;
        }
        try calls.append(gpa, .{ .op = .register, .a = name });
        models += 1;
        const frames: c_int = if (108 <= data.len) std.mem.readInt(i32, data[76..80], .little) else 1;
        const ntags: usize = if (108 <= data.len) cast(usize, @max(0, std.mem.readInt(i32, data[80..84], .little))) else 0;
        const ofs_tags: usize = if (108 <= data.len) cast(usize, @max(0, std.mem.readInt(i32, data[96..100], .little))) else 0;
        for (0..ntags) |t| {
            const z = try gpa.dupeSentinel(u8, std.mem.sliceTo(data[ofs_tags + t * 112 ..][0..64], 0), 0);
            try tag_bufs.append(gpa, z);
            try calls.append(gpa, .{ .op = .lerp, .a = z, .i = -1001, .j = 0, .k = frames - 1, .f = 0.3 });
            try calls.append(gpa, .{ .op = .lerp, .a = z, .i = -1001, .j = frames + 3, .k = @divTrunc(frames, 2), .f = 1 });
        }
        try calls.append(gpa, .{ .op = .bounds, .i = -1001 });
    }
    try calls.append(gpa, .{ .op = .list });
    try bindHandles(&files, calls.items, true);
    try testing.expectEqual(Outcome.compared, try compareRun(&files, calls.items));
    var mesh: usize = 0;
    var i: c_int = 1;
    while (i < m_num_models()) : (i += 1) {
        if (m_model(i).type == m.ModType.mesh) mesh += 1;
    }
    std.debug.print("corpus: {d} files, {d} models registered, {d} loaded\n", .{ files.names.items.len, models, mesh });
}

/// The model a lower level of detail (name_1.md3, name_2.md3) is of.
fn lodOf(name: []const u8) ?[]const u8 {
    if (name.len < 7) return null;
    const s = name[name.len - 6 ..];
    if (s[0] == '_' and (s[1] == '1' or s[1] == '2') and std.ascii.eqlIgnoreCase(s[2..], ".md3")) return name[0 .. name.len - 6];
    return null;
}
