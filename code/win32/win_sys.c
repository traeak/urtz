/*
===========================================================================
Copyright (C) 1999-2005 Id Software, Inc.

This file is part of Quake III Arena source code.

Quake III Arena source code is free software; you can redistribute it
and/or modify it under the terms of the GNU General Public License as
published by the Free Software Foundation; either version 2 of the License,
or (at your option) any later version.

Quake III Arena source code is distributed in the hope that it will be
useful, but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with Quake III Arena source code; if not, write to the Free Software
Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA  02110-1301  USA
===========================================================================
*/
/*
** WIN_SYS.C
**
** Windows system layer for the SDL3 builds: the same surface as
** unix/unix_main.c + unix/unix_shared.c (main loop, event queue, console,
** paths, file listing, DLL loading, timing).  Window, input and sound come
** from the Zig SDL3 platform layer (src/platform/), as on Linux and macOS;
** the pre-SDL win32/ files (win_main.c, win_glimp.c, win_wndproc.c, ...)
** are not used.  File listing is adapted from win_main.c.
*/

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>
#include <direct.h>
#include <io.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <shlobj.h>

#include "../qcommon/q_shared.h"
#include "../qcommon/qcommon.h"

// client: src/platform (Zig SDL3 layer); dedicated: code/null
void CL_Shutdown( void );
void IN_Init( void );
void IN_Shutdown( void );
void IN_Frame( void );
void Sys_SendKeyEvents( void );
void Plat_FrameSleep( void );

qboolean Sys_GetPacket( netadr_t *net_from, msg_t *net_message );

/*
===============================================================================
  Timing
===============================================================================
*/

static LARGE_INTEGER	qpcFreq;
static LARGE_INTEGER	qpcBase;
int						sys_timeBase;

static int Sys_Milliseconds_QPC( void ) {
	LARGE_INTEGER now;
	if ( !qpcFreq.QuadPart ) {
		QueryPerformanceFrequency( &qpcFreq );
		QueryPerformanceCounter( &qpcBase );
	}
	QueryPerformanceCounter( &now );
	return (int)( ( now.QuadPart - qpcBase.QuadPart ) * 1000 / qpcFreq.QuadPart );
}

// qcommon.h declares these as function pointers on _WIN32
int	(*Sys_Milliseconds)( void ) = Sys_Milliseconds_QPC;
int	(*Sys_GetTimeStamp)( void ) = Sys_Milliseconds_QPC;

void Sys_SnapVector( float *v ) {
	v[0] = rintf( v[0] );
	v[1] = rintf( v[1] );
	v[2] = rintf( v[2] );
}

/*
===============================================================================
  Misc system queries
===============================================================================
*/

qboolean Sys_RandomBytes( byte *string, int len ) {
	HCRYPTPROV prov;

	if ( !CryptAcquireContextA( &prov, NULL, NULL, PROV_RSA_FULL, CRYPT_VERIFYCONTEXT ) ) {
		return qfalse;
	}
	if ( !CryptGenRandom( prov, len, (BYTE *)string ) ) {
		CryptReleaseContext( prov, 0 );
		return qfalse;
	}
	CryptReleaseContext( prov, 0 );
	return qtrue;
}

char *Sys_GetCurrentUser( void ) {
	static char s_userName[256];
	DWORD size = sizeof( s_userName );

	if ( !GetUserNameA( s_userName, &size ) || !s_userName[0] ) {
		Q_strncpyz( s_userName, "player", sizeof( s_userName ) );
	}
	return s_userName;
}

char *Sys_GetClipboardData( void ) {
	char *data = NULL;
	HANDLE h;

	if ( !OpenClipboard( NULL ) ) {
		return NULL;
	}
	if ( ( h = GetClipboardData( CF_TEXT ) ) != NULL ) {
		const char *cliptext = GlobalLock( h );
		if ( cliptext ) {
			// (a line of it is wanted, and the zone is small)
			size_t len = strlen( cliptext ) + 1;
			if ( len > MAX_STRING_CHARS ) {
				len = MAX_STRING_CHARS;
			}
			data = Z_Malloc( len );
			Q_strncpyz( data, cliptext, len );
			GlobalUnlock( h );
			strtok( data, "\n\r\b" );
		}
	}
	CloseClipboard();
	return data;
}

