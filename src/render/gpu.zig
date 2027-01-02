//! SDL3 GPU backend for the Quake 3 renderer (Vulkan / Metal / D3D12).
//!
//! Implements the UrtGpu_* functions declared in code/renderer/tr_gpu.h,
//! which rhi.zig plugs into the renderer's rhi table.
//!
//! Frame model: SDL GPU cannot upload inside a render pass and keeps no
//! state between passes, while the Q3 back end interleaves "build vertices"
//! and "draw".  So every draw is *recorded*: its vertices and indexes are
//! written into the frame's upload memory (upload_list.zig), and the state it
//! needs is kept.  flush() has the GPU copy that memory, once, and replays
//! the records in a single render pass
//! into an offscreen scene texture.  flush() runs at end of frame (then the
//! scene is blitted to the swapchain) and before a readback (screenshots).
//! With r_supersample the scene has more pixels than the window, or the views of
//! the world are drawn into a smaller one of their own (UrtGpu_EnterSmall);
//! everything that comes in counts in the window's pixels (supersample.zig).
//!
//! Conventions: matrices come in OpenGL form; the vertex shader remaps clip
//! z, SDL handles the Vulkan y flip.  Viewports come in GL window coords
//! (origin bottom-left) and are flipped here.  Clears are viewport-limited
//! like GL's scissored clears, so they are drawn as far-plane triangles.
const std = @import("std");
const builtin = @import("builtin");
const cast = @import("cast").cast;
const shaft_ease = @import("shaft_ease.zig");
const grain = @import("grain.zig");
const c = @import("c");
const eng = @import("../platform/engine.zig");
const Size = @import("supersample.zig").Size;
const UploadList = @import("upload_list.zig").UploadList;
const pass_start = @import("pass_start.zig");
const shaded = @import("shaded.zig");
const surface_gamma = @import("surface_gamma.zig");
const Pile = @import("pile.zig").Pile;
const blocks = @import("blocks.zig");
const Helper = @import("helper.zig").Helper;
const Overlap = @import("helper.zig").Overlap;

const gpa = std.heap.c_allocator;

/// One shader stage in every format SDL GPU might want, all generated from
/// src/render/shaders/*.slang by `zig build shaders` and committed.
const ShaderCode = struct {
    spv: []const u8, // Vulkan (Linux, Windows, Android)
    msl: []const u8, // Metal (macOS, iOS), compiled from source by SDL
    dxil: []const u8, // D3D12 (Windows), shader model 6.0; empty if built with -Dd3d12=false
    entry: [*:0]const u8,

    fn of(comptime name: []const u8, comptime entry: [:0]const u8) ShaderCode {
        return .{
            .spv = @embedFile("shaders/" ++ name ++ ".spv"),
            .msl = @embedFile("shaders/" ++ name ++ ".metal"),
            .dxil = if (gpu_options.have_dxil) @embedFile("shaders/" ++ name ++ ".dxil") else "",
            .entry = entry,
        };
    }

    fn code(sc: ShaderCode, format: c.SDL_GPUShaderFormat) []const u8 {
        return if (format == c.SDL_GPU_SHADERFORMAT_MSL)
            sc.msl
        else if (format == c.SDL_GPU_SHADERFORMAT_DXIL)
            sc.dxil
        else
            sc.spv;
    }
};
const gpu_options = @import("gpu_options");
const shader_q3_vert = ShaderCode.of("q3.vert", "vsMain");
const shader_q3_frag = ShaderCode.of("q3.frag", "fsMain");
/// q3.frag's, and fades close to the map
const shader_q3_soft = ShaderCode.of("q3_soft.frag", "fsSoft");
const shader_q3_solid = ShaderCode.of("q3_solid.frag", "fsSolid");
const shader_q3_plain = ShaderCode.of("q3_plain.frag", "fsPlain");
const shader_q3_layers = ShaderCode.of("q3_layers.frag", "fsLayers");
/// q3.frag's and q3_plain.frag's with r_gamma in them (r_fastGamma)
const shader_q3_gamma = ShaderCode.of("q3_gamma.frag", "fsGamma");
const shader_q3_plain_gamma = ShaderCode.of("q3_plain_gamma.frag", "fsPlainGamma");
/// A texture with relief under its lightmap, and a dynamic light on one (r_relief)
const shader_q3_relief = ShaderCode.of("q3_relief.frag", "fsRelief");
const shader_q3_relief_light = ShaderCode.of("q3_relief_light.frag", "fsReliefLight");
const shader_clear_vert = ShaderCode.of("clear.vert", "vsMain");
const shader_clear_frag = ShaderCode.of("clear.frag", "fsMain");
const shader_present_vert = ShaderCode.of("present.vert", "vsMain");
const shader_present_frag = ShaderCode.of("present.frag", "fsMain");
const shader_smaa_edges = ShaderCode.of("smaa_edges.frag", "fsMain");
const shader_smaa_weights = ShaderCode.of("smaa_weights.frag", "fsMain");
const shader_smaa_blend = ShaderCode.of("smaa_blend.frag", "fsMain");
const shader_fxaa = ShaderCode.of("fxaa.frag", "fsMain");
const shader_sharpen = ShaderCode.of("sharpen.frag", "fsMain");
const shader_enlarge = ShaderCode.of("enlarge.frag", "fsMain");
const shader_spread = ShaderCode.of("spread.frag", "fsMain");
const shader_bloom_down = ShaderCode.of("bloom_down.frag", "fsMain");
const shader_bloom_up = ShaderCode.of("bloom_up.frag", "fsMain");
const shader_shafts_sky = ShaderCode.of("shafts_sky.frag", "fsMain");
const shader_shafts_light = ShaderCode.of("shafts_light.frag", "fsMain");
const shader_shafts_blur = ShaderCode.of("shafts_blur.frag", "fsMain");
const shader_shafts_ease = ShaderCode.of("shafts_ease.frag", "fsMain");
const shader_shafts_add = ShaderCode.of("shafts_add.frag", "fsMain");
const shader_shadow_near = ShaderCode.of("shadow_near.frag", "fsMain");
const shader_shadow_first = ShaderCode.of("shadow_first.frag", "fsMain");
const shader_shadow_mask = ShaderCode.of("shadow_mask.frag", "fsMain");
const shader_shadow_add = ShaderCode.of("shadow_add.frag", "fsMain");
const shader_shine_mask = ShaderCode.of("shine_mask.frag", "fsMain");
const shader_shine_trace = ShaderCode.of("shine_trace.frag", "fsMain");
const shader_shine_add = ShaderCode.of("shine_add.frag", "fsMain");
const shader_occlusion_z = [2][2]ShaderCode{
    .{ .of("occlusion_z.frag", "fsMain"), .of("occlusion_z_solid.frag", "fsSolid") },
    .{ .of("occlusion_z_both.frag", "fsBoth"), .of("occlusion_z_both_solid.frag", "fsBothSolid") },
};
const shader_occlusion_half = ShaderCode.of("occlusion_half.frag", "fsMain");
const shader_occlusion_make = ShaderCode.of("occlusion_make.frag", "fsMain");
const shader_occlusion_blur = ShaderCode.of("occlusion_blur.frag", "fsMain");
const shader_occlusion_add = ShaderCode.of("occlusion_add.frag", "fsMain");
/// SMAA's tables: how much of a pixel is on which side of an edge, by the
/// edge's shape, and how far an edge goes on
const smaa_area = @embedFile("shaders/smaa/area.rg8");
const smaa_area_size = [2]u32{ 160, 560 };
const smaa_search = @embedFile("shaders/smaa/search.r8");
const smaa_search_size = [2]u32{ 64, 16 };

/// Formats we ship; SDL picks a backend that takes one of them.  On Windows
/// it picks D3D12 when DXIL is offered (SDL_GPU_DRIVER=vulkan overrides).
const shipped_formats: c.SDL_GPUShaderFormat = c.SDL_GPU_SHADERFORMAT_SPIRV | c.SDL_GPU_SHADERFORMAT_MSL |
    (if (gpu_options.have_dxil) c.SDL_GPU_SHADERFORMAT_DXIL else 0);
/// The one the device chose (set in init).
var shader_format: c.SDL_GPUShaderFormat = c.SDL_GPU_SHADERFORMAT_SPIRV;

const vertex = @import("vertex.zig");
const Vertex = vertex.Vertex;

const VsUniforms = extern struct {
    proj: [16]f32,
    modelview: [16]f32,
    clip_plane: [4]f32,
    /// whether there is a clip plane, whether `light` counts
    flags: [4]f32,
    light: c.gpuModelLight_t = no_light,
};
const no_light = std.mem.zeroes(c.gpuModelLight_t);

const FsUniforms = extern struct {
    /// texenv, alpha test, alpha to coverage, the light (1; 2: on both sides)
    mode: [4]i32 = @splat(0),
    light: [4]f32 = @splat(0),
    light_color: [4]f32 = @splat(0),
    /// from how far in front of the map it fades, the projection's two numbers
    /// for z, and what it fades (SoftMode); or with Key.gamma by_surface, and
    /// how it is blended
    soft: [4]f32 = @splat(0),
    /// 1 / the scene's size
    texel: [2]f32 = @splat(0),
    /// rhiDraw_t's, and that image's size, the width in the upper half
    detail: f32 = 0,
    detail_size: u32 = 0,
    relief: [4]f32 = @splat(0),
};

fn blendedOf(d: *const c.gpuDraw_t) surface_gamma.Blended {
    return if (d.blend == 0) .other else .of(c, d.srcBlend, d.dstBlend, keep_alpha);
}

/// What a run of draws shares; most change only with the entity drawn.
const View = struct {
    viewport: c.SDL_GPUViewport,
    scissor: c.SDL_Rect,
    vs: VsUniforms,

    /// The 2D pictures': nothing gets smaller with distance, and what is drawn
    /// at 0 is in front of everything (RB_SetGL2D)
    fn flat(v: *const View) bool {
        const p = &v.vs.proj;
        const m = &v.vs.modelview;
        return p[3] == 0 and p[7] == 0 and p[11] == 0 and p[15] == 1 and p[14] == -1 and
            m[14] == 0 and m[15] == 1 and v.vs.flags[0] == 0 and v.viewport.min_depth == 0;
    }
};

/// Where vertexes are: in the frame's, or in what stays on the card
/// (RHI_STORED_*)
const From = enum(u8) { frame = 0, map = c.RHI_STORED_MAP, models = c.RHI_STORED_MODELS };

const Cmd = struct {
    clear: bool,
    pipe_key: u32,
    view: u32, // index into views
    first_index: u32,
    num_indices: u32,
    vertex_offset: i32,
    /// whose its vertexes are
    from: From = .frame,
    /// the map or its doors
    map: bool,
    /// how strongly it reflects, and how blurred (r_shine)
    shine: [2]f32 = .{ 0, 0 },
    /// the last two with Key.relief
    tex: [4]i32,
    fs: FsUniforms,
    clear_color: [4]f32,
};

const Tex = struct {
    tex: *c.SDL_GPUTexture,
    w: u32,
    h: u32,
    levels: u32,
    format: c.SDL_GPUTextureFormat = image_format,
    min_filter: i32 = 0x2601, // GL_LINEAR
    mag_filter: i32 = 0x2601,
    aniso: i32 = 0,
    clamp: bool = false,
    /// sampler()'s for these, once it was needed
    known: ?*c.SDL_GPUSampler = null,
};

// ---- device state -----------------------------------------------------------

var device: ?*c.SDL_GPUDevice = null;
var window: ?*c.SDL_Window = null;
var scene: ?*c.SDL_GPUTexture = null;
/// With r_ext_multisample: drawn into, and resolved into scene
var scene_ms: ?*c.SDL_GPUTexture = null;
/// The scene has what its samples don't: an effect on the finished picture is
/// put on that alone, which is a lot less work.  They get it from there once
/// something is drawn into them again
var scene_ahead = false;
/// And the other way around: their average isn't in the scene yet, as something
/// is most likely drawn into them again before it is read
var scene_behind = false;
var spread_pipe: ?*c.SDL_GPUGraphicsPipeline = null;
var depth: ?*c.SDL_GPUTexture = null;
/// The samples of a pixel, of what is drawn into and of the pipelines
var samples: c.SDL_GPUSampleCount = c.SDL_GPU_SAMPLECOUNT_1;
/// r_alphaToCoverage: with multisampling, smooth edges for what is cut out by
/// its alpha
var alpha_to_coverage = false;
var depth_format: c.SDL_GPUTextureFormat = c.SDL_GPU_TEXTUREFORMAT_D24_UNORM_S8_UINT;
/// The longest side a texture can have with Vulkan, Metal and Direct3D 12 on
/// the graphics cards there are; SDL can't tell the device's
const longest_target = 16384;
/// Of pictures, and of what is read back
const image_format = c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
/// Of what is drawn into: ten bits a colour if the device can, as r_gamma
/// makes the dark steps of eight big enough to see, but UrtGpu_KeepAlpha
var scene_format: c.SDL_GPUTextureFormat = image_format;
/// UrtGpu_KeepAlpha's
var keep_alpha = false;
const scene_usage = c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER;
/// UrtGpu_TestDepth's target, made on first use
var probe_tex: ?*c.SDL_GPUTexture = null;
var probe_ms: ?*c.SDL_GPUTexture = null;
/// The window's pixels, and the scene's, which differ with r_supersample
var dims: Size = .{ .win = .{ 1, 1 }, .scene = .{ 1, 1 } };
/// For UrtGpu_ReadPixels, made on first use: the picture as the window has it
var shot: ?*c.SDL_GPUTexture = null;
var shot_pipe: ?*c.SDL_GPUGraphicsPipeline = null;
var scene_fresh = true;
/// What is in the window's scene has been shown, and isn't needed any more
var scene_shown = false;

/// With nothing to be done to the picture, frames are drawn straight into the
/// window's image instead of the scene, which would have to be copied there: on
/// a slow graphics card that is much of a frame.  Which of them is decided for
/// each (goesStraight); here is what the last one was drawn from, if it was.
var straight: struct {
    frame: Parcel = .{},
    /// `frame` is what the window shows, and the scene has something older
    last: bool = false,
    /// so many more frames go by the scene, as the picture was read lately: a
    /// video reads every one
    by_scene: u32 = 0,
    /// frames so far, and how many of them went straight; for r_rhiStats
    frames: u32 = 0,
    count: u32 = 0,

    fn forget(s: *@This()) void {
        s.frame.clear();
        s.last = false;
    }
} = .{};
/// The gamma ramps change nothing
var ramp_same = true;
/// 1 / r_gamma if the gamma ramps do just that and brighten, or 1
var ramp_exponent: f32 = 1;
/// Ramps that change nothing
var flat_ramp: ?*c.SDL_GPUTexture = null;

/// r_fastGamma: if nothing else is done to the picture, r_gamma goes into each
/// surface as it's drawn, so that frames can go straight into the window.  What
/// is blended by its alpha or added comes out a little different.
var fast_gamma: ?*eng.Cvar = null;
var gamma: ?*eng.Cvar = null;
/// That is what the frame being recorded is drawn with (1: without); it only
/// changes between frames, and once the helper is done
var by_surface: f32 = 1;
/// What is in the scene was drawn so: it isn't shown through the ramps
var scene_level = false;
/// Those that read or change the picture, and which want it without r_gamma
const effect_names = [_][*:0]const u8{ "r_edgeAA", "r_sharpen", "r_bloom", "r_sunShafts", "r_ssao", "r_playerShadows", "r_softSmoke", "r_shine" };
var effect_cvars: [effect_names.len]?*eng.Cvar = @splat(null);

/// r_supersample below 1: views of the world are drawn into smaller targets,
/// with all that is done to them, then enlarged onto the window's, where the 2D
/// pictures come on top.  What is above is that of the targets in use; this is
/// the others'
const Targets = struct {
    scene: ?*c.SDL_GPUTexture = null,
    scene_ms: ?*c.SDL_GPUTexture = null,
    depth: ?*c.SDL_GPUTexture = null,
    probe_tex: ?*c.SDL_GPUTexture = null,
    probe_ms: ?*c.SDL_GPUTexture = null,
    smoothed: ?*c.SDL_GPUTexture = null,
    dims: Size,
    fresh: bool = true,
    ahead: bool = false,
    behind: bool = false,
};
var aside: ?Targets = null;
/// Whether the small ones are in use
var in_small = false;
var enlarger: ?*c.SDL_GPUGraphicsPipeline = null;
/// enlarge.slang's
const EnlargeUniforms = extern struct {
    from: [4]f32,
    to: [2]f32,
    ratio: [2]f32,
    texel: [2]f32,
    unused: [2]f32 = @splat(0),
};

/// Takes the scene's place once that is drawn anew from itself, as nothing can be
/// read and drawn into at once.  With samples it is always there, else made on
/// first use
var smoothed: ?*c.SDL_GPUTexture = null;
const Made = enum { none, ready, failed };
const Fxaa = struct {
    pipe: ?*c.SDL_GPUGraphicsPipeline = null,
    state: Made = .none,
};
var fxaa: Fxaa = .{};
/// For r_sharpen, likewise
var sharpener: Fxaa = .{};
/// sharpen.slang's
const SharpenUniforms = extern struct {
    step: [4]f32,
    view: [4]f32,
    amount: f32,
    unused: [7]f32 = @splat(0),
};
const Smaa = struct {
    /// of the scene's size: what differs from the pixel beside it, and how
    /// much of that belongs into it
    edges: ?*c.SDL_GPUTexture = null,
    weights: ?*c.SDL_GPUTexture = null,
    area: ?*c.SDL_GPUTexture = null,
    search: ?*c.SDL_GPUTexture = null,
    edges_pipe: ?*c.SDL_GPUGraphicsPipeline = null,
    weights_pipe: ?*c.SDL_GPUGraphicsPipeline = null,
    blend_pipe: ?*c.SDL_GPUGraphicsPipeline = null,
    state: Made = .none,
};
var smaa: Smaa = .{};

/// For r_bloom, made on first use
const Bloom = struct {
    /// what glows, each half as large as the one before, the first half as
    /// large as the window
    copies: [8]?*c.SDL_GPUTexture = @splat(null),
    count: usize = 0,
    /// to a smaller copy, to a larger one and to the scene
    down: ?*c.SDL_GPUGraphicsPipeline = null,
    up: ?*c.SDL_GPUGraphicsPipeline = null,
    add: ?*c.SDL_GPUGraphicsPipeline = null,
    state: Made = .none,

    /// How large copy `i` is
    fn size(i: usize) [2]u32 {
        const s: u5 = @intCast(i + 1);
        const m = dims.mask();
        return .{ @max(m[0] >> s, 1), @max(m[1] >> s, 1) };
    }
};
var bloom: Bloom = .{};
const bloom_format = c.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;

/// bloom.slang's
const ShaftUniforms = extern struct {
    view: [4]f32,
    sun: [4]f32,
    slope: [2]f32,
    texel: [2]f32,
    center: [2]f32,
    span: f32 = 0,
    strength: f32 = 0,
    turn: [3][4]f32 = @splat(@splat(0)),
    old_slope: [2]f32 = .{ 1, 1 },
    up: f32 = 1,
    down: f32 = 1,
    old: f32 = 0,
    unused: [3]f32 = @splat(0),
};

/// For r_sunShafts, made on first use
const Shafts = struct {
    /// where the sky is seen, of the scene's size and with its samples, and
    /// their average
    sky_ms: ?*c.SDL_GPUTexture = null,
    sky: ?*c.SDL_GPUTexture = null,
    /// the light, a quarter as large as the window
    light: [2]?*c.SDL_GPUTexture = @splat(null),
    /// the light that is shown, now and in the last frame, by turns
    shown: [2]?*c.SDL_GPUTexture = @splat(null),
    latest: usize = 0,
    last: ?shaft_ease.Shown = null,
    find: ?*c.SDL_GPUGraphicsPipeline = null,
    gather: ?*c.SDL_GPUGraphicsPipeline = null,
    blur: ?*c.SDL_GPUGraphicsPipeline = null,
    ease: ?*c.SDL_GPUGraphicsPipeline = null,
    add: ?*c.SDL_GPUGraphicsPipeline = null,
    state: Made = .none,

    fn size() [2]u32 {
        const m = dims.mask();
        return .{ @max(m[0] >> 2, 1), @max(m[1] >> 2, 1) };
    }
};
var shafts: Shafts = .{};

const BloomUniforms = extern struct {
    texel: [2]f32,
    from: [2]f32,
    view: [4]f32 = .{ 0, 0, 1, 1 },
    threshold: f32 = -1,
    strength: f32 = 1,
    unused: [2]f32 = .{ 0, 0 },
};

/// To draw the depth of surfaces into a picture that can be read, of the
/// window's size with one sample a pixel; made when it is first used.  (The
/// scene's own can't be read with multisampling: SDL doesn't resolve depth.)
const Depths = struct {
    buffer: ?*c.SDL_GPUTexture = null,
    /// into one picture or two, of what can have parts cut out or not, and by
    /// what they cull
    draw: [2][2][3]?*c.SDL_GPUGraphicsPipeline = @splat(@splat(@splat(null))),
    /// where the scene's own depth can be read (depth_read): a copy of it, and what
    /// isn't the map marked in that, against it
    copy: ?*c.SDL_GPUGraphicsPipeline = null,
    mark: [2][3]?*c.SDL_GPUGraphicsPipeline = @splat(@splat(null)),
    state: Made = .none,
};
/// Whether shaders can read the scene's depth buffer, which saves drawing the
/// depths again.  Not one with samples, and only with Vulkan, where it is tested
var depth_read = false;
var depths_pass: Depths = .{};
const depths_format = c.SDL_GPU_TEXTUREFORMAT_R32_FLOAT;

/// For r_softSmoke: the depth of the map where nothing else is in front of it,
/// made when it is first used
const Soft = struct {
    depths: ?*c.SDL_GPUTexture = null,
    state: Made = .none,
    /// it is this view's
    ready: bool = false,
};
var soft: Soft = .{};

/// What of a pixel fades, which its blending decides; q3.slang's
const SoftMode = enum(u2) { none, alpha, all, to_white };

/// Ambient occlusion's, made when it is first used
const Occlusion = struct {
    /// the depths half as large, and smaller and smaller
    half: ?*c.SDL_GPUTexture = null,
    /// what is left of the light, of that size, and the depth it is at
    /// (occlusion.slang's pack); the second is for the blur
    light: [2]?*c.SDL_GPUTexture = @splat(null),
    halve: ?*c.SDL_GPUGraphicsPipeline = null,
    make: ?*c.SDL_GPUGraphicsPipeline = null,
    blur: ?*c.SDL_GPUGraphicsPipeline = null,
    add: ?*c.SDL_GPUGraphicsPipeline = null,
    state: Made = .none,

    fn size() [2]u32 {
        const m = dims.mask();
        return .{ (m[0] + 1) / 2, (m[1] + 1) / 2 };
    }

    /// The smaller depths': so many that every level is half of the one before
    /// exactly.  What is too much of it is never looked at
    fn padded() [2]u32 {
        const s = size();
        const unit = @as(u32, 1) << cast(u5, levels() - 1);
        return .{ (s[0] + unit - 1) / unit * unit, (s[1] + unit - 1) / unit * unit };
    }

    fn levels() u32 {
        const s = size();
        return @min(5, std.math.log2_int(u32, @min(s[0], s[1])) + 1);
    }
};
var occlusion: Occlusion = .{};
/// the opaque surfaces' depth, for ambient occlusion and reflections
var all_depths: ?*c.SDL_GPUTexture = null;

/// For r_shine, made when it is first used
const Shine = struct {
    /// how shiny what is seen is: how strongly it reflects, how blurred
    mask: ?*c.SDL_GPUTexture = null,
    /// the scene half as large, and smaller and smaller
    colors: ?*c.SDL_GPUTexture = null,
    /// what is reflected, half as large as the window
    seen: ?*c.SDL_GPUTexture = null,
    smoothly: ?*c.SDL_GPUSampler = null,
    draw: [3]?*c.SDL_GPUGraphicsPipeline = @splat(null),
    shrink: ?*c.SDL_GPUGraphicsPipeline = null,
    trace: ?*c.SDL_GPUGraphicsPipeline = null,
    add: ?*c.SDL_GPUGraphicsPipeline = null,
    state: Made = .none,
};
var shine: Shine = .{};
const occlusion_light_format = c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
const shadow_mask_format = c.SDL_GPU_TEXTUREFORMAT_R8_UNORM;

/// occlusion.slang's
const OcclusionUniforms = extern struct {
    view: [4]f32,
    lens: [4]f32,
    range: [2]f32,
    radius: f32,
    strength: f32,
    depth_texel: [2]f32,
    texel: [2]f32,
    along: [2]f32 = @splat(0),
    each: i32 = 0,
    smallest: i32 = 0,
    /// the occlusion's size
    cells: [2]f32 = @splat(0),
    unused: [2]f32 = @splat(0),
};

/// For r_playerShadows, made when they are first used
const Shadows = struct {
    /// how the light sees the players, and the first of the map behind each: a
    /// tile for each
    nearest: ?*c.SDL_GPUTexture = null,
    first: ?*c.SDL_GPUTexture = null,
    buffer: ?*c.SDL_GPUTexture = null,
    /// what they leave of the light, of the window's size
    mask: ?*c.SDL_GPUTexture = null,
    clear_pipe: ?*c.SDL_GPUGraphicsPipeline = null,
    near_pipe: ?*c.SDL_GPUGraphicsPipeline = null,
    first_pipe: ?*c.SDL_GPUGraphicsPipeline = null,
    mask_pipe: ?*c.SDL_GPUGraphicsPipeline = null,
    add_pipe: ?*c.SDL_GPUGraphicsPipeline = null,
    state: Made = .none,

    // (the shaders have these too)
    const row = 4;
    const tile = c.GPU_SHADOW_PIXELS;
    comptime {
        std.debug.assert(c.GPU_SHADOWS_MAX == row * row);
    }

    fn corner(i: usize) [2]u32 {
        return .{ cast(u32, i % row) * tile, cast(u32, i / row) * tile };
    }
};
var shadows: Shadows = .{};
/// Those of the next UrtGpu_Occlude, and what is drawn for their pictures
var shadow_list: [c.GPU_SHADOWS_MAX]c.gpuShadow_t = undefined;
var shadow_count: usize = 0;
/// What was drawn of a player, for ShadowOf: `indexes` of its model
const Drawn = struct { entity: c_int, indexes: c_int, from: ShadowCmd };
const ShadowCmd = struct { shadow: u32, view: u32, first_index: u32, num_indices: u32, vertex_offset: i32, from: From };
/// (of the Occlude that is played)
var cast_now: []const c.gpuShadow_t = &.{};

/// shadow_mask.slang's
const ShadowUniforms = extern struct {
    view: [4]f32,
    lens: [4]f32,
    across: [4]f32,
    down: [4]f32,
    away: [4]f32,
    range: [2]f32,
    texel: [2]f32,
    tile: [2]f32,
    extent: f32,
    depth: f32,
    fade: f32,
    strength: f32,
    pixels: f32,
    unused: f32 = 0,
};

