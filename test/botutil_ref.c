/* The stubs of src/botlib/util_test.zig: the engine's memory, hunk and
 * printing for the bot library's helpers (the reference, the original
 * code/botlib/l_*.c renamed ref_* in botutil_ref_*.c, and the Zig).  What
 * they are asked goes to a log.  New memory is filled with a different byte
 * for each side, so what is read of it unwritten makes a difference. */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../code/qcommon/q_shared.h"
#include "../code/botlib/botlib.h"
#include "../code/botlib/be_interface.h"

botlib_import_t botimport;
botlib_globals_t botlibglobals;

static char log_buf[1 << 22];
static size_t log_len;
static int log_echo;	/* BOT_UTIL_ECHO: the log on stderr as well */

void u_log(const char *fmt, ...)
{
	va_list ap;
	int n;
	va_start(ap, fmt);
	n = vsnprintf(log_buf + log_len, sizeof(log_buf) - log_len, fmt, ap);
	va_end(ap);
	if (n > 0 && log_echo) fputs(log_buf + log_len, stderr);
	if (n > 0) log_len += (size_t)n;
	if (log_len >= sizeof(log_buf) - 1) log_len = sizeof(log_buf) / 2;
}
const char *u_log_text(size_t *len) { *len = log_len; return log_buf; }
void u_log_clear(void) { log_len = 0; }

static void QDECL u_print(int type, char *fmt, ...)
{
	char text[4096];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(text, sizeof(text), fmt, ap);
	va_end(ap);
	u_log("print %d: %s", type, text);
}

/* the engine's memory: a header with a mark and the size; past 1 MB, or a
 * negative size, it has none (NULL) */
#define MARK 0x6d656d21u
#define ZONE 1
#define HUNK 2
static unsigned char junk = 0xA5;
static long blocks;
static int available = 1 << 20;
static struct hunkblock_s { struct hunkblock_s *next; } *hunk;

void u_side(int side) { junk = side ? 0x5A : 0xA5; }
long u_blocks(void) { return blocks; }
void u_available(int n) { available = n; }

static void *u_alloc(int size, int kind)
{
	unsigned char *p;
	if (size < 0 || size > (1 << 20)) {
		u_log("%s %d: none\n", kind == ZONE ? "alloc" : "hunk", size);
		return NULL;
	}
	p = malloc(size + 32);
	*(unsigned *)(p + 16) = MARK | kind;
	*(int *)(p + 20) = size;
	memset(p + 32, junk, size);
	if (kind == HUNK) {
		((struct hunkblock_s *)p)->next = hunk;
		hunk = (struct hunkblock_s *)p;
	}
	blocks++;
	u_log("%s %d\n", kind == ZONE ? "alloc" : "hunk", size);
	return p + 32;
}
static void *u_getmemory(int size) { return u_alloc(size, ZONE); }
static void *u_hunkalloc(int size) { return u_alloc(size, HUNK); }
static void u_freememory(void *ptr)
{
	unsigned char *p = (unsigned char *)ptr - 32;
	if (*(unsigned *)(p + 16) != (MARK | ZONE)) { u_log("BAD FREE\n"); return; }
	u_log("free %d\n", *(int *)(p + 20));
	*(unsigned *)(p + 16) = 0;
	memset(ptr, 0xEE, *(int *)(p + 20));
	free(p);
	blocks--;
}
/* the hunk's blocks given back at once, as at a map's end */
void u_hunk_clear(void)
{
	while (hunk) {
		struct hunkblock_s *next = hunk->next;
		free(hunk);
		blocks--;
		hunk = next;
	}
}
static int u_availablememory(void) { u_log("available\n"); return available; }

void u_start(void)
{
	log_echo = getenv("BOT_UTIL_ECHO") != NULL;
	memset(&botimport, 0, sizeof(botimport));
	botimport.Print = u_print;
	botimport.GetMemory = u_getmemory;
	botimport.FreeMemory = u_freememory;
	botimport.HunkAlloc = u_hunkalloc;
	botimport.AvailableMemory = u_availablememory;
}

void u_set_time(float t) { botlibglobals.time = t; }

void QDECL Com_Error(int level, const char *error, ...) { u_log("Com_Error %d %s\n", level, error); abort(); }
void QDECL Com_Printf(const char *msg, ...) { (void)msg; }
