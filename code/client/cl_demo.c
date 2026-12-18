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

// cl_demo.c  -- recording and playing demos
// (was in cl_main.c; src/client/demo.zig replaces it, and this is its
// test's reference)

#include "client.h"

static void CL_DemoCompleted(void);

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//  CLIENT SIDE DEMO RECORDING                                                //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

/**
 * CL_WriteDemoMessage
 *
 * @description Dumps the current net message, prefixed by the length
 */
void CL_WriteDemoMessage(msg_t *msg, int headerBytes) {

    int len, swlen;

    // write the packet sequence
    len = clc.serverMessageSequence;
    swlen = LittleLong(len);
    FS_Write(&swlen, 4, clc.demofile);

    // skip the packet sequencing information
    len = msg->cursize - headerBytes;
    swlen = LittleLong(len);
    FS_Write(&swlen, 4, clc.demofile);
    FS_Write(msg->data + headerBytes, len, clc.demofile);

    #ifdef USE_DEMO_FORMAT_42
    // add size of packet in the end for backward play /* holblin */
    FS_Write(&swlen, 4, clc.demofile);
    #endif
}

/**
 * CL_StopRecording_f
 *
 * @description Stop recording a demo
 */
void CL_StopRecord_f(void) {

    int len;

    if (!clc.demorecording) {
        Com_Printf("You are not recording a demo\n");
        return;
    }

    // finish up
    len = -1;
    FS_Write(&len, 4, clc.demofile);
    FS_Write(&len, 4, clc.demofile);
    FS_FCloseFile(clc.demofile);
    clc.demofile = 0;
    clc.demorecording = qfalse;
    clc.spDemoRecording = qfalse;
    Com_Printf("Stopped recording: %s\n", clc.demoName);
}

// the longest name a demo gets, without folder, number and extension
#define MAX_DEMO_NAME 200

typedef struct {
    gametype_t  num;
    char       *name;
} gamename_t;


static gamename_t gamenames[] = {
    { GT_FFA,           "FFA"    },
    { GT_LMS,           "LMS"    },
    { GT_TEAM,          "TDM"    },
    { GT_SURVIVOR,      "TS"     },
    { GT_FTL,           "FTL"    },
    { GT_CAH,           "CAH"    },
    { GT_CTF,           "CTF"    },
    { GT_BOMB,          "BOMB"   },
    { GT_JUMP,          "JUMP"   },
    { GT_FREEZE,        "FREEZE" },
    { GT_MAX_GAME_TYPE, NULL     },
};

/**
 * CL_DemoFilename
 *
 * @author Fenix
 * @description Generate a unique demo filename
 */
static void CL_DemoFilename(char *dname, char *fname) {

    char        base[MAX_OSPATH];
    const char  *info;
    const char  *mapname;
    const char  *gametype = "NA";
    char        name[MAX_QPATH];
    int         index = 1;
    gametype_t  num;
    gamename_t  *p;
    qtime_t     now;

    // get server information
    info = cl.gameState.stringData + cl.gameState.stringOffsets[CS_SERVERINFO];

    // get the current gametype
    num = atoi(Info_ValueForKey(info, "g_gametype"));

    // look for the gametype name
    for (p = gamenames; p->name; p++) {
        if (p->num == num) {
            gametype = p->name;
            break;
        }
    }

    // get the current mapname
    mapname = Info_ValueForKey(info, "mapname");

    // get the client name and escape invalid chars
    Cvar_VariableStringBuffer("name", name, sizeof(name));
    Q_CleanStr(name);

    // get the current time
    Com_RealTime(&now);

    // compute the demoname
    Com_sprintf(base, sizeof(base), "%04d_%02d_%02d_%s_%s_%s", now.tm_year + 1900,
                                                               now.tm_mon + 1,
                                                               now.tm_mday, name, mapname, gametype);

    // leave room for the folder, a number and the extension
    base[MAX_DEMO_NAME] = '\0';

    // remove invalid characters
    // from the demo name
    Q_CleanDemoStr(base);
    Q_strncpyz(dname, base, MAX_OSPATH);

    #ifdef USE_DEMO_FORMAT_42
    Com_sprintf(fname, MAX_OSPATH, "demos/%s.urtdemo", dname);
    #else
    Com_sprintf(fname, MAX_OSPATH, "demos/%s.dm_%d", dname, PROTOCOL_VERSION);
    #endif

    // if the demo already exists, generate another name for the
    // demo file by appending a numeric value to the demo name
    while (FS_FileExists(fname)) {

        // generate another demo name
        Com_sprintf(dname, MAX_OSPATH, "%s_%d", base, index);
        #ifdef USE_DEMO_FORMAT_42
        Com_sprintf(fname, MAX_OSPATH, "demos/%s.urtdemo", dname);
        #else
        Com_sprintf(fname, MAX_OSPATH, "demos/%s.dm_%d", dname, PROTOCOL_VERSION);
        #endif

        index++;

    }

}

