//! The shader system: replaces code/renderer/tr_shader.c (kept as the
//! test's reference).  R_InitShaders gathers the scripts/*.shader text and
//! indexes it by shader name; R_FindShader and the RE_RegisterShader calls
//! parse a shader from that text, or make one from an image, optimize it
//! (multitexture and vertex lighting collapses, the fast stage iterators)
//! and keep it on the hunk in tr.shaders, sorted in tr.sortedShaders.
//!
//! The text is read with the engine's tokenizer (COM_ParseExt and its
//! helpers, in q_shared.zig), so it splits the same way on every platform.
//!
//! The same text gives the same shaders, with the same image requests and
//! messages, in the same order.  Where tr_shader.c could be sent out of
//! bounds, this is defined instead:
//!   * names are stripped of their extension into MAX_QPATH, cut at 63
//!     characters (a long name, as a skin file or a worldspawn remap can
//!     give, overran the stack);
//!   * a tcMod line keeps the words that fit its 1024-byte buffer (they
//!     were appended without a bound);
//!   * a lightmap number below LIGHTMAP_2D is taken as no lightmap
//!     (tr.lightmaps was indexed with it);
//!   * with no shader files, names are just not found (a NULL table was
//!     read), and R_InitShaders forgets the previous text;
//!   * a color out of a byte's range takes the value x86 gives it (the
//!     conversion is undefined in C);
//!   * an `rgbGen const` cut short by the end of its line has 0 for what it
//!     does not give (tr_shader.c left it uninitialized);
//!   * stages without an image are skipped where tr_shader.c followed them
//!     (the flare shader, and the 3Dfx multitexture check).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const isPlant = @import("sway.zig").isPlant;
const shineOf = @import("shine_list.zig").of;

const MAX_QPATH = 64;
const MAX_TOKEN_CHARS = 1024;
pub const MAX_SHADER_STAGES = 8;
pub const TR_MAX_TEXMODS = 4;
pub const MAX_IMAGE_ANIMATIONS = 8;
pub const NUM_TEXTURE_BUNDLES = 2;
pub const MAX_SHADER_DEFORMS = 3;
pub const MAX_STATES_PER_SHADER = 32;
pub const MAX_SHADERS = 16384;
const FILE_HASH_SIZE = 1024;
const MAX_SHADERTEXT_HASH = 2048;
const MAX_SHADER_FILES = 4096;

// ---- the renderer's shaders (tr_local.h); checked by the test's layout table

pub const Image = c.image_t;

pub const WaveForm = extern struct {
    func: c_int,
    base: f32,
    amplitude: f32,
    phase: f32,
    frequency: f32,
};

pub const DeformStage = extern struct {
    deformation: c_int,
    moveVector: [3]f32,
    deformationWave: WaveForm,
    deformationSpread: f32,
    bulgeWidth: f32,
    bulgeHeight: f32,
    bulgeSpeed: f32,
};

pub const TexModInfo = extern struct {
    type: c_int,
    wave: WaveForm,
    matrix: [2][2]f32,
    translate: [2]f32,
    scale: [2]f32,
    scroll: [2]f32,
    rotateSpeed: f32,
};

pub const TextureBundle = extern struct {
    image: [MAX_IMAGE_ANIMATIONS]?*Image,
    numImageAnimations: c_int,
    imageAnimationSpeed: f32,
    tcGen: c_int,
    tcGenVectors: [2][3]f32,
    numTexMods: c_int,
    texMods: ?[*]TexModInfo,
    videoMapHandle: c_int,
    isLightmap: c_int,
    vertexLightmap: c_int,
    isVideoMap: c_int,
};

pub const Stage = extern struct {
    active: c_int,
    bundle: [NUM_TEXTURE_BUNDLES]TextureBundle,
    rgbWave: WaveForm,
    rgbGen: c_int,
    alphaWave: WaveForm,
    alphaGen: c_int,
    constantColor: [4]u8,
    stateBits: c_uint,
    adjustColorsForFog: c_int,
    isDetail: c_int,
};

pub const SkyParms = extern struct {
    cloudHeight: f32,
    outerbox: [6]?*Image,
    innerbox: [6]?*Image,
};

pub const FogParms = extern struct { color: [3]f32, depthForOpaque: f32 };

pub const StageIterator = *const fn () callconv(.c) void;

pub const Shader = extern struct {
    name: [MAX_QPATH]u8,
    lightmapIndex: c_int,
    index: c_int,
    sortedIndex: c_int,
    sort: f32,
    defaultShader: c_int,
    explicitlyDefined: c_int,
    surfaceFlags: c_int,
    contentFlags: c_int,
    entityMergable: c_int,
    isSky: c_int,
    sky: SkyParms,
    fogParms: FogParms,
    portalRange: f32,
    multitextureEnv: c_int,
    cullType: c_int,
    polygonOffset: c_int,
    noMipMaps: c_int,
    noPicMip: c_int,
    fogPass: c_int,
    needsNormal: c_int,
    needsST1: c_int,
    needsST2: c_int,
    needsColor: c_int,
    numDeforms: c_int,
    deforms: [MAX_SHADER_DEFORMS]DeformStage,
    numUnfoggedPasses: c_int,
    stages: [MAX_SHADER_STAGES]?*Stage,
    optimalStageIteratorFunc: ?StageIterator,
    clampTime: f32,
    timeOffset: f32,
    numStates: c_int,
    currentShader: ?*Shader,
    parentShader: ?*Shader,
    currentState: c_int,
    expireTime: c_long,
    remappedShader: ?*Shader,
    shaderStates: [MAX_STATES_PER_SHADER]c_int,
    next: ?*Shader,
    /// a plant that r_plantSway moves
    isPlant: c_int,
    /// r_shine: how strongly it reflects, how blurred
    shine: [2]f32,
    /// its surfaces' vertexes on the graphics card (still.zig)
    stillFirst: c_int,
    stillVerts: c_int,
    stillCopy: [MAX_SHADER_STAGES]u8,
    /// asked for with a lightmap, but LIGHTMAP_NONE since: -1 if it is the same
    /// with any, else one more than that lightmap; otherwise 0
    askedLightmap: c_int,
    /// r_textureDetail leaves it alone (pictures.zig)
    noGrain: c_int,
};

// shaderSort_t
pub const SS = struct {
    pub const portal: f32 = 1;
    pub const environment: f32 = 2;
    pub const @"opaque": f32 = 3;
    pub const decal: f32 = 4;
    pub const see_through: f32 = 5;
    pub const banner: f32 = 6;
    pub const fog: f32 = 7;
    pub const underwater: f32 = 8;
    pub const blend0: f32 = 9;
    pub const blend1: f32 = 10;
    pub const stencil_shadow: f32 = 14;
    pub const nearest: f32 = 16;
};

// genFunc_t
const GF_SIN = 1;
const GF_SQUARE = 2;
const GF_TRIANGLE = 3;
const GF_SAWTOOTH = 4;
const GF_INVERSE_SAWTOOTH = 5;
const GF_NOISE = 6;

// deform_t
const DEFORM_WAVE = 1;
const DEFORM_NORMALS = 2;
const DEFORM_BULGE = 3;
const DEFORM_MOVE = 4;
const DEFORM_PROJECTION_SHADOW = 5;
const DEFORM_AUTOSPRITE = 6;
const DEFORM_AUTOSPRITE2 = 7;
const DEFORM_TEXT0 = 8;

// alphaGen_t
const AGEN_IDENTITY = 0;
const AGEN_SKIP = 1;
const AGEN_ENTITY = 2;
const AGEN_ONE_MINUS_ENTITY = 3;
const AGEN_VERTEX = 4;
const AGEN_ONE_MINUS_VERTEX = 5;
const AGEN_LIGHTING_SPECULAR = 6;
const AGEN_WAVEFORM = 7;
const AGEN_PORTAL = 8;
const AGEN_CONST = 9;

// colorGen_t
const CGEN_BAD = 0;
const CGEN_IDENTITY_LIGHTING = 1;
const CGEN_IDENTITY = 2;
const CGEN_ENTITY = 3;
const CGEN_ONE_MINUS_ENTITY = 4;
const CGEN_EXACT_VERTEX = 5;
const CGEN_VERTEX = 6;
const CGEN_ONE_MINUS_VERTEX = 7;
const CGEN_WAVEFORM = 8;
const CGEN_LIGHTING_DIFFUSE = 9;
const CGEN_CONST = 11;

// texCoordGen_t
const TCGEN_BAD = 0;
const TCGEN_LIGHTMAP = 2;
const TCGEN_TEXTURE = 3;
const TCGEN_ENVIRONMENT_MAPPED = 4;
const TCGEN_VECTOR = 6;

// acff_t
const ACFF_NONE = 0;
const ACFF_MODULATE_RGB = 1;
const ACFF_MODULATE_RGBA = 2;
const ACFF_MODULATE_ALPHA = 3;

// texMod_t
const TMOD_TRANSFORM = 1;
const TMOD_TURBULENT = 2;
const TMOD_SCROLL = 3;
const TMOD_SCALE = 4;
const TMOD_STRETCH = 5;
const TMOD_ROTATE = 6;
const TMOD_ENTITY_TRANSLATE = 7;

// cullType_t, fogPass_t
const CT_BACK_SIDED = 1;
const CT_TWO_SIDED = 2;
const FP_EQUAL = 1;
const FP_LE = 2;

pub const LIGHTMAP_2D = -4;
pub const LIGHTMAP_BY_VERTEX = -3;
pub const LIGHTMAP_WHITEIMAGE = -2;
pub const LIGHTMAP_NONE = -1;

// GL state bits
const GLS_SRCBLEND_ZERO: c_uint = 0x1;
const GLS_SRCBLEND_ONE: c_uint = 0x2;
const GLS_SRCBLEND_DST_COLOR: c_uint = 0x3;
const GLS_SRCBLEND_ONE_MINUS_DST_COLOR: c_uint = 0x4;
const GLS_SRCBLEND_SRC_ALPHA: c_uint = 0x5;
const GLS_SRCBLEND_ONE_MINUS_SRC_ALPHA: c_uint = 0x6;
const GLS_SRCBLEND_DST_ALPHA: c_uint = 0x7;
const GLS_SRCBLEND_ONE_MINUS_DST_ALPHA: c_uint = 0x8;
const GLS_SRCBLEND_ALPHA_SATURATE: c_uint = 0x9;
const GLS_SRCBLEND_BITS: c_uint = 0xf;
const GLS_DSTBLEND_ZERO: c_uint = 0x10;
const GLS_DSTBLEND_ONE: c_uint = 0x20;
const GLS_DSTBLEND_SRC_COLOR: c_uint = 0x30;
const GLS_DSTBLEND_ONE_MINUS_SRC_COLOR: c_uint = 0x40;
const GLS_DSTBLEND_SRC_ALPHA: c_uint = 0x50;
const GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA: c_uint = 0x60;
const GLS_DSTBLEND_DST_ALPHA: c_uint = 0x70;
const GLS_DSTBLEND_ONE_MINUS_DST_ALPHA: c_uint = 0x80;
const GLS_DSTBLEND_BITS: c_uint = 0xf0;
const GLS_DEPTHMASK_TRUE: c_uint = 0x100;
const GLS_DEPTHTEST_DISABLE: c_uint = 0x10000;
const GLS_DEPTHFUNC_EQUAL: c_uint = 0x20000;
const GLS_ATEST_BITS: c_uint = 0x70000000;
const GLS_ATEST_GT_0: c_uint = 0x10000000;
const GLS_ATEST_LT_80: c_uint = 0x20000000;
const GLS_ATEST_GE_80: c_uint = 0x40000000;
const GLS_DEFAULT = GLS_DEPTHMASK_TRUE;

const GL_ADD = 0x0104;
const GL_MODULATE = 0x2100;
const GL_DECAL = 0x2101;

const CONTENTS_FOG = 64;

const PRINT_ALL = 0;
const PRINT_DEVELOPER = 1;
const PRINT_WARNING = 2;

// ---- the rest of the renderer, and the tokenizer ----------------------------

const Settings = struct {
    ignoreFastPath: bool = false,
    detailTextures: bool = false,
    /// r_vertexLight but for the menu, or hardware that needs it
    vertexLight: bool = false,
    smp: bool = false,
    printShaders: bool = false,
    voodoo: bool = false,
    textureEnvAdd: bool = false,
    multitexture: bool = false,
    numLightmaps: c_int = 0,
};

