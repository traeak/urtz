/* code/win32/win_sys.c, the reference for src/sys/windows_test.zig: what it
 * defines is renamed ref_*, so the Zig (src/sys/windows.zig, windows_main.zig,
 * windows_console.zig, events.zig) and the C run side by side in one test
 * binary.  Some of Windows is made up in test/sys_win_stubs.c. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>
#include <shlobj.h>
#include <stdlib.h>
void sim_exit(int) __attribute__((noreturn));
unsigned WINAPI sim_timeBeginPeriod(unsigned); DWORD WINAPI sim_GetModuleFileNameA(HMODULE, char *, DWORD); BOOL WINAPI sim_GetUserNameA(char *, DWORD *); HRESULT WINAPI sim_SHGetFolderPathA(HWND, int, HANDLE, DWORD, char *); BOOL WINAPI sim_GlobalMemoryStatusEx(MEMORYSTATUSEX *); void WINAPI sim_OutputDebugStringA(const char *);
int WINAPI sim_MessageBoxA(HWND, const char *, const char *, UINT); BOOL WINAPI sim_OpenClipboard(HWND), WINAPI sim_CloseClipboard(void); HANDLE WINAPI sim_GetClipboardData(UINT); void *WINAPI sim_GlobalLock(HANDLE); BOOL WINAPI sim_GlobalUnlock(HANDLE);
#define Sys_Milliseconds_QPC ref_Sys_Milliseconds_QPC
#define Sys_SnapVector ref_Sys_SnapVector
#define Sys_RandomBytes ref_Sys_RandomBytes
#define Sys_GetCurrentUser ref_Sys_GetCurrentUser
#define Sys_GetClipboardData ref_Sys_GetClipboardData
#define Sys_LowPhysicalMemory ref_Sys_LowPhysicalMemory
#define Sys_ProcessorCount ref_Sys_ProcessorCount
#define Sys_GetProcessorId ref_Sys_GetProcessorId
#define Sys_MonkeyShouldBeSpanked ref_Sys_MonkeyShouldBeSpanked
#define Sys_DetectAltivec ref_Sys_DetectAltivec
#define Sys_SetEnv ref_Sys_SetEnv
#define Sys_BeginProfiling ref_Sys_BeginProfiling
#define do_dlerror ref_do_dlerror
#define InitSig ref_InitSig
#define Sys_CheckCD ref_Sys_CheckCD
#define Sys_ShowConsole ref_Sys_ShowConsole
#define Sys_DisplaySystemConsole ref_Sys_DisplaySystemConsole
#define Sys_SetErrorText ref_Sys_SetErrorText
#define Sys_InitStreamThread ref_Sys_InitStreamThread
#define Sys_ShutdownStreamThread ref_Sys_ShutdownStreamThread
#define Sys_BeginStreamedFile ref_Sys_BeginStreamedFile
#define Sys_EndStreamedFile ref_Sys_EndStreamedFile
#define Sys_StreamedRead ref_Sys_StreamedRead
#define Sys_StreamSeek ref_Sys_StreamSeek
#define Sys_Mkdir ref_Sys_Mkdir
#define Sys_Cwd ref_Sys_Cwd
#define Sys_SetDefaultCDPath ref_Sys_SetDefaultCDPath
#define Sys_DefaultCDPath ref_Sys_DefaultCDPath
#define Sys_SetDefaultInstallPath ref_Sys_SetDefaultInstallPath
#define Sys_DefaultInstallPath ref_Sys_DefaultInstallPath
#define Sys_SetDefaultHomePath ref_Sys_SetDefaultHomePath
#define Sys_DefaultHomePath ref_Sys_DefaultHomePath
#define Sys_ListFilteredFiles ref_Sys_ListFilteredFiles
#define Sys_ListFiles ref_Sys_ListFiles
#define Sys_FreeFileList ref_Sys_FreeFileList
#define Sys_LoadDll ref_Sys_LoadDll
#define Sys_UnloadDll ref_Sys_UnloadDll
#define Sys_ReadLine ref_Sys_ReadLine
#define Sys_ConsoleThread ref_Sys_ConsoleThread
#define Sys_ConsoleInputInit ref_Sys_ConsoleInputInit
#define Sys_ConsoleInput ref_Sys_ConsoleInput
#define Sys_Print ref_Sys_Print
#define Sys_Exit ref_Sys_Exit
#define Sys_Error ref_Sys_Error
#define Sys_Quit ref_Sys_Quit
#define Sys_QueEvent ref_Sys_QueEvent
#define Sys_GetEvent ref_Sys_GetEvent
#define Sys_In_Restart_f ref_Sys_In_Restart_f
#define Sys_Init ref_Sys_Init
#define Sys_Milliseconds ref_Sys_Milliseconds
#define Sys_GetTimeStamp ref_Sys_GetTimeStamp
#define sys_timeBase ref_sys_timeBase
#define main ref_main
#undef exit
#define exit sim_exit
#undef timeBeginPeriod
#define timeBeginPeriod sim_timeBeginPeriod
#undef GetModuleFileNameA
#define GetModuleFileNameA sim_GetModuleFileNameA
#undef GetUserNameA
#define GetUserNameA sim_GetUserNameA
#undef SHGetFolderPathA
#define SHGetFolderPathA sim_SHGetFolderPathA
#undef GlobalMemoryStatusEx
#define GlobalMemoryStatusEx sim_GlobalMemoryStatusEx
#undef OutputDebugStringA
#define OutputDebugStringA sim_OutputDebugStringA
#undef MessageBoxA
#define MessageBoxA sim_MessageBoxA
#undef OpenClipboard
#define OpenClipboard sim_OpenClipboard
#undef CloseClipboard
#define CloseClipboard sim_CloseClipboard
#undef GetClipboardData
#define GetClipboardData sim_GetClipboardData
#undef GlobalLock
#define GlobalLock sim_GlobalLock
#undef GlobalUnlock
#define GlobalUnlock sim_GlobalUnlock
#include "../code/win32/win_sys.c"
void ref_wrap( int at ) { eventHead = eventTail = at; }
