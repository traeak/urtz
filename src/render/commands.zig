//! What the front end has for the back end: a list of commands for each frame,
//! and the frame's start and end.  Replaces code/renderer/tr_cmds.c, which
//! stays in the tree as the reference of scene_test.zig (test/r_scene_ref.c).
//!
//! The commands lie one after the other without gaps, so a pointer in one may
//! be unaligned.  The back end, the screenshots (screenshot.zig) and
//! shader.zig's fixCommands step through them by their C sizes.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");
const scene = @import("scene.zig");

const List = c.renderCommandList_t;

/// The platforms never start the render thread; the back end still sets it
pub export var renderThreadActive: c.qboolean = c.qfalse;

// ---- the list --------------------------------------------------------------

/// Room for the end of the list, and for the end of the frame: a frame that
/// is full has to be sent off too, or the list stays full for ever
const end_size = @sizeOf(c_int);
const swap_size = @sizeOf(c.swapBuffersCommand_t);

fn current() *List {
    return &c.backEndData[cast(usize, c.tr.smpFrame)].*.commands;
}

/// The list ends here for now: shader.zig's fixCommands reads it before it is sent
pub fn endList(list: *List) void {
    std.mem.writeInt(c_int, list.cmds[cast(usize, list.used)..][0..end_size], c.RC_END_OF_LIST, .native);
}

fn room(bytes: c_int, reserved: c_int) ?[*]u8 {
    const list = current();
    if (c.MAX_RENDER_COMMANDS < @as(i64, list.used) + bytes + reserved + end_size) {
        if (c.MAX_RENDER_COMMANDS - end_size < bytes) {
            c.ri.Error.?(c.ERR_FATAL, "R_GetCommandBuffer: bad size %i", bytes);
            unreachable; // Error doesn't return
        }
        return null;
    }
    const start = list.cmds[cast(usize, list.used)..];
    list.used += bytes;
    endList(list);
    return start.ptr;
}

/// Space for a command; null if the frame has no more: it is left out then
pub export fn R_GetCommandBuffer(bytes: c_int) ?*anyopaque {
    return room(bytes, swap_size);
}

fn add(comptime T: type, id: c_int) ?*align(1) T {
    const cmd: *align(1) T = @ptrCast(room(@sizeOf(T), if (id == c.RC_SWAP_BUFFERS) 0 else swap_size) orelse return null);
    cmd.commandId = id;
    return cmd;
}

/// Has the back end draw what there is
fn issue(end_of_frame: bool) void {
    const list = current();
    endList(list);
    list.used = 0; // this may be a sync and not the end of the frame
    const threaded = c.glConfig.smpActive != 0;
    if (threaded) {
        if (c.r_showSmp.*.integer != 0) {
            const active = @as(*volatile c.qboolean, &renderThreadActive).* != 0;
            c.ri.Printf.?(c.PRINT_ALL, if (active) "R" else ".");
        }
        c.GLimp_FrontEndSleep();
    }
    // the back end is idle: its counters can be read
    if (end_of_frame) performanceCounters();
    if (c.r_skipBackEnd.*.integer == 0) {
        if (threaded) c.GLimp_WakeRenderer(list) else c.RB_ExecuteRenderCommands(&list.cmds);
    }
    if (!threaded) endList(list);
}

/// When it returns, all so far is drawn and the back end is idle
pub export fn R_SyncRenderThread() void {
    if (c.tr.registered == 0) return;
    issue(false);
    if (c.glConfig.smpActive != 0) c.GLimp_FrontEndSleep();
}

pub export fn R_InitCommandBuffers() void {
    c.glConfig.smpActive = c.qfalse;
    if (c.r_smp.*.integer == 0) return;
    c.ri.Printf.?(c.PRINT_ALL, "Trying SMP acceleration...\n");
    if (c.GLimp_SpawnRenderThread(&c.RB_RenderThread) != 0) {
        c.ri.Printf.?(c.PRINT_ALL, "...succeeded.\n");
        c.glConfig.smpActive = c.qtrue;
    } else {
        c.ri.Printf.?(c.PRINT_ALL, "...failed.\n");
    }
}

