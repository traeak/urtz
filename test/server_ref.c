/* code/server/sv_net_chan.c, sv_snapshot.c and sv_world.c (REF_FILE, one at a
 * time), the reference for src/server/server_test.zig: their functions and
 * the server's state (sv, svs) are renamed ref_*, so the Zig (src/server)
 * and the C run side by side in one test binary, each on its own state. */
#define sv ref_sv
#define svs ref_svs
#define SV_Netchan_Encode ref_SV_Netchan_Encode
#define SV_Netchan_Decode ref_SV_Netchan_Decode
#define SV_Netchan_TransmitNextFragment ref_SV_Netchan_TransmitNextFragment
#define SV_Netchan_Transmit ref_SV_Netchan_Transmit
#define SV_Netchan_Process ref_SV_Netchan_Process
#define SV_UpdateServerCommandsToClient ref_SV_UpdateServerCommandsToClient
#define SV_SendMessageToClient ref_SV_SendMessageToClient
#define SV_SendClientSnapshot ref_SV_SendClientSnapshot
#define SV_SendClientMessages ref_SV_SendClientMessages
#define SV_CheckClientUserinfoTimer ref_SV_CheckClientUserinfoTimer
#define SV_ClipHandleForEntity ref_SV_ClipHandleForEntity
#define SV_SectorList_f ref_SV_SectorList_f
#define SV_CreateworldSector ref_SV_CreateworldSector
#define SV_ClearWorld ref_SV_ClearWorld
#define SV_UnlinkEntity ref_SV_UnlinkEntity
#define SV_LinkEntity ref_SV_LinkEntity
#define SV_AreaEntities ref_SV_AreaEntities
#define SV_AreaEntities_r ref_SV_AreaEntities_r
#define SV_ClipToEntity ref_SV_ClipToEntity
#define SV_ClipMoveToEntities ref_SV_ClipMoveToEntities
#define SV_Trace ref_SV_Trace
#define SV_PointContents ref_SV_PointContents
#define sv_worldSectors ref_sv_worldSectors
#define sv_numworldSectors ref_sv_numworldSectors
#include REF_FILE
