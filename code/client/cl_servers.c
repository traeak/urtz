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

// cl_servers.c  -- the server browser: the master, LAN and status lists, pings
// (was in cl_main.c; src/client/servers.zig replaces it, and this is its
// test's reference)

#include "client.h"
#include <limits.h>

extern cvar_t  *cl_serverStatusResendTime;

ping_t         cl_pinglist[MAX_PINGREQUESTS];

typedef struct serverStatus_s {
    char string[BIG_INFO_STRING];
    netadr_t address;
    int time, startTime;
    qboolean pending;
    qboolean print;
    qboolean retrieved;
} serverStatus_t;

serverStatus_t cl_serverStatusList[MAX_SERVERSTATUSREQUESTS];

/**
 * CL_InitServerInfo
 */
void CL_InitServerInfo(serverInfo_t *server, serverAddress_t *address) {
    server->adr.type  = NA_IP;
    server->adr.ip[0] = address->ip[0];
    server->adr.ip[1] = address->ip[1];
    server->adr.ip[2] = address->ip[2];
    server->adr.ip[3] = address->ip[3];
    server->adr.port  = address->port;
    server->clients = 0;
    server->hostName[0] = '\0';
    server->mapName[0] = '\0';
    server->maxClients = 0;
    server->maxPing = 0;
    server->minPing = 0;
    server->ping = -1;
    server->game[0] = '\0';
    server->gameType = 0;
    server->netType = 0;
    server->auth = 0;
    server->password = 0;
    server->modversion[0] = '\0';
}

#define MAX_SERVERSPERPACKET 256

/*
 * The server list request, kept so that it can go to the next master when
 * one does not answer: CL_GlobalServers_f asks the first master that
 * resolves, and CL_CheckMasters (every frame) asks the next one after
 * MASTER_TIMEOUT msec without a reply.  Only the master asked is listened
 * to, so a slow one cannot add its list on top of the next one's.
 */
#define MASTER_TIMEOUT 2000
static char     masterCommand[1024];
static netadr_t masterAdr[CL_MAX_MASTER_SERVERS];
static int      masterAsked = -1;   // the master asked, or -1
static int      masterAskTime;

/**
 * CL_ServersResponsePacket
 */
