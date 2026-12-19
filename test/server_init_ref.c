/* code/server/sv_init.c, the reference for src/server/init_test.zig: its
 * functions and the server's state (sv, svs, gvm) are renamed ref_*, so the Zig
 * (src/server/init.zig) and the C run side by side in one test binary, each on
 * its own state. */
#define sv ref_sv
#define svs ref_svs
#define gvm ref_gvm
#define SV_UpdateConfigstrings ref_SV_UpdateConfigstrings
#define SV_SetConfigstring ref_SV_SetConfigstring
#define SV_GetConfigstring ref_SV_GetConfigstring
#define SV_SetUserinfo ref_SV_SetUserinfo
#define SV_GetUserinfo ref_SV_GetUserinfo
#define SV_CreateBaseline ref_SV_CreateBaseline
#define SV_BoundMaxClients ref_SV_BoundMaxClients
#define SV_Startup ref_SV_Startup
#define SV_ChangeMaxClients ref_SV_ChangeMaxClients
#define SV_ClearServer ref_SV_ClearServer
#define SV_TouchCGame ref_SV_TouchCGame
#define TextEncode6Bit ref_TextEncode6Bit
#define SV_MakeCompressedPureList ref_SV_MakeCompressedPureList
#define SV_SpawnServer ref_SV_SpawnServer
#define SV_Init ref_SV_Init
#define SV_FinalMessage ref_SV_FinalMessage
#define SV_Shutdown ref_SV_Shutdown
#include "../code/server/sv_init.c"