comptime {
    std.debug.assert(@sizeOf(Shader) == @sizeOf(c.shader_t));
    std.debug.assert(@TypeOf(c.tr.shaders) == [MAX_SHADERS][*c]c.shader_t);
    std.debug.assert(@TypeOf(c.tr.sortedShaders) == [MAX_SHADERS][*c]c.shader_t);
}

const Table = [MAX_SHADERS]?*Shader;

/// In the order they were made, which is their handles'
fn allShaders() *Table {
    return @ptrCast(&c.tr.shaders);
}

/// In the order they are drawn
fn sortedShaders() *Table {
    return @ptrCast(&c.tr.sortedShaders);
}

fn defaultShader() *Shader {
    return @ptrCast(c.tr.defaultShader);
}

/// null for one the map doesn't have
fn lightmapImage(n: c_int) ?*Image {
    return if (0 <= n and n < @min(c.tr.numLightmaps, c.MAX_LIGHTMAPS)) c.tr.lightmaps[cast(usize, n)] else null;
}

/// What a cinematic is drawn into
fn scratchImage(n: c_int) ?*Image {
    return if (0 <= n and n < c.tr.scratchImage.len) c.tr.scratchImage[cast(usize, n)] else null;
}

/// One side of a skybox: <box>_<suffix>.tga
fn skyImage(box: [*:0]const u8, suffix: [*:0]const u8, wrap: c_int) ?*Image {
    var path: [MAX_QPATH]u8 = undefined;
    c.Com_sprintf(&path, path.len, "%s_%s.tga", box, suffix);
    const image: ?*Image = c.R_FindImageFile(&path, c.qtrue, c.qtrue, wrap);
    return image orelse c.tr.defaultImage;
}

/// q3map_sun and q3map_sunExt: the light's color and intensity, and its direction in degrees
fn setSun(color: [3]f32, intensity: f32, degrees1: f32, degrees2: f32) void {
    const tr = &c.tr;
    tr.sunLight = color;
    _ = c.VectorNormalize(&tr.sunLight);
    for (&tr.sunLight) |*x| x.* *= intensity;

    // (as the C: the angles are floats, what is made of them is double)
    const a: f32 = @floatCast(@as(f64, degrees1 / 180) * std.math.pi);
    const b: f32 = @floatCast(@as(f64, degrees2 / 180) * std.math.pi);
    tr.sunDirection = .{
        @floatCast(cos(a) * cos(b)),
        @floatCast(sin(a) * cos(b)),
        @floatCast(sin(b)),
    };
}

/// A shader has taken a place in the sorted table, and those from there on
/// have moved up by one: also for the surfaces that wait to be drawn, or they
/// would have the wrong shaders for a frame.
/// (https://zerowing.idsoftware.com/bugzilla/show_bug.cgi?id=493)
fn fixCommands(place: usize) void {
    var p: [*]const u8 = &c.backEndData[cast(usize, c.tr.smpFrame)].*.commands.cmds;
    while (true) p += switch (std.mem.readInt(c_int, p[0..@sizeOf(c_int)], .native)) {
        c.RC_SET_COLOR => @sizeOf(c.setColorCommand_t),
        c.RC_STRETCH_PIC => @sizeOf(c.stretchPicCommand_t),
        c.RC_DRAW_SURFS => size: {
            const cmd: *align(1) const c.drawSurfsCommand_t = @ptrCast(p);
            const shift = c.QSORT_SHADERNUM_SHIFT;
            for (0..cast(usize, @max(cmd.numDrawSurfs, 0))) |i| {
                const sort = &cmd.drawSurfs[i].sort;
                const at = (sort.* >> shift) & (MAX_SHADERS - 1);
                if (place <= at) sort.* = ((at + 1) << shift) | (sort.* & ((1 << shift) - 1));
            }
            break :size @sizeOf(c.drawSurfsCommand_t);
        },
        c.RC_DRAW_BUFFER => @sizeOf(c.drawBufferCommand_t),
        c.RC_SWAP_BUFFERS => @sizeOf(c.swapBuffersCommand_t),
        // (the C stopped at these two)
        c.RC_SCREENSHOT => @sizeOf(c.screenshotCommand_t),
        c.RC_VIDEOFRAME => @sizeOf(c.videoFrameCommand_t),
        c.RC_ARC => @sizeOf(c.arcCommand_t),
        c.RC_GLOW => @sizeOf(c.glowCommand_t),
        c.RC_ARROW => @sizeOf(c.arrowCommand_t),
        else => return, // RC_END_OF_LIST
    };
}

extern fn R_InitSkyTexCoords(height: f32) void;
extern fn R_SyncRenderThread() void;
extern fn RB_StageIteratorGeneric() callconv(.c) void;
extern fn RB_StageIteratorSky() callconv(.c) void;
extern fn RB_StageIteratorVertexLitTexture() callconv(.c) void;
extern fn RB_StageIteratorLightmappedMultitexture() callconv(.c) void;

extern fn COM_ParseExt(data_p: *?[*:0]u8, allowLineBreaks: c_int) [*:0]u8;
extern fn SkipBracedSection(program: *?[*:0]u8) void;
extern fn SkipRestOfLine(data: *?[*:0]u8) void;
extern fn COM_Compress(data_p: [*:0]u8) c_int;
extern fn atof(s: [*:0]const u8) f64;
extern fn cos(x: f64) f64;
extern fn sin(x: f64) f64;

// ---- state ------------------------------------------------------------------

// The shader is parsed into these, then copied onto the hunk.  Like
// tr_shader.c's, they are cleared only in part between shaders: the texMods
// of a tcMod that names no known one keep what an earlier shader left.
var shader: Shader = std.mem.zeroes(Shader);
var stages: [MAX_SHADER_STAGES]Stage = std.mem.zeroes([MAX_SHADER_STAGES]Stage);
var tex_mods: [MAX_SHADER_STAGES][TR_MAX_TEXMODS]TexModInfo = std.mem.zeroes([MAX_SHADER_STAGES][TR_MAX_TEXMODS]TexModInfo);

var hash_table: [FILE_HASH_SIZE]?*Shader = @splat(null);

/// The text of all shader files, and for each hash of a shader name the
/// (null-terminated) list of where names with that hash start in it.
var shader_text: ?[*:0]u8 = null;
var text_hash: Names = @splat(null);

/// The same for the shader files that others of the same name hide: a map's
/// pk3 with a scripts/mc-util.shader of its own hides the game's, and with it
/// what only that one defines.
pub var hidden_hash: Names = @splat(null);

const Names = [MAX_SHADERTEXT_HASH]?[*]?[*:0]u8;

var settings: Settings = .{};

/// For the tests: clears the scratch shader, as at startup.
pub fn resetScratch() void {
    shader = std.mem.zeroes(Shader);
    stages = std.mem.zeroes([MAX_SHADER_STAGES]Stage);
    tex_mods = std.mem.zeroes([MAX_SHADER_STAGES][TR_MAX_TEXMODS]TexModInfo);
}

// ---- helpers ----------------------------------------------------------------

fn readSettings() void {
    const config = &c.glConfig;
    settings = .{
        .ignoreFastPath = c.r_ignoreFastPath.*.integer != 0,
        .detailTextures = c.r_detailTextures.*.integer != 0,
        .vertexLight = (c.r_vertexLight.*.integer != 0 and c.r_uiFullScreen.*.integer == 0) or config.hardwareType == c.GLHW_PERMEDIA2,
        .smp = c.r_smp.*.integer != 0,
        .printShaders = c.r_printShaders.*.integer != 0,
        .voodoo = config.driverType == c.GLDRV_VOODOO,
        .textureEnvAdd = config.textureEnvAddAvailable != 0,
        .multitexture = 1 < config.maxActiveTextures,
        .numLightmaps = c.tr.numLightmaps,
    };
}

fn format(buf: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0) catch {
        buf[buf.len - 1] = 0;
        return buf[0 .. buf.len - 1 :0];
    };
}

fn print(level: c_int, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    c.ri.Printf.?(level, "%s", format(&buf, fmt, args).ptr);
}

fn warn(comptime fmt: []const u8, args: anytype) void {
    print(PRINT_WARNING, fmt, args);
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [4096]u8 = undefined;
    c.ri.Error.?(c.ERR_DROP, "%s", format(&buf, fmt, args).ptr);
    unreachable; // Error doesn't return
}

fn name() []const u8 {
    return std.mem.sliceTo(&shader.name, 0);
}

/// The next token (COM_ParseExt): it lives in the tokenizer's buffer, until
/// the next one.
fn token(text: *?[*:0]u8, line_breaks: bool) [:0]const u8 {
    return std.mem.span(COM_ParseExt(text, @intFromBool(line_breaks)));
}

fn number(t: [*:0]const u8) f32 {
    return cast(f32, atof(t));
}

fn upper(ch: u8) u8 {
    return if ('a' <= ch and ch <= 'z') ch - ('a' - 'A') else ch;
}

/// Q_stricmpn(a, b, n) == 0.
fn eqlN(a: [*:0]const u8, b: [*:0]const u8, n: usize) bool {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const c1 = a[i];
        const c2 = b[i];
        if (c1 != c2 and upper(c1) != upper(c2)) return false;
        if (c1 == 0) return true;
    }
    return true;
}

/// Q_stricmp(a, b) == 0.
fn eql(a: [*:0]const u8, b: [*:0]const u8) bool {
    return eqlN(a, b, std.math.maxInt(usize));
}

/// COM_StripExtension, into MAX_QPATH (cut at 63 characters).
fn stripExtension(in: [*:0]const u8, out: *[MAX_QPATH:0]u8) void {
    var n: usize = 0;
    while (n < MAX_QPATH - 1 and in[n] != 0 and in[n] != '.') : (n += 1) out[n] = in[n];
    out[n] = 0;
}

/// Q_strncpyz into a shader's name.
fn setName(src: [*:0]const u8) void {
    var i: usize = 0;
    while (i < MAX_QPATH - 1 and src[i] != 0) : (i += 1) shader.name[i] = src[i];
    @memset(shader.name[i..], 0);
}

/// generateHashValue: as C computes it, with the platform's char.
fn hashValue(fname: [*:0]const u8, size: c_long) usize {
    var hash: c_long = 0;
    var i: usize = 0;
    while (fname[i] != 0) : (i += 1) {
        var ch = upperToLower(fname[i]);
        if (ch == '.') break;
        if (ch == '\\') ch = '/';
        const letter: c_char = @bitCast(ch);
        hash +%= @as(c_long, letter) *% cast(c_long, i + 119);
    }
    hash = hash ^ (hash >> 10) ^ (hash >> 20);
    hash &= size - 1;
    return cast(usize, hash);
}

/// A shader's name (always terminated).
fn cstr(n: *const [MAX_QPATH]u8) [*:0]const u8 {
    return @ptrCast(n);
}

fn upperToLower(ch: u8) u8 {
    return if ('A' <= ch and ch <= 'Z') ch + ('a' - 'A') else ch;
}

/// A float or double to a byte, as x86 converts it (cvttss2si / cvttsd2si,
/// then the low byte): what tr_shader.c's colors out of range came to there.
fn toByte(x: f64) u8 {
    if (!(-2147483649.0 < x and x < 2147483648.0)) return 0;
    const i: i32 = cast(i32, @trunc(x));
    return @truncate(@as(u32, @bitCast(i)));
}

fn alloc(comptime T: type, n: usize) [*]T {
    const size = @sizeOf(T) * n;
    if (std.math.maxInt(c_int) < size) fail("R_InitShaders: out of memory", .{});
    const p = c.ri.Hunk_Alloc.?(cast(c_int, size), c.h_low) orelse fail("R_InitShaders: out of memory", .{});
    return @ptrCast(@alignCast(p));
}

// ---- parsing ----------------------------------------------------------------

fn parseVector(text: *?[*:0]u8, v: []f32) bool {
    // FIXME: spaces are currently required after parens, should change parseext...
    var t = token(text, false);
    if (!std.mem.eql(u8, t, "(")) {
        warn("WARNING: missing parenthesis in shader '{s}'\n", .{name()});
        return false;
    }
    for (v) |*x| {
        t = token(text, false);
        if (t.len == 0) {
            warn("WARNING: missing vector element in shader '{s}'\n", .{name()});
            return false;
        }
        x.* = number(t);
    }
    t = token(text, false);
    if (!std.mem.eql(u8, t, ")")) {
        warn("WARNING: missing parenthesis in shader '{s}'\n", .{name()});
        return false;
    }
    return true;
}

