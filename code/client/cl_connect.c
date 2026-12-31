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

// cl_connect.c  -- connecting to a server and leaving it, the reliable
// commands, the packets that come and the maps that are missing
// (was in cl_main.c; src/client/connect.zig replaces it, and this is its
// test's reference)

#include "client.h"

extern cvar_t  *rcon_client_password;
extern cvar_t  *rconAddress;
extern cvar_t  *cl_guidServerUniq;
extern cvar_t  *cl_lastServerAddress;
extern cvar_t  *cl_timeout;

static qboolean allowautodl;

/**
 * CL_PutReliableCommand
 */
static void CL_PutReliableCommand(const char *cmd) {

    clc.reliableSequence++;
    Q_strncpyz(clc.reliableCommands[clc.reliableSequence & (MAX_RELIABLE_COMMANDS - 1)], cmd, MAX_STRING_CHARS);
}

/**
 * CL_IsChat
 *
 * @description Whether a command is one whose text is shown to players. Not
 *              with Cmd_TokenizeString, which takes the place of the
 *              command being executed
 */
static qboolean CL_IsChat(const char *cmd) {

    static const char *chats[] = { "say", "say_team", "ut_radio", "tell", "tell_target", "tell_attacker" };
    char    name[16];
    int     i, n;

    while (*cmd && (byte)*cmd <= ' ') {
        cmd++;
    }
    if (*cmd == '"') {
        cmd++;
    }
    for (n = 0; n < sizeof(name) - 1 && (byte)cmd[n] > ' ' && cmd[n] != '"'; n++) {
        name[n] = cmd[n];
    }
    name[n] = '\0';

    for (i = 0; i < sizeof(chats) / sizeof(chats[0]); i++) {
        if (!Q_stricmp(name, chats[i])) {
            return qtrue;
        }
    }
    return qfalse;
}

/**
 * CL_AddReliableCommand
 *
 * @description The given command will be transmitted to the server,
 *              and is gauranteed to not have future usercmd_t
 *              executed before it is executed
 */
void CL_AddReliableCommand(const char *cmd) {

    int    i;
    char   realCommand[MAX_STRING_CHARS];

    // nobody there to get it
    if (clc.demoplaying) {
        return;
    }

    Q_strncpyz(realCommand, cmd, sizeof(realCommand));

    if (CL_IsChat(cmd)) {
        for (i = 0; realCommand[i]; i++) {
            if (realCommand[i] == '%') {
                realCommand[i] = 31;
            }
        }
    }

    // if we would be losing an old command that hasn't been acknowledged,
    // we must drop the connection
    if (clc.reliableSequence - clc.reliableAcknowledge >= MAX_RELIABLE_COMMANDS) {
        Com_Error(ERR_DROP, "Client command overflow");
    }

    CL_PutReliableCommand(realCommand);
}

/**
 * CL_MapLoading
 *
 * @description A local server is starting to load a map, so update
 *              the screen to let the user know about it, then dump
 *              all client memory on the hunk from cgame, ui, and
 *              renderer
 */
void CL_MapLoading(void) {

    if (!com_cl_running->integer) {
        return;
    }

    Con_Close();
    cls.keyCatchers = 0;

    // if we are already connected to the local host, stay connected
    if (cls.state >= CA_CONNECTED && !Q_stricmp(cls.servername, "localhost")) {
        cls.state = CA_CONNECTED; // so the connect screen is drawn
        Com_Memset(cls.updateInfoString, 0, sizeof(cls.updateInfoString));
        Com_Memset(clc.serverMessage, 0, sizeof(clc.serverMessage));
        Com_Memset(&cl.gameState, 0, sizeof(cl.gameState));
        clc.lastPacketSentTime = -9999;
        SCR_UpdateScreen();
    } else {
        // clear nextmap so the cinematic shutdown doesn't execute it
        Cvar_Set("nextmap", "");
        CL_Disconnect(qtrue);
        Q_strncpyz(cls.servername, "localhost", sizeof(cls.servername));
        cls.state = CA_CHALLENGING; // so the connect screen is drawn
        cls.keyCatchers = 0;
        SCR_UpdateScreen();
        clc.connectTime = -RETRANSMIT_TIMEOUT;
        NET_StringToAdr(cls.servername, &clc.serverAddress);
        // we don't need a challenge on the localhost
        CL_CheckForResend();
    }
}

