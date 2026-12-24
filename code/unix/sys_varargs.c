/* The part of unix_main.c and win32/win_sys.c that stays in C: Sys_Error, which
 * takes printf arguments, main, and what depends on how this file is compiled
 * (DEDICATED, DEFAULT_BASEDIR, the date).  The rest is in src/sys. */
#include "../qcommon/q_shared.h"
#include "../qcommon/qcommon.h"

// src/sys/unix_main.zig, windows_main.zig
void Sys_ErrorMessage( const char *message );
int Sys_Main( int argc, char **argv );

const char sys_buildTime[] = __DATE__ " " __TIME__;

// where the game's files are, if that was given to the build
#ifdef DEFAULT_BASEDIR
const char *const sys_defaultBasedir = DEFAULT_BASEDIR;
#else
const char *const sys_defaultBasedir = NULL;
#endif

// Sleeps a bit when unfocused / minimised (src/platform/video.zig, which the
// dedicated server doesn't have).
void Sys_FrameSleep( void ) {
#ifndef DEDICATED
	extern void Plat_FrameSleep( void );
	Plat_FrameSleep();
#endif
}

// Between frames, for about so long.  (A dedicated server waits in NET_Sleep.)
void Sys_Wait( int msec ) {
#ifndef DEDICATED
	extern void Plat_Wait( int msec );
	Plat_Wait( msec );
#endif
}

void Sys_Error( const char *error, ... ) {
	va_list		argptr;
	char		string[1024];

	va_start (argptr,error);
	Q_vsnprintf (string, sizeof(string), error, argptr);
	va_end (argptr);

	Sys_ErrorMessage( string );	// doesn't come back
}

int main( int argc, char **argv ) {
	return Sys_Main( argc, argv );
}
