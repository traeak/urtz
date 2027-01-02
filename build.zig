//! Zig build for the Urban Terror 4.x ioquake3 engine.
//!
//! Source lists and defines mirror the old Makefile, now removed, for
//! linux-x86_64 so behaviour stays identical while we modernize.
//!
//!   zig build                 -> client + dedicated server
//!   zig build ded             -> dedicated server only (no SDL needed)
//!   zig build -Doptimize=fast
//!
//! Targets: Linux, macOS and Windows, x86_64 and arm64 (aarch64).  QVMs
//! are JIT-compiled (src/vm/jit.zig).  Client dependencies (SDL3,
//! libvorbis/libogg) come from the system: on Linux the usual library
//! paths, on macOS Homebrew (/opt/homebrew or /usr/local), on Windows a
//! -Ddeps=PREFIX holding include/ and lib/ (MinGW import libraries).
const std = @import("std");

const common_defines = [_][2][]const u8{
    .{ "_GNU_SOURCE", "1" },
    .{ "_REENTRANT", "1" },
    .{ "USE_AUTH", "1" },
    .{ "USE_DEMO_FORMAT_42", "1" },
    .{ "USE_LOCAL_HEADERS", "1" },
    .{ "USE_SDL_VIDEO", "1" },
    .{ "USE_SDL_SOUND", "1" },
};

/// What the client's C is compiled with on top of common_defines, and what
/// src/c/client.h is translated with (an empty name is no define).
fn clientDefines(use_vorbis: bool) [1][2][]const u8 {
    return .{
        if (use_vorbis) .{ "USE_CODEC_VORBIS", "1" } else .{ "", "" },
    };
}

/// Legacy Q3 C relies on behaviour that clang/UBSan treats as UB.
const c_flags = [_][]const u8{
    "-std=gnu99",
    "-fno-strict-aliasing",
    "-fwrapv",
    "-fno-sanitize=undefined",
    "-fcommon",
    "-fgnu89-inline",
    "-Wno-date-time", // version strings embed __DATE__
    "-Wall",
    "-Wno-unused-but-set-variable",
    "-Wno-unused-variable",
    "-Wno-unused-function",
    "-Wno-pointer-sign",
    "-Wno-unknown-pragmas",
    "-Wno-misleading-indentation",
    "-Wno-dangling-else",
    "-Wno-parentheses",
    "-Wno-tautological-compare",
    "-Wno-format-truncation",
};

const server_src = [_][]const u8{
    "code/server/sv_varargs.c",
};

const qcommon_src = [_][]const u8{
    "code/qcommon/com_varargs.c", "code/qcommon/fs_varargs.c",
    "code/qcommon/net_varargs.c", "code/qcommon/q_varargs.c",
    "code/qcommon/vm_call.c",
};

const botlib_src = [_][]const u8{
    "code/botlib/l_logwrite.c", "code/botlib/l_varargs.c",
};

const sys_src = [_][]const u8{
    "code/unix/sys_varargs.c",
};

const null_src = [_][]const u8{
    "code/null/null_client.c", "code/null/null_input.c", "code/null/null_snddma.c",
};

const client_src = [_][]const u8{
    "code/client/cl_refprintf.c",
};
// The C sound mixer, replaced by src/sound/mixer.zig and kept as the
// reference for its test (test/snd_ref.c builds each with its globals
// renamed ref_*).
const snd_ref_src = [_][]const u8{
    "snd_dma.c", "snd_dmahd.c", "snd_mem.c", "snd_mix.c", "snd_adpcm.c", "snd_wavelet.c",
};
// The C sound codecs, replaced by src/sound/codec.zig and kept as the
// reference for its test (test/codec_ref.c renames their globals ref_*).
const codec_ref_src = [_][]const u8{ "snd_codec.c", "snd_codec_wav.c", "snd_codec_ogg.c" };

// The IJG JPEG library 6, replaced by src/image/jpeg.zig and kept as the
// reference for its test (`zig build test`).  test/jpeg_ref.c stands in for
// jerror.c and jmemnobs.c, which include the renderer's headers;
// jcapistd.c holds what tr_image.c used to carry a copy of.
const jpeg_ref_src = [_][]const u8{
    "code/jpeg-6/jcapimin.c", "code/jpeg-6/jchuff.c",   "code/jpeg-6/jcinit.c",   "code/jpeg-6/jccoefct.c",
    "code/jpeg-6/jccolor.c",  "code/jpeg-6/jfdctflt.c", "code/jpeg-6/jcdctmgr.c", "code/jpeg-6/jcphuff.c",
    "code/jpeg-6/jcmainct.c", "code/jpeg-6/jcmarker.c", "code/jpeg-6/jcmaster.c", "code/jpeg-6/jcomapi.c",
    "code/jpeg-6/jcparam.c",  "code/jpeg-6/jcprepct.c", "code/jpeg-6/jcsample.c", "code/jpeg-6/jdapimin.c",
    "code/jpeg-6/jdapistd.c", "code/jpeg-6/jdatasrc.c", "code/jpeg-6/jdcoefct.c", "code/jpeg-6/jdcolor.c",
    "code/jpeg-6/jddctmgr.c", "code/jpeg-6/jdhuff.c",   "code/jpeg-6/jdinput.c",  "code/jpeg-6/jdmainct.c",
    "code/jpeg-6/jdmarker.c", "code/jpeg-6/jdmaster.c", "code/jpeg-6/jdpostct.c", "code/jpeg-6/jdsample.c",
    "code/jpeg-6/jdtrans.c",  "code/jpeg-6/jcapistd.c", "code/jpeg-6/jidctflt.c", "code/jpeg-6/jmemmgr.c",
    "code/jpeg-6/jutils.c",   "test/jpeg_ref.c",
};

// The SDL 1.2 glue (sdl_glimp.c, sdl_snd.c) and the dead X11/OSS paths are
// replaced by the Zig SDL3 layer in src/platform/; plat_glue.c is its C side.
const unix_client_src = [_][]const u8{
    "code/unix/plat_glue.c",
};

/// cast.zig, the numeric conversions (cast(c_int, x) for @as(c_int,
/// @intCast(x)) and the like): one module, which takes the target of what
/// imports it.
var cast_module: ?*std.Build.Module = null;