void CL_ServersResponsePacket(netadr_t from, msg_t *msg) {

    int              i, count, max, total;
    serverAddress_t  addresses[MAX_SERVERSPERPACKET];
    int              numservers;
    byte*            buffptr;
    byte*            buffend;

    Com_Printf("CL_ServersResponsePacket\n");

    if (masterAsked < 0 || !NET_CompareAdr(from, masterAdr[masterAsked])) {
        Com_Printf("Ignoring a server list from %s: no list was asked of it\n", NET_AdrToString(from));
        return;
    }

    if (cls.numglobalservers == -1) {
        // state to detect lack of servers or lack of response
        cls.numglobalservers = 0;
        cls.numGlobalServerAddresses = 0;
    }

    if (cls.nummplayerservers == -1) {
        cls.nummplayerservers = 0;
    }

    // parse through server response string
    numservers = 0;
    buffptr    = msg->data;
    buffend    = buffptr + msg->cursize;
    while (buffptr + 1 < buffend) {
        // advance to initial token
        do {
            if (*buffptr++ == '\\') {
                break;
            }
        } while (buffptr < buffend);

        if (buffptr >= buffend - 6) {
            break;
        }

        // parse out ip
        addresses[numservers].ip[0] = *buffptr++;
        addresses[numservers].ip[1] = *buffptr++;
        addresses[numservers].ip[2] = *buffptr++;
        addresses[numservers].ip[3] = *buffptr++;

        // parse out port
        addresses[numservers].port = (*buffptr++) << 8;
        addresses[numservers].port += *buffptr++;
        addresses[numservers].port = BigShort(addresses[numservers].port);

        // syntax check
        if (*buffptr != '\\') {
            break;
        }

        Com_DPrintf("server: %d ip: %d.%d.%d.%d:%d\n", numservers,
                                                       addresses[numservers].ip[0],
                                                       addresses[numservers].ip[1],
                                                       addresses[numservers].ip[2],
                                                       addresses[numservers].ip[3],
                                                       addresses[numservers].port);

        numservers++;
        if (numservers >= MAX_SERVERSPERPACKET) {
            break;
        }

        // parse out EOT
        if (buffptr[1] == 'E' && buffptr[2] == 'O' && buffptr[3] == 'T') {
            break;
        }
    }

    if (cls.masterNum == 0) {
        count = cls.numglobalservers;
        max = MAX_GLOBAL_SERVERS;
    } else {
        count = cls.nummplayerservers;
        max = MAX_OTHER_SERVERS;
    }

    for (i = 0; i < numservers && count < max; i++) {
        // build net address
        serverInfo_t *server = (cls.masterNum == 0) ? &cls.globalServers[count] : &cls.mplayerServers[count];

        CL_InitServerInfo(server, &addresses[i]);
        // advance to next slot
        count++;
    }

    // if getting the global list
    if (cls.masterNum == 0) {
        if (cls.numGlobalServerAddresses < MAX_GLOBAL_SERVERS) {
            // if we couldn't store the servers in the main list anymore
            for (; i < numservers && count >= max && cls.numGlobalServerAddresses < MAX_GLOBAL_SERVERS; i++) {
                serverAddress_t *addr;
                // just store the addresses in an additional list
                addr = &cls.globalServerAddresses[cls.numGlobalServerAddresses++];
                addr->ip[0] = addresses[i].ip[0];
                addr->ip[1] = addresses[i].ip[1];
                addr->ip[2] = addresses[i].ip[2];
                addr->ip[3] = addresses[i].ip[3];
                addr->port  = addresses[i].port;
            }
        }
    }

    if (cls.masterNum == 0) {
        cls.numglobalservers = count;
        total = count + cls.numGlobalServerAddresses;
    } else {
        cls.nummplayerservers = count;
        total = count;
    }

    Com_Printf("%d servers parsed (total %d)\n", numservers, total);
}

/**
 * CL_SetServerInfo
 *
 * @description Set server information
 */
static void CL_SetServerInfo(serverInfo_t *server, const char *info, int ping) {
    if (server) {
        if (info) {
            server->clients = atoi(Info_ValueForKey(info, "clients"));
            server->bots = atoi(Info_ValueForKey(info, "bots"));
            Q_strncpyz(server->hostName,Info_ValueForKey(info, "hostname"), MAX_NAME_LENGTH);
            Q_strncpyz(server->mapName, Info_ValueForKey(info, "mapname"), MAX_NAME_LENGTH);
            server->maxClients = atoi(Info_ValueForKey(info, "sv_maxclients"));
            Q_strncpyz(server->game,Info_ValueForKey(info, "game"), MAX_NAME_LENGTH);
            server->gameType = atoi(Info_ValueForKey(info, "gametype"));
            server->netType = atoi(Info_ValueForKey(info, "nettype"));
            server->minPing = atoi(Info_ValueForKey(info, "minping"));
            server->maxPing = atoi(Info_ValueForKey(info, "maxping"));
            server->punkbuster = atoi(Info_ValueForKey(info, "punkbuster"));
            server->auth = atoi(Info_ValueForKey(info, "auth"));
            server->password = atoi(Info_ValueForKey(info, "password"));
            Q_strncpyz(server->modversion, Info_ValueForKey(info, "modversion"), MAX_NAME_LENGTH);
        }
        server->ping = ping;
    }
}

/**
 * CL_SetServerInfoByAddress
 *
 * @description Set server information
 */
