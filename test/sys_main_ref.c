/* code/unix/unix_main.c, the reference for src/sys/unix_main_test.zig: what it
 * defines is renamed ref_*, so the Zig (src/sys/unix_main.zig, terminal.zig,
 * events.zig) and the C run side by side in one test binary. */
#define Sys_DoStartProcess ref_Sys_DoStartProcess
#define Sys_LowPhysicalMemory ref_Sys_LowPhysicalMemory
#define Sys_FunctionCmp ref_Sys_FunctionCmp
#define Sys_FunctionCheckSum ref_Sys_FunctionCheckSum
#define Sys_MonkeyShouldBeSpanked ref_Sys_MonkeyShouldBeSpanked
#define Sys_BeginProfiling ref_Sys_BeginProfiling
#define Sys_In_Restart_f ref_Sys_In_Restart_f
#define tty_FlushIn ref_tty_FlushIn
#define tty_Back ref_tty_Back
#define tty_Hide ref_tty_Hide
#define tty_Show ref_tty_Show
#define Sys_ConsoleInputShutdown ref_Sys_ConsoleInputShutdown
#define Hist_Add ref_Hist_Add
#define Hist_Prev ref_Hist_Prev
#define Hist_Next ref_Hist_Next
#define Sys_Exit ref_Sys_Exit
#define Sys_Quit ref_Sys_Quit
#define Sys_DetectAltivec ref_Sys_DetectAltivec
#define Sys_Init ref_Sys_Init
#define Sys_Error ref_Sys_Error
#define Sys_Warn ref_Sys_Warn
#define Sys_FileTime ref_Sys_FileTime
#define floating_point_exception_handler ref_floating_point_exception_handler
#define Sys_ConsoleInputInit ref_Sys_ConsoleInputInit
#define Sys_ConsoleInput ref_Sys_ConsoleInput
#define do_dlerror ref_do_dlerror
#define Sys_UnloadDll ref_Sys_UnloadDll
#define Sys_LoadDll ref_Sys_LoadDll
#define Sys_InitStreamThread ref_Sys_InitStreamThread
#define Sys_ShutdownStreamThread ref_Sys_ShutdownStreamThread
#define Sys_BeginStreamedFile ref_Sys_BeginStreamedFile
#define Sys_EndStreamedFile ref_Sys_EndStreamedFile
#define Sys_StreamedRead ref_Sys_StreamedRead
#define Sys_StreamSeek ref_Sys_StreamSeek
#define Sys_StreamThread ref_Sys_StreamThread
#define Sys_QueEvent ref_Sys_QueEvent
#define Sys_GetEvent ref_Sys_GetEvent
#define Sys_CheckCD ref_Sys_CheckCD
#define Sys_AppActivate ref_Sys_AppActivate
#define Sys_GetClipboardData ref_Sys_GetClipboardData
#define Sys_ANSIColorify ref_Sys_ANSIColorify
#define Sys_Print ref_Sys_Print
#define Sys_ConfigureFPU ref_Sys_ConfigureFPU
#define Sys_PrintBinVersion ref_Sys_PrintBinVersion
#define Sys_BinName ref_Sys_BinName
#define Sys_ParseArgs ref_Sys_ParseArgs
#define Sys_SetEnv ref_Sys_SetEnv
#define Sys_StripAppBundle ref_Sys_StripAppBundle
#define stdin_active ref_stdin_active
#define sys_frame_time ref_sys_frame_time
#define eventQue ref_eventQue
#define eventHead ref_eventHead
#define eventTail ref_eventTail
#define sys_packetReceived ref_sys_packetReceived
#define main ref_main
#define SYS_APP_BUNDLE 1 /* (macOS only otherwise) */
#include <stdio.h>
#include <unistd.h>
FILE *sim_popen(const char *, const char *); int sim_pclose(FILE *), sim_access(const char *, int);
#define popen sim_popen
#define pclose sim_pclose
#define access sim_access
#include "../code/unix/unix_main.c"