/**
 * CL_ClearState
 *
 * @description Called before parsing a gamestate
 */
void CL_ClearState (void) {
    //S_StopAllSounds();
    Com_Memset(&cl, 0, sizeof(cl));
}

/**
 * CL_UpdateGUID
 *
 * @description Update cl_guid using QKEY_FILE and optional prefix
 */
void CL_UpdateGUID(char *prefix, int prefix_len) {

    fileHandle_t f;
    int len;

    len = FS_SV_FOpenFileRead(QKEY_FILE, &f);
    FS_FCloseFile(f);

    if (len != QKEY_SIZE) {
        Cvar_Set("cl_guid", "");
    } else {
        Cvar_Set("cl_guid", Com_MD5File(QKEY_FILE, QKEY_SIZE, prefix, prefix_len));
    }

}

/**
 * CL_Disconnect
 *
 * @description Called when a connection, demo, or cinematic is
 *              being terminated. Goes from a connected state to
 *              either a menu state or a console state. Sends a
 *              disconnect message to the server. This is also
 *              called on Com_Error and Com_Quit, so it shouldn't
 *              cause any errors
 */
void CL_Disconnect(qboolean showMainMenu) {

    if (!com_cl_running || !com_cl_running->integer) {
        return;
    }

    // shutting down the client so enter full screen ui mode
    Cvar_Set("r_uiFullScreen", "1");

    if (clc.demorecording) {
        CL_StopRecord_f ();
    }

    CL_HTTP_Stop();

    if (clc.download) {
        FS_FCloseFile(clc.download);
        clc.download = 0;
    }

    *clc.downloadTempName = *clc.downloadName = 0;
    Cvar_Set("cl_downloadName", "");

    if (clc.demofile) {
        FS_FCloseFile(clc.demofile);
        clc.demofile = 0;
    }

    if (uivm && showMainMenu) {
        VM_Call(uivm, UI_SET_ACTIVE_MENU, UIMENU_NONE);
    }

    SCR_StopCinematic ();
    S_ClearSoundBuffer();

    // send a disconnect message to the server
    // send it a few times in case one is dropped
    if (cls.state >= CA_CONNECTED) {
        // also when there's no room: this may be the error about that
        CL_PutReliableCommand("disconnect");
        CL_WritePacket();
        CL_WritePacket();
        CL_WritePacket();
    }

    CL_ClearState ();

    // wipe the client connection
    Com_Memset(&clc, 0, sizeof(clc));

    cls.state = CA_DISCONNECTED;

    // allow cheats locally
    Cvar_Set("sv_cheats", "1");

    // not connected to a pure server anymore
    cl_connectedToPureServer = qfalse;

    // Stop recording any video
    if (CL_VideoRecording()) {
        // Finish rendering current frame
        SCR_UpdateScreen();
        CL_CloseAVI();
    }

    CL_UpdateGUID(NULL, 0);
}

/**
 * CL_ForwardCommandToServer
 *
 * @description Adds the current command line as a clientCommand
 *              things like godmode, noclip, etc, are commands
 *              directed to the server, so when they are typed in
 *              at the console, they will need to be forwarded.
 */
void CL_ForwardCommandToServer(const char *string) {

    char *cmd;

    cmd = Cmd_Argv(0);

    // ignore key up commands
    if (cmd[0] == '-') {
        return;
    }

    if (clc.demoplaying || cls.state < CA_CONNECTED || cmd[0] == '+') {
        Com_Printf(">>> unknown command: ^3%s^7\n", cmd);
        return;
    }

    if (Cmd_Argc() > 1) {
        CL_AddReliableCommand(string);
    } else {
        CL_AddReliableCommand(cmd);
    }
}

/**
 * CL_ForwardToServer_f
 */
void CL_ForwardToServer_f(void) {

    if (cls.state != CA_ACTIVE || clc.demoplaying) {
        Com_Printf("You are not connected to a server\n");
        return;
    }

    // don't forward the first argument
    if (Cmd_Argc() > 1) {
        CL_AddReliableCommand(Cmd_Args());
    }

}

/**
 * CL_Disconnect_f
 */
