//! A Quake 3 BSP file (version 46, as written by q3map), read in place:
//! the header, and each lump as a table of records, bounds-checked against
//! the file once.  Records are read unaligned and little-endian (every
//! target the engine builds for is little-endian).
const std = @import("std");
const cast = @import("cast").cast;

comptime {
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}

pub const version = 46;

pub const Lump = enum(u5) {
    entities,
    shaders,
    planes,
    nodes,
    leafs,
    leaf_surfaces,
    leaf_brushes,
    models,
    brushes,
    brush_sides,
    draw_verts,
    draw_indexes,
    fogs,
    surfaces,
    lightmaps,
    light_grid,
    visibility,
};

pub const LumpDesc = extern struct { fileofs: i32, filelen: i32 };

pub const Header = extern struct {
    ident: i32,
    version: i32,
    lumps: [17]LumpDesc,
};

pub const Shader = extern struct {
    shader: [64]u8,
    surface_flags: i32,
    content_flags: i32,
};

pub const Plane = extern struct {
    normal: [3]f32,
    dist: f32,
};

pub const Node = extern struct {
    plane_num: i32,
    /// Negative: -1 - leaf number.
    children: [2]i32,
    mins: [3]i32,
    maxs: [3]i32,
};

pub const Leaf = extern struct {
    cluster: i32,
    area: i32,
    mins: [3]i32,
    maxs: [3]i32,
    first_leaf_surface: i32,
    num_leaf_surfaces: i32,
    first_leaf_brush: i32,
    num_leaf_brushes: i32,
};

pub const BrushSide = extern struct { plane_num: i32, shader_num: i32 };

pub const Brush = extern struct { first_side: i32, num_sides: i32, shader_num: i32 };

pub const Model = extern struct {
    mins: [3]f32,
    maxs: [3]f32,
    first_surface: i32,
    num_surfaces: i32,
    first_brush: i32,
    num_brushes: i32,
};

pub const Fog = extern struct { shader: [64]u8, brush_num: i32, visible_side: i32 };

pub const DrawVert = extern struct {
    xyz: [3]f32,
    st: [2]f32,
    lightmap: [2]f32,
    normal: [3]f32,
    color: [4]u8,
};

pub const SurfaceType = enum(i32) { bad, planar, patch, triangle_soup, flare, _ };

pub const Surface = extern struct {
    shader_num: i32,
    fog_num: i32,
    surface_type: SurfaceType,
    first_vert: i32,
    num_verts: i32,
    first_index: i32,
    num_indexes: i32,
    lightmap_num: i32,
    lightmap_x: i32,
    lightmap_y: i32,
    lightmap_width: i32,
    lightmap_height: i32,
    lightmap_origin: [3]f32,
    lightmap_vecs: [3][3]f32,
    patch_width: i32,
    patch_height: i32,
};

comptime {
    // As in code/qcommon/qfiles.h.
    std.debug.assert(@sizeOf(Header) == 144);
    std.debug.assert(@sizeOf(Shader) == 72);
    std.debug.assert(@sizeOf(Node) == 36);
    std.debug.assert(@sizeOf(Leaf) == 48);
    std.debug.assert(@sizeOf(Model) == 40);
    std.debug.assert(@sizeOf(DrawVert) == 44);
    std.debug.assert(@sizeOf(Surface) == 104);
}

/// Records of type T, read from unaligned bytes.
pub fn Table(comptime T: type) type {
    return struct {
        bytes: []const u8,

        const Self = @This();

        /// The lump's bytes as records, unless its size is not a multiple
        /// of theirs.
        pub fn init(bytes: []const u8) ?Self {
            if (bytes.len % @sizeOf(T) != 0) return null;
            return .{ .bytes = bytes };
        }

        pub fn len(t: Self) usize {
            return t.bytes.len / @sizeOf(T);
        }

        pub fn get(t: Self, i: usize) T {
            return std.mem.bytesToValue(T, t.bytes[i * @sizeOf(T) ..][0..@sizeOf(T)]);
        }
    };
}

pub const File = struct {
    data: []const u8,
    header: Header,

    /// The header, if the file is long enough to hold one.
    pub fn init(data: []const u8) ?File {
        if (data.len < @sizeOf(Header)) return null;
        return .{ .data = data, .header = std.mem.bytesToValue(Header, data[0..@sizeOf(Header)]) };
    }

    /// The lump's bytes, if it lies within the file.
    pub fn lump(f: File, l: Lump) ?[]const u8 {
        const d = f.header.lumps[@backingInt(l)];
        // An empty lump may say it is anywhere (some tools write odd
        // offsets for them, and nothing ever reads them).
        if (d.filelen == 0) return &.{};
        if (d.fileofs < 0 or d.filelen < 0) return null;
        const ofs: usize = cast(usize, d.fileofs);
        const len: usize = cast(usize, d.filelen);
        if (f.data.len < ofs or f.data.len - ofs < len) return null;
        return f.data[ofs..][0..len];
    }
};

/// How deep a node tree may go: far deeper than q3map makes them (UrT's
/// deepest is 66), shallow enough for the recursive walks of the collision
/// code and the renderer.
pub const max_tree_depth = 4096;

pub const TreeError = enum { loops, two_parents, too_deep, out_of_memory };

/// Whether the nodes, from node 0 (where every walk starts), form a tree:
/// no node is its own descendant or is reached by two paths (a walk would
/// take it once per path, and paths can double at every level), and the
/// tree is at most max_tree_depth deep.  Leaves (negative children) may be
/// shared.  `children(ctx, i)` gives node i's children, which must already
/// be known to be in range.
pub fn checkTree(n: usize, ctx: anytype, comptime children: fn (@TypeOf(ctx), usize) [2]i32) ?TreeError {
    if (n == 0) return null;
    const gpa = std.heap.c_allocator;
    // 0: unseen, 1: on the path, 2: done.
    const state = gpa.alloc(u8, n) catch return .out_of_memory;
    defer gpa.free(state);
    @memset(state, 0);
    const Frame = struct { node: u32, child: u2 };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(gpa);
    stack.append(gpa, .{ .node = 0, .child = 0 }) catch return .out_of_memory;
    state[0] = 1;
    while (stack.items.len != 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.child == 2) {
            state[top.node] = 2;
            _ = stack.pop();
            continue;
        }
        const c = children(ctx, top.node)[top.child];
        top.child += 1;
        if (c < 0) continue;
        switch (state[cast(usize, c)]) {
            1 => return .loops,
            2 => return .two_parents,
            else => {},
        }
        if (max_tree_depth <= stack.items.len) return .too_deep;
        state[cast(usize, c)] = 1;
        stack.append(gpa, .{ .node = cast(u32, c), .child = 0 }) catch return .out_of_memory;
    }
    return null;
}
