//! The client's start, frame and end, in Zig (port of the rest of
//! code/client/cl_main.c).  CL_Init registers the client's cvars and
//! commands and starts the renderer; CL_StartHunkUsers starts what lives on
//! the hunk (renderer, sound, menus), again after each level; CL_Frame runs
//! everything once a frame; vid_restart, snd_restart, setenv, model, video
//! and stopvideo.  The client's state (cl, clc, cls), the renderer's calls
//! (re) and the cgame (cgvm) are kept here.
//!
//! The same as the C, which src/client/main_test.zig compares against
//! (code/client/cl_main.c with these bugs fixed the same way):
//!  - setenv handed the system a buffer on its stack to keep: the variable
//!    turned to whatever came there next, and all but the last one set were
//!    the same buffer; a value too long for it wrote past its end.  It
//!    copies now (Sys_SetEnv), without the space it put after the value.
//!    An empty value removes the variable.
//!  - With `dedicated 1` in the middle of a game, CL_Shutdown left the
//!    cgame loaded: the console went on handing it commands, with the
//!    renderer it calls gone.  It ends with the menus now, both before the
//!    renderer.
//!  - After `dedicated 0` the first frame asked menus for the main menu
//!    that nothing had loaded, an error that ended the game.  Com_Frame
//!    (common.zig) starts them now, and no frame asks menus that aren't there.
//!  - An error in the middle of vid_restart, as when too many commands wait
//!    for the server, called the renderer that had just been shut down to
//!    get back to the menu: a crash.  CL_StartHunkUsers sets it up again.
//!  - CL_Shutdown left reconnect, recorddemo, clientinfo, fs_openedList and
//!    fs_referencedList in place, for CL_Init to complain about.
//!  - Recording video with timescale 0, a frame was infinitely long, and so
//!    was every one after it.  Time goes on as without recording.
//!  - Milliseconds scaled past an int's range were left to the processor.
//!
//! cl_trn and cl_motd's uses are gone; cl_motd, cl_motdString and the auth
//! cvars are registered only for the menus and configs that name them.
//! CL_RefPrintf stays in C (code/client/cl_refprintf.c).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");
const milliseconds = @import("syscall.zig").milliseconds;

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_sprintf(dest: [*]u8, size: c_int, fmt: [*:0]const u8, ...) void;
extern fn CL_RefPrintf(level: c_int, fmt: [*c]const u8, ...) void;
extern fn getenv(name: [*c]const u8) ?[*:0]const u8;

const macos = @import("builtin").os.tag == .macos;
const Cvar = [*c]c.cvar_t;

export var cl: c.clientActive_t = std.mem.zeroes(c.clientActive_t);
export var clc: c.clientConnection_t = std.mem.zeroes(c.clientConnection_t);
export var cls: c.clientStatic_t = std.mem.zeroes(c.clientStatic_t);
export var cgvm: ?*c.vm_t = null;
/// the renderer's calls, all null without one
export var re: c.refexport_t = std.mem.zeroes(c.refexport_t);

// CL_InitInput gets these two
export var cl_nodelta: Cvar = null;
export var cl_debugMove: Cvar = null;
export var cl_noprint: Cvar = null;
export var cl_timeout: Cvar = null;
export var cl_timeNudge: Cvar = null;
export var cl_shownet: Cvar = null;
export var cl_showSend: Cvar = null;
export var cl_showTimeDelta: Cvar = null;
export var cl_netstats: Cvar = null;
export var cl_timeSync: Cvar = null;
export var cl_freezeDemo: Cvar = null;
export var rcon_client_password: Cvar = null;
export var cl_activeAction: Cvar = null;
export var cl_timedemo: Cvar = null;
export var cl_autoRecordDemo: Cvar = null;
export var cl_aviFrameRate: Cvar = null;
export var cl_aviMotionJpeg: Cvar = null;
var cl_forceavidemo: Cvar = null;
export var rconAddress: Cvar = null;
export var cl_maxpackets: Cvar = null;
export var cl_packetdup: Cvar = null;
export var cl_sensitivity: Cvar = null;
export var cl_platformSensitivity: Cvar = null;
export var cl_mouseAccel: Cvar = null;
export var cl_freelook: Cvar = null;
export var cl_mouseAccelStyle: Cvar = null;
export var cl_mouseAccelOffset: Cvar = null;
export var cl_showMouseRate: Cvar = null;
export var cl_lastServerAddress: Cvar = null;
export var cl_chatArrow: Cvar = null;
export var cl_autoDownload: Cvar = null;
export var cl_conXOffset: Cvar = null;
export var cl_inGameVideo: Cvar = null;
export var cl_serverStatusResendTime: Cvar = null;
export var m_pitch: Cvar = null;
export var m_yaw: Cvar = null;
export var m_forward: Cvar = null;
export var m_side: Cvar = null;
export var m_filter: Cvar = null;
export var cl_lanForcePackets: Cvar = null;
export var cl_guidServerUniq: Cvar = null;
export var cl_altTab: Cvar = null;
export var cl_masters: [c.CL_MAX_MASTER_SERVERS]Cvar align(16) = @splat(null);