void CL_Disconnect_f(void) {
    SCR_StopCinematic();
    Cvar_Set("ui_singlePlayerActive", "0");
    // our own server ends with our game, in its next frame: it may be what is
    // running this
    if (com_sv_running->integer) {
        Cvar_Set("sv_killserver", "1");
    }
    if (cls.state != CA_DISCONNECTED && cls.state != CA_CINEMATIC) {
        Com_Error(ERR_DISCONNECT, "Disconnected from server");
    }
}

/**
 * CL_Reconnect_f
 *
 * @description Reconnect to the last server
 */
void CL_Reconnect_f(void) {
    if (!strlen(cl_lastServerAddress->string) || !strcmp(cl_lastServerAddress->string, "localhost")) {
        Com_Printf("Can't reconnect to localhost\n");
        return;
    }
    Cvar_Set("ui_singlePlayerActive", "0");
    Cbuf_AddText(va("connect %s\n", cl_lastServerAddress->string));
}

/**
 * CL_Connect_f
 *
 * @description Establish a connection with a server
 */
void CL_Connect_f(void) {

    char *server;
    char serverString[ 22 ];
    char guidString[ 22 ];

    if (Cmd_Argc() != 2) {
        Com_Printf("Usage: connect <server>\n");
        return;
    }

    Cvar_Set("ui_singlePlayerActive", "0");

    // clear any previous "server full" type messages
    clc.serverMessage[0] = 0;

    server = Cmd_Argv (1);
    Q_strncpyz(cls.servername, server, sizeof(cls.servername));

    if (com_sv_running->integer && !strcmp(server, "localhost")) {
        // if running a local server, kill it
        SV_Shutdown("Server quit");
    }

    // make sure a local server is killed
    Cvar_Set("sv_killserver", "1");
    SV_Frame(0);

    CL_Disconnect(qtrue);
    Con_Close();

    if (!NET_StringToAdr(cls.servername, &clc.serverAddress)) {
        Com_Printf("%sWARNING%s: bad server address\n", S_COLOR_YELLOW, S_COLOR_WHITE);
        cls.state = CA_DISCONNECTED;
        return;
    }

    if (clc.serverAddress.port == 0) {
        clc.serverAddress.port = BigShort(PORT_SERVER);
    }

    Com_sprintf(serverString, sizeof(serverString), "%i.%i.%i.%i:%i",
                clc.serverAddress.ip[0], clc.serverAddress.ip[1],
                clc.serverAddress.ip[2], clc.serverAddress.ip[3],
                (unsigned short)BigShort(clc.serverAddress.port));
 
    Com_Printf("%s resolved to %s\n", cls.servername, serverString);

    if (cl_guidServerUniq->integer) {
        // with the port as it always was here, negative from 32768 on and
        // cut short: another string would be another guid
        Q_strncpyz(guidString, va("%i.%i.%i.%i:%i",
                   clc.serverAddress.ip[0], clc.serverAddress.ip[1],
                   clc.serverAddress.ip[2], clc.serverAddress.ip[3],
                   (short)BigShort(clc.serverAddress.port)), sizeof(guidString));
        CL_UpdateGUID(guidString, strlen(guidString));
    } else {
        CL_UpdateGUID(NULL, 0);
    }

    // if we aren't playing on a lan, we need to authenticate
    // with the cd key
    if (NET_IsLocalAddress(clc.serverAddress)) {
        cls.state = CA_CHALLENGING;
    } else {
        cls.state = CA_CONNECTING;
    }

    Cvar_Set("cl_lastServerAddress", serverString);

    cls.keyCatchers = 0;
    clc.connectTime = -99999;
    clc.connectPacketCount = 0;

    // server connection string
    // (not the argument, which may be gone by now)
    Cvar_Set("cl_currentServerAddress", cls.servername);
}

#define MAX_RCON_MESSAGE 1024

/**
 * CL_Rcon_f
 *
 * @description Send the rest of the command line over as an unconnected command
 */
