/*
===========================================================================
Copyright (C) 1999-2005 Id Software, Inc.

This file is part of Quake III Arena source code.

Quake III Arena source code is free software; you can redistribute it
and/or modify it under the terms of the GNU General Public License as
published by the Free Software Foundation; either version 2 of the License,
or (at your option) any later version.

Quake III Arena source code is distributed in the hope that it will be
useful, but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with Quake III Arena source code; if not, write to the Free Software
Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA  02110-1301  USA
===========================================================================
*/

// cl_main.c  -- client main loop

#include "client.h"
#include <limits.h>

cvar_t  *cl_nodelta;
cvar_t  *cl_debugMove;

cvar_t  *cl_noprint;
cvar_t  *cl_motd;

cvar_t  *rcon_client_password;
cvar_t  *rconAddress;

cvar_t  *cl_timeout;
cvar_t  *cl_maxpackets;
cvar_t  *cl_packetdup;
cvar_t  *cl_timeNudge;
cvar_t  *cl_showTimeDelta;
cvar_t  *cl_netstats;
cvar_t  *cl_timeSync;
cvar_t  *cl_freezeDemo;

cvar_t  *cl_shownet;
cvar_t  *cl_showSend;
cvar_t  *cl_timedemo;
cvar_t  *cl_autoRecordDemo;
cvar_t  *cl_aviFrameRate;
cvar_t  *cl_aviMotionJpeg;
cvar_t  *cl_forceavidemo;

cvar_t  *cl_freelook;
cvar_t  *cl_sensitivity;
cvar_t  *cl_platformSensitivity;

cvar_t  *cl_mouseAccel;
cvar_t  *cl_showMouseRate;

cvar_t  *m_pitch;
cvar_t  *m_yaw;
cvar_t  *m_forward;
cvar_t  *m_side;
cvar_t  *m_filter;

cvar_t  *cl_activeAction;
cvar_t  *cl_motdString;

cvar_t  *cl_autoDownload;
cvar_t  *cl_conXOffset;
cvar_t  *cl_inGameVideo;

cvar_t  *cl_serverStatusResendTime;
cvar_t  *cl_trn;

cvar_t  *cl_lanForcePackets;
cvar_t  *cl_guidServerUniq;
cvar_t  *cl_altTab;

cvar_t  *cl_mouseAccelOffset;
cvar_t  *cl_mouseAccelStyle;

cvar_t  *cl_lastServerAddress;
cvar_t  *cl_chatArrow;

cvar_t	*cl_masters[CL_MAX_MASTER_SERVERS];

//@Barbatos
#ifdef USE_AUTH
cvar_t  *cl_auth_engine;
cvar_t  *cl_auth;
cvar_t  *authc;
cvar_t  *authl;
#endif

clientActive_t        cl;
clientConnection_t    clc;
clientStatic_t        cls;
vm_t                  *cgvm;

refexport_t    re;

#if defined __USEA3D && defined __A3D_GEOM
void hA3Dg_ExportRenderGeom (refexport_t *incoming_re);
#endif

extern void SV_BotFrame(int time);

/**
 * CL_CDDialog
 *
 * @description Called by Com_Error when a cd is needed
 */
void CL_CDDialog(void) {
    cls.cddialog = qtrue;
}

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//  MAIN CLIENT FUNCTIONS                                                     //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

/**
 * CL_ShutdownAll
 *
 * @description Shutdown all the client modules
 */
void CL_ShutdownAll(void) {

    CL_HTTP_Stop();
    // clear sounds
    S_DisableSounds();
    // shutdown CGame
    CL_ShutdownCGame();
    // shutdown UI
    CL_ShutdownUI();

    // shutdown the renderer
    if (re.Shutdown) {
        // don't destroy window or context
        re.Shutdown(qfalse);
    }

    cls.uiStarted = qfalse;
    cls.cgameStarted = qfalse;
    cls.rendererStarted = qfalse;
    cls.soundRegistered = qfalse;
}