var sh_q3_vert: ?*c.SDL_GPUShader = null;
var sh_q3_frag: ?*c.SDL_GPUShader = null;
var sh_q3_soft: ?*c.SDL_GPUShader = null;
var sh_q3_solid: ?*c.SDL_GPUShader = null;
var sh_q3_plain: ?*c.SDL_GPUShader = null;
var sh_q3_layers: ?*c.SDL_GPUShader = null;
var sh_q3_gamma: ?*c.SDL_GPUShader = null;
var sh_q3_plain_gamma: ?*c.SDL_GPUShader = null;
var sh_q3_relief: ?*c.SDL_GPUShader = null;
var sh_q3_relief_light: ?*c.SDL_GPUShader = null;
var sh_clear_vert: ?*c.SDL_GPUShader = null;
var sh_clear_frag: ?*c.SDL_GPUShader = null;
var sh_present_vert: ?*c.SDL_GPUShader = null;
var sh_present_frag: ?*c.SDL_GPUShader = null;
var present_pipe: ?*c.SDL_GPUGraphicsPipeline = null;
var present_sampler: ?*c.SDL_GPUSampler = null;
var ramp_sampler: ?*c.SDL_GPUSampler = null;
/// 256x1 gamma ramps (GLimp_SetGamma); identity until the renderer sets one
var ramp: ?*c.SDL_GPUTexture = null;

var vbuf: ?*c.SDL_GPUBuffer = null;
/// what never changes (UrtGpu_StoreMap, UrtGpu_StoreModels)
var stored_vbufs: std.EnumArray(From, ?*c.SDL_GPUBuffer) = .initFill(null);
var vbuf_cap: u32 = 0;
var ibuf: ?*c.SDL_GPUBuffer = null;
var ibuf_cap: u32 = 0;

var white: ?*c.SDL_GPUTexture = null;
/// The random numbers of r_textureDetail (grain.zig)
var grains: ?*c.SDL_GPUTexture = null;
var textures: std.AutoHashMapUnmanaged(i32, Tex) = .empty;
var samplers: std.AutoHashMapUnmanaged(u32, *c.SDL_GPUSampler) = .empty;
var pipelines: std.AutoHashMapUnmanaged(u32, *c.SDL_GPUGraphicsPipeline) = .empty;
var flat_pipelines: std.AutoHashMapUnmanaged(u32, *c.SDL_GPUGraphicsPipeline) = .empty;

/// What is recorded in one go, and played in one go
const Parcel = struct {
    /// (what most frames need)
    vertices: UploadList(Vertex, Transfer, 1 << 16) = .{},
    indices: UploadList(u32, Transfer, 1 << 18) = .{},
    /// gpuDraw_t.sameIndexes of the last draw, and where its indexes are in `indices`
    known_indexes: struct { number: u32 = 0, first: u32 = 0 } = .{},
    cmds: std.ArrayListUnmanaged(Cmd) = .empty,
    views: std.ArrayListUnmanaged(View) = .empty,
    /// for the pictures of shadows
    shadow_cmds: std.ArrayListUnmanaged(ShadowCmd) = .empty,
    /// the players' parts that have been drawn in this view
    drawn: std.ArrayListUnmanaged(Drawn) = .empty,

    fn clear(p: *Parcel) void {
        p.vertices.clear();
        p.indices.clear();
        p.known_indexes = .{};
        p.cmds.clearRetainingCapacity();
        p.shadow_cmds.clearRetainingCapacity();
        p.drawn.clearRetainingCapacity();
        p.views.clearRetainingCapacity();
    }

    fn deinit(p: *Parcel) void {
        p.vertices.deinit();
        p.indices.deinit();
        p.cmds.clearAndFree(gpa);
        p.shadow_cmds.clearAndFree(gpa);
        p.drawn.clearAndFree(gpa);
        p.views.clearAndFree(gpa);
        p.* = .{};
    }
};
/// What plays has this one between jobs
var own_parcel: Parcel = .{};
/// The one that is recorded into, and the one that is played
var rec: *Parcel = &frames[0].parcels[0];
var play: *Parcel = &own_parcel;
/// the entry of `rec.views` for the current view state; null when that changed
var cur_view: ?u32 = null;

/// What is done with a parcel, in the order it was asked for.  All that is
/// above "recording" below, but for rec, is what plays' while there are jobs:
/// what records has rec_dims and rec_small, and calls catchUp() or settle()
/// before it touches anything else.
const Job = struct {
    parcel: *Parcel,
    what: What,

    const What = union(enum) {
        draw,
        small: bool,
        enlarge: Area,
        smooth: struct { mode: c_int, area: Area },
        sharpen: struct { area: Area, amount: f32 },
        bloom: struct { area: Area, strength: f32, threshold: f32 },
        shafts: struct { area: Area, sun: ?[3]f32, slope: [2]f32, camera: c.gpuCamera_t, strength: f32 },
        occlude: Occlude,
        /// which of `probes`
        probe: usize,
    };
};
/// in GL window coordinates
const Area = struct { x: c_int, y: c_int, w: c_int, h: c_int };
const Occlude = struct {
    area: Area,
    proj: [16]f32,
    /// the view's first command
    first: usize,
    strength: f32,
    radius: f32,
    gloss: f32,
    dark: bool,
    map: bool,
    /// the map's depth is for smoke, too, not only for the shadows
    soften: bool,
    shines: bool,
    shade: bool,
    /// with the scene's own depth
    direct: bool,
    shadow_list: [c.GPU_SHADOWS_MAX]c.gpuShadow_t,
    shadow_count: usize,
};
/// (a frame has about seven)
const jobs_most = 32;
/// A frame's
const Frame = struct {
    jobs: [jobs_most]Job = undefined,
    len: usize = 0,
    /// the one after those of the jobs is recorded into
    parcels: [jobs_most + 1]Parcel = @splat(.{}),
};
var frames: [2]Frame = .{ .{}, .{} };
/// The one that is recorded, and with r_gpuThread the one before it
var next: *Frame = &frames[0];
var last: *Frame = &frames[1];

/// r_gpuThread: does the jobs of a frame while the next one is recorded.  The
/// window is for the main thread only (SDL's rule), so that presents what the
/// helper has drawn: as soon as it is done, which present*() sees to.
var helper: Helper = .{};
/// whether it is of use
var overlap: Overlap = .{};
var pile: Pile = .{};
/// how long the last frame's jobs took, in nanoseconds
var last_work: u64 = 0;
/// how long the main thread had nothing to do since the last frame was shown
var idle: u64 = 0;
/// how long it has waited for the card, the screen or the helper in all, but for
/// while it waits for com_maxfps anyway
var waited_all: u64 = 0;
/// When the last frame got the window's image
var last_image: u64 = 0;
/// for r_rhiStats: frames the helper had, changes to and fro, and the time that
/// jobs took and that was waited, without it and with it
var tally: struct { changes: u32 = 0, frames: [2]u64 = @splat(0), work: [2]u64 = @splat(0), waited: [2]u64 = @splat(0) } = .{};
var card: Card = .{};
/// something went wrong while jobs were done, which only the main thread can say
var trouble: [256]u8 = undefined;
var trouble_len: usize = 0;

/// What `dims`, the other targets' and `in_small` will be once the jobs are done
var rec_dims: Size = .{ .win = .{ 1, 1 }, .scene = .{ 1, 1 } };
var rec_aside: Size = .{ .win = .{ 1, 1 }, .scene = .{ 1, 1 } };
var rec_small = false;
/// the light it has; null without
var cur_light: ?c.gpuModelLight_t = null;

var cfg: c.gpuConfig_t = .{ .offsetFactor = -1, .offsetUnits = -2 };

// current view state (GL semantics)
var proj: [16]f32 = identity;
var modelview: [16]f32 = identity;
var clip_plane: [4]f32 = .{ 0, 0, 0, 0 };
var clip_on = false;
var vp: [4]i32 = .{ 0, 0, 0, 0 };
var depth_range: [2]f32 = .{ 0, 1 };

const identity: [16]f32 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };

fn sdlError() [*:0]const u8 {
    return c.SDL_GetError();
}

// ---- lifetime (called from src/platform/video.zig) -------------------------

/// src/platform/vulkan_helper.zig, which SDL is told to load as Vulkan if it's in
/// the program's folder: depth buffers with several samples are faster with it, and
/// where the graphics card has the processor's memory it draws a frame from where
/// that was written
const vulkan_helper = struct {
    const name = if (builtin.os.tag == .windows) "urt-vulkan.dll" else "liburt-vulkan.so";
    var loaded = false;
    var library: ?*c.SDL_SharedObject = null;
    var straight_: ?*const fn (c_int) callconv(.c) c_int = null;
    var counts: ?*const fn (*[2]u32) callconv(.c) void = null;

    /// What is uploaded from here on is only drawn from, and in the same command
    /// buffer, until this says otherwise
    fn drawnFrom(on: bool) void {
        if (straight_) |say| _ = say(@intFromBool(on));
    }

    fn find(path: [*:0]const u8) void {
        library = c.SDL_LoadObject(path) orelse return;
        straight_ = @ptrCast(c.SDL_LoadFunction(library, "urt_vulkan_straight"));
        counts = @ptrCast(c.SDL_LoadFunction(library, "urt_vulkan_counts"));
    }

    fn lose() void {
        straight_ = null;
        counts = null;
        if (library) |l| c.SDL_UnloadObject(l);
        library = null;
    }

    fn load() void {
        if (loaded or (builtin.os.tag != .linux and builtin.os.tag != .windows)) return;
        if (eng.cvarInt(eng.Cvar_Get("r_vulkanHelper", "1", eng.CVAR_ARCHIVE | eng.CVAR_LATCH)) == 0) return;
        // on Windows SDL takes Direct3D 12 first, if it isn't told otherwise
        const driver = c.SDL_GetHint(c.SDL_HINT_GPU_DRIVER);
        if (builtin.os.tag == .windows and gpu_options.have_dxil and
            (driver == null or !std.mem.eql(u8, std.mem.span(driver), "vulkan"))) return;
        // (one that the player names is meant)
        if (c.SDL_GetHint(c.SDL_HINT_VULKAN_LIBRARY) != null) return;
        const folder = c.SDL_GetBasePath() orelse return;
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ std.mem.span(folder), name }, 0) catch return;
        unloadAll(); // what a start that failed left behind
        loaded = c.SDL_Vulkan_LoadLibrary(path.ptr);
        if (loaded) {
            find(path.ptr);
            eng.print("GPU renderer: Vulkan through {s}\n", .{name});
        } else {
            eng.print("GPU renderer: without {s}, which makes r_ext_multisample faster on some cards: {s}\n", .{ name, sdlError() });
        }
    }

    fn unload() void {
        lose();
        if (loaded) c.SDL_Vulkan_UnloadLibrary();
        loaded = false;
    }

    /// Without a device: SDL (3.4.22) loads it more often than it unloads it
    fn unloadAll() void {
        lose();
        while (c.SDL_Vulkan_GetVkGetInstanceProcAddr() != null) c.SDL_Vulkan_UnloadLibrary();
        loaded = false;
    }
};

fn createDevice(win: *c.SDL_Window, debug: bool) ?*c.SDL_GPUDevice {
    const dev = c.SDL_CreateGPUDevice(shipped_formats, debug, null) orelse {
        eng.print("SDL_CreateGPUDevice failed: {s}\n", .{sdlError()});
        return null;
    };
    if (!c.SDL_ClaimWindowForGPUDevice(dev, win)) {
        eng.print("SDL_ClaimWindowForGPUDevice failed: {s}\n", .{sdlError()});
        c.SDL_DestroyGPUDevice(dev);
        return null;
    }
    return dev;
}

/// Create the device on `win` (a window created without SDL_WINDOW_OPENGL).
/// `multisample`: the samples of a pixel wanted (r_ext_multisample), for
/// smoother edges; fewer if the device can't.  `supersample`: the pixels drawn
/// for one of the window, in each direction (r_supersample)
pub fn init(win: *c.SDL_Window, debug: bool, swap_interval: i32, multisample: i32, coverage: bool, supersample: f32) bool {
    vulkan_helper.load();
    const dev = createDevice(win, debug) orelse again: {
        if (!vulkan_helper.loaded) return false;
        eng.print("GPU renderer: once more without {s}\n", .{vulkan_helper.name});
        vulkan_helper.unloadAll();
        break :again createDevice(win, debug) orelse return false;
    };
    device = dev;
    window = win;
    const supported = c.SDL_GetGPUShaderFormats(dev);
    shader_format = if (supported & c.SDL_GPU_SHADERFORMAT_SPIRV != 0)
        c.SDL_GPU_SHADERFORMAT_SPIRV
    else if (gpu_options.have_dxil and supported & c.SDL_GPU_SHADERFORMAT_DXIL != 0)
        c.SDL_GPU_SHADERFORMAT_DXIL
    else
        c.SDL_GPU_SHADERFORMAT_MSL;

    var mode: c.SDL_GPUPresentMode = c.SDL_GPU_PRESENTMODE_VSYNC;
    if (swap_interval == 0) {
        if (c.SDL_WindowSupportsGPUPresentMode(dev, win, c.SDL_GPU_PRESENTMODE_IMMEDIATE))
            mode = c.SDL_GPU_PRESENTMODE_IMMEDIATE
        else if (c.SDL_WindowSupportsGPUPresentMode(dev, win, c.SDL_GPU_PRESENTMODE_MAILBOX))
            mode = c.SDL_GPU_PRESENTMODE_MAILBOX;
    }
    // VSYNC + SDR is what the swapchain already has.  Under Wine, SDL's D3D12
    // backend rejects even SDR here ("Swapchain composition not supported")
    // and the present mode stays vsync; say so rather than fail silently.
    if (mode != c.SDL_GPU_PRESENTMODE_VSYNC and
        !c.SDL_SetGPUSwapchainParameters(dev, win, c.SDL_GPU_SWAPCHAINCOMPOSITION_SDR, mode))
        eng.print("GPU renderer: could not turn off vsync: {s}\n", .{sdlError()});

    if (!c.SDL_GPUTextureSupportsFormat(dev, depth_format, c.SDL_GPU_TEXTURETYPE_2D, c.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET))
        depth_format = c.SDL_GPU_TEXTUREFORMAT_D32_FLOAT_S8_UINT;
    scene_format = sceneFormat(dev);
    samples = sampleCount(dev, multisample);
    contrast = eng.Cvar_Get("r_contrast", "1", eng.CVAR_ARCHIVE);
    saturation = eng.Cvar_Get("r_saturation", "1", eng.CVAR_ARCHIVE);
    gamma = eng.Cvar_Get("r_gamma", "1", eng.CVAR_ARCHIVE);
    fast_gamma = eng.Cvar_Get("r_fastGamma", "0", eng.CVAR_ARCHIVE);
    for (&effect_cvars, effect_names) |*cv, name| cv.* = eng.Cvar_Get(name, "0", eng.CVAR_ARCHIVE);
    alpha_to_coverage = coverage and samples != c.SDL_GPU_SAMPLECOUNT_1;

    var pw: c_int = 0;
    var ph: c_int = 0;
    _ = c.SDL_GetWindowSizeInPixels(win, &pw, &ph);
    dims = .of(cast(u32, @max(pw, 1)), cast(u32, @max(ph, 1)), supersample, longest_target);
    if (dims.smaller()) {
        aside = .{ .dims = dims };
        dims.scene = dims.win;
    }
    sh_present_vert = createShader(shader_present_vert, c.SDL_GPU_SHADERSTAGE_VERTEX, 0, 0);
    var have_targets = createTargets();
    if (!have_targets and !dims.same()) {
        // the setting is kept: it must not stop the game from starting
        eng.print("GPU renderer: no room to draw at {d}x{d} (r_supersample): {s}\n", .{ dims.scene[0], dims.scene[1], sdlError() });
        releaseTargets();
        dims.scene = dims.win;
        have_targets = createTargets();
    }
    scene_fresh = true;
    scene_ahead = false;
    scene_behind = false;

    sh_q3_vert = createShader(shader_q3_vert, c.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1);
    sh_q3_frag = createShader(shader_q3_frag, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 3, 1);
    sh_q3_soft = createShader(shader_q3_soft, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 3, 1);
    sh_q3_solid = createShader(shader_q3_solid, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 3, 1);
    sh_q3_plain = createShader(shader_q3_plain, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 2, 1);
    sh_q3_layers = createShader(shader_q3_layers, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 2, 1);
    sh_q3_gamma = createShader(shader_q3_gamma, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 3, 1);
    sh_q3_plain_gamma = createShader(shader_q3_plain_gamma, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 2, 1);
    sh_q3_relief = createShader(shader_q3_relief, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 5, 1);
    sh_q3_relief_light = createShader(shader_q3_relief_light, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 5, 1);
    sh_clear_vert = createShader(shader_clear_vert, c.SDL_GPU_SHADERSTAGE_VERTEX, 0, 0);
    sh_clear_frag = createShader(shader_clear_frag, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 1);
    sh_present_frag = createShader(shader_present_frag, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 2, 1);
    ramp = createTexture(image_format, 256, 1, 1, c.SDL_GPU_TEXTUREUSAGE_SAMPLER);
    flat_ramp = createTexture(image_format, 256, 1, 1, c.SDL_GPU_TEXTUREUSAGE_SAMPLER);
    present_pipe = createFullPipeline(sh_present_frag, c.SDL_GetGPUSwapchainTextureFormat(dev, win), c.SDL_GPU_SAMPLECOUNT_1, .replace);
    present_sampler = createSampler(c.SDL_GPU_FILTER_LINEAR);
    ramp_sampler = createSampler(c.SDL_GPU_FILTER_NEAREST);

    white = createTexture(image_format, 1, 1, 1, c.SDL_GPU_TEXTUREUSAGE_SAMPLER);
    grains = createGrains();
    if (!have_targets or white == null or grains == null or sh_q3_vert == null or sh_q3_frag == null or sh_q3_soft == null or sh_q3_solid == null or sh_q3_plain == null or sh_q3_layers == null or
        sh_q3_gamma == null or sh_q3_plain_gamma == null or sh_q3_relief == null or sh_q3_relief_light == null or
        sh_clear_vert == null or sh_clear_frag == null or ramp == null or flat_ramp == null or present_pipe == null or
        present_sampler == null or ramp_sampler == null)
    {
        eng.print("GPU renderer: resource creation failed: {s}\n", .{sdlError()});
        shutdown();
        return false;
    }
    const px = [4]u8{ 255, 255, 255, 255 };
    uploadTexture(white.?, 0, 1, 1, &px, false);
    var ident: [256]u8 = undefined;
    for (&ident, 0..) |*v, i| v.* = cast(u8, i);
    setGamma(&ident, &ident, &ident);
    uploadRamp(flat_ramp.?, &ident, &ident, &ident);

    createSmall();
    seeTargets();
    const threaded = eng.Cvar_Get("r_gpuThread", "1", eng.CVAR_ARCHIVE | eng.CVAR_LATCH);
    if (eng.cvarInt(threaded) != 0 and 1 < std.Thread.getCpuCount() catch 1 and !helper.start(doLast))
        eng.print("GPU renderer: r_gpuThread doesn't work here\n", .{});
    if (!dims.same()) eng.print("GPU renderer: drawing at {d}x{d}, r_supersample\n", .{ dims.scene[0], dims.scene[1] });
    if (aside) |*a| eng.print("GPU renderer: drawing the world at {d}x{d}, r_supersample\n", .{ a.dims.scene[0], a.dims.scene[1] });
    eng.print("GPU renderer: {s}, {d}x{d}, depth {s}, {d} sample{s}\n", .{
        driverName(),                                                                         dims.win[0],           dims.win[1],
        if (depth_format == c.SDL_GPU_TEXTUREFORMAT_D24_UNORM_S8_UINT) "D24S8" else "D32FS8", sampleNumber(samples), if (samples == c.SDL_GPU_SAMPLECOUNT_1) "" else "s",
    });
    return true;
}

pub fn shutdown() void {
    const dev = device orelse return;
    // (what wasn't drawn or shown yet won't be)
    helper.stop();
    sayTrouble();
    if (eng.cvarInt(eng.Cvar_Get("r_rhiStats", "0", 0)) != 0) {
        eng.print("GPU renderer: {d} of {d} frames went straight into the window\n", .{ straight.count, straight.frames });
        if (vulkan_helper.counts) |get| {
            var n: [2]u32 = undefined;
            get(&n);
            eng.print("GPU renderer: {d} uploads were drawn from where they were written, {d} astray\n", .{ n[0], n[1] });
        }
        eng.print("GPU renderer: {d} draws were joined to the one before\n", .{draws_joined});
        eng.print("GPU renderer: the helper had {d}, after {d} changes\n", .{ tally.frames[1], tally.changes });
        for (tally.frames, tally.work, tally.waited, [_][]const u8{ "without", "with" }) |n, work, waited, name| if (n != 0)
            eng.print("GPU renderer: {s} it {d} us of work, {d} us of waiting a frame\n", .{ name, work / n / 1000, waited / n / 1000 });
    }
    _ = c.SDL_WaitForGPUIdle(dev);
    card.forget();
    card = .{};
    useSmall(false);
    probes.deinit();
    releaseSmall();
    aside = null;
    releaseImages();
    var sit = samplers.valueIterator();
    while (sit.next()) |s| c.SDL_ReleaseGPUSampler(dev, s.*);
    samplers.clearAndFree(gpa);
    releasePasses();
    pipelines.clearAndFree(gpa);
    flat_pipelines.clearAndFree(gpa);
    if (present_pipe) |p| c.SDL_ReleaseGPUGraphicsPipeline(dev, p);
    present_pipe = null;
    if (shot_pipe) |p| c.SDL_ReleaseGPUGraphicsPipeline(dev, p);
    shot_pipe = null;
    for ([_]*?*c.SDL_GPUSampler{ &present_sampler, &ramp_sampler }) |sp| {
        if (sp.*) |x| c.SDL_ReleaseGPUSampler(dev, x);
        sp.* = null;
    }
    for ([_]*?*c.SDL_GPUShader{ &sh_q3_vert, &sh_q3_frag, &sh_q3_soft, &sh_q3_solid, &sh_q3_plain, &sh_q3_layers, &sh_q3_gamma, &sh_q3_plain_gamma, &sh_q3_relief, &sh_q3_relief_light, &sh_clear_vert, &sh_clear_frag, &sh_present_vert, &sh_present_frag }) |s| {
        if (s.*) |x| c.SDL_ReleaseGPUShader(dev, x);
        s.* = null;
    }
    releaseTargets();
    for ([_]*?*c.SDL_GPUTexture{ &white, &grains, &ramp, &flat_ramp }) |t| {
        if (t.*) |x| c.SDL_ReleaseGPUTexture(dev, x);
        t.* = null;
    }
    for ([_]From{ .map, .models }) |what| releaseStored(what);
    if (vbuf) |b| c.SDL_ReleaseGPUBuffer(dev, b);
    if (ibuf) |b| c.SDL_ReleaseGPUBuffer(dev, b);
    vbuf = null;
    ibuf = null;
    vbuf_cap = 0;
    ibuf_cap = 0;
    own_parcel.deinit();
    straight.frame.deinit();
    straight = .{};
    for (&frames) |*f| {
        for (&f.parcels) |*p| p.deinit();
        f.len = 0;
    }
    rec = &next.parcels[0];
    shadow_count = 0;
    cur_view = null;
    if (window) |w| c.SDL_ReleaseWindowFromGPUDevice(dev, w);
    c.SDL_DestroyGPUDevice(dev);
    vulkan_helper.unload();
    device = null;
    blocks_ready = null; // (the next can be another card, or driver)
    window = null;
}