/// The client's cvars, in the order CL_Init gets them.
const cvars = [_]struct { ?*Cvar, [*:0]const u8, [*:0]const u8, c_int }{
    .{ &cl_noprint, "cl_noprint", "0", 0 },
    .{ null, "cl_motd", "1", 0 },
    .{ &cl_timeout, "cl_timeout", "200", 0 },
    .{ &cl_timeNudge, "cl_timeNudge", "0", c.CVAR_TEMP },
    .{ &cl_shownet, "cl_shownet", "0", c.CVAR_TEMP },
    .{ &cl_showSend, "cl_showSend", "0", c.CVAR_TEMP },
    .{ &cl_showTimeDelta, "cl_showTimeDelta", "0", c.CVAR_TEMP },
    .{ &cl_netstats, "cl_netstats", "0", c.CVAR_TEMP },
    .{ &cl_timeSync, "cl_timeSync", "0", c.CVAR_ARCHIVE },
    .{ &cl_freezeDemo, "cl_freezeDemo", "0", c.CVAR_TEMP },
    .{ &rcon_client_password, "rconPassword", "", c.CVAR_TEMP },
    .{ &cl_activeAction, "activeAction", "", c.CVAR_TEMP },
    .{ &cl_timedemo, "timedemo", "0", 0 },
    .{ &cl_autoRecordDemo, "cl_autoRecordDemo", "0", c.CVAR_ARCHIVE },
    .{ &cl_aviFrameRate, "cl_aviFrameRate", "25", c.CVAR_ARCHIVE },
    .{ &cl_aviMotionJpeg, "cl_aviMotionJpeg", "1", c.CVAR_ARCHIVE },
    .{ &cl_forceavidemo, "cl_forceavidemo", "0", 0 },
    .{ &rconAddress, "rconAddress", "", 0 },
    .{ &c.cl_yawspeed, "cl_yawspeed", "140", c.CVAR_ARCHIVE },
    .{ &c.cl_pitchspeed, "cl_pitchspeed", "140", c.CVAR_ARCHIVE },
    .{ &c.cl_anglespeedkey, "cl_anglespeedkey", "1.5", 0 },
    .{ &cl_maxpackets, "cl_maxpackets", "30", c.CVAR_ARCHIVE },
    .{ &cl_packetdup, "cl_packetdup", "1", c.CVAR_ARCHIVE },
    .{ &c.cl_run, "cl_run", "1", c.CVAR_ARCHIVE },
    .{ &cl_sensitivity, "sensitivity", "5", c.CVAR_ARCHIVE },
    .{ &cl_platformSensitivity, "cl_platformSensitivity", "1.0", c.CVAR_ROM },
    .{ &cl_mouseAccel, "cl_mouseAccel", "0", c.CVAR_ARCHIVE },
    .{ &cl_freelook, "cl_freelook", "1", c.CVAR_ARCHIVE },
    .{ &cl_mouseAccelStyle, "cl_mouseAccelStyle", "0", c.CVAR_ARCHIVE },
    .{ &cl_mouseAccelOffset, "cl_mouseAccelOffset", "5", c.CVAR_ARCHIVE },
    .{ &cl_showMouseRate, "cl_showmouserate", "0", 0 },
    .{ &cl_masters[0], "cl_master1", c.MASTER_SERVER_NAME, c.CVAR_ARCHIVE },
    .{ &cl_masters[1], "cl_master2", c.MASTER2_SERVER_NAME, c.CVAR_ARCHIVE },
    .{ &cl_masters[2], "cl_master3", c.MASTER3_SERVER_NAME, c.CVAR_ARCHIVE },
    .{ &cl_lastServerAddress, "cl_lastServerAddress", "", c.CVAR_ROM | c.CVAR_ARCHIVE },
    .{ &cl_chatArrow, "cl_chatArrow", "0", c.CVAR_ARCHIVE },
    .{ &cl_autoDownload, "cl_autoDownload", "1", c.CVAR_ARCHIVE },
    .{ &cl_conXOffset, "cl_conXOffset", "0", 0 },
    .{ &cl_inGameVideo, "r_inGameVideo", if (macos) "0" else "1", c.CVAR_ARCHIVE },
    .{ &cl_serverStatusResendTime, "cl_serverStatusResendTime", "750", 0 },
    .{ null, "cg_autoswitch", "1", c.CVAR_ARCHIVE },
    .{ &m_pitch, "m_pitch", "0.022", c.CVAR_ARCHIVE },
    .{ &m_yaw, "m_yaw", "0.022", c.CVAR_ARCHIVE },
    .{ &m_forward, "m_forward", "0.25", c.CVAR_ARCHIVE },
    .{ &m_side, "m_side", "0.25", c.CVAR_ARCHIVE },
    .{ &m_filter, "m_filter", if (macos) "1" else "0", c.CVAR_ARCHIVE },
    .{ null, "cl_motdString", "", c.CVAR_ROM },
    .{ null, "cl_maxPing", "800", c.CVAR_ARCHIVE },
    .{ &cl_lanForcePackets, "cl_lanForcePackets", "1", c.CVAR_ARCHIVE },
    .{ &cl_guidServerUniq, "cl_guidServerUniq", "1", c.CVAR_ARCHIVE },
    .{ &cl_altTab, "cl_altTab", "1", c.CVAR_ARCHIVE },
    .{ null, "cl_auth_engine", "1", c.CVAR_TEMP | c.CVAR_ROM },
    .{ null, "cl_auth", "0", c.CVAR_TEMP | c.CVAR_ROM },
    .{ null, "authc", "0", c.CVAR_TEMP | c.CVAR_USERINFO },
    .{ null, "authl", "", c.CVAR_TEMP | c.CVAR_USERINFO },
    .{ null, "name", "UnnamedPlayer", c.CVAR_USERINFO | c.CVAR_ARCHIVE },
    .{ null, "rate", "16000", c.CVAR_USERINFO | c.CVAR_ARCHIVE },
    .{ null, "snaps", "20", c.CVAR_USERINFO | c.CVAR_ARCHIVE },
    .{ null, "color1", "4", c.CVAR_USERINFO | c.CVAR_ARCHIVE },
    .{ null, "color2", "5", c.CVAR_USERINFO | c.CVAR_ARCHIVE },
    .{ null, "handicap", "100", c.CVAR_USERINFO | c.CVAR_ARCHIVE },
    .{ null, "sex", "male", c.CVAR_USERINFO | c.CVAR_ARCHIVE },
    .{ null, "password", "", c.CVAR_USERINFO },
    .{ null, "cg_viewsize", "100", c.CVAR_ARCHIVE },
};