/**
 * CL_FlushMemory
 *
 * @description Called by CL_MapLoading, CL_Connect_f, CL_PlayDemo_f
 *              and CL_ParseGamestate the only ways a client gets
 *              into a game. Also called by Com_Error.
 */
void CL_FlushMemory(void) {

    // shutdown all the client stuff
    CL_ShutdownAll();

    // if not running a server clear the whole hunk
    if (!com_sv_running->integer) {
        // clear the whole hunk
        Hunk_Clear();
        // clear collision map data
        CM_ClearMap();
    } else {
        // clear all the client data on the hunk
        Hunk_ClearToMark();
    }

    CL_StartHunkUsers();
}

//////////////////////////////////////////////////////////////////////////////////////////////////////////////
//                                                                                                          //
//  CONSOLE COMMANDS                                                                                        //
//                                                                                                          //
//////////////////////////////////////////////////////////////////////////////////////////////////////////////

/**
 * CL_Setenv_f
 *
 * @description Mostly for controlling voodoo environment variables
 */
void CL_Setenv_f(void) {

    int argc = Cmd_Argc();

    if (argc > 2) {

        char buffer[1024];
        int i;

        strcpy(buffer, Cmd_Argv(1));
        strcat(buffer, "=");

        for (i = 2; i < argc; i++) {
            strcat(buffer, Cmd_Argv(i));
            strcat(buffer, " ");
        }

        putenv(buffer);

    } else if (argc == 2) {
        char *env = getenv(Cmd_Argv(1));

        if (env) {
            Com_Printf("%s=%s\n", Cmd_Argv(1), env);
        } else {
            Com_Printf("%s undefined\n", Cmd_Argv(1));
        }

    }
}

/**
 * CL_Vid_Restart_f
 *
 * @description Restart the video subsystem we also have to reload
 *              the UI and CGame because the renderer doesn't know
 *              what graphics to reload
 */
void CL_Vid_Restart_f(void) {

    // settings may have changed so stop recording now
    if (CL_VideoRecording()) {
        CL_CloseAVI();
    }

    if (clc.demorecording)
        CL_StopRecord_f();

    // don't let them loop during the restart
    S_StopAllSounds();
    // shutdown the UI
    CL_ShutdownUI();
    // shutdown the CGame
    CL_ShutdownCGame();
    // shutdown the renderer and clear the renderer interface
    CL_ShutdownRef();
    // client is no longer pure untill new checksums are sent
    CL_ResetPureClientAtServer();
    // clear pak references
    FS_ClearPakReferences(FS_UI_REF | FS_CGAME_REF);
    // reinitialize the filesystem if the game directory or checksum has changed
    FS_ConditionalRestart(clc.checksumFeed);

    cls.rendererStarted = qfalse;
    cls.uiStarted = qfalse;
    cls.cgameStarted = qfalse;
    cls.soundRegistered = qfalse;

    // unpause so the cgame definately gets a snapshot and renders a frame
    Cvar_Set("cl_paused", "0");

    // if not running a server clear the whole hunk
    if (!com_sv_running->integer) {
        // clear the whole hunk
        Hunk_Clear();
    } else {
        // clear all the client data on the hunk
        Hunk_ClearToMark();
    }

    // initialize the renderer interface
    CL_InitRef();

    // startup all the client stuff
    CL_StartHunkUsers();

    // start the cgame if connected
    if (cls.state > CA_CONNECTED && cls.state != CA_CINEMATIC) {
        cls.cgameStarted = qtrue;
        CL_InitCGame();
        // send pure checksums
        CL_SendPureChecksums();
    }
}

/**
 * CL_Snd_Restart_f
 *
 * @description Restart the sound subsystem. The cgame and game must
 *               also be forced to restart because handles will be
 *               invalid
 */
void CL_Snd_Restart_f(void) {
    S_Shutdown();
    S_Init();
    CL_Vid_Restart_f();
}

