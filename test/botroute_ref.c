/* What the route finding's test (src/botlib/route_test.zig) links in place
 * of the rest of the bot library and the engine: memory that is logged and
 * counted (and filled with junk that differs between the sides), files in
 * memory, the library's variables, its log and botimport.  The AAS loader,
 * sampling and reachability C (be_aas_file.c, be_aas_sample.c,
 * be_aas_reach.c, be_aas_main.c) are linked as they are; what they call that
 * the routing never reaches stops the test.
 *
 * The log goes to a buffer the test compares (and to stderr when echoed:
 * stdout is the test runner's). */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include "../code/qcommon/q_shared.h"
#include "../code/botlib/l_memory.h"
#include "../code/botlib/l_libvar.h"
#include "../code/botlib/l_log.h"
#include "../code/botlib/aasfile.h"
#include "../code/botlib/botlib.h"
#include "../code/botlib/be_aas.h"
#include "../code/botlib/be_interface.h"
#include "../code/botlib/be_aas_def.h"

static char *log_buf;
static size_t log_len, log_cap;
static int log_quiet, log_echo;

void u_log_raw(const char *s, size_t n)
{
	if (log_echo) fwrite(s, 1, n, stderr);
	if (log_quiet) return;
	if (log_len + n + 1 > log_cap) {
		log_cap = (log_len + n + 1) * 2;
		log_buf = realloc(log_buf, log_cap);
	}
	memcpy(log_buf + log_len, s, n);
	log_len += n;
	log_buf[log_len] = 0;
}

void u_log(const char *fmt, ...)
{
	char buf[8192];
	va_list ap;
	int n;

	va_start(ap, fmt);
	n = vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	if (n < 0) return;
	if (n >= (int) sizeof(buf)) n = sizeof(buf) - 1;
	u_log_raw(buf, n);
}

const char *u_log_text(size_t *len) { *len = log_len; return log_buf ? log_buf : ""; }
void u_log_clear(void) { log_len = 0; }
void u_log_quiet(int off) { log_quiet = off; }
void u_log_echo(int on) { log_echo = on; }

/* ---- memory ---- */

typedef struct ublock_s {
	unsigned long size;
	unsigned long mark;
	double align;
} ublock_t;
#define UMARK 0x524f5554UL

static int u_which;			/* 0 the C, 1 the Zig: the junk differs */
static long u_nblocks;		/* blocks not freed */
static long u_bytes;		/* their bytes */
static long u_budget = 0x3fffffffL;	/* what AvailableMemory has from */
static int u_logmem = 1;

void u_side(int side) { u_which = side; }
long u_blocks(void) { return u_nblocks; }
long u_inuse(void) { return u_bytes; }
void u_set_budget(long b) { u_budget = b; }
void u_mem_log(int on) { u_logmem = on; }

static void *u_alloc(unsigned long size, int clear)
{
	ublock_t *b = malloc(sizeof(ublock_t) + size);
	if (!b) { fprintf(stderr, "out of memory (%lu)\n", size); abort(); }
	b->size = size;
	b->mark = UMARK;
	if (clear) memset(b + 1, 0, size);
	else memset(b + 1, u_which ? 0xa5 : 0x5a, size);
	u_nblocks++;
	u_bytes += size;
	if (u_logmem) u_log("alloc%s %lu\n", clear ? " cleared" : "", size);
	return b + 1;
}

void *GetMemory(unsigned long size) { return u_alloc(size, 0); }
void *GetClearedMemory(unsigned long size) { return u_alloc(size, 1); }
void *GetHunkMemory(unsigned long size) { return u_alloc(size, 0); }
void *GetClearedHunkMemory(unsigned long size) { return u_alloc(size, 1); }

void FreeMemory(void *ptr)
{
	ublock_t *b = (ublock_t *) ptr - 1;
	if (b->mark != UMARK) { fprintf(stderr, "FreeMemory of a block not allocated\n"); abort(); }
	b->mark = 0;
	u_nblocks--;
	u_bytes -= b->size;
	if (u_logmem) u_log("free %lu\n", b->size);
	memset(ptr, 0xdd, b->size);
	free(b);
}

int AvailableMemory(void)
{
	long left = u_budget - u_bytes;
	if (left > 0x7fffffffL) left = 0x7fffffffL;
	if (left < 0) left = 0;
	return (int) left;
}

void PrintUsedMemorySize(void) {}
void PrintMemoryLabels(void) {}

/* ---- files ---- */

typedef struct ufile_s {
	char name[MAX_QPATH];
	unsigned char *data;
	int len;
} ufile_t;
#define U_MAXFILES 16
static ufile_t u_files[U_MAXFILES];
static struct { ufile_t *f; int pos; int write; } u_open[8];