fn nameToAFunc(funcname: [*:0]const u8) c_uint {
    if (eql(funcname, "GT0")) return GLS_ATEST_GT_0;
    if (eql(funcname, "LT128")) return GLS_ATEST_LT_80;
    if (eql(funcname, "GE128")) return GLS_ATEST_GE_80;
    warn("WARNING: invalid alphaFunc name '{s}' in shader '{s}'\n", .{ std.mem.span(funcname), name() });
    return 0;
}

fn nameToSrcBlendMode(n: [*:0]const u8) c_uint {
    const table = [_]struct { [:0]const u8, c_uint }{
        .{ "GL_ONE", GLS_SRCBLEND_ONE },
        .{ "GL_ZERO", GLS_SRCBLEND_ZERO },
        .{ "GL_DST_COLOR", GLS_SRCBLEND_DST_COLOR },
        .{ "GL_ONE_MINUS_DST_COLOR", GLS_SRCBLEND_ONE_MINUS_DST_COLOR },
        .{ "GL_SRC_ALPHA", GLS_SRCBLEND_SRC_ALPHA },
        .{ "GL_ONE_MINUS_SRC_ALPHA", GLS_SRCBLEND_ONE_MINUS_SRC_ALPHA },
        .{ "GL_DST_ALPHA", GLS_SRCBLEND_DST_ALPHA },
        .{ "GL_ONE_MINUS_DST_ALPHA", GLS_SRCBLEND_ONE_MINUS_DST_ALPHA },
        .{ "GL_SRC_ALPHA_SATURATE", GLS_SRCBLEND_ALPHA_SATURATE },
    };
    for (table) |e| if (eql(n, e[0])) return e[1];
    warn("WARNING: unknown blend mode '{s}' in shader '{s}', substituting GL_ONE\n", .{ std.mem.span(n), name() });
    return GLS_SRCBLEND_ONE;
}

fn nameToDstBlendMode(n: [*:0]const u8) c_uint {
    const table = [_]struct { [:0]const u8, c_uint }{
        .{ "GL_ONE", GLS_DSTBLEND_ONE },
        .{ "GL_ZERO", GLS_DSTBLEND_ZERO },
        .{ "GL_SRC_ALPHA", GLS_DSTBLEND_SRC_ALPHA },
        .{ "GL_ONE_MINUS_SRC_ALPHA", GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA },
        .{ "GL_DST_ALPHA", GLS_DSTBLEND_DST_ALPHA },
        .{ "GL_ONE_MINUS_DST_ALPHA", GLS_DSTBLEND_ONE_MINUS_DST_ALPHA },
        .{ "GL_SRC_COLOR", GLS_DSTBLEND_SRC_COLOR },
        .{ "GL_ONE_MINUS_SRC_COLOR", GLS_DSTBLEND_ONE_MINUS_SRC_COLOR },
    };
    for (table) |e| if (eql(n, e[0])) return e[1];
    warn("WARNING: unknown blend mode '{s}' in shader '{s}', substituting GL_ONE\n", .{ std.mem.span(n), name() });
    return GLS_DSTBLEND_ONE;
}

fn nameToGenFunc(funcname: [*:0]const u8) c_int {
    if (eql(funcname, "sin")) return GF_SIN;
    if (eql(funcname, "square")) return GF_SQUARE;
    if (eql(funcname, "triangle")) return GF_TRIANGLE;
    if (eql(funcname, "sawtooth")) return GF_SAWTOOTH;
    if (eql(funcname, "inversesawtooth")) return GF_INVERSE_SAWTOOTH;
    if (eql(funcname, "noise")) return GF_NOISE;
    warn("WARNING: invalid genfunc name '{s}' in shader '{s}'\n", .{ std.mem.span(funcname), name() });
    return GF_SIN;
}

fn parseWaveForm(text: *?[*:0]u8, wave: *WaveForm) void {
    var t = token(text, false);
    if (t.len == 0) return warn("WARNING: missing waveform parm in shader '{s}'\n", .{name()});
    wave.func = nameToGenFunc(t);

    // BASE, AMP, PHASE, FREQ
    const fields = [_]*f32{ &wave.base, &wave.amplitude, &wave.phase, &wave.frequency };
    for (fields) |f| {
        t = token(text, false);
        if (t.len == 0) return warn("WARNING: missing waveform parm in shader '{s}'\n", .{name()});
        f.* = number(t);
    }
}

/// Reads the next words into fields, in order, until one is missing: then
/// warns with message and returns false.
fn parseNumbers(text: *?[*:0]u8, fields: []const *f32, comptime message: []const u8) bool {
    for (fields) |f| {
        const t = token(text, false);
        if (t.len == 0) {
            warn(message, .{name()});
            return false;
        }
        f.* = number(t);
    }
    return true;
}

fn parseTexMod(buffer: [*:0]u8, stage: *Stage) void {
    var text: ?[*:0]u8 = buffer;
    const bundle = &stage.bundle[0];

    if (bundle.numTexMods == TR_MAX_TEXMODS) {
        fail("ERROR: too many tcMod stages in shader '{s}'\n", .{name()});
    }

    const tmi = &bundle.texMods.?[cast(usize, bundle.numTexMods)];
    bundle.numTexMods += 1;

    var t = token(&text, false);

    if (eql(t, "turb")) {
        t = token(&text, false);
        if (t.len == 0) return warn("WARNING: missing tcMod turb parms in shader '{s}'\n", .{name()});
        tmi.wave.base = number(t);
        if (!parseNumbers(&text, &.{ &tmi.wave.amplitude, &tmi.wave.phase, &tmi.wave.frequency }, "WARNING: missing tcMod turb in shader '{s}'\n")) return;
        tmi.type = TMOD_TURBULENT;
    } else if (eql(t, "scale")) {
        if (!parseNumbers(&text, &.{ &tmi.scale[0], &tmi.scale[1] }, "WARNING: missing scale parms in shader '{s}'\n")) return;
        tmi.type = TMOD_SCALE;
    } else if (eql(t, "scroll")) {
        if (!parseNumbers(&text, &.{ &tmi.scroll[0], &tmi.scroll[1] }, "WARNING: missing scale scroll parms in shader '{s}'\n")) return;
        tmi.type = TMOD_SCROLL;
    } else if (eql(t, "stretch")) {
        t = token(&text, false);
        if (t.len == 0) return warn("WARNING: missing stretch parms in shader '{s}'\n", .{name()});
        tmi.wave.func = nameToGenFunc(t);
        if (!parseNumbers(&text, &.{ &tmi.wave.base, &tmi.wave.amplitude, &tmi.wave.phase, &tmi.wave.frequency }, "WARNING: missing stretch parms in shader '{s}'\n")) return;
        tmi.type = TMOD_STRETCH;
    } else if (eql(t, "transform")) {
        if (!parseNumbers(&text, &.{ &tmi.matrix[0][0], &tmi.matrix[0][1], &tmi.matrix[1][0], &tmi.matrix[1][1], &tmi.translate[0], &tmi.translate[1] }, "WARNING: missing transform parms in shader '{s}'\n")) return;
        tmi.type = TMOD_TRANSFORM;
    } else if (eql(t, "rotate")) {
        if (!parseNumbers(&text, &.{&tmi.rotateSpeed}, "WARNING: missing tcMod rotate parms in shader '{s}'\n")) return;
        tmi.type = TMOD_ROTATE;
    } else if (eql(t, "entityTranslate")) {
        tmi.type = TMOD_ENTITY_TRANSLATE;
    } else {
        warn("WARNING: unknown tcMod '{s}' in shader '{s}'\n", .{ t, name() });
    }
}

fn findImage(t: [*:0]const u8, clamp: bool) ?*Image {
    return c.R_FindImageFile(t, @intFromBool(shader.noMipMaps == 0), @intFromBool(shader.noPicMip == 0), if (clamp) c.GL_CLAMP else c.GL_REPEAT);
}