/**
 * CL_Frame
 *
 * @description Run a client frame
 */
void CL_Frame (int msec) {

    // if not running
    if (!com_cl_running->integer) {
        return;
    }

    if (CL_HTTP_Active()) {
        CL_HTTP_PerformDownload();
        // we can't process frames normally when in disconnected
        // download mode since the ui vm expects cls.state to be
        // CA_CONNECTED
        if (clc.httpDisconnected) {
            cls.realFrametime = msec;
            cls.frametime = msec;
            cls.realtime += cls.frametime;
            SCR_UpdateScreen();
            S_Update();
            Con_RunConsole();
            cls.framecount++;
            return;
        }
    }

    CL_CheckMasters();

    if (cls.cddialog) {
        // bring up the cd error dialog if needed
        cls.cddialog = qfalse;
        VM_Call(uivm, UI_SET_ACTIVE_MENU, UIMENU_NEED_CD);
    } else if (cls.state == CA_DISCONNECTED && !(cls.keyCatchers & KEYCATCH_UI)
        && !com_sv_running->integer) {
        // if disconnected, bring up the menu
        S_StopAllSounds();
        VM_Call(uivm, UI_SET_ACTIVE_MENU, UIMENU_MAIN);
    }

    // if recording an avi, lock to a fixed fps
    if (CL_VideoRecording() && cl_aviFrameRate->integer && msec) {
        // save the current screen
        if (cls.state == CA_ACTIVE || cl_forceavidemo->integer) {
            float fps = MIN(cl_aviFrameRate->value * com_timescale->value, 1000.0f);
            float frameDuration = MAX(1000.0f / fps, 1.0f) + clc.aviVideoFrameRemainder;
            CL_TakeVideoFrame();
            msec = (int)frameDuration;
            clc.aviVideoFrameRemainder = frameDuration - msec;
        }
    }

    if (cl_autoRecordDemo->integer) {
        if (cls.state == CA_ACTIVE && !clc.demorecording && !clc.demoplaying) {
            // If not recording a demo, and we should be, start one
            Cbuf_ExecuteText(EXEC_NOW, "record");
        } else if(cls.state != CA_ACTIVE && clc.demorecording) {
            // Recording, but not CA_ACTIVE, so stop recording
            CL_StopRecord_f();
        }
    }

    // save the msec before checking pause
    cls.realFrametime = msec;
    // decide the simulation time
    cls.frametime = msec;

    cls.realtime += cls.frametime;

    if (cl_timegraph->integer) {
        SCR_DebugGraph (cls.realFrametime * 0.25, 0);
    }

    // see if we need to update any userinfo
    CL_CheckUserinfo();

    // if we haven't gotten a packet in a long time,
    // drop the connection
    CL_CheckTimeout();

    // send intentions now
    CL_SendCmd();

    // resend a connection request if necessary
    CL_CheckForResend();

    // decide on the serverTime to render
    CL_SetCGameTime();

    if (cls.state == CA_ACTIVE) {

        if (cl.snap.ps.persistant[PERS_SPAWN_COUNT] != cl.spawnCount) {
            cl.spawnCount = cl.snap.ps.persistant[PERS_SPAWN_COUNT];
            cl.spreeCount = 0;
        }

        static int lastMilli = 0;
    }

    // update the screen
    SCR_UpdateScreen();

    // update audio
    S_Update();

    // advance local effects for next frame
    SCR_RunCinematic();

    // run the console
    Con_RunConsole();

    cls.framecount++;
}

/**
 * CL_RefPrintf
 *
 * @description DLL glue
 */
void QDECL CL_RefPrintf(int print_level, const char *fmt, ...) {

    va_list argptr;
    char    msg[MAXPRINTMSG];

    va_start(argptr,fmt);
    Q_vsnprintf(msg, sizeof(msg), fmt, argptr);
    va_end(argptr);

    if (print_level == PRINT_ALL) {
        Com_Printf("%s", msg);
    } else if (print_level == PRINT_WARNING) {
        Com_Printf(S_COLOR_YELLOW "%s", msg);      // yellow
    } else if (print_level == PRINT_DEVELOPER) {
        Com_DPrintf(S_COLOR_RED "%s", msg);        // red
    }

}