static ufile_t *u_find(const char *name, int create)
{
	int i;
	for (i = 0; i < U_MAXFILES; i++)
		if (u_files[i].data && !Q_stricmp(u_files[i].name, name)) return &u_files[i];
	if (!create) return NULL;
	for (i = 0; i < U_MAXFILES; i++) {
		if (!u_files[i].data) {
			Q_strncpyz(u_files[i].name, name, sizeof(u_files[i].name));
			u_files[i].data = malloc(1);
			u_files[i].len = 0;
			return &u_files[i];
		}
	}
	abort();
}

void u_file_set(const char *name, const unsigned char *data, int len)
{
	ufile_t *f = u_find(name, 1);
	f->data = realloc(f->data, len ? len : 1);
	memcpy(f->data, data, len);
	f->len = len;
}

const unsigned char *u_file_get(const char *name, int *len)
{
	ufile_t *f = u_find(name, 0);
	if (!f) { *len = -1; return NULL; }
	*len = f->len;
	return f->data;
}

void u_file_remove(const char *name)
{
	ufile_t *f = u_find(name, 0);
	if (!f) return;
	free(f->data);
	memset(f, 0, sizeof(*f));
}

/* files that can't be written, seeks that fail (the test's) */
static int u_nowrite, u_noseek;
void u_file_fail(int nowrite, int noseek) { u_nowrite = nowrite; u_noseek = noseek; }

static int QDECL u_fopen(const char *qpath, fileHandle_t *file, fsMode_t mode)
{
	ufile_t *f;
	int h;

	*file = 0;
	if (mode != FS_READ && u_nowrite) {
		u_log("open %s for writing: can't\n", qpath);
		return -1;
	}
	if (mode == FS_READ) {
		f = u_find(qpath, 0);
		u_log("open %s for reading: %s\n", qpath, f ? "found" : "none");
		if (!f) return -1;
	} else {
		f = u_find(qpath, 1);
		f->len = 0;
		u_log("open %s for writing\n", qpath);
	}
	for (h = 1; h < 8; h++) {
		if (!u_open[h].f) {
			u_open[h].f = f;
			u_open[h].pos = 0;
			u_open[h].write = mode != FS_READ;
			*file = h;
			return f->len;
		}
	}
	abort();
}

static int u_fread(void *buffer, int len, fileHandle_t h)
{
	ufile_t *f = u_open[h].f;
	int n = f->len - u_open[h].pos;
	if (n > len) n = len;
	if (n < 0) n = 0;
	memcpy(buffer, f->data + u_open[h].pos, n);
	u_open[h].pos += n;
	return n;
}

/* at the file's position (a seek back writes over what is there) */
static int u_fwrite(const void *buffer, int len, fileHandle_t h)
{
	ufile_t *f = u_open[h].f;
	int pos = u_open[h].pos;
	if (pos + len > f->len) {
		f->data = realloc(f->data, pos + len + 1);
		if (pos > f->len) memset(f->data + f->len, 0, pos - f->len);
		f->len = pos + len;
	}
	memcpy(f->data + pos, buffer, len);
	u_open[h].pos += len;
	return len;
}

static void u_fclose(fileHandle_t h)
{
	u_log("close %s\n", u_open[h].f->name);
	u_open[h].f = NULL;
}

static int u_fseek(fileHandle_t h, long offset, int origin)
{
	ufile_t *f = u_open[h].f;
	if (u_noseek) {
		u_log("seek %ld %d: can't\n", offset, origin);
		return -1;
	}
	if (origin == FS_SEEK_SET) u_open[h].pos = offset;
	else if (origin == FS_SEEK_CUR) u_open[h].pos += offset;
	else u_open[h].pos = f->len + offset;
	return 0;
}

/* ---- botimport, the variables, the log ---- */

static void QDECL u_print(int type, char *fmt, ...)
{
	char buf[4096];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	u_log("print %d: %s", type, buf);
}

static int u_avail(void) { return AvailableMemory(); }

void u_die(const char *what)
{
	fprintf(stderr, "botroute test: unexpected call of %s\n", what);
	abort();
}

static void u_trace(bsp_trace_t *trace, vec3_t start, vec3_t mins, vec3_t maxs, vec3_t end, int passent, int contentmask) { u_die("botimport.Trace"); }
static int u_pointcontents(vec3_t point) { u_die("botimport.PointContents"); return 0; }

botlib_import_t botimport;
int bot_developer;
#ifndef U_NO_AASSETTINGS	/* the movement test has it from both sides */
aas_settings_t aassettings;
#endif

