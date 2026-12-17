/* code/client/cl_ui.c, the reference for src/client/ui_test.zig: its
 * functions and the client state they use (cl, clc, cls, uivm, cl_cdkey,
 * cvar_modifiedFlags) are renamed ref_*, so the Zig (src/client/ui.zig)
 * and the C run side by side in one test binary, each on its own state. */
#define cl ref_cl
#define clc ref_clc
#define cls ref_cls
#define uivm ref_uivm
#define cl_cdkey ref_cl_cdkey
#define cvar_modifiedFlags ref_cvar_modifiedFlags
#define GetClientState ref_GetClientState
#define LAN_CachedCount ref_LAN_CachedCount
#define LAN_LoadCachedServers ref_LAN_LoadCachedServers
#define LAN_SaveServersToCache ref_LAN_SaveServersToCache
#define LAN_ResetPings ref_LAN_ResetPings
#define LAN_AddServer ref_LAN_AddServer
#define LAN_RemoveServer ref_LAN_RemoveServer
#define LAN_GetServerCount ref_LAN_GetServerCount
#define LAN_GetServerAddressString ref_LAN_GetServerAddressString
#define LAN_GetServerInfo ref_LAN_GetServerInfo
#define LAN_GetServerPing ref_LAN_GetServerPing
#define LAN_GetServerPtr ref_LAN_GetServerPtr
#define LAN_CompareServers ref_LAN_CompareServers
#define LAN_GetPingQueueCount ref_LAN_GetPingQueueCount
#define LAN_ClearPing ref_LAN_ClearPing
#define LAN_GetPing ref_LAN_GetPing
#define LAN_GetPingInfo ref_LAN_GetPingInfo
#define LAN_MarkServerVisible ref_LAN_MarkServerVisible
#define LAN_ServerIsVisible ref_LAN_ServerIsVisible
#define LAN_UpdateVisiblePings ref_LAN_UpdateVisiblePings
#define LAN_GetServerStatus ref_LAN_GetServerStatus
#define CL_GetGlconfig ref_CL_GetGlconfig
#define CL_GetClipboardData ref_CL_GetClipboardData
#define Key_KeynumToStringBuf ref_Key_KeynumToStringBuf
#define Key_GetBindingBuf ref_Key_GetBindingBuf
#define Key_GetCatcher ref_Key_GetCatcher
#define Key_SetCatcher ref_Key_SetCatcher
#define CLUI_GetCDKey ref_CLUI_GetCDKey
#define CLUI_SetCDKey ref_CLUI_SetCDKey
#define GetConfigString ref_GetConfigString
#define FloatAsInt ref_FloatAsInt
#define CL_UISystemCalls ref_CL_UISystemCalls
#define CL_ShutdownUI ref_CL_ShutdownUI
#define CL_InitUI ref_CL_InitUI
#define UI_usesUniqueCDKey ref_UI_usesUniqueCDKey
#define UI_GameCommand ref_UI_GameCommand
#include "../code/client/cl_ui.c"