/// What CL_Init adds and CL_Shutdown removes.
const commands = [_]struct { [*:0]const u8, *const fn () callconv(.c) void }{
    .{ "cmd", c.CL_ForwardToServer_f },
    .{ "configstrings", c.CL_Configstrings_f },
    .{ "clientinfo", c.CL_Clientinfo_f },
    .{ "snd_restart", CL_Snd_Restart_f },
    .{ "vid_restart", CL_Vid_Restart_f },
    .{ "disconnect", c.CL_Disconnect_f },
    .{ "record", c.CL_Record_f },
    .{ "recorddemo", c.CL_Record_f },
    .{ "demo", c.CL_PlayDemo_f },
    .{ "cinematic", c.CL_PlayCinematic_f },
    .{ "stoprecord", c.CL_StopRecord_f },
    .{ "connect", c.CL_Connect_f },
    .{ "reconnect", c.CL_Reconnect_f },
    .{ "localservers", c.CL_LocalServers_f },
    .{ "globalservers", c.CL_GlobalServers_f },
    .{ "rcon", c.CL_Rcon_f },
    .{ "setenv", CL_Setenv_f },
    .{ "ping", c.CL_Ping_f },
    .{ "serverstatus", c.CL_ServerStatus_f },
    .{ "showip", c.CL_ShowIP_f },
    .{ "fs_openedList", c.CL_OpenedPK3List_f },
    .{ "fs_referencedList", c.CL_ReferencedPK3List_f },
    .{ "model", CL_SetModel_f },
    .{ "video", CL_Video_f },
    .{ "stopvideo", CL_StopVideo_f },
};