static void CL_SetServerInfoByAddress(netadr_t from, const char *info, int ping) {

    int i;

    for (i = 0; i < MAX_OTHER_SERVERS; i++) {
        if (NET_CompareAdr(from, cls.localServers[i].adr)) {
            CL_SetServerInfo(&cls.localServers[i], info, ping);
        }
    }

    for (i = 0; i < MAX_OTHER_SERVERS; i++) {
        if (NET_CompareAdr(from, cls.mplayerServers[i].adr)) {
            CL_SetServerInfo(&cls.mplayerServers[i], info, ping);
        }
    }

    for (i = 0; i < MAX_GLOBAL_SERVERS; i++) {
        if (NET_CompareAdr(from, cls.globalServers[i].adr)) {
            CL_SetServerInfo(&cls.globalServers[i], info, ping);
        }
    }

    for (i = 0; i < MAX_OTHER_SERVERS; i++) {
        if (NET_CompareAdr(from, cls.favoriteServers[i].adr)) {
            CL_SetServerInfo(&cls.favoriteServers[i], info, ping);
        }
    }

}

/**
 * CL_ServerInfoPacket
 */
void CL_ServerInfoPacket(netadr_t from, msg_t *msg) {

    int    i, type;
    char   info[MAX_INFO_STRING];
    char*  str;
    char   *infoString;
    int    prot;

    infoString = MSG_ReadString(msg);

    // if this isn't the correct protocol version, ignore it
    prot = atoi(Info_ValueForKey(infoString, "protocol"));
    if (prot != PROTOCOL_VERSION) {
        Com_DPrintf("Different protocol info packet: %s\n", infoString);
        return;
    }

    // iterate servers waiting for ping response
    for (i = 0; i < MAX_PINGREQUESTS; i++) {

        if (cl_pinglist[i].adr.port && !cl_pinglist[i].time && NET_CompareAdr(from, cl_pinglist[i].adr)) {
            // calc ping time
            cl_pinglist[i].time = cls.realtime - cl_pinglist[i].start + 1;
            Com_DPrintf("ping time %dms from %s\n", cl_pinglist[i].time, NET_AdrToString(from));

            // save of info
            Q_strncpyz(cl_pinglist[i].info, infoString, sizeof(cl_pinglist[i].info));

            // tack on the net type
            // NOTE: make sure these types are in sync with the netnames strings in the UI
            switch (from.type) {
                case NA_BROADCAST:
                case NA_IP:
                    str = "udp";
                    type = 1;
                    break;

                default:
                    str = "???";
                    type = 0;
                    break;
            }

            Info_SetValueForKey(cl_pinglist[i].info, "nettype", va("%d", type));
            CL_SetServerInfoByAddress(from, infoString, cl_pinglist[i].time);
            return;
        }
    }

    // if not just sent a local broadcast or pinging local servers
    if (cls.pingUpdateSource != AS_LOCAL) {
        return;
    }

    for (i = 0 ; i < MAX_OTHER_SERVERS ; i++) {
        // empty slot
        if (cls.localServers[i].adr.port == 0) {
            break;
        }
        // avoid duplicate
        if (NET_CompareAdr(from, cls.localServers[i].adr)) {
            return;
        }
    }

    if (i == MAX_OTHER_SERVERS) {
        Com_DPrintf("MAX_OTHER_SERVERS hit, dropping infoResponse\n");
        return;
    }

    // add this to the list
    cls.numlocalservers = i+1;
    cls.localServers[i].adr = from;
    cls.localServers[i].clients = 0;
    cls.localServers[i].hostName[0] = '\0';
    cls.localServers[i].mapName[0] = '\0';
    cls.localServers[i].maxClients = 0;
    cls.localServers[i].maxPing = 0;
    cls.localServers[i].minPing = 0;
    cls.localServers[i].ping = -1;
    cls.localServers[i].game[0] = '\0';
    cls.localServers[i].gameType = 0;
    cls.localServers[i].netType = from.type;
    cls.localServers[i].punkbuster = 0;
    cls.localServers[i].auth = 0;
    cls.localServers[i].password = 0;
    cls.localServers[i].modversion[0] = '\0';

    Q_strncpyz(info, MSG_ReadString(msg), MAX_INFO_STRING);
    if (strlen(info)) {
        if (info[strlen(info)-1] != '\n') {
            Q_strcat(info, sizeof(info), "\n");
        }
        Com_Printf("%s: %s", NET_AdrToString(from), info);
    }
}

/**
 * CL_GetServerStatus
 *
 * @description Retrieve server status
 */
