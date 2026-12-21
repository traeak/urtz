/* The stubs of src/botlib/parse_test.zig, for its reference (the original
 * code/botlib/l_script.c and l_precomp.c in botparse_ref_script.c and
 * botparse_ref_precomp.c, the faults listed in src/botlib/script.zig and
 * precomp.zig fixed there) and the Zig: what they need of the bot library and the engine: memory,
 * files and printing.  What the stubs are asked goes to a log; new memory is
 * filled with a different byte for each side, so what is read of it without
 * having been written makes a difference. */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "../code/qcommon/q_shared.h"
#include "../code/botlib/botlib.h"
#include "../code/botlib/be_interface.h"

/* ---- the stubs, for both sides ---- */

botlib_import_t botimport;

static char log_buf[1 << 22];
static size_t log_len;
static int log_off;
static int log_echo;	/* BOT_PARSE_ECHO: the log on stderr as well, with addresses */

void u_log(const char *fmt, ...) {
	va_list ap;
	if (log_off) return;
	va_start(ap, fmt);
	int n = vsnprintf(log_buf + log_len, sizeof(log_buf) - log_len, fmt, ap);
	va_end(ap);
	if (n > 0 && log_echo) fputs(log_buf + log_len, stderr);
	if (n > 0) log_len += (size_t)n;
	if (log_len >= sizeof(log_buf) - 1) log_len = sizeof(log_buf) / 2;	/* (it is compared, not kept) */
}
const char *u_log_text(size_t *len) { *len = log_len; return log_buf; }
void u_log_clear(void) { log_len = 0; }
void u_log_quiet(int off) { log_off = off; }

static void QDECL u_print(int type, char *fmt, ...) {
	char text[4096];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(text, sizeof(text), fmt, ap);
	va_end(ap);
	u_log("print %d: %s", type, text);
}

/* memory: a header with a mark, a junk byte for each side */
#define MARK 0x6d656d21u
static unsigned char junk = 0xA5;
static long blocks;
void u_side(int side) { junk = side ? 0x5A : 0xA5; }
long u_blocks(void) { return blocks; }

void *GetMemory(unsigned long size) {
	unsigned char *p = malloc(size + 16);
	*(unsigned *)p = MARK;
	*(unsigned long *)(p + 8) = size;
	memset(p + 16, junk, size);
	blocks++;
	u_log("alloc %lu\n", size);
	if (log_echo) fprintf(stderr, "@ %p alloc %lu\n", (void *)(p + 16), size);
	return p + 16;
}
void *GetClearedMemory(unsigned long size) {
	void *p = GetMemory(size);
	memset(p, 0, size);
	return p;
}
void FreeMemory(void *ptr) {
	unsigned char *p = (unsigned char *)ptr - 16;
	if (*(unsigned *)p != MARK) { u_log("BAD FREE\n"); return; }
	u_log("free %lu\n", *(unsigned long *)(p + 8));
	if (log_echo) fprintf(stderr, "@ %p free\n", ptr);
	*(unsigned *)p = 0;
	memset(ptr, 0xEE, *(unsigned long *)(p + 8));
	free(p);
	blocks--;
}

/* files: a table the test fills, or a folder (the corpus) */
#define MAX_FILES 64
static struct { char name[256]; char *data; int len; } files[MAX_FILES];
static int numfiles;
static char folder[512];
static struct { char *data; int len, at; } open_files[16];

void u_files_clear(void) {
	for (int i = 0; i < numfiles; i++) free(files[i].data);
	numfiles = 0;
}
void u_file_add(const char *name, const char *data, int len) {
	if (numfiles == MAX_FILES) return;
	snprintf(files[numfiles].name, sizeof(files[numfiles].name), "%s", name);
	files[numfiles].data = malloc(len + 1);
	memcpy(files[numfiles].data, data, len);
	files[numfiles].len = len;
	numfiles++;
}
void u_folder(const char *path) { snprintf(folder, sizeof(folder), "%s", path); }

static int u_open(const char *qpath, fileHandle_t *f, fsMode_t mode) {
	int h;
	char *data = NULL;
	int len = -1;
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

void u_start(void) {
	log_echo = getenv("BOT_PARSE_ECHO") != NULL;
	memset(&botimport, 0, sizeof(botimport));
	botimport.Print = u_print;
	botimport.FS_FOpenFile = u_open;
	botimport.FS_Read = u_read;
	botimport.FS_FCloseFile = u_close;
}

/* __DATE__ and __TIME__: always the same moment, in UTC */
time_t time(time_t *t) { if (t) *t = 1766275200; return 1766275200; }

void QDECL Com_Error(int level, const char *error, ...) { u_log("Com_Error %d %s\n", level, error); abort(); }
void QDECL Com_Printf(const char *msg, ...) { (void)msg; }
void QDECL Log_Write(char *fmt, ...) { (void)fmt; }