void CL_Rcon_f(void) {

    char      message[MAX_RCON_MESSAGE];
    netadr_t  to;

    if (!rcon_client_password->string[0]) {
        Com_Printf("You must set 'rconpassword' before issuing an rcon command\n");
        return;
    }

    message[0] = -1;
    message[1] = -1;
    message[2] = -1;
    message[3] = -1;
    message[4] = 0;

    Q_strcat(message, MAX_RCON_MESSAGE, "rcon ");
    Q_strcat(message, MAX_RCON_MESSAGE, rcon_client_password->string);
    Q_strcat(message, MAX_RCON_MESSAGE, " ");

    // https://zerowing.idsoftware.com/bugzilla/show_bug.cgi?id=543
    Q_strcat(message, MAX_RCON_MESSAGE, Cmd_ArgsFromRaw(1));

    if (cls.state >= CA_CONNECTED) {
        to = clc.netchan.remoteAddress;
    } else {

        if (!strlen(rconAddress->string)) {
            Com_Printf("%sWARNING%s: you must either be connected or set the 'rconAddress' "
                       "cvar to issue rcon commands\n", S_COLOR_YELLOW, S_COLOR_WHITE);
            return;
        }

        NET_StringToAdr (rconAddress->string, &to);
        if (to.port == 0) {
            to.port = BigShort (PORT_SERVER);
        }
    }

    NET_SendPacket (NS_CLIENT, strlen(message)+1, message, to);
}

/**
 * CL_SendPureChecksums
 */
void CL_SendPureChecksums(void) {

    const char  *pChecksums;
    char        cMsg[MAX_INFO_VALUE];
    int         i;

    // if we are pure we need to send back a command with our referenced pk3 checksums
    pChecksums = FS_ReferencedPakPureChecksums();

    Com_sprintf(cMsg, sizeof(cMsg), "Yf ");
    Q_strcat(cMsg, sizeof(cMsg), va("%d ", cl.serverId));
    Q_strcat(cMsg, sizeof(cMsg), pChecksums);
    for (i = 0; i < 2; i++) {
        cMsg[i] += 10;
    }
    CL_AddReliableCommand(cMsg);
}

/**
 * CL_ResetPureClientAtServer
 */
void CL_ResetPureClientAtServer(void) {
    if (cls.state >= CA_CONNECTED && cls.state != CA_CINEMATIC) {
        CL_AddReliableCommand("vdr");
    }
}

/**
 * CL_PK3List_f
 */
void CL_OpenedPK3List_f(void) {
    Com_Printf("Opened PK3 names: %s\n", FS_LoadedPakNames());
}

/**
 * CL_PureList_f
 */
void CL_ReferencedPK3List_f(void) {
    Com_Printf("Referenced PK3 names: %s\n", FS_ReferencedPakNames());
}

/**
 * CL_Configstrings_f
 */
void CL_Configstrings_f(void) {

    int i;
    int ofs;

    if (cls.state != CA_ACTIVE) {
        Com_Printf("You are not connected to a server\n");
        return;
    }

    for (i = 0 ; i < MAX_CONFIGSTRINGS ; i++) {
        ofs = cl.gameState.stringOffsets[ i ];
        if (!ofs) {
            continue;
        }
        Com_Printf("%4i: %s\n", i, cl.gameState.stringData + ofs);
    }
}

/**
 * CL_Clientinfo_f
 */
void CL_Clientinfo_f(void) {
    Com_Printf("--------- Client Information ---------\n");
    Com_Printf("State: %i\n", cls.state);
    Com_Printf("Server: %s\n", cls.servername);
    Com_Printf("User info settings:\n");
    Info_Print(Cvar_InfoString(CVAR_USERINFO));
    Com_Printf("--------------------------------------\n");
}

/**
 * CL_DownloadsComplete
 *
 * @description Called when all downloading has been completed
 */
void CL_DownloadsComplete(void) {

    // if we downloaded over HTTP
    if (clc.httpUsed) {
        clc.httpUsed = qfalse;
        CL_HTTP_Stop();
        if (clc.httpDisconnected) {
            if (clc.downloadRestart) {
                FS_Restart(clc.checksumFeed);
                clc.downloadRestart = qfalse;
            }
            clc.httpDisconnected = qfalse;
            CL_Reconnect_f();
            return;
        }
    }

    // if we downloaded files we need to restart the file system
    if (clc.downloadRestart) {
        clc.downloadRestart = qfalse;

        // We possibly downloaded a pak, restart the file system to load it
        FS_Restart(clc.checksumFeed);

        // inform the server so we get new gamestate info
        CL_AddReliableCommand("donedl");

        // by sending the donedl command we request a new gamestate
        // so we don't want to load stuff yet
        return;
    }

    // let the client game init and load data
    cls.state = CA_LOADING;

    // Pump the loop, this may change gamestate!
    Com_EventLoop();

    // if the gamestate was changed by calling Com_EventLoop
    // then we loaded everything already and we don't want to do it again.
    if (cls.state != CA_LOADING) {
        return;
    }

    // starting to load a map so we get out of full screen ui mode
    Cvar_Set("r_uiFullScreen", "0");

    // flush client memory and start loading stuff
    // this will also (re)load the UI
    // if this is a local client then only the client part of the hunk
    // will be cleared, note that this is done after the hunk mark has been set
    CL_FlushMemory();

    // initialize the CGame
    cls.cgameStarted = qtrue;
    CL_InitCGame();

    // set pure checksums
    CL_SendPureChecksums();

    CL_WritePacket();
    CL_WritePacket();
    CL_WritePacket();
}

