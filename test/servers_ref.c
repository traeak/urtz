/* code/client/cl_servers.c as the reference for src/client/servers_test.zig:
 * its functions, globals and the client state renamed ref_*, so that the
 * Zig's own (the C names) link beside them. */
#define clc ref_clc
#define cls ref_cls
#define cl_masters ref_cl_masters
#define cl_pinglist ref_cl_pinglist
#define cl_serverStatusList ref_cl_serverStatusList
#define CL_InitServerInfo ref_CL_InitServerInfo
#define CL_ServersResponsePacket ref_CL_ServersResponsePacket
#define CL_SetServerInfo ref_CL_SetServerInfo
#define CL_SetServerInfoByAddress ref_CL_SetServerInfoByAddress
#define CL_ServerInfoPacket ref_CL_ServerInfoPacket
#define CL_GetServerStatus ref_CL_GetServerStatus
#define CL_ServerStatus ref_CL_ServerStatus
#define CL_ServerStatusResponse ref_CL_ServerStatusResponse
#define CL_LocalServers_f ref_CL_LocalServers_f
#define CL_AskMaster ref_CL_AskMaster
#define CL_CheckMasters ref_CL_CheckMasters
#define CL_GlobalServers_f ref_CL_GlobalServers_f
#define CL_GetPing ref_CL_GetPing
#define CL_GetPingInfo ref_CL_GetPingInfo
#define CL_ClearPing ref_CL_ClearPing
#define CL_GetPingQueueCount ref_CL_GetPingQueueCount
#define CL_GetFreePing ref_CL_GetFreePing
#define CL_Ping_f ref_CL_Ping_f
#define CL_UpdateVisiblePings_f ref_CL_UpdateVisiblePings_f
#define CL_ServerStatus_f ref_CL_ServerStatus_f
#define CL_ShowIP_f ref_CL_ShowIP_f
#define CL_CDKeyValidate ref_CL_CDKeyValidate
#include "../code/client/cl_servers.c"

void *ref_srv_pings(int *size) { *size = sizeof(cl_pinglist); return cl_pinglist; }
void *ref_srv_statuses(int *size) { *size = sizeof(cl_serverStatusList); return cl_serverStatusList; }
void ref_srv_reset(void) {
	memset(cl_pinglist, 0, sizeof(cl_pinglist));
	memset(cl_serverStatusList, 0, sizeof(cl_serverStatusList));
	memset(masterCommand, 0, sizeof(masterCommand));
	memset(masterAdr, 0, sizeof(masterAdr));
	masterAsked = -1;
	masterAskTime = 0;
}
/* in src/client/servers.zig's order */
void ref_srv_masters(byte *out) {
	memcpy(out, masterCommand, 1024); out += 1024;
	memcpy(out, masterAdr, sizeof(masterAdr)); out += sizeof(masterAdr);
	memcpy(out, &masterAsked, 4);
	memcpy(out + 4, &masterAskTime, 4);
}
int ref_srv_asked(netadr_t *adr) { if (masterAsked >= 0) *adr = masterAdr[masterAsked]; return masterAsked; }