/// A module of src/, with cast.zig to import as "cast".
fn zmod(b: *std.Build, options: std.Build.Module.CreateOptions) *std.Build.Module {
    const m = b.createModule(options);
    if (cast_module == null) cast_module = b.createModule(.{ .root_source_file = b.path("src/cast.zig") });
    m.addImport("cast", cast_module.?);
    return m;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const basedir_opt = b.option([]const u8, "basedir", "Default fs_basepath (Linux default /usr/share/urbanterror; macOS: next to the binary or .app)");
    const use_vorbis = b.option(bool, "vorbis", "Ogg Vorbis sound/music support (default on; needs libvorbis/libogg)") orelse true;

    const os = target.result.os.tag;
    const arch = target.result.cpu.arch;
    switch (os) {
        .linux, .macos, .windows => {},
        else => std.debug.panic("unsupported target OS {t} (linux, macos and windows are)", .{os}),
    }
    // Where SDL3/vorbis live when they are not in the toolchain's
    // default search paths (Homebrew on macOS).
    const deps_prefix: ?[]const u8 = b.option([]const u8, "deps", "Prefix holding include/ and lib/ for SDL3, vorbis, ogg") orelse
        if (os == .macos and target.query.isNative())
            (if (arch == .aarch64) "/opt/homebrew" else "/usr/local")
        else
            null;
    // Run QVMs with the JIT (src/vm/jit.zig: x86-64 and arm64, every OS);
    // -Dqvm-jit=false runs them with the interpreter.
    const jit_arch = arch == .x86_64 or arch == .aarch64;
    const qvm_jit = b.option(bool, "qvm-jit", "Compile QVMs to native code (x86_64 and arm64; default on)") orelse jit_arch;
    if (qvm_jit and !jit_arch) std.debug.panic("-Dqvm-jit needs an x86_64 or arm64 target", .{});
    const platform: Platform = .{ .os = os, .arch = arch, .deps = deps_prefix, .qvm_jit = qvm_jit };
    // Without DEFAULT_BASEDIR, sys_varargs.c uses the binary's
    // directory (minus any .app bundle on macOS), where UrT's Mac and
    // Windows releases keep q3ut4.
    const default_basedir: ?[]const u8 = basedir_opt orelse if (os == .linux) "/usr/share/urbanterror" else null;
    // Binary names keep the legacy "<name>.<arch>" scheme.
    const arch_suffix = switch (arch) {
        .x86_64 => "x86_64",
        .aarch64 => "arm64",
        else => @tagName(arch),
    };

    // ---- Zig modules replacing legacy C translation units ----------------
    // The QVM layer (src/vm) is a module of its own so that a Debug build
    // still runs it optimised: an unoptimised interpreter is too slow to
    // play with.  ReleaseSafe keeps every safety check.
    const vm_opts = b.addOptions();
    vm_opts.addOption(bool, "qvm_jit", qvm_jit);
    const vm_mod = zmod(b, .{
        .root_source_file = b.path("src/vm/root.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "vm_options", .module = vm_opts.createModule() }},
    });
    // Unpacking what pk3s and PNGs hold (src/inflate.zig), likewise.
    const inflate_mod = b.createModule(.{
        .root_source_file = b.path("src/inflate.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
    });
    // Image decoders (src/image: JPEG, TGA, BMP, PCX, PNG), likewise
    // optimised in a Debug build: texture loading would crawl otherwise.
    // Client only.
    const image_mod = zmod(b, .{
        .root_source_file = b.path("src/image/root.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
    });
    image_mod.addImport("inflate", inflate_mod);
    // pk3 (zip) reading (src/fs), likewise: inflate is most of map loading.
    const pk3_mod = zmod(b, .{
        .root_source_file = b.path("src/fs/pk3.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
    });
    pk3_mod.addImport("inflate", inflate_mod);
    // Network messages (src/net/msg.zig), likewise: the server encodes every
    // snapshot with it.
    const msg_mod = zmod(b, .{
        .root_source_file = b.path("src/net/msg_c.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
    });
    // The pure Zig message types (PlayerState, EntityState) without the C ABI
    // wrapper — the native game module mirrors the engine structs directly.
    const msg_core_mod = zmod(b, .{
        .root_source_file = b.path("src/net/msg.zig"),
        .target = target,
        .optimize = optimize,
    });
    // BSP files (src/bsp/bsp.zig): the collision map (src/cm) and, later,
    // the renderer read maps through it.
    const bsp_mod = zmod(b, .{
        .root_source_file = b.path("src/bsp/bsp.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The server's headers (code/server/server.h) for src/server, with the
    // defines the server's C is compiled with, so sv, svs and the clients
    // are laid out the same on both sides.
    const server_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c/server.h"),
        .target = target,
        .optimize = optimize,
    });
    for (common_defines) |d| server_c.defineCMacro(d[0], d[1]);
    if (os == .windows) server_c.defineCMacro("__USE_MINGW_SETJMP_NON_SEH", "1");
    if (optimize != .debug) server_c.defineCMacro("NDEBUG", "1");
    // The bot library's headers (src/c/botlib.h) for src/botlib, the part of
    // it in Zig: its script parser's types as its C has them.
    const botlib_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c/botlib.h"),
        .target = target,
        .optimize = optimize,
    });
    for (common_defines) |d| botlib_c.defineCMacro(d[0], d[1]);
    botlib_c.defineCMacro("BOTLIB", "1");
    const zig_lib = b.addLibrary(.{
        .name = "urt_zig",
        .root_module = zmod(b, .{
            .root_source_file = b.path("src/engine.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "vm", .module = vm_mod },
                .{ .name = "pk3", .module = pk3_mod },
                .{ .name = "msg", .module = msg_mod },
                .{ .name = "bsp", .module = bsp_mod },
                .{ .name = "server_c", .module = server_c.createModule() },
                .{ .name = "botlib_c", .module = botlib_c.createModule() },
            },
        }),
    });

    // `zig build test`: differential tests of Zig ports vs. the original C.
    const test_mod = zmod(b, .{
        .root_source_file = b.path("src/md4.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addCSourceFiles(.{
        .files = &.{"code/qcommon/md4.c"},
        .flags = &(c_flags ++ [_][]const u8{"-DCom_BlockChecksum=ref_Com_BlockChecksum"}),
    });
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = test_mod }));
    // ---- GPU renderer shaders ------------------------------------------------
    // One Slang source per pipeline (src/render/shaders/*.slang), compiled to
    // SPIR-V (Vulkan), MSL (Metal) and DXIL (D3D12).  The outputs are
    // committed, so a normal build (and a cross-compile) needs no shader
    // tools; `zig build shaders` regenerates them and needs slangc
    // (https://github.com/shader-slang/slang, -Dslangc=path to override) and,
    // for DXIL, the DirectX Shader Compiler library (libdxcompiler, found by
    // slangc on the library path).
    const slangc = b.option([]const u8, "slangc", "Slang compiler for `zig build shaders`") orelse "slangc";
    const shaders_step = b.step("shaders", "Regenerate GPU renderer shaders (needs slangc and libdxcompiler)");
    const update_shaders = b.addUpdateSourceFiles();
    for ([_][]const u8{ "q3", "clear", "present", "smaa_edges", "smaa_weights", "smaa_blend", "fxaa", "sharpen", "enlarge", "spread", "bloom_down", "bloom_up", "shafts_sky", "shafts_light", "shafts_blur", "shafts_ease", "shafts_add", "occlusion_z", "occlusion_half", "occlusion_make", "occlusion_blur", "occlusion_add", "shine_mask", "shine_trace", "shine_add", "shadow_near", "shadow_first", "shadow_mask", "shadow_add" }) |name| {
        const smaa = std.mem.startsWith(u8, name, "smaa");
        const bloom = std.mem.startsWith(u8, name, "bloom");
        const shafts = std.mem.startsWith(u8, name, "shafts");
        const occlusion = std.mem.startsWith(u8, name, "occlusion") or std.mem.startsWith(u8, name, "shine");
        const shadow = std.mem.startsWith(u8, name, "shadow");
        for ([_][3][]const u8{ .{ "vsMain", "vertex", "vert" }, .{ "fsMain", "fragment", "frag" }, .{ "fsSoft", "fragment", "soft" }, .{ "fsSolid", "fragment", "solid" }, .{ "fsPlain", "fragment", "plain" }, .{ "fsLayers", "fragment", "layers" }, .{ "fsGamma", "fragment", "gamma" }, .{ "fsPlainGamma", "fragment", "plain_gamma" }, .{ "fsRelief", "fragment", "relief" }, .{ "fsReliefLight", "fragment", "relief_light" }, .{ "fsBoth", "fragment", "both" }, .{ "fsBothSolid", "fragment", "both_solid" } }) |st| {
            const variant = !std.mem.eql(u8, st[2], "vert") and !std.mem.eql(u8, st[2], "frag");
            const both = std.mem.startsWith(u8, st[2], "both");
            const depths = std.mem.eql(u8, name, "occlusion_z") and (both or std.mem.eql(u8, st[2], "solid"));
            if (variant and !depths and (both or !std.mem.eql(u8, name, "q3"))) continue;
            if ((smaa or bloom or shafts or occlusion or shadow or std.mem.eql(u8, name, "fxaa") or std.mem.eql(u8, name, "sharpen") or std.mem.eql(u8, name, "enlarge") or std.mem.eql(u8, name, "spread")) and std.mem.eql(u8, st[2], "vert")) continue; // present's
            const src = b.path(b.fmt("src/render/shaders/{s}.slang", .{name}));
            const out = if (variant) b.fmt("{s}_{s}.frag", .{ name, st[2] }) else b.fmt("{s}.{s}", .{ name, st[2] });
            // { target, extra args, file extension }.  SPIR-V 1.0 = Vulkan
            // 1.0, the oldest SDL GPU accepts (Slang warns 50011 that it
            // prefers newer, and 41012 that Gather takes more than that, which
            // it does only with other offsets than ours); DXIL shader model 6.0 is what SDL's D3D12
            // backend asks for.
            const targets = [_]struct { []const u8, []const []const u8, []const u8 }{
                .{ "spirv", &.{ "-profile", "spirv_1_0", "-fvk-use-entrypoint-name", "-warnings-disable", "50011,41012", "-DURT_SPIRV" }, "spv" },
                .{ "metal", &.{ "-line-directive-mode", "none" }, "metal" },
                .{ "dxil", &.{ "-profile", "sm_6_0" }, "dxil" },
            };
            for (targets) |t| {
                const cmd = b.addSystemCommand(&.{ slangc, "-entry", st[0], "-stage", st[1], "-target", t[0] });
                cmd.addArgs(t[1]);
                cmd.addArg("-o");
                const o = cmd.addOutputFileArg(b.fmt("{s}.{s}", .{ out, t[2] }));
                cmd.addFileArg(src);
                if (smaa) for ([_][]const u8{ "smaa.slang", "SMAA.hlsl" }) |inc| cmd.addFileInput(b.path(b.fmt("src/render/shaders/smaa/{s}", .{inc})));
                if (bloom) cmd.addFileInput(b.path("src/render/shaders/bloom.slang"));
                if (shafts) cmd.addFileInput(b.path("src/render/shaders/shafts.slang"));
                if (occlusion) cmd.addFileInput(b.path("src/render/shaders/occlusion.slang"));
                update_shaders.addCopyFileToSource(o, b.fmt("src/render/shaders/{s}.{s}", .{ out, t[2] }));
            }
        }
    }
    shaders_step.dependOn(&update_shaders.step);

    // `zig build qvmtables`: build the QVM data-table extractor and run it
    // over the unpacked vm/*.qvm files, writing cvars/traps/game_tables.zig
    // into extracted/qvm/.  Override inputs with -Dqvm-dir / -Drepo / -Dout.
    const qvm_dir = b.option([]const u8, "qvm-dir", "dir containing qagame/cgame/ui .qvm") orelse "/tmp/urtx/vm";
    const out_dir = b.option([]const u8, "out", "output dir for extracted tables") orelse "extracted/qvm";
    // Optional oracle trace.  Its boot-time `cvar: NAME = ...` lines are
    // merged into cvar_defs as authoritative, which is the only way to
    // pick up cvars registered through helper wrappers (the c_*
    // animation cvars, sv_master1, g_modversion).  Omitting it silently
    // drops those five entries, so the default points at the firingrange
    // boot trace rather than nothing.
    const oracle = b.option([]const u8, "oracle", "qvmrec boot trace to merge cvar registrations from") orelse "/tmp/oracle.jsonl";
    const qvmtables_step = b.step("qvmtables", "Extract cvar/trap tables from UrT QVMs into extracted/qvm/");
    const qvmtables_mod = b.createModule(.{
        .root_source_file = b.path("tools/qvmtables/main.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const qvmtables_exe = b.addExecutable(.{ .name = "qvmtables", .root_module = qvmtables_mod });
    const qvmtables_run = b.addRunArtifact(qvmtables_exe);
    qvmtables_run.addArg(qvm_dir);
    qvmtables_run.addFileArg(b.path("."));
    qvmtables_run.addArg(out_dir);
    qvmtables_run.addArg(oracle);
    qvmtables_step.dependOn(&qvmtables_run.step);

    // Formatting: `zig build fmt` rewrites src/ and this file with zig fmt.
    const fmt_step = b.step("fmt", "Format the Zig sources with zig fmt");
    fmt_step.dependOn(&b.addFmt(.{ .paths = b.pathList(&.{ "src", "build.zig" }) }).step);

    const test_step = b.step("test", "Run Zig-vs-C differential tests");
    // cast.zig's own tests (the conversions every module imports as "cast")
    const cast_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/cast.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(cast_test).step);
    // where the window's pixels are in a supersampled scene
    const supersample_test = b.addRunArtifact(b.addTest(.{ .root_module = zmod(b, .{
        .root_source_file = b.path("src/render/supersample.zig"),
        .target = target,
        .optimize = optimize,
    }) }));
    b.step("render-supersample-test", "Test where things are in a supersampled scene").dependOn(&supersample_test.step);
    test_step.dependOn(&supersample_test.step);
    // the System menus' "Quality" page
    const menu_test = b.addRunArtifact(b.addTest(.{ .root_module = zmod(b, .{
        .root_source_file = b.path("src/qcommon/system_menu.zig"),
        .target = target,
        .optimize = optimize,
    }) }));
    b.step("system-menu-test", "Test what is changed in the System menus").dependOn(&menu_test.step);
    test_step.dependOn(&menu_test.step);
    // and its preset
    const preset_test = b.addRunArtifact(b.addTest(.{ .root_module = zmod(b, .{
        .root_source_file = b.path("src/qcommon/preset.zig"),
        .target = target,
        .optimize = optimize,
    }) }));
    b.step("preset-test", "Test the preset of the graphics settings").dependOn(&preset_test.step);
    test_step.dependOn(&preset_test.step);
    test_step.dependOn(&run_tests.step);

    // Trap name table (phase 0 of the recorder harness).
    const trap_names_mod = b.createModule(.{
        .root_source_file = b.path("extracted/qvm/trap_names.zig"),
        .target = target,
        .optimize = optimize,
    });

    // pmove core math (src/game/pmove.zig) — self-contained golden-value tests.
    const pmove_test_mod = zmod(b, .{
        .root_source_file = b.path("src/game/pmove.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = pmove_test_mod })).step);

    // The collision model as a package for code outside the engine (the
    // native qagame module, the QVM shim, src/game/worldtrace.zig): the
    // engine's own src/cm ports, cm.host for the engine services they call,
    // and q_math.c for the vector math they share with the C.
    const cm_mod = zmod(b, .{
        .root_source_file = b.path("src/cm/cm.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "bsp", .module = bsp_mod },
            .{ .name = "pk3", .module = pk3_mod },
        },
    });
    cm_mod.addCSourceFiles(.{ .files = &.{"code/qcommon/q_math.c"}, .flags = &c_flags });
    for (common_defines) |d| cm_mod.addCMacro(d[0], d[1]);

    // Shared game modules as named modules so the shim and the native qagame
    // module reference the SAME instance (a file imported by two roots that
    // are later linked together otherwise trips "file exists in modules").
    const pmove_mod = zmod(b, .{
        .root_source_file = b.path("src/game/pmove.zig"),
        .target = target,
        .optimize = optimize,
    });
    const worldtrace_mod = zmod(b, .{
        .root_source_file = b.path("src/game/worldtrace.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "cm", .module = cm_mod },
            .{ .name = "pmove", .module = pmove_mod },
        },
    });

    // Grey-box engine shim (phase 1): runs the real qagame QVM under a
    // recorder.  Tests use a synthetic VM data segment.
    const vm_harness_mod = zmod(b, .{
        .root_source_file = b.path("src/vm/harness.zig"),
        .target = target,
        .optimize = optimize,
    });
    const qvm_engine_mod = zmod(b, .{
        .root_source_file = b.path("src/game/qvm_engine.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "trap_names", .module = trap_names_mod },
            .{ .name = "vm_harness", .module = vm_harness_mod },
            .{ .name = "cm", .module = cm_mod },
            .{ .name = "pmove", .module = pmove_mod },
            .{ .name = "worldtrace", .module = worldtrace_mod },
        },
    });
    // The shim calls Com_Error through the extern in vm/types.zig; the
    // recorder's C stubs provide it (longjmp) for tests too.
    qvm_engine_mod.addCSourceFiles(.{ .files = &.{"tools/qvmrec/stubs.c"} });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = qvm_engine_mod })).step);

    // Stub-free twin of the shim: same Zig source, but Com_Error / Hunk_Alloc
    // / Com_Printf are left for the *consumer* to supply.  qvmdiff uses this
    // so the native module's own exports satisfy the shim's externs without
    // colliding with stubs.c.
    const qvm_engine_nostub_mod = zmod(b, .{
        .root_source_file = b.path("src/game/qvm_engine.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "trap_names", .module = trap_names_mod },
            .{ .name = "vm_harness", .module = vm_harness_mod },
            .{ .name = "cm", .module = cm_mod },
            .{ .name = "pmove", .module = pmove_mod },
            .{ .name = "worldtrace", .module = worldtrace_mod },
        },
    });

    // `zig build qvmrec`: the phase-2 scenario driver + trace writer.
    // Loads a real .qvm into the interpreter and records trap calls.
    const qvmrec_step = b.step("qvmrec", "Record a qagame QVM trap trace (phase 2)");
    const qvmrec_mod = b.createModule(.{
        .root_source_file = b.path("tools/qvmrec/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "vm_harness", .module = vm_harness_mod },
            .{ .name = "qvm_engine", .module = qvm_engine_mod },
            .{ .name = "trap_names", .module = trap_names_mod },
        },
    });
    const qvmrec_exe = b.addExecutable(.{ .name = "qvmrec", .root_module = qvmrec_mod });
    qvmrec_step.dependOn(&b.addInstallArtifact(qvmrec_exe, .{}).step);

    // `zig build qagame_native`: build the native Zig qagame module as a
    // shared library exporting dllEntry + vmMain, for the engine's
    // vm_game 1 / Sys_LoadDll path.  Output: libqagame.so (or .dll/.dylib).
    const qagame_native_step = b.step("qagame_native", "Build the native Zig qagame shared library (vm_game 1)");
    // The extracted data tables (generated by `zig build qvmtables`) are
    // imported as modules so the native module can register every cvar and
    // look up every weapon/item without hardcoding.
    const cvar_table_mod = b.createModule(.{
        .root_source_file = b.path("extracted/qvm/cvar_table.zig"),
        .target = target,
        .optimize = optimize,
    });
    const weapon_table_mod = b.createModule(.{
        .root_source_file = b.path("extracted/qvm/weapon_tables.zig"),
        .target = target,
        .optimize = optimize,
    });
    const qagame_native_mod = zmod(b, .{
        .root_source_file = b.path("src/game/qagame_native.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "cm", .module = cm_mod },
            .{ .name = "cvar_table", .module = cvar_table_mod },
            .{ .name = "weapon_table", .module = weapon_table_mod },
            .{ .name = "msg", .module = msg_core_mod },
            .{ .name = "pmove", .module = pmove_mod },
            .{ .name = "worldtrace", .module = worldtrace_mod },
        },
    });
    const qagame_native_lib = b.addLibrary(.{
        .name = "qagame",
        .root_module = qagame_native_mod,
        .linkage = .dynamic,
    });
    const qagame_native_install = b.addInstallArtifact(qagame_native_lib, .{});
    qagame_native_step.dependOn(&qagame_native_install.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = qagame_native_mod })).step);

    // `zig build qvmdiff`: phase-3b differential replay.  Runs the native
    // qagame module through the same shim the QVM oracle was recorded with
    // and diffs the trap-call sequences.  Links the stub-free shim so the
    // native module's own Com_Error/Hunk_Alloc/Com_Printf exports satisfy
    // the shim's externs (no stubs.c collision).
    const qvmdiff_step = b.step("qvmdiff", "Diff native qagame vs the QVM oracle trace (phase 3b)");
    const qvmdiff_mod = b.createModule(.{
        .root_source_file = b.path("tools/qvmdiff/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "qvm_engine", .module = qvm_engine_nostub_mod },
            .{ .name = "qagame_native", .module = qagame_native_mod },
            .{ .name = "trap_names", .module = trap_names_mod },
            .{ .name = "vm_harness", .module = vm_harness_mod },
            .{ .name = "cm", .module = cm_mod },
            .{ .name = "msg", .module = msg_core_mod },
        },
    });
    const qvmdiff_exe = b.addExecutable(.{ .name = "qvmdiff", .root_module = qvmdiff_mod });
    qvmdiff_step.dependOn(&b.addInstallArtifact(qvmdiff_exe, .{}).step);

    // The differ's own comparison rules.  The ulp tolerance in particular is
    // easy to get wrong silently: a misparsed '-' made every pair look real,
    // and the counts simply stayed at their old values instead of failing.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = qvmdiff_mod })).step);
    // pmove against hand-built worlds (src/game/worldtrace.zig); the
    // recorder's stubs give it Com_Error, Com_Printf and a hunk.
    const worldtrace_test_mod = zmod(b, .{
        .root_source_file = b.path("src/game/worldtrace.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "cm", .module = cm_mod }, .{ .name = "pmove", .module = pmove_mod } },
    });
    worldtrace_test_mod.addCSourceFiles(.{ .files = &.{"tools/qvmrec/stubs.c"} });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = worldtrace_test_mod })).step);

    // Real-map end-to-end (src/game/realload_test.zig): load a UrT BSP via
    // cm.load, generate patch collides natively, run pmove on real geometry.
    const realload_test_mod = zmod(b, .{
        .root_source_file = b.path("src/game/realload_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "cm", .module = cm_mod }, .{ .name = "pmove", .module = pmove_mod }, .{ .name = "worldtrace", .module = worldtrace_mod } },
    });
    const realload_run = b.addRunArtifact(b.addTest(.{ .root_module = realload_test_mod }));
    if (b.graph.environ_map.get("MAPDIR")) |v| {
        realload_run.setEnvironmentVariable("MAPDIR", v);
        realload_run.has_side_effects = true;
    }
    test_step.dependOn(&realload_run.step);

    // QVM interpreter and JIT (src/vm/interp.zig, jit.zig) vs. the C
    // interpreter, on random programs; plus the JIT's arm64 encodings and
    // error handling.  Cross targets run too: -Dtarget=aarch64-linux-musl
    // -fqemu, -Dtarget=x86_64-windows-gnu -fwine.
    const vm_test_mod = zmod(b, .{
        .root_source_file = b.path("src/vm/vm_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    vm_test_mod.addIncludePath(b.path("code/qcommon"));
    vm_test_mod.addCSourceFiles(.{
        .files = &.{"code/qcommon/vm_interpreted.c"},
        .flags = &(c_flags ++ [_][]const u8{ "-DVM_PrepareInterpreter=ref_VM_PrepareInterpreter", "-DVM_CallInterpreted=ref_VM_CallInterpreted", "-DVM_Indent=ref_VM_Indent", "-DVM_StackTrace=ref_VM_StackTrace" }),
    });
    vm_test_mod.addCSourceFiles(.{ .files = &.{"test/vm_test_stubs.c"}, .flags = &c_flags });
    // the stubs' Com_Error longjmps like the engine's (see addCommon)
    if (os == .windows) vm_test_mod.addCMacro("__USE_MINGW_SETJMP_NON_SEH", "1");
    const vm_test_run = b.addRunArtifact(b.addTest(.{ .root_module = vm_test_mod }));
    test_step.dependOn(&vm_test_run.step);
    const test_vm_step = b.step("test-vm", "Run only the QVM tests");
    test_vm_step.dependOn(&vm_test_run.step);

    // Loading and restarting them (src/vm/vm.zig), with the interpreter
    const vm_restart_options = b.addOptions();
    vm_restart_options.addOption(bool, "qvm_jit", false);
    const vm_restart_mod = zmod(b, .{
        .root_source_file = b.path("src/vm/restart_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    vm_restart_mod.addOptions("vm_options", vm_restart_options);
    vm_restart_mod.addIncludePath(b.path("code/qcommon"));
    vm_restart_mod.addCSourceFiles(.{ .files = &.{"test/vm_restart_stubs.c"}, .flags = &c_flags });
    if (os == .windows) vm_restart_mod.addCMacro("__USE_MINGW_SETJMP_NON_SEH", "1");
    const vm_restart_run = b.addRunArtifact(b.addTest(.{ .root_module = vm_restart_mod }));
    test_step.dependOn(&vm_restart_run.step);
    test_vm_step.dependOn(&vm_restart_run.step);

    // JPEG decoder and encoder (src/image/jpeg.zig) vs. jpeg-6.
    const jpeg_test_mod = zmod(b, .{
        .root_source_file = b.path("src/image/jpeg_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    jpeg_test_mod.addIncludePath(b.path("code/jpeg-6"));
    jpeg_test_mod.addCSourceFiles(.{ .files = &jpeg_ref_src, .flags = &c_flags });
    const jpeg_test_run = b.addRunArtifact(b.addTest(.{ .root_module = jpeg_test_mod }));
    // JPEG_CORPUS=dir also decodes dir/00001.jpg, 00002.jpg, ... both ways
    // (passed on explicitly so that it is part of the run's cache key).
    if (b.graph.environ_map.get("JPEG_CORPUS")) |dir| {
        jpeg_test_run.setEnvironmentVariable("JPEG_CORPUS", dir);
        jpeg_test_run.has_side_effects = true;
    }
    test_step.dependOn(&jpeg_test_run.step);

    // TGA, BMP, PCX and PNG loading (src/image) vs. the C loaders they
    // replaced (test/image_ref_loaders.c, inflating with code/qcommon/puff.c).
    // IMAGE_CORPUS=dir also loads every image in dir/*.pk3 both ways.
    const image_test_mod = zmod(b, .{
        .root_source_file = b.path("src/image/image_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "pk3", .module = pk3_mod }, .{ .name = "inflate", .module = inflate_mod } },
    });
    image_test_mod.addCSourceFiles(.{ .files = &.{ "test/image_ref.c", "code/qcommon/puff.c" }, .flags = &c_flags });
    for (common_defines) |d| image_test_mod.addCMacro(d[0], d[1]);
    const image_test_run = b.addRunArtifact(b.addTest(.{ .root_module = image_test_mod }));
    if (b.graph.environ_map.get("IMAGE_CORPUS")) |dir| {
        image_test_run.setEnvironmentVariable("IMAGE_CORPUS", dir);
        image_test_run.has_side_effects = true;
    }
    test_step.dependOn(&image_test_run.step);

    // src/sound/codec.zig's options and libvorbisfile (client and tests)
    const sound_opts = b.addOptions();
    sound_opts.addOption(bool, "have_vorbis", use_vorbis);
    const vorbis_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c/vorbis.h"),
        .target = target,
        .optimize = optimize,
    });
    if (platform.deps) |d| vorbis_c.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ d, "include" }) });

    // The client's headers (code/client/client.h) for the Zig that uses the
    // client's state (src/client/parse.zig, cinematic.zig, src/sound/mixer.zig),
    // with the defines the client's C is compiled with (clientDefines), so
    // cl, clc and cls are laid out the same on both sides.  Tests whose C
    // shares that state compile with clientDefines too.
    const client_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c/client.h"),
        .target = target,
        .optimize = optimize,
    });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) client_c.defineCMacro(d[0], d[1]);
    if (os == .windows) client_c.defineCMacro("__USE_MINGW_SETJMP_NON_SEH", "1");
    if (optimize != .debug) client_c.defineCMacro("NDEBUG", "1");

    // The renderer's headers (code/renderer/tr_local.h) for the Zig that
    // uses its state (src/render/image.zig), likewise.
    const renderer_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c/renderer.h"),
        .target = target,
        .optimize = optimize,
    });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) renderer_c.defineCMacro(d[0], d[1]);
    if (os == .windows) renderer_c.defineCMacro("__USE_MINGW_SETJMP_NON_SEH", "1");
    if (optimize != .debug) renderer_c.defineCMacro("NDEBUG", "1");

    // The renderer's images (src/render/image.zig) vs. tr_image.c, which
    // stays in the tree as the reference (test/r_image_ref.c).
    // R_IMAGE_FUZZ=n runs n random scenarios (300) and IMAGE_CORPUS=dir also
    // finds every image in dir/*.pk3 both ways.  The test reads them itself
    // (zig 0.17 caches the configuration, so a build.zig env read would go
    // stale), and a passing run is cached: change them alone and nothing
    // reruns, so run the test's binary in .zig-cache/o directly.
    const r_image_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/image_test.zig"),
        .target = target,
        // pixels are most of the time: safe, but optimized
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "renderer_c", .module = renderer_c.createModule() },
            .{ .name = "image", .module = image_mod },
            .{ .name = "pk3", .module = pk3_mod },
        },
    });
    r_image_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_image_ref.c", "code/qcommon/q_shared.c",
    }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_image_test_mod.addCMacro(d[0], d[1]);
    r_image_test_mod.linkSystemLibrary("m", .{});
    const r_image_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_image_test_mod }));
    test_step.dependOn(&r_image_test_run.step);
    b.step("render-image-test", "Test the renderer's images").dependOn(&r_image_test_run.step);

    // Drawing with shaders (src/render/shade.zig, shade_calc.zig) vs.
    // tr_shade.c and tr_shade_calc.c, which stay in the tree as the reference
    // (test/r_shade_ref.c).  R_SHADE_FUZZ=n draws n random batches and
    // R_SHADE_BENCH=1 times both (with -Doptimize=fast); as with
    // R_IMAGE_FUZZ, run the test's binary in .zig-cache/o directly.
    const r_shade_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/shade_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    r_shade_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_shade_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_shade_test_mod.addCMacro(d[0], d[1]);
    r_shade_test_mod.linkSystemLibrary("m", .{});
    const r_shade_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_shade_test_mod }));
    test_step.dependOn(&r_shade_test_run.step);
    b.step("render-shade-test", "Test drawing with shaders").dependOn(&r_shade_test_run.step);

    // How the sun's light comes and goes (src/render/shaft_ease.zig).
    const ease_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/shaft_ease.zig"), .target = target, .optimize = optimize });
    const ease_test_run = b.addRunArtifact(b.addTest(.{ .root_module = ease_test_mod }));
    test_step.dependOn(&ease_test_run.step);
    b.step("render-shafts-test", "Test how sun shafts come and go").dependOn(&ease_test_run.step);

    // The list a frame's geometry is written into (src/render/upload_list.zig).
    const upload_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/upload_list.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = upload_test_mod })).step);

    // The vertexes the GPU gets (src/render/vertex.zig).
    const vertex_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/vertex.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = vertex_test_mod })).step);

    // The map's lightmaps on large pages (src/render/light_pages.zig).
    const light_pages_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/light_pages.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = light_pages_test_mod })).step);

    // Arcs with smooth edges, for the hints (src/render/arc.zig).
    const arc_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/arc.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = arc_test_mod })).step);

    // A glow along the screen's border, for the hints (src/render/glow.zig).
    const glow_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/glow.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = glow_test_mod })).step);

    // Where the players' shadows are in the picture (src/render/shaded.zig).
    const shaded_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/shaded.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shaded_test_mod })).step);

    // What a render pass clears and loads (src/render/pass_start.zig).
    const start_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/pass_start.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = start_test_mod })).step);

    // r_gamma in each surface (src/render/surface_gamma.zig).
    const gamma_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/surface_gamma.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = gamma_test_mod })).step);

    // Pictures in the blocks that graphics cards read (src/render/blocks.zig).
    const blocks_test_run = b.addRunArtifact(b.addTest(.{ .root_module = zmod(b, .{ .root_source_file = b.path("src/render/blocks.zig"), .target = target, .optimize = optimize }) }));
    test_step.dependOn(&blocks_test_run.step);
    b.step("render-blocks-test", "Test the compressed pictures").dependOn(&blocks_test_run.step);

    // How many uploads the graphics card is given at a time (src/render/pile.zig).
    const pile_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/pile.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = pile_test_mod })).step);

    // Rounder players and weapons (src/render/smooth.zig).
    const smooth_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/smooth.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const smooth_test_run = b.addRunArtifact(b.addTest(.{ .root_module = smooth_test_mod }));
    test_step.dependOn(&smooth_test_run.step);
    b.step("render-smooth-test", "Test rounder players and weapons").dependOn(&smooth_test_run.step);

    // An arrow by the screen's border, for the hints (src/render/arrow.zig).
    const arrow_test_mod = zmod(b, .{ .root_source_file = b.path("src/render/arrow.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = arrow_test_mod })).step);

    // Plants that sway (src/render/sway.zig).
    const sway_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/sway_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    const sway_test_run = b.addRunArtifact(b.addTest(.{ .root_module = sway_test_mod }));
    test_step.dependOn(&sway_test_run.step);
    b.step("render-sway-test", "Test plants that sway").dependOn(&sway_test_run.step);

    // Surfaces into the batch (src/render/surface.zig) vs. tr_surface.c,
    // which stays in the tree as the reference (test/r_surface_ref.c).
    // R_SURFACE_FUZZ=n and R_SURFACE_BENCH=1 as with the shaders' above.
    const r_surface_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/surface_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    r_surface_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_surface_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) }); // beams to infinity, too
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_surface_test_mod.addCMacro(d[0], d[1]);
    r_surface_test_mod.linkSystemLibrary("m", .{});
    const r_surface_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_surface_test_mod }));
    test_step.dependOn(&r_surface_test_run.step);
    b.step("render-surface-test", "Test surfaces into the batch").dependOn(&r_surface_test_run.step);

    // The map from the graphics card's memory (src/render/still.zig) vs. the
    // same surfaces from the batch.  STILL_FUZZ=n does n random maps.
    const still_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/still_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    still_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_still_stubs.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) still_test_mod.addCMacro(d[0], d[1]);
    still_test_mod.linkSystemLibrary("m", .{});
    const still_test_run = b.addRunArtifact(b.addTest(.{ .root_module = still_test_mod }));
    test_step.dependOn(&still_test_run.step);
    b.step("render-still-test", "Test the map from the graphics card's memory").dependOn(&still_test_run.step);

    // The views of a frame (src/render/main.zig) vs. tr_main.c, which stays
    // in the tree as the reference (test/r_main_ref.c).  R_MAIN_FUZZ=n and
    // R_MAIN_BENCH=1 as with the shaders' above.
    const r_main_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/main_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    r_main_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_main_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_main_test_mod.addCMacro(d[0], d[1]);
    r_main_test_mod.linkSystemLibrary("m", .{});
    const r_main_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_main_test_mod }));
    test_step.dependOn(&r_main_test_run.step);
    b.step("render-main-test", "Test the views of a frame").dependOn(&r_main_test_run.step);

    // The map's surfaces and the lights (src/render/world.zig, light.zig) vs.
    // tr_world.c and tr_light.c, which stay in the tree as the reference
    // (test/r_world_ref.c).  R_WORLD_FUZZ=n and R_WORLD_BENCH=1 as with the
    // shaders' above.
    const r_world_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/world_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    r_world_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_world_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_world_test_mod.addCMacro(d[0], d[1]);
    r_world_test_mod.linkSystemLibrary("m", .{});
    const r_world_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_world_test_mod }));
    test_step.dependOn(&r_world_test_run.step);
    b.step("render-world-test", "Test the map's surfaces and the lights").dependOn(&r_world_test_run.step);

    // Scenes and the commands of a frame (src/render/scene.zig, commands.zig)
    // vs. tr_scene.c and tr_cmds.c, which stay in the tree as the reference
    // (test/r_scene_ref.c).  R_SCENE_FUZZ=n and R_SCENE_BENCH=1 as with the
    // shaders' above.
    const r_scene_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/scene_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    r_scene_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_scene_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_scene_test_mod.addCMacro(d[0], d[1]);
    r_scene_test_mod.linkSystemLibrary("m", .{});
    const r_scene_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_scene_test_mod }));
    test_step.dependOn(&r_scene_test_run.step);
    b.step("render-scene-test", "Test scenes and the commands of a frame").dependOn(&r_scene_test_run.step);

    // The back end and the seam to the hardware (src/render/backend.zig,
    // rhi.zig) vs. tr_backend.c and tr_rhi_gpu.c, which stay in the tree as the
    // reference (test/r_backend_ref.c).  R_BACKEND_FUZZ=n and
    // R_BACKEND_BENCH=1 as with the shaders' above.
    const r_backend_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/backend_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    r_backend_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_backend_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_backend_test_mod.addCMacro(d[0], d[1]);
    r_backend_test_mod.linkSystemLibrary("m", .{});
    const r_backend_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_backend_test_mod }));
    test_step.dependOn(&r_backend_test_run.step);
    b.step("render-backend-test", "Test the back end and the seam to the hardware").dependOn(&r_backend_test_run.step);

    // The shadows of players (src/render/player_shadows.zig), which the C never had
    const r_player_shadows_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/player_shadows_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    r_player_shadows_test_mod.addCSourceFiles(.{ .files = &.{ "code/qcommon/q_shared.c", "code/qcommon/q_math.c", "test/r_player_shadows_stubs.c" }, .flags = &(c_flags ++ [_][]const u8{"-DNDEBUG"}) });
    r_player_shadows_test_mod.linkSystemLibrary("m", .{});
    const r_player_shadows_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_player_shadows_test_mod }));
    test_step.dependOn(&r_player_shadows_test_run.step);
    b.step("render-player-shadows-test", "Test the shadows of players").dependOn(&r_player_shadows_test_run.step);

    // The sky, flares and shadows (src/render/sky.zig, flares.zig,
    // shadows.zig) vs. tr_sky.c, tr_flares.c and tr_shadows.c, which stay in the
    // tree as the reference (test/r_sky_ref.c).  R_SKY_FUZZ=n and R_SKY_BENCH=1
    // as with the shaders' above.
    const r_sky_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/sky_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    r_sky_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_sky_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_sky_test_mod.addCMacro(d[0], d[1]);
    r_sky_test_mod.linkSystemLibrary("m", .{});
    const r_sky_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_sky_test_mod }));
    test_step.dependOn(&r_sky_test_run.step);
    b.step("render-sky-test", "Test the sky, flares and shadows").dependOn(&r_sky_test_run.step);

    // The bot library's script parser (src/botlib/script.zig, precomp.zig)
    // vs. l_script.c and l_precomp.c, which stay in the tree as the
    // reference (test/botparse_ref.c).  BOT_PARSE_FUZZ=n, BOT_CORPUS=dir with
    // BOT_CORPUS_LIST=file, BOT_PARSE_BENCH=1: see the test.
    const botparse_test_mod = zmod(b, .{
        .root_source_file = b.path("src/botlib/parse_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "botlib_c", .module = botlib_c.createModule() }},
    });
    botparse_test_mod.addCSourceFiles(.{ .files = &.{
        "test/botparse_ref.c", "test/botparse_ref_script.c", "test/botparse_ref_precomp.c", "code/botlib/l_varargs.c", "code/qcommon/q_shared.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines) |d| if (d[0].len != 0) botparse_test_mod.addCMacro(d[0], d[1]);
    botparse_test_mod.addCMacro("BOTLIB", "1");
    const botparse_test = b.addTest(.{ .name = "botparse-test", .root_module = botparse_test_mod });
    const botparse_test_run = b.addRunArtifact(botparse_test);
    test_step.dependOn(&botparse_test_run.step);
    b.step("botlib-parse-test", "Test the bot library's script parser").dependOn(&botparse_test_run.step);
    // The bot library's route finding (src/botlib/route.zig, routealt.zig) vs.
    // be_aas_route.c and be_aas_routealt.c, which stay in the tree as the
    // reference (test/botroute_ref.c), on the AAS files of real maps:
    // BOT_ROUTE_MAPS=dir and the other BOT_ROUTE_* in the test.
    const botroute_test_mod = zmod(b, .{
        .root_source_file = b.path("src/botlib/route_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "botlib_c", .module = botlib_c.createModule() }},
    });
    botroute_test_mod.addCSourceFiles(.{ .files = &.{
        "test/botroute_ref.c",         "test/botroute_ref_route.c",  "test/botroute_ref_routealt.c",
        "test/botroute_ref_absent.c",  "code/botlib/be_aas_main.c",  "code/botlib/be_aas_file.c",
        "code/botlib/be_aas_sample.c", "code/botlib/be_aas_reach.c", "code/botlib/l_crc.c",
        "code/qcommon/q_shared.c",     "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines) |d| if (d[0].len != 0) botroute_test_mod.addCMacro(d[0], d[1]);
    botroute_test_mod.addCMacro("BOTLIB", "1");
    botroute_test_mod.linkSystemLibrary("m", .{});
    const botroute_test = b.addTest(.{ .name = "botroute-test", .root_module = botroute_test_mod });
    const botroute_test_run = b.addRunArtifact(botroute_test);
    for ([_][]const u8{ "BOT_ROUTE_MAPS", "BOT_ROUTE_ONLY", "BOT_ROUTE_OPS", "BOT_ROUTE_BROKEN", "BOT_ROUTE_ALL", "BOT_ROUTE_BENCH", "BOT_ROUTE_WORLDS", "BOT_ROUTE_SEED", "BOT_ROUTE_PLAIN" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            botroute_test_run.setEnvironmentVariable(name, v);
            botroute_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&botroute_test_run.step);
    b.step("botlib-route-test", "Test the bot library's route finding").dependOn(&botroute_test_run.step);
    b.step("botlib-route-test-bin", "Build the bot route finding's test as a program").dependOn(&b.addInstallArtifact(botroute_test, .{}).step);
    // The bot library's sampling and movement (src/botlib/sample.zig,
    // move.zig) vs. be_aas_sample.c and be_aas_move.c, the reference
    // (test/botmove_ref.c): made-up worlds, or BOT_MOVE_MAPS=dir of AAS files.
    const botmove_test_mod = zmod(b, .{
        .root_source_file = b.path("src/botlib/move_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "botlib_c", .module = botlib_c.createModule() }},
    });
    botmove_test_mod.addCSourceFiles(.{ .files = &.{
        "test/botroute_ref.c",     "test/botmove_ref.c",        "test/botmove_ref_sample.c",
        "test/botmove_ref_move.c", "code/botlib/be_aas_file.c", "code/qcommon/q_shared.c",
        "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG", "-DU_NO_AASSETTINGS" }) });
    for (common_defines) |d| if (d[0].len != 0) botmove_test_mod.addCMacro(d[0], d[1]);
    botmove_test_mod.addCMacro("BOTLIB", "1");
    botmove_test_mod.linkSystemLibrary("m", .{});
    const botmove_test = b.addTest(.{ .name = "botmove-test", .root_module = botmove_test_mod });
    const botmove_test_run = b.addRunArtifact(botmove_test);
    for ([_][]const u8{ "BOT_MOVE_MAPS", "BOT_MOVE_ONLY", "BOT_MOVE_OPS", "BOT_MOVE_WORLDS", "BOT_MOVE_SEED", "BOT_MOVE_RUNS" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            botmove_test_run.setEnvironmentVariable(name, v);
            botmove_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&botmove_test_run.step);
    b.step("botlib-move-test", "Test the bot library's sampling and movement").dependOn(&botmove_test_run.step);
    b.step("botlib-move-test-bin", "Build the bot movement's test as a program").dependOn(&b.addInstallArtifact(botmove_test, .{}).step);
    // The bot library's reachability (src/botlib/reach.zig) vs.
    // be_aas_reach.c renamed ref_* (test/botreach_ref_reach.c), both on the
    // one sampling and movement: made-up worlds, or BOT_REACH_MAPS=dir of
    // unoptimized AAS files (BOT_REACH_BSP=dir: their BSPs' entities).
    const botreach_test_mod = zmod(b, .{
        .root_source_file = b.path("src/botlib/reach_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "botlib_c", .module = botlib_c.createModule() }},
    });
    botreach_test_mod.addCSourceFiles(.{ .files = &.{
        "test/botroute_ref.c",       "test/botmove_ref.c",      "test/botreach_ref_reach.c",
        "code/botlib/be_aas_file.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG", "-DU_NO_AASSETTINGS", "-DU_REACH_ZIG", "-Wno-absolute-value" }) });
    for (common_defines) |d| if (d[0].len != 0) botreach_test_mod.addCMacro(d[0], d[1]);
    botreach_test_mod.addCMacro("BOTLIB", "1");
    botreach_test_mod.linkSystemLibrary("m", .{});
    const botreach_test = b.addTest(.{ .name = "botreach-test", .root_module = botreach_test_mod });
    const botreach_test_run = b.addRunArtifact(botreach_test);
    for ([_][]const u8{ "BOT_REACH_MAPS", "BOT_REACH_BSP", "BOT_REACH_ONLY", "BOT_REACH_OPS", "BOT_REACH_WORLDS", "BOT_REACH_SEED", "BOT_REACH_RUNS", "BOT_REACH_COVER", "BOT_ROUTE_DUMP" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            botreach_test_run.setEnvironmentVariable(name, v);
            botreach_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&botreach_test_run.step);
    b.step("botlib-reach-test", "Test the bot library's reachability").dependOn(&botreach_test_run.step);
    b.step("botlib-reach-test-bin", "Build the bot reachability's test as a program").dependOn(&b.addInstallArtifact(botreach_test, .{}).step);
    // The bot library's AAS layer (src/botlib/aasmain.zig, aasfile.zig,
    // bspq3.zig, entity.zig, cluster.zig, optimize.zig, debug.zig) vs. the C
    // renamed ref_* (test/botaas_ref_*.c), taking turns on the one aasworld:
    // made-up worlds, or BOT_AAS_MAPS=dir[:dir] of AAS files (BOT_AAS_BSP=dir:
    // their BSPs' entities).
    const botaas_test_mod = zmod(b, .{
        .root_source_file = b.path("src/botlib/aas_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "botlib_c", .module = botlib_c.createModule() }},
    });
    botaas_test_mod.addCSourceFiles(.{ .files = &.{
        "test/botroute_ref.c",       "test/botaas_ref.c",          "test/botaas_ref_main.c",
        "test/botaas_ref_file.c",    "test/botaas_ref_bspq3.c",    "test/botaas_ref_entity.c",
        "test/botaas_ref_cluster.c", "test/botaas_ref_optimize.c", "test/botaas_ref_debug.c",
        "code/botlib/l_varargs.c",   "code/qcommon/q_shared.c",    "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG", "-Wno-absolute-value" }) });
    for (common_defines) |d| if (d[0].len != 0) botaas_test_mod.addCMacro(d[0], d[1]);
    botaas_test_mod.addCMacro("BOTLIB", "1");
    botaas_test_mod.linkSystemLibrary("m", .{});
    const botaas_test = b.addTest(.{ .name = "botaas-test", .root_module = botaas_test_mod });
    const botaas_test_run = b.addRunArtifact(botaas_test);
    for ([_][]const u8{ "BOT_AAS_MAPS", "BOT_AAS_BSP", "BOT_AAS_ONLY", "BOT_AAS_OPS", "BOT_AAS_WORLDS", "BOT_AAS_SEED", "BOT_AAS_RUNS", "BOT_ROUTE_DUMP" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            botaas_test_run.setEnvironmentVariable(name, v);
            botaas_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&botaas_test_run.step);
    b.step("botlib-aas-test", "Test the bot library's AAS layer").dependOn(&botaas_test_run.step);
    b.step("botlib-aas-test-bin", "Build the bot AAS layer's test as a program").dependOn(&b.addInstallArtifact(botaas_test, .{}).step);
    // The bot library's helpers (src/botlib/crc.zig, memory.zig, libvar.zig,
    // log.zig, lstruct.zig) vs. the C renamed ref_* (test/botutil_ref_*.c).
    const botutil_test_mod = zmod(b, .{
        .root_source_file = b.path("src/botlib/util_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "botlib_c", .module = botlib_c.createModule() }},
    });
    botutil_test_mod.addCSourceFiles(.{ .files = &.{
        "test/botutil_ref.c",        "test/botutil_ref_crc.c",    "test/botutil_ref_log.c",
        "test/botutil_ref_libvar.c", "test/botutil_ref_memory.c", "test/botutil_ref_struct.c",
        "code/botlib/l_varargs.c",   "code/botlib/l_logwrite.c",  "code/qcommon/q_shared.c",
        "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines) |d| if (d[0].len != 0) botutil_test_mod.addCMacro(d[0], d[1]);
    botutil_test_mod.addCMacro("BOTLIB", "1");
    botutil_test_mod.linkSystemLibrary("m", .{});
    const botutil_test = b.addTest(.{ .name = "botutil-test", .root_module = botutil_test_mod });
    const botutil_test_run = b.addRunArtifact(botutil_test);
    for ([_][]const u8{ "BOT_UTIL_RUNS", "BOT_UTIL_SEED", "BOT_UTIL_OPS", "BOT_UTIL_ONLY", "BOT_UTIL_CONLY", "BOT_UTIL_DUMP" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            botutil_test_run.setEnvironmentVariable(name, v);
            botutil_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&botutil_test_run.step);
    b.step("botlib-util-test", "Test the bot library's helpers").dependOn(&botutil_test_run.step);
    b.step("botlib-util-test-bin", "Build the bot helpers' test as a program").dependOn(&b.addInstallArtifact(botutil_test, .{}).step);
    // The bot library's weights, weapon AI, genetic selection and characters
    // (src/botlib/weight.zig, weap.zig, gen.zig, character.zig) vs. the C
    // renamed ref_* (test/botai_ref_*.c).  BOT_AI_CORPUS=dir: the shipped
    // bots in dir/botfiles as well.
    const botai_test_mod = zmod(b, .{
        .root_source_file = b.path("src/botlib/ai_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "botlib_c", .module = botlib_c.createModule() }},
    });
    botai_test_mod.addCSourceFiles(.{ .files = &.{
        "test/botai_ref.c",        "test/botai_ref_weight.c", "test/botai_ref_weap.c",
        "test/botai_ref_gen.c",    "test/botai_ref_char.c",   "code/botlib/l_varargs.c",
        "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines) |d| if (d[0].len != 0) botai_test_mod.addCMacro(d[0], d[1]);
    botai_test_mod.addCMacro("BOTLIB", "1");
    botai_test_mod.linkSystemLibrary("m", .{});
    const botai_test = b.addTest(.{ .name = "botai-test", .root_module = botai_test_mod });
    const botai_test_run = b.addRunArtifact(botai_test);
    for ([_][]const u8{ "BOT_AI_RUNS", "BOT_AI_SEED", "BOT_AI_OPS", "BOT_AI_ONLY", "BOT_AI_CONLY", "BOT_AI_DUMP", "BOT_AI_CORPUS" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            botai_test_run.setEnvironmentVariable(name, v);
            botai_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&botai_test_run.step);
    b.step("botlib-ai-test", "Test the bot library's weights, weapons, genetic selection and characters").dependOn(&botai_test_run.step);
    b.step("botlib-ai-test-bin", "Build the bot weights' test as a program").dependOn(&b.addInstallArtifact(botai_test, .{}).step);
    // The bot library's goals (src/botlib/goal.zig) vs. be_ai_goal.c renamed
    // ref_* (test/botgoal_ref_goal.c), on a made-up AAS (test/botgoal_aas.c).
    // BOT_GOAL_CORPUS=dir: the shipped items and item weights in
    // dir/botfiles as well.
    const botgoal_test_mod = zmod(b, .{
        .root_source_file = b.path("src/botlib/goal_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "botlib_c", .module = botlib_c.createModule() }},
    });
    botgoal_test_mod.addCSourceFiles(.{ .files = &.{
        "test/botai_ref.c",        "test/botgoal_ref_goal.c", "test/botgoal_aas.c",
        "code/botlib/l_varargs.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines) |d| if (d[0].len != 0) botgoal_test_mod.addCMacro(d[0], d[1]);
    botgoal_test_mod.addCMacro("BOTLIB", "1");
    botgoal_test_mod.linkSystemLibrary("m", .{});
    const botgoal_test = b.addTest(.{ .name = "botgoal-test", .root_module = botgoal_test_mod });
    const botgoal_test_run = b.addRunArtifact(botgoal_test);
    for ([_][]const u8{ "BOT_GOAL_RUNS", "BOT_GOAL_SEED", "BOT_GOAL_OPS", "BOT_GOAL_ONLY", "BOT_GOAL_CONLY", "BOT_GOAL_DUMP", "BOT_GOAL_CORPUS" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            botgoal_test_run.setEnvironmentVariable(name, v);
            botgoal_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&botgoal_test_run.step);
    b.step("botlib-goal-test", "Test the bot library's goals").dependOn(&botgoal_test_run.step);
    b.step("botlib-goal-test-bin", "Build the bot goals' test as a program").dependOn(&b.addInstallArtifact(botgoal_test, .{}).step);
    // The bots' movement (src/botlib/travel.zig) vs. be_ai_move.c renamed
    // ref_* (test/bottravel_ref_move.c), on a made-up AAS
    // (test/bottravel_aas.c).
    const bottravel_test_mod = zmod(b, .{
        .root_source_file = b.path("src/botlib/travel_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "botlib_c", .module = botlib_c.createModule() }},
    });
    bottravel_test_mod.addCSourceFiles(.{ .files = &.{
        "test/botai_ref.c",        "test/bottravel_ref_move.c", "test/bottravel_aas.c",
        "code/botlib/l_varargs.c", "code/qcommon/q_shared.c",   "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines) |d| if (d[0].len != 0) bottravel_test_mod.addCMacro(d[0], d[1]);
    bottravel_test_mod.addCMacro("BOTLIB", "1");
    bottravel_test_mod.linkSystemLibrary("m", .{});
    const bottravel_test = b.addTest(.{ .name = "bottravel-test", .root_module = bottravel_test_mod });
    const bottravel_test_run = b.addRunArtifact(bottravel_test);
    for ([_][]const u8{ "BOT_TRAVEL_RUNS", "BOT_TRAVEL_SEED", "BOT_TRAVEL_OPS", "BOT_TRAVEL_ONLY", "BOT_TRAVEL_CONLY", "BOT_TRAVEL_DUMP" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            bottravel_test_run.setEnvironmentVariable(name, v);
            bottravel_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&bottravel_test_run.step);
    b.step("botlib-travel-test", "Test the bots' movement along reachabilities").dependOn(&bottravel_test_run.step);
    b.step("botlib-travel-test-bin", "Build the bots' travel test as a program").dependOn(&b.addInstallArtifact(bottravel_test, .{}).step);
    // The bots' chat and elementary actions (src/botlib/chat.zig, action.zig)
    // vs. be_ai_chat.c and be_ea.c renamed ref_* (test/botchat_ref_*.c).
    // BOT_CHAT_CORPUS=dir: the shipped files in dir/botfiles as well.
    const botchat_test_mod = zmod(b, .{
        .root_source_file = b.path("src/botlib/chat_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "botlib_c", .module = botlib_c.createModule() }},
    });
    botchat_test_mod.addCSourceFiles(.{ .files = &.{
        "test/botai_ref.c",        "test/botchat_ref_chat.c", "test/botchat_ref_ea.c", "test/botchat_stubs.c",
        "code/botlib/l_varargs.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines) |d| if (d[0].len != 0) botchat_test_mod.addCMacro(d[0], d[1]);
    botchat_test_mod.addCMacro("BOTLIB", "1");
    botchat_test_mod.linkSystemLibrary("m", .{});
    const botchat_test = b.addTest(.{ .name = "botchat-test", .root_module = botchat_test_mod });
    const botchat_test_run = b.addRunArtifact(botchat_test);
    for ([_][]const u8{ "BOT_CHAT_RUNS", "BOT_CHAT_SEED", "BOT_CHAT_OPS", "BOT_CHAT_ONLY", "BOT_CHAT_CONLY", "BOT_CHAT_DUMP", "BOT_CHAT_CORPUS" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            botchat_test_run.setEnvironmentVariable(name, v);
            botchat_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&botchat_test_run.step);
    b.step("botlib-chat-test", "Test the bots' chat and elementary actions").dependOn(&botchat_test_run.step);
    b.step("botlib-chat-test-bin", "Build the bots' chat test as a program").dependOn(&b.addInstallArtifact(botchat_test, .{}).step);
    // The bot library's interface (src/botlib/interface.zig) vs. be_interface.c
    // renamed ref_* (test/botiface_ref_interface.c), over the real library.
    const botiface_test_mod = zmod(b, .{
        .root_source_file = b.path("src/botlib/interface_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "botlib_c", .module = botlib_c.createModule() }},
    });
    botiface_test_mod.addCSourceFiles(.{ .files = &.{
        "test/botai_ref.c",        "test/botiface_ref_interface.c", "test/botiface_stubs.c",
        "code/botlib/l_varargs.c", "code/qcommon/q_shared.c",       "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines) |d| if (d[0].len != 0) botiface_test_mod.addCMacro(d[0], d[1]);
    botiface_test_mod.addCMacro("BOTLIB", "1");
    botiface_test_mod.linkSystemLibrary("m", .{});
    const botiface_test = b.addTest(.{ .name = "botiface-test", .root_module = botiface_test_mod });
    const botiface_test_run = b.addRunArtifact(botiface_test);
    for ([_][]const u8{ "BOT_IFACE_RUNS", "BOT_IFACE_SEED", "BOT_IFACE_CONLY", "BOT_IFACE_DUMP" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            botiface_test_run.setEnvironmentVariable(name, v);
            botiface_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&botiface_test_run.step);
    b.step("botlib-interface-test", "Test the bot library's interface").dependOn(&botiface_test_run.step);
    b.step("botlib-interface-test-bin", "Build the bot interface's test as a program").dependOn(&b.addInstallArtifact(botiface_test, .{}).step);
    // (the test as a program in zig-out/bin, to run it by hand)
    b.step("botlib-parse-test-bin", "Build the bot parser's test as a program").dependOn(&b.addInstallArtifact(botparse_test, .{}).step);

    // The sound mixer (src/sound/mixer.zig) vs. snd_dma.c and snd_dmahd.c.
    // SND_FUZZ=n runs n scenarios; the test reads it itself (zig 0.17
    // caches the configuration, so a build.zig env read would go stale),
    // and a passing run is cached: change SND_FUZZ alone and nothing reruns.
    const snd_test_mod = zmod(b, .{
        .root_source_file = b.path("src/sound/mixer_test.zig"),
        .target = target,
        // mixing is most of the time: safe, but optimized
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    for (snd_ref_src) |name| {
        snd_test_mod.addCSourceFile(.{
            .file = b.path("test/snd_ref.c"),
            .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", b.fmt("-DREF_FILE=\"../code/client/{s}\"", .{name}) }),
        });
    }
    snd_test_mod.addCSourceFiles(.{ .files = &.{ "test/snd_ref_stubs.c", "code/qcommon/q_math.c" }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) snd_test_mod.addCMacro(d[0], d[1]);
    snd_test_mod.linkSystemLibrary("m", .{});
    const snd_test_run = b.addRunArtifact(b.addTest(.{ .root_module = snd_test_mod }));
    test_step.dependOn(&snd_test_run.step);

    // S_Init and the S_* calls (src/sound/main.zig) vs. snd_main.c.
    const sndmain_test_mod = zmod(b, .{
        .root_source_file = b.path("src/sound/main_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sndmain_test_mod.addCSourceFiles(.{ .files = &.{ "test/sndmain_ref.c", "test/sndmain_ref_stubs.c", "code/qcommon/q_shared.c" }, .flags = &c_flags });
    for (common_defines) |d| sndmain_test_mod.addCMacro(d[0], d[1]);
    const sndmain_test_run = b.addRunArtifact(b.addTest(.{ .root_module = sndmain_test_mod }));
    test_step.dependOn(&sndmain_test_run.step);

    // The RoQ cinematics (src/client/cinematic.zig) vs. cl_cin.c.
    const cin_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/cinematic_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    cin_test_mod.addCSourceFiles(.{ .files = &.{ "test/cin_ref.c", "test/cin_ref_stubs.c", "code/qcommon/q_shared.c" }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) cin_test_mod.addCMacro(d[0], d[1]);
    const cin_test_run = b.addRunArtifact(b.addTest(.{ .root_module = cin_test_mod }));
    test_step.dependOn(&cin_test_run.step);

    // The sound codecs (src/sound/codec.zig) vs. snd_codec*.c.  Needs
    // libvorbis; CODEC_FUZZ=n and SND_CORPUS=dir are read by the test.
    if (use_vorbis) {
        const codec_test_mod = zmod(b, .{
            .root_source_file = b.path("src/sound/codec_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "sound_options", .module = sound_opts.createModule() },
                .{ .name = "vorbis", .module = vorbis_c.createModule() },
            },
        });
        for (codec_ref_src) |name| {
            codec_test_mod.addCSourceFile(.{
                .file = b.path("test/codec_ref.c"),
                .flags = &(c_flags ++ [_][]const u8{b.fmt("-DREF_FILE=\"../code/client/{s}\"", .{name})}),
            });
        }
        codec_test_mod.addCSourceFiles(.{ .files = &.{ "test/codec_ref_stubs.c", "code/qcommon/q_shared.c" }, .flags = &c_flags });
        for (common_defines) |d| codec_test_mod.addCMacro(d[0], d[1]);
        codec_test_mod.addCMacro("USE_CODEC_VORBIS", "1");
        platform.addDeps(b, codec_test_mod);
        for ([_][]const u8{ "vorbisfile", "vorbis", "ogg" }) |lib|
            codec_test_mod.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
        const codec_test_run = b.addRunArtifact(b.addTest(.{ .root_module = codec_test_mod }));
        test_step.dependOn(&codec_test_run.step);
    }

    // Com_MD5File (src/md5.zig) vs. md5.c, which stays as the reference.
    const md5_test_mod = zmod(b, .{
        .root_source_file = b.path("src/md5.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    md5_test_mod.addCSourceFiles(.{ .files = &.{"test/md5_ref.c"}, .flags = &c_flags });
    for (common_defines) |d| md5_test_mod.addCMacro(d[0], d[1]);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = md5_test_mod })).step);

    // Unpacking (src/inflate.zig) vs. std.compress.flate, checked as a debug
    // build is.  INFLATE_FUZZ=n has n random streams (1,500).
    const inflate_test_run = b.addRunArtifact(b.addTest(.{
        .name = "inflate-test",
        .root_module = zmod(b, .{
            .root_source_file = b.path("src/inflate_test.zig"),
            .target = target,
            .optimize = .safe, // the checks are what finds a read or write outside
            .link_libc = true,
        }),
    }));
    test_step.dependOn(&inflate_test_run.step);
    b.step("inflate-test", "Test the unpacking").dependOn(&inflate_test_run.step);

    // pk3 reading (src/fs/pk3.zig) vs. unzip.c, which stays in the tree
    // as the reference.  PK3_CORPUS=dir also compares dir/*.pk3.
    const pk3_test_mod = zmod(b, .{
        .root_source_file = b.path("src/fs/pk3_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "inflate", .module = inflate_mod }},
    });
    pk3_test_mod.addCSourceFiles(.{ .files = &.{ "code/qcommon/unzip.c", "test/pk3_ref_stubs.c" }, .flags = &c_flags });
    for (common_defines) |d| pk3_test_mod.addCMacro(d[0], d[1]);
    const pk3_test_run = b.addRunArtifact(b.addTest(.{ .root_module = pk3_test_mod }));
    if (b.graph.environ_map.get("PK3_CORPUS")) |dir| {
        pk3_test_run.setEnvironmentVariable("PK3_CORPUS", dir);
        pk3_test_run.has_side_effects = true;
    }
    test_step.dependOn(&pk3_test_run.step);

    // Network messages (src/net/msg.zig) vs. msg.c and huffman.c, which stay
    // in the tree as the reference.  MSG_BENCH=1 also times both.
    const msg_test_mod = zmod(b, .{
        .root_source_file = b.path("src/net/msg_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    msg_test_mod.addCSourceFiles(.{ .files = &.{"test/msg_ref.c"}, .flags = &c_flags });
    for (common_defines) |d| msg_test_mod.addCMacro(d[0], d[1]);
    const msg_test_run = b.addRunArtifact(b.addTest(.{ .root_module = msg_test_mod }));
    if (b.graph.environ_map.get("MSG_BENCH")) |v| {
        msg_test_run.setEnvironmentVariable("MSG_BENCH", v);
        msg_test_run.has_side_effects = true;
    }
    test_step.dependOn(&msg_test_run.step);

    // Who is sent to whom with sv_antiWallhack (src/server/hide.zig), and which
    // walls hide (src/cm/sight.zig).
    const sight_mod = zmod(b, .{
        .root_source_file = b.path("src/cm/sight_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "bsp", .module = bsp_mod }},
    });
    const hide_mod = zmod(b, .{
        .root_source_file = b.path("src/server/hide_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
    });
    // Who aims at whom through walls (src/server/watch.zig).
    const watch_mod = zmod(b, .{
        .root_source_file = b.path("src/server/watch_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
    });
    // How far back in time a shot goes (src/server/lagcap.zig).
    const lagcap_mod = zmod(b, .{
        .root_source_file = b.path("src/server/lagcap_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
    });
    const lagcap_run = b.addRunArtifact(b.addTest(.{ .root_module = lagcap_mod }));
    b.step("test-lagcap", "Test sv_maxRewind").dependOn(&lagcap_run.step);
    test_step.dependOn(&lagcap_run.step);
    // What the game's bots are helped with (src/server/botaid.zig).
    const botaid_mod = zmod(b, .{
        .root_source_file = b.path("src/server/botaid_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
    });
    const botaid_run = b.addRunArtifact(b.addTest(.{ .root_module = botaid_mod }));
    b.step("test-botaid", "Test bot_smarter").dependOn(&botaid_run.step);
    test_step.dependOn(&botaid_run.step);
    // Who takes off bans that are over (src/server/bans.zig).
    const bans_mod = zmod(b, .{
        .root_source_file = b.path("src/server/bans_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
    });
    const bans_run = b.addRunArtifact(b.addTest(.{ .root_module = bans_mod }));
    b.step("test-bans", "Test the end of bans").dependOn(&bans_run.step);
    test_step.dependOn(&bans_run.step);
    // Who is held back to a least ping (src/server/pingfloor.zig), and the
    // packets that wait (src/net/netsim.zig).
    const floor_mod = zmod(b, .{
        .root_source_file = b.path("src/server/pingfloor_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
    });
    const netsim_mod = zmod(b, .{
        .root_source_file = b.path("src/net/netsim.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // Whose move counts first with sv_fairMode (src/server/fairmode.zig).
    const fair_mod = zmod(b, .{
        .root_source_file = b.path("src/server/fairmode_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
    });
    const floor_step = b.step("test-pingfloor", "Test sv_pingFloor and sv_fairMode");
    for ([_]*std.Build.Module{ floor_mod, netsim_mod, fair_mod }) |m| {
        const run = b.addRunArtifact(b.addTest(.{ .root_module = m }));
        floor_step.dependOn(&run.step);
        test_step.dependOn(&run.step);
    }
    const sight_step = b.step("test-sight", "Test sv_antiWallhack");
    for ([_]*std.Build.Module{ sight_mod, hide_mod, watch_mod }) |m| {
        const run = b.addRunArtifact(b.addTest(.{ .root_module = m }));
        sight_step.dependOn(&run.step);
        test_step.dependOn(&run.step);
    }

    // Collision map loading, queries, traces and curved surfaces
    // (src/cm/load.zig, query.zig, boxtrace.zig, patchcollide.zig) vs.
    // cm_load.c, cm_test.c, cm_trace.c, cm_patch.c and cm_polylib.c, which
    // stay in the tree as the reference (test/cm_ref.c builds them).
    // BSP_CORPUS=dir also loads every map in dir/*.pk3 both ways.
    const cm_test_mod = zmod(b, .{
        .root_source_file = b.path("src/cm/load_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "bsp", .module = bsp_mod },
            .{ .name = "pk3", .module = pk3_mod },
        },
    });
    cm_test_mod.addCSourceFiles(.{ .files = &.{
        "test/cm_ref.c", "code/qcommon/q_math.c", "code/qcommon/md4.c",
    }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines) |d| cm_test_mod.addCMacro(d[0], d[1]);
    // As release builds: cm_trace.c asserts that the plane a trace hit has a
    // unit normal, which a damaged map's need not.
    cm_test_mod.addCMacro("NDEBUG", "1");
    const cm_test_run = b.addRunArtifact(b.addTest(.{ .root_module = cm_test_mod }));
    // CM_FUZZ=n: n damaged maps instead of 3,000 (and n/10 wild patches).
    inline for (.{ "BSP_CORPUS", "CM_FUZZ" }) |name| if (b.graph.environ_map.get(name)) |v| {
        cm_test_run.setEnvironmentVariable(name, v);
        cm_test_run.has_side_effects = true;
    };
    test_step.dependOn(&cm_test_run.step);
    b.step("test-cm", "Run only the collision tests").dependOn(&cm_test_run.step);

    const curve_ref_flags = [_][]const u8{
        "-ffp-contract=off",
        "-DR_SubdividePatchToGrid=ref_R_SubdividePatchToGrid",
        "-DR_GridInsertColumn=ref_R_GridInsertColumn",
        "-DR_GridInsertRow=ref_R_GridInsertRow",
        "-DR_FreeSurfaceGridMesh=ref_R_FreeSurfaceGridMesh",
        "-DR_CreateSurfaceGridMesh=ref_R_CreateSurfaceGridMesh",
    };

    // The renderer's world map loading (src/render/bsp.zig, curve.zig and
    // stitch.zig) vs. tr_bsp.c and tr_curve.c, which stay in the tree
    // as the reference (test/r_bsp_ref.c, over stubs of the rest of the
    // renderer).  BSP_CORPUS=dir also loads every map
    // in dir/*.pk3 both ways; R_FUZZ=n runs n damaged maps (2,000).
    const r_bsp_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/bsp_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "bsp", .module = bsp_mod },
            .{ .name = "pk3", .module = pk3_mod },
            .{ .name = "renderer_c", .module = renderer_c.createModule() },
        },
    });
    // Without contraction, so the C's float sums round as the Zig's do.
    r_bsp_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_bsp_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-Wno-self-assign" }) });
    // tr_curve.c for the reference, its functions renamed ref_* (as
    // test/r_bsp_ref.c renames tr_bsp.c's calls to them).
    r_bsp_test_mod.addCSourceFiles(.{ .files = &.{"code/renderer/tr_curve.c"}, .flags = &(c_flags ++ curve_ref_flags) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_bsp_test_mod.addCMacro(d[0], d[1]);
    r_bsp_test_mod.addCMacro("NDEBUG", "1");
    const r_bsp_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_bsp_test_mod }));
    inline for (.{ "BSP_CORPUS", "R_FUZZ" }) |name| if (b.graph.environ_map.get(name)) |v| {
        r_bsp_test_run.setEnvironmentVariable(name, v);
        r_bsp_test_run.has_side_effects = true;
    };
    test_step.dependOn(&r_bsp_test_run.step);

    // The shader system (src/render/shader.zig) vs.
    // tr_shader.c, which stays in the tree as the reference
    // (test/r_shader_ref.c).  BSP_CORPUS=dir also loads the shader files of
    // dir/*.pk3 both ways; SHADER_FUZZ=n runs n damaged texts (1,500).
    const r_shader_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/shader_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "bsp", .module = bsp_mod },
            .{ .name = "pk3", .module = pk3_mod },
            .{ .name = "renderer_c", .module = renderer_c.createModule() },
        },
    });
    r_shader_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_shader_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-Wno-self-assign" }) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_shader_test_mod.addCMacro(d[0], d[1]);
    r_shader_test_mod.addCMacro("NDEBUG", "1");
    const r_shader_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_shader_test_mod }));
    inline for (.{ "BSP_CORPUS", "SHADER_FUZZ" }) |name| if (b.graph.environ_map.get(name)) |v| {
        r_shader_test_run.setEnvironmentVariable(name, v);
        r_shader_test_run.has_side_effects = true;
    };
    test_step.dependOn(&r_shader_test_run.step);

    // Model loading (src/render/model.zig) vs.
    // tr_model.c, which stays in the tree as the reference
    // (test/r_model_ref.c).  BSP_CORPUS=dir also registers every model of
    // dir/*.pk3 both ways; MODEL_FUZZ=n runs n damaged cases (3,000).
    const r_model_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/model_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "pk3", .module = pk3_mod },
            .{ .name = "renderer_c", .module = renderer_c.createModule() },
        },
    });
    r_model_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_model_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-Wno-self-assign" }) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_model_test_mod.addCMacro(d[0], d[1]);
    r_model_test_mod.addCMacro("NDEBUG", "1");
    const r_model_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_model_test_mod }));
    inline for (.{ "BSP_CORPUS", "MODEL_FUZZ" }) |name| if (b.graph.environ_map.get(name)) |v| {
        r_model_test_run.setEnvironmentVariable(name, v);
        r_model_test_run.has_side_effects = true;
    };
    test_step.dependOn(&r_model_test_run.step);

    // Curved surfaces (src/render/curve.zig) vs.
    // tr_curve.c, which stays in the tree as the reference, renamed ref_*
    // (test/r_curve_ref.c).  CURVE_CASES=n sets the number of patches.
    const r_curve_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/curve_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "bsp", .module = bsp_mod },
            .{ .name = "renderer_c", .module = renderer_c.createModule() },
        },
    });
    r_curve_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_curve_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    r_curve_test_mod.addCSourceFiles(.{ .files = &.{"code/renderer/tr_curve.c"}, .flags = &(c_flags ++ curve_ref_flags) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_curve_test_mod.addCMacro(d[0], d[1]);
    r_curve_test_mod.addCMacro("NDEBUG", "1");
    const r_curve_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_curve_test_mod }));
    if (b.graph.environ_map.get("CURVE_CASES")) |v| {
        r_curve_test_run.setEnvironmentVariable("CURVE_CASES", v);
        r_curve_test_run.has_side_effects = true;
    }
    test_step.dependOn(&r_curve_test_run.step);

    // Marks on the map and the shaders' noise (src/render/marks.zig,
    // noise.zig) vs. tr_marks.c and tr_noise.c, which stay in the tree as the
    // reference (test/r_marks_ref.c).  R_MARKS_FUZZ=n and R_MARKS_BENCH=1 as
    // with the shaders' above.
    const r_marks_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/marks_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    r_marks_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_marks_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-DNDEBUG" }) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_marks_test_mod.addCMacro(d[0], d[1]);
    r_marks_test_mod.linkSystemLibrary("m", .{});
    const r_marks_test = b.addTest(.{ .root_module = r_marks_test_mod });
    const r_marks_test_run = b.addRunArtifact(r_marks_test);
    test_step.dependOn(&r_marks_test_run.step);
    b.step("render-marks-test", "Test marks on the map and the noise").dependOn(&r_marks_test_run.step);
    b.step("render-marks-test-bin", "Install the binary of that test").dependOn(&b.addInstallArtifact(r_marks_test, .{ .dest_sub_path = "render-marks-test" }).step);

    // Skins (src/render/skin.zig) vs. tr_skin.c, which stays in the tree as the
    // reference, over stubs that catch writes past an allocation and reads
    // past a file (test/r_skin_ref.c).
    // BSP_CORPUS=dir also loads every .skin of dir/*.pk3; R_SKIN_FUZZ=n reads
    // n random files (20000).
    const r_skin_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/skin_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "pk3", .module = pk3_mod },
            .{ .name = "renderer_c", .module = renderer_c.createModule() },
        },
    });
    r_skin_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_skin_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &c_flags });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_skin_test_mod.addCMacro(d[0], d[1]);
    r_skin_test_mod.addCMacro("NDEBUG", "1");
    const r_skin_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_skin_test_mod }));
    inline for (.{ "BSP_CORPUS", "R_SKIN_FUZZ" }) |name| if (b.graph.environ_map.get(name)) |v| {
        r_skin_test_run.setEnvironmentVariable(name, v);
        r_skin_test_run.has_side_effects = true;
    };
    test_step.dependOn(&r_skin_test_run.step);
    b.step("render-skin-test", "Test skins").dependOn(&r_skin_test_run.step);

    // The renderer's start, end and cvars, and the screenshots
    // (src/render/init.zig, screenshot.zig) vs. tr_init.c, which stays in the
    // tree as the reference (test/r_init_ref.c).  R_INIT_FUZZ=n plays n random
    // games (400).
    const r_init_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/init_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    r_init_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_init_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_init_test_mod.addCMacro(d[0], d[1]);
    r_init_test_mod.addCMacro("NDEBUG", "1");
    r_init_test_mod.linkSystemLibrary("m", .{});
    const r_init_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_init_test_mod }));
    if (b.graph.environ_map.get("R_INIT_FUZZ")) |v| {
        r_init_test_run.setEnvironmentVariable("R_INIT_FUZZ", v);
        r_init_test_run.has_side_effects = true;
    }
    test_step.dependOn(&r_init_test_run.step);
    b.step("render-init-test", "Test the renderer's start and end, and screenshots").dependOn(&r_init_test_run.step);

    // Fonts (src/render/font.zig) vs. tr_font.c, which stays in the tree as the
    // reference (test/r_font_ref.c).  BSP_CORPUS=dir also loads the fonts of
    // dir/*.pk3; R_FONT_FUZZ=n plays n random games (2000).
    const r_font_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/font_test.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "pk3", .module = pk3_mod },
            .{ .name = "renderer_c", .module = renderer_c.createModule() },
        },
    });
    r_font_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_font_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &c_flags });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_font_test_mod.addCMacro(d[0], d[1]);
    r_font_test_mod.addCMacro("NDEBUG", "1");
    const r_font_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_font_test_mod }));
    inline for (.{ "BSP_CORPUS", "R_FONT_FUZZ" }) |name| if (b.graph.environ_map.get(name)) |v| {
        r_font_test_run.setEnvironmentVariable(name, v);
        r_font_test_run.has_side_effects = true;
    };
    test_step.dependOn(&r_font_test_run.step);
    b.step("render-font-test", "Test fonts").dependOn(&r_font_test_run.step);

    // MD3 drawing (src/render/mesh.zig) vs. tr_mesh.c,
    // which stays in the tree as the reference (test/r_mesh_ref.c).
    // MESH_CASES=n sets the number of entities (4,000).
    const r_mesh_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/mesh_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "renderer_c", .module = renderer_c.createModule() }},
    });
    r_mesh_test_mod.addCSourceFiles(.{ .files = &.{
        "test/r_mesh_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) r_mesh_test_mod.addCMacro(d[0], d[1]);
    r_mesh_test_mod.addCMacro("NDEBUG", "1");
    const r_mesh_test_run = b.addRunArtifact(b.addTest(.{ .root_module = r_mesh_test_mod }));
    if (b.graph.environ_map.get("MESH_CASES")) |v| {
        r_mesh_test_run.setEnvironmentVariable("MESH_CASES", v);
        r_mesh_test_run.has_side_effects = true;
    }
    test_step.dependOn(&r_mesh_test_run.step);
    const render_load_step = b.step("render-load-test", "Test maps, curves, models, their drawing and shaders");
    for ([_]*std.Build.Step.Run{ r_bsp_test_run, r_curve_test_run, r_model_test_run, r_mesh_test_run, r_shader_test_run }) |run| render_load_step.dependOn(&run.step);

    const ts_mod = zmod(b, .{
        .root_source_file = b.path("src/net/timesync.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ts_mod.addCSourceFiles(.{ .files = &.{"test/timesync_ref.c"}, .flags = &c_flags });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ts_mod })).step);

    // What the server sends and where its entities are (src/server) vs.
    // sv_net_chan.c, sv_snapshot.c and sv_world.c, which stay in the tree as
    // the reference (test/server_ref.c renames them).  SV_FUZZ=n, SV_OPS=n,
    // SV_FIRST=k and SV_VERBOSE=1|2|3 are read by the test itself.
    const server_test_mod = zmod(b, .{
        .root_source_file = b.path("src/server/server_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "server_c", .module = server_c.createModule() },
            .{ .name = "msg", .module = msg_mod },
        },
    });
    for ([_][]const u8{ "sv_net_chan.c", "sv_snapshot.c", "sv_world.c" }) |name| {
        server_test_mod.addCSourceFile(.{
            .file = b.path("test/server_ref.c"),
            .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", b.fmt("-DREF_FILE=\"../code/server/{s}\"", .{name}) }),
        });
    }
    server_test_mod.addCSourceFiles(.{ .files = &.{ "test/server_ref_stubs.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c" }, .flags = &c_flags });
    for (common_defines) |d| server_test_mod.addCMacro(d[0], d[1]);
    server_test_mod.linkSystemLibrary("m", .{});
    const server_test = b.addTest(.{ .root_module = server_test_mod });
    const server_test_run = b.addRunArtifact(server_test);
    for ([_][]const u8{ "SV_FUZZ", "SV_OPS", "SV_FIRST", "SV_VERBOSE" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            server_test_run.setEnvironmentVariable(name, v);
            server_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&server_test_run.step);

    // The server's clients (src/server/client.zig) vs. sv_client.c, which
    // stays in the tree as the reference (test/server_client_ref.c renames
    // it).  It reads the same SV_* variables.
    const server_client_mod = zmod(b, .{
        .root_source_file = b.path("src/server/client_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "server_c", .module = server_c.createModule() },
            .{ .name = "msg", .module = msg_mod },
        },
    });
    server_client_mod.addCSourceFiles(.{ .files = &.{
        "test/server_client_ref.c", "test/server_client_stubs.c",
        "code/qcommon/q_shared.c",  "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines) |d| server_client_mod.addCMacro(d[0], d[1]);
    if (optimize != .debug) server_client_mod.addCMacro("NDEBUG", "1");
    server_client_mod.linkSystemLibrary("m", .{});
    const server_client_test = b.addTest(.{ .root_module = server_client_mod });
    const server_client_run = b.addRunArtifact(server_client_test);
    for ([_][]const u8{ "SV_FUZZ", "SV_OPS", "SV_FIRST", "SV_VERBOSE" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            server_client_run.setEnvironmentVariable(name, v);
            server_client_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&server_client_run.step);

    // The server's start and end (src/server/init.zig) vs. sv_init.c, which
    // stays in the tree as the reference (test/server_init_ref.c renames it),
    // as in the client's binary and in the dedicated server's.  It reads the
    // same SV_* variables.
    for ([_][]const u8{ "server-init", "server-init-ded" }) |name| {
        const mod = zmod(b, .{
            .root_source_file = b.path("src/server/init_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "server_c", .module = server_c.createModule() },
                .{ .name = "msg", .module = msg_mod },
            },
        });
        mod.addCSourceFiles(.{ .files = &.{
            "test/server_init_ref.c",  "test/server_init_stubs.c",
            "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
        }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
        for (common_defines) |d| mod.addCMacro(d[0], d[1]);
        if (std.mem.eql(u8, name, "server-init-ded")) mod.addCMacro("DEDICATED", "1");
        if (optimize != .debug) mod.addCMacro("NDEBUG", "1");
        mod.linkSystemLibrary("m", .{});
        const t = b.addTest(.{ .name = name, .root_module = mod });
        const run = b.addRunArtifact(t);
        for ([_][]const u8{ "SV_FUZZ", "SV_OPS", "SV_FIRST", "SV_VERBOSE" }) |env| {
            if (b.graph.environ_map.get(env)) |v| {
                run.setEnvironmentVariable(env, v);
                run.has_side_effects = true;
            }
        }
        test_step.dependOn(&run.step);
    }

    // The game's side of the server (src/server/game.zig) vs. sv_game.c, which
    // stays in the tree as the reference (test/server_game_ref.c renames it).
    // It reads the same SV_* variables.
    const server_game_mod = zmod(b, .{
        .root_source_file = b.path("src/server/game_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
    });
    server_game_mod.addCSourceFiles(.{ .files = &.{
        "test/server_game_ref.c",  "test/server_game_stubs.c",
        "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines) |d| server_game_mod.addCMacro(d[0], d[1]);
    if (optimize != .debug) server_game_mod.addCMacro("NDEBUG", "1");
    server_game_mod.linkSystemLibrary("m", .{});
    const server_game_test = b.addTest(.{ .name = "server-game", .root_module = server_game_mod });
    const server_game_run = b.addRunArtifact(server_game_test);
    for ([_][]const u8{ "SV_FUZZ", "SV_OPS", "SV_FIRST", "SV_VERBOSE" }) |env| {
        if (b.graph.environ_map.get(env)) |v| {
            server_game_run.setEnvironmentVariable(env, v);
            server_game_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&server_game_run.step);
    b.step("server-game-test", "Test the game's side of the server against sv_game.c").dependOn(&server_game_run.step);

    // The bots' side of the server (src/server/bot.zig) vs. sv_bot.c, which
    // stays in the tree as the reference (test/server_bot_ref.c renames it).
    // BotImport_Print (sv_varargs.c) is the game's own.  It reads the same SV_*
    // variables.
    const server_bot_mod = zmod(b, .{
        .root_source_file = b.path("src/server/bot_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
    });
    server_bot_mod.addCSourceFiles(.{ .files = &.{
        "test/server_bot_ref.c",   "test/server_bot_stubs.c", "code/server/sv_varargs.c",
        "code/qcommon/q_shared.c", "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines) |d| server_bot_mod.addCMacro(d[0], d[1]);
    if (optimize != .debug) server_bot_mod.addCMacro("NDEBUG", "1");
    server_bot_mod.linkSystemLibrary("m", .{});
    const server_bot_test = b.addTest(.{ .name = "server-bot", .root_module = server_bot_mod });
    const server_bot_run = b.addRunArtifact(server_bot_test);
    for ([_][]const u8{ "SV_FUZZ", "SV_OPS", "SV_FIRST", "SV_VERBOSE" }) |env| {
        if (b.graph.environ_map.get(env)) |v| {
            server_bot_run.setEnvironmentVariable(env, v);
            server_bot_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&server_bot_run.step);

    // The server's main loop and operator commands (src/server/main.zig,
    // ccmds.zig) vs. sv_main.c and sv_ccmds.c, which stay in the tree as the
    // reference (test/server_main_ref.c and server_ccmds_ref.c rename them).
    // The C that formats for the Zig (sv_varargs.c) is the game's own.
    const server_main_mod = zmod(b, .{
        .root_source_file = b.path("src/server/main_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "server_c", .module = server_c.createModule() },
            .{ .name = "msg", .module = msg_mod },
        },
    });
    server_main_mod.addCSourceFiles(.{ .files = &.{
        "test/server_main_ref.c",   "test/server_ccmds_ref.c",
        "test/server_main_stubs.c", "code/server/sv_varargs.c",
        "code/qcommon/q_shared.c",  "code/qcommon/q_math.c",
    }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    for (common_defines) |d| server_main_mod.addCMacro(d[0], d[1]);
    if (optimize != .debug) server_main_mod.addCMacro("NDEBUG", "1");
    server_main_mod.linkSystemLibrary("m", .{});
    const server_main_test = b.addTest(.{ .root_module = server_main_mod });
    const server_main_run = b.addRunArtifact(server_main_test);
    for ([_][]const u8{ "SV_FUZZ", "SV_OPS", "SV_FIRST", "SV_VERBOSE", "SV_OFTEN" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            server_main_run.setEnvironmentVariable(name, v);
            server_main_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&server_main_run.step);

    // The command buffer and the cvars (src/qcommon/cmd.zig, cvar.zig) vs.
    // cmd.c and cvar.c, which stay in the tree as the reference
    // (test/qcommon_cmd_ref.c and qcommon_cvar_ref.c rename them).
    const qcommon_cmd_mod = zmod(b, .{
        .root_source_file = b.path("src/qcommon/cmd_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
    });
    qcommon_cmd_mod.addCSourceFiles(.{ .files = &.{
        "test/qcommon_cmd_ref.c",   "test/qcommon_cvar_ref.c",
        "test/qcommon_cmd_stubs.c", "code/qcommon/q_shared.c",
        "code/qcommon/q_math.c",
    }, .flags = &c_flags });
    for (common_defines) |d| qcommon_cmd_mod.addCMacro(d[0], d[1]);
    if (optimize != .debug) qcommon_cmd_mod.addCMacro("NDEBUG", "1");
    qcommon_cmd_mod.linkSystemLibrary("m", .{});
    const qcommon_cmd_test = b.addTest(.{ .root_module = qcommon_cmd_mod });
    const qcommon_cmd_run = b.addRunArtifact(qcommon_cmd_test);
    for ([_][]const u8{ "QC_FUZZ", "QC_OPS", "QC_FIRST", "QC_VERBOSE" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            qcommon_cmd_run.setEnvironmentVariable(name, v);
            qcommon_cmd_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&qcommon_cmd_run.step);

    // The network channel (src/qcommon/net_chan.zig) vs. net_chan.c, which
    // stays in the tree as the reference (test/qcommon_net_chan_ref.c renames
    // it).  NC_FUZZ, NC_OPS, NC_FIRST and NC_VERBOSE are read by the test.
    const qcommon_nc_mod = zmod(b, .{
        .root_source_file = b.path("src/qcommon/net_chan_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "server_c", .module = server_c.createModule() },
            .{ .name = "msg", .module = msg_mod },
        },
    });
    qcommon_nc_mod.addCSourceFiles(.{ .files = &.{
        "test/qcommon_net_chan_ref.c", "test/qcommon_net_chan_stubs.c",
        "code/qcommon/net_varargs.c",  "code/qcommon/q_shared.c",
        "code/qcommon/q_math.c",
    }, .flags = &c_flags });
    for (common_defines) |d| qcommon_nc_mod.addCMacro(d[0], d[1]);
    if (optimize != .debug) qcommon_nc_mod.addCMacro("NDEBUG", "1");
    qcommon_nc_mod.linkSystemLibrary("m", .{});
    const qcommon_nc_test = b.addTest(.{ .root_module = qcommon_nc_mod });
    const qcommon_nc_run = b.addRunArtifact(qcommon_nc_test);
    for ([_][]const u8{ "NC_FUZZ", "NC_OPS", "NC_FIRST", "NC_VERBOSE" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            qcommon_nc_run.setEnvironmentVariable(name, v);
            qcommon_nc_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&qcommon_nc_run.step);

    // The math and text everything shares (src/qcommon/q_math.zig,
    // q_shared.zig) vs. q_math.c and q_shared.c, which stay in the tree as
    // the reference, and for the tests of the rest.  QM_* and QT_* (FUZZ, OPS,
    // FIRST, VERBOSE) are read by the tests.
    for ([_][]const u8{ "q_math", "q_shared" }, [_][]const u8{ "QM", "QT" }) |name, prefix| {
        const mod = zmod(b, .{
            .root_source_file = b.path(b.fmt("src/qcommon/{s}_test.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        // bit for bit, so neither side may fuse a multiply and an add
        mod.addCSourceFiles(.{ .files = &.{
            b.fmt("test/qcommon_{s}_ref.c", .{name}), b.fmt("test/qcommon_{s}_stubs.c", .{name}),
        }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
        if (std.mem.eql(u8, name, "q_shared")) mod.addCSourceFiles(.{ .files = &.{"code/qcommon/q_varargs.c"}, .flags = &c_flags });
        for (common_defines) |d| mod.addCMacro(d[0], d[1]);
        mod.addCMacro("NDEBUG", "1");
        mod.linkSystemLibrary("m", .{});
        const t = b.addTest(.{ .name = name, .root_module = mod });
        const run = b.addRunArtifact(t);
        for ([_][]const u8{ "FUZZ", "OPS", "FIRST", "VERBOSE" }) |what| {
            const env = b.fmt("{s}_{s}", .{ prefix, what });
            if (b.graph.environ_map.get(env)) |v| {
                run.setEnvironmentVariable(env, v);
                run.has_side_effects = true;
            }
        }
        test_step.dependOn(&run.step);
    }

    // What client and server stand on (src/qcommon/common.zig, memory.zig,
    // complete.zig) vs. common.c, which stays in the tree as the reference
    // (test/qcommon_common_ref.c renames it), as either binary has it.  CQ_*
    // (FUZZ, OPS, FIRST, VERBOSE) are read by the test.
    for ([_][]const u8{ "common-client", "common-ded" }) |name| {
        const mod = zmod(b, .{
            .root_source_file = b.path("src/qcommon/common_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
        });
        // (one date, whenever each file was compiled)
        mod.addCSourceFiles(.{ .files = &.{
            "test/qcommon_common_ref.c", "test/qcommon_common_stubs.c", "code/qcommon/com_varargs.c",
        }, .flags = &(c_flags ++ [_][]const u8{ "-ffp-contract=off", "-Wno-builtin-macro-redefined", "-D__DATE__=\"today\"" }) });
        // (its errors go to the side that is running)
        mod.addCSourceFiles(.{ .files = &.{"code/qcommon/q_shared.c"}, .flags = &(c_flags ++ [_][]const u8{ "-DCom_Error=sh_Com_Error", "-DCom_Printf=sh_Com_Printf" }) });
        mod.addCSourceFiles(.{ .files = &.{"code/qcommon/q_math.c"}, .flags = &c_flags });
        for (common_defines) |d| mod.addCMacro(d[0], d[1]);
        if (std.mem.eql(u8, name, "common-ded")) mod.addCMacro("DEDICATED", "1");
        if (os == .windows) mod.addCMacro("__USE_MINGW_SETJMP_NON_SEH", "1");
        if (optimize != .debug) mod.addCMacro("NDEBUG", "1");
        mod.linkSystemLibrary("m", .{});
        const t = b.addTest(.{ .name = name, .root_module = mod });
        const run = b.addRunArtifact(t);
        for ([_][]const u8{ "CQ_FUZZ", "CQ_OPS", "CQ_FIRST", "CQ_VERBOSE" }) |env| {
            if (b.graph.environ_map.get(env)) |v| {
                run.setEnvironmentVariable(env, v);
                run.has_side_effects = true;
            }
        }
        test_step.dependOn(&run.step);
    }

    // The file system (src/qcommon/files.zig) vs. files.c, which stays in the
    // tree as the reference (test/qcommon_files_ref.c renames it), on real
    // files.  FQ_* (FUZZ, OPS, FIRST, VERBOSE) are read by the test.
    if (os != .windows) {
        const mod = zmod(b, .{
            .root_source_file = b.path("src/qcommon/files_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "server_c", .module = server_c.createModule() },
                .{ .name = "pk3", .module = zmod(b, .{
                    .root_source_file = b.path("src/fs/pk3.zig"),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                    .imports = &.{.{ .name = "inflate", .module = inflate_mod }},
                }) },
            },
        });
        mod.addCSourceFiles(.{ .files = &.{
            "test/qcommon_files_ref.c", "test/qcommon_files_stubs.c", "code/qcommon/fs_varargs.c",
            "code/qcommon/q_shared.c",  "code/qcommon/q_math.c",      "code/qcommon/md4.c",
        }, .flags = &c_flags });
        for (common_defines) |d| mod.addCMacro(d[0], d[1]);
        if (optimize != .debug) mod.addCMacro("NDEBUG", "1");
        mod.linkSystemLibrary("m", .{});
        const t = b.addTest(.{ .name = "files-test", .root_module = mod });
        const run = b.addRunArtifact(t);
        for ([_][]const u8{ "FQ_FUZZ", "FQ_OPS", "FQ_FIRST", "FQ_VERBOSE" }) |env| {
            if (b.graph.environ_map.get(env)) |v| {
                run.setEnvironmentVariable(env, v);
                run.has_side_effects = true;
            }
        }
        test_step.dependOn(&run.step);
    }

    // What the engine asks of Linux and macOS (src/sys/unix.zig) vs.
    // unix_shared.c and linux_signals.c, which stay in the tree as the reference
    // (test/sys_unix_ref.c renames them), on real directories.  SU_* (FUZZ, OPS,
    // FIRST, VERBOSE) are read by the test.
    if (os == .linux) {
        const mod = zmod(b, .{
            .root_source_file = b.path("src/sys/unix_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
        });
        mod.addCSourceFiles(.{ .files = &.{
            "test/sys_unix_ref.c", "test/sys_unix_stubs.c", "code/qcommon/q_shared.c",
        }, .flags = &c_flags });
        for (common_defines) |d| mod.addCMacro(d[0], d[1]);
        if (optimize != .debug) mod.addCMacro("NDEBUG", "1");
        mod.linkSystemLibrary("m", .{});
        const t = b.addTest(.{ .name = "sys-unix", .root_module = mod });
        const run = b.addRunArtifact(t);
        for ([_][]const u8{ "SU_FUZZ", "SU_OPS", "SU_FIRST", "SU_VERBOSE" }) |env| {
            if (b.graph.environ_map.get(env)) |v| {
                run.setEnvironmentVariable(env, v);
                run.has_side_effects = true;
            }
        }
        test_step.dependOn(&run.step);
    }

    // The engine's process (src/sys/unix_main.zig, terminal.zig, events.zig) vs.
    // unix_main.c, which stays in the tree as the reference (test/sys_main_ref.c
    // renames it), as either binary has it, on real terminals and pipes.  UM_*
    // (FUZZ, OPS, FIRST, VERBOSE) are read by the test.
    if (os == .linux) {
        const dlls = b.addOptions();
        for ([_][2][]const u8{ .{ "whole", "-DWHOLE" }, .{ "nomain", "-DNO_MAIN" }, .{ "noentry", "-DNO_ENTRY" } }) |d| {
            const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
            mod.addCSourceFiles(.{ .files = &.{"test/sys_dll.c"}, .flags = &.{d[1]} });
            const lib = b.addLibrary(.{ .name = b.fmt("sys-{s}", .{d[0]}), .linkage = .dynamic, .root_module = mod });
            dlls.addOptionPath(d[0], lib.getEmittedBin());
        }
        for ([_][]const u8{ "sys-main-client", "sys-main-ded" }) |name| {
            const mod = zmod(b, .{
                .root_source_file = b.path("src/sys/unix_main_test.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "server_c", .module = server_c.createModule() },
                    .{ .name = "dlls", .module = dlls.createModule() },
                },
            });
            // (one date, whenever each file was compiled)
            mod.addCSourceFiles(.{ .files = &.{
                "test/sys_main_ref.c", "test/sys_main_stubs.c", "code/qcommon/q_shared.c",
            }, .flags = &(c_flags ++ [_][]const u8{ "-Wno-builtin-macro-redefined", "-D__DATE__=\"today\"", "-D__TIME__=\"now\"" }) });
            for (common_defines) |d| mod.addCMacro(d[0], d[1]);
            if (std.mem.eql(u8, name, "sys-main-ded")) mod.addCMacro("DEDICATED", "1");
            if (optimize != .debug) mod.addCMacro("NDEBUG", "1");
            mod.linkSystemLibrary("m", .{});
            const t = b.addTest(.{ .name = name, .root_module = mod });
            const run = b.addRunArtifact(t);
            for ([_][]const u8{ "UM_FUZZ", "UM_OPS", "UM_FIRST", "UM_VERBOSE" }) |env| {
                if (b.graph.environ_map.get(env)) |v| {
                    run.setEnvironmentVariable(env, v);
                    run.has_side_effects = true;
                }
            }
            test_step.dependOn(&run.step);
        }
    }

    // The same on Windows (src/sys/windows*.zig) vs. win_sys.c
    // (test/sys_win_ref.c renames it), also alone, as the other tests take long
    // under Wine: zig build sys-windows -Dtarget=x86_64-windows-gnu -fwine.
    // SW_* (FUZZ, OPS, FIRST, VERBOSE) are read by the test (a change of them is
    // only seen with --cache-poison=poisoned).  "failed to respond" after a
    // minute: the tests started Wine, whose own processes have their pipes open
    // for as long as another program runs in it.
    if (os == .windows) {
        const step = b.step("sys-windows", "Test the Windows system layer");
        const dlls = b.addOptions();
        for ([_][2][]const u8{ .{ "whole", "-DWHOLE" }, .{ "nomain", "-DNO_MAIN" }, .{ "noentry", "-DNO_ENTRY" } }) |d| {
            const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
            mod.addCSourceFiles(.{ .files = &.{"test/sys_dll.c"}, .flags = &.{d[1]} });
            const lib = b.addLibrary(.{ .name = b.fmt("sys-{s}", .{d[0]}), .linkage = .dynamic, .root_module = mod });
            dlls.addOptionPath(d[0], lib.getEmittedBin());
        }
        for ([_][]const u8{ "sys-win-client", "sys-win-ded" }) |name| {
            const mod = zmod(b, .{
                .root_source_file = b.path("src/sys/windows_test.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "server_c", .module = server_c.createModule() },
                    .{ .name = "dlls", .module = dlls.createModule() },
                },
            });
            mod.addCSourceFiles(.{ .files = &.{
                "test/sys_win_ref.c", "test/sys_win_stubs.c", "code/qcommon/q_shared.c",
            }, .flags = &c_flags });
            for (common_defines) |d| mod.addCMacro(d[0], d[1]);
            if (std.mem.eql(u8, name, "sys-win-ded")) mod.addCMacro("DEDICATED", "1");
            mod.addCMacro("__USE_MINGW_SETJMP_NON_SEH", "1");
            if (optimize != .debug) mod.addCMacro("NDEBUG", "1");
            for ([_][]const u8{ "winmm", "advapi32", "user32", "shell32" }) |lib| mod.linkSystemLibrary(lib, .{});
            const t = b.addTest(.{ .name = name, .root_module = mod });
            const run = b.addRunArtifact(t);
            for ([_][]const u8{ "SW_FUZZ", "SW_OPS", "SW_FIRST", "SW_VERBOSE" }) |env| {
                if (b.graph.environ_map.get(env)) |v| {
                    run.setEnvironmentVariable(env, v);
                    run.has_side_effects = true;
                }
            }
            step.dependOn(&run.step);
            test_step.dependOn(&run.step);
        }
    }

    // The sockets (src/qcommon/net_ip.zig) vs. net_ip.c, which stays in the tree
    // as the reference (test/qcommon_net_ip_ref.c renames it), on a network
    // that the test makes up.  NI_* (FUZZ, OPS, FIRST, VERBOSE) are read by it.
    if (os == .linux) {
        const mod = zmod(b, .{
            .root_source_file = b.path("src/qcommon/net_ip_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "server_c", .module = server_c.createModule() }},
        });
        mod.addCSourceFiles(.{ .files = &.{
            "test/qcommon_net_ip_ref.c", "test/qcommon_net_ip_stubs.c",
            "code/qcommon/q_shared.c",   "code/qcommon/q_math.c",
        }, .flags = &c_flags });
        for (common_defines) |d| mod.addCMacro(d[0], d[1]);
        if (optimize != .debug) mod.addCMacro("NDEBUG", "1");
        mod.linkSystemLibrary("m", .{});
        const t = b.addTest(.{ .name = "net-ip-test", .root_module = mod });
        const run = b.addRunArtifact(t);
        for ([_][]const u8{ "NI_FUZZ", "NI_OPS", "NI_FIRST", "NI_VERBOSE" }) |env| {
            if (b.graph.environ_map.get(env)) |v| {
                run.setEnvironmentVariable(env, v);
                run.has_side_effects = true;
            }
        }
        test_step.dependOn(&run.step);
    }

    // ---- dedicated server -------------------------------------------------
    const ded_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    addCommon(b, ded_mod, default_basedir, optimize, platform);
    ded_mod.addCMacro("DEDICATED", "1");
    ded_mod.addCSourceFiles(.{ .files = &null_src, .flags = &c_flags });
    ded_mod.linkLibrary(zig_lib);
    platform.linkLibc(ded_mod);
    const ded = b.addExecutable(.{ .name = b.fmt("Quake3-UrT-Ded.{s}", .{arch_suffix}), .root_module = ded_mod });
    const ded_install = b.addInstallArtifact(ded, .{});
    b.step("ded", "Build the dedicated server").dependOn(&ded_install.step);
    b.getInstallStep().dependOn(&ded_install.step);

    // ---- SDL3 platform layer (client only) --------------------------------
    const platform_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c/platform.h"),
        .target = target,
        .optimize = optimize,
    });
    if (platform.deps) |d| platform_c.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ d, "include" }) });

    // Server message parsing (src/client/parse.zig) vs. cl_parse.c and
    // cl_net_chan.c, which stay in the tree as the reference
    // (test/parse_ref.c renames them).  PARSE_FUZZ=n, PARSE_OPS=n,
    // PARSE_FIRST=k and PARSE_VERBOSE=1|2 are read by the test.
    const parse_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/parse_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "client_c", .module = client_c.createModule() },
            .{ .name = "msg", .module = msg_mod },
        },
    });
    for ([_][]const u8{ "cl_parse.c", "cl_net_chan.c" }) |name| {
        parse_test_mod.addCSourceFile(.{
            .file = b.path("test/parse_ref.c"),
            .flags = &(c_flags ++ [_][]const u8{b.fmt("-DREF_FILE=\"../code/client/{s}\"", .{name})}),
        });
    }
    parse_test_mod.addCSourceFiles(.{ .files = &.{ "test/parse_ref_stubs.c", "code/qcommon/q_shared.c" }, .flags = &c_flags });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) parse_test_mod.addCMacro(d[0], d[1]);
    const parse_test_run = b.addRunArtifact(b.addTest(.{ .root_module = parse_test_mod }));
    for ([_][]const u8{ "PARSE_FUZZ", "PARSE_OPS", "PARSE_FIRST", "PARSE_VERBOSE" }) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            parse_test_run.setEnvironmentVariable(name, v);
            parse_test_run.has_side_effects = true;
        }
    }
    test_step.dependOn(&parse_test_run.step);

    // The cgame's system calls and server time (src/client/cgame.zig) vs.
    // cl_cgame.c, which stays in the tree as the reference
    // (test/cgame_ref.c renames it).  CGAME_FUZZ=n, CGAME_OPS=n,
    // CGAME_FIRST=k and CGAME_VERBOSE=1|2 are read by the test itself (zig
    // 0.17 caches the configuration, so a build.zig env read would go
    // stale), and a passing run is cached: change them alone and nothing
    // reruns.
    const cgame_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/cgame_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    cgame_test_mod.addCSourceFiles(.{ .files = &.{ "test/cgame_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c" }, .flags = &c_flags });
    // (the stubs optimized: comparing the VM's memory a side after every
    // operation was most of the time)
    cgame_test_mod.addCSourceFiles(.{ .files = &.{"test/cgame_ref_stubs.c"}, .flags = &(c_flags ++ [_][]const u8{"-O2"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) cgame_test_mod.addCMacro(d[0], d[1]);
    cgame_test_mod.linkSystemLibrary("m", .{});
    const cgame_test_run = b.addRunArtifact(b.addTest(.{ .root_module = cgame_test_mod }));
    test_step.dependOn(&cgame_test_run.step);

    // The ui's system calls and the server lists (src/client/ui.zig) vs.
    // cl_ui.c, which stays in the tree as the reference (test/ui_ref.c
    // renames it).  UI_FUZZ=n, UI_OPS=n, UI_FIRST=k and UI_VERBOSE=1|2 are
    // read by the test itself, as the cgame's are.
    const ui_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/ui_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    ui_test_mod.addCSourceFiles(.{ .files = &.{ "test/ui_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c" }, .flags = &c_flags });
    ui_test_mod.addCSourceFiles(.{ .files = &.{"test/ui_ref_stubs.c"}, .flags = &(c_flags ++ [_][]const u8{"-O2"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) ui_test_mod.addCMacro(d[0], d[1]);
    ui_test_mod.linkSystemLibrary("m", .{});
    const ui_test_run = b.addRunArtifact(b.addTest(.{ .root_module = ui_test_mod }));
    test_step.dependOn(&ui_test_run.step);

    // Input into commands and the client's packets (src/client/input.zig)
    // vs. cl_input.c, which stays in the tree as the reference
    // (test/input_ref.c renames it).  INPUT_FUZZ=n, INPUT_OPS=n,
    // INPUT_FIRST=k and INPUT_VERBOSE=1|2 are read by the test itself, as
    // the cgame's are.  The reference is built without float contraction,
    // as Zig's is.
    const input_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/input_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "client_c", .module = client_c.createModule() },
            .{ .name = "msg", .module = msg_mod },
        },
    });
    input_test_mod.addCSourceFiles(.{ .files = &.{"test/input_ref.c"}, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    input_test_mod.addCSourceFiles(.{ .files = &.{ "code/qcommon/q_shared.c", "code/qcommon/q_math.c" }, .flags = &c_flags });
    // (the stubs optimized: comparing the client state a side after every
    // operation was most of the time)
    input_test_mod.addCSourceFiles(.{ .files = &.{"test/input_ref_stubs.c"}, .flags = &(c_flags ++ [_][]const u8{"-O2"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) input_test_mod.addCMacro(d[0], d[1]);
    input_test_mod.linkSystemLibrary("m", .{});
    const input_test_run = b.addRunArtifact(b.addTest(.{ .root_module = input_test_mod }));
    test_step.dependOn(&input_test_run.step);

    // Keys, bindings, the edit fields and the console (src/client/keys.zig,
    // src/client/console.zig) vs. cl_keys.c and cl_console.c, which stay in
    // the tree as the reference (test/keys_ref.c renames them).
    // KEYS_FUZZ=n, KEYS_OPS=n, KEYS_FIRST=k and KEYS_VERBOSE=1|2 are read by
    // the test itself.  The reference is built without float contraction,
    // as Zig's is.
    const keys_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/keys_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    keys_test_mod.addCSourceFiles(.{ .files = &.{ "test/keys_ref.c", "test/console_ref.c" }, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    keys_test_mod.addCSourceFiles(.{ .files = &.{ "code/qcommon/q_shared.c", "code/qcommon/q_math.c" }, .flags = &c_flags });
    keys_test_mod.addCSourceFiles(.{ .files = &.{"test/keys_ref_stubs.c"}, .flags = &(c_flags ++ [_][]const u8{"-O2"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) keys_test_mod.addCMacro(d[0], d[1]);
    keys_test_mod.linkSystemLibrary("m", .{});
    const keys_test_run = b.addRunArtifact(b.addTest(.{ .root_module = keys_test_mod }));
    test_step.dependOn(&keys_test_run.step);

    // The hints and graphs over the game's view, and the log of the frame rate
    // (their arithmetic)
    const hints_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/hints.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    const hints_test_run = b.addRunArtifact(b.addTest(.{ .root_module = hints_test_mod }));
    test_step.dependOn(&hints_test_run.step);
    b.step("hints-test", "Test the hints, the graphs and the log of the frame rate").dependOn(&hints_test_run.step);

    // Which enemies the server sends, drawn (its arithmetic)
    const hideview_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/hideview.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = hideview_test_mod })).step);

    // Drawing to the screen and the frame (src/client/scrn.zig) vs.
    // cl_scrn.c, which stays in the tree as the reference (test/scrn_ref.c
    // renames it).  SCRN_FUZZ=n, SCRN_OPS=n, SCRN_FIRST=k and
    // SCRN_VERBOSE=1|2|3 are read by the test itself.
    const scrn_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/scrn_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    scrn_test_mod.addCSourceFiles(.{ .files = &.{"test/scrn_ref.c"}, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    scrn_test_mod.addCSourceFiles(.{ .files = &.{ "code/qcommon/q_shared.c", "code/qcommon/q_math.c" }, .flags = &c_flags });
    scrn_test_mod.addCSourceFiles(.{ .files = &.{"test/scrn_ref_stubs.c"}, .flags = &(c_flags ++ [_][]const u8{"-O2"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) scrn_test_mod.addCMacro(d[0], d[1]);
    scrn_test_mod.linkSystemLibrary("m", .{});
    const scrn_test_run = b.addRunArtifact(b.addTest(.{ .root_module = scrn_test_mod }));
    test_step.dependOn(&scrn_test_run.step);

    // Recording video (src/client/avi.zig) vs. cl_avi.c, which stays in the
    // tree as the reference (test/avi_ref.c renames it).  AVI_FUZZ=n,
    // AVI_OPS=n, AVI_FIRST=k and AVI_VERBOSE=1|2|3 are read by the test
    // itself.
    const avi_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/avi_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    avi_test_mod.addCSourceFiles(.{ .files = &.{"test/avi_ref.c"}, .flags = &(c_flags ++ [_][]const u8{"-ffp-contract=off"}) });
    avi_test_mod.addCSourceFiles(.{ .files = &.{ "code/qcommon/q_shared.c", "code/qcommon/q_math.c" }, .flags = &c_flags });
    avi_test_mod.addCSourceFiles(.{ .files = &.{"test/avi_ref_stubs.c"}, .flags = &(c_flags ++ [_][]const u8{"-O2"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) avi_test_mod.addCMacro(d[0], d[1]);
    avi_test_mod.linkSystemLibrary("m", .{});
    const avi_test_run = b.addRunArtifact(b.addTest(.{ .root_module = avi_test_mod }));
    b.step("avi-test", "Recording video: Zig against the C").dependOn(&avi_test_run.step);
    test_step.dependOn(&avi_test_run.step);

    // The server browser (src/client/servers.zig) vs. cl_servers.c, which
    // stays in the tree as the reference (test/servers_ref.c renames it).
    // SRV_FUZZ=n, SRV_OPS=n, SRV_FIRST=k and SRV_VERBOSE=1|2|3 are read by
    // the test itself.
    const servers_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/servers_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    servers_test_mod.addCSourceFiles(.{ .files = &.{ "test/servers_ref.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c" }, .flags = &c_flags });
    servers_test_mod.addCSourceFiles(.{ .files = &.{"test/servers_ref_stubs.c"}, .flags = &(c_flags ++ [_][]const u8{"-O2"}) });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) servers_test_mod.addCMacro(d[0], d[1]);
    servers_test_mod.linkSystemLibrary("m", .{});
    const servers_test_run = b.addRunArtifact(b.addTest(.{ .root_module = servers_test_mod }));
    test_step.dependOn(&servers_test_run.step);

    // Demos (src/client/demo.zig) vs. cl_demo.c, which stays in the tree as
    // the reference (test/demo_ref.c renames it).  DEMO_FUZZ=n, DEMO_OPS=n,
    // DEMO_FIRST=k and DEMO_VERBOSE=1|2|3 are read by the test itself.
    const demo_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/demo_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    demo_test_mod.addCSourceFiles(.{ .files = &.{ "test/demo_ref.c", "test/demo_ref_stubs.c", "code/qcommon/q_shared.c" }, .flags = &c_flags });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) demo_test_mod.addCMacro(d[0], d[1]);
    const demo_test_run = b.addRunArtifact(b.addTest(.{ .root_module = demo_test_mod }));
    test_step.dependOn(&demo_test_run.step);

    // Connecting (src/client/connect.zig) vs. cl_connect.c, which stays in
    // the tree as the reference (test/connect_ref.c renames it).  CONN_FUZZ=n,
    // CONN_OPS=n, CONN_FIRST=k and CONN_VERBOSE=1|2|3 are read by the test
    // itself.
    const connect_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/connect_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    connect_test_mod.addCSourceFiles(.{ .files = &.{ "test/connect_ref.c", "test/connect_ref_stubs.c", "code/qcommon/q_shared.c" }, .flags = &c_flags });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) connect_test_mod.addCMacro(d[0], d[1]);
    const connect_test_run = b.addRunArtifact(b.addTest(.{ .root_module = connect_test_mod }));
    test_step.dependOn(&connect_test_run.step);

    // The client's start, frame and end (src/client/main.zig) vs. cl_main.c,
    // which stays in the tree as the reference (test/main_ref.c renames it).
    // MAIN_FUZZ=n, MAIN_OPS=n, MAIN_FIRST=k and MAIN_VERBOSE=1|2|3 are read
    // by the test itself.
    const main_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/main_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    main_test_mod.addCSourceFiles(.{ .files = &.{ "test/main_ref.c", "test/main_ref_stubs.c", "code/client/cl_refprintf.c", "code/qcommon/q_shared.c" }, .flags = &c_flags });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) main_test_mod.addCMacro(d[0], d[1]);
    const main_test_run = b.addRunArtifact(b.addTest(.{ .root_module = main_test_mod }));
    test_step.dependOn(&main_test_run.step);

    // Downloading maps (src/client/download.zig, http.zig) from a web server
    // of the test's own; DOWNLOAD_URL=https://... is fetched as well.
    const download_test_mod = zmod(b, .{
        .root_source_file = b.path("src/client/download_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "client_c", .module = client_c.createModule() }},
    });
    download_test_mod.addCSourceFiles(.{ .files = &.{ "test/download_stubs.c", "code/qcommon/q_shared.c", "code/qcommon/q_math.c" }, .flags = &c_flags });
    for (common_defines ++ clientDefines(use_vorbis)) |d| if (d[0].len != 0) download_test_mod.addCMacro(d[0], d[1]);
    download_test_mod.linkSystemLibrary("m", .{});
    const download_test_run = b.addRunArtifact(b.addTest(.{ .root_module = download_test_mod }));
    test_step.dependOn(&download_test_run.step);
    b.step("download-test", "Test downloading maps").dependOn(&download_test_run.step);
    // D3D12: embed the DXIL shaders (src/render/shaders/*.dxil, made by
    // `zig build shaders` with the DirectX Shader Compiler).  -Dd3d12=false
    // leaves them out (SPIR-V and MSL only; Windows then uses Vulkan).
    const have_dxil = b.option(bool, "d3d12", "Embed DXIL shaders for SDL GPU's D3D12 backend (default on)") orelse true;
    const gpu_opts = b.addOptions();
    gpu_opts.addOption(bool, "have_dxil", have_dxil);
    const platform_lib = b.addLibrary(.{
        .name = "urt_platform",
        .root_module = zmod(b, .{
            .root_source_file = b.path("src/client.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "c", .module = platform_c.createModule() },
                .{ .name = "client_c", .module = client_c.createModule() },
                .{ .name = "renderer_c", .module = renderer_c.createModule() },
                .{ .name = "gpu_options", .module = gpu_opts.createModule() },
                .{ .name = "image", .module = image_mod },
                .{ .name = "bsp", .module = bsp_mod },
                .{ .name = "sound_options", .module = sound_opts.createModule() },
            },
        }),
    });
    if (use_vorbis) platform_lib.root_module.addImport("vorbis", vorbis_c.createModule());

    // the thread that hands frames to the graphics card, by itself
    const helper_test_mod = zmod(b, .{
        .root_source_file = b.path("src/render/helper.zig"),
        .target = target,
        .optimize = if (optimize == .debug) .safe else optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = platform_c.createModule() }},
    });
    platform.addDeps(b, helper_test_mod);
    helper_test_mod.linkSystemLibrary("SDL3", .{ .use_pkg_config = .no });
    const helper_test_run = b.addRunArtifact(b.addTest(.{ .root_module = helper_test_mod }));
    test_step.dependOn(&helper_test_run.step);
    b.step("render-helper-test", "Test the thread that hands frames to the graphics card").dependOn(&helper_test_run.step);

    const client_step = b.step("client", "Build the client");
    // r_fasterResponse's hold on the graphics card's clock
    const card_clock_test = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/platform/card_clock.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) }));
    test_step.dependOn(&card_clock_test.step);
    b.step("card-clock-test", "Test the hold on the graphics card's clock").dependOn(&card_clock_test.step);

    // The library between SDL and Vulkan (src/platform/vulkan_helper.zig), which
    // the client loads from its folder.  Not on macOS, where SDL uses Metal.
    if (platform.os == .linux or platform.os == .windows) {
        const vulkan_helper_mod = b.createModule(.{
            .root_source_file = b.path("src/platform/vulkan_helper.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        const vulkan_helper = b.addLibrary(.{ .name = "urt-vulkan", .root_module = vulkan_helper_mod, .linkage = .dynamic });
        const vulkan_helper_install = b.addInstallArtifact(vulkan_helper, .{ .dest_dir = .{ .override = .bin }, .implib_dir = .disabled, .pdb_dir = .disabled });
        b.getInstallStep().dependOn(&vulkan_helper_install.step);
        client_step.dependOn(&vulkan_helper_install.step);
        const vulkan_helper_test = b.addRunArtifact(b.addTest(.{ .root_module = vulkan_helper_mod }));
        test_step.dependOn(&vulkan_helper_test.step);
        b.step("vulkan-helper-test", "Test the library between SDL and Vulkan").dependOn(&vulkan_helper_test.step);
    }

    // ---- client -----------------------------------------------------------
    const cl_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    addCommon(b, cl_mod, default_basedir, optimize, platform);
    platform.addDeps(b, cl_mod);
    for (clientDefines(use_vorbis)) |d| if (d[0].len != 0) cl_mod.addCMacro(d[0], d[1]);
    cl_mod.addCSourceFiles(.{ .files = &client_src, .flags = &c_flags });
    cl_mod.addCSourceFiles(.{ .files = &unix_client_src, .flags = &c_flags });
    cl_mod.linkSystemLibrary("SDL3", .{ .use_pkg_config = .no });
    if (use_vorbis) for ([_][]const u8{ "vorbisfile", "vorbis", "ogg" }) |lib|
        cl_mod.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
    cl_mod.linkLibrary(zig_lib);
    cl_mod.linkLibrary(platform_lib);
    platform.linkLibc(cl_mod);
    const cl = b.addExecutable(.{ .name = b.fmt("Quake3-UrT.{s}", .{arch_suffix}), .root_module = cl_mod });
    const cl_install = b.addInstallArtifact(cl, .{});
    client_step.dependOn(&cl_install.step);
    b.getInstallStep().dependOn(&cl_install.step);
}

const Platform = struct {
    os: std.Target.Os.Tag,
    arch: std.Target.Cpu.Arch,
    deps: ?[]const u8,
    qvm_jit: bool,

    /// Search paths for the client's third-party libraries.
    fn addDeps(p: Platform, b: *std.Build, m: *std.Build.Module) void {
        const d = p.deps orelse return;
        m.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ d, "include" }) });
        m.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ d, "lib" }) });
        m.addRPath(.{ .cwd_relative = b.pathJoin(&.{ d, "lib" }) });
    }

    /// libdl/libm are separate on Linux and part of libSystem on macOS;
    /// Windows needs Winsock, timers, crypto, user and shell APIs.
    fn linkLibc(p: Platform, m: *std.Build.Module) void {
        switch (p.os) {
            .linux => {
                m.linkSystemLibrary("dl", .{});
                m.linkSystemLibrary("m", .{});
            },
            .windows => for ([_][]const u8{ "ws2_32", "winmm", "advapi32", "user32", "shell32", "crypt32" }) |lib|
                m.linkSystemLibrary(lib, .{ .use_pkg_config = .no }),
            else => {},
        }
    }
};

fn addCommon(b: *std.Build, m: *std.Build.Module, basedir: ?[]const u8, optimize: std.builtin.OptimizeMode, p: Platform) void {
    for (common_defines) |d| m.addCMacro(d[0], d[1]);
    // Com_Error longjmps out of QVM system calls, through JIT frames that
    // have no Windows unwind info: use the plain register-restoring longjmp.
    if (p.os == .windows) m.addCMacro("__USE_MINGW_SETJMP_NON_SEH", "1");
    if (basedir) |d| m.addCMacro("DEFAULT_BASEDIR", b.fmt("\"{s}\"", .{d}));
    if (optimize != .debug) m.addCMacro("NDEBUG", "1");
    m.addCSourceFiles(.{ .files = &server_src, .flags = &c_flags });
    m.addCSourceFiles(.{ .files = &qcommon_src, .flags = &c_flags });
    m.addCSourceFiles(.{ .files = &botlib_src, .flags = &(c_flags ++ [_][]const u8{"-DBOTLIB"}) });
    m.addCSourceFiles(.{ .files = &sys_src, .flags = &c_flags });
}