/**
 * CL_FirstDownload
 */
void CL_FirstDownload(void) {

    char *s;

    if (cl_autoDownload->integer & DLF_ENABLE) {
        // check whether there is a <bspname>.pk3; if so, download, else proceed as normal
        if (!(((int)clc.mapname[0] >= (int)('a') && (int)clc.mapname[0] <= (int)('y')) ||
              ((int)clc.mapname[0] >= (int)('A') && (int)clc.mapname[0] <= (int)('Y')))) {
            clc.downloadList[0] = '\0';
        } else {
            s = strstr(clc.downloadList, va("/%s.pk3@", clc.mapname));
            if (s) {
                // remove stuff after current map
                s = Q_strnchr(s, '@', 2);
                if (s) {
                    s[0] = '\0';
                }

                // remove stuff before current map
                s = Q_strnrchr(clc.downloadList, '@', 2);
                if (s) {
                    memmove(clc.downloadList, s, strlen(s) + 1);
                }
            } else {
                clc.downloadList[0] = '\0';
            }
        }
    }
    CL_NextDownload();
}

/**
 * CL_FirstDownload
 *
 * @description A download completed or failed
 */
void CL_NextDownload(void) {

    char        *s;
    char        *remoteName, *localName;
    qboolean    allowed;

    // one yes is for one download
    allowed = allowautodl;
    allowautodl = qfalse;

    // We are looking to start a download here
    if (*clc.downloadList) {

        s = clc.downloadList;

        // format is:
        // @remotename@localname@remotename@localname, etc.
        if (*s == '@') {
            s++;
        }

        remoteName = s;

        if ((s = strchr(s, '@')) == NULL) {
            CL_DownloadsComplete();
            return;
        }

        if (!allowed) {
            Cvar_Set("com_errorMessage", va("To play on this server, you need the map:\n\n%s\n\n"
                                            "If you trust data from this server and want to try to "
                                            "automatically download the map, press ANY key.\n\n"
                                            "To cancel and disconnect, press ESC.", clc.mapname));

            VM_Call(uivm, UI_SET_ACTIVE_MENU, UIMENU_MAIN);
            clc.dlquerying = qtrue;
            return;
        }

        *s++ = 0;
        localName = s;
        if ((s = strchr(s, '@')) != NULL) {
            *s++ = 0;
        } else {
            s = localName + strlen(localName); // point at the nul byte
        }

        if (!*clc.sv_dlURL) {
            Com_Error(ERR_DROP, "%s[%sWARNING%s] Could not autodownload missing file(s), because the server "
                                "does not have a download URL set \n\nYou can try disabling autodownload or "
                                "searching for the map on an UrT mapsite", S_COLOR_WHITE, S_COLOR_YELLOW,
                                S_COLOR_WHITE);
            return;
        }

        CL_HTTP_BeginDownload(localName, va("%s/%s", clc.sv_dlURL, remoteName));

        clc.downloadRestart = qtrue;

        // move over the rest
        memmove(clc.downloadList, s, strlen(s) + 1);
        return;
    }

    CL_DownloadsComplete();
}

/**
 * CL_InitDownloads
 *
 * @description After receiving a valid game state, we valid the cgame and local
 *              zip files here and determine if we need to download them
 */