qboolean Sys_LowPhysicalMemory( void ) {
	MEMORYSTATUSEX stat;
	stat.dwLength = sizeof( stat );
	GlobalMemoryStatusEx( &stat );
	return ( stat.ullTotalPhys <= 256ull * 1024 * 1024 ) ? qtrue : qfalse;
}

unsigned int Sys_ProcessorCount( void ) {
	SYSTEM_INFO info;
	GetSystemInfo( &info );
	return info.dwNumberOfProcessors ? info.dwNumberOfProcessors : 1;
}

int Sys_GetProcessorId( void ) {
	return CPUID_GENERIC;
}

int Sys_MonkeyShouldBeSpanked( void ) {
	return 0;
}

qboolean Sys_DetectAltivec( void ) {
	return qfalse;
}

void Sys_SetEnv( const char *name, const char *value ) {
	_putenv_s( name, value ? value : "" );
}

void Sys_BeginProfiling( void ) {
}

// linux_qgl.c error text after a failed load; GL is loaded through SDL.
char *do_dlerror( void ) {
	return "";
}

// unix: installs SIGSEGV/SIGFPE handlers that shut the renderer down
// cleanly; Windows restores display modes itself when the process dies.
void InitSig( void ) {
}

qboolean Sys_CheckCD( void ) {
	return qtrue;
}

void Sys_ShowConsole( int level, qboolean quitOnClose ) {
}

void Sys_DisplaySystemConsole( qboolean show ) {
}

void Sys_SetErrorText( const char *text ) {
}

/*
===============================================================================
  Streamed files (the engine reads synchronously, as on Unix)
===============================================================================
*/

void Sys_InitStreamThread( void ) {
}

void Sys_ShutdownStreamThread( void ) {
}

void Sys_BeginStreamedFile( fileHandle_t f, int readahead ) {
}

void Sys_EndStreamedFile( fileHandle_t f ) {
}

int Sys_StreamedRead( void *buffer, int size, int count, fileHandle_t f ) {
	return FS_Read( buffer, size * count, f );
}

void Sys_StreamSeek( fileHandle_t f, int offset, int origin ) {
	FS_Seek( f, offset, origin );
}

/*
===============================================================================
  Paths
===============================================================================
*/

static char cdPath[MAX_OSPATH];
static char installPath[MAX_OSPATH];
static char homePath[MAX_OSPATH];

void Sys_Mkdir( const char *path ) {
	_mkdir( path );
}

char *Sys_Cwd( void ) {
	static char cwd[MAX_OSPATH];

	if ( !_getcwd( cwd, sizeof( cwd ) - 1 ) ) {
		cwd[0] = 0;
	}
	cwd[MAX_OSPATH - 1] = 0;
	return cwd;
}

void Sys_SetDefaultCDPath( const char *path ) {
	Q_strncpyz( cdPath, path, sizeof( cdPath ) );
}

char *Sys_DefaultCDPath( void ) {
	return cdPath;
}

void Sys_SetDefaultInstallPath( const char *path ) {
	Q_strncpyz( installPath, path, sizeof( installPath ) );
}

char *Sys_DefaultInstallPath( void ) {
	if ( *installPath ) {
		return installPath;
	}
	return Sys_Cwd();
}

void Sys_SetDefaultHomePath( const char *path ) {
	Q_strncpyz( homePath, path, sizeof( homePath ) );
}

// %APPDATA%\Quake3, like ioquake3: the install directory is often not
// writable (Program Files).  Falls back to fs_basepath if APPDATA is unset.
char *Sys_DefaultHomePath( void ) {
	char appdata[MAX_PATH];

	if ( *homePath ) {
		return homePath;
	}
	if ( SUCCEEDED( SHGetFolderPathA( NULL, CSIDL_APPDATA, NULL, 0, appdata ) ) ) {
		Com_sprintf( homePath, sizeof( homePath ), "%s\\Quake3", appdata );
		_mkdir( homePath );
		return homePath;
	}
	return NULL;
}

/*
===============================================================================
  File listing (from win_main.c; _findfirst handles are intptr_t on Win64)
===============================================================================
*/

#define MAX_FOUND_FILES 0x1000