fn serverRunning() bool {
    return c.com_sv_running.*.integer != 0;
}

/// CL_CDDialog: by Com_Error when a cd is needed
export fn CL_CDDialog() void {
    cls.cddialog = c.qtrue;
}

/// CL_ShutdownAll: everything that lives on the hunk
export fn CL_ShutdownAll() void {
    c.CL_HTTP_Stop();
    c.S_DisableSounds();
    c.CL_ShutdownCGame();
    c.CL_ShutdownUI();
    if (re.Shutdown) |shutdown| shutdown(c.qfalse); // keeps the window and context

    cls.uiStarted = c.qfalse;
    cls.cgameStarted = c.qfalse;
    cls.rendererStarted = c.qfalse;
    cls.soundRegistered = c.qfalse;
}

/// Clears the client's part of the hunk: all of it without a server.
fn clearHunk() bool {
    if (serverRunning()) {
        c.Hunk_ClearToMark();
        return false;
    }
    c.Hunk_Clear();
    return true;
}

/// CL_FlushMemory: before every way into a game, and by Com_Error
export fn CL_FlushMemory() void {
    CL_ShutdownAll();
    if (clearHunk()) c.CM_ClearMap();
    CL_StartHunkUsers();
}

fn CL_Setenv_f() callconv(.c) void {
    const argc = c.Cmd_Argc();
    if (2 < argc) {
        c.Sys_SetEnv(c.Cmd_Argv(1), c.Cmd_ArgsFrom(2));
    } else if (argc == 2) {
        if (getenv(c.Cmd_Argv(1))) |value| {
            Com_Printf("%s=%s\n", c.Cmd_Argv(1), value);
        } else {
            Com_Printf("%s undefined\n", c.Cmd_Argv(1));
        }
    }
}

/// vid_restart: also reloads the menus and the cgame, as the renderer
/// doesn't know what pictures they use
fn CL_Vid_Restart_f() callconv(.c) void {
    // settings may have changed so stop recording now
    if (c.CL_VideoRecording() != 0) _ = c.CL_CloseAVI();
    if (clc.demorecording != 0) c.CL_StopRecord_f();

    c.S_StopAllSounds(); // don't let them loop during the restart
    c.CL_ShutdownUI();
    c.CL_ShutdownCGame();
    CL_ShutdownRef();
    // no longer pure until new checksums are sent
    c.CL_ResetPureClientAtServer();
    c.FS_ClearPakReferences(c.FS_UI_REF | c.FS_CGAME_REF);
    // if the game directory or checksum has changed
    _ = c.FS_ConditionalRestart(clc.checksumFeed);

    cls.rendererStarted = c.qfalse;
    cls.uiStarted = c.qfalse;
    cls.cgameStarted = c.qfalse;
    cls.soundRegistered = c.qfalse;

    // so the cgame gets a snapshot and draws a frame
    c.Cvar_Set("cl_paused", "0");
    _ = clearHunk();
    initRef();
    CL_StartHunkUsers();

    if (c.CA_CONNECTED < cls.state and cls.state != c.CA_CINEMATIC) {
        cls.cgameStarted = c.qtrue;
        c.CL_InitCGame();
        c.CL_SendPureChecksums();
    }
}

/// snd_restart: the cgame's sound handles go with it, so it restarts too
fn CL_Snd_Restart_f() callconv(.c) void {
    c.S_Shutdown();
    c.S_Init();
    CL_Vid_Restart_f();
}