fn parseStage(stage: *Stage, text: *?[*:0]u8) bool {
    var depth_mask_bits: c_uint = GLS_DEPTHMASK_TRUE;
    var blend_src_bits: c_uint = 0;
    var blend_dst_bits: c_uint = 0;
    var atest_bits: c_uint = 0;
    var depth_func_bits: c_uint = 0;
    var depth_mask_explicit = false;
    const bundle = &stage.bundle[0];

    stage.active = 1;

    while (true) {
        var t = token(text, true);
        if (t.len == 0) {
            warn("WARNING: no matching '}}' found\n", .{});
            return false;
        }

        if (t[0] == '}') {
            break;
        } else if (eql(t, "map")) {
            // map <name>
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing parameter for 'map' keyword in shader '{s}'\n", .{name()});
                return false;
            }
            if (eql(t, "$whiteimage")) {
                bundle.image[0] = c.tr.whiteImage;
                continue;
            } else if (eql(t, "$lightmap")) {
                bundle.isLightmap = 1;
                bundle.image[0] = if (shader.lightmapIndex < 0) c.tr.whiteImage else lightmapImage(shader.lightmapIndex);
                continue;
            } else {
                bundle.image[0] = findImage(t, false);
                if (bundle.image[0] == null) {
                    warn("WARNING: R_FindImageFile could not find '{s}' in shader '{s}'\n", .{ t, name() });
                    return false;
                }
            }
        } else if (eql(t, "clampmap")) {
            // clampmap <name>
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing parameter for 'clampmap' keyword in shader '{s}'\n", .{name()});
                return false;
            }
            bundle.image[0] = findImage(t, true);
            if (bundle.image[0] == null) {
                warn("WARNING: R_FindImageFile could not find '{s}' in shader '{s}'\n", .{ t, name() });
                return false;
            }
        } else if (eql(t, "animMap")) {
            // animMap <frequency> <image1> .... <imageN>
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing parameter for 'animMmap' keyword in shader '{s}'\n", .{name()});
                return false;
            }
            bundle.imageAnimationSpeed = number(t);

            // parse up to MAX_IMAGE_ANIMATIONS animations
            while (true) {
                t = token(text, false);
                if (t.len == 0) break;
                const num = bundle.numImageAnimations;
                if (num < MAX_IMAGE_ANIMATIONS) {
                    const i: usize = cast(usize, num);
                    bundle.image[i] = findImage(t, false);
                    if (bundle.image[i] == null) {
                        warn("WARNING: R_FindImageFile could not find '{s}' in shader '{s}'\n", .{ t, name() });
                        return false;
                    }
                    bundle.numImageAnimations += 1;
                }
            }
        } else if (eql(t, "videoMap")) {
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing parameter for 'videoMmap' keyword in shader '{s}'\n", .{name()});
                return false;
            }
            bundle.videoMapHandle = c.ri.CIN_PlayCinematic.?(t, 0, 0, 256, 256, c.CIN_loop | c.CIN_silent | c.CIN_shader);
            if (bundle.videoMapHandle != -1) {
                bundle.isVideoMap = 1;
                bundle.image[0] = scratchImage(bundle.videoMapHandle);
            }
        } else if (eql(t, "alphaFunc")) {
            // alphafunc <func>
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing parameter for 'alphaFunc' keyword in shader '{s}'\n", .{name()});
                return false;
            }
            atest_bits = nameToAFunc(t);
        } else if (eql(t, "depthfunc")) {
            // depthFunc <func>
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing parameter for 'depthfunc' keyword in shader '{s}'\n", .{name()});
                return false;
            }
            if (eql(t, "lequal")) {
                depth_func_bits = 0;
            } else if (eql(t, "equal")) {
                depth_func_bits = GLS_DEPTHFUNC_EQUAL;
            } else {
                warn("WARNING: unknown depthfunc '{s}' in shader '{s}'\n", .{ t, name() });
                continue;
            }
        } else if (eql(t, "detail")) {
            stage.isDetail = 1;
        } else if (eql(t, "blendfunc")) {
            // blendfunc <srcFactor> <dstFactor>
            // or blendfunc <add|filter|blend>
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing parm for blendFunc in shader '{s}'\n", .{name()});
                continue;
            }
            // check for "simple" blends first
            if (eql(t, "add")) {
                blend_src_bits = GLS_SRCBLEND_ONE;
                blend_dst_bits = GLS_DSTBLEND_ONE;
            } else if (eql(t, "filter")) {
                blend_src_bits = GLS_SRCBLEND_DST_COLOR;
                blend_dst_bits = GLS_DSTBLEND_ZERO;
            } else if (eql(t, "blend")) {
                blend_src_bits = GLS_SRCBLEND_SRC_ALPHA;
                blend_dst_bits = GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
            } else {
                // complex double blends
                blend_src_bits = nameToSrcBlendMode(t);
                t = token(text, false);
                if (t.len == 0) {
                    warn("WARNING: missing parm for blendFunc in shader '{s}'\n", .{name()});
                    continue;
                }
                blend_dst_bits = nameToDstBlendMode(t);
            }
            // clear depth mask for blended surfaces
            if (!depth_mask_explicit) depth_mask_bits = 0;
        } else if (eql(t, "rgbGen")) {
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing parameters for rgbGen in shader '{s}'\n", .{name()});
                continue;
            }
            if (eql(t, "wave")) {
                parseWaveForm(text, &stage.rgbWave);
                stage.rgbGen = CGEN_WAVEFORM;
            } else if (eql(t, "const")) {
                // (tr_shader.c left what parseVector did not read
                // uninitialized)
                var color: [3]f32 = @splat(0);
                _ = parseVector(text, &color);
                for (0..3) |i| stage.constantColor[i] = toByte(@as(f32, 255) * color[i]);
                stage.rgbGen = CGEN_CONST;
            } else if (eql(t, "identity")) {
                stage.rgbGen = CGEN_IDENTITY;
            } else if (eql(t, "identityLighting")) {
                stage.rgbGen = CGEN_IDENTITY_LIGHTING;
            } else if (eql(t, "entity")) {
                stage.rgbGen = CGEN_ENTITY;
            } else if (eql(t, "oneMinusEntity")) {
                stage.rgbGen = CGEN_ONE_MINUS_ENTITY;
            } else if (eql(t, "vertex")) {
                stage.rgbGen = CGEN_VERTEX;
                if (stage.alphaGen == 0) stage.alphaGen = AGEN_VERTEX;
            } else if (eql(t, "exactVertex")) {
                stage.rgbGen = CGEN_EXACT_VERTEX;
            } else if (eql(t, "lightingDiffuse")) {
                stage.rgbGen = CGEN_LIGHTING_DIFFUSE;
            } else if (eql(t, "oneMinusVertex")) {
                stage.rgbGen = CGEN_ONE_MINUS_VERTEX;
            } else {
                warn("WARNING: unknown rgbGen parameter '{s}' in shader '{s}'\n", .{ t, name() });
                continue;
            }
        } else if (eql(t, "alphaGen")) {
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing parameters for alphaGen in shader '{s}'\n", .{name()});
                continue;
            }
            if (eql(t, "wave")) {
                parseWaveForm(text, &stage.alphaWave);
                stage.alphaGen = AGEN_WAVEFORM;
            } else if (eql(t, "const")) {
                t = token(text, false);
                stage.constantColor[3] = toByte(255 * atof(t));
                stage.alphaGen = AGEN_CONST;
            } else if (eql(t, "identity")) {
                stage.alphaGen = AGEN_IDENTITY;
            } else if (eql(t, "entity")) {
                stage.alphaGen = AGEN_ENTITY;
            } else if (eql(t, "oneMinusEntity")) {
                stage.alphaGen = AGEN_ONE_MINUS_ENTITY;
            } else if (eql(t, "vertex")) {
                stage.alphaGen = AGEN_VERTEX;
            } else if (eql(t, "lightingSpecular")) {
                stage.alphaGen = AGEN_LIGHTING_SPECULAR;
            } else if (eql(t, "oneMinusVertex")) {
                stage.alphaGen = AGEN_ONE_MINUS_VERTEX;
            } else if (eql(t, "portal")) {
                stage.alphaGen = AGEN_PORTAL;
                t = token(text, false);
                if (t.len == 0) {
                    shader.portalRange = 256;
                    warn("WARNING: missing range parameter for alphaGen portal in shader '{s}', defaulting to 256\n", .{name()});
                } else {
                    shader.portalRange = number(t);
                }
            } else {
                warn("WARNING: unknown alphaGen parameter '{s}' in shader '{s}'\n", .{ t, name() });
                continue;
            }
        } else if (eql(t, "texgen") or eql(t, "tcGen")) {
            // tcGen <function>
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing texgen parm in shader '{s}'\n", .{name()});
                continue;
            }
            if (eql(t, "environment")) {
                bundle.tcGen = TCGEN_ENVIRONMENT_MAPPED;
            } else if (eql(t, "lightmap")) {
                bundle.tcGen = TCGEN_LIGHTMAP;
            } else if (eql(t, "texture") or eql(t, "base")) {
                bundle.tcGen = TCGEN_TEXTURE;
            } else if (eql(t, "vector")) {
                _ = parseVector(text, &bundle.tcGenVectors[0]);
                _ = parseVector(text, &bundle.tcGenVectors[1]);
                bundle.tcGen = TCGEN_VECTOR;
            } else {
                warn("WARNING: unknown texgen parm in shader '{s}'\n", .{name()});
            }
        } else if (eql(t, "tcMod")) {
            // tcMod <type> <...>: the rest of the line, as words, parsed
            // again.  (Words that would not fit the buffer are dropped.)
            var buffer: [1024:0]u8 = @splat(0);
            var len: usize = 0;
            while (true) {
                t = token(text, false);
                if (t.len == 0) break;
                if (len + t.len + 1 <= buffer.len) {
                    @memcpy(buffer[len..][0..t.len], t);
                    buffer[len + t.len] = ' ';
                    len += t.len + 1;
                }
            }
            buffer[len] = 0;
            parseTexMod(&buffer, stage);
            continue;
        } else if (eql(t, "depthwrite")) {
            // depthmask
            depth_mask_bits = GLS_DEPTHMASK_TRUE;
            depth_mask_explicit = true;
            continue;
        } else {
            warn("WARNING: unknown parameter '{s}' in shader '{s}'\n", .{ t, name() });
            return false;
        }
    }

    // if cgen isn't explicitly specified, use either identity or identitylighting
    if (stage.rgbGen == CGEN_BAD) {
        if (blend_src_bits == 0 or blend_src_bits == GLS_SRCBLEND_ONE or blend_src_bits == GLS_SRCBLEND_SRC_ALPHA) {
            stage.rgbGen = CGEN_IDENTITY_LIGHTING;
        } else {
            stage.rgbGen = CGEN_IDENTITY;
        }
    }

    // implicitly assume that a GL_ONE GL_ZERO blend mask disables blending
    if (blend_src_bits == GLS_SRCBLEND_ONE and blend_dst_bits == GLS_DSTBLEND_ZERO) {
        blend_dst_bits = 0;
        blend_src_bits = 0;
        depth_mask_bits = GLS_DEPTHMASK_TRUE;
    }

    // decide which agens we can skip
    if (stage.alphaGen == AGEN_IDENTITY) { //@Barbatos bugfix - previously CGEN_IDENTITY
        if (stage.rgbGen == CGEN_IDENTITY or stage.rgbGen == CGEN_LIGHTING_DIFFUSE) {
            stage.alphaGen = AGEN_SKIP;
        }
    }

    // compute state bits
    stage.stateBits = depth_mask_bits | blend_src_bits | blend_dst_bits | atest_bits | depth_func_bits;
    return true;
}

// deformVertexes wave <spread> <waveform> <base> <amplitude> <phase> <frequency>
// deformVertexes normal <frequency> <amplitude>
// deformVertexes move <vector> <waveform> <base> <amplitude> <phase> <frequency>
// deformVertexes bulge <bulgeWidth> <bulgeHeight> <bulgeSpeed>
// deformVertexes projectionShadow
// deformVertexes autoSprite
// deformVertexes autoSprite2
// deformVertexes text[0-7]
fn parseDeform(text: *?[*:0]u8) void {
    var t = token(text, false);
    if (t.len == 0) return warn("WARNING: missing deform parm in shader '{s}'\n", .{name()});

    if (shader.numDeforms == MAX_SHADER_DEFORMS) return warn("WARNING: MAX_SHADER_DEFORMS in '{s}'\n", .{name()});

    const ds = &shader.deforms[cast(usize, shader.numDeforms)];
    shader.numDeforms += 1;

    if (eql(t, "projectionShadow")) {
        ds.deformation = DEFORM_PROJECTION_SHADOW;
        return;
    }
    if (eql(t, "autosprite")) {
        ds.deformation = DEFORM_AUTOSPRITE;
        return;
    }
    if (eql(t, "autosprite2")) {
        ds.deformation = DEFORM_AUTOSPRITE2;
        return;
    }
    if (eqlN(t, "text", 4)) {
        var n: c_int = @as(c_int, @as(c_char, @bitCast(t[4]))) - '0';
        if (n < 0 or 7 < n) n = 0;
        ds.deformation = DEFORM_TEXT0 + n;
        return;
    }
    if (eql(t, "bulge")) {
        if (!parseNumbers(text, &.{ &ds.bulgeWidth, &ds.bulgeHeight, &ds.bulgeSpeed }, "WARNING: missing deformVertexes bulge parm in shader '{s}'\n")) return;
        ds.deformation = DEFORM_BULGE;
        return;
    }
    if (eql(t, "wave")) {
        t = token(text, false);
        if (t.len == 0) return warn("WARNING: missing deformVertexes parm in shader '{s}'\n", .{name()});
        if (atof(t) != 0) {
            ds.deformationSpread = cast(f32, 1.0 / atof(t));
        } else {
            ds.deformationSpread = 100.0;
            warn("WARNING: illegal div value of 0 in deformVertexes command for shader '{s}'\n", .{name()});
        }
        parseWaveForm(text, &ds.deformationWave);
        ds.deformation = DEFORM_WAVE;
        return;
    }
    if (eql(t, "normal")) {
        if (!parseNumbers(text, &.{ &ds.deformationWave.amplitude, &ds.deformationWave.frequency }, "WARNING: missing deformVertexes parm in shader '{s}'\n")) return;
        ds.deformation = DEFORM_NORMALS;
        return;
    }
    if (eql(t, "move")) {
        if (!parseNumbers(text, &.{ &ds.moveVector[0], &ds.moveVector[1], &ds.moveVector[2] }, "WARNING: missing deformVertexes parm in shader '{s}'\n")) return;
        parseWaveForm(text, &ds.deformationWave);
        ds.deformation = DEFORM_MOVE;
        return;
    }
    warn("WARNING: unknown deformVertexes subtype '{s}' found in shader '{s}'\n", .{ t, name() });
}

// skyParms <outerbox> <cloudheight> <innerbox>
fn parseSkyParms(text: *?[*:0]u8) void {
    const suffixes = [6][*:0]const u8{ "rt", "bk", "lf", "ft", "up", "dn" };

    // outerbox
    var t = token(text, false);
    if (t.len == 0) return warn("WARNING: 'skyParms' missing parameter in shader '{s}'\n", .{name()});
    if (!std.mem.eql(u8, t, "-")) {
        for (&shader.sky.outerbox, suffixes) |*box, suffix| {
            box.* = skyImage(t, suffix, c.GL_CLAMP);
        }
    }

    // cloudheight
    t = token(text, false);
    if (t.len == 0) return warn("WARNING: 'skyParms' missing parameter in shader '{s}'\n", .{name()});
    shader.sky.cloudHeight = number(t);
    if (shader.sky.cloudHeight == 0) shader.sky.cloudHeight = 512;
    R_InitSkyTexCoords(shader.sky.cloudHeight);

    // innerbox
    t = token(text, false);
    if (t.len == 0) return warn("WARNING: 'skyParms' missing parameter in shader '{s}'\n", .{name()});
    if (!std.mem.eql(u8, t, "-")) {
        for (&shader.sky.innerbox, suffixes) |*box, suffix| {
            box.* = skyImage(t, suffix, c.GL_REPEAT);
        }
    }

    shader.isSky = 1;
}

