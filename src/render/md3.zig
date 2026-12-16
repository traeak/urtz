//! The renderer's model types, as tr_local.h and qfiles.h lay them out:
//! shared by model loading (model.zig) and drawing (mesh.zig).

const MAX_QPATH = 64;
pub const MD3_MAX_LODS = 3;
pub const MAX_MOD_KNOWN = 1024;
pub const SF_MD3: i32 = 6;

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
