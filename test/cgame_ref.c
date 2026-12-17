/* code/client/cl_cgame.c, the reference for src/client/cgame_test.zig: its
 * functions and the client state they use (cl, clc, cls, cgvm) are renamed
 * ref_*, so the Zig (src/client/cgame.zig) and the C run side by side in
 * one test binary, each on its own state. */
#define cl ref_cl
#define clc ref_clc
#define cls ref_cls
#define cgvm ref_cgvm
#define CL_GetGameState ref_CL_GetGameState
#define CL_GetGlconfig ref_CL_GetGlconfig
#define CL_GetUserCmd ref_CL_GetUserCmd
#define CL_GetCurrentCmdNumber ref_CL_GetCurrentCmdNumber
#define CL_GetParseEntityState ref_CL_GetParseEntityState
#define CL_GetCurrentSnapshotNumber ref_CL_GetCurrentSnapshotNumber
#define CL_GetSnapshot ref_CL_GetSnapshot
#define CL_SetUserCmdValue ref_CL_SetUserCmdValue
#define CL_AddCgameCommand ref_CL_AddCgameCommand
#define CL_CgameError ref_CL_CgameError
#define CL_ConfigstringModified ref_CL_ConfigstringModified
#define CL_SkinToChatColour ref_CL_SkinToChatColour
#define CL_GetServerCommand ref_CL_GetServerCommand
#define CL_CM_LoadMap ref_CL_CM_LoadMap
#define CL_ShutdownCGame ref_CL_ShutdownCGame
#define CL_PC_SourceFileAndLine ref_CL_PC_SourceFileAndLine
#define CL_CgameSystemCalls ref_CL_CgameSystemCalls
#define CL_InitCGame ref_CL_InitCGame
#define CL_GameCommand ref_CL_GameCommand
#define CL_CGameRendering ref_CL_CGameRendering
#define CL_AdjustTimeDelta ref_CL_AdjustTimeDelta
#define CL_FirstSnapshot ref_CL_FirstSnapshot
#define CL_SetCGameTime ref_CL_SetCGameTime
#include "../code/client/cl_cgame.c"