fn parseSort(text: *?[*:0]u8) void {
    const t = token(text, false);
    if (t.len == 0) return warn("WARNING: missing sort parameter in shader '{s}'\n", .{name()});

    const table = [_]struct { [:0]const u8, f32 }{
        .{ "portal", SS.portal },
        .{ "sky", SS.environment },
        .{ "opaque", SS.@"opaque" },
        .{ "decal", SS.decal },
        .{ "seeThrough", SS.see_through },
        .{ "banner", SS.banner },
        .{ "additive", SS.blend1 },
        .{ "nearest", SS.nearest },
        .{ "underwater", SS.underwater },
    };
    for (table) |e| {
        if (eql(t, e[0])) {
            shader.sort = e[1];
            return;
        }
    }
    shader.sort = number(t);
}

const InfoParm = struct { name: [:0]const u8, surface_flags: c_int, contents: c_int };

// this table is also present in q3map
const info_parms = [_]InfoParm{
    // server relevant contents
    .{ .name = "water", .surface_flags = 0, .contents = 32 },
    .{ .name = "slime", .surface_flags = 0, .contents = 16 }, // mildly damaging
    .{ .name = "lava", .surface_flags = 0, .contents = 8 }, // very damaging
    .{ .name = "playerclip", .surface_flags = 0, .contents = 0x10000 },
    .{ .name = "monsterclip", .surface_flags = 0, .contents = 0x20000 },
    .{ .name = "nodrop", .surface_flags = 0, .contents = @bitCast(@as(c_uint, 0x80000000)) }, // don't drop items or leave bodies (death fog, lava, etc)
    .{ .name = "nonsolid", .surface_flags = 0x4000, .contents = 0 }, // clears the solid flag

    // utility relevant attributes
    .{ .name = "origin", .surface_flags = 0, .contents = 0x1000000 }, // center of rotating brushes
    .{ .name = "trans", .surface_flags = 0, .contents = 0x20000000 }, // don't eat contained surfaces
    .{ .name = "detail", .surface_flags = 0, .contents = 0x8000000 }, // don't include in structural bsp
    .{ .name = "structural", .surface_flags = 0, .contents = 0x10000000 }, // force into structural bsp even if trnas
    .{ .name = "areaportal", .surface_flags = 0, .contents = 0x8000 }, // divides areas
    .{ .name = "clusterportal", .surface_flags = 0, .contents = 0x100000 }, // for bots
    .{ .name = "donotenter", .surface_flags = 0, .contents = 0x200000 }, // for bots

    .{ .name = "fog", .surface_flags = 0, .contents = CONTENTS_FOG }, // carves surfaces entering
    .{ .name = "sky", .surface_flags = 0x4, .contents = 0 }, // emit light from an environment map
    .{ .name = "lightfilter", .surface_flags = 0x8000, .contents = 0 }, // filter light going through it
    .{ .name = "alphashadow", .surface_flags = 0x10000, .contents = 0 }, // test light on a per-pixel basis
    .{ .name = "hint", .surface_flags = 0x100, .contents = 0 }, // use as a primary splitter

    // server attributes
    .{ .name = "slick", .surface_flags = 0x2, .contents = 0 },
    .{ .name = "noimpact", .surface_flags = 0x10, .contents = 0 }, // don't make impact explosions or marks
    .{ .name = "nomarks", .surface_flags = 0x20, .contents = 0 }, // don't make impact marks, but still explode
    .{ .name = "ladder", .surface_flags = 0x8, .contents = 0 },
    .{ .name = "nodamage", .surface_flags = 0x1, .contents = 0 },
    .{ .name = "metalsteps", .surface_flags = 0x1000, .contents = 0 },
    .{ .name = "flesh", .surface_flags = 0x40, .contents = 0 },
    .{ .name = "nosteps", .surface_flags = 0x2000, .contents = 0 },

    // drawsurf attributes
    .{ .name = "nodraw", .surface_flags = 0x80, .contents = 0 }, // don't generate a drawsurface (or a lightmap)
    .{ .name = "pointlight", .surface_flags = 0x800, .contents = 0 }, // sample lighting at vertexes
    .{ .name = "nolightmap", .surface_flags = 0x400, .contents = 0 }, // don't generate a lightmap
    .{ .name = "nodlight", .surface_flags = 0x20000, .contents = 0 }, // don't ever add dynamic lights
    .{ .name = "dust", .surface_flags = 0x40000, .contents = 0 }, // leave a dust trail when walking on this surface
};

// surfaceparm <name>
fn parseSurfaceParm(text: *?[*:0]u8) void {
    const t = token(text, false);
    for (info_parms) |p| {
        if (eql(t, p.name)) {
            shader.surfaceFlags |= p.surface_flags;
            shader.contentFlags |= p.contents;
            return;
        }
    }
}

fn skipRestOfLine(text: *?[*:0]u8) void {
    if (text.* != null) SkipRestOfLine(text);
}

/// The text is at the shader's own definition: parse it into the scratch
/// shader, which finishShader will optimize.
fn parseShader(text: *?[*:0]u8) bool {
    var s: usize = 0;

    var t = token(text, true);
    if (t.len == 0 or t[0] != '{') {
        warn("WARNING: expecting '{{', found '{s}' instead in shader '{s}'\n", .{ t, name() });
        return false;
    }

    while (true) {
        t = token(text, true);
        if (t.len == 0) {
            warn("WARNING: no concluding '}}' in shader {s}\n", .{name()});
            return false;
        }

        if (t[0] == '}') {
            // end of shader definition
            break;
        } else if (t[0] == '{') {
            // stage definition
            if (MAX_SHADER_STAGES <= s) {
                warn("WARNING: too many stages in shader {s}\n", .{name()});
                return false;
            }
            if (!parseStage(&stages[s], text)) return false;
            stages[s].active = 1;
            s += 1;
            continue;
        } else if (eqlN(t, "qer", 3)) {
            // skip stuff that only the QuakeEdRadient needs
            skipRestOfLine(text);
            continue;
        } else if (eql(t, "q3map_sun") or eql(t, "q3map_sunExt")) {
            // sun parms; the second has two more, for q3map only
            const more = eql(t, "q3map_sunExt");
            var color: [3]f32 = undefined;
            for (&color) |*x| x.* = number(token(text, false));
            const intensity = number(token(text, false));
            const a = number(token(text, false));
            const b = number(token(text, false));
            setSun(color, intensity, a, b);
            if (more) skipRestOfLine(text);
        } else if (eql(t, "deformVertexes")) {
            parseDeform(text);
            continue;
        } else if (eql(t, "tesssize")) {
            skipRestOfLine(text);
            continue;
        } else if (eql(t, "clampTime")) {
            t = token(text, false);
            if (t.len != 0) shader.clampTime = number(t);
        } else if (eqlN(t, "q3map", 5)) {
            // skip stuff that only the q3map needs
            skipRestOfLine(text);
            continue;
        } else if (eql(t, "surfaceParm")) {
            // skip stuff that only q3map or the server needs
            parseSurfaceParm(text);
            continue;
        } else if (eql(t, "nomipmaps")) {
            // no mip maps
            shader.noMipMaps = 1;
            shader.noPicMip = 1;
            continue;
        } else if (eql(t, "nopicmip")) {
            // no picmip adjustment
            shader.noPicMip = 1;
            continue;
        } else if (eql(t, "polygonOffset")) {
            shader.polygonOffset = 1;
            continue;
        } else if (eql(t, "entityMergable")) {
            // entityMergable, allowing sprite surfaces from multiple entities
            // to be merged into one batch.  This is a savings for smoke
            // puffs and blood, but can't be used for anything where the
            // shader calcs (not the surface function) reference the entity color or scroll
            shader.entityMergable = 1;
            continue;
        } else if (eql(t, "fogParms")) {
            if (!parseVector(text, &shader.fogParms.color)) return false;
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing parm for 'fogParms' keyword in shader '{s}'\n", .{name()});
                continue;
            }
            shader.fogParms.depthForOpaque = number(t);
            // skip any old gradient directions
            skipRestOfLine(text);
            continue;
        } else if (eql(t, "portal")) {
            shader.sort = SS.portal;
            continue;
        } else if (eql(t, "skyparms")) {
            // skyparms <cloudheight> <outerbox> <innerbox>
            parseSkyParms(text);
            continue;
        } else if (eql(t, "light")) {
            // light <value> determines flaring in q3map, not needed here
            _ = token(text, false);
            continue;
        } else if (eql(t, "cull")) {
            // cull <face>
            t = token(text, false);
            if (t.len == 0) {
                warn("WARNING: missing cull parms in shader '{s}'\n", .{name()});
                continue;
            }
            if (eql(t, "none") or eql(t, "twosided") or eql(t, "disable")) {
                shader.cullType = CT_TWO_SIDED;
            } else if (eql(t, "back") or eql(t, "backside") or eql(t, "backsided")) {
                shader.cullType = CT_BACK_SIDED;
            } else {
                warn("WARNING: invalid cull parm '{s}' in shader '{s}'\n", .{ t, name() });
            }
            continue;
        } else if (eql(t, "sort")) {
            parseSort(text);
            continue;
        } else {
            warn("WARNING: unknown general shader parameter '{s}' in '{s}'\n", .{ t, name() });
            return false;
        }
    }

    // ignore shaders that don't have any stages, unless it is a sky or fog
    if (s == 0 and shader.isSky == 0 and shader.contentFlags & CONTENTS_FOG == 0) return false;

    shader.explicitlyDefined = 1;
    return true;
}

// ---- optimization and fogging -----------------------------------------------

/// See if we can use one of the simple fastpath stage functions, otherwise
/// set to the generic stage function.
fn computeStageIteratorFunc() void {
    shader.optimalStageIteratorFunc = &RB_StageIteratorGeneric;

    // see if this should go into the sky path
    if (shader.isSky != 0) {
        shader.optimalStageIteratorFunc = &RB_StageIteratorSky;
        return;
    }

    if (settings.ignoreFastPath) return;

    const s0 = &stages[0];
    const simple = shader.numUnfoggedPasses == 1 and shader.polygonOffset == 0 and shader.numDeforms == 0;

    // see if this can go into the vertex lit fast path
    if (simple and s0.rgbGen == CGEN_LIGHTING_DIFFUSE and s0.alphaGen == AGEN_IDENTITY and
        s0.bundle[0].tcGen == TCGEN_TEXTURE and shader.multitextureEnv == 0)
    {
        shader.optimalStageIteratorFunc = &RB_StageIteratorVertexLitTexture;
        return;
    }

    // see if this can go into an optimized LM, multitextured path
    if (simple and s0.rgbGen == CGEN_IDENTITY and s0.alphaGen == AGEN_IDENTITY and
        s0.bundle[0].tcGen == TCGEN_TEXTURE and s0.bundle[1].tcGen == TCGEN_LIGHTMAP and shader.multitextureEnv != 0)
    {
        shader.optimalStageIteratorFunc = &RB_StageIteratorLightmappedMultitexture;
    }
}

const Collapse = struct { blend_a: c_uint, blend_b: c_uint, env: c_int, blend: c_uint };

const collapses = [_]Collapse{
    .{ .blend_a = 0, .blend_b = GLS_DSTBLEND_SRC_COLOR | GLS_SRCBLEND_ZERO, .env = GL_MODULATE, .blend = 0 },
    .{ .blend_a = 0, .blend_b = GLS_DSTBLEND_ZERO | GLS_SRCBLEND_DST_COLOR, .env = GL_MODULATE, .blend = 0 },
    .{ .blend_a = GLS_DSTBLEND_ZERO | GLS_SRCBLEND_DST_COLOR, .blend_b = GLS_DSTBLEND_ZERO | GLS_SRCBLEND_DST_COLOR, .env = GL_MODULATE, .blend = GLS_DSTBLEND_ZERO | GLS_SRCBLEND_DST_COLOR },
    .{ .blend_a = GLS_DSTBLEND_SRC_COLOR | GLS_SRCBLEND_ZERO, .blend_b = GLS_DSTBLEND_ZERO | GLS_SRCBLEND_DST_COLOR, .env = GL_MODULATE, .blend = GLS_DSTBLEND_ZERO | GLS_SRCBLEND_DST_COLOR },
    .{ .blend_a = GLS_DSTBLEND_ZERO | GLS_SRCBLEND_DST_COLOR, .blend_b = GLS_DSTBLEND_SRC_COLOR | GLS_SRCBLEND_ZERO, .env = GL_MODULATE, .blend = GLS_DSTBLEND_ZERO | GLS_SRCBLEND_DST_COLOR },
    .{ .blend_a = GLS_DSTBLEND_SRC_COLOR | GLS_SRCBLEND_ZERO, .blend_b = GLS_DSTBLEND_SRC_COLOR | GLS_SRCBLEND_ZERO, .env = GL_MODULATE, .blend = GLS_DSTBLEND_ZERO | GLS_SRCBLEND_DST_COLOR },
    .{ .blend_a = 0, .blend_b = GLS_DSTBLEND_ONE | GLS_SRCBLEND_ONE, .env = GL_ADD, .blend = 0 },
    .{ .blend_a = GLS_DSTBLEND_ONE | GLS_SRCBLEND_ONE, .blend_b = GLS_DSTBLEND_ONE | GLS_SRCBLEND_ONE, .env = GL_ADD, .blend = GLS_DSTBLEND_ONE | GLS_SRCBLEND_ONE },
};

