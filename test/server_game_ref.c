/* code/server/sv_game.c, the reference for src/server/game_test.zig: its
 * functions and the server's state they use are renamed ref_*, so the Zig
 * (src/server/game.zig) and the C run side by side in one test binary, each on
 * its own state. */
#define sv ref_sv
#define svs ref_svs
#define gvm ref_gvm
#define bot_enable ref_bot_enable
#define sv_maxclients ref_sv_maxclients
#define sv_master ref_sv_master
#define botlib_export ref_botlib_export
#define SV_NumForGentity ref_SV_NumForGentity
#define SV_GentityNum ref_SV_GentityNum
#define SV_GameClientNum ref_SV_GameClientNum
#define SV_SvEntityForGentity ref_SV_SvEntityForGentity
#define SV_GEntityForSvEntity ref_SV_GEntityForSvEntity
#define SV_GameSendServerCommand ref_SV_GameSendServerCommand
#define SV_GameDropClient ref_SV_GameDropClient
#define SV_Auth_GameDropClient ref_SV_Auth_GameDropClient
#define SV_SetBrushModel ref_SV_SetBrushModel
#define SV_inPVS ref_SV_inPVS
#define SV_inPVSIgnorePortals ref_SV_inPVSIgnorePortals
#define SV_AdjustAreaPortalState ref_SV_AdjustAreaPortalState
#define SV_EntityContact ref_SV_EntityContact
#define SV_GetServerinfo ref_SV_GetServerinfo
#define SV_LocateGameData ref_SV_LocateGameData
#define SV_GetUsercmd ref_SV_GetUsercmd
#define SV_GameSystemCalls ref_SV_GameSystemCalls
#define SV_ShutdownGameProgs ref_SV_ShutdownGameProgs
#define SV_RestartGameProgs ref_SV_RestartGameProgs
#define SV_InitGameProgs ref_SV_InitGameProgs
#define SV_GameCommand ref_SV_GameCommand
#include "../code/server/sv_game.c"