/**
 * CL_ShutdownRef
 */
void CL_ShutdownRef(void) {
    if (!re.Shutdown) {
        return;
    }
    re.Shutdown(qtrue);
    Com_Memset(&re, 0, sizeof(re));
}

/**
 * CL_InitRenderer
 *
 * @description Initialize the renderer
 */
void CL_InitRenderer(void) {
    // this sets up the renderer and calls R_Init
    re.BeginRegistration(&cls.glconfig);

    // load character sets
    cls.charSetShader = re.RegisterShader("gfx/2d/bigchars");
    cls.whiteShader = re.RegisterShader("white");
    cls.consoleShader = re.RegisterShader("console");
    g_console_field_width = cls.glconfig.vidWidth / SMALLCHAR_WIDTH - 2;
    g_consoleField.widthInChars = g_console_field_width;
}

/**
 * CL_StartHunkUsers
 *
 * @description After the server has cleared the hunk, these will
 *              need to be restarted. This is the only place that
 *              any of these functions are called from
 */
void CL_StartHunkUsers(void) {

    if (!com_cl_running) {
        return;
    }

    if (!com_cl_running->integer) {
        return;
    }

    if (!cls.rendererStarted) {
        cls.rendererStarted = qtrue;
        CL_InitRenderer();
    }

    if (!cls.soundStarted) {
        cls.soundStarted = qtrue;
        S_Init();
    }

    if (!cls.soundRegistered) {
        cls.soundRegistered = qtrue;
        S_BeginRegistration();
    }

    if (!cls.uiStarted) {
        cls.uiStarted = qtrue;
        CL_InitUI();
    }
}

/**
 * CL_RefMalloc
 */
void *CL_RefMalloc(int size) {
    return Z_TagMalloc(size, TAG_RENDERER);
}

/**
 * CL_ScaledMilliseconds
 */
int CL_ScaledMilliseconds(void) {
    return Sys_Milliseconds() * com_timescale->value;
}

/**
 * CL_InitRef
 */
void CL_InitRef(void) {

    refimport_t ri;
    refexport_t *ret;

    Com_Printf("----- Initializing Renderer ----\n");

    ri.Cmd_AddCommand = Cmd_AddCommand;
    ri.Cmd_RemoveCommand = Cmd_RemoveCommand;
    ri.Cmd_Argc = Cmd_Argc;
    ri.Cmd_Argv = Cmd_Argv;
    ri.Cmd_ExecuteText = Cbuf_ExecuteText;
    ri.Printf = CL_RefPrintf;
    ri.Error = Com_Error;
    ri.Milliseconds = CL_ScaledMilliseconds;
    ri.Malloc = CL_RefMalloc;
    ri.Free = Z_Free;
    #ifdef HUNK_DEBUG
    ri.Hunk_AllocDebug = Hunk_AllocDebug;
    #else
    ri.Hunk_Alloc = Hunk_Alloc;
    #endif
    ri.Hunk_AllocateTempMemory = Hunk_AllocateTempMemory;
    ri.Hunk_FreeTempMemory = Hunk_FreeTempMemory;
    ri.CM_DrawDebugSurface = CM_DrawDebugSurface;
    ri.FS_ReadFile = FS_ReadFile;
    ri.FS_FreeFile = FS_FreeFile;
    ri.FS_WriteFile = FS_WriteFile;
    ri.FS_FreeFileList = FS_FreeFileList;
    ri.FS_ListFiles = FS_ListFiles;
    ri.FS_FileIsInPAK = FS_FileIsInPAK;
    ri.FS_FileExists = FS_FileExists;
    ri.Cvar_Get = Cvar_Get;
    ri.Cvar_Set = Cvar_Set;

    // cinematic stuff
    ri.CIN_UploadCinematic = CIN_UploadCinematic;
    ri.CIN_PlayCinematic = CIN_PlayCinematic;
    ri.CIN_RunCinematic = CIN_RunCinematic;
    ri.CL_WriteAVIVideoFrame = CL_WriteAVIVideoFrame;

    ret = GetRefAPI(REF_API_VERSION, &ri);

    #if defined __USEA3D && defined __A3D_GEOM
    hA3Dg_ExportRenderGeom (ret);
    #endif

    Com_Printf("-------------------------------\n");

    if (!ret) {
        Com_Error(ERR_FATAL, "Couldn't initialize refresh");
    }

    re = *ret;

    // unpause so the cgame definately gets a snapshot and renders a frame
    Cvar_Set("cl_paused", "0");
}