void CL_InitDownloads(void) {

    char missingfiles[1024];

    if (!(cl_autoDownload->integer & DLF_ENABLE)) {

        // autodownload is disabled on the client
        // but it's possible that some referenced files on the server are missing
        if (FS_ComparePaks(missingfiles, sizeof(missingfiles), qfalse)) {
         // NOTE TTimo I would rather have that printed as a modal message box
         // but at this point while joining the game we don't know wether we will successfully join or not
         Com_Printf("%sWARNING%s: you are missing some files referenced by the server: %s\n"
                      "You might not be able to join the game. Go to the setting menu to turn "
                      "on autodownload, or get the file elsewhere\n\n",
                      S_COLOR_YELLOW, S_COLOR_WHITE, missingfiles);
        }

    } else if (FS_ComparePaks(clc.downloadList, sizeof(clc.downloadList) , qtrue)) {

        Com_Printf("Need paks: %s\n", clc.downloadList);

        if (*clc.downloadList) {
            // if autodownloading is not enabled on the server
            cls.state = CA_CONNECTED;
            CL_FirstDownload();
            return;
        }

    }

    CL_DownloadsComplete();
}

/**
 * CL_DownloadMenu
 */
void CL_DownloadMenu(int key) {

    clc.dlquerying = qfalse;
    Cvar_Set("com_errorMessage", "");

    if (key == K_ESCAPE) {
        *clc.downloadList = '\0';
        CL_Disconnect(qtrue);
    } else {
        allowautodl = qtrue;
        VM_Call(uivm, UI_SET_ACTIVE_MENU, UIMENU_NONE);
        CL_NextDownload();
    }

}

/**
 * Check whether a client is downloading
 *
 * @author Clearskies
 * @return qtrue is the client is downloading, qfalse otherwise
 */
qboolean CL_IsDownloading(void) {
    return clc.httpUsed;
}

/**
 * CL_CheckForResend
 *
 * @description Resend a connect message if the last one has timed out
 */
void CL_CheckForResend(void) {

    int  port, i;
    char data[ MAX_INFO_STRING + 11 ];
    char *info = &data[9];

    // don't send anything if playing back a demo
    if (clc.demoplaying) {
        return;
    }

    // resend if we haven't gotten a reply yet
    if (cls.state != CA_CONNECTING && cls.state != CA_CHALLENGING) {
        return;
    }

    if (cls.realtime - clc.connectTime < RETRANSMIT_TIMEOUT) {
        return;
    }

    clc.connectTime = cls.realtime;    // for retransmit requests
    clc.connectPacketCount++;

    switch (cls.state) {

        case CA_CONNECTING:
            // requesting a challenge
            NET_OutOfBandPrint(NS_CLIENT, clc.serverAddress, "getchallenge");
            break;

        case CA_CHALLENGING:
            // sending back the challenge
            port = Cvar_VariableValue ("net_qport");

            strcpy(data, "connect ");
            // TTimo: adding " " around the userinfo string to avoid truncated userinfo on the server
            //        (Com_TokenizeString tokenizes around spaces)
            data[8] = '"';

            Q_strncpyz(info, Cvar_InfoString(CVAR_USERINFO), MAX_INFO_STRING);
            Info_SetValueForKey(info, "protocol", va("%i", PROTOCOL_VERSION));
            Info_SetValueForKey(info, "qport", va("%i", port));
            Info_SetValueForKey(info, "challenge", va("%i", clc.challenge));

            i = strlen(info);

            data[ 9 + i ] = '"';
            data[ 10 + i ] = '\0';

            // NOTE: TTimo: don't forget to set the right data length!
            NET_OutOfBandData(NS_CLIENT, clc.serverAddress, (byte *) &data[0], i + 10);

            // the most current userinfo has been sent, so watch for any
            // newer changes to userinfo variables
            cvar_modifiedFlags &= ~CVAR_USERINFO;
            break;

        default:
            Com_Error(ERR_FATAL, "CL_CheckForResend: bad cls.state");
            break;

    }
}

/**
 * CL_DisconnectPacket
 *
 * @description Sometimes the server can drop the client and the netchan based
 *              disconnect can be lost. If the client continues to send packets
 *              to the server, the server will send out of band disconnect packets
 *              to the client so it doesn't have to wait for the full timeout period
 */
