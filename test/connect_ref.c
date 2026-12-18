/* code/client/cl_connect.c as the reference for src/client/connect_test.zig:
 * its functions and the client state renamed ref_*, so that the Zig's own
 * (the C names) link beside them. */
#define cl ref_cl
#define clc ref_clc
#define cls ref_cls
#define CL_AddReliableCommand ref_CL_AddReliableCommand
#define CL_MapLoading ref_CL_MapLoading
#define CL_ClearState ref_CL_ClearState
#define CL_UpdateGUID ref_CL_UpdateGUID
#define CL_Disconnect ref_CL_Disconnect
#define CL_ForwardCommandToServer ref_CL_ForwardCommandToServer
#define CL_ForwardToServer_f ref_CL_ForwardToServer_f
#define CL_Disconnect_f ref_CL_Disconnect_f
#define CL_Reconnect_f ref_CL_Reconnect_f
#define CL_Connect_f ref_CL_Connect_f
#define CL_Rcon_f ref_CL_Rcon_f
#define CL_SendPureChecksums ref_CL_SendPureChecksums
#define CL_ResetPureClientAtServer ref_CL_ResetPureClientAtServer
#define CL_OpenedPK3List_f ref_CL_OpenedPK3List_f
#define CL_ReferencedPK3List_f ref_CL_ReferencedPK3List_f
#define CL_Configstrings_f ref_CL_Configstrings_f
#define CL_Clientinfo_f ref_CL_Clientinfo_f
#define CL_DownloadsComplete ref_CL_DownloadsComplete
#define CL_FirstDownload ref_CL_FirstDownload
#define CL_NextDownload ref_CL_NextDownload
#define CL_InitDownloads ref_CL_InitDownloads
#define CL_DownloadMenu ref_CL_DownloadMenu
#define CL_IsDownloading ref_CL_IsDownloading
#define CL_CheckForResend ref_CL_CheckForResend
#define CL_DisconnectPacket ref_CL_DisconnectPacket
#define CL_ConnectionlessPacket ref_CL_ConnectionlessPacket
#define CL_PacketEvent ref_CL_PacketEvent
#define CL_CheckPaused ref_CL_CheckPaused
#define CL_CheckTimeout ref_CL_CheckTimeout
#define CL_CheckUserinfo ref_CL_CheckUserinfo
#include "../code/client/cl_connect.c"

void ref_conn_reset(void) { allowautodl = qfalse; }