serverStatus_t *CL_GetServerStatus(netadr_t from) {

    int i, oldest, oldestTime;

    for (i = 0; i < MAX_SERVERSTATUSREQUESTS; i++) {
        if (NET_CompareAdr(from, cl_serverStatusList[i].address)) {
            return &cl_serverStatusList[i];
        }
    }
    for (i = 0; i < MAX_SERVERSTATUSREQUESTS; i++) {
        if (cl_serverStatusList[i].retrieved) {
            return &cl_serverStatusList[i];
        }
    }
    oldest = -1;
    oldestTime = 0;
    for (i = 0; i < MAX_SERVERSTATUSREQUESTS; i++) {
        if (oldest == -1 || cl_serverStatusList[i].startTime < oldestTime) {
            oldest = i;
            oldestTime = cl_serverStatusList[i].startTime;
        }
    }
    return &cl_serverStatusList[oldest];
}

/**
 * CL_ServerStatus
 */
int CL_ServerStatus(char *serverAddress, char *serverStatusString, int maxLen) {

    int             i;
    netadr_t        to;
    serverStatus_t  *serverStatus;

    // if no server address then reset all server status requests
    if (!serverAddress) {
        for (i = 0; i < MAX_SERVERSTATUSREQUESTS; i++) {
            cl_serverStatusList[i].address.port = 0;
            cl_serverStatusList[i].retrieved = qtrue;
        }
        return qfalse;
    }

    // get the address
    if (!NET_StringToAdr(serverAddress, &to)) {
        return qfalse;
    }

    serverStatus = CL_GetServerStatus(to);
    // if no server status string then reset the
    // server status request for this address
    if (!serverStatusString) {
        serverStatus->retrieved = qtrue;
        return qfalse;
    }

    // if this server status request has the same address
    if (NET_CompareAdr(to, serverStatus->address)) {
        // if we recieved an response for this server status request
        if (!serverStatus->pending) {
            Q_strncpyz(serverStatusString, serverStatus->string, maxLen);
            serverStatus->retrieved = qtrue;
            serverStatus->startTime = 0;
            return qtrue;
        }
        // resend the request regularly
        else if (serverStatus->startTime < Com_Milliseconds() - cl_serverStatusResendTime->integer) {
            serverStatus->print = qfalse;
            serverStatus->pending = qtrue;
            serverStatus->retrieved = qfalse;
            serverStatus->time = 0;
            serverStatus->startTime = Com_Milliseconds();
            NET_OutOfBandPrint(NS_CLIENT, to, "getstatus");
            return qfalse;
        }
    }
    // if retrieved
    else if (serverStatus->retrieved) {
        serverStatus->address = to;
        serverStatus->print = qfalse;
        serverStatus->pending = qtrue;
        serverStatus->retrieved = qfalse;
        serverStatus->startTime = Com_Milliseconds();
        serverStatus->time = 0;
        NET_OutOfBandPrint(NS_CLIENT, to, "getstatus");
        return qfalse;
    }
    return qfalse;
}

/**
 * CL_ServerStatusResponse
 */