void Sys_ListFilteredFiles( const char *basedir, char *subdirs, char *filter, char **list, int *numfiles ) {
	char		search[MAX_OSPATH], newsubdirs[MAX_OSPATH];
	char		filename[MAX_OSPATH];
	intptr_t	findhandle;
	struct _finddata_t findinfo;

	if ( *numfiles >= MAX_FOUND_FILES - 1 ) {
		return;
	}

	if ( strlen( subdirs ) ) {
		Com_sprintf( search, sizeof( search ), "%s\\%s\\*", basedir, subdirs );
	} else {
		Com_sprintf( search, sizeof( search ), "%s\\*", basedir );
	}

	findhandle = _findfirst( search, &findinfo );
	if ( findhandle == -1 ) {
		return;
	}

	do {
		// (cut short, it could be this directory again, and again)
		if ( strlen( basedir ) + 1 + strlen( subdirs ) + 1 + strlen( findinfo.name ) + 2 >= sizeof( search ) ) {
			continue;
		}
		if ( findinfo.attrib & _A_SUBDIR ) {
			if ( Q_stricmp( findinfo.name, "." ) && Q_stricmp( findinfo.name, ".." ) ) {
				if ( strlen( subdirs ) ) {
					Com_sprintf( newsubdirs, sizeof( newsubdirs ), "%s\\%s", subdirs, findinfo.name );
				} else {
					Com_sprintf( newsubdirs, sizeof( newsubdirs ), "%s", findinfo.name );
				}
				Sys_ListFilteredFiles( basedir, newsubdirs, filter, list, numfiles );
			}
		}
		if ( *numfiles >= MAX_FOUND_FILES - 1 ) {
			break;
		}
		Com_sprintf( filename, sizeof( filename ), "%s\\%s", subdirs, findinfo.name );
		if ( !Com_FilterPath( filter, filename, qfalse ) ) {
			continue;
		}
		list[*numfiles] = CopyString( filename );
		(*numfiles)++;
	} while ( _findnext( findhandle, &findinfo ) != -1 );

	_findclose( findhandle );
}

static qboolean strgtr( const char *s0, const char *s1 ) {
	int l0, l1, i;

	l0 = strlen( s0 );
	l1 = strlen( s1 );
	if ( l1 < l0 ) {
		l0 = l1;
	}
	for ( i = 0; i < l0; i++ ) {
		if ( s1[i] > s0[i] ) {
			return qtrue;
		}
		if ( s1[i] < s0[i] ) {
			return qfalse;
		}
	}
	return qfalse;
}

char **Sys_ListFiles( const char *directory, const char *extension, char *filter, int *numfiles, qboolean wantsubs ) {
	char		search[MAX_OSPATH];
	int			nfiles;
	char		**listCopy;
	char		*list[MAX_FOUND_FILES];
	struct _finddata_t findinfo;
	intptr_t	findhandle;
	int			flag;
	int			i;

	if ( filter ) {
		nfiles = 0;
		Sys_ListFilteredFiles( directory, "", filter, list, &nfiles );

		list[nfiles] = 0;
		*numfiles = nfiles;
		if ( !nfiles ) {
			return NULL;
		}

		listCopy = Z_Malloc( ( nfiles + 1 ) * sizeof( *listCopy ) );
		for ( i = 0; i < nfiles; i++ ) {
			listCopy[i] = list[i];
		}
		listCopy[i] = NULL;
		return listCopy;
	}

	if ( !extension ) {
		extension = "";
	}

	// passing a slash as extension will find directories
	if ( extension[0] == '/' && extension[1] == 0 ) {
		extension = "";
		flag = 0;
	} else {
		flag = _A_SUBDIR;
	}

	Com_sprintf( search, sizeof( search ), "%s\\*%s", directory, extension );

	nfiles = 0;
	findhandle = _findfirst( search, &findinfo );
	if ( findhandle == -1 ) {
		*numfiles = 0;
		return NULL;
	}

	do {
		// (*.cfg also finds x.cfg_old, by the short name that Windows gives it)
		int more = strlen( findinfo.name ) - strlen( extension );
		if ( more < 0 || Q_stricmp( findinfo.name + more, extension ) ) {
			continue;
		}
		if ( ( !wantsubs && ( flag ^ ( findinfo.attrib & _A_SUBDIR ) ) ) || ( wantsubs && ( findinfo.attrib & _A_SUBDIR ) ) ) {
			if ( nfiles == MAX_FOUND_FILES - 1 ) {
				break;
			}
			list[nfiles] = CopyString( findinfo.name );
			nfiles++;
		}
	} while ( _findnext( findhandle, &findinfo ) != -1 );

	list[nfiles] = 0;
	_findclose( findhandle );

	*numfiles = nfiles;
	if ( !nfiles ) {
		return NULL;
	}

	listCopy = Z_Malloc( ( nfiles + 1 ) * sizeof( *listCopy ) );
	for ( i = 0; i < nfiles; i++ ) {
		listCopy[i] = list[i];
	}
	listCopy[i] = NULL;

	do {
		flag = 0;
		for ( i = 1; i < nfiles; i++ ) {
			if ( strgtr( listCopy[i - 1], listCopy[i] ) ) {
				char *temp = listCopy[i];
				listCopy[i] = listCopy[i - 1];
				listCopy[i - 1] = temp;
				flag = 1;
			}
		}
	} while ( flag );

	return listCopy;
}