pub export fn R_ShutdownCommandBuffers() void {
    if (c.glConfig.smpActive == 0) return;
    c.GLimp_WakeRenderer(null); // ends the thread
    c.glConfig.smpActive = c.qfalse;
}

// ---- r_speeds --------------------------------------------------------------

fn performanceCounters() void {
    const front = &c.tr.pc;
    const back = &c.backEnd.pc;
    const printf = c.ri.Printf.?;
    switch (c.r_speeds.*.integer) {
        1 => printf(c.PRINT_ALL, "%i/%i shaders/surfs %i leafs %i verts %i/%i tris %.2f mtex\n", back.c_shaders, back.c_surfaces, front.c_leafs, back.c_vertexes, @divTrunc(back.c_indexes, 3), @divTrunc(back.c_totalIndexes, 3), @as(f64, cast(f32, c.R_SumOfUsedImages()) / 1000000.0)),
        2 => {
            printf(c.PRINT_ALL, "(patch) %i sin %i sclip  %i sout %i bin %i bclip %i bout\n", front.c_sphere_cull_patch_in, front.c_sphere_cull_patch_clip, front.c_sphere_cull_patch_out, front.c_box_cull_patch_in, front.c_box_cull_patch_clip, front.c_box_cull_patch_out);
            printf(c.PRINT_ALL, "(md3) %i sin %i sclip  %i sout %i bin %i bclip %i bout\n", front.c_sphere_cull_md3_in, front.c_sphere_cull_md3_clip, front.c_sphere_cull_md3_out, front.c_box_cull_md3_in, front.c_box_cull_md3_clip, front.c_box_cull_md3_out);
        },
        3 => printf(c.PRINT_ALL, "viewcluster: %i\n", c.tr.viewCluster),
        4 => if (back.c_dlightVertexes != 0) printf(c.PRINT_ALL, "dlight srf:%i  culled:%i  verts:%i  tris:%i\n", front.c_dlightSurfaces, front.c_dlightSurfacesCulled, back.c_dlightVertexes, @divTrunc(back.c_dlightIndexes, 3)),
        5 => printf(c.PRINT_ALL, "zFar: %.0f\n", @as(f64, c.tr.viewParms.zFar)),
        6 => printf(c.PRINT_ALL, "flare adds:%i tests:%i renders:%i\n", back.c_flareAdds, back.c_flareTests, back.c_flareRenders),
        else => {},
    }
    front.* = std.mem.zeroes(@TypeOf(front.*));
    back.* = std.mem.zeroes(@TypeOf(back.*));
}

// ---- the commands ----------------------------------------------------------

/// The surfaces of a view, with what the back end needs to know of it
pub export fn R_AddDrawSurfCmd(surfs: [*c]c.drawSurf_t, num: c_int) void {
    const cmd = add(c.drawSurfsCommand_t, c.RC_DRAW_SURFS) orelse return;
    cmd.drawSurfs = surfs;
    cmd.numDrawSurfs = num;
    cmd.refdef = c.tr.refdef;
    cmd.viewParms = c.tr.viewParms;
}

/// For the pictures that follow; null is white
pub export fn RE_SetColor(rgba: ?*const [4]f32) void {
    if (c.tr.registered == 0) return;
    const cmd = add(c.setColorCommand_t, c.RC_SET_COLOR) orelse return;
    cmd.color = if (rgba) |color| color.* else @splat(1);
}