void CL_ServerStatusResponse(netadr_t from, msg_t *msg) {

    char             *s;
    char             info[MAX_INFO_STRING];
    int              i, l, score, ping;
    int              len;
    serverStatus_t   *serverStatus;

    serverStatus = NULL;
    for (i = 0; i < MAX_SERVERSTATUSREQUESTS; i++) {
        if (NET_CompareAdr(from, cl_serverStatusList[i].address)) {
            serverStatus = &cl_serverStatusList[i];
            break;
        }
    }

    // if we didn't request this server status
    if (!serverStatus) {
        return;
    }

    s = MSG_ReadStringLine(msg);

    len = 0;
    Com_sprintf(&serverStatus->string[len], sizeof(serverStatus->string)-len, "%s", s);

    if (serverStatus->print) {
        Com_Printf("Server settings:\n");
        // print cvars
        while (*s) {
            for (i = 0; i < 2 && *s; i++) {
                if (*s == '\\') {
                    s++;
                }
                l = 0;
                while (*s) {
                    info[l++] = *s++;
                    if (l >= MAX_INFO_STRING - 1 || *s == '\\') {
                        break;
                    }
                }
                info[l] = '\0';
                if (i) {
                    Com_Printf("%s\n", info);
                } else {
                    Com_Printf("%-24s", info);
                }
            }
        }
    }

    len = strlen(serverStatus->string);
    Com_sprintf(&serverStatus->string[len], sizeof(serverStatus->string) - len, "\\");

    if (serverStatus->print) {
        Com_Printf("\nPlayers:\n");
        Com_Printf("num: score: ping: name:\n");
    }

    for (i = 0, s = MSG_ReadStringLine(msg); *s; s = MSG_ReadStringLine(msg), i++) {

        len = strlen(serverStatus->string);
        Com_sprintf(&serverStatus->string[len], sizeof(serverStatus->string)-len, "\\%s", s);

        if (serverStatus->print) {
            score = ping = 0;
            sscanf(s, "%d %d", &score, &ping);
            s = strchr(s, ' ');
            if (s) {
                s = strchr(s + 1, ' ');
            }
            if (s) {
                s++;
            } else {
                s = "unknown";
            }
            Com_Printf("%-2d   %-3d    %-3d   %s\n", i, score, ping, s);
        }
    }

    len = strlen(serverStatus->string);
    Com_sprintf(&serverStatus->string[len], sizeof(serverStatus->string)-len, "\\");

    serverStatus->time = Com_Milliseconds();
    serverStatus->address = from;
    serverStatus->pending = qfalse;
    if (serverStatus->print) {
        serverStatus->retrieved = qtrue;
    }
}

/**
 * CL_LocalServers_f
 */
void CL_LocalServers_f(void) {

    char        *message;
    int         i, j;
    netadr_t    to;

    Com_Printf("Scanning for servers on the local network...\n");

    // reset the list, waiting for response
    cls.numlocalservers = 0;
    cls.pingUpdateSource = AS_LOCAL;

    for (i = 0; i < MAX_OTHER_SERVERS; i++) {
        qboolean b = cls.localServers[i].visible;
        Com_Memset(&cls.localServers[i], 0, sizeof(cls.localServers[i]));
        cls.localServers[i].visible = b;
    }

    Com_Memset(&to, 0, sizeof(to));

    // The 'xxx' in the message is a challenge that will be echoed back
    // by the server.  We don't care about that here, but master servers
    // can use that to prevent spoofed server responses from invalid ip
    message = "\377\377\377\377getinfo xxx";

    // send each message twice in case one is dropped
    for (i = 0 ; i < 2 ; i++) {
        // send a broadcast packet on each server port
        // we support multiple server ports so a single machine
        // can nicely run multiple servers
        for (j = 0 ; j < NUM_SERVER_PORTS ; j++) {
            to.port = BigShort((short)(PORT_SERVER + j));
            to.type = NA_BROADCAST;
            NET_SendPacket(NS_CLIENT, strlen(message), message, to);
        }
    }
}

/**
 * CL_AskMaster
 *
 * Sends the request to the first master from first on that resolves.
 */
static qboolean CL_AskMaster(int first) {

    int i;

    for (i = first; i < CL_MAX_MASTER_SERVERS; i++) {

        if (!cl_masters[i] || !cl_masters[i]->string[0]) {
            continue;
        }

        if (cl_masters[i]->modified || !masterAdr[i].type) {
            cl_masters[i]->modified = qfalse;

            Com_Printf("Resolving %s\n", cl_masters[i]->string);
            if (!NET_StringToAdr(cl_masters[i]->string, &masterAdr[i])) {
                // if the address failed to resolve, clear it so we don't take repeated dns hits
                Com_Printf("Couldn't resolve address: %s\n", cl_masters[i]->string);
                Cvar_Set(cl_masters[i]->name, "");
                cl_masters[i]->modified = qfalse;
                continue;
            }

            masterAdr[i].type = NA_IP;
            if (!strchr(cl_masters[i]->string, ':')) {
                masterAdr[i].port = BigShort(PORT_MASTER);
            }
        }

        Com_Printf("%s resolved to %i.%i.%i.%i:%i\n", cl_masters[i]->string, masterAdr[i].ip[0], masterAdr[i].ip[1],
                                                       masterAdr[i].ip[2], masterAdr[i].ip[3], BigShort(masterAdr[i].port));

        masterAsked = i;
        masterAskTime = cls.realtime;
        NET_OutOfBandPrint(NS_SERVER, masterAdr[i], "%s", masterCommand);
        return qtrue;
    }

    masterAsked = -1;
    return qfalse;
}