void Sys_FreeFileList( char **list ) {
	int i;

	if ( !list ) {
		return;
	}
	for ( i = 0; list[i]; i++ ) {
		Z_Free( list[i] );
	}
	Z_Free( list );
}

/*
===============================================================================
  DLL loading (native game modules; UrT ships QVMs, so this is rarely used)
===============================================================================
*/

static HMODULE try_loadlib( const char *base, const char *gamedir, const char *fname, char *fqpath ) {
	HMODULE	lib;
	char	*fn;

	if ( !base || !*base ) {
		return NULL;
	}
	fn = FS_BuildOSPath( base, gamedir, fname );
	Com_Printf( "Sys_LoadDll(%s)... \n", fn );
	lib = LoadLibraryA( fn );
	if ( lib && fqpath ) {
		Q_strncpyz( fqpath, fn, MAX_QPATH );
	}
	Com_Printf( lib ? "Sys_LoadDll(%s): succeeded ...\n" : "Sys_LoadDll(%s) failed\n", fn );
	return lib;
}

// name.x86_64.dll, or as Quake 3 has it, namex86_64.dll
static HMODULE try_both( const char *base, const char *gamedir, const char *name, char *fqpath ) {
	char	fname[MAX_OSPATH];
	HMODULE	lib;

	Com_sprintf( fname, sizeof( fname ), "%s." ARCH_STRING DLL_EXT, name );
	lib = try_loadlib( base, gamedir, fname, fqpath );
	if ( !lib ) {
		Com_sprintf( fname, sizeof( fname ), "%s" ARCH_STRING DLL_EXT, name );
		lib = try_loadlib( base, gamedir, fname, fqpath );
	}
	return lib;
}

void * QDECL Sys_LoadDll( const char *name, char *fqpath,
		intptr_t (QDECL **entryPoint)( int, ... ),
		intptr_t (QDECL *systemcalls)( intptr_t, ... ) ) {
	HMODULE	lib;
	void	(QDECL *dllEntry)( intptr_t (QDECL *syscallptr)( intptr_t, ... ) );
	char	*gamedir = Cvar_VariableString( "fs_game" );

	lib = try_both( Sys_Cwd(), gamedir, name, fqpath );
	if ( !lib ) {
		lib = try_both( Cvar_VariableString( "fs_homepath" ), gamedir, name, fqpath );
	}
	if ( !lib ) {
		lib = try_both( Cvar_VariableString( "fs_basepath" ), gamedir, name, fqpath );
	}
	if ( !lib ) {
		lib = try_both( Cvar_VariableString( "fs_cdpath" ), gamedir, name, fqpath );
	}
	if ( !lib ) {
		Com_Printf( "Sys_LoadDll(%s) failed LoadLibrary() completely!\n", name );
		return NULL;
	}

	dllEntry = (void *)GetProcAddress( lib, "dllEntry" );
	*entryPoint = (void *)GetProcAddress( lib, "vmMain" );
	if ( !*entryPoint || !dllEntry ) {
		Com_Printf( "Sys_LoadDll(%s) failed GetProcAddress(vmMain)\n", name );
		FreeLibrary( lib );
		return NULL;
	}
	dllEntry( systemcalls );
	return lib;
}

void Sys_UnloadDll( void *dllHandle ) {
	if ( !dllHandle ) {
		Com_Printf( "Sys_UnloadDll(NULL)\n" );
		return;
	}
	if ( !FreeLibrary( (HMODULE)dllHandle ) ) {
		Com_Printf( "Sys_UnloadDll FreeLibrary failed\n" );
	}
}

/*
===============================================================================
  Console: stdout/stderr, plus a reader thread for typed commands so a
  dedicated server works from cmd.exe, PowerShell or a pipe alike.
===============================================================================
*/

