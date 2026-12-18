/* The engine for src/client/download_test.zig: what src/client/download.zig
 * calls, with the file kept in memory and the errors caught.  As in the
 * engine, an error disconnects, which stops the download and closes the
 * file if it's still open. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include "../code/client/client.h"

clientConnection_t clc;
clientStatic_t cls;

/* what happened */
char dl_error[8192], dl_renamed[2][1024], dl_cvars[4][1024], dl_commands[1024];
unsigned char *dl_data;
int dl_len, dl_open, dl_bad, dl_packets, dl_next, dl_restart_at_next;
/* what goes wrong */
int dl_fail_open, dl_fail_write;
int dl_now;
static int cap;
static jmp_buf jb;

void dl_reset(void) {
	memset(&clc, 0, sizeof(clc));
	memset(&cls, 0, sizeof(cls));
	cls.realtime = 4321;
	dl_error[0] = dl_renamed[0][0] = dl_renamed[1][0] = dl_commands[0] = 0;
	memset(dl_cvars, 0, sizeof(dl_cvars));
	dl_len = dl_open = dl_bad = dl_packets = dl_next = dl_fail_open = dl_fail_write = 0;
}
static void disconnect(void) {
	CL_HTTP_Stop();
	if (clc.download) { FS_FCloseFile(clc.download); clc.download = 0; }
}
void dl_disconnect(void) { disconnect(); }
/* the proxy to use, or none whatever the machine has set */
void dl_proxy(const char *url) {
#ifndef _WIN32
	static const char *names[] = { "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" };
	int i;
	for (i = 0; i < 6; i++) unsetenv(names[i]);
	if (url) setenv("http_proxy", url, 1);
#endif
}
/* 1: ended in an error */
int dl_begin(const char *name, const char *url) {
	if (setjmp(jb)) return 1;
	CL_HTTP_BeginDownload(name, va("%s", url)); /* as cl_main.c does */
	return 0;
}
int dl_frame(void) {
	if (setjmp(jb)) return 1;
	CL_HTTP_PerformDownload();
	return 0;
}

void QDECL Com_Error(int level, const char *fmt, ...) {
	va_list ap;
	va_start(ap, fmt); vsnprintf(dl_error, sizeof(dl_error), fmt, ap); va_end(ap);
	if (level != ERR_DROP) dl_bad++;
	disconnect();
	longjmp(jb, 1);
}
void QDECL Com_Printf(const char *fmt, ...) { }
void QDECL Com_DPrintf(const char *fmt, ...) { }
static char *cvar(const char *name) {
	static const char *names[] = { "cl_downloadName", "cl_downloadSize", "cl_downloadCount", "cl_downloadTime" };
	int i;
	for (i = 0; i < 4; i++) if (!strcmp(name, names[i])) return dl_cvars[i];
	dl_bad++;
	return dl_cvars[0];
}
void Cvar_Set(const char *name, const char *value) {
	Q_strncpyz(cvar(name), value, 1024);
	va("somebody"); va("else's"); /* it has two buffers, for everyone */
}
void Cvar_SetValue(const char *name, float value) { snprintf(cvar(name), 1024, "%i", (int)value); }
const char *NET_AdrToString(netadr_t a) { return "127.0.0.1:27960"; }
int Sys_Milliseconds(void) { return dl_now; }
fileHandle_t FS_SV_FOpenFileWrite(const char *name) {
	if (dl_fail_open) return 0;
	if (dl_open) dl_bad++;
	dl_open = 1;
	dl_len = 0;
	return 7;
}
int FS_Write(const void *data, int len, fileHandle_t h) {
	if (h != 7 || !dl_open || len < 0) { dl_bad++; return 0; }
	if (dl_fail_write) return 0;
	if (dl_len + len > cap) { cap = (dl_len + len) * 2; dl_data = realloc(dl_data, cap); }
	memcpy(dl_data + dl_len, data, len);
	dl_len += len;
	return len;
}
void FS_FCloseFile(fileHandle_t h) {
	if (h != 7 || !dl_open) dl_bad++;
	dl_open = 0;
}
void FS_SV_Rename(const char *from, const char *to) {
	if (dl_open) dl_bad++;
	Q_strncpyz(dl_renamed[0], from, 1024);
	Q_strncpyz(dl_renamed[1], to, 1024);
}
void CL_AddReliableCommand(const char *cmd) { Q_strcat(dl_commands, sizeof(dl_commands), cmd); }
void CL_WritePacket(void) { dl_packets++; }
void CL_NextDownload(void) {
	dl_next++;
	dl_restart_at_next = clc.downloadRestart;
	if (clc.download || *clc.downloadName || *clc.downloadTempName) dl_bad++;
}
