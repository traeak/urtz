/* code/server/sv_client.c, the reference for src/server/client_test.zig: its
 * functions and the server's state (sv, svs) are renamed ref_*, so the Zig
 * (src/server/client.zig) and the C run side by side in one test binary, each
 * on its own state. */
#define sv ref_sv
#define svs ref_svs
#define SV_ClearClient ref_SV_ClearClient
#define SV_GetChallenge ref_SV_GetChallenge
#define SV_AuthorizeIpPacket ref_SV_AuthorizeIpPacket
#define SV_ApproveGuid ref_SV_ApproveGuid
#define SV_DirectConnect ref_SV_DirectConnect
#define SV_DropClient ref_SV_DropClient
#define SV_Auth_DropClient ref_SV_Auth_DropClient
#define SV_SendClientGameState ref_SV_SendClientGameState
#define SV_ClientEnterWorld ref_SV_ClientEnterWorld
#define SV_StopDownload_f ref_SV_StopDownload_f
#define SV_DoneDownload_f ref_SV_DoneDownload_f
#define SV_NextDownload_f ref_SV_NextDownload_f
#define SV_BeginDownload_f ref_SV_BeginDownload_f
#define SV_WriteDownloadToClient ref_SV_WriteDownloadToClient
#define SV_UserinfoChanged ref_SV_UserinfoChanged
#define SV_UpdateUserinfo_f ref_SV_UpdateUserinfo_f
#define SV_ExecuteClientCommand ref_SV_ExecuteClientCommand
#define SV_GhostThink ref_SV_GhostThink
#define SV_ClientThink ref_SV_ClientThink
#define SV_ExecuteClientMessage ref_SV_ExecuteClientMessage
#include "../code/server/sv_client.c"
