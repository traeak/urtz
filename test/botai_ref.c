/* The stubs of src/botlib/ai_test.zig: the engine's memory, files and
 * printing for the bot library's weights, weapons, genetic selection and
 * characters (the reference, the C renamed ref_* in botai_ref_*.c, and the
 * Zig).  What they are asked goes to a log.  New memory is filled with a
 * different byte for each side, so what is read of it unwritten makes a
 * difference. */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../code/qcommon/q_shared.h"
#include "../code/botlib/botlib.h"
#include "../code/botlib/be_interface.h"

/* (weak: in src/botlib/interface_test.zig the library's own are used) */
__attribute__((weak)) botlib_import_t botimport;
__attribute__((weak)) botlib_globals_t botlibglobals;
__attribute__((weak)) int bot_developer;

static char log_buf[1 << 23];
static size_t log_len;
static int log_echo;	/* BOT_AI_ECHO: the log on stderr as well */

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

/* the bot library's log file: to the log */
void QDECL Log_Write(char *fmt, ...)
{
	char text[4096];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(text, sizeof(text), fmt, ap);
	va_end(ap);
	u_log("log: %s", text);
}
void QDECL Log_WriteTimeStamped(char *fmt, ...) { u_log("log stamped: %s", fmt); }

/* the engine's memory: a header with a mark and the size; past 1 MB, or a
 * negative size, it has none (NULL) */
#define MARK 0x6d656d21u
#define ZONE 1
#define HUNK 2
static unsigned char junk = 0xA5;
static long blocks;
static struct hunkblock_s { struct hunkblock_s *next; } *hunk;
/* the zone's blocks, to tell those left */
static struct zoneblock_s { struct zoneblock_s *next, *prev; } zone = { &zone, &zone };

void u_side(int side) { junk = side ? 0x5A : 0xA5; }
long u_blocks(void) { return blocks; }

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
	} else {
		struct zoneblock_s *b = (struct zoneblock_s *)p;
		b->next = zone.next;
		b->prev = &zone;
		zone.next->prev = b;
		zone.next = b;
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
	/* (a block freed twice: the test stops) */
	if (*(unsigned *)(p + 16) != (MARK | ZONE)) { fprintf(stderr, "BAD FREE\n"); abort(); }
	u_log("free %d\n", *(int *)(p + 20));
	((struct zoneblock_s *)p)->prev->next = ((struct zoneblock_s *)p)->next;
	((struct zoneblock_s *)p)->next->prev = ((struct zoneblock_s *)p)->prev;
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
/* the zone's blocks left: their sizes and first bytes, on stderr */
void u_live(void)
{
	for (struct zoneblock_s *b = zone.next; b != &zone; b = b->next) {
		unsigned char *d = (unsigned char *)b + 32;
		int size = *(int *)((unsigned char *)b + 20);
		fprintf(stderr, "left: %d:", size);
		for (int i = 0; i < size && i < 24; i++) fprintf(stderr, " %02x", d[i]);
		fprintf(stderr, " (%.24s)\n", d);
	}
}
static int u_availablememory(void) { return 1 << 20; }

/* files: those added (made up by the test), then those in the folder (the
 * shipped bot files) */
static struct { char name[256]; char *data; int len; } files[512];
static int numfiles;
static char folder[1024];
static struct { char *data; int len, at; } open_files[16];

void u_files_clear(void)
{
	for (int i = 0; i < numfiles; i++) free(files[i].data);
	numfiles = 0;
}
void u_file_add(const char *name, const char *data, int len)
{
	int i;
	for (i = 0; i < numfiles && strcmp(files[i].name, name); i++) ;
	if (i == numfiles) {
		if (numfiles == 512) abort();
		numfiles++;
	} else free(files[i].data);
	snprintf(files[i].name, sizeof(files[i].name), "%s", name);
	files[i].data = malloc(len + 1);
	memcpy(files[i].data, data, len);
	files[i].len = len;
}
void u_folder(const char *path) { snprintf(folder, sizeof(folder), "%s", path); }

static int u_open(const char *qpath, fileHandle_t *f, fsMode_t mode) {
	int h;
	char *data = NULL;
	int len = -1;
	(void)mode;
	u_log("open %s\n", qpath);
	for (h = 1; h < 16 && open_files[h].data; h++) ;
	if (h == 16) { *f = 0; return -1; }
	for (int i = 0; i < numfiles; i++) {
		if (!strcmp(files[i].name, qpath)) {
			data = malloc(files[i].len + 1);
			memcpy(data, files[i].data, files[i].len);
			len = files[i].len;
			break;
		}
	}
	if (!data && folder[0]) {
		char path[1024];
		snprintf(path, sizeof(path), "%s/%s", folder, qpath);
		FILE *fp = fopen(path, "rb");
		if (fp) {
			fseek(fp, 0, SEEK_END);
			len = (int)ftell(fp);
			fseek(fp, 0, SEEK_SET);
			data = malloc(len + 1);
			if (fread(data, 1, len, fp) != (size_t)len) len = 0;
			fclose(fp);
		}
	}
	if (!data) { *f = 0; return -1; }
	open_files[h].data = data;
	open_files[h].len = len;
	open_files[h].at = 0;
	*f = h;
	return len;
}
static int u_read(void *buffer, int len, fileHandle_t f) {
	int n = open_files[f].len - open_files[f].at;
	if (len < n) n = len;
	memcpy(buffer, open_files[f].data + open_files[f].at, n);
	open_files[f].at += n;
	return n;
}
static void u_close(fileHandle_t f) {
	free(open_files[f].data);
	open_files[f].data = NULL;
}
/* files left open fail the test */
int u_files_open(void) {
	int n = 0;
	for (int h = 1; h < 16; h++) if (open_files[h].data) n++;
	return n;
}

void u_start(void)
{
	log_echo = getenv("BOT_AI_ECHO") != NULL;
	memset(&botimport, 0, sizeof(botimport));
	botimport.Print = u_print;
	botimport.GetMemory = u_getmemory;
	botimport.FreeMemory = u_freememory;
	botimport.HunkAlloc = u_hunkalloc;
	botimport.AvailableMemory = u_availablememory;
	botimport.FS_FOpenFile = u_open;
	botimport.FS_Read = u_read;
	botimport.FS_FCloseFile = u_close;
}

/* rand() of the test's own, the same on every system, with its top value
 * (0x7fff) given when asked: random() is then 1 */
static unsigned long rand_next = 1;
static int rand_top;
void srand(unsigned seed) { rand_next = seed; rand_top = 0; }
int rand(void)
{
	rand_next = rand_next * 1103515245 + 12345;
	if (rand_top < 0) { rand_top++; return 0; }
	if (rand_top) { rand_top--; return 0x7fff; }
	return (int)((rand_next / 65536) % 32768);
}
void u_rand_top(int n) { rand_top = n; }

/* __DATE__ and __TIME__: always the same moment, in UTC */
time_t time(time_t *t) { if (t) *t = 1766275200; return 1766275200; }

void QDECL Com_Error(int level, const char *error, ...) { u_log("Com_Error %d %s\n", level, error); abort(); }
void QDECL Com_Printf(const char *msg, ...) { (void)msg; }