void CL_DisconnectPacket(netadr_t from) {

    if (cls.state < CA_AUTHORIZING) {
        return;
    }

    // we left it ourselves, to download a map
    if (clc.httpDisconnected) {
        return;
    }

    // if not from our server, ignore it
    if (!NET_CompareAdr(from, clc.netchan.remoteAddress)) {
        return;
    }

    // if we have received packets within three seconds, ignore it
    // (it might be a malicious spoof)
    if (cls.realtime - clc.lastPacketTime < 3000) {
        return;
    }

    // drop the connection
    Com_Printf("%sERROR%s: server disconnected for unknown reason\n", S_COLOR_RED, S_COLOR_WHITE);
    Cvar_Set("com_errorMessage", va("%sERROR%s: server disconnected for unknown reason\n", S_COLOR_RED, S_COLOR_WHITE));
    CL_Disconnect(qtrue);
}

/**
 * CL_ConnectionlessPacket
 *
 * @description Responses to broadcasts, etc
 */
void CL_ConnectionlessPacket(netadr_t from, msg_t *msg) {

    char *s;
    char *c;
    char other[64];

    MSG_BeginReadingOOB(msg);
    MSG_ReadLong(msg);          // skip the -1

    s = MSG_ReadStringLine(msg);

    Cmd_TokenizeString(s);

    c = Cmd_Argv(0);

    Com_DPrintf("CL packet %s: %s\n", NET_AdrToString(from), c);

    // challenge from the server we are connecting to
    if (!Q_stricmp(c, "challengeResponse")) {
        if (cls.state != CA_CONNECTING) {
            Com_Printf("Unwanted challenge response received: ignored!\n");
        } else {
            // start sending challenge repsonse instead of challenge request packets
            clc.challenge = atoi(Cmd_Argv(1));
            cls.state = CA_CHALLENGING;
            clc.connectPacketCount = 0;
            clc.connectTime = -99999;

            // take this address as the new server address.  This allows
            // a server proxy to hand off connections to multiple servers
            clc.serverAddress = from;
            Com_DPrintf ("challengeResponse: %d\n", clc.challenge);
        }
        return;
    }

    // server connection
    if (!Q_stricmp(c, "connectResponse")) {
        if (cls.state >= CA_CONNECTED) {
            Com_Printf("Dup connect received: ignored!\n");
            return;
        }
        if (cls.state != CA_CHALLENGING) {
            Com_Printf("connectResponse packet while not connecting: ignored\n");
            return;
        }
        if (!NET_CompareBaseAdr(from, clc.serverAddress)) {
            Com_Printf("connectResponse from a different address: ignored\n");
            // it has one buffer
            Q_strncpyz(other, NET_AdrToString(from), sizeof(other));
            Com_Printf("%s should have been %s\n", other, NET_AdrToString(clc.serverAddress));
            return;
        }
        Netchan_Setup (NS_CLIENT, &clc.netchan, from, Cvar_VariableValue("net_qport"));
        cls.state = CA_CONNECTED;
        clc.lastPacketTime = cls.realtime;
        clc.lastPacketSentTime = -9999; // send first packet immediately
        return;
    }

    // server responding to an info broadcast
    if (!Q_stricmp(c, "infoResponse")) {
        CL_ServerInfoPacket(from, msg);
        return;
    }

    // server responding to a get playerlist
    if (!Q_stricmp(c, "statusResponse")) {
        CL_ServerStatusResponse(from, msg);
        return;
    }

    // a disconnect message from the server, which will happen if the server
    // dropped the connection but it is still getting packets from us
    if (!Q_stricmp(c, "disconnect")) {
        CL_DisconnectPacket(from);
        return;
    }

    // echo request from server
    if (!Q_stricmp(c, "echo")) {
        NET_OutOfBandPrint(NS_CLIENT, from, "%s", Cmd_Argv(1));
        return;
    }

    // cd check
    if (!Q_stricmp(c, "keyAuthorize")) {
        // we don't use these now, so dump them on the floor
        return;
    }

    // echo request from server
    if (!Q_stricmp(c, "print")) {
        s = MSG_ReadString(msg);
        Q_strncpyz(clc.serverMessage, s, sizeof(clc.serverMessage));
        Com_Printf("%s", s);
        return;
    }

    // echo request from server
    if (!Q_strncmp(c, "getserversResponse", 18)) {
        CL_ServersResponsePacket(from, msg);
        return;
    }

    #ifdef USE_AUTH
    //@Barbatos @Kalish
    if (strstr(c, "AUTH:CL")) {
        if (uivm) {
            // what it got of the address as a 64-bit vararg
            VM_Call(uivm, UI_AUTHSERVER_PACKET, from.type, (int)from.port);
        }
        return;
    }
    #endif

    Com_DPrintf("Unknown connectionless packet command.\n");
}