fn sameWave(a: *const WaveForm, b: *const WaveForm) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

/// Attempt to combine two stages into a single multitexture stage.
/// FIXME: I think modulated add + modulated add collapses incorrectly
fn collapseMultitexture() bool {
    if (!settings.multitexture) return false;

    // make sure both stages are active
    if (stages[0].active == 0 or stages[1].active == 0) return false;

    // on voodoo2, don't combine different tmus
    if (settings.voodoo) {
        const a = stages[0].bundle[0].image[0] orelse return false;
        const b = stages[1].bundle[0].image[0] orelse return false;
        if (a.TMU == b.TMU) return false;
    }

    const blend_bits = GLS_DSTBLEND_BITS | GLS_SRCBLEND_BITS;
    var abits = stages[0].stateBits;
    var bbits = stages[1].stateBits;

    // make sure that both stages have identical state other than blend modes
    if (abits & ~(blend_bits | GLS_DEPTHMASK_TRUE) != bbits & ~(blend_bits | GLS_DEPTHMASK_TRUE)) return false;

    abits &= blend_bits;
    bbits &= blend_bits;

    // search for a valid multitexture blend function
    const way = for (collapses) |way| {
        if (abits == way.blend_a and bbits == way.blend_b) break way;
    } else return false;

    // GL_ADD is a separate extension
    if (way.env == GL_ADD and !settings.textureEnvAdd) return false;

    // make sure waveforms have identical parameters
    if (stages[0].rgbGen != stages[1].rgbGen or stages[0].alphaGen != stages[1].alphaGen) return false;

    // an add collapse can only have identity colors
    if (way.env == GL_ADD and stages[0].rgbGen != CGEN_IDENTITY) return false;

    if (stages[0].rgbGen == CGEN_WAVEFORM and !sameWave(&stages[0].rgbWave, &stages[1].rgbWave)) return false;

    //@Fenix - bugfix (previously was CGEN_WAVEFORM )
    if (stages[0].alphaGen == AGEN_WAVEFORM and !sameWave(&stages[0].alphaWave, &stages[1].alphaWave)) return false;

    // make sure that lightmaps are in bundle 1 for 3dfx
    if (stages[0].bundle[0].isLightmap != 0) {
        const tmp = stages[0].bundle[0];
        stages[0].bundle[0] = stages[1].bundle[0];
        stages[0].bundle[1] = tmp;
    } else {
        stages[0].bundle[1] = stages[1].bundle[0];
    }

    // set the new blend state bits
    shader.multitextureEnv = way.env;
    stages[0].stateBits &= ~blend_bits;
    stages[0].stateBits |= way.blend;

    // move down subsequent shaders
    std.mem.copyForwards(Stage, stages[1 .. MAX_SHADER_STAGES - 1], stages[2..]);
    stages[MAX_SHADER_STAGES - 1] = std.mem.zeroes(Stage);
    return true;
}

/// Positions the most recently created shader in tr.sortedShaders so that
/// the shader->sort key is sorted relative to the other shaders.
fn sortNewShader() void {
    const shaders = allShaders();
    const sorted = sortedShaders();
    const n: usize = cast(usize, c.tr.numShaders);
    const new = shaders[n - 1].?;
    const sort = new.sort;

    var i: isize = cast(isize, n) - 2;
    while (0 <= i) : (i -= 1) {
        const at: usize = cast(usize, i);
        if (sorted[at].?.sort <= sort) break;
        sorted[at + 1] = sorted[at];
        sorted[at + 1].?.sortedIndex += 1;
    }

    fixCommands(cast(usize, i + 1));

    new.sortedIndex = cast(c_int, i + 1);
    sorted[cast(usize, i + 1)] = new;
}

fn generatePermanentShader() *Shader {
    const count = &c.tr.numShaders;
    if (count.* == MAX_SHADERS) {
        warn("WARNING: GeneratePermanentShader - MAX_SHADERS hit\n", .{});
        return defaultShader();
    }

    const new = &alloc(Shader, 1)[0];
    new.* = shader;

    if (shader.sort <= SS.@"opaque") {
        new.fogPass = FP_EQUAL;
    } else if (shader.contentFlags & CONTENTS_FOG != 0) {
        new.fogPass = FP_LE;
    }

    const n: usize = cast(usize, count.*);
    allShaders()[n] = new;
    new.index = count.*;
    sortedShaders()[n] = new;
    new.sortedIndex = count.*;
    count.* += 1;

    for (0..cast(usize, @max(new.numUnfoggedPasses, 0))) |i| {
        if (MAX_SHADER_STAGES <= i or stages[i].active == 0) break;
        const stage = &alloc(Stage, 1)[0];
        stage.* = stages[i];
        new.stages[i] = stage;
        for (&stage.bundle) |*b| {
            const mods: usize = cast(usize, b.numTexMods);
            const copy = alloc(TexModInfo, mods);
            if (0 < mods) @memcpy(copy[0..mods], b.texMods.?[0..mods]);
            b.texMods = copy;
        }
    }

    sortNewShader();

    const hash = hashValue(cstr(&new.name), FILE_HASH_SIZE);
    new.next = hash_table[hash];
    hash_table[hash] = new;
    return new;
}

/// One like it that r_textureDetail leaves alone, for some of a map's surfaces;
/// itself if there is no room.  It isn't found by its name before the first, but
/// is there for R_RemapShader, which takes all of that name
export fn R_ShaderWithoutGrain(like: *Shader) *Shader {
    const count = &c.tr.numShaders;
    if (count.* == MAX_SHADERS) return like;
    const new = &alloc(Shader, 1)[0];
    new.* = like.*;
    new.noGrain = 1;
    like.next = new;

    const n: usize = cast(usize, count.*);
    allShaders()[n] = new;
    sortedShaders()[n] = new;
    new.index = count.*;
    new.sortedIndex = count.*;
    count.* += 1;
    sortNewShader();
    return new;
}

/// If vertex lighting is enabled, only render a single pass, trying to
/// guess which is the correct one to best approximate what it is supposed
/// to look like.
fn vertexLightingCollapse() void {
    // if we aren't opaque, just use the first pass
    if (shader.sort == SS.@"opaque") {
        // pick the best texture for the single pass
        var best: *Stage = &stages[0];
        var best_rank: c_int = -999999;

        for (&stages) |*stage| {
            if (stage.active == 0) break;
            var rank: c_int = 0;
            if (stage.bundle[0].isLightmap != 0) rank -= 100;
            if (stage.bundle[0].tcGen != TCGEN_TEXTURE) rank -= 5;
            if (stage.bundle[0].numTexMods != 0) rank -= 5;
            if (stage.rgbGen != CGEN_IDENTITY and stage.rgbGen != CGEN_IDENTITY_LIGHTING) rank -= 3;
            if (best_rank < rank) {
                best_rank = rank;
                best = stage;
            }
        }

        stages[0].bundle[0] = best.bundle[0];
        stages[0].stateBits &= ~(GLS_DSTBLEND_BITS | GLS_SRCBLEND_BITS);
        stages[0].stateBits |= GLS_DEPTHMASK_TRUE;
        stages[0].rgbGen = if (shader.lightmapIndex == LIGHTMAP_NONE) CGEN_LIGHTING_DIFFUSE else CGEN_EXACT_VERTEX;
        stages[0].alphaGen = AGEN_SKIP;
    } else {
        // don't use a lightmap (tesla coils)
        if (stages[0].bundle[0].isLightmap != 0) stages[0] = stages[1];

        // if we were in a cross-fade cgen, hack it to normal
        if (stages[0].rgbGen == CGEN_ONE_MINUS_ENTITY or stages[1].rgbGen == CGEN_ONE_MINUS_ENTITY) {
            stages[0].rgbGen = CGEN_IDENTITY_LIGHTING;
        }
        const w0 = stages[0].rgbGen == CGEN_WAVEFORM;
        const w1 = stages[1].rgbGen == CGEN_WAVEFORM;
        if (w0 and stages[0].rgbWave.func == GF_SAWTOOTH and w1 and stages[1].rgbWave.func == GF_INVERSE_SAWTOOTH) {
            stages[0].rgbGen = CGEN_IDENTITY_LIGHTING;
        }
        if (w0 and stages[0].rgbWave.func == GF_INVERSE_SAWTOOTH and w1 and stages[1].rgbWave.func == GF_SAWTOOTH) {
            stages[0].rgbGen = CGEN_IDENTITY_LIGHTING;
        }
    }

    for (stages[1..]) |*stage| {
        if (stage.active == 0) break;
        stage.* = std.mem.zeroes(Stage);
    }
}

fn showsLightmap() bool {
    for (&stages) |*stage| {
        if (stage.active == 0) break;
        for (&stage.bundle) |*bundle| if (bundle.isLightmap != 0) return true;
    }
    return false;
}

/// Returns a freshly allocated shader with all the needed info from the
/// scratch shader.
fn finishShader() *Shader {
    readSettings();
    var has_lightmap_stage = false;

    // set sky stuff appropriate
    if (shader.isSky != 0) shader.sort = SS.environment;

    // set polygon offset
    if (shader.polygonOffset != 0 and shader.sort == 0) shader.sort = SS.decal;

    // set appropriate stage information
    var stage: usize = 0;
    while (stage < MAX_SHADER_STAGES) : (stage += 1) {
        const p = &stages[stage];
        if (p.active == 0) break;

        // check for a missing texture
        if (p.bundle[0].image[0] == null) {
            warn("Shader {s} has a stage with no image\n", .{name()});
            p.active = 0;
            continue;
        }

        // ditch this stage if it's detail and detail textures are disabled
        // (as tr_shader.c does: the stage moved down is passed over, and
        // the one after it cleared)
        if (p.isDetail != 0 and !settings.detailTextures) {
            if (stage < MAX_SHADER_STAGES - 1) {
                std.mem.copyForwards(Stage, stages[stage .. MAX_SHADER_STAGES - 1], stages[stage + 1 ..]);
                stages[stage + 1] = std.mem.zeroes(Stage);
            }
            continue;
        }

        // default texture coordinate generation
        if (p.bundle[0].isLightmap != 0) {
            if (p.bundle[0].tcGen == TCGEN_BAD) p.bundle[0].tcGen = TCGEN_LIGHTMAP;
            has_lightmap_stage = true;
        } else {
            if (p.bundle[0].tcGen == TCGEN_BAD) p.bundle[0].tcGen = TCGEN_TEXTURE;
        }

        // determine sort order and fog color adjustment
        const blend_bits = GLS_SRCBLEND_BITS | GLS_DSTBLEND_BITS;
        if (p.stateBits & blend_bits != 0 and stages[0].stateBits & blend_bits != 0) {
            const src = p.stateBits & GLS_SRCBLEND_BITS;
            const dst = p.stateBits & GLS_DSTBLEND_BITS;

            // fog color adjustment only works for blend modes that have a contribution
            // that aproaches 0 as the modulate values aproach 0 --
            // GL_ONE, GL_ONE
            // GL_ZERO, GL_ONE_MINUS_SRC_COLOR
            // GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA

            if ((src == GLS_SRCBLEND_ONE and dst == GLS_DSTBLEND_ONE) or
                (src == GLS_SRCBLEND_ZERO and dst == GLS_DSTBLEND_ONE_MINUS_SRC_COLOR))
            {
                // modulate, additive
                p.adjustColorsForFog = ACFF_MODULATE_RGB;
            } else if (src == GLS_SRCBLEND_SRC_ALPHA and dst == GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA) {
                // strict blend
                p.adjustColorsForFog = ACFF_MODULATE_ALPHA;
            } else if (src == GLS_SRCBLEND_ONE and dst == GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA) {
                // premultiplied alpha
                p.adjustColorsForFog = ACFF_MODULATE_RGBA;
            }

            // don't screw with sort order if this is a portal or environment
            if (shader.sort == 0) {
                // see through item, like a grill or grate
                shader.sort = if (p.stateBits & GLS_DEPTHMASK_TRUE != 0) SS.see_through else SS.blend0;
            }
        }
    }

    // there are times when you will need to manually apply a sort to
    // opaque alpha tested shaders that have later blend passes
    if (shader.sort == 0) shader.sort = SS.@"opaque";

    // if we are in r_vertexLight mode, never use a lightmap texture
    if (1 < stage and settings.vertexLight) {
        vertexLightingCollapse();
        stage = 1;
        has_lightmap_stage = false;
    }

    // look for multitexture potential
    if (1 < stage and collapseMultitexture()) stage -= 1;

    if (0 <= shader.lightmapIndex and !has_lightmap_stage) {
        print(PRINT_DEVELOPER, "WARNING: shader '{s}' has lightmap but no lightmap stage!\n", .{name()});
        // (one stage can still have the lightmap with r_vertexLight)
        shader.askedLightmap = if (showsLightmap()) shader.lightmapIndex + 1 else -1;
        shader.lightmapIndex = LIGHTMAP_NONE;
    }

    // compute number of passes
    shader.numUnfoggedPasses = cast(c_int, stage);

    // fogonly shaders don't have any normal passes
    if (stage == 0 and shader.isSky == 0) shader.sort = SS.fog;

    // determine which stage iterator function is appropriate
    computeStageIteratorFunc();

    // the maps' plants that don't move by themselves
    const cut_out = stages[0].active != 0 and stages[0].stateBits & GLS_ATEST_BITS != 0 and
        stages[0].stateBits & (GLS_SRCBLEND_BITS | GLS_DSTBLEND_BITS) == 0;
    if (cut_out and shader.numDeforms == 0 and isPlant(name())) shader.isPlant = 1;
    // (what can be seen through isn't in the picture of depths)
    if (shader.sort <= SS.@"opaque") shader.shine = shineOf(name());

    return generatePermanentShader();
}

