/* The bot library's log writing, printf-like, which Zig can't define:
 * Log_Write and Log_WriteTimeStamped (were in l_log.c), to the file of
 * Log_Open (src/botlib/log.zig).  Apart from l_varargs.c, whose tests have
 * a Log_Write of their own. */
#include "../qcommon/q_shared.h"
#include "botlib.h"
#include "be_interface.h"
#include "l_log.h"

static int numwrites;

void QDECL Log_Write(char *fmt, ...)
{
	FILE *fp = Log_FilePointer();
	va_list ap;

	if (!fp) return;
	va_start(ap, fmt);
	vfprintf(fp, fmt, ap);
	va_end(ap);
	fflush(fp);
}

void QDECL Log_WriteTimeStamped(char *fmt, ...)
{
	FILE *fp = Log_FilePointer();
	va_list ap;

	if (!fp) return;
	fprintf(fp, "%d   %02d:%02d:%02d:%02d   ",
					numwrites,
					(int) (botlibglobals.time / 60 / 60),
					(int) (botlibglobals.time / 60),
					(int) (botlibglobals.time),
					(int) ((int) (botlibglobals.time * 100)) -
							((int) botlibglobals.time) * 100);
	va_start(ap, fmt);
	vfprintf(fp, fmt, ap);
	va_end(ap);
	fprintf(fp, "\r\n");
	numwrites++;
	fflush(fp);
}