/**
 * CL_SetModel_f
 */
void CL_SetModel_f(void) {
    char *arg;
    char name[256];

    arg = Cmd_Argv(1);
    if (arg[0]) {
        Cvar_Set("model", arg);
        Cvar_Set("headmodel", arg);
    } else {
        Cvar_VariableStringBuffer("model", name, sizeof(name));
        Com_Printf("model is set to %s\n", name);
    }
}

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//  VIDEO SECTION                                                             //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

/**
 * CL_Video_f
 *
 * @description Register a video from a demo
 */
void CL_Video_f(void) {

  char  filename[ MAX_OSPATH ];
  int   i, last;

  if (!clc.demoplaying) {
    Com_Printf("The video command can only be used when playing back demos\n");
    return;
  }

  if (Cmd_Argc() == 2) {
    // explicit filename
    Com_sprintf(filename, MAX_OSPATH, "videos/%s.avi", Cmd_Argv(1));
  } else {

    // scan for a free filename
    for (i = 0; i <= 9999; i++) {

        int a, b, c, d;

        last = i;

        a = last / 1000;
        last -= a * 1000;
        b = last / 100;
        last -= b * 100;
        c = last / 10;
        last -= c * 10;
        d = last;

        Com_sprintf(filename, MAX_OSPATH, "videos/video%d%d%d%d.avi", a, b, c, d);

        if (!FS_FileExists(filename)) {
            break; // file doesn't exist
        }

    }

    if (i > 9999) {
      Com_Printf("%sERROR%s: no free file name to create video\n", S_COLOR_RED, S_COLOR_WHITE);
      return;
    }
  }

  CL_OpenAVIForWriting(filename);

}

/**
 * CL_StopVideo_f
 *
 * @description Stop recording a video
 */
void CL_StopVideo_f(void) {
  CL_CloseAVI();
}

/**
 * CL_GenerateQKey
 *
 * @description Test to see if a valid QKEY_FILE exists. If one does not, try to
 *              generate it by filling it with 2048 bytes of random data.
 */
static void CL_GenerateQKey(void) {

    int len = 0;
    unsigned char buff[QKEY_SIZE];
    fileHandle_t f;

    len = FS_SV_FOpenFileRead(QKEY_FILE, &f);
    FS_FCloseFile(f);
    if (len == QKEY_SIZE) {
        Com_Printf("QKEY: found\n");
        return;
    } else {

        if (len > 0) {
            Com_Printf("QKEY: file size != %d, regenerating\n", QKEY_SIZE);
        }

        Com_Printf("QKEY: building random string\n");
        Com_RandomBytes(buff, sizeof(buff));

        f = FS_SV_FOpenFileWrite(QKEY_FILE);
        if (!f) {
            Com_Printf("QKEY: could not open %s for write\n", QKEY_FILE);
            return;
        }
        FS_Write(buff, sizeof(buff), f);
        FS_FCloseFile(f);
        Com_Printf("QKEY: generated\n");
    }
} 

/**
 * CL_Init
 *
 * @description Initialize the client
 */