// ---- finding shaders --------------------------------------------------------

/// Whether a shader that is there will do for one asked for by name and
/// lightmap.  One that doesn't use its lightmap has LIGHTMAP_NONE since, and
/// was made anew for every surface that asked: each was a batch of its own.
fn matches(s: *const Shader, wanted: [*:0]const u8, lightmap: c_int) bool {
    const lit = s.lightmapIndex == lightmap or
        (0 <= lightmap and (s.askedLightmap == -1 or s.askedLightmap == lightmap + 1));
    // NOTE: if there was no shader or image available with the name strippedName
    // then a default shader is created with lightmapIndex == LIGHTMAP_NONE, so we
    // have to check all default shaders otherwise for every call to R_FindShader
    // with that same strippedName a new default shader is created.
    return (lit or s.defaultShader != 0) and eql(cstr(&s.name), wanted);
}

/// Where the definition of the named shader starts in the shader text (just
/// after its name), or null.  (tr_shader.c went on to scan the whole text
/// when the index had no such name; the index holds every name the scan
/// can reach, so that found nothing more.)
fn findShaderInShaderText(shader_name: [*:0]const u8) ?[*:0]u8 {
    const list = text_hash[hashValue(shader_name, MAX_SHADERTEXT_HASH)] orelse return null;
    var i: usize = 0;
    while (list[i]) |start| : (i += 1) {
        var p: ?[*:0]u8 = start;
        const t = token(&p, true);
        if (eql(t, shader_name)) return p;
    }
    return null;
}

/// The same in the files that others hide: the last, which is the one that
/// would be found first if those weren't there.
fn findHiddenShader(shader_name: [*:0]const u8) ?[*:0]u8 {
    const list = hidden_hash[hashValue(shader_name, MAX_SHADERTEXT_HASH)] orelse return null;
    var last: ?[*:0]u8 = null;
    var i: usize = 0;
    while (list[i]) |start| : (i += 1) {
        var p: ?[*:0]u8 = start;
        const t = token(&p, true);
        if (eql(t, shader_name)) last = p;
    }
    return last;
}

/// Always returns a valid shader, but it might be the default shader if the
/// real one can't be found.
export fn R_FindShaderByName(shader_name: ?[*:0]const u8) *Shader {
    const default = defaultShader();
    const n = shader_name orelse return default;
    if (n[0] == 0) return default;

    var stripped: [MAX_QPATH:0]u8 = undefined;
    stripExtension(n, &stripped);

    // see if the shader is already loaded
    var sh = hash_table[hashValue(&stripped, FILE_HASH_SIZE)];
    while (sh) |s| : (sh = s.next) {
        // NOTE: if there was no shader or image available with the name strippedName
        // then a default shader is created with lightmapIndex == LIGHTMAP_NONE, so we
        // have to check all default shaders otherwise for every call to R_FindShader
        // with that same strippedName a new default shader is created.
        if (eql(cstr(&s.name), &stripped)) return s;
    }
    return default;
}

/// Clears the scratch shader for a new one of this name and lightmap.
fn beginShader(shader_name: [*:0]const u8, lightmap_index: c_int) void {
    // make sure the render thread is stopped, because we are probably
    // going to have to upload an image
    if (settings.smp) R_SyncRenderThread();

    shader = std.mem.zeroes(Shader);
    stages = std.mem.zeroes([MAX_SHADER_STAGES]Stage);
    setName(shader_name);
    shader.lightmapIndex = lightmap_index;
    for (&stages, &tex_mods) |*s, *mods| s.bundle[0].texMods = mods;

    // FIXME: set these "need" values apropriately
    shader.needsNormal = 1;
    shader.needsST1 = 1;
    shader.needsST2 = 1;
    shader.needsColor = 1;
}

/// The default shading commands for an image without a shader.
fn defaultStages(image: ?*Image) void {
    const s0 = &stages[0];
    const s1 = &stages[1];
    switch (shader.lightmapIndex) {
        LIGHTMAP_NONE => {
            // dynamic colors at vertexes
            s0.bundle[0].image[0] = image;
            s0.active = 1;
            s0.rgbGen = CGEN_LIGHTING_DIFFUSE;
            s0.stateBits = GLS_DEFAULT;
        },
        LIGHTMAP_BY_VERTEX => {
            // explicit colors at vertexes
            s0.bundle[0].image[0] = image;
            s0.active = 1;
            s0.rgbGen = CGEN_EXACT_VERTEX;
            s0.alphaGen = AGEN_SKIP;
            s0.stateBits = GLS_DEFAULT;
        },
        LIGHTMAP_2D => {
            // GUI elements
            s0.bundle[0].image[0] = image;
            s0.active = 1;
            s0.rgbGen = CGEN_VERTEX;
            s0.alphaGen = AGEN_VERTEX;
            s0.stateBits = GLS_DEPTHTEST_DISABLE | GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
        },
        LIGHTMAP_WHITEIMAGE => {
            // fullbright level
            s0.bundle[0].image[0] = c.tr.whiteImage;
            s0.active = 1;
            s0.rgbGen = CGEN_IDENTITY_LIGHTING;
            s0.stateBits = GLS_DEFAULT;

            s1.bundle[0].image[0] = image;
            s1.active = 1;
            s1.rgbGen = CGEN_IDENTITY;
            s1.stateBits |= GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ZERO;
        },
        else => {
            // two pass lightmap
            s0.bundle[0].image[0] = lightmapImage(shader.lightmapIndex);
            s0.bundle[0].isLightmap = 1;
            s0.active = 1;
            s0.rgbGen = CGEN_IDENTITY; // lightmaps are scaled on creation for identitylight
            s0.stateBits = GLS_DEFAULT;

            s1.bundle[0].image[0] = image;
            s1.active = 1;
            s1.rgbGen = CGEN_IDENTITY;
            s1.stateBits |= GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ZERO;
        },
    }
}

/// Always returns a valid shader, but it might be the default shader if the
/// real one can't be found.
///
/// In the interest of not requiring an explicit shader text entry to be
/// defined for every single image used in the game, three default shader
/// behaviors can be auto-created for any image:
///
/// If lightmapIndex == LIGHTMAP_NONE, then the image will have dynamic
/// diffuse lighting applied to it, as apropriate for most entity skin
/// surfaces.
///
/// If lightmapIndex == LIGHTMAP_2D, then the image will be used for 2D
/// rendering unless an explicit shader is found
///
/// If lightmapIndex == LIGHTMAP_BY_VERTEX, then the image will use the
/// vertex rgba modulate values, as apropriate for misc_model pre-lit
/// surfaces.
///
/// Other lightmapIndex values will have a lightmap stage created and
/// src*dest blending applied with the texture, as apropriate for most world
/// construction surfaces.
export fn R_FindShader(shader_name: [*:0]const u8, lightmap_index: c_int, mip_raw_image: c_int) *Shader {
    readSettings();
    if (shader_name[0] == 0) return defaultShader();

    // use (fullbright) vertex lighting if the bsp file doesn't have
    // lightmaps (or the number is none the renderer knows)
    var lightmap = lightmap_index;
    if ((0 <= lightmap and settings.numLightmaps <= lightmap) or lightmap < LIGHTMAP_2D) lightmap = LIGHTMAP_BY_VERTEX;

    var stripped: [MAX_QPATH:0]u8 = undefined;
    stripExtension(shader_name, &stripped);

    // see if the shader is already loaded
    var sh = hash_table[hashValue(&stripped, FILE_HASH_SIZE)];
    while (sh) |s| : (sh = s.next) {
        if (matches(s, &stripped, lightmap)) return s;
    }

    beginShader(&stripped, lightmap);

    // attempt to define shader from an explicit parameter file
    if (findShaderInShaderText(&stripped)) |definition| return define(shader_name, definition);

    // if not defined in the in-memory shader descriptions,
    // look for a single supported image file
    const mip = mip_raw_image != 0;
    const image: *Image = c.R_FindImageFile(shader_name, @intFromBool(mip), @intFromBool(mip), if (mip) c.GL_REPEAT else c.GL_CLAMP) orelse {
        // rather than none: that of a file which another one hides
        if (findHiddenShader(&stripped)) |definition| {
            print(PRINT_DEVELOPER, "Shader {s} is only in a hidden shader file\n", .{std.mem.span(shader_name)});
            return define(shader_name, definition);
        }
        print(PRINT_DEVELOPER, "Couldn't find image file for shader {s}\n", .{std.mem.span(shader_name)});
        shader.defaultShader = 1;
        return finishShader();
    };

    // create the default shading commands
    defaultStages(image);
    return finishShader();
}

/// Makes the scratch shader what its definition says
fn define(shader_name: [*:0]const u8, definition: [*:0]u8) *Shader {
    // enable this when building a pak file to get a global list
    // of all explicit shaders
    if (settings.printShaders) print(PRINT_ALL, "*SHADER* {s}\n", .{std.mem.span(shader_name)});

    var text: ?[*:0]u8 = definition;
    if (!parseShader(&text)) {
        // had errors, so use default shader
        shader.defaultShader = 1;
    }
    return finishShader();
}

export fn RE_RegisterShaderFromImage(shader_name: [*:0]const u8, lightmap_index: c_int, image: ?*Image, mip_raw_image: c_int) c_int {
    _ = mip_raw_image;
    readSettings();
    const hash = hashValue(shader_name, FILE_HASH_SIZE);

    // 20051020 misantropia -- probably not necessary since this function
    // only gets called from tr_font.c with lightmapIndex == LIGHTMAP_2D
    // but better safe than sorry.
    var lightmap = lightmap_index;
    if (settings.numLightmaps <= lightmap or lightmap < LIGHTMAP_2D) lightmap = LIGHTMAP_WHITEIMAGE;

    // see if the shader is already loaded
    var sh = hash_table[hash];
    while (sh) |s| : (sh = s.next) {
        if (matches(s, shader_name, lightmap)) return s.index;
    }

    beginShader(shader_name, lightmap);

    // create the default shading commands
    defaultStages(image);
    return finishShader().index;
}

const max_qpath_message = "Shader name exceeds MAX_QPATH\n";

