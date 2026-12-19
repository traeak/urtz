/* What of the file system takes printf arguments, which Zig can't define; the
 * rest of files.c is src/qcommon/files.zig. */
#include "q_shared.h"
#include "qcommon.h"

void QDECL FS_Printf( fileHandle_t h, const char *fmt, ... ) {
	va_list		argptr;
	char		msg[MAXPRINTMSG];

	va_start( argptr, fmt );
	Q_vsnprintf( msg, sizeof( msg ), fmt, argptr );
	va_end( argptr );

	FS_Write( msg, strlen( msg ), h );
}