/// What is drawn into, of the scene's size
fn createTargets() bool {
    scene = createTexture(scene_format, dims.scene[0], dims.scene[1], 1, c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER);
    depth_read = samples == c.SDL_GPU_SAMPLECOUNT_1 and std.mem.eql(u8, std.mem.span(driverName()), "vulkan") and
        c.SDL_GPUTextureSupportsFormat(device, depth_format, c.SDL_GPU_TEXTURETYPE_2D, c.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER);
    depth = createTarget(depth_format, c.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET | if (depth_read) c.SDL_GPU_TEXTUREUSAGE_SAMPLER else 0);
    if (scene == null or depth == null) return false;
    if (samples != c.SDL_GPU_SAMPLECOUNT_1) {
        scene_ms = createTarget(scene_format, c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET);
        if (scene_ms == null or !createSmoothed()) return false;
        if (spread_pipe == null) {
            const frag = createShader(shader_spread, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
            defer c.SDL_ReleaseGPUShader(device, frag);
            spread_pipe = createFullPipeline(frag, scene_format, samples, .first) orelse return false;
        }
    }
    return true;
}

fn releaseTargets() void {
    for ([_]*?*c.SDL_GPUTexture{ &scene, &scene_ms, &depth, &shot, &probe_tex, &probe_ms, &smoothed }) |t| {
        if (t.*) |x| c.SDL_ReleaseGPUTexture(device, x);
        t.* = null;
    }
    if (spread_pipe) |p| c.SDL_ReleaseGPUGraphicsPipeline(device, p);
    spread_pipe = null;
}

/// The small targets, and what brings them onto the window's.  Without room for
/// them the setting is kept, and the world drawn as large as the window
fn createSmall() void {
    if (aside == null) return;
    swapTargets();
    const made = createTargets();
    swapTargets();
    if (made) {
        if (createShader(shader_enlarge, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1)) |frag| {
            defer c.SDL_ReleaseGPUShader(device, frag);
            enlarger = createFullPipeline(frag, scene_format, c.SDL_GPU_SAMPLECOUNT_1, .replace);
        }
        if (enlarger != null) return;
    }
    eng.print("GPU renderer: r_supersample below 1 doesn't work here: {s}\n", .{sdlError()});
    releaseSmall();
    aside = null;
}

fn releaseSmall() void {
    if (enlarger) |p| c.SDL_ReleaseGPUGraphicsPipeline(device, p);
    enlarger = null;
    const a = if (aside) |*x| x else return;
    for ([_]?*c.SDL_GPUTexture{ a.scene, a.scene_ms, a.depth, a.probe_tex, a.probe_ms, a.smoothed }) |t| {
        if (t) |x| c.SDL_ReleaseGPUTexture(device, x);
    }
    aside = .{ .dims = a.dims };
}

fn swapTargets() void {
    const a = if (aside) |*x| x else return;
    const Texture = ?*c.SDL_GPUTexture;
    std.mem.swap(Texture, &scene, &a.scene);
    std.mem.swap(Texture, &scene_ms, &a.scene_ms);
    std.mem.swap(Texture, &depth, &a.depth);
    std.mem.swap(Texture, &probe_tex, &a.probe_tex);
    std.mem.swap(Texture, &probe_ms, &a.probe_ms);
    std.mem.swap(Texture, &smoothed, &a.smoothed);
    std.mem.swap(Size, &dims, &a.dims);
    std.mem.swap(bool, &scene_fresh, &a.fresh);
    std.mem.swap(bool, &scene_ahead, &a.ahead);
    std.mem.swap(bool, &scene_behind, &a.behind);
}

/// Goes on in the small targets, or in the window's
fn useSmall(small: bool) void {
    if (aside == null or in_small == small) return;
    flush();
    swapTargets();
    in_small = small;
    // what was drawn small isn't needed again: the next view starts from black,
    // which is less to read than what was there
    if (!small) aside.?.fresh = true;
}

/// A view of the world begins: with r_supersample below 1 it is drawn small,
/// until UrtGpu_Enlarge.  Whether it is
export fn UrtGpu_EnterSmall() c_int {
    if (device == null or aside == null) return 0;
    recordSmall(true);
    return 1;
}

/// The view that was drawn small, in this part of the window (GL window
/// coordinates), as large as it's seen; what is drawn next is so too
export fn UrtGpu_Enlarge(x: c_int, y: c_int, w: c_int, h: c_int) void {
    if (device == null or !rec_small) return;
    put(.{ .enlarge = .{ .x = x, .y = y, .w = w, .h = h } });
    std.mem.swap(Size, &rec_dims, &rec_aside);
    rec_small = false;
}

fn enlarge(a: Area) void {
    const dev = device orelse return;
    if (!in_small) return;
    flush();
    const from = scene;
    const from_size = dims.scene;
    const from_view = dims.rect(.{ .x = a.x, .y = a.y, .w = a.w, .h = a.h });
    const nothing = scene_fresh;
    useSmall(false);
    const view = dims.rect(.{ .x = a.x, .y = a.y, .w = a.w, .h = a.h });
    const part = clampRect(view.x, view.y, view.w, view.h);
    if (nothing or part.w <= 0 or part.h <= 0 or from_view.w <= 0 or from_view.h <= 0) return;

    const cb = c.SDL_AcquireGPUCommandBuffer(dev) orelse return;
    var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    target.texture = scene;
    // (the 3D pictures among the 2D ones clear the depths themselves)
    target.load_op = loadOp(scene_fresh or scene_shown);
    target.clear_color = .{ .r = 0, .g = 0, .b = 0, .a = 1 };
    target.store_op = c.SDL_GPU_STOREOP_STORE;
    scene_ahead = samples != c.SDL_GPU_SAMPLECOUNT_1;
    scene_fresh = false;
    scene_shown = false;
    const corner = [2]i32{ from_view.x + from_view.w, from_view.y + from_view.h };
    c.SDL_PushGPUFragmentUniformData(cb, 0, &EnlargeUniforms{
        .from = .{ cast(f32, from_view.x), cast(f32, from_view.y), cast(f32, corner[0]), cast(f32, corner[1]) },
        .to = .{ cast(f32, view.x), cast(f32, view.y) },
        .ratio = .{ cast(f32, from_view.w) / cast(f32, view.w), cast(f32, from_view.h) / cast(f32, view.h) },
        .texel = texelOf(from_size),
    }, @sizeOf(EnlargeUniforms));
    smoothPass(cb, enlarger, &target, part, &.{.{ .texture = from, .sampler = present_sampler }});
    card.submit(cb);
}

/// Whether what is drawn next uses the alpha of what was drawn before it: ten
/// bits a colour leave two for that, too few, so that it takes eight of each.
/// What is in the scene is lost if that changes.
export fn UrtGpu_KeepAlpha(keep: c_int) void {
    const dev = device orelse return;
    keep_alpha = keep != 0;
    // (the window's has eight bits of alpha too)
    if (scene_format == windowFormat(dev)) return;
    setSceneFormat(if (keep_alpha) image_format else sceneFormat(dev));
}

/// The format of the window's images, if the scene can have it too
fn windowFormat(dev: *c.SDL_GPUDevice) ?c.SDL_GPUTextureFormat {
    const format = c.SDL_GetGPUSwapchainTextureFormat(dev, window);
    if (format != image_format and format != c.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM) return null;
    return if (c.SDL_GPUTextureSupportsFormat(dev, format, c.SDL_GPU_TEXTURETYPE_2D, scene_usage)) format else null;
}

/// Whether the picture is seen just as it is drawn, but for r_gamma
fn untouched() bool {
    return samples == c.SDL_GPU_SAMPLECOUNT_1 and dims.same() and aside == null and
        setting(contrast, 0.5, 2) == 1 and setting(saturation, 0, 2) == 1;
}

/// And with it
fn unchanged() bool {
    return untouched() and (ramp_same or by_surface != 1);
}

/// What by_surface should be if the scene has the window's format
fn wantedBySurface() f32 {
    if (eng.cvarFloat(fast_gamma) == 0 or !untouched()) return 1;
    for (effect_cvars) |cv| if (0 < eng.cvarFloat(cv)) return 1;
    return ramp_exponent;
}

/// Between frames: how the next one is drawn
fn chooseGamma() void {
    const dev = device orelse return;
    var wanted = wantedBySurface();
    // (else there is nothing to gain)
    if (wanted != 1 and scene_format != windowFormat(dev)) wanted = 1;
    if (wanted == by_surface or rec.cmds.items.len != 0) return;
    catchUp();
    by_surface = wanted;
}

/// Whether frames go straight into the window if the helper doesn't have them
fn couldGoStraight() bool {
    const dev = device orelse return false;
    return straight.by_scene == 0 and unchanged() and scene_format == windowFormat(dev);
}

/// Whether what is recorded, the whole frame, is drawn into the window's image
fn goesStraight(dev: *c.SDL_GPUDevice) bool {
    if (0 < straight.by_scene) {
        straight.by_scene -= 1;
        return false;
    }
    // (a job, or something drawn already, needs the scene)
    return next.len == 0 and (scene_fresh or scene_shown) and rec.cmds.items.len != 0 and
        rec.shadow_cmds.items.len == 0 and unchanged() and scene_format == windowFormat(dev);
}

fn setSceneFormat(format: c.SDL_GPUTextureFormat) void {
    const dev = device orelse return;
    if (format == scene_format) return;
    eng.print("GPU renderer: {s} bits a colour for this map\n", .{if (format == c.SDL_GPU_TEXTUREFORMAT_R10G10B10A2_UNORM) "10" else "8"});
    straight.forget();
    settle();
    useSmall(false);
    defer seeTargets();
    _ = c.SDL_WaitForGPUIdle(dev);
    releasePasses();
    releaseTargets();
    releaseSmall();
    const before = scene_format;
    scene_format = format;
    if (!createTargets()) {
        eng.print("GPU renderer: no room for other targets: {s}\n", .{sdlError()});
        releaseTargets();
        scene_format = before;
        if (!createTargets()) eng.print("GPU renderer: no targets: {s}\n", .{sdlError()});
    }
    createSmall();
    scene_fresh = true;
    scene_ahead = false;
    scene_behind = false;
}

/// All that is made on first use and draws into the scene, or is as large
fn releasePasses() void {
    for ([_]*@TypeOf(pipelines){ &pipelines, &flat_pipelines }) |made| {
        var it = made.valueIterator();
        while (it.next()) |p| c.SDL_ReleaseGPUGraphicsPipeline(device, p.*);
        made.clearRetainingCapacity();
    }
    releaseSmaa();
    releaseBloom();
    releaseShafts();
    releaseOcclusion();
    releaseShine();
    releaseShadows();
    if (all_depths) |x| c.SDL_ReleaseGPUTexture(device, x);
    all_depths = null;
    releaseDepths();
    for ([_]*Fxaa{ &fxaa, &sharpener }) |x| {
        if (x.pipe) |p| c.SDL_ReleaseGPUGraphicsPipeline(device, p);
        x.* = .{};
    }
    if (smoothed) |t| c.SDL_ReleaseGPUTexture(device, t);
    smoothed = null;
}

/// Finish the frame: replay what was recorded, then present.
pub fn endFrame() void {
    const dev = device orelse return;
    defer chooseGamma();
    recordSmall(false);
    straight.frames +%= 1;
    if (helper.running() and overlap.on) {
        put(.draw);
        presentLast();
        std.mem.swap(*Frame, &next, &last);
        rec = &next.parcels[0];
        helper.give();
        return;
    }
    presentLast();
    if (goesStraight(dev)) return endStraight(dev);
    const start = c.SDL_GetTicksNS();
    catchUp();
    // the scene and the present go out in one submission
    const cb = c.SDL_AcquireGPUCommandBuffer(dev) orelse return;
    play = rec;
    encode(cb, null, null);
    play = &own_parcel;
    cur_view = null;
    sayTrouble();
    last_work = c.SDL_GetTicksNS() - start;
    present(cb);
}

/// The same without the scene, if the window has an image of its size
fn endStraight(dev: *c.SDL_GPUDevice) void {
    const cb = c.SDL_AcquireGPUCommandBuffer(dev) orelse return;
    const image = windowImage(cb);
    const start = c.SDL_GetTicksNS();
    const fits = image.tex != null and std.mem.eql(u32, &image.size, &dims.scene);
    play = rec;
    if (fits) {
        // what is in `frame` is no longer needed; what is recorded goes there
        std.mem.swap(Parcel, rec, &straight.frame);
        rec.clear();
        play = &straight.frame;
        const kept = scene;
        scene = image.tex;
        record(cb, null, null);
        scene = kept;
    } else encode(cb, null, null);
    play = &own_parcel;
    cur_view = null;
    sayTrouble();
    if (!fits) if (image.tex) |to| finish(cb, present_pipe, to);
    straight.last = fits;
    if (fits) straight.count +%= 1;
    scene_shown = true;
    last_work = c.SDL_GetTicksNS() - start;
    card.submitLast(cb);
    if (image.tex != null) pile.clear();
}

/// The last frame into the scene, if it went straight into the window
fn drawStraightAgain() void {
    if (!straight.last or next.len != 0 or rec.cmds.items.len != 0 or !scene_shown) return;
    straight.last = false;
    play = &straight.frame;
    flush();
    play = &own_parcel;
    scene_shown = true;
}

/// The frame that the helper has, once it is done
fn presentLast() void {
    if (!helper.given) return;
    const start = c.SDL_GetTicksNS();
    helper.wait();
    idle += c.SDL_GetTicksNS() - start;
    waited_all += c.SDL_GetTicksNS() - start;
    sayTrouble();
    present(c.SDL_AcquireGPUCommandBuffer(device) orelse return);
}

/// The same if it is done by now
pub fn presentIfDone() void {
    if (helper.given and helper.done()) presentLast();
}

/// Waits for so long, but presents in between if there is something to
pub fn wait(msec: i32) void {
    const start = c.SDL_GetTicksNS();
    const whole = cast(u64, msec) * std.time.ns_per_ms;
    if (helper.given) {
        const done = helper.waitFor(msec);
        idle += c.SDL_GetTicksNS() - start;
        if (!done) return;
        sayTrouble();
        if (c.SDL_AcquireGPUCommandBuffer(device)) |cb| present(cb);
    }
    const gone = c.SDL_GetTicksNS() - start;
    if (whole <= gone) return;
    card.sleep(whole - gone);
    idle += whole - gone;
}

/// How long the card works on a frame, for src/client/fpslog.zig: from when it
/// is first given some of it until its fence is signalled, which is looked for
/// while the main thread has nothing to do.  Not known of a frame that was over
/// at another time, or for which it had to finish the one before.
const Card = struct {
    /// how often it is looked for, and how late that may be
    const every = 100 * std.time.ns_per_us;
    const latest = 4 * every;

    wanted: bool = false,
    /// when it got the first of the frame that is drawn now
    first: u64 = 0,
    // the one before, while it is at it
    fence: ?*c.SDL_GPUFence = null,
    began: u64 = 0,
    looked: u64 = 0,
    /// the last that is known, until it is asked for
    taken: u64 = 0,

    /// (also on the helper's thread, which the main thread waits for before
    /// it shows the frame)
    fn submit(x: *Card, cb: *c.SDL_GPUCommandBuffer) void {
        _ = c.SDL_SubmitGPUCommandBuffer(cb);
        if (x.wanted and x.first == 0) x.first = c.SDL_GetTicksNS();
    }

    fn submitLast(x: *Card, cb: *c.SDL_GPUCommandBuffer) void {
        defer x.first = 0;
        x.look();
        if (!x.wanted or x.fence != null) return x.submit(cb);
        x.fence = c.SDL_SubmitGPUCommandBufferAndAcquireFence(cb);
        x.looked = c.SDL_GetTicksNS();
        x.began = if (x.first == 0) x.looked else x.first;
    }

    fn look(x: *Card) void {
        const fence = x.fence orelse return;
        const now = c.SDL_GetTicksNS();
        if (c.SDL_QueryGPUFence(device, fence)) {
            if (now - x.looked < latest) x.taken = now - x.began;
            x.forget();
        }
        x.looked = now;
    }

    fn forget(x: *Card) void {
        if (x.fence) |f| c.SDL_ReleaseGPUFence(device, f);
        x.fence = null;
    }

    fn sleep(x: *Card, ns: u64) void {
        const until = c.SDL_GetTicksNS() + ns;
        x.look();
        while (x.fence != null) {
            const now = c.SDL_GetTicksNS();
            if (until <= now) return;
            c.SDL_DelayNS(@min(every, until - now));
            x.look();
        }
        c.SDL_DelayNS(until -| c.SDL_GetTicksNS());
    }
};

/// How long the card took for a frame, in nanoseconds, 0 if there is no new one.
/// `wanted`: whether to go on
export fn UrtGpu_CardTime(wanted: c_int) u64 {
    if (device == null) return 0;
    card.wanted = wanted != 0;
    if (!card.wanted) card.forget();
    defer card.taken = 0;
    return card.taken;
}

/// A clock for src/client/graph.zig that runs while the main thread waits for what
/// draws, in nanoseconds
export fn UrtGpu_Waited() u64 {
    return waited_all;
}

const WindowImage = struct { tex: ?*c.SDL_GPUTexture = null, size: [2]u32 = .{ 0, 0 } };

/// Where the window's next picture goes, once the card has caught up; none if
/// it is minimised.  Only on the main thread, and only for this command buffer
fn windowImage(cb: *c.SDL_GPUCommandBuffer) WindowImage {
    var image: WindowImage = .{};
    const start = c.SDL_GetTicksNS();
    const got = c.SDL_WaitAndAcquireGPUSwapchainTexture(cb, window, &image.tex, &image.size[0], &image.size[1]);
    const waited = c.SDL_GetTicksNS() - start;
    waited_all += waited;
    const on = helper.running() and overlap.on;
    tally.frames[@intFromBool(on)] += 1;
    tally.work[@intFromBool(on)] += last_work;
    tally.waited[@intFromBool(on)] += waited;
    const now = start + waited;
    overlap.saw(.{ .work = last_work, .waited = waited, .idle = idle, .whole = now -| last_image, .straight = couldGoStraight() });
    last_image = now;
    idle = 0;
    tally.changes += @intFromBool(on != (helper.running() and overlap.on));
    return if (got) image else .{};
}

/// The scene in the window
fn present(cb: *c.SDL_GPUCommandBuffer) void {
    const image = windowImage(cb);
    if (image.tex) |to| finish(cb, present_pipe, to);
    straight.last = false;
    scene_shown = true;
    card.submitLast(cb);
    if (image.tex != null) pile.clear();
}

/// r_contrast and r_saturation: 1 leaves the picture as it is
var contrast: ?*eng.Cvar = null;
var saturation: ?*eng.Cvar = null;

fn setting(cv: ?*eng.Cvar, least: f32, most: f32) f32 {
    const v = eng.cvarFloat(cv);
    return if (std.math.isNan(v)) 1 else std.math.clamp(v, least, most);
}

/// The scene as it's seen: through the gamma ramps, with the contrast and the
/// colours wanted, in eight bits a colour.  At up to two by two of its pixels
/// for one, the linear filter is their average
fn finish(cb: *c.SDL_GPUCommandBuffer, pipe: ?*c.SDL_GPUGraphicsPipeline, to: *c.SDL_GPUTexture) void {
    average(cb);
    const look = [4]f32{ setting(contrast, 0.5, 2) - 1, setting(saturation, 0, 2), 0, 0 };
    c.SDL_PushGPUFragmentUniformData(cb, 0, &look, @sizeOf([4]f32));
    var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    target.texture = to;
    target.load_op = c.SDL_GPU_LOADOP_DONT_CARE;
    target.store_op = c.SDL_GPU_STOREOP_STORE;
    smoothPass(cb, pipe, &target, null, &.{
        .{ .texture = scene, .sampler = present_sampler },
        .{ .texture = if (scene_level) flat_ramp else ramp, .sampler = present_sampler },
    });
}

/// GLimp_SetGamma: the engine's 256-entry ramps (r_gamma, overbright bits),
/// applied when the scene is presented or read.
pub fn setGamma(red: [*]const u8, green: [*]const u8, blue: [*]const u8) void {
    const t = ramp orelse return;
    catchUp();
    uploadRamp(t, red, green, blue);
    ramp_same = for (0..256) |i| {
        if (red[i] != i or green[i] != i or blue[i] != i) break false;
    } else true;
    ramp_exponent = surface_gamma.exponent(eng.cvarFloat(gamma), .{ red, green, blue });
    chooseGamma();
}

fn uploadRamp(t: *c.SDL_GPUTexture, red: [*]const u8, green: [*]const u8, blue: [*]const u8) void {
    var px: [256 * 4]u8 = undefined;
    for (0..256) |i| {
        px[i * 4 + 0] = red[i];
        px[i * 4 + 1] = green[i];
        px[i * 4 + 2] = blue[i];
        px[i * 4 + 3] = 255;
    }
    uploadTexture(t, 0, 256, 1, &px, false);
}

fn createSampler(filter: c.SDL_GPUFilter) ?*c.SDL_GPUSampler {
    var info = std.mem.zeroes(c.SDL_GPUSamplerCreateInfo);
    info.min_filter = filter;
    info.mag_filter = filter;
    info.mipmap_mode = c.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST;
    info.address_mode_u = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
    info.address_mode_v = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
    info.address_mode_w = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
    info.max_lod = 1000; // (no level is read that isn't asked for)
    return c.SDL_CreateGPUSampler(device, &info);
}

/// How what is drawn over a whole target goes with what is there: takes its
/// place, is added, or is added the less the brighter that is, so that bright
/// parts keep their detail; or takes its place behind what is in the depth buffer,
/// or as the first of a pass that has one, or as if part of it had been cleared
const Over = enum { replace, add, screen, multiply, least, behind, cover, first, clear };

fn createFullPipeline(frag: ?*c.SDL_GPUShader, format: c.SDL_GPUTextureFormat, count: c.SDL_GPUSampleCount, over: Over) ?*c.SDL_GPUGraphicsPipeline {
    var ct = std.mem.zeroes(c.SDL_GPUColorTargetDescription);
    ct.format = format;
    if (over != .replace and over != .behind and over != .first and over != .clear) ct.blend_state = .{
        .enable_blend = true,
        .src_color_blendfactor = switch (over) {
            .screen => c.SDL_GPU_BLENDFACTOR_ONE_MINUS_DST_COLOR,
            .multiply => c.SDL_GPU_BLENDFACTOR_DST_COLOR,
            else => c.SDL_GPU_BLENDFACTOR_ONE,
        },
        .dst_color_blendfactor = switch (over) {
            .multiply => c.SDL_GPU_BLENDFACTOR_ZERO,
            .cover => c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            else => c.SDL_GPU_BLENDFACTOR_ONE,
        },
        .color_blend_op = if (over == .least) c.SDL_GPU_BLENDOP_MIN else c.SDL_GPU_BLENDOP_ADD,
        .src_alpha_blendfactor = if (over == .multiply or over == .cover) c.SDL_GPU_BLENDFACTOR_ZERO else c.SDL_GPU_BLENDFACTOR_ONE,
        .dst_alpha_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE,
        .alpha_blend_op = c.SDL_GPU_BLENDOP_ADD,
    };
    var info = std.mem.zeroes(c.SDL_GPUGraphicsPipelineCreateInfo);
    info.vertex_shader = sh_present_vert;
    info.fragment_shader = frag;
    info.primitive_type = c.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST;
    info.rasterizer_state.fill_mode = c.SDL_GPU_FILLMODE_FILL;
    info.rasterizer_state.cull_mode = c.SDL_GPU_CULLMODE_NONE;
    info.multisample_state.sample_count = count;
    info.target_info = .{ .color_target_descriptions = &ct, .num_color_targets = 1 };
    if (over == .behind or over == .first or over == .clear) {
        info.depth_stencil_state.enable_depth_test = over != .first;
        info.depth_stencil_state.enable_depth_write = over == .clear;
        info.depth_stencil_state.compare_op = if (over == .clear) c.SDL_GPU_COMPAREOP_ALWAYS else c.SDL_GPU_COMPAREOP_LESS_OR_EQUAL;
        info.target_info.depth_stencil_format = depth_format;
        info.target_info.has_depth_stencil_target = true;
    }
    if (sh_present_vert == null or frag == null) return null;
    return c.SDL_CreateGPUGraphicsPipeline(device, &info);
}

/// The graphics card, as its driver calls it
pub fn cardName() [*:0]const u8 {
    const dev = device orelse return "";
    return c.SDL_GetStringProperty(c.SDL_GetGPUDeviceProperties(dev), c.SDL_PROP_GPU_DEVICE_NAME_STRING, "") orelse "";
}

pub fn driverName() [*:0]const u8 {
    const dev = device orelse return "none";
    return eng.cstr(c.SDL_GetGPUDeviceDriver(dev), "?");
}

// ---- resources ----------------------------------------------------------------

fn createTexture(format: c.SDL_GPUTextureFormat, w: u32, h: u32, levels: u32, usage: c.SDL_GPUTextureUsageFlags) ?*c.SDL_GPUTexture {
    var info = std.mem.zeroes(c.SDL_GPUTextureCreateInfo);
    info.type = c.SDL_GPU_TEXTURETYPE_2D;
    info.format = format;
    info.usage = usage;
    info.width = w;
    info.height = h;
    info.layer_count_or_depth = 1;
    info.num_levels = levels;
    info.sample_count = c.SDL_GPU_SAMPLECOUNT_1;
    pile.add(0); // SDL has the card prepare it
    return c.SDL_CreateGPUTexture(device, &info);
}

/// What is drawn into, with the samples of a pixel
fn createTarget(format: c.SDL_GPUTextureFormat, usage: c.SDL_GPUTextureUsageFlags) ?*c.SDL_GPUTexture {
    var info = std.mem.zeroes(c.SDL_GPUTextureCreateInfo);
    info.type = c.SDL_GPU_TEXTURETYPE_2D;
    info.format = format;
    info.usage = usage;
    info.width = dims.scene[0];
    info.height = dims.scene[1];
    info.layer_count_or_depth = 1;
    info.num_levels = 1;
    info.sample_count = samples;
    return c.SDL_CreateGPUTexture(device, &info);
}

fn sampleNumber(count: c.SDL_GPUSampleCount) u32 {
    return @as(u32, 1) << @intCast(count);
}

/// Ten bits a colour, if that doesn't cost samples
fn sceneFormat(dev: *c.SDL_GPUDevice) c.SDL_GPUTextureFormat {
    const ten = c.SDL_GPU_TEXTUREFORMAT_R10G10B10A2_UNORM;
    if (!c.SDL_GPUTextureSupportsFormat(dev, ten, c.SDL_GPU_TEXTURETYPE_2D, scene_usage)) return image_format;
    for ([_]c.SDL_GPUSampleCount{ c.SDL_GPU_SAMPLECOUNT_8, c.SDL_GPU_SAMPLECOUNT_4, c.SDL_GPU_SAMPLECOUNT_2 }) |count| {
        if (c.SDL_GPUTextureSupportsSampleCount(dev, image_format, count) and
            !c.SDL_GPUTextureSupportsSampleCount(dev, ten, count)) return image_format;
    }
    return ten;
}

/// The most samples, up to those wanted, that the colour and the depth
/// buffers can both have
fn sampleCount(dev: *c.SDL_GPUDevice, wanted: i32) c.SDL_GPUSampleCount {
    if (wanted <= 1) return c.SDL_GPU_SAMPLECOUNT_1;
    for ([_]c.SDL_GPUSampleCount{ c.SDL_GPU_SAMPLECOUNT_8, c.SDL_GPU_SAMPLECOUNT_4, c.SDL_GPU_SAMPLECOUNT_2 }) |count| {
        if (wanted < sampleNumber(count)) continue;
        if (c.SDL_GPUTextureSupportsSampleCount(dev, scene_format, count) and
            c.SDL_GPUTextureSupportsSampleCount(dev, depth_format, count))
        {
            if (sampleNumber(count) != wanted) {
                const why = if (wanted == 2 or wanted == 4 or wanted == 8) "the device can't" else "it can be 2, 4 or 8";
                eng.print("GPU renderer: {d} samples a pixel instead of {d}: {s}\n", .{ sampleNumber(count), wanted, why });
            }
            return count;
        }
    }
    eng.print("GPU renderer: no multisampling: the device can't\n", .{});
    return c.SDL_GPU_SAMPLECOUNT_1;
}

fn createShader(sc: ShaderCode, stage: c.SDL_GPUShaderStage, num_samplers: u32, num_uniforms: u32) ?*c.SDL_GPUShader {
    const code = sc.code(shader_format);
    var info = std.mem.zeroes(c.SDL_GPUShaderCreateInfo);
    info.code_size = code.len;
    info.code = code.ptr;
    info.entrypoint = sc.entry;
    info.format = shader_format;
    info.stage = stage;
    info.num_samplers = num_samplers;
    info.num_uniform_buffers = num_uniforms;
    return c.SDL_CreateGPUShader(device, &info);
}

/// Upload one level (or a sub-rectangle at 0,0) right away, on its own
/// command buffer.  RGB images get alpha forced to 255, as GL does for RGB
/// internal formats.
fn uploadTexture(tex: *c.SDL_GPUTexture, level: u32, w: u32, h: u32, rgba: [*]const u8, rgb_only: bool) void {
    const dev = device orelse return;
    const size = w * h * 4;
    var tinfo = std.mem.zeroes(c.SDL_GPUTransferBufferCreateInfo);
    tinfo.usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD;
    tinfo.size = size;
    const tb = c.SDL_CreateGPUTransferBuffer(dev, &tinfo) orelse return;
    defer c.SDL_ReleaseGPUTransferBuffer(dev, tb);
    const map: [*]u8 = @ptrCast(c.SDL_MapGPUTransferBuffer(dev, tb, false) orelse return);
    @memcpy(map[0..size], rgba[0..size]);
    if (rgb_only) {
        var i: u32 = 3;
        while (i < size) : (i += 4) map[i] = 255;
    }
    c.SDL_UnmapGPUTransferBuffer(dev, tb);
    sendLevel(tex, level, w, h, tb, size);
}

fn sendLevel(tex: *c.SDL_GPUTexture, level: u32, w: u32, h: u32, tb: *c.SDL_GPUTransferBuffer, size: u32) void {
    const cb = c.SDL_AcquireGPUCommandBuffer(device) orelse return;
    const copy = c.SDL_BeginGPUCopyPass(cb);
    var src = std.mem.zeroes(c.SDL_GPUTextureTransferInfo);
    src.transfer_buffer = tb;
    var dst = std.mem.zeroes(c.SDL_GPUTextureRegion);
    dst.texture = tex;
    dst.mip_level = level;
    dst.w = w;
    dst.h = h;
    dst.d = 1;
    c.SDL_UploadToGPUTexture(copy, &src, &dst, false);
    c.SDL_EndGPUCopyPass(copy);
    submitUpload(cb, size);
}

fn submitUpload(cb: *c.SDL_GPUCommandBuffer, bytes: u32) void {
    if (!c.SDL_SubmitGPUCommandBuffer(cb)) eng.print("GPU renderer: an upload failed: {s}\n", .{sdlError()});
    pile.add(bytes);
    if (!pile.high()) return;
    _ = c.SDL_WaitForGPUIdle(device);
    pile.clear();
}

/// Whether the next pictures are kept in blocks (blocks.zig), if they can be
var in_blocks = false;
var blocks_ready: ?bool = null;
var packed_images: struct { count: u32 = 0, from: u64 = 0, to: u64 = 0, ns: u64 = 0 } = .{};

export fn UrtGpu_ImageBlocks(on: c_int) void {
    in_blocks = on != 0;
}

fn blockFormat(alpha: bool) c.SDL_GPUTextureFormat {
    return if (alpha) c.SDL_GPU_TEXTUREFORMAT_BC3_RGBA_UNORM else c.SDL_GPU_TEXTUREFORMAT_BC1_RGBA_UNORM;
}

fn blocksWork() bool {
    if (blocks_ready == null) {
        blocks_ready = for ([_]bool{ false, true }) |alpha| {
            if (!c.SDL_GPUTextureSupportsFormat(device, blockFormat(alpha), c.SDL_GPU_TEXTURETYPE_2D, c.SDL_GPU_TEXTUREUSAGE_SAMPLER)) break false;
        } else true;
        if (!blocks_ready.?) eng.print("GPU renderer: r_compressTextures 0: the device can't\n", .{});
    }
    return blocks_ready.?;
}

/// uploadTexture for a texture in blocks
fn uploadBlocks(tex: *c.SDL_GPUTexture, level: u32, w: u32, h: u32, rgba: [*]const u8, alpha: bool) void {
    const dev = device orelse return;
    const bytes = cast(u32, blocks.size(w, h, alpha));
    var tinfo = std.mem.zeroes(c.SDL_GPUTransferBufferCreateInfo);
    tinfo.usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD;
    tinfo.size = bytes;
    const tb = c.SDL_CreateGPUTransferBuffer(dev, &tinfo) orelse return;
    defer c.SDL_ReleaseGPUTransferBuffer(dev, tb);
    const map: [*]u8 = @ptrCast(c.SDL_MapGPUTransferBuffer(dev, tb, false) orelse return);
    const start = c.SDL_GetTicksNS();
    blocks.encode(map[0..bytes], rgba, w, h, alpha);
    packed_images.ns += c.SDL_GetTicksNS() - start;
    packed_images.from += w * h * 4;
    packed_images.to += bytes;
    c.SDL_UnmapGPUTransferBuffer(dev, tb);
    sendLevel(tex, level, w, h, tb, bytes);
}

fn releaseImages() void {
    const dev = device orelse return;
    var it = textures.valueIterator();
    while (it.next()) |t| c.SDL_ReleaseGPUTexture(dev, t.tex);
    textures.clearAndFree(gpa);
}

fn mipLevels(w: u32, h: u32) u32 {
    var n: u32 = 1;
    var m = @max(w, h);
    while (1 < m) : (m >>= 1) n += 1;
    return n;
}

fn samplerOf(t: *Tex) ?*c.SDL_GPUSampler {
    if (t.known == null) t.known = sampler(t);
    return t.known;
}

fn sampler(t: *const Tex) ?*c.SDL_GPUSampler {
    // GL filter enums -> (min linear, mip mode, uses mips)
    const min = t.min_filter;
    const min_linear = min == 0x2601 or min == 0x2701 or min == 0x2703;
    const uses_mips = 0x2700 <= min and min <= 0x2703 and 1 < t.levels;
    const mip_linear = min == 0x2702 or min == 0x2703;
    const mag_linear = t.mag_filter != 0x2600;
    const aniso: u32 = cast(u32, std.math.clamp(t.aniso, 0, 16));
    const key: u32 = @as(u32, @intFromBool(min_linear)) | @as(u32, @intFromBool(uses_mips)) << 1 |
        @as(u32, @intFromBool(mip_linear)) << 2 | @as(u32, @intFromBool(mag_linear)) << 3 |
        @as(u32, @intFromBool(t.clamp)) << 4 | aniso << 5;
    if (samplers.get(key)) |s| return s;

    var info = std.mem.zeroes(c.SDL_GPUSamplerCreateInfo);
    info.min_filter = if (min_linear) c.SDL_GPU_FILTER_LINEAR else c.SDL_GPU_FILTER_NEAREST;
    info.mag_filter = if (mag_linear) c.SDL_GPU_FILTER_LINEAR else c.SDL_GPU_FILTER_NEAREST;
    info.mipmap_mode = if (mip_linear) c.SDL_GPU_SAMPLERMIPMAPMODE_LINEAR else c.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST;
    const addr: c.SDL_GPUSamplerAddressMode = if (t.clamp) c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE else c.SDL_GPU_SAMPLERADDRESSMODE_REPEAT;
    info.address_mode_u = addr;
    info.address_mode_v = addr;
    info.address_mode_w = addr;
    info.min_lod = 0;
    info.max_lod = if (uses_mips) 1000 else 0;
    if (1 < aniso and uses_mips) {
        info.enable_anisotropy = true;
        info.max_anisotropy = cast(f32, aniso);
    }
    const s = c.SDL_CreateGPUSampler(device, &info) orelse return null;
    samplers.put(gpa, key, s) catch {};
    return s;
}

// ---- pipelines ------------------------------------------------------------------

const Key = packed struct(u32) {
    src: u4 = 0,
    dst: u4 = 0,
    blend: bool = false,
    depth_test: bool = false,
    depth_write: bool = false,
    depth_equal: bool = false,
    line: bool = false,
    cull: u2 = 0,
    polygon_offset: bool = false,
    clear: bool = false,
    clear_color: bool = false,
    clear_depth: bool = false,
    clear_stencil: bool = false,
    line_list: bool = false,
    stencil: u2 = 0,
    /// The alpha test by the samples it covers (with multisampling)
    alpha_coverage: bool = false,
    /// fades close to the map
    soft: bool = false,
    /// nothing of it is cut out: no alpha test, and no mirror's plane
    solid: bool = false,
    /// only textures, multiplied
    plain: bool = false,
    /// with r_gamma in it
    gamma: bool = false,
    /// with relief, and that for a dynamic light
    relief: bool = false,
    relief_light: bool = false,
    /// layers.zig's: two textures, as three stages have them
    layers: bool = false,
    _pad: u1 = 0,

    /// Whether it can be drawn without the depths and into one sample, if it is
    /// flat on the picture, as text and icons are: those pass any depth test
    fn plainly(key: Key) bool {
        return !key.clear and !key.depth_equal and !key.alpha_coverage and !key.soft and key.stencil == c.GPU_STENCIL_OFF;
    }

    /// The same without what has to do with the depths
    fn noDepths(key: Key) Key {
        var k = key;
        k.depth_test = false;
        k.depth_write = false;
        k.polygon_offset = false;
        return k;
    }

    fn shader(key: Key) ?*c.SDL_GPUShader {
        if (key.relief) return if (key.relief_light) sh_q3_relief_light else sh_q3_relief;
        if (key.soft) return sh_q3_soft;
        if (key.layers) return sh_q3_layers;
        if (key.gamma) return if (key.plain) sh_q3_plain_gamma else sh_q3_gamma;
        return if (key.plain) sh_q3_plain else if (key.solid) sh_q3_solid else sh_q3_frag;
    }

    /// How many textures it has
    fn textures(key: Key) u32 {
        return if (key.relief) 5 else if (key.plain or key.layers) 2 else 3;
    }
};

fn blendFactor(f: u4, alpha: bool) c.SDL_GPUBlendFactor {
    return switch (f) {
        c.GPU_BF_ZERO => c.SDL_GPU_BLENDFACTOR_ZERO,
        c.GPU_BF_ONE => c.SDL_GPU_BLENDFACTOR_ONE,
        // D3D12 rejects *_COLOR factors on the alpha channel; GL applies the
        // alpha component of the same factor, which is what *_ALPHA is.
        c.GPU_BF_SRC_COLOR => if (alpha) c.SDL_GPU_BLENDFACTOR_SRC_ALPHA else c.SDL_GPU_BLENDFACTOR_SRC_COLOR,
        c.GPU_BF_ONE_MINUS_SRC_COLOR => if (alpha) c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA else c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_COLOR,
        c.GPU_BF_SRC_ALPHA => c.SDL_GPU_BLENDFACTOR_SRC_ALPHA,
        c.GPU_BF_ONE_MINUS_SRC_ALPHA => c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
        c.GPU_BF_DST_COLOR => if (alpha) c.SDL_GPU_BLENDFACTOR_DST_ALPHA else c.SDL_GPU_BLENDFACTOR_DST_COLOR,
        c.GPU_BF_ONE_MINUS_DST_COLOR => if (alpha) c.SDL_GPU_BLENDFACTOR_ONE_MINUS_DST_ALPHA else c.SDL_GPU_BLENDFACTOR_ONE_MINUS_DST_COLOR,
        c.GPU_BF_DST_ALPHA => c.SDL_GPU_BLENDFACTOR_DST_ALPHA,
        c.GPU_BF_ONE_MINUS_DST_ALPHA => c.SDL_GPU_BLENDFACTOR_ONE_MINUS_DST_ALPHA,
        // GL: the saturate factor's alpha component is 1
        c.GPU_BF_SRC_ALPHA_SATURATE => if (alpha) c.SDL_GPU_BLENDFACTOR_ONE else c.SDL_GPU_BLENDFACTOR_SRC_ALPHA_SATURATE,
        else => c.SDL_GPU_BLENDFACTOR_ONE,
    };
}

fn pipeline(key: Key) ?*c.SDL_GPUGraphicsPipeline {
    const k: u32 = @bitCast(key);
    if (pipelines.get(k)) |p| return p;
    const p = createPipeline(key, .{ .frag = key.shader(), .format = scene_format, .count = samples }) orelse {
        complain("SDL_CreateGPUGraphicsPipeline({x}) failed: {s}\n", .{ k, sdlError() });
        return null;
    };
    pipelines.put(gpa, k, p) catch {};
    return p;
}

/// The same for what is flat, into the scene's average and without depths
fn flatPipeline(any: Key) ?*c.SDL_GPUGraphicsPipeline {
    const key = any.noDepths();
    const k: u32 = @bitCast(key);
    if (flat_pipelines.get(k)) |p| return p;
    const p = createPipeline(key, .{ .frag = key.shader(), .format = scene_format, .count = c.SDL_GPU_SAMPLECOUNT_1, .depths = false }) orelse {
        complain("SDL_CreateGPUGraphicsPipeline({x}, flat) failed: {s}\n", .{ k, sdlError() });
        return null;
    };
    flat_pipelines.put(gpa, k, p) catch {};
    return p;
}

/// What a surface is drawn with and into
const Into = struct { frag: ?*c.SDL_GPUShader, format: c.SDL_GPUTextureFormat, count: c.SDL_GPUSampleCount, targets: u32 = 1, depths: bool = true };

fn createPipeline(key: Key, into: Into) ?*c.SDL_GPUGraphicsPipeline {
    const vb_desc = [_]c.SDL_GPUVertexBufferDescription{.{
        .slot = 0,
        .pitch = @sizeOf(Vertex),
        .input_rate = c.SDL_GPU_VERTEXINPUTRATE_VERTEX,
        .instance_step_rate = 0,
    }};
    const attrs = [_]c.SDL_GPUVertexAttribute{
        .{ .location = 0, .buffer_slot = 0, .format = c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, .offset = @offsetOf(Vertex, "pos") },
        .{ .location = 1, .buffer_slot = 0, .format = c.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, .offset = @offsetOf(Vertex, "color") },
        .{ .location = 2, .buffer_slot = 0, .format = c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .offset = @offsetOf(Vertex, "st0") },
        .{ .location = 3, .buffer_slot = 0, .format = c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .offset = @offsetOf(Vertex, "st1") },
    };

    var ct = std.mem.zeroes(c.SDL_GPUColorTargetDescription);
    ct.format = into.format;
    var info = std.mem.zeroes(c.SDL_GPUGraphicsPipelineCreateInfo);
    info.vertex_input_state = .{
        .vertex_buffer_descriptions = &vb_desc,
        .num_vertex_buffers = 1,
        .vertex_attributes = &attrs,
        .num_vertex_attributes = if (key.clear) 1 else attrs.len,
    };
    info.primitive_type = if (key.line_list) c.SDL_GPU_PRIMITIVETYPE_LINELIST else c.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST;
    info.rasterizer_state.fill_mode = if (key.line) c.SDL_GPU_FILLMODE_LINE else c.SDL_GPU_FILLMODE_FILL;
    info.rasterizer_state.front_face = c.SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE;
    info.rasterizer_state.cull_mode = switch (key.cull) {
        c.GPU_CULL_FRONT => c.SDL_GPU_CULLMODE_FRONT,
        c.GPU_CULL_BACK => c.SDL_GPU_CULLMODE_BACK,
        else => c.SDL_GPU_CULLMODE_NONE,
    };
    info.rasterizer_state.enable_depth_clip = true;
    if (key.polygon_offset) {
        info.rasterizer_state.enable_depth_bias = true;
        info.rasterizer_state.depth_bias_constant_factor = cfg.offsetUnits;
        info.rasterizer_state.depth_bias_slope_factor = cfg.offsetFactor;
    }
    info.multisample_state.sample_count = into.count;
    info.multisample_state.enable_alpha_to_coverage = key.alpha_coverage;

    const ds = &info.depth_stencil_state;
    if (key.clear) {
        info.vertex_shader = sh_clear_vert;
        info.fragment_shader = sh_clear_frag;
        ct.blend_state.enable_color_write_mask = true;
        ct.blend_state.color_write_mask = if (key.clear_color) 0xF else 0;
        ds.enable_depth_test = key.clear_depth;
        ds.enable_depth_write = key.clear_depth;
        ds.compare_op = c.SDL_GPU_COMPAREOP_ALWAYS;
        if (key.clear_stencil) {
            const op: c.SDL_GPUStencilOpState = .{
                .fail_op = c.SDL_GPU_STENCILOP_REPLACE,
                .pass_op = c.SDL_GPU_STENCILOP_REPLACE,
                .depth_fail_op = c.SDL_GPU_STENCILOP_REPLACE,
                .compare_op = c.SDL_GPU_COMPAREOP_ALWAYS,
            };
            ds.enable_stencil_test = true;
            ds.front_stencil_state = op;
            ds.back_stencil_state = op;
            ds.compare_mask = 0xFF;
            ds.write_mask = 0xFF;
        }
    } else {
        info.vertex_shader = sh_q3_vert;
        info.fragment_shader = into.frag;
        if (key.blend) {
            ct.blend_state.enable_blend = true;
            ct.blend_state.src_color_blendfactor = blendFactor(key.src, false);
            ct.blend_state.dst_color_blendfactor = blendFactor(key.dst, false);
            ct.blend_state.src_alpha_blendfactor = blendFactor(key.src, true);
            ct.blend_state.dst_alpha_blendfactor = blendFactor(key.dst, true);
            ct.blend_state.color_blend_op = c.SDL_GPU_BLENDOP_ADD;
            ct.blend_state.alpha_blend_op = c.SDL_GPU_BLENDOP_ADD;
        }
        // GL writes depth only when the depth test is enabled
        ds.enable_depth_test = key.depth_test;
        ds.enable_depth_write = key.depth_test and key.depth_write;
        ds.compare_op = if (key.depth_equal) c.SDL_GPU_COMPAREOP_EQUAL else c.SDL_GPU_COMPAREOP_LESS_OR_EQUAL;
        if (key.stencil != c.GPU_STENCIL_OFF) {
            // the reference value is 0 (flush); GL's INCR and DECR clamp
            const op: c.SDL_GPUStencilOpState = .{
                .fail_op = c.SDL_GPU_STENCILOP_KEEP,
                .pass_op = switch (key.stencil) {
                    c.GPU_STENCIL_INCR => c.SDL_GPU_STENCILOP_INCREMENT_AND_CLAMP,
                    c.GPU_STENCIL_DECR => c.SDL_GPU_STENCILOP_DECREMENT_AND_CLAMP,
                    else => c.SDL_GPU_STENCILOP_KEEP,
                },
                .depth_fail_op = c.SDL_GPU_STENCILOP_KEEP,
                .compare_op = if (key.stencil == c.GPU_STENCIL_NONZERO) c.SDL_GPU_COMPAREOP_NOT_EQUAL else c.SDL_GPU_COMPAREOP_ALWAYS,
            };
            ds.enable_stencil_test = true;
            ds.front_stencil_state = op;
            ds.back_stencil_state = op;
            ds.compare_mask = 0xFF;
            ds.write_mask = 0xFF;
            if (key.stencil != c.GPU_STENCIL_NONZERO) {
                ct.blend_state.enable_color_write_mask = true;
                ct.blend_state.color_write_mask = 0;
            }
        }
    }
    const cts = [2]c.SDL_GPUColorTargetDescription{ ct, ct };
    info.target_info = .{
        .color_target_descriptions = &cts,
        .num_color_targets = into.targets,
        .depth_stencil_format = depth_format,
        .has_depth_stencil_target = into.depths,
    };
    return c.SDL_CreateGPUGraphicsPipeline(device, &info);
}

// ---- the jobs ------------------------------------------------------------------------

/// Has `what` done with what has been recorded, which goes on in a new parcel
fn put(what: Job.What) void {
    if (next.len == jobs_most) catchUp();
    next.jobs[next.len] = .{ .parcel = rec, .what = what };
    next.len += 1;
    rec = &next.parcels[next.len];
    cur_view = null;
}

/// The helper's work
fn doLast() void {
    const start = c.SDL_GetTicksNS();
    defer last_work = c.SDL_GetTicksNS() - start;
    for (last.jobs[0..last.len]) |*job| perform(job);
    last.len = 0;
}

fn complain(comptime fmt: []const u8, args: anytype) void {
    if (trouble_len != 0) return; // the first will do
    trouble_len = if (std.fmt.bufPrint(&trouble, fmt, args)) |s| s.len else |_| trouble.len;
}

fn sayTrouble() void {
    if (trouble_len == 0) return;
    eng.print("{s}", .{trouble[0..trouble_len]});
    trouble_len = 0;
}

fn perform(job: *const Job) void {
    play = job.parcel;
    defer {
        play.clear();
        play = &own_parcel;
    }
    switch (job.what) {
        .draw => flush(),
        .small => |small| useSmall(small),
        .enlarge => |area| enlarge(area),
        .smooth => |*j| smooth(j.mode, j.area),
        .sharpen => |*j| sharpen(j.area, j.amount),
        .bloom => |*j| addBloom(j.area, j.strength, j.threshold),
        .shafts => |*j| addShafts(j.area, &j.sun, &j.slope, &j.camera, j.strength),
        .occlude => |*o| occlude(o),
        .probe => |k| doProbe(&probes.asks[k]),
    }
}

/// Until all jobs are done.  What was recorded since the last one stays so
fn catchUp() void {
    presentLast(); // before anything else is drawn over it
    if (next.len == 0) return;
    for (next.jobs[0..next.len]) |*job| perform(job);
    // what is recorded is in the parcel after theirs
    std.mem.swap(Parcel, &next.parcels[0], rec);
    rec = &next.parcels[0];
    next.len = 0;
    sayTrouble();
}

/// Until all that was recorded is drawn
fn settle() void {
    if (rec.cmds.items.len != 0) put(.draw);
    catchUp();
}

/// After a change of targets that wasn't a job
fn seeTargets() void {
    rec_dims = dims;
    rec_aside = if (aside) |*a| a.dims else dims;
    rec_small = in_small;
    cur_view = null;
}

fn recordSmall(small: bool) void {
    if (aside == null or rec_small == small) return;
    put(.{ .small = small });
    std.mem.swap(Size, &rec_dims, &rec_aside);
    rec_small = small;
}

/// Whether some of it is seen
fn inScene(a: Area) bool {
    const r = rec_dims.rect(.{ .x = a.x, .y = a.y, .w = a.w, .h = a.h });
    const part = clampIn(&rec_dims, r.x, r.y, r.w, r.h);
    return 0 < part.w and 0 < part.h;
}

/// Its pixels in the targets in use
fn rectOf(a: Area) @TypeOf(dims.rect(undefined)) {
    return dims.rect(.{ .x = a.x, .y = a.y, .w = a.w, .h = a.h });
}

// ---- recording ---------------------------------------------------------------------

fn currentViewport() struct { v: c.SDL_GPUViewport, s: c.SDL_Rect } {
    const r = rec_dims.rect(.{ .x = vp[0], .y = vp[1], .w = vp[2], .h = vp[3] });
    return .{
        .v = .{
            .x = cast(f32, r.x),
            .y = cast(f32, r.y),
            .w = cast(f32, r.w),
            .h = cast(f32, r.h),
            .min_depth = depth_range[0],
            .max_depth = depth_range[1],
        },
        .s = clampIn(&rec_dims, r.x, r.y, r.w, r.h),
    };
}

/// GL clips the scissor box to the framebuffer; Vulkan requires it inside.
fn clampRect(x: i32, y: i32, w: i32, h: i32) c.SDL_Rect {
    return clampIn(&dims, x, y, w, h);
}

fn clampIn(size: *const Size, x: i32, y: i32, w: i32, h: i32) c.SDL_Rect {
    const sw: i32 = cast(i32, size.scene[0]);
    const sh: i32 = cast(i32, size.scene[1]);
    const x0 = std.math.clamp(x, 0, sw);
    const y0 = std.math.clamp(y, 0, sh);
    const x1 = std.math.clamp(x + w, 0, sw);
    const y1 = std.math.clamp(y + h, 0, sh);
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

fn ensureBuffer(buf: *?*c.SDL_GPUBuffer, cap: *u32, need: u32, usage: c.SDL_GPUBufferUsageFlags) bool {
    if (buf.* != null and need <= cap.*) return true;
    var size: u32 = @max(cap.* * 2, 1 << 20);
    while (size < need) size *= 2;
    if (buf.*) |b| c.SDL_ReleaseGPUBuffer(device, b);
    var info = std.mem.zeroes(c.SDL_GPUBufferCreateInfo);
    info.usage = usage;
    info.size = size;
    buf.* = c.SDL_CreateGPUBuffer(device, &info);
    cap.* = if (buf.* != null) size else 0;
    return buf.* != null;
}

/// What a pass draws from: the frame's vertexes and indexes, or the map's
/// vertexes
const Drawer = struct {
    pass: *c.SDL_GPURenderPass,
    from: ?From = null,

    fn init(pass: *c.SDL_GPURenderPass) Drawer {
        c.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = ibuf, .offset = 0 }, c.SDL_GPU_INDEXELEMENTSIZE_32BIT);
        return .{ .pass = pass };
    }

    /// `cmd`: a Cmd or a ShadowCmd
    fn draw(d: *Drawer, cmd: anytype) void {
        if (d.from != cmd.from) {
            const buffer = if (cmd.from == .frame) vbuf else stored_vbufs.get(cmd.from);
            if (buffer == null) return;
            c.SDL_BindGPUVertexBuffers(d.pass, 0, &.{ .buffer = buffer, .offset = 0 }, 1);
            d.from = cmd.from;
        }
        c.SDL_DrawGPUIndexedPrimitives(d.pass, cmd.num_indices, 1, cmd.first_index, cmd.vertex_offset, 0);
    }
};