/// The shader's handle, or 0 (the default shader) when it failed to load:
/// R_FindShader still keeps a name allocated for it, so if something
/// registers it again we don't try looking for it again.
fn register(shader_name: [*:0]const u8, lightmap_index: c_int, mip_raw_image: bool) c_int {
    if (MAX_QPATH <= std.mem.len(shader_name)) {
        c.Com_Printf(max_qpath_message);
        return 0;
    }
    const sh = R_FindShader(shader_name, lightmap_index, @intFromBool(mip_raw_image));
    return if (sh.defaultShader != 0) 0 else sh.index;
}

export fn RE_RegisterShaderLightMap(shader_name: [*:0]const u8, lightmap_index: c_int) c_int {
    return register(shader_name, lightmap_index, true);
}

/// This is the exported shader entry point for the rest of the system.  It
/// will always return an index that will be valid.
///
/// This should really only be used for explicit shaders, because there is
/// no way to ask for different implicit lighting modes (vertex, lightmap,
/// etc).
export fn RE_RegisterShader(shader_name: [*:0]const u8) c_int {
    return register(shader_name, LIGHTMAP_2D, true);
}

/// For menu graphics that should never be picmiped.
export fn RE_RegisterShaderNoMip(shader_name: [*:0]const u8) c_int {
    return register(shader_name, LIGHTMAP_2D, false);
}

/// When a handle is passed in by another module, this range checks it and
/// returns a valid (possibly default) shader_t to be used internally.
export fn R_GetShaderByHandle(handle: c_int) *Shader {
    if (handle < 0 or c.tr.numShaders <= handle) {
        warn("R_GetShaderByHandle: out of range hShader '{d}'\n", .{handle});
        return defaultShader();
    }
    return allShaders()[cast(usize, handle)].?;
}

export fn R_RemapShader(shader_name: [*:0]const u8, new_shader_name: [*:0]const u8, time_offset: ?[*:0]const u8) void {
    const default = defaultShader();

    var sh = R_FindShaderByName(shader_name);
    if (sh == default) sh = R_GetShaderByHandle(RE_RegisterShaderLightMap(shader_name, 0));
    if (sh == defaultShader()) {
        return warn("WARNING: R_RemapShader: shader {s} not found\n", .{std.mem.span(shader_name)});
    }

    var sh2 = R_FindShaderByName(new_shader_name);
    if (sh2 == defaultShader()) sh2 = R_GetShaderByHandle(RE_RegisterShaderLightMap(new_shader_name, 0));
    if (sh2 == defaultShader()) {
        return warn("WARNING: R_RemapShader: new shader {s} not found\n", .{std.mem.span(new_shader_name)});
    }

    // remap all the shaders with the given name
    // even tho they might have different lightmaps
    var stripped: [MAX_QPATH:0]u8 = undefined;
    stripExtension(shader_name, &stripped);
    var s = hash_table[hashValue(&stripped, FILE_HASH_SIZE)];
    while (s) |x| : (s = x.next) {
        if (eql(cstr(&x.name), &stripped)) x.remappedShader = if (x != sh2) sh2 else null;
    }
    if (time_offset) |t| sh2.timeOffset = number(t);
}

/// Dump information on all valid shaders to the console.  A second
/// parameter will cause it to print in sorted order.
export fn R_ShaderList_f() void {
    print(PRINT_ALL, "-----------------------\n", .{});

    const n: usize = cast(usize, c.tr.numShaders);
    const table = if (1 < c.ri.Cmd_Argc.?()) sortedShaders() else allShaders();
    var count: usize = 0;
    for (table[0..n]) |entry| {
        const sh = entry.?;

        print(PRINT_ALL, "{d} ", .{sh.numUnfoggedPasses});
        print(PRINT_ALL, "{s}", .{if (0 <= sh.lightmapIndex) "L " else "  "});
        print(PRINT_ALL, "{s}", .{switch (sh.multitextureEnv) {
            GL_ADD => "MT(a) ",
            GL_MODULATE => "MT(m) ",
            GL_DECAL => "MT(d) ",
            else => "      ",
        }});
        print(PRINT_ALL, "{s}", .{if (sh.explicitlyDefined != 0) "E " else "  "});

        const f = sh.optimalStageIteratorFunc;
        print(PRINT_ALL, "{s}", .{if (f == &RB_StageIteratorGeneric)
            "gen "
        else if (f == &RB_StageIteratorSky)
            "sky "
        else if (f == &RB_StageIteratorLightmappedMultitexture)
            "lmmt"
        else if (f == &RB_StageIteratorVertexLitTexture)
            "vlt "
        else
            "    "});

        if (sh.defaultShader != 0) {
            print(PRINT_ALL, ": {s} (DEFAULTED)\n", .{std.mem.sliceTo(&sh.name, 0)});
        } else {
            print(PRINT_ALL, ": {s}\n", .{std.mem.sliceTo(&sh.name, 0)});
        }
        count += 1;
    }
    print(PRINT_ALL, "{d} total shaders\n", .{count});
    print(PRINT_ALL, "------------------\n", .{});
}

// ---- startup ----------------------------------------------------------------

var buffers: [MAX_SHADER_FILES]?[*:0]u8 = @splat(null);

/// Of each file's text, to know it again
var text_sums: [MAX_SHADER_FILES]u64 = undefined;

/// Finds and loads all .shader files, combining them into a single large
/// text block that can be scanned for shader names, and indexes the names.
fn scanAndLoadShaderFiles() void {
    var listed: c_int = 0;
    const files = c.ri.FS_ListFiles.?("scripts", ".shader", &listed) orelse {
        warn("WARNING: no shader files found\n", .{});
        return;
    };
    if (listed <= 0) {
        warn("WARNING: no shader files found\n", .{});
        c.ri.FS_FreeFileList.?(files);
        return;
    }
    const n: usize = @min(cast(usize, listed), MAX_SHADER_FILES);

    // load and parse shader files
    var sum: i64 = 0;
    for (0..n) |i| {
        var filename: [MAX_QPATH]u8 = @splat(0);
        c.Com_sprintf(&filename, filename.len, "scripts/%s", files[i]);
        c.ri.Printf.?(c.PRINT_DEVELOPER, "...loading '%s'\n", &filename);
        sum += c.ri.FS_ReadFile.?(&filename, @ptrCast(&buffers[i]));
        if (buffers[i] == null) {
            freeBuffers(i);
            c.ri.FS_FreeFileList.?(files);
            fail("Couldn't load {s}", .{std.mem.sliceTo(&filename, 0)});
        }
    }

    for (text_sums[0..n], buffers[0..n]) |*to, b| to.* = sumOf(b.?);
    if (!fits(sum, n)) {
        freeBuffers(n);
        c.ri.FS_FreeFileList.?(files);
        fail("R_InitShaders: too much shader text", .{});
    }
    const all = join(sum, n);
    shader_text = all;
    index(all, &text_hash);

    loadHiddenShaderFiles(files[0..n]);
    c.ri.FS_FreeFileList.?(files);
}

/// What the files hide: all other copies that say something else
fn loadHiddenShaderFiles(files: []const [*c]u8) void {
    const read = c.ri.FS_ReadHidden orelse return;
    var sum: i64 = 0;
    var n: usize = 0;
    // the first that are read are the last in the text
    var i = files.len;
    while (0 < i) {
        i -= 1;
        var filename: [MAX_QPATH]u8 = @splat(0);
        c.Com_sprintf(&filename, filename.len, "scripts/%s", files[i]);
        var which: c_int = 0;
        while (n < MAX_SHADER_FILES) : (which += 1) {
            var buffer: ?[*:0]u8 = null;
            const len = read(&filename, which, @ptrCast(&buffer));
            const b = buffer orelse break;
            if (sumOf(b) == text_sums[i]) {
                c.ri.FS_FreeFile.?(b);
                continue;
            }
            buffers[n] = b;
            sum += len;
            n += 1;
        }
    }
    if (n == 0) return;
    if (!fits(sum, n)) return freeBuffers(n);
    index(join(sum, n), &hidden_hash);
}

fn sumOf(text: [*:0]const u8) u64 {
    return std.hash.Wyhash.hash(0, std.mem.span(text));
}

fn fits(sum: i64, n: usize) bool {
    const size = sum + 2 * cast(i64, n);
    return 0 < size and size <= std.math.maxInt(c_int);
}

/// The n texts in buffers, of `sum` bytes, compressed into a single one, the
/// last first; frees them.
fn join(sum: i64, n: usize) [*:0]u8 {
    const size = sum + 2 * cast(i64, n);
    const text = alloc(u8, cast(usize, size));
    var at: usize = 0;

    // free in reverse order, so the temp files are all dumped
    var i = n;
    while (0 < i) {
        i -= 1;
        const b = buffers[i].?;
        const len = std.mem.len(b);
        @memcpy(text[at..][0..len], b[0..len]);
        text[at + len] = 0;
        c.ri.FS_FreeFile.?(b);
        buffers[i] = null;
        at += cast(usize, COM_Compress(@ptrCast(text + at)));
        text[at] = '\n';
        at += 1;
        text[at] = 0;
    }
    return @ptrCast(text);
}

/// Lists where the shader names start in a text.
fn index(all: [*:0]u8, to: *Names) void {
    // count the shader names in each hash, then list where they start
    var sizes: [MAX_SHADERTEXT_HASH]usize = @splat(0);
    var names: usize = 0;
    var p: ?[*:0]u8 = all;
    while (true) {
        const t = token(&p, true);
        if (t.len == 0) break;
        sizes[hashValue(t, MAX_SHADERTEXT_HASH)] += 1;
        names += 1;
        SkipBracedSection(&p);
    }

    var mem = alloc(?[*:0]u8, names + MAX_SHADERTEXT_HASH);
    for (to, sizes) |*list, count| {
        list.* = mem;
        mem += count + 1;
    }

    sizes = @splat(0);
    p = all;
    while (true) {
        const start = p;
        const t = token(&p, true);
        if (t.len == 0) break;
        const hash = hashValue(t, MAX_SHADERTEXT_HASH);
        to[hash].?[sizes[hash]] = start;
        sizes[hash] += 1;
        SkipBracedSection(&p);
    }
}

fn freeBuffers(n: usize) void {
    var i = n;
    while (0 < i) {
        i -= 1;
        if (buffers[i]) |b| c.ri.FS_FreeFile.?(b);
        buffers[i] = null;
    }
}

fn createInternalShaders() void {
    c.tr.numShaders = 0;

    // init the default shader
    shader = std.mem.zeroes(Shader);
    stages = std.mem.zeroes([MAX_SHADER_STAGES]Stage);

    setName("<default>");

    shader.lightmapIndex = LIGHTMAP_NONE;
    stages[0].bundle[0].image[0] = c.tr.defaultImage;
    stages[0].active = 1;
    stages[0].stateBits = GLS_DEFAULT;
    c.tr.defaultShader = @ptrCast(finishShader());

    // shadow shader is just a marker
    setName("<stencil shadow>");
    shader.sort = SS.stencil_shadow;
    c.tr.shadowShader = @ptrCast(finishShader());
}

fn createExternalShaders() void {
    c.tr.projectionShadowShader = @ptrCast(R_FindShader("projectionShadow", LIGHTMAP_NONE, 1));
    const flare = R_FindShader("flareShader", LIGHTMAP_NONE, 1);
    c.tr.flareShader = @ptrCast(flare);

    // Hack to make fogging work correctly on flares. Fog colors are calculated
    // in tr_flare.c already.
    if (flare.defaultShader == 0) {
        for (0..cast(usize, @max(flare.numUnfoggedPasses, 0))) |i| {
            if (MAX_SHADER_STAGES <= i) break;
            const stage = flare.stages[i] orelse continue;
            stage.adjustColorsForFog = ACFF_NONE;
            stage.stateBits |= GLS_DEPTHTEST_DISABLE;
        }
    }

    c.tr.sunShader = @ptrCast(R_FindShader("sun", LIGHTMAP_NONE, 1));
}

export fn R_InitShaders() void {
    print(PRINT_ALL, "Initializing Shaders\n", .{});

    hash_table = @splat(null);
    shader_text = null;
    text_hash = @splat(null);
    hidden_hash = @splat(null);

    createInternalShaders();
    scanAndLoadShaderFiles();
    createExternalShaders();
}