/**
 * CL_Record_f
 *
 * @description Begins recording a demo from the current position
 */
void CL_Record_f(void) {

    char              demoname[MAX_OSPATH];
    char              filename[MAX_OSPATH];
    byte              bufData[MAX_MSGLEN];
    msg_t             buf;
    int               i;
    int               len;
    entityState_t     *ent;
    entityState_t     nullstate;
    char              *s;
#ifdef USE_DEMO_FORMAT_42
    char              *s2;
    int               size, v;
    const char        *serverinfo;
#endif

    // if already recording
    if (clc.demorecording) {
        if (!clc.spDemoRecording) {
            Com_Printf("You are already recording\n");
        }
        return;
    }

    // the demo being played is in clc.demofile
    if (clc.demoplaying) {
        Com_Printf("You can't record while a demo is playing\n");
        return;
    }

    // if not in a level
    if (cls.state != CA_ACTIVE) {
        Com_Printf("%sWARNING%s: you must be in a level to record\n", S_COLOR_YELLOW, S_COLOR_WHITE);
        return;
    }

    // generate default demo file name
    CL_DemoFilename(demoname, filename);

    // open the demo file
    Com_Printf("Started recording: %s...\n", demoname);
    clc.demofile = FS_FOpenFileWrite(filename);
    if (!clc.demofile) {
        Com_Printf("%sERROR%s: couldn't open %s\n", S_COLOR_RED, S_COLOR_WHITE, filename);
        return;
    }

    /* HOLBLIN: demo header */
    #ifdef USE_DEMO_FORMAT_42

    // Barbatos: get the mod version from the server
    serverinfo = cl.gameState.stringData + cl.gameState.stringOffsets[CS_SERVERINFO];
    s2 = Info_ValueForKey(serverinfo, "g_modversion");

    size = strlen(s2);
    len = LittleLong(size);
    FS_Write(&len, 4, clc.demofile);
    FS_Write(s2 , size ,  clc.demofile);

    v = LittleLong(DEMO_VERSION);
    FS_Write(&v, 4 , clc.demofile);

    len = 0;
    len = LittleLong(len);
    FS_Write(&len, 4 , clc.demofile);
    FS_Write(&len, 4 , clc.demofile);

    #endif
    /* END HOLBLIN: demo header */

    clc.demorecording = qtrue;
    if (Cvar_VariableValue("ui_recordSPDemo")) {
      clc.spDemoRecording = qtrue;
    } else {
      clc.spDemoRecording = qfalse;
    }

    // copy the demo name for later usage
    Q_strncpyz(clc.demoName, demoname, sizeof(clc.demoName));

    // don't start saving messages until a
    // non-delta compressed message is received
    clc.demowaiting = qtrue;

    // write out the gamestate message
    MSG_Init(&buf, bufData, sizeof(bufData));
    MSG_Bitstream(&buf);

    // NOTE, MRE: all server->client messages now acknowledge
    MSG_WriteLong(&buf, clc.reliableSequence);
    MSG_WriteByte(&buf, svc_gamestate);
    MSG_WriteLong(&buf, clc.serverCommandSequence);

    // configstrings
    for (i = 0 ; i < MAX_CONFIGSTRINGS ; i++) {
        if (!cl.gameState.stringOffsets[i]) {
            continue;
        }
        s = cl.gameState.stringData + cl.gameState.stringOffsets[i];
        MSG_WriteByte(&buf, svc_configstring);
        MSG_WriteShort(&buf, i);
        MSG_WriteBigString(&buf, s);
    }

    // baselines
    Com_Memset(&nullstate, 0, sizeof(nullstate));
    for (i = 0; i < MAX_GENTITIES ; i++) {
        ent = &cl.entityBaselines[i];
        if (!ent->number) {
            continue;
        }
        MSG_WriteByte(&buf, svc_baseline);
        MSG_WriteDeltaEntity (&buf, &nullstate, ent, qtrue);
    }

    MSG_WriteByte(&buf, svc_EOF);

    // write the client num
    MSG_WriteLong(&buf, clc.clientNum);
    // write the checksum feed
    MSG_WriteLong(&buf, clc.checksumFeed);
    // finished writing the client packet
    MSG_WriteByte(&buf, svc_EOF);

    // write it to the demo file
    len = LittleLong(clc.serverMessageSequence - 1);
    FS_Write(&len, 4, clc.demofile);

    len = LittleLong (buf.cursize);
    FS_Write(&len, 4, clc.demofile);
    FS_Write(buf.data, buf.cursize, clc.demofile);

    #ifdef USE_DEMO_FORMAT_42
    // add size of packet in the end for backward play /* holblin */
    FS_Write(&len, 4, clc.demofile);
    #endif

}