fn releaseStored(what: From) void {
    straight.forget(); // which may be drawn from it
    if (stored_vbufs.get(what)) |b| c.SDL_ReleaseGPUBuffer(device, b);
    stored_vbufs.set(what, null);
}

/// Memory the GPU copies from, for UploadList
const Transfer = struct {
    pub const Buffer = *c.SDL_GPUTransferBuffer;

    pub fn create(size: u32) ?Buffer {
        var info = std.mem.zeroes(c.SDL_GPUTransferBufferCreateInfo);
        info.usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD;
        info.size = size;
        return c.SDL_CreateGPUTransferBuffer(device, &info);
    }

    /// (cycles: the GPU may still be copying what was written last)
    pub fn map(b: Buffer) ?[*]u8 {
        return @ptrCast(c.SDL_MapGPUTransferBuffer(device, b, true) orelse return null);
    }

    pub fn unmap(b: Buffer) void {
        c.SDL_UnmapGPUTransferBuffer(device, b);
    }

    pub fn release(b: Buffer) void {
        c.SDL_ReleaseGPUTransferBuffer(device, b);
    }
};

/// Replay everything recorded since the last flush into the scene texture,
/// on a command buffer of its own.
fn flush() void {
    replay(null);
}

/// The same into `probe`, cleared first, against the scene's depth buffer.
fn replay(probe: ?*c.SDL_GPUTexture) void {
    if (play.cmds.items.len == 0 and !scene_behind) return;
    const cb = c.SDL_AcquireGPUCommandBuffer(device orelse return) orelse return;
    encode(cb, probe, null);
    card.submit(cb);
}

/// The depths to draw too, of the commands from `first` on: of all, for ambient
/// occlusion and reflections; and of the map, for what is soft.  And how shiny
/// what is seen is.  `resolve`: the scene is read before anything else is drawn
const Wanted = struct { first: usize, all: bool, map: bool, shadows: bool, shine: bool, resolve: bool, direct: bool, part: ?c.SDL_Rect };

fn loadOp(cleared: bool) c.SDL_GPULoadOp {
    return if (cleared) c.SDL_GPU_LOADOP_CLEAR else c.SDL_GPU_LOADOP_LOAD;
}

/// What is played, if it begins with a clear
fn firstClear() ?pass_start.Clear {
    const cmd = &play.cmds.items[0];
    if (!cmd.clear) return null;
    const key: Key = @bitCast(cmd.pipe_key);
    const view = &play.views.items[cmd.view];
    const v = &view.viewport;
    const s = &view.scissor;
    return .{
        .colour = if (key.clear_color) cmd.clear_color else null,
        .depth = key.clear_depth,
        .stencil = key.clear_stencil,
        .view = .{ .x = @round(v.x), .y = @round(v.y), .w = @round(v.w), .h = @round(v.h) },
        .scissor = .{ .x = s.x, .y = s.y, .w = s.w, .h = s.h },
    };
}