/**
 * CL_Leftover
 *
 * @description A packet of the last connection to the server, which goes on
 * sending for up to two seconds after we left.  Its number is far past what
 * the server can have sent since we asked to connect.
 */
static qboolean CL_Leftover(const msg_t *msg) {
    int since = cls.realtime - clc.connectTime;
    if (cls.state != CA_CONNECTED || clc.netchan.remoteAddress.type == NA_LOOPBACK) return qfalse;
    if (since < 0 || since >= 3000) return qfalse;
    return (LittleLong(*(int *)msg->data) & 0x7fffffff) > 16 + since / 8;
}

/**
 * CL_PacketEvent
 *
 * @description A packet has arrived from the main event loop
 */
void CL_PacketEvent(netadr_t from, msg_t *msg) {

    int headerBytes;

    // only the server's own packets keep the connection from timing out,
    // not its telling us that it doesn't know us

    if (msg->cursize >= 4 && *(int *)msg->data == -1) {
        CL_ConnectionlessPacket(from, msg);
        return;
    }

    if (cls.state < CA_CONNECTED) {
        return; // can't be a valid sequenced packet
    }

    if (msg->cursize < 4) {
        Com_Printf("%s: Runt packet\n",NET_AdrToString(from));
        return;
    }

    // packet from server
    if (!NET_CompareAdr(from, clc.netchan.remoteAddress)) {
        Com_DPrintf("%s: sequenced packet without connection\n", NET_AdrToString(from));
        // FIXME: send a client disconnect?
        return;
    }

    if (CL_Leftover(msg)) {
        Com_DPrintf("%s: packet of the last connection\n", NET_AdrToString(from));
        return;
    }

    // the small message after the gamestate doesn't keep it from being read
    clc.netchan.lateFragments = cls.state == CA_CONNECTED;
    if (!CL_Netchan_Process(&clc.netchan, msg)) {
        return; // out of order, duplicated, etc
    }

    // the header is different lengths for reliable and unreliable messages
    headerBytes = msg->readcount;

    // track the last message received so it can be returned in
    // client messages, allowing the server to detect a dropped
    // gamestate
    clc.serverMessageSequence = LittleLong(*(int *)msg->data);

    clc.lastPacketTime = cls.realtime;
    CL_ParseServerMessage(msg);

    //
    // we don't know if it is ok to save a demo message until
    // after we have parsed the frame
    //
    if (clc.demorecording && !clc.demowaiting) {
        CL_WriteDemoMessage(msg, headerBytes);
    }
}

/**
 * CL_CheckPaused
 *
 * @description Check whether client has been paused
 * @return qtrue if the client has been paused, qfalse otherwise
 */
qboolean CL_CheckPaused(void) {
    // if cl_paused->modified is set, the cvar has only been changed in
    // this frame. Keep paused in this frame to ensure the server doesn't
    // lag behind.
    return (cl_paused->integer || cl_paused->modified) ? qtrue : qfalse;
}

/**
 * CL_CheckTimeout
 */
void CL_CheckTimeout(void) {

    if ((!CL_CheckPaused() || !sv_paused->integer) &&
        cls.state >= CA_CONNECTED && cls.state != CA_CINEMATIC &&
        cls.realtime - clc.lastPacketTime > cl_timeout->value * 1000) {
        if (++cl.timeoutcount > 5) {
            Com_Printf("\nServer connection timed out\n");
            CL_Disconnect(qtrue);
            return;
        }
    } else {
        cl.timeoutcount = 0;
    }

}

/**
 * CL_CheckUserinfo
 *
 * @description Check client userinfo
 */
void CL_CheckUserinfo(void) {

    // don't add reliable commands when not yet connected
    if (cls.state < CA_CONNECTED) {
        return;
    }

    // don't overflow the reliable command buffer when paused
    if (CL_CheckPaused()) {
        return;
    }

    // send a reliable userinfo update if needed
    if (cvar_modifiedFlags & CVAR_USERINFO) {
        cvar_modifiedFlags &= ~CVAR_USERINFO;
        CL_AddReliableCommand(va("userinfo \"%s\"", Cvar_InfoString(CVAR_USERINFO)));
    }
}