void CL_Init(void) {

    Com_Printf("----- Client Initialization -----\n");

    Con_Init();
    CL_ClearState();

    cls.state = CA_DISCONNECTED;    // no longer CA_UNINITIALIZED
    cls.realtime = 0;

    CL_InitInput ();

    // register our variables
    cl_noprint = Cvar_Get("cl_noprint", "0", 0);
    cl_motd = Cvar_Get("cl_motd", "1", 0);
    cl_timeout = Cvar_Get("cl_timeout", "200", 0);
    cl_timeNudge = Cvar_Get("cl_timeNudge", "0", CVAR_TEMP);
    cl_shownet = Cvar_Get("cl_shownet", "0", CVAR_TEMP);
    cl_showSend = Cvar_Get("cl_showSend", "0", CVAR_TEMP);
    cl_showTimeDelta = Cvar_Get("cl_showTimeDelta", "0", CVAR_TEMP);
    cl_netstats = Cvar_Get("cl_netstats", "0", CVAR_TEMP);
    cl_timeSync = Cvar_Get("cl_timeSync", "0", CVAR_ARCHIVE);
    cl_freezeDemo = Cvar_Get("cl_freezeDemo", "0", CVAR_TEMP);
    rcon_client_password = Cvar_Get("rconPassword", "", CVAR_TEMP);
    cl_activeAction = Cvar_Get("activeAction", "", CVAR_TEMP);

    cl_timedemo = Cvar_Get("timedemo", "0", 0);
    cl_autoRecordDemo = Cvar_Get("cl_autoRecordDemo", "0", CVAR_ARCHIVE);
    cl_aviFrameRate = Cvar_Get("cl_aviFrameRate", "25", CVAR_ARCHIVE);
    cl_aviMotionJpeg = Cvar_Get("cl_aviMotionJpeg", "1", CVAR_ARCHIVE);
    cl_forceavidemo = Cvar_Get("cl_forceavidemo", "0", 0);

    rconAddress = Cvar_Get("rconAddress", "", 0);

    cl_yawspeed = Cvar_Get("cl_yawspeed", "140", CVAR_ARCHIVE);
    cl_pitchspeed = Cvar_Get("cl_pitchspeed", "140", CVAR_ARCHIVE);
    cl_anglespeedkey = Cvar_Get("cl_anglespeedkey", "1.5", 0);

    cl_maxpackets = Cvar_Get("cl_maxpackets", "30", CVAR_ARCHIVE);
    cl_packetdup = Cvar_Get("cl_packetdup", "1", CVAR_ARCHIVE);

    cl_run = Cvar_Get("cl_run", "1", CVAR_ARCHIVE);
    cl_sensitivity = Cvar_Get("sensitivity", "5", CVAR_ARCHIVE);
    cl_platformSensitivity = Cvar_Get("cl_platformSensitivity", "1.0", CVAR_ROM);
    cl_mouseAccel = Cvar_Get("cl_mouseAccel", "0", CVAR_ARCHIVE);
    cl_freelook = Cvar_Get("cl_freelook", "1", CVAR_ARCHIVE);

    // 0: legacy mouse acceleration
    // 1: new implementation
    // 2: newest implementation (limited and smooth)
    cl_mouseAccelStyle = Cvar_Get( "cl_mouseAccelStyle", "0", CVAR_ARCHIVE );

    // for style 1: offset for the power function, should be set to the max rate value
    // for style 2: rate for which acceleration is half of the maximum.
    cl_mouseAccelOffset = Cvar_Get( "cl_mouseAccelOffset", "5", CVAR_ARCHIVE );
    cl_showMouseRate = Cvar_Get ("cl_showmouserate", "0", 0);

    // Master servers
    cl_masters[0] = Cvar_Get("cl_master1", MASTER_SERVER_NAME, CVAR_ARCHIVE);
    cl_masters[1] = Cvar_Get("cl_master2", MASTER2_SERVER_NAME, CVAR_ARCHIVE);
    cl_masters[2] = Cvar_Get("cl_master3", MASTER3_SERVER_NAME, CVAR_ARCHIVE);

    cl_lastServerAddress = Cvar_Get("cl_lastServerAddress", "", CVAR_ROM | CVAR_ARCHIVE);
    cl_chatArrow = Cvar_Get("cl_chatArrow", "0", CVAR_ARCHIVE);

    cl_autoDownload = Cvar_Get ("cl_autoDownload", "1", CVAR_ARCHIVE);

    cl_conXOffset = Cvar_Get("cl_conXOffset", "0", 0);

    #ifdef MACOS_X
    // In game video is REALLY slow in Mac OS X right now due to driver slowness
    cl_inGameVideo = Cvar_Get("r_inGameVideo", "0", CVAR_ARCHIVE);
    #else
    cl_inGameVideo = Cvar_Get("r_inGameVideo", "1", CVAR_ARCHIVE);
    #endif

    cl_serverStatusResendTime = Cvar_Get("cl_serverStatusResendTime", "750", 0);

    // init autoswitch so the ui will have it correctly even
    // if the cgame hasn't been started
    Cvar_Get("cg_autoswitch", "1", CVAR_ARCHIVE);

    m_pitch = Cvar_Get("m_pitch", "0.022", CVAR_ARCHIVE);
    m_yaw = Cvar_Get("m_yaw", "0.022", CVAR_ARCHIVE);
    m_forward = Cvar_Get("m_forward", "0.25", CVAR_ARCHIVE);
    m_side = Cvar_Get("m_side", "0.25", CVAR_ARCHIVE);

    #ifdef MACOS_X
    // input is jittery on OS X w/o this
    m_filter = Cvar_Get("m_filter", "1", CVAR_ARCHIVE);
    #else
    m_filter = Cvar_Get("m_filter", "0", CVAR_ARCHIVE);
    #endif

    cl_motdString = Cvar_Get("cl_motdString", "", CVAR_ROM);
    Cvar_Get("cl_maxPing", "800", CVAR_ARCHIVE);

    cl_lanForcePackets = Cvar_Get("cl_lanForcePackets", "1", CVAR_ARCHIVE);
    cl_guidServerUniq = Cvar_Get("cl_guidServerUniq", "1", CVAR_ARCHIVE);
    cl_altTab = Cvar_Get("cl_altTab", "1", CVAR_ARCHIVE);

    #ifdef USE_AUTH
    cl_auth_engine = Cvar_Get("cl_auth_engine", "1", CVAR_TEMP | CVAR_ROM);
    cl_auth = Cvar_Get("cl_auth", "0", CVAR_TEMP | CVAR_ROM);
    authc = Cvar_Get("authc", "0", CVAR_TEMP | CVAR_USERINFO);
    authl = Cvar_Get("authl", "", CVAR_TEMP | CVAR_USERINFO);
    #endif

    // userinfo
    Cvar_Get("name", "UnnamedPlayer", CVAR_USERINFO | CVAR_ARCHIVE);
    Cvar_Get("rate", "16000", CVAR_USERINFO | CVAR_ARCHIVE);
    Cvar_Get("snaps", "20", CVAR_USERINFO | CVAR_ARCHIVE);
    Cvar_Get("color1",  "4", CVAR_USERINFO | CVAR_ARCHIVE);
    Cvar_Get("color2", "5", CVAR_USERINFO | CVAR_ARCHIVE);
    Cvar_Get("handicap", "100", CVAR_USERINFO | CVAR_ARCHIVE);
    Cvar_Get("sex", "male", CVAR_USERINFO | CVAR_ARCHIVE);
    Cvar_Get("password", "", CVAR_USERINFO);

    // cgame might not be initialized before menu is used
    Cvar_Get("cg_viewsize", "100", CVAR_ARCHIVE);

    // register our commands
    Cmd_AddCommand("cmd", CL_ForwardToServer_f);
    Cmd_AddCommand("configstrings", CL_Configstrings_f);
    Cmd_AddCommand("clientinfo", CL_Clientinfo_f);
    Cmd_AddCommand("snd_restart", CL_Snd_Restart_f);
    Cmd_AddCommand("vid_restart", CL_Vid_Restart_f);
    Cmd_AddCommand("disconnect", CL_Disconnect_f);
    Cmd_AddCommand("record", CL_Record_f);
    Cmd_AddCommand("recorddemo", CL_Record_f);
    Cmd_AddCommand("demo", CL_PlayDemo_f);
    Cmd_AddCommand("cinematic", CL_PlayCinematic_f);
    Cmd_AddCommand("stoprecord", CL_StopRecord_f);
    Cmd_AddCommand("connect", CL_Connect_f);
    Cmd_AddCommand("reconnect", CL_Reconnect_f);
    Cmd_AddCommand("localservers", CL_LocalServers_f);
    Cmd_AddCommand("globalservers", CL_GlobalServers_f);
    Cmd_AddCommand("rcon", CL_Rcon_f);
    Cmd_AddCommand("setenv", CL_Setenv_f);
    Cmd_AddCommand("ping", CL_Ping_f);
    Cmd_AddCommand("serverstatus", CL_ServerStatus_f);
    Cmd_AddCommand("showip", CL_ShowIP_f);
    Cmd_AddCommand("fs_openedList", CL_OpenedPK3List_f);
    Cmd_AddCommand("fs_referencedList", CL_ReferencedPK3List_f);
    Cmd_AddCommand("model", CL_SetModel_f);
    Cmd_AddCommand("video", CL_Video_f);
    Cmd_AddCommand("stopvideo", CL_StopVideo_f);
    CL_InitRef();

    SCR_Init();

    Cbuf_Execute ();

    Cvar_Set("cl_running", "1");

    CL_GenerateQKey();
    Cvar_Get("cl_guid", "", CVAR_USERINFO | CVAR_ROM);
    CL_UpdateGUID(NULL, 0);

    Com_Printf("----- Client Initialization Complete -----\n");
}