fn encode(cb: *c.SDL_GPUCommandBuffer, probe: ?*c.SDL_GPUTexture, wanted: ?Wanted) void {
    defer play.clear();
    record(cb, probe, wanted);
}

/// The average of the scene's samples into it, if it isn't there yet
fn average(cb: *c.SDL_GPUCommandBuffer) void {
    if (!scene_behind) return;
    var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    target.texture = scene_ms;
    target.resolve_texture = scene;
    target.load_op = c.SDL_GPU_LOADOP_LOAD;
    target.store_op = c.SDL_GPU_STOREOP_RESOLVE_AND_STORE;
    c.SDL_EndGPURenderPass(c.SDL_BeginGPURenderPass(cb, &target, 1, null) orelse return);
    scene_behind = false;
}

/// Where something is added to the scene, on what is there: with samples, into
/// those.  `read`: whether the scene is read after that, before the next drawing
fn ontoScene(read: bool) c.SDL_GPUColorTargetInfo {
    var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    target.load_op = c.SDL_GPU_LOADOP_LOAD;
    target.store_op = c.SDL_GPU_STOREOP_STORE;
    target.texture = scene;
    if (samples == c.SDL_GPU_SAMPLECOUNT_1) return target;
    target.texture = scene_ms;
    scene_behind = !read;
    if (!read) return target;
    target.resolve_texture = scene;
    target.store_op = c.SDL_GPU_STOREOP_RESOLVE_AND_STORE;
    return target;
}

/// Whether what is played can go into the scene's average: an effect has just
/// changed that, and all that comes is flat.  Else the samples would be given
/// the picture, for text and icons alone, and be averaged again
fn onAverage() bool {
    if (!scene_ahead or scene_behind or scene_fresh or scene_shown) return false;
    for (play.cmds.items) |*cmd| {
        if (!@as(Key, @bitCast(cmd.pipe_key)).plainly() or !play.views.items[cmd.view].flat()) return false;
    }
    return true;
}

/// The same, and what is played can be played again
fn record(cb: *c.SDL_GPUCommandBuffer, probe: ?*c.SDL_GPUTexture, wanted: ?Wanted) void {
    if (play.cmds.items.len == 0) return if (probe == null) average(cb);

    const vbytes = play.vertices.bytes();
    const ibytes = play.indices.bytes();
    if (!ensureBuffer(&vbuf, &vbuf_cap, vbytes, c.SDL_GPU_BUFFERUSAGE_VERTEX) or
        !ensureBuffer(&ibuf, &ibuf_cap, ibytes, c.SDL_GPU_BUFFERUSAGE_INDEX)) return;

    play.vertices.finish();
    play.indices.finish();

    const copy = c.SDL_BeginGPUCopyPass(cb);
    vulkan_helper.drawnFrom(true);
    // (none if all that is drawn is the map's)
    if (vbytes != 0) c.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = play.vertices.buffer, .offset = 0 }, &.{ .buffer = vbuf, .offset = 0, .size = vbytes }, true);
    c.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = play.indices.buffer, .offset = 0 }, &.{ .buffer = ibuf, .offset = 0, .size = ibytes }, true);
    vulkan_helper.drawnFrom(false);
    c.SDL_EndGPUCopyPass(copy);

    var color = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    color.texture = probe orelse scene;
    const start: pass_start.Start = if (probe != null) .{ .colour = @splat(0), .depth = scene_fresh, .stencil = scene_fresh } else .of(scene_fresh, scene_shown and !in_small, firstClear(), dims.scene);
    color.load_op = loadOp(start.colour != null);
    color.store_op = c.SDL_GPU_STOREOP_STORE;
    const flat = probe == null and wanted == null and onAverage();
    if (samples != c.SDL_GPU_SAMPLECOUNT_1 and !flat) {
        // drawn with all samples, then their average where it is read; the
        // scene's samples are kept for what is drawn after a readback
        color.resolve_texture = color.texture;
        color.texture = if (probe != null) probe_ms else scene_ms;
        color.store_op = if (probe != null) c.SDL_GPU_STOREOP_RESOLVE else c.SDL_GPU_STOREOP_RESOLVE_AND_STORE;
        if (wanted != null and !wanted.?.resolve) {
            color.resolve_texture = null; // once it is added
            color.store_op = c.SDL_GPU_STOREOP_STORE;
        }
    }
    const clear = start.colour orelse [4]f32{ 0, 0, 0, 0 };
    color.clear_color = .{ .r = clear[0], .g = clear[1], .b = clear[2], .a = clear[3] };
    var ds = std.mem.zeroes(c.SDL_GPUDepthStencilTargetInfo);
    ds.texture = depth;
    ds.clear_depth = 1;
    ds.load_op = loadOp(start.depth);
    ds.store_op = c.SDL_GPU_STOREOP_STORE;
    ds.stencil_load_op = loadOp(start.stencil);
    ds.stencil_store_op = c.SDL_GPU_STOREOP_STORE;
    scene_fresh = false;
    if (probe == null and !in_small) scene_shown = false;
    const spread = probe == null and !flat and scene_ahead and start.colour == null;
    if (spread) {
        color.load_op = c.SDL_GPU_LOADOP_DONT_CARE;
        if (color.resolve_texture != null) color.resolve_texture = smoothed;
    }
    if (probe == null and !flat) {
        scene_ahead = false;
        scene_behind = color.store_op == c.SDL_GPU_STOREOP_STORE and samples != c.SDL_GPU_SAMPLECOUNT_1;
    }

    const pass = c.SDL_BeginGPURenderPass(cb, &color, 1, if (flat) null else &ds) orelse return;
    if (spread) {
        const texel = texelOf(dims.scene);
        c.SDL_PushGPUFragmentUniformData(cb, 0, &[4]f32{ texel[0], texel[1], 0, 0 }, @sizeOf([4]f32));
        c.SDL_BindGPUGraphicsPipeline(pass, spread_pipe);
        c.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = scene, .sampler = ramp_sampler }, 1);
        c.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
    }
    var drawer: Drawer = .init(pass);
    if (!flat) c.SDL_SetGPUStencilReference(pass, 0);

    // Set only what differs from the draw before: pushed uniforms last for
    // the command buffer, and each push costs a copy and a descriptor bind.
    var bound: ?*c.SDL_GPUGraphicsPipeline = null;
    var bound_key: u32 = 0;
    var part: ?*const View = null;
    var vs_view: ?u32 = null;
    var fs: ?FsUniforms = null;
    var tex: ?[4]i32 = null;
    const grain_sampler = sampler(&.{ .tex = grains.?, .w = grain.size, .h = grain.size, .levels = 1 });
    for (play.cmds.items[@intFromBool(start.skip)..]) |*cmd| {
        if (bound == null or cmd.pipe_key != bound_key) {
            const p = (if (flat) flatPipeline(@bitCast(cmd.pipe_key)) else pipeline(@bitCast(cmd.pipe_key))) orelse continue;
            c.SDL_BindGPUGraphicsPipeline(pass, p);
            bound = p;
            bound_key = cmd.pipe_key;
            tex = null;
            if (probe == null and !cmd.clear) scene_level = @as(Key, @bitCast(cmd.pipe_key)).gamma;
        }
        const v = &play.views.items[cmd.view];
        // (an entity has a view of its own, but seldom another part of the screen)
        if (part == null or !std.meta.eql(part.?.viewport, v.viewport)) c.SDL_SetGPUViewport(pass, &v.viewport);
        if (part == null or !std.meta.eql(part.?.scissor, v.scissor)) c.SDL_SetGPUScissor(pass, &v.scissor);
        part = v;
        if (cmd.clear) {
            c.SDL_PushGPUFragmentUniformData(cb, 0, &cmd.clear_color, @sizeOf([4]f32));
            fs = null; // the same slot
        } else {
            if (vs_view != cmd.view) {
                c.SDL_PushGPUVertexUniformData(cb, 0, &v.vs, @sizeOf(VsUniforms));
                vs_view = cmd.view;
            }
            if (fs == null or !std.mem.eql(u8, std.mem.asBytes(&fs.?), std.mem.asBytes(&cmd.fs))) {
                c.SDL_PushGPUFragmentUniformData(cb, 0, &cmd.fs, @sizeOf(FsUniforms));
                fs = cmd.fs;
            }
        }
        if (!cmd.clear and (tex == null or !std.mem.eql(i32, &tex.?, &cmd.tex))) {
            tex = cmd.tex;
            // (the pipeline's: a new one binds them again)
            const key: Key = @bitCast(cmd.pipe_key);
            const third: c.SDL_GPUTextureSamplerBinding = if (key.soft)
                .{ .texture = soft.depths, .sampler = ramp_sampler }
            else
                .{ .texture = grains, .sampler = grain_sampler };
            var binds: [5]c.SDL_GPUTextureSamplerBinding = undefined;
            binds[0..3].* = .{ binding(cmd.tex[0]), binding(cmd.tex[1]), third };
            if (key.relief) binds[3..5].* = .{ binding(cmd.tex[2]), binding(cmd.tex[3]) };
            c.SDL_BindGPUFragmentSamplers(pass, 0, &binds, key.textures());
        }
        drawer.draw(cmd);
    }
    c.SDL_EndGPURenderPass(pass);
    if (spread and color.resolve_texture != null) std.mem.swap(?*c.SDL_GPUTexture, &scene, &smoothed);
    if (wanted) |w| {
        if (w.direct) {
            if (w.map) mapDepths(cb, w.first, w.part);
        } else if (w.all and w.map) {
            drawDepths(cb, w.first, &.{ all_depths, soft.depths }, true);
        } else if (w.all) {
            drawDepths(cb, w.first, &.{all_depths}, false);
        } else if (w.map) drawDepths(cb, w.first, &.{soft.depths}, true);
        if (w.shine) drawShine(cb, w.first);
        if (w.shadows) drawShadowPictures(cb);
    }
}

fn binding(tex: i32) c.SDL_GPUTextureSamplerBinding {
    if (textures.getPtr(tex)) |t| return .{ .texture = t.tex, .sampler = samplerOf(t) };
    const wt: Tex = .{ .tex = white.?, .w = 1, .h = 1, .levels = 1 };
    return .{ .texture = white, .sampler = sampler(&wt) };
}

// ---- exported to rhi.zig ----------------------------------------------------------

export fn UrtGpu_Active() c_int {
    return @intFromBool(device != null);
}

export fn UrtGpu_Configure(config: *const c.gpuConfig_t) void {
    catchUp();
    cfg = config.*;
}

export fn UrtGpu_DriverName() [*:0]const u8 {
    return driverName();
}

export fn UrtGpu_MaxTextureSize() c_int {
    return 8192;
}

/// Part of the view state.  Set to what it is already, as for each sprite, the
/// view stays the same
fn changeView(part: anytype, new: @TypeOf(part.*)) void {
    if (std.mem.eql(u8, std.mem.asBytes(part), std.mem.asBytes(&new))) return;
    part.* = new;
    cur_view = null;
}

export fn UrtGpu_SetViewport(x: c_int, y: c_int, w: c_int, h: c_int) void {
    changeView(&vp, .{ x, y, w, h });
}

export fn UrtGpu_SetProjection(m: [*]const f32) void {
    changeView(&proj, m[0..16].*);
}

export fn UrtGpu_SetModelView(m: [*]const f32) void {
    presentIfDone(); // (often enough in a frame)
    changeView(&modelview, m[0..16].*);
}

export fn UrtGpu_SetDepthRange(near: f32, far: f32) void {
    changeView(&depth_range, .{ near, far });
}

/// GL semantics: the plane is given in the space of the current modelview
/// (rhi.zig passes it after the Q3->GL axis flip) and stored in eye
/// space as plane * inverse(modelview).
export fn UrtGpu_SetClipPlane(plane: ?[*]const f64) void {
    cur_view = null;
    const p = plane orelse {
        clip_on = false;
        return;
    };
    // The renderer loads the fixed Q3->GL axis flip M as modelview before
    // glClipPlane, so this is that matrix (column-major, as in tr_rhi_gl.c).
    const flip = [16]f32{ 0, 0, -1, 0, -1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1 };
    var out: [4]f32 = undefined;
    // p' = p * inverse(M); for a rotation inverse(M) = transpose(M), so
    // p'[j] = sum_i p[i] * M^T[i][j] = sum_i p[i] * M[j][i]  (M column-major: M[col*4+row])
    for (0..4) |j| {
        var s: f32 = 0;
        for (0..4) |i| s += cast(f32, p[i]) * flip[i * 4 + j];
        out[j] = s;
    }
    clip_plane = out;
    clip_on = true;
}

export fn UrtGpu_Clear(bits: c_int, color: ?[*]const f32) void {
    if (device == null) return;
    if (bits & c.GPU_CLEAR_DEPTH != 0) { // another view
        soft.ready = false;
        rec.drawn.clearRetainingCapacity();
    }
    const base: u32 = rec.vertices.len;
    const first: u32 = rec.indices.len;
    const tri = [_][2]f32{ .{ -1, -1 }, .{ 3, -1 }, .{ -1, 3 } };
    const out = rec.vertices.add(3) orelse return;
    for (out, tri) |*v, p| v.* = .{ .pos = .{ p[0], p[1], 0 }, .color = .{ 0, 0, 0, 0 }, .st0 = .{ 0, 0 }, .st1 = .{ 0, 0 } };
    if (!rec.indices.append(&.{ 0, 1, 2 })) return;
    const key = clearKey(bits);
    var view = currentViewport();
    view.v.min_depth = 0; // clears ignore glDepthRange
    view.v.max_depth = 1;
    const view_index: u32 = cast(u32, rec.views.items.len);
    rec.views.append(gpa, .{ .viewport = view.v, .scissor = view.s, .vs = undefined }) catch return;
    var cmd: Cmd = undefined;
    cmd.clear = true;
    cmd.from = .frame;
    cmd.pipe_key = @bitCast(key);
    cmd.view = view_index;
    cmd.first_index = first;
    cmd.num_indices = 3;
    cmd.vertex_offset = cast(i32, base);
    cmd.clear_color = if (color) |col| .{ col[0], col[1], col[2], col[3] } else .{ 0, 0, 0, 1 };
    if (by_surface != 1) for (cmd.clear_color[0..3]) |*v| {
        v.* = std.math.pow(f32, std.math.clamp(v.*, 0, 1), by_surface);
    };
    rec.cmds.append(gpa, cmd) catch return;
}

fn clearKey(bits: c_int) Key {
    return .{
        .clear = true,
        .clear_color = bits & c.GPU_CLEAR_COLOR != 0,
        .clear_depth = bits & c.GPU_CLEAR_DEPTH != 0,
        .clear_stencil = bits & c.GPU_CLEAR_STENCIL != 0,
    };
}

fn floatToByte(f: f32) u8 {
    return cast(u8, @round(std.math.clamp(f, 0, 1) * 255.0));
}

/// How to make what is blended like this fade
fn softMode(d: *const c.gpuDraw_t) SoftMode {
    if (d.blend == 0 or d.depthTest == 0 or d.depthWrite != 0) return .none;
    const adds = d.dstBlend == c.GPU_BF_ONE or d.dstBlend == c.GPU_BF_ONE_MINUS_SRC_ALPHA;
    return switch (d.srcBlend) {
        c.GPU_BF_SRC_ALPHA => if (adds) .alpha else .none,
        c.GPU_BF_ONE => if (adds or d.dstBlend == c.GPU_BF_ONE_MINUS_SRC_COLOR) .all else .none,
        c.GPU_BF_ZERO => switch (d.dstBlend) {
            c.GPU_BF_ONE_MINUS_SRC_COLOR => .all,
            c.GPU_BF_SRC_COLOR => .to_white,
            else => .none,
        },
        c.GPU_BF_DST_COLOR => if (d.dstBlend == c.GPU_BF_ZERO) .to_white else .none,
        else => .none,
    };
}

fn drawKey(d: *const c.gpuDraw_t, fades: SoftMode) Key {
    const solid = fades == .none and d.alphaTest == c.GPU_ATEST_NONE and !clip_on;
    const rises = solid and d.relief[3] != 0;
    const plain = solid and !rises and d.detail == 0 and d.light[3] == 0 and
        (d.texEnv == c.GPU_ENV_NONE or d.texEnv == c.GPU_ENV_MODULATE) and
        (by_surface == 1 or blendedOf(d) == .other);
    const in_layers = solid and !rises and d.detail == 0 and d.light[3] == 0 and d.texEnv == c.GPU_ENV_LAYERS and
        (by_surface == 1 or blendedOf(d) == .other);
    return .{
        .src = @intCast(d.srcBlend),
        .dst = @intCast(d.dstBlend),
        .blend = d.blend != 0,
        .depth_test = d.depthTest != 0,
        .depth_write = d.depthWrite != 0,
        .depth_equal = d.depthEqual != 0,
        .line = d.lineMode != 0,
        .line_list = d.lineList != 0,
        .stencil = @intCast(d.stencil),
        .cull = @intCast(d.cull),
        .polygon_offset = d.polygonOffset != 0,
        // (not where it is blended: the alpha is no longer the texture's)
        .alpha_coverage = alpha_to_coverage and d.blend == 0 and
            (d.alphaTest == c.GPU_ATEST_LT_80 or d.alphaTest == c.GPU_ATEST_GE_80),
        .soft = fades != .none,
        // (with one sample a pixel it gains little, and changing shaders costs)
        .solid = samples != c.SDL_GPU_SAMPLECOUNT_1 and solid and !plain and !rises and !in_layers,
        .plain = plain,
        .gamma = by_surface != 1 and fades == .none,
        .relief = rises,
        .relief_light = rises and d.light[3] != 0,
        .layers = in_layers,
    };
}

/// The light of the next draw is part of its view: it changes with the entity,
/// as the matrix does
fn setLight(new: ?*const c.gpuModelLight_t) void {
    if (new) |light| {
        if (cur_light) |*old| if (std.mem.eql(u8, std.mem.asBytes(old), std.mem.asBytes(light))) return;
        cur_light = light.*;
    } else {
        if (cur_light == null) return;
        cur_light = null;
    }
    cur_view = null;
}

/// The current view state's entry in `views`; null without memory
fn viewIndex() ?u32 {
    if (cur_view) |index| return index;
    const view = currentViewport();
    const index: u32 = cast(u32, rec.views.items.len);
    rec.views.append(gpa, .{
        .viewport = view.v,
        .scissor = view.s,
        .vs = .{
            .proj = proj,
            .modelview = modelview,
            .clip_plane = clip_plane,
            .flags = .{ if (clip_on) 1 else 0, if (cur_light != null) 1 else 0, 0, 0 },
            .light = cur_light orelse no_light,
        },
    }) catch return null;
    cur_view = index;
    return index;
}

export fn UrtGpu_Draw(d: *const c.gpuDraw_t) void {
    if (device == null or d.numIndexes <= 0) return;
    const from: From = @fromBackingInt(d.stored);
    const stored = from != .frame;
    const base: i32 = if (stored) d.storedFirst else cast(i32, rec.vertices.len);
    if (!stored) {
        if (d.numVertexes <= 0) return;
        const out = rec.vertices.add(cast(u32, d.numVertexes)) orelse return;
        vertex.fill(out, .{
            .xyz = @ptrCast(d.xyz),
            .xyz_stride = cast(usize, d.xyzStride),
            .colors = @ptrCast(d.colors),
            .color = .{ floatToByte(d.color[0]), floatToByte(d.color[1]), floatToByte(d.color[2]), floatToByte(d.color[3]) },
            .normals = @ptrCast(@alignCast(d.normals)),
            .st = .{ @ptrCast(d.st[0]), @ptrCast(d.st[1]) },
            .st_stride = .{ cast(usize, d.stStride[0]), cast(usize, d.stStride[1]) },
        });
    }
    setLight(if (d.normals != null) d.modelLight else null);
    // the stages of a shader have the same triangles
    const is_new = d.sameIndexes == 0 or d.sameIndexes != rec.known_indexes.number;
    const fades = if (soft.ready and 0 < d.soft) softMode(d) else .none;
    const key = drawKey(d, fades);
    var cmd: Cmd = undefined;
    if (d.shadow == 0) {
        cmd = commandOf(d, key, fades, viewIndex() orelse return);
        cmd.vertex_offset = base;
        cmd.from = from;
        if (is_new and d.entity == 0) if (joined(&cmd)) |before| {
            const indexes = d.indexes[0..cast(usize, d.numIndexes)];
            const more: u32 = cast(u32, base - before.vertex_offset);
            const room = rec.indices.add(cast(u32, indexes.len)) orelse return;
            for (room, indexes) |*to, index| to.* = index + more;
            before.num_indices += cast(u32, indexes.len);
            draws_joined +%= 1;
            rec.known_indexes = .{}; // (not as they were given)
            return;
        };
    }
    if (is_new) {
        const at = rec.indices.len;
        if (!rec.indices.append(d.indexes[0..cast(usize, d.numIndexes)])) return;
        rec.known_indexes = .{ .number = d.sameIndexes, .first = at };
    }
    const first = rec.known_indexes.first;
    if (d.shadow != 0) {
        rec.shadow_cmds.append(gpa, .{
            .shadow = cast(u32, d.shadow),
            .view = viewIndex() orelse return,
            .first_index = first,
            .num_indices = cast(u32, d.numIndexes),
            .vertex_offset = base,
            .from = from,
        }) catch return;
        return;
    }

    // (without memory it is drawn again)
    if (is_new and d.entity != 0) rec.drawn.append(gpa, .{ .entity = d.entity, .indexes = d.entityIndexes, .from = .{
        .shadow = 0,
        .view = cmd.view,
        .first_index = first,
        .num_indices = cast(u32, d.numIndexes),
        .vertex_offset = base,
        .from = from,
    } }) catch {};
    cmd.first_index = first;
    cmd.num_indices = cast(u32, d.numIndexes);
    rec.cmds.append(gpa, cmd) catch return;
}

/// how many were, for r_rhiStats
var draws_joined: u64 = 0;

/// The last command, if this one only has more triangles for it: pieces of
/// smoke, tracers and the letters of a text come one by one, and a draw costs
/// far more than they do
fn joined(cmd: *const Cmd) ?*Cmd {
    if (rec.cmds.items.len == 0 or cmd.from != .frame) return null;
    const before = &rec.cmds.items[rec.cmds.items.len - 1];
    if (before.clear or before.from != .frame or before.first_index + before.num_indices != rec.indices.len) return null;
    if (before.pipe_key != cmd.pipe_key or before.view != cmd.view or before.map != cmd.map) return null;
    if (!std.mem.eql(i32, &before.tex, &cmd.tex) or !std.meta.eql(before.shine, cmd.shine)) return null;
    if (!std.mem.eql(u8, std.mem.asBytes(&before.fs), std.mem.asBytes(&cmd.fs))) return null;
    return before;
}

/// All but its triangles
fn commandOf(d: *const c.gpuDraw_t, key: Key, fades: SoftMode, view: u32) Cmd {
    var cmd: Cmd = undefined;
    cmd.clear = false;
    cmd.pipe_key = @bitCast(key);
    cmd.view = view;
    cmd.map = d.map != 0;
    cmd.shine = d.shine;
    // (none: white)
    cmd.tex = .{ d.tex[0], if (d.texEnv == c.GPU_ENV_NONE) -1 else d.tex[1], -1, -1 };
    cmd.fs = .{ .mode = .{ d.texEnv, d.alphaTest, @intFromBool(key.alpha_coverage), 0 } };
    if (key.gamma) cmd.fs.soft = .{ by_surface, @floatFromInt(@backingInt(blendedOf(d))), 0, 0 };
    if (key.relief) {
        cmd.tex[2..4].* = d.reliefTex;
        cmd.fs.relief = d.relief;
    }
    if (d.detail != 0) {
        cmd.fs.detail = d.detail;
        cmd.fs.detail_size = cast(u32, d.detailSize[0]) << 16 | cast(u32, d.detailSize[1]);
    }
    if (d.light[3] != 0) {
        cmd.fs.mode[3] = if (d.cull == c.GPU_CULL_NONE) 2 else 1;
        cmd.fs.light = d.light;
        cmd.fs.light_color = d.color;
    }
    if (fades != .none) {
        cmd.fs.soft = .{ d.soft, proj[10], proj[14], @floatFromInt(@backingInt(fades)) };
        cmd.fs.texel = texelOf(rec_dims.scene);
    }
    return cmd;
}

/// Puts vertexes on the card that stay there, in place of what there was; 0
/// without memory for them
export fn UrtGpu_StoreMap(count: c_int, vertexes: ?*const anyopaque) c_int {
    return @intFromBool(store(.map, count, vertexes));
}

/// The same for models, whose vertexes have normals
export fn UrtGpu_StoreModels(count: c_int, vertexes: ?*const anyopaque) c_int {
    return @intFromBool(store(.models, count, vertexes));
}

fn store(what: From, count: c_int, vertexes: ?*const anyopaque) bool {
    const dev = device orelse return false;
    settle(); // which may still draw from what there was
    releaseStored(what);
    if (count <= 0) return true;
    const size: u32 = cast(u32, count) * @sizeOf(Vertex);

    const from = Transfer.create(size) orelse return false;
    defer Transfer.release(from);
    const map = Transfer.map(from) orelse return false;
    @memcpy(map[0..size], @as([*]const u8, @ptrCast(vertexes.?))[0..size]);
    Transfer.unmap(from);

    var info = std.mem.zeroes(c.SDL_GPUBufferCreateInfo);
    info.usage = c.SDL_GPU_BUFFERUSAGE_VERTEX;
    info.size = size;
    const buffer = c.SDL_CreateGPUBuffer(dev, &info) orelse return false;
    stored_vbufs.set(what, buffer);
    const cb = c.SDL_AcquireGPUCommandBuffer(dev) orelse {
        releaseStored(what);
        return false;
    };
    const copy = c.SDL_BeginGPUCopyPass(cb);
    c.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = from, .offset = 0 }, &.{ .buffer = buffer, .offset = 0, .size = size }, false);
    c.SDL_EndGPUCopyPass(copy);
    submitUpload(cb, size);
    return true;
}

// ---- made before it is used ---------------------------------------------------

export fn UrtGpu_Prepare(d: *const c.gpuDraw_t) void {
    if (device == null) return;
    catchUp();
    const fades = if (0 < d.soft) softMode(d) else .none;
    if (0 < d.soft and fades == .none) return; // drawn as without
    const key = drawKey(d, fades);
    _ = pipeline(key);
    if (samples != c.SDL_GPU_SAMPLECOUNT_1 and key.plainly()) _ = flatPipeline(key);
}

export fn UrtGpu_PrepareClear(bits: c_int) void {
    if (device == null) return;
    catchUp();
    _ = pipeline(clearKey(bits));
}