pub export fn RE_StretchPic(x: f32, y: f32, w: f32, h: f32, s1: f32, t1: f32, s2: f32, t2: f32, shader: c.qhandle_t) void {
    if (c.tr.registered == 0) return;
    const cmd = add(c.stretchPicCommand_t, c.RC_STRETCH_PIC) orelse return;
    cmd.shader = c.R_GetShaderByHandle(shader);
    cmd.x = x;
    cmd.y = y;
    cmd.w = w;
    cmd.h = h;
    cmd.s1 = s1;
    cmd.t1 = t1;
    cmd.s2 = s2;
    cmd.t2 = t2;
}

/// An arc with smooth edges (arc.zig), in the color last set
pub export fn RE_DrawArc(center: [*c]const f32, toward: [*c]const f32, half: f32, inner: f32, outer: f32, shader: c.qhandle_t) void {
    if (c.tr.registered == 0) return;
    const cmd = add(c.arcCommand_t, c.RC_ARC) orelse return;
    cmd.shader = c.R_GetShaderByHandle(shader);
    cmd.center = center[0..2].*;
    cmd.toward = toward[0..2].*;
    cmd.half = half;
    cmd.inner = inner;
    cmd.outer = outer;
}

/// A glow along the screen's border (glow.zig), in the color last set
pub export fn RE_DrawGlow(toward: [*c]const f32, shader: c.qhandle_t) void {
    if (c.tr.registered == 0) return;
    const cmd = add(c.glowCommand_t, c.RC_GLOW) orelse return;
    cmd.shader = c.R_GetShaderByHandle(shader);
    cmd.toward = toward[0..2].*;
}

/// An arrow by the screen's border (arrow.zig), in the color last set
pub export fn RE_DrawArrow(toward: [*c]const f32, shader: c.qhandle_t) void {
    if (c.tr.registered == 0) return;
    const cmd = add(c.arrowCommand_t, c.RC_ARROW) orelse return;
    cmd.shader = c.R_GetShaderByHandle(shader);
    cmd.toward = toward[0..2].*;
}

pub export fn RE_TakeVideoFrame(width: c_int, height: c_int, capture: [*c]u8, encode: [*c]u8, motion_jpeg: c.qboolean) void {
    if (c.tr.registered == 0) return;
    const cmd = add(c.videoFrameCommand_t, c.RC_VIDEOFRAME) orelse return;
    cmd.width = width;
    cmd.height = height;
    cmd.captureBuffer = capture;
    cmd.encodeBuffer = encode;
    cmd.motionJpeg = motion_jpeg;
}

// ---- a frame ---------------------------------------------------------------

pub export fn RE_BeginFrame(stereo: c.stereoFrame_t) void {
    const tr = &c.tr;
    if (tr.registered == 0) return;
    tr.frameCount +%= 1;
    tr.frameSceneNum = 0;

    if (c.r_textureMode.*.modified != 0) {
        R_SyncRenderThread();
        c.R_TextureMode(c.r_textureMode.*.string);
        c.r_textureMode.*.modified = c.qfalse;
    }
    if (c.r_gamma.*.modified != 0) {
        c.r_gamma.*.modified = c.qfalse;
        R_SyncRenderThread();
        c.R_SetColorMappings();
    }
    _ = add(c.drawBufferCommand_t, c.RC_DRAW_BUFFER) orelse return;
    if (stereo != c.STEREO_CENTER) c.ri.Error.?(c.ERR_FATAL, "RE_BeginFrame: there is no stereo, but stereoFrame was %i", stereo);
}

/// Sends the frame off; the time that the front end and the back end took
pub export fn RE_EndFrame(front_msec: ?*c_int, back_msec: ?*c_int) void {
    if (c.tr.registered == 0) return;
    _ = add(c.swapBuffersCommand_t, c.RC_SWAP_BUFFERS) orelse return;
    issue(true);
    scene.R_ToggleSmpFrame();

    if (front_msec) |to| to.* = c.tr.frontEndMsec;
    c.tr.frontEndMsec = 0;
    if (back_msec) |to| to.* = c.backEnd.pc.msec;
    c.backEnd.pc.msec = 0;
}