static CRITICAL_SECTION	conLock;
static char				conLine[MAX_STRING_CHARS];
static qboolean			conLineReady;
static HANDLE			conThread;

// Not with stdio: exit() closes its files, and may wait for the one this
// thread is reading (by the documentation; Wine doesn't).
static qboolean Sys_ReadLine( HANDLE in, char *line, int size ) {
	static char	buffer[1024];
	static DWORD	have, used;
	int		len = 0;

	while ( len < size - 1 ) {
		if ( used == have ) {
			used = 0;
			if ( !ReadFile( in, buffer, sizeof( buffer ), &have, NULL ) || !have ) {
				have = 0;
				break;
			}
		}
		line[len++] = buffer[used++];
		if ( line[len - 1] == '\n' ) {
			break;
		}
	}
	line[len] = 0;
	return len > 0;
}

static DWORD WINAPI Sys_ConsoleThread( LPVOID arg ) {
	char line[MAX_STRING_CHARS];

	while ( Sys_ReadLine( (HANDLE)arg, line, sizeof( line ) ) ) {
		size_t len = strlen( line );
		while ( len && ( line[len - 1] == '\n' || line[len - 1] == '\r' ) ) {
			line[--len] = 0;
		}
		for ( ;; ) {
			qboolean queued = qfalse;
			EnterCriticalSection( &conLock );
			if ( !conLineReady ) {
				Q_strncpyz( conLine, line, sizeof( conLine ) );
				conLineReady = qtrue;
				queued = qtrue;
			}
			LeaveCriticalSection( &conLock );
			if ( queued ) {
				break;
			}
			Sleep( 5 );
		}
	}
	return 0;
}

void Sys_ConsoleInputInit( void ) {
	InitializeCriticalSection( &conLock );
	// No reader when stdin is absent (a client started from Explorer).
	if ( GetStdHandle( STD_INPUT_HANDLE ) && GetFileType( GetStdHandle( STD_INPUT_HANDLE ) ) != FILE_TYPE_UNKNOWN ) {
		conThread = CreateThread( NULL, 0, Sys_ConsoleThread, GetStdHandle( STD_INPUT_HANDLE ), 0, NULL );
	}
}

char *Sys_ConsoleInput( void ) {
	static char text[MAX_STRING_CHARS];
	char *ret = NULL;

	if ( !conThread ) {
		return NULL;
	}
	EnterCriticalSection( &conLock );
	if ( conLineReady ) {
		Q_strncpyz( text, conLine, sizeof( text ) );
		conLineReady = qfalse;
		ret = text;
	}
	LeaveCriticalSection( &conLock );
	return ret;
}

void Sys_Print( const char *msg ) {
	fputs( msg, stderr );
	OutputDebugStringA( msg );
}

/*
===============================================================================
  Errors and exit
===============================================================================
*/

void Sys_Exit( int ex ) {
	fflush( stderr );
	fflush( stdout );
	exit( ex );
}

void QDECL Sys_Error( const char *error, ... ) {
	va_list	argptr;
	char	string[1024];

	// (before CL_Shutdown, which frees what the arguments may point to)
	va_start( argptr, error );
	Q_vsnprintf( string, sizeof( string ), error, argptr );
	va_end( argptr );
	CL_Shutdown();
	fprintf( stderr, "Sys_Error: %s\n", string );
#ifndef DEDICATED
	MessageBoxA( NULL, string, "Urban Terror error", MB_OK | MB_ICONERROR );
#endif
	Sys_Exit( 1 );
}

void Sys_Quit( void ) {
	CL_Shutdown();
	Sys_Exit( 0 );
}

/*
===============================================================================
  Event queue (as unix_main.c)
===============================================================================
*/

#define	MAX_QUED_EVENTS		256
#define	MASK_QUED_EVENTS	( MAX_QUED_EVENTS - 1 )

static sysEvent_t	eventQue[MAX_QUED_EVENTS];
static int			eventHead, eventTail;
static byte			sys_packetReceived[MAX_MSGLEN];