/// Between frames, when the window's targets are in use
export fn UrtGpu_PrepareEffects(effects: c_int) void {
    if (device == null) return;
    catchUp();
    if (in_small) return;
    if (device) |dev| if ((unchanged() or wantedBySurface() != 1) and effects == 0) {
        if (windowFormat(dev)) |format| setSceneFormat(format);
    } else setSceneFormat(if (keep_alpha) image_format else sceneFormat(dev));
    chooseGamma(); // what is prepared next depends on it
    // what is made is as large as the targets that a view of the world is
    // drawn into
    swapTargets();
    if (effects & c.GPU_EFFECT_FXAA != 0) _ = haveSmooth(1);
    if (effects & c.GPU_EFFECT_SMAA != 0) _ = haveSmooth(2);
    if (effects & c.GPU_EFFECT_BLOOM != 0) _ = haveBloom();
    if (effects & c.GPU_EFFECT_SHAFTS != 0) _ = haveShafts();
    const depths = c.GPU_EFFECT_OCCLUSION | c.GPU_EFFECT_SHINE | c.GPU_EFFECT_SHADOWS | c.GPU_EFFECT_SOFT;
    if (effects & depths != 0 and haveDepths()) {
        if (effects & c.GPU_EFFECT_OCCLUSION != 0) _ = (depthReadable() or haveAllDepths()) and haveOcclusion();
        if (effects & c.GPU_EFFECT_SHINE != 0) _ = haveAllDepths() and haveShine();
        if (effects & (c.GPU_EFFECT_SHADOWS | c.GPU_EFFECT_SOFT) != 0 and haveSoft() and effects & c.GPU_EFFECT_SHADOWS != 0) _ = haveShadows();
    }
    swapTargets();
    // once the view has been enlarged
    if (effects & c.GPU_EFFECT_SHARPEN != 0) _ = haveSharpener();
}

// ---- smoother edges in what has been drawn (FXAA, SMAA) ----------------------

fn createSmoothTarget() ?*c.SDL_GPUTexture {
    return createTexture(scene_format, dims.scene[0], dims.scene[1], 1, c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER);
}

fn createSmoothed() bool {
    if (smoothed == null) smoothed = createSmoothTarget();
    return smoothed != null;
}

fn createFxaa() bool {
    if (!createSmoothed()) return false;
    fxaa.pipe = createSmoothPipeline(shader_fxaa, 1) orelse return false;
    return true;
}

fn createSharpener() bool {
    if (!createSmoothed()) return false;
    sharpener.pipe = createSmoothPipeline(shader_sharpen, 1) orelse return false;
    return true;
}

fn createSmaa() bool {
    if (!createSmoothed()) return false;
    smaa.edges = createSmoothTarget() orelse return false;
    smaa.weights = createSmoothTarget() orelse return false;
    smaa.area = createTable(2, smaa_area, smaa_area_size) orelse return false;
    smaa.search = createTable(1, smaa_search, smaa_search_size) orelse return false;
    smaa.edges_pipe = createSmoothPipeline(shader_smaa_edges, 1) orelse return false;
    smaa.weights_pipe = createSmoothPipeline(shader_smaa_weights, 3) orelse return false;
    smaa.blend_pipe = createSmoothPipeline(shader_smaa_blend, 2) orelse return false;
    return true;
}

/// A texture with `channels` bytes for a pixel in `table`, the first red
fn createGrains() ?*c.SDL_GPUTexture {
    const rgba = gpa.create([grain.size * grain.size][4]u8) catch return null;
    defer gpa.destroy(rgba);
    grain.fill(rgba);
    const t = createTexture(image_format, grain.size, grain.size, 1, c.SDL_GPU_TEXTUREUSAGE_SAMPLER) orelse return null;
    uploadTexture(t, 0, grain.size, grain.size, @ptrCast(rgba), false);
    return t;
}

fn createTable(comptime channels: usize, comptime table: []const u8, comptime size: [2]u32) ?*c.SDL_GPUTexture {
    const count = size[0] * size[1];
    comptime std.debug.assert(table.len == count * channels);
    const rgba = gpa.alloc([4]u8, count) catch return null;
    defer gpa.free(rgba);
    for (rgba, 0..) |*p, i| {
        p.* = .{ 0, 0, 0, 255 };
        p[0..channels].* = table[i * channels ..][0..channels].*;
    }
    const t = createTexture(image_format, size[0], size[1], 1, c.SDL_GPU_TEXTUREUSAGE_SAMPLER) orelse return null;
    uploadTexture(t, 0, size[0], size[1], @ptrCast(rgba.ptr), false);
    return t;
}

fn createSmoothPipeline(code: ShaderCode, textures_read: u32) ?*c.SDL_GPUGraphicsPipeline {
    const frag = createShader(code, c.SDL_GPU_SHADERSTAGE_FRAGMENT, textures_read, 1) orelse return null;
    defer c.SDL_ReleaseGPUShader(device, frag); // the pipeline keeps what it needs
    return createFullPipeline(frag, scene_format, c.SDL_GPU_SAMPLECOUNT_1, .replace);
}

fn releaseSmaa() void {
    for ([_]?*c.SDL_GPUTexture{ smaa.edges, smaa.weights, smaa.area, smaa.search }) |t| {
        if (t) |x| c.SDL_ReleaseGPUTexture(device, x);
    }
    for ([_]?*c.SDL_GPUGraphicsPipeline{ smaa.edges_pipe, smaa.weights_pipe, smaa.blend_pipe }) |p| {
        if (p) |x| c.SDL_ReleaseGPUGraphicsPipeline(device, x);
    }
    smaa = .{};
}

/// Draws over all of a target, or `part` of it, from `from`
fn smoothPass(cb: *c.SDL_GPUCommandBuffer, pipe: ?*c.SDL_GPUGraphicsPipeline, target: *const c.SDL_GPUColorTargetInfo, part: ?c.SDL_Rect, from: []const c.SDL_GPUTextureSamplerBinding) void {
    const pass = c.SDL_BeginGPURenderPass(cb, target, 1, null) orelse return;
    defer c.SDL_EndGPURenderPass(pass);
    c.SDL_BindGPUGraphicsPipeline(pass, pipe);
    if (part) |p| c.SDL_SetGPUScissor(pass, &p);
    c.SDL_BindGPUFragmentSamplers(pass, 0, from.ptr, cast(u32, from.len));
    c.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
}

/// Makes what this way takes, once; false if that doesn't work
fn haveSmooth(mode: c_int) bool {
    const quick = mode == 1;
    const state = if (quick) &fxaa.state else &smaa.state;
    if (state.* == .none) {
        catchUp();
        const made = if (quick) createFxaa() else createSmaa();
        if (!made) {
            eng.print("GPU renderer: r_edgeAA {d} doesn't work here: {s}\n", .{ mode, sdlError() });
            if (!quick) releaseSmaa();
        }
        state.* = if (made) .ready else .failed;
    }
    return state.* == .ready;
}

/// r_edgeAA: smooths the edges in this part of what has been drawn (GL window
/// coordinates), before the 2D pictures, which would get blurred.  `mode`: 1
/// for FXAA, SMAA otherwise
export fn UrtGpu_Smooth(mode: c_int, x: c_int, y: c_int, w: c_int, h: c_int) void {
    const area: Area = .{ .x = x, .y = y, .w = w, .h = h };
    if (device == null or !inScene(area) or !haveSmooth(mode)) return;
    put(.{ .smooth = .{ .mode = mode, .area = area } });
}

fn smooth(mode: c_int, a: Area) void {
    const dev = device orelse return;
    const quick = mode == 1;
    const r = rectOf(a);
    const part = clampRect(r.x, r.y, r.w, r.h);
    flush();
    if (scene_fresh) return; // nothing there yet

    const cb = c.SDL_AcquireGPUCommandBuffer(dev) orelse return;
    const sw = cast(f32, dims.scene[0]);
    const sh = cast(f32, dims.scene[1]);
    const uniforms = [2][4]f32{
        .{ 1 / sw, 1 / sh, sw, sh },
        // FXAA's part of the scene; SMAA's passes keep to it by themselves
        .{ cast(f32, part.x), cast(f32, part.y), cast(f32, part.x + part.w), cast(f32, part.y + part.h) },
    };
    c.SDL_PushGPUFragmentUniformData(cb, 0, &uniforms, if (quick) @sizeOf([2][4]f32) else @sizeOf([4]f32));
    var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    target.store_op = c.SDL_GPU_STOREOP_STORE;
    if (!quick) {
        // (ramp_sampler takes the nearest pixel)
        target.load_op = c.SDL_GPU_LOADOP_CLEAR; // to 0: no edges, nothing of the pixels beside
        target.texture = smaa.edges;
        smoothPass(cb, smaa.edges_pipe, &target, part, &.{.{ .texture = scene, .sampler = ramp_sampler }});
        target.texture = smaa.weights;
        smoothPass(cb, smaa.weights_pipe, &target, part, &.{
            .{ .texture = smaa.edges, .sampler = present_sampler },
            .{ .texture = smaa.area, .sampler = present_sampler },
            .{ .texture = smaa.search, .sampler = present_sampler },
        });
    }
    if (quick) {
        replaceScene(cb, fxaa.pipe, &.{.{ .texture = scene, .sampler = present_sampler }});
    } else replaceScene(cb, smaa.blend_pipe, &.{
        .{ .texture = scene, .sampler = present_sampler },
        .{ .texture = smaa.weights, .sampler = present_sampler },
    });
    card.submit(cb);
}

/// Draws the whole scene anew, from itself: `smoothed` takes its place
fn replaceScene(cb: *c.SDL_GPUCommandBuffer, pipe: ?*c.SDL_GPUGraphicsPipeline, from: []const c.SDL_GPUTextureSamplerBinding) void {
    var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    target.load_op = c.SDL_GPU_LOADOP_DONT_CARE;
    target.store_op = c.SDL_GPU_STOREOP_STORE;
    target.texture = smoothed;
    smoothPass(cb, pipe, &target, null, from);
    std.mem.swap(?*c.SDL_GPUTexture, &scene, &smoothed);
    scene_ahead = samples != c.SDL_GPU_SAMPLECOUNT_1;
}

fn haveSharpener() bool {
    if (sharpener.state == .none) {
        catchUp();
        const made = createSharpener();
        if (!made) eng.print("GPU renderer: r_sharpen doesn't work here: {s}\n", .{sdlError()});
        sharpener.state = if (made) .ready else .failed;
    }
    return sharpener.state == .ready;
}

/// r_sharpen: sharpens this part of what has been drawn (GL window coordinates)
/// by `amount`, 0 to 1, before the 2D pictures
export fn UrtGpu_Sharpen(x: c_int, y: c_int, w: c_int, h: c_int, amount: f32) void {
    const area: Area = .{ .x = x, .y = y, .w = w, .h = h };
    if (device == null or !inScene(area) or !haveSharpener()) return;
    put(.{ .sharpen = .{ .area = area, .amount = amount } });
}

fn sharpen(a: Area, amount: f32) void {
    const dev = device orelse return;
    const r = rectOf(a);
    const part = clampRect(r.x, r.y, r.w, r.h);
    flush();
    if (scene_fresh) return; // nothing there yet

    const cb = c.SDL_AcquireGPUCommandBuffer(dev) orelse return;
    c.SDL_PushGPUFragmentUniformData(cb, 0, &SharpenUniforms{
        // the window's pixels: with r_supersample the scene's get averaged
        .step = texelOf(dims.scene) ++ texelOf(dims.win),
        .view = .{ cast(f32, part.x), cast(f32, part.y), cast(f32, part.x + part.w), cast(f32, part.y + part.h) },
        .amount = std.math.clamp(amount, 0, 1),
    }, @sizeOf(SharpenUniforms));
    replaceScene(cb, sharpener.pipe, &.{.{ .texture = scene, .sampler = present_sampler }});
    card.submit(cb);
}

// ---- a glow around what is bright (bloom) ------------------------------------

fn createBloom() bool {
    const usage = c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER;
    // half as large as the other, and as good for a glow
    const small = c.SDL_GPU_TEXTUREFORMAT_R11G11B10_UFLOAT;
    const format: c.SDL_GPUTextureFormat = if (c.SDL_GPUTextureSupportsFormat(device, small, c.SDL_GPU_TEXTURETYPE_2D, usage)) small else bloom_format;
    // the smallest is always about as large a part of the window, and so is
    // the glow, whatever the window's size
    for (&bloom.copies, 0..) |*t, i| {
        const s = Bloom.size(i);
        if (i != 0 and s[1] < 16) break;
        t.* = createTexture(format, s[0], s[1], 1, usage) orelse return false;
        bloom.count = i + 1;
    }
    const down = createShader(shader_bloom_down, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, down);
    const up = createShader(shader_bloom_up, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, up);
    bloom.down = createFullPipeline(down, format, c.SDL_GPU_SAMPLECOUNT_1, .replace) orelse return false;
    bloom.up = createFullPipeline(up, format, c.SDL_GPU_SAMPLECOUNT_1, .add) orelse return false;
    bloom.add = createFullPipeline(up, scene_format, c.SDL_GPU_SAMPLECOUNT_1, .screen) orelse return false;
    return true;
}

fn releaseBloom() void {
    for (bloom.copies) |t| {
        if (t) |x| c.SDL_ReleaseGPUTexture(device, x);
    }
    for ([_]?*c.SDL_GPUGraphicsPipeline{ bloom.down, bloom.up, bloom.add }) |p| {
        if (p) |x| c.SDL_ReleaseGPUGraphicsPipeline(device, x);
    }
    bloom = .{};
}

fn texelOf(size: [2]u32) [2]f32 {
    return .{ 1 / cast(f32, size[0]), 1 / cast(f32, size[1]) };
}

fn haveBloom() bool {
    if (bloom.state == .none) {
        catchUp();
        const made = createBloom();
        if (!made) {
            eng.print("GPU renderer: r_bloom doesn't work here: {s}\n", .{sdlError()});
            releaseBloom();
        }
        bloom.state = if (made) .ready else .failed;
    }
    return bloom.state == .ready;
}

/// r_bloom: adds a glow of `strength` around what is brighter than
/// `threshold` (0 to 1) in this part of what has been drawn (GL window
/// coordinates), before the 2D pictures, which don't glow
export fn UrtGpu_Bloom(x: c_int, y: c_int, w: c_int, h: c_int, strength: f32, threshold: f32) void {
    const area: Area = .{ .x = x, .y = y, .w = w, .h = h };
    if (device == null or !inScene(area) or !haveBloom()) return;
    put(.{ .bloom = .{ .area = area, .strength = strength, .threshold = threshold } });
}

fn addBloom(a: Area, strength: f32, threshold: f32) void {
    const dev = device orelse return;
    const r = rectOf(a);
    const part = clampRect(r.x, r.y, r.w, r.h);
    flush();
    if (scene_fresh) return; // nothing there yet

    const cb = c.SDL_AcquireGPUCommandBuffer(dev) orelse return;
    const scene_texel = texelOf(dims.scene);
    var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    target.store_op = c.SDL_GPU_STOREOP_STORE;
    target.load_op = c.SDL_GPU_LOADOP_DONT_CARE;
    for (bloom.copies[0..bloom.count], 0..) |copy, i| {
        var u: BloomUniforms = .{ .texel = texelOf(Bloom.size(i)), .from = scene_texel };
        if (i == 0) {
            u.threshold = std.math.clamp(threshold, 0, 0.99);
            u.view = .{
                cast(f32, part.x) * scene_texel[0],          cast(f32, part.y) * scene_texel[1],
                cast(f32, part.x + part.w) * scene_texel[0], cast(f32, part.y + part.h) * scene_texel[1],
            };
        } else u.from = texelOf(Bloom.size(i - 1));
        c.SDL_PushGPUFragmentUniformData(cb, 0, &u, @sizeOf(BloomUniforms));
        target.texture = copy;
        smoothPass(cb, bloom.down, &target, null, &.{.{ .texture = if (i == 0) scene else bloom.copies[i - 1], .sampler = present_sampler }});
    }
    target.load_op = c.SDL_GPU_LOADOP_LOAD;
    var i = bloom.count - 1;
    while (0 < i) : (i -= 1) {
        c.SDL_PushGPUFragmentUniformData(cb, 0, &BloomUniforms{ .texel = texelOf(Bloom.size(i - 1)), .from = texelOf(Bloom.size(i)) }, @sizeOf(BloomUniforms));
        target.texture = bloom.copies[i - 1];
        smoothPass(cb, bloom.up, &target, null, &.{.{ .texture = bloom.copies[i], .sampler = present_sampler }});
    }
    target.texture = scene;
    scene_ahead = samples != c.SDL_GPU_SAMPLECOUNT_1;
    c.SDL_PushGPUFragmentUniformData(cb, 0, &BloomUniforms{
        .texel = scene_texel,
        .from = texelOf(Bloom.size(0)),
        .threshold = 0,
        .strength = strength / cast(f32, bloom.count),
    }, @sizeOf(BloomUniforms));
    smoothPass(cb, bloom.add, &target, part, &.{.{ .texture = bloom.copies[0], .sampler = present_sampler }});
    card.submit(cb);
}

// ---- light from the sun, past what hides it (r_sunShafts) ---------------------

fn createShafts() bool {
    const sky_format = c.SDL_GPU_TEXTUREFORMAT_R8_UNORM;
    const usage = c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER;
    shafts.sky = createTexture(sky_format, dims.scene[0], dims.scene[1], 1, usage) orelse return false;
    if (samples != c.SDL_GPU_SAMPLECOUNT_1)
        shafts.sky_ms = createTarget(sky_format, c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET) orelse return false;
    const size = Shafts.size();
    for ([_]*?*c.SDL_GPUTexture{ &shafts.light[0], &shafts.light[1], &shafts.shown[0], &shafts.shown[1] }) |t| t.* = createTexture(bloom_format, size[0], size[1], 1, usage) orelse return false;

    const find = createShader(shader_shafts_sky, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 0) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, find);
    const gather = createShader(shader_shafts_light, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 2, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, gather);
    const blur = createShader(shader_shafts_blur, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, blur);
    const ease = createShader(shader_shafts_ease, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 2, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, ease);
    const add = createShader(shader_shafts_add, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, add);
    const one = c.SDL_GPU_SAMPLECOUNT_1;
    shafts.find = createFullPipeline(find, sky_format, samples, .behind) orelse return false;
    shafts.gather = createFullPipeline(gather, bloom_format, one, .replace) orelse return false;
    shafts.blur = createFullPipeline(blur, bloom_format, one, .replace) orelse return false;
    shafts.ease = createFullPipeline(ease, bloom_format, one, .replace) orelse return false;
    shafts.add = createFullPipeline(add, scene_format, c.SDL_GPU_SAMPLECOUNT_1, .screen) orelse return false;
    return true;
}

fn haveShafts() bool {
    if (shafts.state == .none) {
        catchUp();
        const made = createShafts();
        if (!made) {
            eng.print("GPU renderer: r_sunShafts doesn't work here: {s}\n", .{sdlError()});
            releaseShafts();
        }
        shafts.state = if (made) .ready else .failed;
    }
    return shafts.state == .ready;
}

fn releaseShafts() void {
    for ([_]?*c.SDL_GPUTexture{ shafts.sky_ms, shafts.sky } ++ shafts.light ++ shafts.shown) |t| {
        if (t) |x| c.SDL_ReleaseGPUTexture(device, x);
    }
    for ([_]?*c.SDL_GPUGraphicsPipeline{ shafts.find, shafts.gather, shafts.blur, shafts.ease, shafts.add }) |p| {
        if (p) |x| c.SDL_ReleaseGPUGraphicsPipeline(device, x);
    }
    shafts = .{};
}

/// The part of the view `r` that shafts_light.slang takes light from, and a
/// little more; null if there is none, as the sun is too far outside
fn nearSun(size: *const Size, r: anytype, sun: *const [3]f32, slope: *const [2]f32) ?c.SDL_Rect {
    const parts = 16;
    var low: [2]i32 = @splat(parts);
    var high: [2]i32 = @splat(-1);
    for (0..parts + 1) |row| for (0..parts + 1) |column| {
        const right = (cast(f32, column) * 2 / parts - 1) * slope[0];
        const up = (1 - cast(f32, row) * 2 / parts) * slope[1];
        const cosine = (right * sun[0] + up * sun[1] + sun[2]) / @sqrt(right * right + up * up + 1);
        if (cosine < 0.88) continue;
        const at = [2]i32{ cast(i32, column), cast(i32, row) };
        for (&low, &high, at) |*l, *h, x| {
            l.* = @min(l.*, x - 1);
            h.* = @max(h.*, x + 1);
        }
    };
    if (high[0] < 0) return null;
    const x = r.x + @divFloor(r.w * @max(low[0], 0), parts);
    const y = r.y + @divFloor(r.h * @max(low[1], 0), parts);
    const part = clampIn(size, x, y, r.x + @divFloor(r.w * @min(high[0], parts), parts) - x, r.y + @divFloor(r.h * @min(high[1], parts), parts) - y);
    return if (0 < part.w and 0 < part.h) part else null;
}

/// Where in `part` the depth buffer still has nothing: the sky, which is drawn
/// as far away as can be
fn findSky(cb: *c.SDL_GPUCommandBuffer, part: c.SDL_Rect) void {
    var color = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    color.texture = shafts.sky;
    color.load_op = c.SDL_GPU_LOADOP_CLEAR;
    color.store_op = c.SDL_GPU_STOREOP_STORE;
    if (shafts.sky_ms) |ms| {
        color.texture = ms;
        color.resolve_texture = shafts.sky;
        color.store_op = c.SDL_GPU_STOREOP_RESOLVE;
    }
    var ds = std.mem.zeroes(c.SDL_GPUDepthStencilTargetInfo);
    ds.texture = depth;
    ds.load_op = c.SDL_GPU_LOADOP_LOAD;
    ds.store_op = c.SDL_GPU_STOREOP_STORE;
    ds.stencil_load_op = c.SDL_GPU_LOADOP_LOAD;
    ds.stencil_store_op = c.SDL_GPU_STOREOP_STORE;
    const pass = c.SDL_BeginGPURenderPass(cb, &color, 1, &ds) orelse return;
    defer c.SDL_EndGPURenderPass(pass);
    c.SDL_BindGPUGraphicsPipeline(pass, shafts.find);
    c.SDL_SetGPUViewport(pass, &.{ .x = 0, .y = 0, .w = cast(f32, dims.scene[0]), .h = cast(f32, dims.scene[1]), .min_depth = 1, .max_depth = 1 });
    c.SDL_SetGPUScissor(pass, &part);
    c.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
}

/// r_sunShafts: adds light of `strength` that comes from the sky around the
/// sun and past what hides it, in this part of what has been drawn (GL window
/// coordinates), before the 2D pictures.  `sun`: where it is, one unit away,
/// right, up and ahead (more than 0), or null if none is seen: the light that
/// was there then goes over some frames.  `slope`: how far right and up the
/// view goes, one ahead
export fn UrtGpu_Shafts(x: c_int, y: c_int, w: c_int, h: c_int, sun_seen: ?*const [3]f32, slope: *const [2]f32, camera: *const c.gpuCamera_t, strength: f32) void {
    const area: Area = .{ .x = x, .y = y, .w = w, .h = h };
    if (device == null or !inScene(area) or !(0 < slope[0]) or !(0 < slope[1])) return;
    const sun: ?[3]f32 = if (sun_seen) |s| s.* else null;
    if (shafts.state == .none) { // it's enough to make them when the sun is seen
        const r = rec_dims.rect(.{ .x = x, .y = y, .w = w, .h = h });
        if (sunNear(&rec_dims, r, &sun, slope) == null) return;
    }
    if (!haveShafts()) return;
    put(.{ .shafts = .{ .area = area, .sun = sun, .slope = slope.*, .camera = camera.*, .strength = strength } });
}

fn sunNear(size: *const Size, r: anytype, seen: *const ?[3]f32, slope: *const [2]f32) ?c.SDL_Rect {
    const sun = if (seen.*) |*s| s else return null;
    return if (0 < sun[2]) nearSun(size, r, sun, slope) else null;
}

fn addShafts(a: Area, sun_seen: *const ?[3]f32, slope: *const [2]f32, camera: *const c.gpuCamera_t, strength: f32) void {
    const dev = device orelse return;
    const r = rectOf(a);
    const part = clampRect(r.x, r.y, r.w, r.h);
    const near = sunNear(&dims, r, sun_seen, slope);
    flush();
    if (scene_fresh) return; // nothing there yet
    const step_or_none, const now = shaft_ease.next(shafts.last, .{
        .axis = camera.axis,
        .origin = camera.origin,
        .time = camera.time,
        .view = .{ a.x, a.y, a.w, a.h },
        .slope = slope.*,
    }, near != null);
    shafts.last = now;
    const step = step_or_none orelse return;

    const cb = c.SDL_AcquireGPUCommandBuffer(dev) orelse {
        shafts.last = null;
        return;
    };
    defer card.submit(cb);
    const scene_texel = texelOf(dims.scene);
    var u: ShaftUniforms = .{
        .view = .{
            cast(f32, r.x) * scene_texel[0],       cast(f32, r.y) * scene_texel[1],
            cast(f32, r.x + r.w) * scene_texel[0], cast(f32, r.y + r.h) * scene_texel[1],
        },
        .sun = @splat(0),
        .slope = slope.*,
        .texel = texelOf(Shafts.size()),
        .center = .{ 0, 0 },
        .old_slope = step.slope,
        .up = step.up,
        .down = step.down,
        .old = if (step.old) 1 else 0,
    };
    for (&u.turn, step.turn) |*to, row| to.* = row ++ .{0};
    if (near) |around| {
        lightShafts(cb, &u, &sun_seen.*.?, around);
        u.strength = strength;
    }

    var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    target.store_op = c.SDL_GPU_STOREOP_STORE;
    target.load_op = c.SDL_GPU_LOADOP_DONT_CARE;
    const old = shafts.shown[shafts.latest];
    shafts.latest ^= 1;
    target.texture = shafts.shown[shafts.latest];
    c.SDL_PushGPUFragmentUniformData(cb, 0, &u, @sizeOf(ShaftUniforms));
    smoothPass(cb, shafts.ease, &target, null, &.{
        .{ .texture = shafts.light[1], .sampler = present_sampler },
        .{ .texture = old, .sampler = present_sampler },
    });

    target.load_op = c.SDL_GPU_LOADOP_LOAD;
    target.texture = scene;
    scene_ahead = samples != c.SDL_GPU_SAMPLECOUNT_1;
    u.texel = scene_texel;
    c.SDL_PushGPUFragmentUniformData(cb, 0, &u, @sizeOf(ShaftUniforms));
    smoothPass(cb, shafts.add, &target, part, &.{.{ .texture = shafts.shown[shafts.latest], .sampler = present_sampler }});
}