/// How long the frame being recorded is, for a fixed number a second.
fn aviFrame(msec: c_int) c_int {
    const rate = cl_aviFrameRate.*.value * c.com_timescale.*.value;
    const fps: f32 = if (rate < 1000) rate else 1000;
    const length = 1000 / fps;
    const duration = (if (1 < length) length else 1) + clc.aviVideoFrameRemainder;
    c.CL_TakeVideoFrame();
    if (!(duration < 1000000)) return msec; // timescale 0 makes it infinite
    const whole: c_int = @trunc(duration);
    clc.aviVideoFrameRemainder = duration - cast(f32, whole);
    return whole;
}

/// CL_Frame: everything the client does each frame
extern fn Plat_Playing(playing: c_int) void;
export fn CL_Frame(frame_msec: c_int) void {
    var msec = frame_msec;
    if (c.com_cl_running.*.integer == 0) return;

    if (c.CL_HTTP_Active() != 0) {
        c.CL_HTTP_PerformDownload();
        // no whole frame while we left the server to download: the menus
        // expect cls.state to be CA_CONNECTED
        if (clc.httpDisconnected != 0) {
            cls.realFrametime = msec;
            cls.frametime = msec;
            cls.realtime +%= cls.frametime;
            c.SCR_UpdateScreen();
            c.S_Update();
            c.Con_RunConsole();
            cls.framecount +%= 1;
            return;
        }
    }

    c.CL_CheckMasters();

    if (cls.cddialog != 0) {
        cls.cddialog = c.qfalse;
        if (c.uivm != null) _ = c.VM_Call(c.uivm, c.UI_SET_ACTIVE_MENU, c.UIMENU_NEED_CD);
    } else if (cls.state == c.CA_DISCONNECTED and cls.keyCatchers & c.KEYCATCH_UI == 0 and !serverRunning()) {
        // if disconnected, bring up the menu
        c.S_StopAllSounds();
        if (c.uivm != null) _ = c.VM_Call(c.uivm, c.UI_SET_ACTIVE_MENU, c.UIMENU_MAIN);
    }

    if (c.CL_VideoRecording() != 0 and cl_aviFrameRate.*.integer != 0 and msec != 0 and
        (cls.state == c.CA_ACTIVE or cl_forceavidemo.*.integer != 0)) msec = aviFrame(msec);

    if (cl_autoRecordDemo.*.integer != 0) {
        if (cls.state == c.CA_ACTIVE and clc.demorecording == 0 and clc.demoplaying == 0) {
            c.Cbuf_ExecuteText(c.EXEC_NOW, "record");
        } else if (cls.state != c.CA_ACTIVE and clc.demorecording != 0) {
            c.CL_StopRecord_f();
        }
    }

    cls.realFrametime = msec; // before checking pause
    cls.frametime = msec;
    cls.realtime +%= cls.frametime;

    if (c.cl_timegraph.*.integer != 0) c.SCR_DebugGraph(cast(f32, cls.realFrametime) * 0.25, 0);

    c.CL_CheckUserinfo();
    c.CL_CheckTimeout(); // no packet for a long time: drops the connection
    c.CL_SendCmd(); // intentions now
    c.CL_CheckForResend(); // a connection request, if necessary
    c.CL_SetCGameTime(); // what serverTime to draw

    if (cls.state == c.CA_ACTIVE) {
        const spawns = cl.snap.ps.persistant[c.PERS_SPAWN_COUNT];
        if (spawns != cl.spawnCount) {
            cl.spawnCount = spawns;
            cl.spreeCount = 0;
        }
    }

    c.SCR_UpdateScreen();
    c.S_Update();
    c.SCR_RunCinematic(); // local effects for the next frame
    c.Con_RunConsole();
    cls.framecount +%= 1;
    if (!@import("builtin").is_test) Plat_Playing(@intFromBool(cls.state == c.CA_ACTIVE and clc.demoplaying == 0 and c.cl_paused.*.integer == 0));
    if (!@import("builtin").is_test) @import("fpslog.zig").frame();
    if (!@import("builtin").is_test) @import("graph.zig").frame();
}

/// CL_ShutdownRef
export fn CL_ShutdownRef() void {
    const shutdown = re.Shutdown orelse return;
    shutdown(c.qtrue);
    re = std.mem.zeroes(c.refexport_t);
}