void Sys_QueEvent( int time, sysEventType_t type, int value, int value2, int ptrLength, void *ptr ) {
	sysEvent_t *ev;

	ev = &eventQue[eventHead & MASK_QUED_EVENTS];
	if ( eventHead - eventTail >= MAX_QUED_EVENTS ) {
		Com_Printf( "Sys_QueEvent: overflow\n" );
		if ( ev->evPtr ) {
			Z_Free( ev->evPtr );
		}
		eventTail++;
	}
	eventHead++;

	if ( time == 0 ) {
		time = Sys_Milliseconds();
	}
	ev->evTime = time;
	ev->evType = type;
	ev->evValue = value;
	ev->evValue2 = value2;
	ev->evPtrLength = ptrLength;
	ev->evPtr = ptr;
}

sysEvent_t Sys_GetEvent( void ) {
	sysEvent_t	ev;
	char		*s;
	msg_t		netmsg;
	netadr_t	adr;

	if ( eventHead - eventTail > 0 ) { // (they wrap around in the end)
		eventTail++;
		return eventQue[( eventTail - 1 ) & MASK_QUED_EVENTS];
	}

	Sys_SendKeyEvents();

	s = Sys_ConsoleInput();
	if ( s ) {
		int len = strlen( s ) + 1;
		char *b = Z_Malloc( len );
		strcpy( b, s );
		Sys_QueEvent( 0, SE_CONSOLE, 0, 0, len, b );
	}

	IN_Frame();

	MSG_Init( &netmsg, sys_packetReceived, sizeof( sys_packetReceived ) );
	if ( Sys_GetPacket( &adr, &netmsg ) ) {
		int len = sizeof( netadr_t ) + netmsg.cursize;
		netadr_t *buf = Z_Malloc( len );
		*buf = adr;
		memcpy( buf + 1, netmsg.data, netmsg.cursize );
		Sys_QueEvent( 0, SE_PACKET, 0, 0, len, buf );
	}

	if ( eventHead - eventTail > 0 ) { // (they wrap around in the end)
		eventTail++;
		return eventQue[( eventTail - 1 ) & MASK_QUED_EVENTS];
	}

	memset( &ev, 0, sizeof( ev ) );
	ev.evTime = Sys_Milliseconds();
	return ev;
}

/*
===============================================================================
  Init and main
===============================================================================
*/

#ifndef DEDICATED
static void Sys_In_Restart_f( void ) {
	IN_Shutdown();
	IN_Init();
}
#endif

void Sys_Init( void ) {
#ifndef DEDICATED
	Cmd_AddCommand( "in_restart", Sys_In_Restart_f );
#endif
	Cvar_Set( "arch", OS_STRING " " ARCH_STRING );
	Cvar_Set( "username", Sys_GetCurrentUser() );
}

int main( int argc, char **argv ) {
	char	exePath[MAX_OSPATH] = "";
	char	*cmdline, *slash;
	int		len, i;

	// 1 ms scheduler/timer granularity (default ~15.6 ms): server frames and
	// client frame pacing sleep in Sys_Sleep/NET_Sleep/SDL_Delay.  The old
	// win32 code did the same; Windows restores it when the process exits.
	timeBeginPeriod( 1 );

	// Text-mode stdio would turn the engine's "\n" into "\r\n" twice in
	// pipes; the console reads lines either way.
	setvbuf( stderr, NULL, _IONBF, 0 );

	// fs_basepath defaults to the executable's directory, where UrT's
	// Windows releases keep q3ut4\ (-Dbasedir overrides at build time).
	if ( GetModuleFileNameA( NULL, exePath, sizeof( exePath ) ) ) {
		exePath[sizeof( exePath ) - 1] = 0; // (a path cut short may have no end)
		slash = strrchr( exePath, '\\' );
		if ( slash ) {
			*slash = 0;
		}
		Sys_SetDefaultCDPath( exePath );
	}
#ifdef DEFAULT_BASEDIR
	Sys_SetDefaultInstallPath( DEFAULT_BASEDIR );
#else
	Sys_SetDefaultInstallPath( exePath );
#endif

	for ( len = 1, i = 1; i < argc; i++ ) {
		len += strlen( argv[i] ) + 1;
	}
	cmdline = malloc( len );
	*cmdline = 0;
	for ( i = 1; i < argc; i++ ) {
		if ( i > 1 ) {
			strcat( cmdline, " " );
		}
		strcat( cmdline, argv[i] );
	}

	Com_Init( cmdline );
	NET_Init();
	Sys_ConsoleInputInit();

	for ( ;; ) {
#ifndef DEDICATED
		Plat_FrameSleep();
#endif
		Com_Frame();
	}
	return 0;
}