/// The light as it should be in this frame, into shafts.light[1]
fn lightShafts(cb: *c.SDL_GPUCommandBuffer, u: *ShaftUniforms, sun: *const [3]f32, near: c.SDL_Rect) void {
    u.sun = sun.* ++ .{0};
    u.center = .{
        std.math.lerp(u.view[0], u.view[2], 0.5 + 0.5 * sun[0] / (sun[2] * u.slope[0])),
        std.math.lerp(u.view[1], u.view[3], 0.5 - 0.5 * sun[1] / (sun[2] * u.slope[1])),
    };
    findSky(cb, near);
    var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    target.store_op = c.SDL_GPU_STOREOP_STORE;
    target.load_op = c.SDL_GPU_LOADOP_DONT_CARE;
    target.texture = shafts.light[0];
    c.SDL_PushGPUFragmentUniformData(cb, 0, u, @sizeOf(ShaftUniforms));
    smoothPass(cb, shafts.gather, &target, null, &.{
        .{ .texture = scene, .sampler = present_sampler },
        .{ .texture = shafts.sky, .sampler = present_sampler },
    });
    // the last pass looks at places that are a quarter closer to the sun each
    for ([_]f32{ 0.25 / 36.0, 0.25 / 6.0, 0.25 }, 0..) |span, i| {
        u.span = span;
        c.SDL_PushGPUFragmentUniformData(cb, 0, u, @sizeOf(ShaftUniforms));
        target.texture = shafts.light[(i + 1) % 2];
        smoothPass(cb, shafts.blur, &target, null, &.{.{ .texture = shafts.light[i % 2], .sampler = present_sampler }});
    }
}

// ---- less light where surfaces meet (ambient occlusion) ----------------------

fn createDepths() bool {
    depths_pass.buffer = createTexture(depth_format, dims.mask()[0], dims.mask()[1], 1, c.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET) orelse return false;
    for (&depths_pass.draw, &shader_occlusion_z, 1..) |*pair, *codes, targets| for (pair, codes) |*pipes, code| {
        const z = createShader(code, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
        defer c.SDL_ReleaseGPUShader(device, z);
        for (pipes, 0..) |*p, cull| p.* = createPipeline(.{ .cull = @intCast(cull), .depth_test = true, .depth_write = true }, .{
            .frag = z,
            .format = depths_format,
            .count = c.SDL_GPU_SAMPLECOUNT_1,
            .targets = cast(u32, targets),
        }) orelse return false;
    };
    if (!depth_read) return true;
    const same = createShader(shader_occlusion_half, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, same);
    depths_pass.copy = createFullPipeline(same, depths_format, c.SDL_GPU_SAMPLECOUNT_1, .replace) orelse return false;
    for (&depths_pass.mark, &shader_occlusion_z[0]) |*pipes, code| {
        const z = createShader(code, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
        defer c.SDL_ReleaseGPUShader(device, z);
        for (pipes, 0..) |*p, cull| p.* = createPipeline(.{ .cull = @intCast(cull), .depth_test = true }, .{
            .frag = z,
            .format = depths_format,
            .count = c.SDL_GPU_SAMPLECOUNT_1,
        }) orelse return false;
    }
    return true;
}

/// The shaded part and the pixels next to it that shadow_mask.slang looks at
fn shadedAndNext(shaded_part: ?c.SDL_Rect) ?c.SDL_Rect {
    const r = shaded_part orelse return null;
    const x = @max(r.x - 2, 0);
    const y = @max(r.y - 2, 0);
    const right = @min(r.x + r.w + 2, cast(c_int, dims.scene[0]));
    const below = @min(r.y + r.h + 2, cast(c_int, dims.scene[1]));
    return .{ .x = x, .y = y, .w = right - x, .h = below - y };
}

/// Whether the scene's depth is there for shaders, of the size they expect
fn depthReadable() bool {
    return depth_read and std.mem.eql(u32, &dims.mask(), &dims.scene);
}

/// The map's depth from the scene's: a copy, in which what isn't the map is then
/// drawn as far away as can be.  Only of a part of it, if one is given
fn mapDepths(cb: *c.SDL_GPUCommandBuffer, first: usize, part: ?c.SDL_Rect) void {
    var color = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    color.texture = soft.depths;
    color.load_op = c.SDL_GPU_LOADOP_DONT_CARE;
    color.store_op = c.SDL_GPU_STOREOP_STORE;
    var u = std.mem.zeroes(OcclusionUniforms);
    u.depth_texel = texelOf(dims.scene);
    u.each = 1;
    c.SDL_PushGPUFragmentUniformData(cb, 0, &u, @sizeOf(OcclusionUniforms));
    smoothPass(cb, depths_pass.copy, &color, part, &.{.{ .texture = depth, .sampler = ramp_sampler }});
    for (play.cmds.items[first..]) |*cmd| {
        if (!cmd.map and drawsDepth(cmd)) break;
    } else return;
    color.load_op = c.SDL_GPU_LOADOP_LOAD;
    var ds = std.mem.zeroes(c.SDL_GPUDepthStencilTargetInfo);
    ds.texture = depth;
    ds.load_op = c.SDL_GPU_LOADOP_LOAD;
    ds.store_op = c.SDL_GPU_STOREOP_STORE;
    ds.stencil_load_op = c.SDL_GPU_LOADOP_LOAD;
    ds.stencil_store_op = c.SDL_GPU_STOREOP_STORE;
    const pass = c.SDL_BeginGPURenderPass(cb, &color, 1, &ds) orelse return;
    defer c.SDL_EndGPURenderPass(pass);
    drawAgain(cb, pass, first, .others, &depths_pass.mark);
}

fn releaseDepths() void {
    if (depths_pass.buffer) |x| c.SDL_ReleaseGPUTexture(device, x);
    for (depths_pass.draw) |pair| for (pair) |pipes| for (pipes) |p| if (p) |x| c.SDL_ReleaseGPUGraphicsPipeline(device, x);
    if (depths_pass.copy) |x| c.SDL_ReleaseGPUGraphicsPipeline(device, x);
    for (depths_pass.mark) |pipes| for (pipes) |p| if (p) |x| c.SDL_ReleaseGPUGraphicsPipeline(device, x);
    depths_pass = .{};
    if (soft.depths) |x| c.SDL_ReleaseGPUTexture(device, x);
    soft = .{};
}

/// Makes what draws depths, once; false if that doesn't work
fn haveDepths() bool {
    if (depths_pass.state == .none) {
        catchUp();
        const made = createDepths();
        if (!made) {
            eng.print("GPU renderer: r_ssao, r_softSmoke, r_playerShadows and r_shine don't work here: {s}\n", .{sdlError()});
            releaseDepths();
        }
        depths_pass.state = if (made) .ready else .failed;
    }
    return depths_pass.state == .ready;
}

/// The same for the map's depth
fn haveSoft() bool {
    if (soft.state == .none) {
        catchUp();
        soft.depths = createTexture(depths_format, dims.mask()[0], dims.mask()[1], 1, c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER);
        if (soft.depths == null) eng.print("GPU renderer: r_softSmoke doesn't work here: {s}\n", .{sdlError()});
        soft.state = if (soft.depths != null) .ready else .failed;
    }
    return soft.state == .ready;
}

fn createOcclusion() bool {
    const usage = c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER;
    const half = Occlusion.size();
    const padded = Occlusion.padded();
    occlusion.half = createTexture(depths_format, padded[0], padded[1], Occlusion.levels(), usage) orelse return false;
    for (&occlusion.light) |*t| t.* = createTexture(occlusion_light_format, half[0], half[1], 1, usage) orelse return false;

    const halve = createShader(shader_occlusion_half, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, halve);
    const make = createShader(shader_occlusion_make, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, make);
    const blur = createShader(shader_occlusion_blur, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, blur);
    const add = createShader(shader_occlusion_add, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 3, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, add);

    const one = c.SDL_GPU_SAMPLECOUNT_1;
    occlusion.halve = createFullPipeline(halve, depths_format, one, .replace) orelse return false;
    occlusion.make = createFullPipeline(make, occlusion_light_format, one, .replace) orelse return false;
    occlusion.blur = createFullPipeline(blur, occlusion_light_format, one, .replace) orelse return false;
    occlusion.add = createFullPipeline(add, scene_format, samples, .multiply) orelse return false;
    return true;
}

fn releaseOcclusion() void {
    for ([_]?*c.SDL_GPUTexture{occlusion.half} ++ occlusion.light) |t| {
        if (t) |x| c.SDL_ReleaseGPUTexture(device, x);
    }
    for ([_]?*c.SDL_GPUGraphicsPipeline{ occlusion.halve, occlusion.make, occlusion.blur, occlusion.add }) |p| {
        if (p) |x| c.SDL_ReleaseGPUGraphicsPipeline(device, x);
    }
    occlusion = .{};
}

/// The first command after the depth buffer was last cleared, which is when a
/// view begins; null if that is no longer recorded
fn viewStart() ?usize {
    var i = rec.cmds.items.len;
    while (0 < i) : (i -= 1) {
        const key: Key = @bitCast(rec.cmds.items[i - 1].pipe_key);
        if (key.clear and key.clear_depth) return i;
    }
    return null;
}

/// Draws the depth of what has been recorded from command `first` on, into one
/// picture or two.  With `only_map` what isn't the map is in the last of them
/// too, hiding it, but as far away as can be: smoke hides as much of a player in
/// front of a wall as before
fn drawDepths(cb: *c.SDL_GPUCommandBuffer, first: usize, into: []const ?*c.SDL_GPUTexture, only_map: bool) void {
    var colors: [2]c.SDL_GPUColorTargetInfo = undefined;
    for (colors[0..into.len], into) |*color, texture| {
        color.* = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
        color.texture = texture;
        color.load_op = c.SDL_GPU_LOADOP_CLEAR;
        color.store_op = c.SDL_GPU_STOREOP_STORE;
        color.clear_color = .{ .r = 1, .g = 0, .b = 0, .a = 0 };
    }
    var ds = std.mem.zeroes(c.SDL_GPUDepthStencilTargetInfo);
    ds.texture = depths_pass.buffer;
    ds.clear_depth = 1;
    ds.load_op = c.SDL_GPU_LOADOP_CLEAR;
    ds.store_op = c.SDL_GPU_STOREOP_STORE;
    ds.stencil_load_op = c.SDL_GPU_LOADOP_DONT_CARE;
    ds.stencil_store_op = c.SDL_GPU_STOREOP_DONT_CARE;
    const pass = c.SDL_BeginGPURenderPass(cb, &colors, cast(u32, into.len), &ds) orelse return;
    defer c.SDL_EndGPURenderPass(pass);
    drawAgain(cb, pass, first, if (only_map) .map else .all, &depths_pass.draw[into.len - 1]);
}

/// What of the commands is drawn again: all, with what isn't the map as far away
/// as can be, or only that; or how shiny what shines is
const Again = enum { all, map, others, shine };

/// Whether the command writes depth, as opaque surfaces do
fn drawsDepth(cmd: *const Cmd) bool {
    const key: Key = @bitCast(cmd.pipe_key);
    return !(key.clear or key.line or key.line_list or !key.depth_test or !key.depth_write);
}

/// `pipes`: for what can have parts cut out, and for what can't
fn drawAgain(cb: *c.SDL_GPUCommandBuffer, pass: *c.SDL_GPURenderPass, first: usize, what: Again, pipes: *const [2][3]?*c.SDL_GPUGraphicsPipeline) void {
    var drawer: Drawer = .init(pass);

    const scale = [2]f32{
        cast(f32, dims.mask()[0]) / cast(f32, dims.scene[0]),
        cast(f32, dims.mask()[1]) / cast(f32, dims.scene[1]),
    };
    var bound: ?*c.SDL_GPUGraphicsPipeline = null;
    var view: ?u32 = null;
    var fs: ?FsUniforms = null;
    var tex: ?i32 = null;
    for (play.cmds.items[first..]) |*cmd| {
        const key: Key = @bitCast(cmd.pipe_key);
        if (!drawsDepth(cmd) or what == .others and cmd.map) continue;
        if (what == .shine and !(0 < cmd.shine[0])) continue;
        const v = &play.views.items[cmd.view];
        const whole = cmd.fs.mode[1] == c.GPU_ATEST_NONE and v.vs.flags[0] == 0;
        const pipe = pipes[@intFromBool(whole)][@min(key.cull, 2)];
        if (bound != pipe) {
            bound = pipe;
            c.SDL_BindGPUGraphicsPipeline(pass, pipe);
        }
        if (view != cmd.view) {
            view = cmd.view;
            var viewport = v.viewport;
            viewport.x *= scale[0];
            viewport.w *= scale[0];
            viewport.y *= scale[1];
            viewport.h *= scale[1];
            c.SDL_SetGPUViewport(pass, &viewport);
            c.SDL_PushGPUVertexUniformData(cb, 0, &v.vs, @sizeOf(VsUniforms));
        }
        var with = cmd.fs;
        if ((what == .map or what == .others) and !cmd.map) with.soft[0] = -1;
        if (what == .shine) with.soft = .{ cmd.shine[0], cmd.shine[1], 0, 0 };
        if (fs == null or !std.mem.eql(u8, std.mem.asBytes(&fs.?), std.mem.asBytes(&with))) {
            fs = with;
            c.SDL_PushGPUFragmentUniformData(cb, 0, &with, @sizeOf(FsUniforms));
        }
        // (the shader for what is whole has it too, but doesn't read it)
        if (tex == null or !whole and tex != cmd.tex[0]) {
            tex = cmd.tex[0];
            c.SDL_BindGPUFragmentSamplers(pass, 0, &binding(cmd.tex[0]), 1);
        }
        drawer.draw(cmd);
    }
}

/// r_ssao: darkens where surfaces are close to others in this view (GL window
/// coordinates), of which the opaque surfaces have been drawn, and with the
/// projection it is drawn with.  What is drawn later isn't changed; with
/// `soften`, it can fade close to the map.  With strength 0, only that.  `gloss`,
/// r_shine: how strongly shiny surfaces reflect what is on the screen
export fn UrtGpu_Occlude(x: c_int, y: c_int, w: c_int, h: c_int, strength: f32, radius: f32, soften: c_int, gloss: f32) void {
    if (device == null) return;
    defer {
        shadow_count = 0;
        rec.shadow_cmds.clearRetainingCapacity();
    }
    const area: Area = .{ .x = x, .y = y, .w = w, .h = h };
    if (!inScene(area)) return;
    const first = viewStart() orelse return;
    if (proj[0] == 0 or proj[5] == 0 or proj[14] == 0 or !haveDepths()) return;
    const shines = 0 < gloss and shinyFrom(first) and haveAllDepths() and haveShine();
    // (what shines is drawn against the other depth buffer)
    const direct = depthReadable() and !shines;
    const dark = 0 < strength and 0 < radius and (direct or haveAllDepths()) and haveOcclusion();
    const shade = shadow_count != 0 and haveSoft() and haveShadows();
    const map = (soften != 0 or shade) and haveSoft();
    if (!dark and !map and !shines) return;
    soft.ready = map and soften != 0; // (else it may be there only in part)
    put(.{ .occlude = .{
        .area = area,
        .proj = proj,
        .first = first,
        .strength = strength,
        .radius = radius,
        .gloss = @min(gloss, 4),
        .dark = dark,
        .map = map,
        .soften = soften != 0,
        .shines = shines,
        .shade = shade,
        .direct = direct,
        .shadow_list = shadow_list,
        .shadow_count = shadow_count,
    } });
}

fn occlude(o: *const Occlude) void {
    const dev = device orelse return;
    const r = rectOf(o.area);
    const part = clampRect(r.x, r.y, r.w, r.h);
    cast_now = o.shadow_list[0..o.shadow_count];
    defer cast_now = &.{};

    const cb = c.SDL_AcquireGPUCommandBuffer(dev) orelse return;
    defer card.submit(cb);
    const in_shade = if (o.shade) shadedPart(part) else null;
    encode(cb, null, .{ .first = o.first, .all = o.dark or o.shines, .map = o.soften and o.map or in_shade != null, .shadows = in_shade != null, .shine = o.shines, .resolve = o.shines and !o.dark and in_shade == null, .direct = o.direct, .part = if (o.soften) null else shadedAndNext(in_shade) });
    if (scene_ahead) return; // that couldn't be drawn
    if (in_shade) |some| shadeMap(cb, r, some, &o.proj, o.shines and !o.dark);
    if (o.dark) darken(cb, r, part, o.strength, o.radius, &o.proj, o.shines, if (o.direct) depth else all_depths);
    if (o.shines) reflectIn(cb, r, part, o.gloss, &o.proj);
}

// ---- what shiny surfaces reflect (r_shine) ------------------------------------

/// Whether something from command `first` on is shiny
fn shinyFrom(first: usize) bool {
    for (rec.cmds.items[first..]) |*cmd| if (!cmd.clear and 0 < cmd.shine[0]) return true;
    return false;
}

fn haveAllDepths() bool {
    if (all_depths == null) {
        catchUp();
        all_depths = createTexture(depths_format, dims.mask()[0], dims.mask()[1], 1, c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER);
    }
    return all_depths != null;
}

fn createShine() bool {
    const usage = c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER;
    const half = Occlusion.size();
    const mask_format = c.SDL_GPU_TEXTUREFORMAT_R8G8_UNORM;
    const seen_format = c.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;
    const levels: u32 = @min(7, std.math.log2_int(u32, @min(half[0], half[1])) + 1);
    shine.mask = createTexture(mask_format, dims.mask()[0], dims.mask()[1], 1, usage) orelse return false;
    shine.colors = createTexture(scene_format, half[0], half[1], levels, usage) orelse return false;
    shine.seen = createTexture(seen_format, half[0], half[1], 1, usage) orelse return false;
    var info = std.mem.zeroes(c.SDL_GPUSamplerCreateInfo);
    info.min_filter = c.SDL_GPU_FILTER_LINEAR;
    info.mag_filter = c.SDL_GPU_FILTER_LINEAR;
    info.mipmap_mode = c.SDL_GPU_SAMPLERMIPMAPMODE_LINEAR;
    info.address_mode_u = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
    info.address_mode_v = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
    info.address_mode_w = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
    info.max_lod = 1000;
    shine.smoothly = c.SDL_CreateGPUSampler(device, &info) orelse return false;

    const mask = createShader(shader_shine_mask, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, mask);
    const trace = createShader(shader_shine_trace, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 3, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, trace);
    const add = createShader(shader_shine_add, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 3, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, add);
    const small = createShader(shader_bloom_down, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, small);
    const one = c.SDL_GPU_SAMPLECOUNT_1;
    for (&shine.draw, 0..) |*p, cull| p.* = createPipeline(.{ .cull = @intCast(cull), .depth_test = true }, .{ .frag = mask, .format = mask_format, .count = one }) orelse return false;
    shine.shrink = createFullPipeline(small, scene_format, one, .replace) orelse return false;
    shine.trace = createFullPipeline(trace, seen_format, one, .replace) orelse return false;
    shine.add = createFullPipeline(add, scene_format, samples, .cover) orelse return false;
    return true;
}

fn releaseShine() void {
    for ([_]?*c.SDL_GPUTexture{ shine.mask, shine.colors, shine.seen }) |t| if (t) |x| c.SDL_ReleaseGPUTexture(device, x);
    for (shine.draw ++ [_]?*c.SDL_GPUGraphicsPipeline{ shine.shrink, shine.trace, shine.add }) |p| if (p) |x| c.SDL_ReleaseGPUGraphicsPipeline(device, x);
    if (shine.smoothly) |x| c.SDL_ReleaseGPUSampler(device, x);
    shine = .{};
}

fn haveShine() bool {
    if (shine.state == .none) {
        catchUp();
        const made = createShine();
        if (!made) {
            eng.print("GPU renderer: r_shine doesn't work here: {s}\n", .{sdlError()});
            releaseShine();
        }
        shine.state = if (made) .ready else .failed;
    }
    return shine.state == .ready;
}

/// How shiny what is seen is, against the depth buffer that drawDepths left
fn drawShine(cb: *c.SDL_GPUCommandBuffer, first: usize) void {
    var color = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    color.texture = shine.mask;
    color.load_op = c.SDL_GPU_LOADOP_CLEAR;
    color.store_op = c.SDL_GPU_STOREOP_STORE;
    var ds = std.mem.zeroes(c.SDL_GPUDepthStencilTargetInfo);
    ds.texture = depths_pass.buffer;
    ds.load_op = c.SDL_GPU_LOADOP_LOAD;
    ds.store_op = c.SDL_GPU_STOREOP_DONT_CARE;
    ds.stencil_load_op = c.SDL_GPU_LOADOP_DONT_CARE;
    ds.stencil_store_op = c.SDL_GPU_STOREOP_DONT_CARE;
    const pass = c.SDL_BeginGPURenderPass(cb, &color, 1, &ds) orelse return;
    defer c.SDL_EndGPURenderPass(pass);
    drawAgain(cb, pass, first, .shine, &.{ shine.draw, shine.draw });
}

/// Puts what shiny surfaces reflect, of what has been drawn, on view `r` in
/// `part` of the scene
fn reflectIn(cb: *c.SDL_GPUCommandBuffer, r: anytype, part: c.SDL_Rect, strength: f32, lens: *const [16]f32) void {
    const scene_texel = texelOf(dims.scene);
    const half_texel = texelOf(Occlusion.size());
    var u: OcclusionUniforms = .{
        .view = .{
            cast(f32, r.x) * scene_texel[0],       cast(f32, r.y) * scene_texel[1],
            cast(f32, r.x + r.w) * scene_texel[0], cast(f32, r.y + r.h) * scene_texel[1],
        },
        .lens = .{ 1 / lens[0], 1 / lens[5], lens[8], lens[9] },
        .range = .{ lens[10], lens[14] },
        .radius = 3000, // how far away what is reflected can be
        .strength = strength,
        .depth_texel = texelOf(dims.mask()),
        .texel = half_texel,
    };
    var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    target.load_op = c.SDL_GPU_LOADOP_DONT_CARE;
    target.store_op = c.SDL_GPU_STOREOP_STORE;
    target.texture = shine.colors;
    c.SDL_PushGPUFragmentUniformData(cb, 0, &BloomUniforms{ .texel = half_texel, .from = scene_texel, .view = @splat(0), .threshold = -2, .strength = 0 }, @sizeOf(BloomUniforms));
    smoothPass(cb, shine.shrink, &target, null, &.{.{ .texture = scene, .sampler = present_sampler }});
    c.SDL_GenerateMipmapsForGPUTexture(cb, shine.colors);

    const depths: c.SDL_GPUTextureSamplerBinding = .{ .texture = all_depths, .sampler = ramp_sampler };
    const mask: c.SDL_GPUTextureSamplerBinding = .{ .texture = shine.mask, .sampler = ramp_sampler };
    c.SDL_PushGPUFragmentUniformData(cb, 0, &u, @sizeOf(OcclusionUniforms));
    target.texture = shine.seen;
    smoothPass(cb, shine.trace, &target, null, &.{ depths, mask, .{ .texture = shine.colors, .sampler = shine.smoothly } });

    u.texel = scene_texel;
    u.along = half_texel;
    c.SDL_PushGPUFragmentUniformData(cb, 0, &u, @sizeOf(OcclusionUniforms));
    smoothPass(cb, shine.add, &ontoScene(false), part, &.{ depths, mask, .{ .texture = shine.seen, .sampler = ramp_sampler } });
}

// ---- the shadows of players (r_playerShadows) ---------------------------------

/// Those that the next UrtGpu_Occlude puts on the map: what was drawn for them
/// (gpuDraw_t.shadow) is theirs by number
export fn UrtGpu_Shadows(count: c_int, list: [*]const c.gpuShadow_t) void {
    shadow_count = @min(cast(usize, @max(count, 0)), shadow_list.len);
    @memcpy(shadow_list[0..shadow_count], list[0..shadow_count]);
}

/// The same vertexes again, for a shadow, instead of another copy of them: a
/// player has thousands.  1 if all of the entity's model is there, which can have
/// any of these numbers of indexes
export fn UrtGpu_ShadowOf(entity: c_int, shadow: c_int, sizes: [*]const c_int, count: c_int) c_int {
    if (device == null) return 0;
    var all: c_int = 0;
    for (rec.drawn.items) |*d| {
        if (d.entity == entity) all +%= d.indexes;
    }
    if (all == 0) return 0;
    for (sizes[0..cast(usize, @max(count, 0))]) |size| {
        if (size == all) break;
    } else return 0;
    const before = rec.shadow_cmds.items.len;
    for (rec.drawn.items) |*d| {
        if (d.entity != entity) continue;
        var cmd = d.from;
        cmd.shadow = cast(u32, shadow);
        rec.shadow_cmds.append(gpa, cmd) catch {
            rec.shadow_cmds.shrinkRetainingCapacity(before);
            return 0;
        };
    }
    return 1;
}

fn createShadows() bool {
    const size = Shadows.row * Shadows.tile;
    const usage = c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER;
    shadows.nearest = createTexture(depths_format, size, size, 1, usage) orelse return false;
    shadows.first = createTexture(depths_format, size, size, 1, usage) orelse return false;
    shadows.buffer = createTexture(depth_format, size, size, 1, c.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET) orelse return false;
    shadows.mask = createTexture(shadow_mask_format, dims.mask()[0], dims.mask()[1], 1, usage) orelse return false;

    const nearest = createShader(shader_shadow_near, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 0) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, nearest);
    const behind = createShader(shader_shadow_first, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, behind);
    const mask = createShader(shader_shadow_mask, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 3, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, mask);
    const add = createShader(shader_shadow_add, c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1) orelse return false;
    defer c.SDL_ReleaseGPUShader(device, add);

    const one = c.SDL_GPU_SAMPLECOUNT_1;
    const key: Key = .{ .depth_test = true, .depth_write = true };
    shadows.clear_pipe = createFullPipeline(sh_clear_frag, depths_format, one, .clear) orelse return false;
    shadows.near_pipe = createPipeline(key, .{ .frag = nearest, .format = depths_format, .count = one }) orelse return false;
    shadows.first_pipe = createPipeline(key, .{ .frag = behind, .format = depths_format, .count = one }) orelse return false;
    shadows.mask_pipe = createFullPipeline(mask, shadow_mask_format, one, .least) orelse return false;
    shadows.add_pipe = createFullPipeline(add, scene_format, samples, .multiply) orelse return false;
    return true;
}

fn releaseShadows() void {
    for ([_]?*c.SDL_GPUTexture{ shadows.nearest, shadows.first, shadows.buffer, shadows.mask }) |t| {
        if (t) |x| c.SDL_ReleaseGPUTexture(device, x);
    }
    for ([_]?*c.SDL_GPUGraphicsPipeline{ shadows.clear_pipe, shadows.near_pipe, shadows.first_pipe, shadows.mask_pipe, shadows.add_pipe }) |p| {
        if (p) |x| c.SDL_ReleaseGPUGraphicsPipeline(device, x);
    }
    shadows = .{};
}

/// Makes what they need, once; false if that doesn't work
fn haveShadows() bool {
    if (shadows.state == .none) {
        catchUp();
        const made = createShadows();
        if (!made) {
            eng.print("GPU renderer: r_playerShadows doesn't work here: {s}\n", .{sdlError()});
            releaseShadows();
        }
        shadows.state = if (made) .ready else .failed;
    }
    return shadows.state == .ready;
}

/// The light's projection for a tile, from the eye's space
fn lightProjection(s: *const c.gpuShadow_t) [16]f32 {
    var m: [16]f32 = @splat(0);
    for (0..4) |i| {
        m[i * 4] = s.across[i] / s.extent;
        m[i * 4 + 1] = s.down[i] / s.extent;
        m[i * 4 + 2] = 2 * s.away[i] / s.depth;
    }
    m[14] -= 1; // GL's, from -1 to 1
    m[15] = 1;
    return m;
}

/// What is drawn next goes into what shadow `i` uses of its tile
fn useTile(pass: *c.SDL_GPURenderPass, i: usize, min_depth: f32) void {
    const at = Shadows.corner(i);
    const size = std.math.clamp(cast_now[i].pixels, 1, Shadows.tile);
    c.SDL_SetGPUViewport(pass, &.{ .x = cast(f32, at[0]), .y = cast(f32, at[1]), .w = cast(f32, size), .h = cast(f32, size), .min_depth = min_depth, .max_depth = 1 });
    c.SDL_SetGPUScissor(pass, &.{ .x = cast(c_int, at[0]), .y = cast(c_int, at[1]), .w = size, .h = size });
}

/// The players as the light sees them, then what of the map is behind them
fn drawShadowPictures(cb: *c.SDL_GPUCommandBuffer) void {
    for ([_]?*c.SDL_GPUTexture{ shadows.nearest, shadows.first }, [_]?*c.SDL_GPUGraphicsPipeline{ shadows.near_pipe, shadows.first_pipe }, 0..) |into, pipe, which| {
        var color = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
        color.texture = into;
        // only the tiles that are used are cleared, below: all of them take a
        // slow card longer than the players do
        color.load_op = c.SDL_GPU_LOADOP_DONT_CARE;
        color.store_op = c.SDL_GPU_STOREOP_STORE;
        var ds = std.mem.zeroes(c.SDL_GPUDepthStencilTargetInfo);
        ds.texture = shadows.buffer;
        ds.load_op = c.SDL_GPU_LOADOP_DONT_CARE;
        ds.store_op = c.SDL_GPU_STOREOP_DONT_CARE;
        ds.stencil_load_op = c.SDL_GPU_LOADOP_DONT_CARE;
        ds.stencil_store_op = c.SDL_GPU_STOREOP_DONT_CARE;
        const pass = c.SDL_BeginGPURenderPass(cb, &color, 1, &ds) orelse return;
        defer c.SDL_EndGPURenderPass(pass);
        c.SDL_BindGPUGraphicsPipeline(pass, shadows.clear_pipe);
        c.SDL_PushGPUFragmentUniformData(cb, 0, &[4]f32{ 1, 0, 0, 1 }, @sizeOf([4]f32));
        for (0..cast_now.len) |i| {
            useTile(pass, i, 1); // (all of it is as far away as can be)
            c.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
        }
        c.SDL_BindGPUGraphicsPipeline(pass, pipe);
        var drawer: Drawer = .init(pass);
        if (which == 1) c.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = shadows.nearest, .sampler = ramp_sampler }, 1);
        for (play.shadow_cmds.items) |*cmd| {
            const i = (cmd.shadow - 1) / 2;
            if ((cmd.shadow - 1) % 2 != which or cast_now.len <= i) continue;
            useTile(pass, i, 0);
            const vs: VsUniforms = .{ .proj = lightProjection(&cast_now[i]), .modelview = play.views.items[cmd.view].vs.modelview, .clip_plane = @splat(0), .flags = @splat(0) };
            c.SDL_PushGPUVertexUniformData(cb, 0, &vs, @sizeOf(VsUniforms));
            drawer.draw(cmd);
        }
    }
}