void u_start(void)
{
	memset(&botimport, 0, sizeof(botimport));
	botimport.Print = u_print;
	botimport.Trace = u_trace;
	botimport.PointContents = u_pointcontents;
	botimport.AvailableMemory = u_avail;
	botimport.FS_FOpenFile = u_fopen;
	botimport.FS_Read = u_fread;
	botimport.FS_Write = u_fwrite;
	botimport.FS_FCloseFile = u_fclose;
	botimport.FS_Seek = u_fseek;
	log_echo = getenv("BOT_ROUTE_ECHO") != NULL;
}

void u_developer(int on) { bot_developer = on; }

static char u_checksum[32];
static float u_max_routingcache = 4096;
void u_set_checksum(int sum) { Com_sprintf(u_checksum, sizeof(u_checksum), "%d", sum); }
void u_set_max_routingcache(float kb) { u_max_routingcache = kb; }

/* variables set by the test, else their defaults (and those asked for by
 * LibVar, below, which follow them) */
static struct u_libvar_s { char name[64]; libvar_t v; } u_libvars[16];
static int u_nlibvars;
static struct { char name[64]; float value; } u_vars[64];
static int u_nvars;
void u_clear_libvars(void)
{
	int i;
	u_nvars = 0;
	for (i = 0; i < u_nlibvars; i++) u_libvars[i].v.value = 0;
}
void u_set_libvar(const char *name, float value)
{
	int i;
	for (i = 0; i < u_nvars; i++)
		if (!strcmp(u_vars[i].name, name)) break;
	if (i == u_nvars) {
		if (u_nvars == 64) abort();
		Q_strncpyz(u_vars[i].name, name, sizeof(u_vars[i].name));
		u_nvars++;
	}
	u_vars[i].value = value;
	for (i = 0; i < u_nlibvars; i++)
		if (!strcmp(u_libvars[i].name, name)) u_libvars[i].v.value = value;
}

float LibVarValue(char *var_name, char *value)
{
	int i;
	for (i = 0; i < u_nvars; i++)
		if (!strcmp(u_vars[i].name, var_name)) return u_vars[i].value;
	if (!strcmp(var_name, "max_routingcache")) return u_max_routingcache;
	return atof(value);
}
float LibVarGetValue(char *var_name)
{
	int i;
	for (i = 0; i < u_nvars; i++)
		if (!strcmp(u_vars[i].name, var_name)) return u_vars[i].value;
	return 0;
}
char *LibVarGetString(char *var_name)
{
	if (!strcmp(var_name, "sv_mapChecksum")) return u_checksum;
	return "";
}
/* a variable asked for by LibVar is kept, its value set with it */
libvar_t *LibVar(char *var_name, char *value)
{
	int i;
	for (i = 0; i < u_nlibvars; i++)
		if (!strcmp(u_libvars[i].name, var_name)) break;
	if (i == u_nlibvars) {
		if (u_nlibvars == 16) abort();
		Q_strncpyz(u_libvars[i].name, var_name, sizeof(u_libvars[i].name));
		u_nlibvars++;
	}
	u_libvars[i].v.value = LibVarValue(var_name, value);
	return &u_libvars[i].v;
}
void LibVarSet(char *var_name, char *value) { u_set_libvar(var_name, atof(value)); }
/* (the test's: back to the default) */
void u_unset_libvar(const char *name)
{
	int i;
	for (i = 0; i < u_nvars; i++)
		if (!strcmp(u_vars[i].name, name)) {
			u_vars[i] = u_vars[--u_nvars];
			return;
		}
}

void QDECL Log_Write(char *fmt, ...)
{
	char buf[4096];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	u_log("log: %s\n", buf);
}

/* a clock that moves on by a step each time it is read (0: it stands) */
static int u_ms, u_ms_step;
void u_set_clock(int start, int step) { u_ms = start; u_ms_step = step; }
int Sys_MilliSeconds(void) { int t = u_ms; u_ms += u_ms_step; return t; }

/* q_shared.c's error and print */
void QDECL Com_Error(int level, const char *error, ...)
{
	char buf[4096];
	va_list ap;
	va_start(ap, error);
	vsnprintf(buf, sizeof(buf), error, ap);
	va_end(ap);
	fprintf(stderr, "Com_Error: %s\n", buf);
	abort();
}

void QDECL Com_Printf(const char *msg, ...)
{
	char buf[4096];
	va_list ap;
	va_start(ap, msg);
	vsnprintf(buf, sizeof(buf), msg, ap);
	va_end(ap);
	u_log("Com_Printf: %s", buf);
}