/// Sets up the renderer (R_Init), and loads the character sets.
fn initRenderer() void {
    re.BeginRegistration.?(&cls.glconfig);
    cls.charSetShader = re.RegisterShader.?("gfx/2d/bigchars");
    cls.whiteShader = re.RegisterShader.?("white");
    cls.consoleShader = re.RegisterShader.?("console");
    c.g_console_field_width = @divTrunc(cls.glconfig.vidWidth, c.SMALLCHAR_WIDTH) - 2;
    c.g_consoleField.widthInChars = c.g_console_field_width;
}

/// CL_StartHunkUsers: what has to start again after the server cleared the
/// hunk, and only from here
export fn CL_StartHunkUsers() void {
    if (c.com_cl_running == null or c.com_cl_running.*.integer == 0) return;

    if (cls.rendererStarted == 0) {
        cls.rendererStarted = c.qtrue;
        if (re.BeginRegistration == null) initRef(); // after an error in the middle of vid_restart
        initRenderer();
    }
    if (cls.soundStarted == 0) {
        cls.soundStarted = c.qtrue;
        c.S_Init();
    }
    if (cls.soundRegistered == 0) {
        cls.soundRegistered = c.qtrue;
        c.S_BeginRegistration();
    }
    if (cls.uiStarted == 0) {
        cls.uiStarted = c.qtrue;
        c.CL_InitUI();
    }
}

fn refMalloc(size: c_int) callconv(.c) ?*anyopaque {
    return c.Z_TagMalloc(size, c.TAG_RENDERER);
}

/// CL_ScaledMilliseconds
export fn CL_ScaledMilliseconds() c_int {
    return std.math.lossyCast(c_int, cast(f32, milliseconds()) * c.com_timescale.*.value);
}

/// CL_InitRef: the renderer's calls, for ours
fn initRef() void {
    Com_Printf("----- Initializing Renderer ----\n");

    var ri: c.refimport_t = .{
        .Cmd_AddCommand = c.Cmd_AddCommand,
        .Cmd_RemoveCommand = c.Cmd_RemoveCommand,
        .Cmd_Argc = c.Cmd_Argc,
        .Cmd_Argv = c.Cmd_Argv,
        .Cmd_ExecuteText = c.Cbuf_ExecuteText,
        .Printf = @ptrCast(&CL_RefPrintf),
        .Error = @ptrCast(&Com_Error),
        .Milliseconds = CL_ScaledMilliseconds,
        .Malloc = refMalloc,
        .Free = c.Z_Free,
        .Hunk_Alloc = c.Hunk_Alloc,
        .Hunk_AllocateTempMemory = c.Hunk_AllocateTempMemory,
        .Hunk_FreeTempMemory = c.Hunk_FreeTempMemory,
        .CM_DrawDebugSurface = c.CM_DrawDebugSurface,
        .FS_ReadFile = c.FS_ReadFile,
        .FS_FreeFile = c.FS_FreeFile,
        .FS_WriteFile = c.FS_WriteFile,
        .FS_FreeFileList = c.FS_FreeFileList,
        .FS_ListFiles = c.FS_ListFiles,
        .FS_FileIsInPAK = c.FS_FileIsInPAK,
        .FS_FileExists = c.FS_FileExists,
        .Cvar_Get = c.Cvar_Get,
        .Cvar_Set = c.Cvar_Set,
        .CIN_UploadCinematic = c.CIN_UploadCinematic,
        .CIN_PlayCinematic = c.CIN_PlayCinematic,
        .CIN_RunCinematic = c.CIN_RunCinematic,
        .CL_WriteAVIVideoFrame = c.CL_WriteAVIVideoFrame,
        .FS_ReadHidden = c.FS_ReadHidden,
    };
    const ret = c.GetRefAPI(c.REF_API_VERSION, &ri);
    Com_Printf("-------------------------------\n");
    if (ret == null) Com_Error(c.ERR_FATAL, "Couldn't initialize refresh");
    re = ret.*;

    // so the cgame gets a snapshot and draws a frame
    c.Cvar_Set("cl_paused", "0");
}