/**
 * CL_Shutdown
 *
 * @description Shutdown the client
 */
void CL_Shutdown(void) {

    static qboolean recursive = qfalse;

    // check whether the client is running at all
    if (!(com_cl_running && com_cl_running->integer)) {
        return;
    }

    Com_Printf("----- CL_Shutdown -----\n");

    if (recursive) {
        printf("recursive shutdown\n");
        return;
    }

    recursive = qtrue;

    CL_Disconnect(qtrue);

    S_Shutdown();
    CL_ShutdownRef();
    CL_ShutdownUI();

    Cmd_RemoveCommand("cmd");
    Cmd_RemoveCommand("configstrings");
    Cmd_RemoveCommand("userinfo");
    Cmd_RemoveCommand("snd_restart");
    Cmd_RemoveCommand("vid_restart");
    Cmd_RemoveCommand("disconnect");
    Cmd_RemoveCommand("record");
    Cmd_RemoveCommand("demo");
    Cmd_RemoveCommand("cinematic");
    Cmd_RemoveCommand("stoprecord");
    Cmd_RemoveCommand("connect");
    Cmd_RemoveCommand("localservers");
    Cmd_RemoveCommand("globalservers");
    Cmd_RemoveCommand("rcon");
    Cmd_RemoveCommand("setenv");
    Cmd_RemoveCommand("ping");
    Cmd_RemoveCommand("serverstatus");
    Cmd_RemoveCommand("showip");
    Cmd_RemoveCommand("model");
    Cmd_RemoveCommand("video");
    Cmd_RemoveCommand("stopvideo");

    Cvar_Set("cl_running", "0");

    recursive = qfalse;

    Com_Memset(&cls, 0, sizeof(cls));

    Com_Printf("-----------------------\n");

}
