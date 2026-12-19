/* code/unix/unix_shared.c and linux_signals.c, the reference for
 * src/sys/unix_test.zig: their functions are renamed ref_*, so the Zig
 * (src/sys/unix.zig) and the C run side by side in one test binary. */
#define Sys_Milliseconds ref_Sys_Milliseconds
#define Sys_XTimeToSysTime ref_Sys_XTimeToSysTime
#define fastftol ref_fastftol
#define Sys_SnapVector ref_Sys_SnapVector
#define Sys_Mkdir ref_Sys_Mkdir
#define strlwr ref_strlwr
#define Sys_RandomBytes ref_Sys_RandomBytes
#define Sys_ListFilteredFiles ref_Sys_ListFilteredFiles
#define Sys_ListFiles ref_Sys_ListFiles
#define Sys_FreeFileList ref_Sys_FreeFileList
#define Sys_Cwd ref_Sys_Cwd
#define Sys_SetDefaultCDPath ref_Sys_SetDefaultCDPath
#define Sys_DefaultCDPath ref_Sys_DefaultCDPath
#define Sys_SetDefaultInstallPath ref_Sys_SetDefaultInstallPath
#define Sys_DefaultInstallPath ref_Sys_DefaultInstallPath
#define Sys_SetDefaultHomePath ref_Sys_SetDefaultHomePath
#define Sys_DefaultHomePath ref_Sys_DefaultHomePath
#define Sys_GetProcessorId ref_Sys_GetProcessorId
#define Sys_ShowConsole ref_Sys_ShowConsole
#define Sys_GetCurrentUser ref_Sys_GetCurrentUser
#define Sys_ProcessorCount ref_Sys_ProcessorCount
#define InitSig ref_InitSig
#include "../code/unix/unix_shared.c"
cvar_t *in_subframe; /* (Sys_XTimeToSysTime isn't tested: nothing calls it) */
#include "../code/unix/linux_signals.c"