fn CL_SetModel_f() callconv(.c) void {
    const arg = c.Cmd_Argv(1);
    if (arg[0] != 0) {
        c.Cvar_Set("model", arg);
        c.Cvar_Set("headmodel", arg);
    } else {
        var name: [256]u8 = undefined;
        c.Cvar_VariableStringBuffer("model", &name, name.len);
        Com_Printf("model is set to %s\n", &name);
    }
}

/// video [name]: records the demo being played to videos/, under the first
/// free number without a name
fn CL_Video_f() callconv(.c) void {
    if (clc.demoplaying == 0) {
        Com_Printf("The video command can only be used when playing back demos\n");
        return;
    }
    var filename: [c.MAX_OSPATH]u8 = undefined;
    if (c.Cmd_Argc() == 2) {
        Com_sprintf(&filename, filename.len, "videos/%s.avi", c.Cmd_Argv(1));
    } else {
        var i: c_int = 0;
        while (i <= 9999) : (i += 1) {
            Com_sprintf(&filename, filename.len, "videos/video%04d.avi", i);
            if (c.FS_FileExists(&filename) == 0) break;
        } else {
            Com_Printf("%sERROR%s: no free file name to create video\n", "^1", "^7");
            return;
        }
    }
    _ = c.CL_OpenAVIForWriting(&filename);
}

fn CL_StopVideo_f() callconv(.c) void {
    _ = c.CL_CloseAVI();
}

/// Makes the qkey file, 2048 random bytes that cl_guid comes from, unless
/// there's a good one.
fn generateQKey() void {
    var f: c.fileHandle_t = 0;
    const len = c.FS_SV_FOpenFileRead(c.QKEY_FILE, &f);
    c.FS_FCloseFile(f);
    if (len == c.QKEY_SIZE) {
        Com_Printf("QKEY: found\n");
        return;
    }
    if (0 < len) Com_Printf("QKEY: file size != %d, regenerating\n", @as(c_int, c.QKEY_SIZE));
    Com_Printf("QKEY: building random string\n");
    var key: [c.QKEY_SIZE]u8 = undefined;
    c.Com_RandomBytes(&key, key.len);

    f = c.FS_SV_FOpenFileWrite(c.QKEY_FILE);
    if (f == 0) {
        Com_Printf("QKEY: could not open %s for write\n", c.QKEY_FILE);
        return;
    }
    _ = c.FS_Write(&key, key.len, f);
    c.FS_FCloseFile(f);
    Com_Printf("QKEY: generated\n");
}

/// CL_Init
export fn CL_Init() void {
    Com_Printf("----- Client Initialization -----\n");

    c.Con_Init();
    c.CL_ClearState();
    cls.state = c.CA_DISCONNECTED; // no longer CA_UNINITIALIZED
    cls.realtime = 0;
    c.CL_InitInput();

    for (cvars) |v| {
        const cvar = c.Cvar_Get(v[1], v[2], v[3]);
        if (v[0]) |p| p.* = cvar;
    }
    for (commands) |cmd| c.Cmd_AddCommand(cmd[0], cmd[1]);

    initRef();
    c.SCR_Init();
    c.Cbuf_Execute();
    c.Cvar_Set("cl_running", "1");

    generateQKey();
    _ = c.Cvar_Get("cl_guid", "", c.CVAR_USERINFO | c.CVAR_ROM);
    c.CL_UpdateGUID(null, 0);

    Com_Printf("----- Client Initialization Complete -----\n");
}

var shutting_down = false;

/// CL_Shutdown: at the end, on a fatal error and with `dedicated 1`
export fn CL_Shutdown() void {
    if (c.com_cl_running == null or c.com_cl_running.*.integer == 0) return;

    Com_Printf("----- CL_Shutdown -----\n");
    if (shutting_down) {
        Com_Printf("recursive shutdown\n");
        return;
    }
    shutting_down = true;

    c.CL_Disconnect(c.qtrue);
    c.S_Shutdown();
    // the menus and the game while there is a renderer to call
    c.CL_ShutdownUI();
    c.CL_ShutdownCGame();
    CL_ShutdownRef();
    for (commands) |cmd| c.Cmd_RemoveCommand(cmd[0]);
    c.Cvar_Set("cl_running", "0");

    shutting_down = false;
    @memset(std.mem.asBytes(&cls), 0);
    Com_Printf("-----------------------\n");
}

/// for the test
pub fn reset() void {
    shutting_down = false;
}
