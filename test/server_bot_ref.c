/* code/server/sv_bot.c, the reference for src/server/bot_test.zig: its
 * functions and the server's state they use are renamed ref_*, so the Zig
 * (src/server/bot.zig) and the C run side by side in one test binary, each on
 * its own state. */
#define svs ref_svs
#define gvm ref_gvm
#define bot_enable ref_bot_enable
#define bot_maxdebugpolys ref_bot_maxdebugpolys
#define botlib_export ref_botlib_export
#define SV_BotAllocateClient ref_SV_BotAllocateClient
#define SV_BotFreeClient ref_SV_BotFreeClient
#define BotDrawDebugPolygons ref_BotDrawDebugPolygons
#define BotImport_Print ref_BotImport_Print
#define BotImport_Trace ref_BotImport_Trace
#define BotImport_EntityTrace ref_BotImport_EntityTrace
#define BotImport_PointContents ref_BotImport_PointContents
#define BotImport_inPVS ref_BotImport_inPVS
#define BotImport_BSPEntityData ref_BotImport_BSPEntityData
#define BotImport_BSPModelMinsMaxsOrigin ref_BotImport_BSPModelMinsMaxsOrigin
#define BotImport_GetMemory ref_BotImport_GetMemory
#define BotImport_FreeMemory ref_BotImport_FreeMemory
#define BotImport_HunkAlloc ref_BotImport_HunkAlloc
#define BotImport_DebugPolygonCreate ref_BotImport_DebugPolygonCreate
#define BotImport_DebugPolygonShow ref_BotImport_DebugPolygonShow
#define BotImport_DebugPolygonDelete ref_BotImport_DebugPolygonDelete
#define BotImport_DebugLineCreate ref_BotImport_DebugLineCreate
#define BotImport_DebugLineDelete ref_BotImport_DebugLineDelete
#define BotImport_DebugLineShow ref_BotImport_DebugLineShow
#define BotClientCommand ref_BotClientCommand
#define SV_BotFrame ref_SV_BotFrame
#define SV_BotLibSetup ref_SV_BotLibSetup
#define SV_BotLibShutdown ref_SV_BotLibShutdown
#define SV_BotInitCvars ref_SV_BotInitCvars
#define SV_BotInitBotLib ref_SV_BotInitBotLib
#define SV_BotGetConsoleMessage ref_SV_BotGetConsoleMessage
#define SV_BotGetSnapshotEntity ref_SV_BotGetSnapshotEntity
#include "../code/server/sv_bot.c"
