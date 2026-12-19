/* The part of common.c that stays in C: printing and errors, which take printf
 * arguments, the setjmp an error comes back to, and what depends on how this
 * file is compiled (DEDICATED, the date).  The rest is src/qcommon/common.zig,
 * memory.zig and complete.zig. */
#include "q_shared.h"
#include "qcommon.h"
#include <setjmp.h>

// src/qcommon/common.zig
void Com_PrintMessage( char *msg );
void Com_ErrorMessage( int code, const char *msg );
void Com_InitBody( char *commandLine );
void Com_FrameBody( void );

// the dedicated server's or the client's binary: the Zig is the same in both
#ifdef DEDICATED
const int com_dedicatedBuild = 1;
char cl_cdkey[34] = "123456789";
#else
const int com_dedicatedBuild = 0;
char cl_cdkey[34] = "                                ";
#endif

const char com_versionString[] = Q3_VERSION " " PLATFORM_STRING " " __DATE__;

static jmp_buf abortframe;		// an ERR_DROP occured, exit the entire frame

/*
=============
Com_Printf

Both client and server can use this, and it will output
to the apropriate place.

A raw string should NEVER be passed as fmt, because of "%f" type crashers.
=============
*/
void QDECL Com_Printf( const char *fmt, ... ) {
	va_list		argptr;
	char		msg[MAXPRINTMSG];

	va_start (argptr,fmt);
	Q_vsnprintf (msg, sizeof(msg), fmt, argptr);
	va_end (argptr);

	Com_PrintMessage( msg );
}

/*
================
Com_DPrintf

A Com_Printf that only shows up if the "developer" cvar is set
================
*/
void QDECL Com_DPrintf( const char *fmt, ...) {
	va_list		argptr;
	char		msg[MAXPRINTMSG];

	if ( !com_developer || !com_developer->integer ) {
		return;			// don't confuse non-developers with techie stuff...
	}

	va_start (argptr,fmt);
	Q_vsnprintf (msg, sizeof(msg), fmt, argptr);
	va_end (argptr);

	Com_PrintMessage( msg );
}

/*
=============
Com_Error

Both client and server can use this, and it will
do the apropriate things.
=============
*/
void QDECL Com_Error( int code, const char *fmt, ... ) {
	va_list		argptr;
	char		msg[MAXPRINTMSG];

	va_start (argptr,fmt);
	Q_vsnprintf (msg, sizeof(msg), fmt, argptr);
	va_end (argptr);

	Com_ErrorMessage( code, msg );	// comes back if the game goes on
	longjmp (abortframe, -1);
}

/*
=================
Com_Init
=================
*/
void Com_Init( char *commandLine ) {
	Com_Printf( "%s %s %s\n", SVN_VERSION, PLATFORM_STRING, __DATE__ );

	if ( setjmp (abortframe) ) {
		Sys_Error ("Error during initialization");
	}
	Com_InitBody( commandLine );
}

/*
=================
Com_Frame
=================
*/
void Com_Frame( void ) {
	if ( setjmp (abortframe) ) {
		return;			// an ERR_DROP was thrown
	}
	Com_FrameBody();
}