/**
 * CL_CheckMasters
 *
 * Asks the next master if the one asked has not answered.
 */
void CL_CheckMasters(void) {

    int waiting;

    if (masterAsked < 0) {
        return;
    }

    waiting = (cls.masterNum == 1) ? cls.nummplayerservers : cls.numglobalservers;
    if (waiting != -1 || cls.realtime - masterAskTime < MASTER_TIMEOUT) {
        return;
    }

    Com_Printf("%s did not answer\n", cl_masters[masterAsked]->string);
    if (!CL_AskMaster(masterAsked + 1)) {
        Com_Printf("No master server answered\n");
    }
}

/**
 * CL_GlobalServers_f
 */
void CL_GlobalServers_f(void) {

    int  j;
    int  count;
    char *buffptr;

    if (Cmd_Argc() < 3) {
        Com_Printf("usage: globalservers <master# 0-1> <protocol> [keywords]\n");
        return;
    }

    cls.masterNum = atoi(Cmd_Argv(1));
    Com_Printf("Requesting servers from the master...\n");

    // reset the list, waiting for response
    // -1 is used to distinguish a "no response"
    if (cls.masterNum == 1) {
        cls.nummplayerservers = -1;
        cls.pingUpdateSource = AS_MPLAYER;
    }
    else {
        cls.numglobalservers = -1;
        cls.pingUpdateSource = AS_GLOBAL;
    }

    Com_sprintf(masterCommand, sizeof(masterCommand), "getservers %s", Cmd_Argv(2));

    // tack on keywords
    count = Cmd_Argc();
    for (j = 3; j < count; j++) {
        Q_strcat(masterCommand, sizeof(masterCommand), " ");
        Q_strcat(masterCommand, sizeof(masterCommand), Cmd_Argv(j));
    }

    // if we are a demo, automatically add a "demo" keyword
    if (Cvar_VariableValue("fs_restrict")) {
        Q_strcat(masterCommand, sizeof(masterCommand), " demo");
    }

    if (!CL_AskMaster(0)) {
        Com_Printf("No master server to ask\n");
    }
}

/**
 * CL_GetPing
 */
void CL_GetPing(int n, char *buf, int buflen, int *pingtime) {

    const char   *str;
    int          tm;
    int          maxPing;

    if (n < 0 || n >= MAX_PINGREQUESTS || !cl_pinglist[n].adr.port) {
        // empty slot
        buf[0]    = '\0';
        *pingtime = 0;
        return;
    }

    str = NET_AdrToString(cl_pinglist[n].adr);
    Q_strncpyz(buf, str, buflen);

    tm = cl_pinglist[n].time;
    if (!tm) {
        // check for timeout
        tm = cls.realtime - cl_pinglist[n].start;
        maxPing = Cvar_VariableIntegerValue("cl_maxPing");
        if (maxPing < 100) {
            maxPing = 100;
        }
        if (tm < maxPing) {
            // not timed out yet
            tm = 0;
        }
    }

    CL_SetServerInfoByAddress(cl_pinglist[n].adr, cl_pinglist[n].info, cl_pinglist[n].time);
    *pingtime = tm;
}

/**
 * CL_GetPingInfo
 */
void CL_GetPingInfo(int n, char *buf, int buflen) {

    if (n < 0 || n >= MAX_PINGREQUESTS || !cl_pinglist[n].adr.port) {
        // empty slot
        if (buflen) {
            buf[0] = '\0';
        }
        return;
    }

    Q_strncpyz(buf, cl_pinglist[n].info, buflen);
}