////////////////////////////////////////////////////////////////////////////////
//                                                                            //
//  CLIENT SIDE DEMO PLAYBACK                                                 //
//                                                                            //
////////////////////////////////////////////////////////////////////////////////

/**
 * CL_DemoCompleted
 *
 * @description Complete a demo being recorded
 */
static void CL_DemoCompleted(void) {
    if (cl_timedemo && cl_timedemo->integer) {
        int t;
        t = Sys_Milliseconds() - clc.timeDemoStart;
        if (t > 0) {
            Com_Printf("%i frames, %3.1f seconds: %3.1f fps\n", clc.timeDemoFrames,
            t / 1000.0, clc.timeDemoFrames * 1000.0 / t);
        }
    }
    CL_Disconnect(qtrue);
    CL_NextDemo();
}

/**
 * CL_ReadDemoMessage
 *
 * @description Read a demo message
 */
void CL_ReadDemoMessage(void) {

    int   r;
    int   s;
    msg_t buf;
    byte  bufData[MAX_MSGLEN];

    #ifdef USE_DEMO_FORMAT_42
    // skip the end length (read it a second time) ...
    int length_backward;
    #endif

    if (!clc.demofile) {
        CL_DemoCompleted();
        return;
    }

    // get the sequence number
    r = FS_Read(&s, 4, clc.demofile);
    if (r != 4) {
        CL_DemoCompleted();
        return;
    }

    clc.serverMessageSequence = LittleLong(s);

    // init the message
    MSG_Init(&buf, bufData, sizeof(bufData));

    // get the length
    r = FS_Read(&buf.cursize, 4, clc.demofile);
    if (r != 4) {
        CL_DemoCompleted();
        return;
    }

    buf.cursize = LittleLong(buf.cursize);
    if (buf.cursize == -1) {
        CL_DemoCompleted();
        return;
    }

    #ifdef USE_DEMO_FORMAT_42
    if (buf.cursize <= 0) {
        CL_DemoCompleted();
        return;
    }
    #endif

    if (buf.cursize > buf.maxsize) {
        Com_Error(ERR_DROP, "CL_ReadDemoMessage: demoMsglen > MAX_MSGLEN");
    }

    r = FS_Read(buf.data, buf.cursize, clc.demofile);
    if (r != buf.cursize) {
        Com_Printf("%sWARNING%s: demo file was truncated\n", S_COLOR_YELLOW, S_COLOR_WHITE);
        CL_DemoCompleted();
        return;
    }

    #ifdef USE_DEMO_FORMAT_42
    r = FS_Read(&length_backward, 4, clc.demofile);
    if (r != 4) {
        CL_DemoCompleted();
        return;
    }

    // now, check demo file format !!! /* holblin */
    length_backward = LittleLong(length_backward);
    if (length_backward != buf.cursize){
        CL_DemoCompleted();
        return;
    }
    #endif

    clc.lastPacketTime = cls.realtime;
    buf.readcount = 0;
    CL_ParseServerMessage(&buf);
}

/**
 * CL_WalkDemoExt
 */
static void CL_WalkDemoExt(char *arg, char *name, int *demofile) {

    #ifndef USE_DEMO_FORMAT_42
    int i;
    #endif

    *demofile = 0;
    #ifdef USE_DEMO_FORMAT_42
    Com_sprintf (name, MAX_OSPATH, "demos/%s.urtdemo", arg);
    FS_FOpenFileRead(name, demofile, qtrue);
    if (*demofile) {
        Com_Printf("Demo file: %s\n", name);
    } else {
        Com_Printf("Not found: %s\n", name);
    }
    #else
        i = 0;
        while(demo_protocols[i]) {
            Com_sprintf(name, MAX_OSPATH, "demos/%s.dm_%d", arg, demo_protocols[i]);
            FS_FOpenFileRead(name, demofile, qtrue);
            if (*demofile) {
                Com_Printf("Demo file: %s\n", name);
                break;
            } else {
                Com_Printf("Not found: %s\n", name);
            }
            i++;
        }
    #endif
}

/**
 * CL_PlayDemo_f
 *
 * @description Play a demo
 */