/// Where a player's shadow can be, in the mask; null if that is outside of it
fn maskPart(s: *const c.gpuShadow_t) ?c.SDL_Rect {
    const seen = dims.maskRect(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h });
    const w = cast(i32, dims.mask()[0]);
    const h = cast(i32, dims.mask()[1]);
    const x0 = std.math.clamp(seen.x, 0, w);
    const x1 = std.math.clamp(seen.x + seen.w, 0, w);
    const y0 = std.math.clamp(seen.y, 0, h);
    const y1 = std.math.clamp(seen.y + seen.h, 0, h);
    return if (x0 < x1 and y0 < y1) .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 } else null;
}

/// What of `part` of the scene the shadows are in, all of them; null if none is
fn shadedPart(part: c.SDL_Rect) ?c.SDL_Rect {
    var all: ?shaded.Box = null;
    for (cast_now) |*s| {
        const p = maskPart(s) orelse continue;
        all = shaded.around(all, .{ p.x, p.y, p.x + p.w, p.y + p.h });
    }
    const box = shaded.inScene(all orelse return null, dims.mask(), dims.scene, .{ part.x, part.y, part.x + part.w, part.y + part.h }) orelse return null;
    return .{ .x = box[0], .y = box[1], .w = box[2] - box[0], .h = box[3] - box[1] };
}

/// Puts the shadows on view `r`, in `part` of the scene.  Where two meet the
/// darker one counts, not both
fn shadeMap(cb: *c.SDL_GPUCommandBuffer, r: anytype, part: c.SDL_Rect, lens: *const [16]f32, read: bool) void {
    const scene_texel = texelOf(dims.scene);
    {
        var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
        target.texture = shadows.mask;
        target.load_op = c.SDL_GPU_LOADOP_CLEAR;
        target.store_op = c.SDL_GPU_STOREOP_STORE;
        target.clear_color = .{ .r = 1, .g = 1, .b = 1, .a = 1 };
        const pass = c.SDL_BeginGPURenderPass(cb, &target, 1, null) orelse return;
        defer c.SDL_EndGPURenderPass(pass);
        c.SDL_BindGPUGraphicsPipeline(pass, shadows.mask_pipe);
        const binds = [3]c.SDL_GPUTextureSamplerBinding{
            .{ .texture = soft.depths, .sampler = ramp_sampler },
            .{ .texture = shadows.nearest, .sampler = ramp_sampler },
            .{ .texture = shadows.first, .sampler = ramp_sampler },
        };
        c.SDL_BindGPUFragmentSamplers(pass, 0, &binds, 3);
        for (cast_now, 0..) |*s, i| {
            c.SDL_SetGPUScissor(pass, &(maskPart(s) orelse continue));
            const at = Shadows.corner(i);
            const size = Shadows.row * Shadows.tile;
            const u: ShadowUniforms = .{
                .view = .{
                    cast(f32, r.x) * scene_texel[0],       cast(f32, r.y) * scene_texel[1],
                    cast(f32, r.x + r.w) * scene_texel[0], cast(f32, r.y + r.h) * scene_texel[1],
                },
                .lens = .{ 1 / lens[0], 1 / lens[5], lens[8], lens[9] },
                .across = s.across,
                .down = s.down,
                .away = s.away,
                .range = .{ lens[10], lens[14] },
                .texel = texelOf(dims.mask()),
                .tile = .{ cast(f32, at[0]) / size, cast(f32, at[1]) / size },
                .extent = s.extent,
                .depth = s.depth,
                .fade = s.fade,
                .strength = s.strength,
                .pixels = cast(f32, std.math.clamp(s.pixels, 1, Shadows.tile)),
            };
            c.SDL_PushGPUFragmentUniformData(cb, 0, &u, @sizeOf(ShadowUniforms));
            c.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
        }
    }
    c.SDL_PushGPUFragmentUniformData(cb, 0, &[4]f32{ scene_texel[0], scene_texel[1], 0, 0 }, @sizeOf([4]f32));
    smoothPass(cb, shadows.add_pipe, &ontoScene(read), part, &.{.{ .texture = shadows.mask, .sampler = present_sampler }});
}

/// Makes what ambient occlusion needs, once; false if that doesn't work
fn haveOcclusion() bool {
    if (occlusion.state == .none) {
        catchUp();
        const made = createOcclusion();
        if (!made) {
            eng.print("GPU renderer: r_ssao doesn't work here: {s}\n", .{sdlError()});
            releaseOcclusion();
        }
        occlusion.state = if (made) .ready else .failed;
    }
    return occlusion.state == .ready;
}

/// Adds the occlusion of view `r` to `part` of the scene, from the depths
fn darken(cb: *c.SDL_GPUCommandBuffer, r: anytype, part: c.SDL_Rect, strength: f32, radius: f32, lens: *const [16]f32, read: bool, whole: ?*c.SDL_GPUTexture) void {
    const scene_texel = texelOf(dims.scene);
    const half_texel = texelOf(Occlusion.size());
    var u: OcclusionUniforms = .{
        // (all of the view, also what is outside the window)
        .view = .{
            cast(f32, r.x) * scene_texel[0],       cast(f32, r.y) * scene_texel[1],
            cast(f32, r.x + r.w) * scene_texel[0], cast(f32, r.y + r.h) * scene_texel[1],
        },
        .lens = .{ 1 / lens[0], 1 / lens[5], lens[8], lens[9] },
        .range = .{ lens[10], lens[14] },
        .radius = radius,
        .strength = strength,
        .depth_texel = texelOf(dims.mask()),
        .texel = half_texel,
        .cells = .{ cast(f32, Occlusion.size()[0]), cast(f32, Occlusion.size()[1]) },
    };
    const full_texel = u.depth_texel;
    const padded_texel = texelOf(Occlusion.padded());
    // (ramp_sampler takes the nearest pixel)
    const depths: c.SDL_GPUTextureSamplerBinding = .{ .texture = whole, .sampler = ramp_sampler };
    var target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
    target.load_op = c.SDL_GPU_LOADOP_DONT_CARE;
    target.store_op = c.SDL_GPU_STOREOP_STORE;
    target.texture = occlusion.half;
    for (0..Occlusion.levels()) |level| {
        u.each = @as(i32, 2) << @intCast(level);
        u.smallest = cast(i32, level);
        c.SDL_PushGPUFragmentUniformData(cb, 0, &u, @sizeOf(OcclusionUniforms));
        target.mip_level = cast(u32, level);
        smoothPass(cb, occlusion.halve, &target, null, &.{depths});
    }
    target.mip_level = 0;
    const half: c.SDL_GPUTextureSamplerBinding = .{ .texture = occlusion.half, .sampler = ramp_sampler };
    u.depth_texel = padded_texel;
    c.SDL_PushGPUFragmentUniformData(cb, 0, &u, @sizeOf(OcclusionUniforms));
    target.texture = occlusion.light[0];
    smoothPass(cb, occlusion.make, &target, null, &.{half});
    u.depth_texel = half_texel;
    // (twice: the pattern of four by four pixels would still show in the far corners)
    for (0..4) |n| {
        const i = n % 2;
        u.along = if (i == 0) .{ 1, 0 } else .{ 0, 1 };
        c.SDL_PushGPUFragmentUniformData(cb, 0, &u, @sizeOf(OcclusionUniforms));
        target.texture = occlusion.light[1 - i];
        smoothPass(cb, occlusion.blur, &target, null, &.{.{ .texture = occlusion.light[i], .sampler = ramp_sampler }});
    }
    u.along = half_texel;
    u.texel = scene_texel;
    u.depth_texel = full_texel;
    u.cells = padded_texel;
    c.SDL_PushGPUFragmentUniformData(cb, 0, &u, @sizeOf(OcclusionUniforms));
    smoothPass(cb, occlusion.add, &ontoScene(read), part, &.{ depths, .{ .texture = occlusion.light[0], .sampler = ramp_sampler }, half });
}

/// Whether the depth buffer at each point is at `depth` or beyond, as far as is
/// known: the answer comes when the card is done with it, a frame or two later,
/// for who asks with the same id.  Until then it is no.  Depth textures can't be
/// downloaded portably, so this draws one white pixel per point at that depth
/// into a texture of its own and downloads those pixels.
export fn UrtGpu_TestDepth(count: c_int, points: [*]const c.gpuDepthTest_t, visible: [*]c_int) void {
    const n: usize = cast(usize, @max(count, 0));
    @memset(visible[0..n], 0);
    if (device == null) return;
    probes.collect();
    for (points[0..n], visible[0..n]) |pt, *v| v.* = @intFromBool(probes.known(pt.id));
    var from: usize = 0;
    while (from < n) : (from += Probes.at_once) ask(points[from..@min(n, from + Probes.at_once)]);
}

fn ask(points: []const c.gpuDepthTest_t) void {
    const k = probes.unused() orelse return; // the card is behind: what is known has to do
    const a = &probes.asks[k];
    a.len = 0;
    // on its own, after what was drawn before it
    if (rec.cmds.items.len != 0) put(.draw);
    const key: Key = .{ .depth_test = true };
    for (points) |pt| {
        const p = rec_dims.pixel(pt.x, pt.y) orelse continue;
        const base: u32 = rec.vertices.len;
        const first: u32 = rec.indices.len;
        const z = pt.depth * 2 - 1; // the shader maps it back to 0..1
        const out = rec.vertices.add(3) orelse break;
        for (out, [_][2]f32{ .{ -1, -1 }, .{ 3, -1 }, .{ -1, 3 } }) |*v, xy|
            v.* = .{ .pos = .{ xy[0], xy[1], z }, .color = .{ 255, 255, 255, 255 }, .st0 = .{ 0, 0 }, .st1 = .{ 0, 0 } };
        if (!rec.indices.append(&.{ 0, 1, 2 })) break;
        const view: u32 = cast(u32, rec.views.items.len);
        rec.views.append(gpa, .{
            .viewport = .{ .x = 0, .y = 0, .w = cast(f32, rec_dims.scene[0]), .h = cast(f32, rec_dims.scene[1]), .min_depth = 0, .max_depth = 1 },
            .scissor = .{ .x = p[0], .y = p[1], .w = 1, .h = 1 },
            .vs = .{ .proj = identity, .modelview = identity, .clip_plane = .{ 0, 0, 0, 0 }, .flags = .{ 0, 0, 0, 0 } },
        }) catch break;
        rec.cmds.append(gpa, .{
            .clear = false,
            .map = false,
            .pipe_key = @bitCast(key),
            .view = view,
            .first_index = first,
            .num_indices = 3,
            .vertex_offset = cast(i32, base),
            .tex = @splat(-1),
            .fs = .{},
            .clear_color = .{ 0, 0, 0, 0 },
        }) catch break;
        a.ids[a.len] = pt.id;
        a.places[a.len] = .{ cast(u32, p[0]), cast(u32, p[1]) };
        a.len += 1;
    }
    if (a.len == 0) return;
    a.time = c.SDL_GetTicks();
    a.state.store(.asked, .release);
    put(.{ .probe = k });
}

/// The job: draws the pixels, and has the card copy them
fn doProbe(a: *Probes.Ask) void {
    a.state.store(if (probed(a)) .drawn else .unused, .release);
}

fn probed(a: *Probes.Ask) bool {
    const dev = device orelse return false;
    if (probe_tex == null) probe_tex = createTexture(scene_format, dims.scene[0], dims.scene[1], 1, c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET);
    // as many samples as the depth buffer it is tested against
    if (samples != c.SDL_GPU_SAMPLECOUNT_1 and probe_ms == null) probe_ms = createTarget(scene_format, c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET);
    if (samples != c.SDL_GPU_SAMPLECOUNT_1 and probe_ms == null) return false;
    const target = probe_tex orelse return false;
    if (a.buffer == null) {
        var tinfo = std.mem.zeroes(c.SDL_GPUTransferBufferCreateInfo);
        tinfo.usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD;
        tinfo.size = Probes.at_once * 4;
        a.buffer = c.SDL_CreateGPUTransferBuffer(dev, &tinfo) orelse return false;
    }
    const cb = c.SDL_AcquireGPUCommandBuffer(dev) orelse return false;
    encode(cb, target, null);
    const copy = c.SDL_BeginGPUCopyPass(cb);
    for (a.places[0..a.len], 0..) |p, i| {
        var src = std.mem.zeroes(c.SDL_GPUTextureRegion);
        src.texture = target;
        src.x = p[0];
        src.y = p[1];
        src.w = 1;
        src.h = 1;
        src.d = 1;
        c.SDL_DownloadFromGPUTexture(copy, &src, &.{ .transfer_buffer = a.buffer, .offset = cast(u32, i * 4) });
    }
    c.SDL_EndGPUCopyPass(copy);
    a.fence = c.SDL_SubmitGPUCommandBufferAndAcquireFence(cb) orelse return false;
    return true;
}

/// What UrtGpu_TestDepth has asked the card, and what it said
const Probes = struct {
    const at_once = 64;
    /// milliseconds that an answer is good for, at least; at most twice that
    const good_for = 1000;

    const State = enum(u8) { unused, asked, drawn };
    const Ask = struct {
        /// `asked` until its job is done, by the helper perhaps
        state: std.atomic.Value(State) = .init(.unused),
        buffer: ?*c.SDL_GPUTransferBuffer = null,
        fence: ?*c.SDL_GPUFence = null,
        time: u64 = 0,
        len: usize = 0,
        ids: [at_once]u32 = undefined,
        places: [at_once][2]u32 = undefined,
    };
    const Answer = struct { seen: bool, time: u64 };

    /// (a view has one or two, and the card may be three frames behind)
    asks: [16]Ask = @splat(.{}),
    /// By id.  The older ones are thrown away now and then
    answers: [2]std.AutoHashMapUnmanaged(u32, Answer) = @splat(.empty),
    since: u64 = 0,

    fn unused(x: *Probes) ?usize {
        for (&x.asks, 0..) |*a, k| if (a.state.load(.acquire) == .unused) return k;
        return null;
    }

    fn known(x: *const Probes, id: u32) bool {
        const answer = x.answers[0].get(id) orelse x.answers[1].get(id) orelse return false;
        return answer.seen;
    }

    /// Reads what the card is done with
    fn collect(x: *Probes) void {
        const now = c.SDL_GetTicks();
        if (good_for <= now - x.since) {
            // (after a longer time without any, both are too old)
            if (2 * good_for <= now - x.since) x.answers[0].clearRetainingCapacity();
            std.mem.swap(std.AutoHashMapUnmanaged(u32, Answer), &x.answers[0], &x.answers[1]);
            x.answers[0].clearRetainingCapacity();
            x.since = now;
        }
        for (&x.asks) |*a| {
            if (a.state.load(.acquire) != .drawn or !c.SDL_QueryGPUFence(device, a.fence)) continue;
            if (now - a.time < good_for) x.read(a);
            c.SDL_ReleaseGPUFence(device, a.fence);
            a.fence = null;
            a.state.store(.unused, .release);
        }
    }

    fn read(x: *Probes, a: *const Ask) void {
        const map: [*]const u8 = @ptrCast(c.SDL_MapGPUTransferBuffer(device, a.buffer, false) orelse return);
        defer c.SDL_UnmapGPUTransferBuffer(device, a.buffer);
        for (a.ids[0..a.len], 0..) |id, i| {
            const entry = x.answers[0].getOrPut(gpa, id) catch return;
            // (they aren't read in the order they were asked)
            if (entry.found_existing and a.time < entry.value_ptr.time) continue;
            entry.value_ptr.* = .{ .seen = map[i * 4] != 0, .time = a.time };
        }
    }

    /// No jobs are left, and the card is idle
    fn deinit(x: *Probes) void {
        for (&x.asks) |*a| {
            if (a.fence) |f| c.SDL_ReleaseGPUFence(device, f);
            if (a.buffer) |b| c.SDL_ReleaseGPUTransferBuffer(device, b);
        }
        for (&x.answers) |*m| m.deinit(gpa);
        x.* = .{};
    }
};
var probes: Probes = .{};

/// What the window shows: gamma, contrast and all.  As glReadPixels has it:
/// rows bottom-up, RGB rows padded to 4 bytes.
export fn UrtGpu_ReadPixels(x: c_int, y: c_int, w: c_int, h: c_int, components: c_int, out: [*]u8) void {
    const dev = device orelse return;
    if (w <= 0 or h <= 0) return;
    presentLast();
    drawStraightAgain();
    straight.by_scene = 3;
    settle();
    useSmall(false);
    seeTargets();
    if (shot == null) shot = createTexture(image_format, dims.win[0], dims.win[1], 1, c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET);
    if (shot_pipe == null) shot_pipe = createFullPipeline(sh_present_frag, image_format, c.SDL_GPU_SAMPLECOUNT_1, .replace);
    const from = shot orelse return;
    if (shot_pipe == null) return;
    const uw: u32 = cast(u32, w);
    const uh: u32 = cast(u32, h);
    const y_top: u32 = cast(u32, cast(i32, dims.win[1]) - (y + h));

    var tinfo = std.mem.zeroes(c.SDL_GPUTransferBufferCreateInfo);
    tinfo.usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD;
    tinfo.size = uw * uh * 4;
    const tb = c.SDL_CreateGPUTransferBuffer(dev, &tinfo) orelse return;
    defer c.SDL_ReleaseGPUTransferBuffer(dev, tb);

    const cb = c.SDL_AcquireGPUCommandBuffer(dev) orelse return;
    finish(cb, shot_pipe, from);
    const copy = c.SDL_BeginGPUCopyPass(cb);
    var src = std.mem.zeroes(c.SDL_GPUTextureRegion);
    src.texture = from;
    src.x = cast(u32, x);
    src.y = y_top;
    src.w = uw;
    src.h = uh;
    src.d = 1;
    var dst = std.mem.zeroes(c.SDL_GPUTextureTransferInfo);
    dst.transfer_buffer = tb;
    c.SDL_DownloadFromGPUTexture(copy, &src, &dst);
    c.SDL_EndGPUCopyPass(copy);
    const fence = c.SDL_SubmitGPUCommandBufferAndAcquireFence(cb) orelse return;
    _ = c.SDL_WaitForGPUFences(dev, true, &fence, 1);
    c.SDL_ReleaseGPUFence(dev, fence);

    const map: [*]const u8 = @ptrCast(c.SDL_MapGPUTransferBuffer(dev, tb, false) orelse return);
    defer c.SDL_UnmapGPUTransferBuffer(dev, tb);
    const comps: u32 = if (components == 4) 4 else 3;
    const row_bytes = (uw * comps + 3) & ~@as(u32, 3);
    for (0..uh) |r| {
        const src_row = map + (uh - 1 - r) * uw * 4; // GL rows are bottom-up
        const dst_row = out + r * row_bytes;
        for (0..uw) |i| {
            for (0..comps) |k| dst_row[i * comps + k] = src_row[i * 4 + k];
        }
    }
}

export fn UrtGpu_ImageLevel(texnum: c_int, mipmapped: c_int, level: c_int, rgb_only: c_int, w: c_int, h: c_int, rgba: [*]const u8) void {
    if (device == null or w <= 0 or h <= 0) return;
    catchUp();
    const uw: u32 = cast(u32, w);
    const uh: u32 = cast(u32, h);
    if (level == 0) {
        const alpha = rgb_only == 0;
        const as_blocks = in_blocks and mipmapped != 0 and blocks.fits(uw, uh) and blocksWork();
        const format = if (as_blocks) blockFormat(alpha) else image_format;
        const levels: u32 = if (as_blocks) blocks.levels(uw, uh) else if (mipmapped != 0) mipLevels(uw, uh) else 1;
        const gop = textures.getOrPut(gpa, texnum) catch return;
        if (gop.found_existing) {
            if (gop.value_ptr.w == uw and gop.value_ptr.h == uh and gop.value_ptr.levels == levels and gop.value_ptr.format == format) {
                uploadLevel(gop.value_ptr, 0, uw, uh, rgba, !alpha);
                return;
            }
            c.SDL_ReleaseGPUTexture(device, gop.value_ptr.tex);
        }
        const t = createTexture(format, uw, uh, levels, c.SDL_GPU_TEXTUREUSAGE_SAMPLER) orelse {
            _ = textures.remove(texnum);
            eng.print("GPU: texture {d} ({d}x{d}) failed: {s}\n", .{ texnum, uw, uh, sdlError() });
            return;
        };
        const keep = if (gop.found_existing) gop.value_ptr.* else Tex{ .tex = t, .w = 0, .h = 0, .levels = 0 };
        gop.value_ptr.* = keep;
        gop.value_ptr.tex = t;
        gop.value_ptr.w = uw;
        gop.value_ptr.h = uh;
        gop.value_ptr.levels = levels;
        gop.value_ptr.format = format;
        gop.value_ptr.known = null;
        if (as_blocks) packed_images.count += 1;
        uploadLevel(gop.value_ptr, 0, uw, uh, rgba, !alpha);
        return;
    }
    const t = textures.getPtr(texnum) orelse return;
    if (t.levels <= cast(u32, level)) return;
    uploadLevel(t, cast(u32, level), uw, uh, rgba, rgb_only != 0);
}

fn uploadLevel(t: *const Tex, level: u32, w: u32, h: u32, rgba: [*]const u8, rgb_only: bool) void {
    if (t.format == image_format) uploadTexture(t.tex, level, w, h, rgba, rgb_only) else uploadBlocks(t.tex, level, w, h, rgba, t.format == blockFormat(true));
}

export fn UrtGpu_ImageSubLevel(texnum: c_int, rgb_only: c_int, w: c_int, h: c_int, rgba: [*]const u8) void {
    catchUp();
    const t = textures.getPtr(texnum) orelse return;
    if (t.format != image_format) return; // (only what has no smaller levels is changed)
    if (w <= 0 or h <= 0 or t.w < cast(u32, w) or t.h < cast(u32, h)) return;
    uploadTexture(t.tex, 0, cast(u32, w), cast(u32, h), rgba, rgb_only != 0);
}

export fn UrtGpu_ImageFilter(texnum: c_int, min_filter: c_int, mag_filter: c_int, aniso: c_int) void {
    catchUp();
    const t = textures.getPtr(texnum) orelse return;
    t.min_filter = min_filter;
    t.mag_filter = mag_filter;
    if (0 < aniso) t.aniso = aniso;
    t.known = null;
}

export fn UrtGpu_ImageWrap(texnum: c_int, clamp: c_int) void {
    catchUp();
    const t = textures.getPtr(texnum) orelse return;
    t.clamp = clamp != 0;
    t.known = null;
}

export fn UrtGpu_DeleteAllImages() void {
    if (device == null) return;
    if (0 < packed_images.count) eng.dprint("{d} pictures in blocks: {d} MB instead of {d}, {d} ms\n", .{ packed_images.count, packed_images.to >> 20, packed_images.from >> 20, packed_images.ns / 1_000_000 });
    packed_images = .{};
    settle();
    releaseImages();
    for ([_]From{ .map, .models }) |what| releaseStored(what);
}