/**
 * CL_ClearPing
 */
void CL_ClearPing(int n) {
    if (n < 0 || n >= MAX_PINGREQUESTS) {
        return;
    }
    cl_pinglist[n].adr.port = 0;
}

/**
 * CL_GetPingQueueCount
 */
int CL_GetPingQueueCount(void) {

    int        i;
    int        count;
    ping_t*    pingptr;

    count   = 0;
    pingptr = cl_pinglist;

    for (i = 0; i < MAX_PINGREQUESTS; i++, pingptr++) {
        if (pingptr->adr.port) {
            count++;
        }
    }

    return (count);
}

/**
 * CL_GetFreePing
 */
ping_t* CL_GetFreePing(void) {

    ping_t*    pingptr;
    ping_t*    best;
    int        oldest;
    int        i;
    int        time;

    pingptr = cl_pinglist;
    for (i = 0; i < MAX_PINGREQUESTS; i++, pingptr++) {

        // find free ping slot
        if (pingptr->adr.port) {
            if (!pingptr->time) {
                if (cls.realtime - pingptr->start < 500) {
                    // still waiting for response
                    continue;
                }
            } else if (pingptr->time < 500) {
                // results have not been queried
                continue;
            }
        }

        // clear it
        pingptr->adr.port = 0;
        return (pingptr);
    }

    // use oldest entry
    pingptr = cl_pinglist;
    best    = cl_pinglist;
    oldest  = INT_MIN;
    for (i = 0; i < MAX_PINGREQUESTS; i++, pingptr++) {
        // scan for oldest
        time = cls.realtime - pingptr->start;
        if (time > oldest) {
            oldest = time;
            best   = pingptr;
        }
    }

    return (best);
}

/**
 * CL_Ping_f
 *
 * @description Ping a remote host
 */
void CL_Ping_f(void) {

    netadr_t    to;
    ping_t      *pingptr;
    char        *server;

    if (Cmd_Argc() != 2) {
        Com_Printf("Usage: ping <server>\n");
        return;
    }

    Com_Memset(&to, 0, sizeof(netadr_t));

    server = Cmd_Argv(1);

    if (!NET_StringToAdr(server, &to)) {
        return;
    }

    pingptr = CL_GetFreePing();

    memcpy(&pingptr->adr, &to, sizeof (netadr_t));
    pingptr->start = cls.realtime;
    pingptr->time  = 0;

    CL_SetServerInfoByAddress(pingptr->adr, NULL, 0);

    NET_OutOfBandPrint(NS_CLIENT, to, "getinfo xxx");
}

/**
 * CL_UpdateVisiblePings_f
 */