void CL_PlayDemo_f(void) {

    char        name[MAX_OSPATH];
    char        arg[MAX_OSPATH];
    char        *ext_test;
    #ifdef USE_DEMO_FORMAT_42
    int         r, len, v1, v2;
    char        modversion[BIG_INFO_STRING];
    #else
    int         protocol, i;
    char        retry[MAX_OSPATH];
    #endif

    if (Cmd_Argc() != 2) {
        Com_Printf("Usage: demo <demoname>\n");
        return;
    }

    // disconnecting tokenizes another command
    Q_strncpyz(arg, Cmd_Argv(1), sizeof(arg));

    // make sure a local server is killed
    // 2 means don't force disconnect of local client
    Cvar_Set("sv_killserver", "2");

    CL_Disconnect(qtrue);

    // open the demo file
    #ifdef USE_DEMO_FORMAT_42
    // check for an extension .urtdemo
    ext_test = arg + strlen(arg) - 8;
    if (strlen(arg) >= 8 && (!strcmp(ext_test, ".urtdemo") || !strcmp(ext_test, ".URTDEMO"))) {
        Com_sprintf(name, sizeof(name), "demos/%s", arg);
        FS_FOpenFileRead(name, &clc.demofile, qtrue);
    #else
    // check for an extension .dm_?? (?? is protocol)
    ext_test = arg + strlen(arg) - 6;

    if ((strlen(arg) > 6) && (ext_test[0] == '.') &&
        ((ext_test[1] == 'd') || (ext_test[1] == 'D')) &&
        ((ext_test[2] == 'm') || (ext_test[2] == 'M')) && (ext_test[3] == '_')) {
        protocol = atoi(ext_test + 4);
        i = 0;
        while(demo_protocols[i]) {
            if (demo_protocols[i] == protocol) {
                break;
            }
            i++;
        }
        if (demo_protocols[i]) {
            Com_sprintf(name, sizeof(name), "demos/%s", arg);
            FS_FOpenFileRead(name, &clc.demofile, qtrue);
        } else {
            Com_Printf("%sERROR%s: protocol %d not supported for demo playback\n", S_COLOR_RED, S_COLOR_WHITE, protocol);
            Q_strncpyz(retry, arg, sizeof(retry));
            retry[strlen(retry) - 6] = 0;
            CL_WalkDemoExt(retry, name, &clc.demofile);
        }
    #endif
    } else {
        CL_WalkDemoExt(arg, name, &clc.demofile);
    }

    if (!clc.demofile) {
        Com_Error(ERR_DROP, "couldn't open %s", name);
        return;
    }
    Q_strncpyz(clc.demoName, arg, sizeof(clc.demoName));

    Con_Close();

    #ifdef USE_DEMO_FORMAT_42
    r = FS_Read(&len, 4, clc.demofile);
    if (r != 4) {
        CL_DemoCompleted();
        return;
    }

    // the version of the mod it was recorded with
    len = LittleLong(len);
    if (len < 0 || len > sizeof(modversion)) {
        CL_DemoCompleted();
        return;
    }
    r = FS_Read(modversion, len, clc.demofile);
    if (r != len) {
        CL_DemoCompleted();
        return;
    }

    v1 = LittleLong(DEMO_VERSION);
    r = FS_Read(&v2, 4 , clc.demofile);
    if (r != 4) {
        CL_DemoCompleted();
        return;
    }

    if (v1 != v2){
        Com_Printf("%sERROR%s: protocol %d not supported for demo playback\n", S_COLOR_RED, S_COLOR_WHITE, v2);
        CL_DemoCompleted();
        return;
    }

    r = FS_Read(&len, 4, clc.demofile);
    len = LittleLong(len);
    if (r != 4 || len != 0) {
        CL_DemoCompleted();
        return;
    }

    r = FS_Read(&len, 4, clc.demofile);
    len = LittleLong(len);
    if (r != 4 || len != 0) {
        CL_DemoCompleted();
        return;
    }
    #endif

    cls.state = CA_CONNECTED;
    clc.demoplaying = qtrue;
    Q_strncpyz(cls.servername, arg, sizeof(cls.servername));

    // read demo messages until connected
    while (cls.state >= CA_CONNECTED && cls.state < CA_PRIMED) {
        CL_ReadDemoMessage();
    }

    // don't get the first snapshot this frame, to prevent the long
    // time from the gamestate load from messing causing a time skip
    clc.firstDemoFrameSkipped = qfalse;
}

/**
 * CL_StartDemoLoop
 *
 * @description Closing the main menu will restart the demo loop
 */
void CL_StartDemoLoop(void) {
    // start the demo loop again
    Cbuf_AddText("d1\n");
    cls.keyCatchers = 0;
}

/**
 * CL_NextDemo
 *
 * @description Called when a demo or cinematic finishes. If the
 *              "nextdemo" cvar is set, that command will be issued
 */
void CL_NextDemo(void) {

    char v[MAX_STRING_CHARS];

    Q_strncpyz(v, Cvar_VariableString("nextdemo"), sizeof(v));
    v[MAX_STRING_CHARS-1] = 0;
    Com_DPrintf("CL_NextDemo: %s\n", v);
    if (!v[0]) {
        return;
    }

    Cvar_Set("nextdemo","");
    Cbuf_AddText(v);
    Cbuf_AddText("\n");
    Cbuf_Execute();
}