qboolean CL_UpdateVisiblePings_f(int source) {

    int       slots, i;
    char      buff[MAX_STRING_CHARS];
    int       pingTime;
    int       max;
    qboolean  status = qfalse;

    if (source < 0 || source > AS_FAVORITES) {
        return qfalse;
    }

    cls.pingUpdateSource = source;

    slots = CL_GetPingQueueCount();
    if (slots < MAX_PINGREQUESTS) {
        serverInfo_t *server = NULL;

        max = (source == AS_GLOBAL) ? MAX_GLOBAL_SERVERS : MAX_OTHER_SERVERS;
        switch (source) {
            case AS_LOCAL :
                server = &cls.localServers[0];
                max = cls.numlocalservers;
                break;
            case AS_MPLAYER :
                server = &cls.mplayerServers[0];
                max = cls.nummplayerservers;
                break;
            case AS_GLOBAL :
                server = &cls.globalServers[0];
                max = cls.numglobalservers;
                break;
            case AS_FAVORITES :
                server = &cls.favoriteServers[0];
                max = cls.numfavoriteservers;
                break;
        }

        for (i = 0; i < max; i++) {
            if (server[i].visible) {
                if (server[i].ping == -1) {
                    int j;

                    if (slots >= MAX_PINGREQUESTS) {
                        break;
                    }
                    for (j = 0; j < MAX_PINGREQUESTS; j++) {
                        if (!cl_pinglist[j].adr.port) {
                            continue;
                        }
                        if (NET_CompareAdr(cl_pinglist[j].adr, server[i].adr)) {
                            // already on the list
                            break;
                        }
                    }
                    if (j >= MAX_PINGREQUESTS) {
                        status = qtrue;
                        for (j = 0; j < MAX_PINGREQUESTS; j++) {
                            if (!cl_pinglist[j].adr.port) {
                                break;
                            }
                        }
                        memcpy(&cl_pinglist[j].adr, &server[i].adr, sizeof(netadr_t));
                        cl_pinglist[j].start = cls.realtime;
                        cl_pinglist[j].time = 0;
                        NET_OutOfBandPrint(NS_CLIENT, cl_pinglist[j].adr, "getinfo xxx");
                        slots++;
                    }
                }
                // if the server has a ping higher than cl_maxPing or
                // the ping packet got lost
                else if (server[i].ping == 0) {
                    // if we are updating global servers
                    if (source == AS_GLOBAL) {
                        //
                        if (cls.numGlobalServerAddresses > 0) {
                            // overwrite this server with one from the additional global servers
                            cls.numGlobalServerAddresses--;
                            CL_InitServerInfo(&server[i], &cls.globalServerAddresses[cls.numGlobalServerAddresses]);
                            // NOTE: the server[i].visible flag stays untouched
                        }
                    }
                }
            }
        }
    }

    if (slots) {
        status = qtrue;
    }

    for (i = 0; i < MAX_PINGREQUESTS; i++) {
        if (!cl_pinglist[i].adr.port) {
            continue;
        }
        CL_GetPing(i, buff, MAX_STRING_CHARS, &pingTime);
        if (pingTime != 0) {
            CL_ClearPing(i);
            status = qtrue;
        }
    }

    return status;
}

/**
 * CL_ServerStatus_f
 */
void CL_ServerStatus_f(void) {

    netadr_t        to;
    char            *server;
    serverStatus_t  *serverStatus;

    Com_Memset(&to, 0, sizeof(netadr_t));

    if (Cmd_Argc() != 2) {
        if (cls.state != CA_ACTIVE || clc.demoplaying) {
            Com_Printf("You are not connected to a server\n");
            Com_Printf("Usage: serverstatus [<server>]\n");
            return;
        }
        server = cls.servername;
    }
    else {
        server = Cmd_Argv(1);
    }

    if (!NET_StringToAdr(server, &to)) {
        return;
    }

    NET_OutOfBandPrint(NS_CLIENT, to, "getstatus");

    serverStatus = CL_GetServerStatus(to);
    serverStatus->address = to;
    serverStatus->print = qtrue;
    serverStatus->pending = qtrue;
}

/**
 * CL_ShowIP_f
 */
void CL_ShowIP_f(void) {
    Sys_ShowIP();
}

/**
 * CL_CDKeyValidate
 */
qboolean CL_CDKeyValidate(const char *key, const char *checksum) {

    char    ch;
    byte    sum;
    char    chs[3];
    int     i, len;

    len = strlen(key);
    if (len != CDKEY_LEN) {
        return qfalse;
    }

    if(checksum && strlen(checksum) != CDCHKSUM_LEN) {
        return qfalse;
    }

    sum = 0;
    // for loop gets rid of conditional assignment warning
    for (i = 0; i < len; i++) {
        ch = *key++;
        if (ch>='a' && ch<='z') {
            ch -= 32;
        }
        switch(ch) {
        case '2':
        case '3':
        case '7':
        case 'A':
        case 'B':
        case 'C':
        case 'D':
        case 'G':
        case 'H':
        case 'J':
        case 'L':
        case 'P':
        case 'R':
        case 'S':
        case 'T':
        case 'W':
            sum += ch;
            continue;
        default:
            return qfalse;
        }
    }

    sprintf(chs, "%02x", sum);

    if (checksum && !Q_stricmp(chs, checksum)) {
        return qtrue;
    }

    if (!checksum) {
        return qtrue;
    }

    return qfalse;
}
