/* Stubs and the scenario driver for src/client/ui_test.zig: the client
 * state for both sides (cl, clc, cls, cl_cdkey, cvar_modifiedFlags for the
 * Zig, ref_* for the C; uivm is the Zig's, ref_uivm the C's), a ui VM's
 * memory a side for the system calls to point into, the engine calls
 * cl_ui.c makes (each traced into the calling side's digest, what they
 * read hashed, what they write the same on both sides), the server
 * browser's lists and servercache.dat, and the random operations both
 * sides run: system calls with arguments good and bad, the ui's loading,
 * its commands, the cache, and the client's state changing under them. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <stddef.h>
#include <math.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include "../code/client/client.h"
#include "../code/botlib/botlib.h"

clientActive_t cl, ref_cl;
clientConnection_t clc, ref_clc;
clientStatic_t cls, ref_cls;
extern vm_t *ref_uivm; /* uivm is the Zig's (src/client/ui.zig), ref_uivm the C's */
char cl_cdkey[34], ref_cl_cdkey[34];
int cvar_modifiedFlags, ref_cvar_modifiedFlags;
int cl_connectedToPureServer, cl_connectedToCheatServer;
refexport_t re;
botlib_export_t *botlib_export;

/* the Zig's (src/client/ui.zig) and the C's (test/ui_ref.c) */
intptr_t ref_CL_UISystemCalls(intptr_t *args);
void ref_CL_InitUI(void);
void ref_CL_ShutdownUI(void);
qboolean ref_UI_usesUniqueCDKey(void);
qboolean ref_UI_GameCommand(void);
int ref_Key_GetCatcher(void);
void ref_Key_SetCatcher(int catcher);
void ref_LAN_LoadCachedServers(void);
void ref_LAN_SaveServersToCache(void);
intptr_t CL_UISystemCalls(intptr_t *args);

static int side; /* 0: the C, 1: the Zig */
int ui_stats[16];
static int verbose;
#define CL (side ? &cl : &ref_cl)
#define CLC (side ? &clc : &ref_clc)
#define CLS (side ? &cls : &ref_cls)
#define UIVM (side ? &uivm : &ref_uivm)

/* ---- the digest ------------------------------------------------------- */

static unsigned long long trace[2];
static void th(const void *p, size_t n) {
	const unsigned char *b = p;
	unsigned long long h = trace[side];
	size_t i;
	for (i = 0; i < n; i++) { h ^= b[i]; h *= 0x100000001b3ULL; }
	trace[side] = h;
}
static void ts(const char *s) { th(s, strlen(s) + 1); }
/* what the C's calls and prints must have included somewhere: the paths */
static const char *marks[] = {
	"Turning EXEC_NOW 'snd_restart", "Turning EXEC_NOW 'vid_restart", "Turning EXEC_NOW 'quit", "Bad UI system trap",
	"UI_Q_VSNPRINTF is not supported", "VM_Create on UI failed", "User Interface is version", "Cvar_SetCheatState",
	"Z_Free", "D UI_CIN_PlayCinematic", "VM_Free 1", "VM_Call 1 1\n", "VM_Call 1 10\n", "VM_Call 1 8\n", "VM_Call 1 2\n",
	"Can't use keys or values with a", "FS_SV_FOpenFileWrite servercache.dat",
	"FS_SV_FOpenFileRead servercache.dat", "Sys_GetClipboardData 1", "Sys_GetClipboardData 0", "Key_GetBinding 0", "Key_GetBinding 1",
	"CL_ServerStatus (null)", "Cbuf_ExecuteText 1 snd_restart", "Cbuf_ExecuteText 0 vid_restar\n", "Cbuf_ExecuteText 0 SND_RESTART", "Cbuf_ExecuteText 0 quit\n",
};
#define NMARKS ((int)(sizeof(marks) / sizeof(marks[0])))
static int mark_hits[NMARKS];
static void tf(const char *fmt, ...) {
	char b[9000];
	va_list ap;
	int i;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	ts(b);
	if (!side) for (i = 0; i < NMARKS; i++) if (strstr(b, marks[i])) mark_hits[i]++;
	if (verbose >= 2) fprintf(stderr, "  [%s] %s", side ? "zig" : "C", b);
}

static jmp_buf env;
static char errmsg[2][1024];
static int errs[2];

void QDECL Com_Error(int level, const char *fmt, ...) {
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(errmsg[side], sizeof(errmsg[side]), fmt, ap);
	va_end(ap);
	errs[side] = 1 + level;
	tf("ERROR %d %s\n", level, errmsg[side]);
	longjmp(env, 1);
}
void QDECL Com_Printf(const char *fmt, ...) {
	char b[9000];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	tf("P %s", b);
}
void QDECL Com_DPrintf(const char *fmt, ...) {
	char b[9000];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	tf("D %s", b);
}

/* ---- the VM's memory -------------------------------------------------- */

#define VMSIZE 0x20000
static byte vmmem[2][VMSIZE];

/* where p points: an offset into the VM's memory, -1 for NULL, -2 elsewhere */
static long P(const void *p) {
	const byte *b = p;
	if (!p) return -1;
	if (b >= vmmem[side] && b < vmmem[side] + VMSIZE) return (long)(b - vmmem[side]);
	return -2;
}
/* traces where p points and, when it's in the VM's memory, n bytes there */
static void tp(const char *what, const void *p, long n) {
	long o = P(p);
	tf("  %s @%ld\n", what, o);
	if (o >= 0 && n > 0) th(p, n < VMSIZE - o ? n : VMSIZE - o);
}

void *VM_ArgBlock(intptr_t call, intptr_t addr, intptr_t len) {
	tf("ArgBlock %ld %ld %ld\n", (long)call, (long)addr, (long)len);
	if (!addr) return NULL;
	if (addr < 0 || addr >= VMSIZE || len < 0 || len > VMSIZE - addr)
		Com_Error(ERR_DROP, "VM_ArgBlock: call %ld: %ld bytes at %ld", (long)call, (long)len, (long)addr);
	return vmmem[side] + addr;
}
void *VM_ArgArray(intptr_t call, intptr_t addr, intptr_t count, intptr_t size) {
	tf("ArgArray %ld %ld %ld %ld\n", (long)call, (long)addr, (long)count, (long)size);
	if (count < 0 || size < 0 || (size && count > VMSIZE / size))
		Com_Error(ERR_DROP, "VM_ArgArray: call %ld: %ld of %ld", (long)call, (long)count, (long)size);
	return VM_ArgBlock(call, addr, count * size);
}
char *VM_ArgString(intptr_t call, intptr_t addr) {
	tf("ArgString %ld %ld\n", (long)call, (long)addr);
	if (!addr) return NULL; /* as src/vm/args.zig */
	if (addr < 0 || addr >= VMSIZE || !memchr(vmmem[side] + addr, 0, VMSIZE - addr))
		Com_Error(ERR_DROP, "VM_ArgString: call %ld: no string at %ld", (long)call, (long)addr);
	return (char *)vmmem[side] + addr;
}
char *VM_ArgStringN(intptr_t call, intptr_t addr, intptr_t n) {
	tf("ArgStringN %ld %ld %ld\n", (long)call, (long)addr, (long)n);
	if (addr <= 0 || addr >= VMSIZE || n < 0 ||
		(n > VMSIZE - addr && !memchr(vmmem[side] + addr, 0, VMSIZE - addr)))
		Com_Error(ERR_DROP, "VM_ArgStringN: call %ld: no string at %ld", (long)call, (long)addr);
	return (char *)vmmem[side] + addr;
}

/* ---- what the engine returns and writes: the same on both sides while
   their calls are (it comes from the digest) ----------------------------- */

static unsigned long long wstate;
static int rv(void) { return (int)(trace[side] >> 23); }
static unsigned wrnd(void) { wstate ^= wstate << 13; wstate ^= wstate >> 7; wstate ^= wstate << 17; return (unsigned)(wstate >> 32); }
static void fill(void *p, long n) {
	byte *b = p;
	long i;
	if (!p || n <= 0) return;
	wstate = trace[side] | 1;
	for (i = 0; i < n; i++) b[i] = (byte)wrnd();
	th(p, n);
}

/* ---- cvars ------------------------------------------------------------ */

typedef struct { char name[64]; char value[256]; int flags, mods; } scvar_t;
static scvar_t cvars[2][64];
static int ncvars[2];
static cvar_t cvar_ret[2][64]; /* what Cvar_Get hands back */

static scvar_t *cv_find(const char *n) {
	int i;
	for (i = 0; i < ncvars[side]; i++)
		if (!Q_stricmp(cvars[side][i].name, n)) return &cvars[side][i];
	return NULL;
}
static scvar_t *cv_make(const char *n, const char *v, int flags) {
	scvar_t *s;
	if (ncvars[side] == 64) return NULL;
	s = &cvars[side][ncvars[side]++];
	Q_strncpyz(s->name, n, sizeof(s->name));
	Q_strncpyz(s->value, v, sizeof(s->value));
	s->flags = flags;
	return s;
}
static void cv_set(const char *name, const char *value) {
	scvar_t *s = cv_find(name);
	if (!s) s = cv_make(name, value, 0);
	else Q_strncpyz(s->value, value, sizeof(s->value));
	if (s) s->mods++;
}
void Cvar_Set(const char *name, const char *value) {
	tf("Cvar_Set %s %s\n", name, value);
	cv_set(name, value);
}
void Cvar_SetValue(const char *name, float value) {
	tf("Cvar_SetValue %s\n", name);
	th(&value, 4);
	cv_set(name, va("%g", value));
}
void Cvar_Reset(const char *name) {
	tf("Cvar_Reset %s\n", name);
	cv_set(name, "");
}
cvar_t *Cvar_Get(const char *name, const char *value, int flags) {
	scvar_t *s;
	cvar_t *c;
	tf("Cvar_Get %s %s %d\n", name, value, flags);
	s = cv_find(name);
	if (!s) s = cv_make(name, value, flags);
	else s->flags |= flags;
	if (!s) return NULL;
	c = &cvar_ret[side][s - cvars[side]];
	c->name = s->name;
	c->string = s->value;
	c->flags = s->flags;
	c->integer = atoi(s->value);
	c->value = atof(s->value);
	return c;
}
float Cvar_VariableValue(const char *name) {
	scvar_t *s = cv_find(name);
	tf("Cvar_VariableValue %s\n", name);
	return s ? atof(s->value) : 0;
}
void Cvar_VariableStringBuffer(const char *name, char *buffer, int len) {
	scvar_t *s = cv_find(name);
	tf("Cvar_VariableStringBuffer %s %ld %d\n", name, P(buffer), len);
	Q_strncpyz(buffer, s ? s->value : "", len);
}
void Cvar_InfoStringBuffer(int bit, char *buff, int buffsize) {
	tf("Cvar_InfoStringBuffer %d %ld %d\n", bit, P(buff), buffsize);
	Q_strncpyz(buff, bit & 1 ? "\\sv_hostname\\a\\g_gametype\\4" : "\\name\\player", buffsize);
}
static void vmcvar_write(vmCvar_t *v, scvar_t *s) {
	if (!v || !s) return;
	v->handle = (int)(s - cvars[side]);
	v->modificationCount = s->mods;
	v->value = atof(s->value);
	v->integer = atoi(s->value);
	Q_strncpyz(v->string, s->value, sizeof(v->string));
}
void Cvar_Register(vmCvar_t *v, const char *name, const char *def, int flags) {
	scvar_t *s;
	tf("Cvar_Register %ld %s %s %d\n", P(v), name, def, flags);
	s = cv_find(name);
	if (!s) s = cv_make(name, def, flags);
	else s->flags |= flags;
	vmcvar_write(v, s);
}
void Cvar_Update(vmCvar_t *v) {
	tf("Cvar_Update %ld\n", P(v));
	if (v && v->handle >= 0 && v->handle < ncvars[side]) vmcvar_write(v, &cvars[side][v->handle]);
}
void Cvar_SetCheatState(void) { tf("Cvar_SetCheatState\n"); }

/* ---- the command tokenizer, a side (cmd.c's) ------------------------- */

typedef struct {
	int argc;
	char *argv[MAX_STRING_TOKENS];
	char tokenized[BIG_INFO_STRING + MAX_STRING_TOKENS];
	char cmd[BIG_INFO_STRING];
	char args[BIG_INFO_STRING];	/* Cmd_ArgsFrom's */
	char args1[MAX_STRING_CHARS];	/* Cmd_Args's */
} tok_t;
static tok_t tok[2];

void Cmd_TokenizeString(const char *text_in) {
	tok_t *t = &tok[side];
	const char *text;
	char *textOut;

	tf("Cmd_TokenizeString %s\n", text_in ? text_in : "(null)");
	t->argc = 0;
	if (!text_in) return;
	Q_strncpyz(t->cmd, text_in, sizeof(t->cmd));
	text = text_in;
	textOut = t->tokenized;
	while (1) {
		if (t->argc == MAX_STRING_TOKENS) return;
		while (1) {
			while (*text && *text <= ' ') text++;
			if (!*text) return;
			if (text[0] == '/' && text[1] == '/') return;
			if (text[0] == '/' && text[1] == '*') {
				while (*text && (text[0] != '*' || text[1] != '/')) text++;
				if (!*text) return;
				text += 2;
			} else break;
		}
		if (*text == '"') {
			t->argv[t->argc++] = textOut;
			text++;
			while (*text && *text != '"') *textOut++ = *text++;
			*textOut++ = 0;
			if (!*text) return;
			text++;
			continue;
		}
		t->argv[t->argc++] = textOut;
		while (*text > ' ') {
			if (text[0] == '"') break;
			if (text[0] == '/' && text[1] == '/') break;
			if (text[0] == '/' && text[1] == '*') break;
			*textOut++ = *text++;
		}
		*textOut++ = 0;
		if (!*text) return;
	}
}
int Cmd_Argc(void) { return tok[side].argc; }
char *Cmd_Argv(int arg) {
	if ((unsigned)arg >= (unsigned)tok[side].argc) return "";
	return tok[side].argv[arg];
}
char *Cmd_ArgsFrom(int arg) {
	tok_t *t = &tok[side];
	int i;
	t->args[0] = 0;
	if (arg < 0) arg = 0;
	for (i = arg; i < t->argc; i++) {
		strcat(t->args, t->argv[i]);
		if (i != t->argc - 1) strcat(t->args, " ");
	}
	return t->args;
}
void Cmd_ArgvBuffer(int arg, char *buffer, int len) {
	tf("Cmd_ArgvBuffer %d %ld %d\n", arg, P(buffer), len);
	Q_strncpyz(buffer, Cmd_Argv(arg), len);
}
void Cmd_ArgsBuffer(char *buffer, int len) {
	tok_t *t = &tok[side];
	int i;
	tf("Cmd_ArgsBuffer %ld %d\n", P(buffer), len);
	t->args1[0] = 0;
	for (i = 1; i < t->argc; i++) {
		Q_strcat(t->args1, sizeof(t->args1), t->argv[i]);
		if (i != t->argc - 1) Q_strcat(t->args1, sizeof(t->args1), " ");
	}
	Q_strncpyz(buffer, t->args1, len);
}
static unsigned long long tok_hash(int s) {
	unsigned long long h = 0xcbf29ce484222325ULL ^ (unsigned)tok[s].argc;
	int i;
	const char *p;
	for (i = 0; i < tok[s].argc; i++)
		for (p = tok[s].argv[i];; p++) { h ^= (unsigned char)*p; h *= 0x100000001b3ULL; if (!*p) break; }
	return h;
}

/* ---- the rest of the engine ------------------------------------------ */

static int vm_fail, vmcall_hi, api_mode, clip_mode;
static int msec[2];
static vm_t *fakevm[2] = { (vm_t *)&fakevm[0], (vm_t *)&fakevm[1] };

int Sys_Milliseconds(void) { tf("Sys_Milliseconds\n"); return msec[side] += 17; }
void SCR_UpdateScreen(void) { tf("SCR_UpdateScreen\n"); }
char *CopyString(const char *in) { tf("CopyString %s\n", in); return strdup(in); }
void Cbuf_ExecuteText(int exec_when, const char *text) { tf("Cbuf_ExecuteText %d %s\n", exec_when, text); }
int Hunk_MemoryRemaining(void) { tf("Hunk_MemoryRemaining\n"); return rv(); }
intptr_t CL_PC_SourceFileAndLine(intptr_t *args) {
	tf("CL_PC_SourceFileAndLine %ld %ld %ld\n", (long)args[1], (long)args[2], (long)args[3]);
	return rv() & 1;
}

/* the clipboard: nothing, or a string of the zone's */
char *Sys_GetClipboardData(void) {
	char *s;
	int n;
	tf("Sys_GetClipboardData %d\n", clip_mode != 0);
	if (!clip_mode) return NULL;
	n = clip_mode == 1 ? rv() & 63 : 2000 + (rv() & 1023);
	s = malloc(n + 1);
	memset(s, 'c' + (rv() & 7), n);
	s[n] = 0;
	return s;
}
void Z_Free(void *p) { tf("Z_Free %d\n", (int)strlen(p)); free(p); }

/* keys */
static char keyname[2][400];
char *Key_KeynumToString(int keynum) {
	tf("Key_KeynumToString %d\n", keynum);
	if (keynum >= 0 && keynum < 256) Com_sprintf(keyname[side], sizeof(keyname[side]), "K%d", keynum);
	else { int n = rv() & 255; memset(keyname[side], 'x', n); keyname[side][n] = 0; }
	return keyname[side];
}
char *Key_GetBinding(int keynum) {
	int r = rv();
	tf("Key_GetBinding %d\n", (r & 3) != 0);
	if (!(r & 3)) return NULL;
	if ((r & 3) == 3) { int n = 200 + (rv() & 127); memset(keyname[side], 'b', n); keyname[side][n] = 0; }
	else Com_sprintf(keyname[side], sizeof(keyname[side]), "+attack%d", keynum);
	return keyname[side];
}
void Key_SetBinding(int keynum, const char *binding) { tf("Key_SetBinding %d %s\n", keynum, binding); }
qboolean Key_IsDown(int keynum) { tf("Key_IsDown %d\n", keynum); return rv(); }
qboolean Key_GetOverstrikeMode(void) { tf("Key_GetOverstrikeMode\n"); return rv(); }
void Key_SetOverstrikeMode(qboolean state) { tf("Key_SetOverstrikeMode %u\n", (unsigned)state); }
void Key_ClearStates(void) { tf("Key_ClearStates\n"); }

/* addresses: a string's, the same for the same string */
static unsigned long long shash(const char *s) {
	unsigned long long h = 0xcbf29ce484222325ULL;
	for (; *s; s++) { h ^= (unsigned char)*s; h *= 0x100000001b3ULL; }
	return h;
}
static void adr_of(const char *s, netadr_t *a) {
	unsigned long long h = shash(s);
	memset(a, 0, sizeof(*a));
	a->type = NA_IP;
	a->ip[0] = (byte)(h >> 8) & 3;
	a->ip[1] = (byte)(h >> 16) & 1;
	a->ip[2] = (byte)(h >> 24);
	a->ip[3] = (byte)(h >> 32);
	a->port = (unsigned short)(27960 + ((h >> 40) & 3));
}
qboolean NET_StringToAdr(const char *s, netadr_t *a) {
	tf("NET_StringToAdr %s %ld\n", s, P(a));
	if (!a) return qfalse;
	adr_of(s, a);
	return (shash(s) & 7) ? rv() | 1 : 0;
}
qboolean NET_CompareAdr(netadr_t a, netadr_t b) {
	return a.type == b.type && !memcmp(a.ip, b.ip, 4) && a.port == b.port;
}
static char adrbuf[2][64];
const char *NET_AdrToString(netadr_t a) {
	Com_sprintf(adrbuf[side], sizeof(adrbuf[side]), "%d:%d.%d.%d.%d:%d", (int)a.type, a.ip[0], a.ip[1], a.ip[2], a.ip[3], a.port);
	return adrbuf[side];
}
void NET_VMSendPacket(intptr_t *args) { tf("NET_VMSendPacket %ld %ld %ld\n", (long)args[1], (long)args[2], (long)args[3]); }

/* the server browser's pings */
int CL_GetPingQueueCount(void) { tf("CL_GetPingQueueCount\n"); return rv() & 31; }
void CL_ClearPing(int n) { tf("CL_ClearPing %d\n", n); }
void CL_GetPing(int n, char *buf, int buflen, int *pingtime) {
	tf("CL_GetPing %d %ld %d %ld\n", n, P(buf), buflen, P(pingtime));
	if (buf && buflen > 0) Q_strncpyz(buf, "1.2.3.4:27960", buflen);
	if (pingtime) *pingtime = rv();
}
void CL_GetPingInfo(int n, char *buf, int buflen) {
	tf("CL_GetPingInfo %d %ld %d\n", n, P(buf), buflen);
	if (buf && buflen > 0) Q_strncpyz(buf, "\\hostname\\x\\ping\\40", buflen);
}
qboolean CL_UpdateVisiblePings_f(int source) { tf("CL_UpdateVisiblePings_f %d\n", source); return rv(); }
int CL_ServerStatus(char *serverAddress, char *serverStatusString, int maxLen) {
	tf("CL_ServerStatus %s %ld %d\n", serverAddress ? serverAddress : "(null)", P(serverStatusString), maxLen);
	if (serverStatusString && maxLen > 0) Q_strncpyz(serverStatusString, "\\status\\1", maxLen);
	return rv() & 1;
}
qboolean CL_CDKeyValidate(const char *key, const char *checksum) {
	tf("CL_CDKeyValidate %s %s\n", key, checksum ? checksum : "(null)");
	return rv();
}

/* servercache.dat: missing, or a header (three counts, a size) and the lists */
#define CACHE_LISTS ((int)(sizeof(cls.globalServers) + sizeof(cls.favoriteServers) + sizeof(cls.mplayerServers)))
static int cache_mode, cache_hdr[4], cache_len, fpos[2];
static byte *cache_data; /* the lists' bytes */
int FS_SV_FOpenFileRead(const char *filename, fileHandle_t *fp) {
	tf("FS_SV_FOpenFileRead %s\n", filename);
	fpos[side] = 0;
	if (!cache_mode) { *fp = 0; return -1; }
	*fp = 7;
	return cache_len;
}
fileHandle_t FS_SV_FOpenFileWrite(const char *filename) { tf("FS_SV_FOpenFileWrite %s\n", filename); return rv() & 63; }
int FS_Read(void *buffer, int len, fileHandle_t f) {
	byte *b = buffer;
	int n = 0;
	tf("FS_Read %d %d\n", len, f);
	while (n < len && fpos[side] < cache_len) {
		int p = fpos[side];
		if (p < 16) { b[n++] = ((byte *)cache_hdr)[p]; fpos[side]++; continue; }
		{
			int o = (p - 16) % CACHE_LISTS;
			int k = len - n < cache_len - p ? len - n : cache_len - p;
			if (k > CACHE_LISTS - o) k = CACHE_LISTS - o;
			memcpy(b + n, cache_data + o, k);
			n += k;
			fpos[side] += k;
		}
	}
	return n;
}

/* the ui's files */
int FS_FOpenFileByMode(const char *qpath, fileHandle_t *f, fsMode_t mode) {
	tf("FS_FOpenFileByMode %s %ld %u\n", qpath, P(f), (unsigned)mode);
	if (f) *f = rv() & 63;
	return rv();
}
int FS_Read2(void *buffer, int len, fileHandle_t f) {
	tf("FS_Read2 %ld %d %d\n", P(buffer), len, f);
	if (buffer && len > 0) fill(buffer, len);
	return len;
}
int FS_Write(const void *buffer, int len, fileHandle_t f) {
	tf("FS_Write %d %d\n", len, f);
	tp("buffer", buffer, len);
	if (P(buffer) == -2 && len > 0) th(buffer, len); /* the cache's, from cls */
	return len;
}
void FS_FCloseFile(fileHandle_t f) { tf("FS_FCloseFile %d\n", f); }
int FS_Seek(fileHandle_t f, long offset, int origin) { tf("FS_Seek %d %ld %d\n", f, offset, origin); return rv(); }
int FS_GetFileList(const char *path, const char *extension, char *listbuf, int bufsize) {
	int n;
	tf("FS_GetFileList %s %s %ld %d\n", path, extension, P(listbuf), bufsize);
	if (!listbuf || bufsize <= 0) return 0;
	n = rv() & 127;
	if (n >= bufsize) n = bufsize - 1;
	memset(listbuf, 'f', n);
	listbuf[n] = 0;
	return rv() & 15;
}

/* sound, time, cinematics */
sfxHandle_t S_RegisterSound(const char *sample, qboolean compressed) { tf("S_RegisterSound %s %u\n", sample, (unsigned)compressed); return rv() & 1023; }
void S_StartLocalSound(sfxHandle_t sfx, int channelNum) { tf("S_StartLocalSound %d %d\n", sfx, channelNum); }
void S_StartBackgroundTrack(const char *intro, const char *loop) { tf("S_StartBackgroundTrack %s %s\n", intro, loop); }
void S_StopBackgroundTrack(void) { tf("S_StopBackgroundTrack\n"); }
int Com_RealTime(qtime_t *qtime) { tf("Com_RealTime\n"); tp("qtime", qtime, 0); fill(qtime, sizeof(qtime_t)); return rv(); }
int CIN_PlayCinematic(const char *name, int x, int y, int w, int h, int bits) { tf("CIN_PlayCinematic %s %d %d %d %d %d\n", name, x, y, w, h, bits); return rv() % 16; }
e_status CIN_StopCinematic(int handle) { tf("CIN_StopCinematic %d\n", handle); return (e_status)rv(); }
e_status CIN_RunCinematic(int handle) { tf("CIN_RunCinematic %d\n", handle); return (e_status)rv(); }
void CIN_DrawCinematic(int handle) { tf("CIN_DrawCinematic %d\n", handle); }
void CIN_SetExtents(int handle, int x, int y, int w, int h) { tf("CIN_SetExtents %d %d %d %d %d\n", handle, x, y, w, h); }

/* the VM */
vm_t *VM_Create(const char *module, intptr_t (*systemCalls)(intptr_t *), vmInterpret_t interpret) {
	tf("VM_Create %s %d %d\n", module, (int)interpret, systemCalls == (side ? CL_UISystemCalls : ref_CL_UISystemCalls));
	return vm_fail ? NULL : fakevm[side];
}
void VM_Free(vm_t *vm) { tf("VM_Free %d\n", vm == fakevm[side] ? 1 : vm ? 2 : 0); }
intptr_t QDECL VM_Call(vm_t *vm, int callnum, ...) {
	va_list ap;
	unsigned long long hi = (unsigned long long)(unsigned)vmcall_hi << 32;
	tf("VM_Call %d %d\n", vm == fakevm[side] ? 1 : vm ? 2 : 0, callnum);
	va_start(ap, callnum);
	if (callnum == UI_INIT || callnum == UI_CONSOLE_COMMAND) tf("  %d\n", va_arg(ap, int));
	va_end(ap);
	if (callnum == UI_GETAPIVERSION) {
		static const int v[] = { UI_API_VERSION, 4, 5, 7, 0 };
		return (intptr_t)(hi | (unsigned)v[api_mode]);
	}
	return (intptr_t)(hi | (unsigned)(rv() & 3));
}

/* the renderer */
static qhandle_t r_reg(const char *what, const char *name) { tf("%s %s\n", what, name); return rv() & 1023; }
static qhandle_t r_model(const char *n) { return r_reg("RegisterModel", n); }
static qhandle_t r_skin(const char *n) { return r_reg("RegisterSkin", n); }
static qhandle_t r_shader(const char *n) { return r_reg("RegisterShader", n); }
static qhandle_t r_shadernomip(const char *n) { return r_reg("RegisterShaderNoMip", n); }
static void r_loadworld(const char *n) { tf("LoadWorld %s\n", n); }
static void r_endreg(void) { tf("EndRegistration\n"); }
static void r_clearscene(void) { tf("ClearScene\n"); }
static void r_addrefentity(const refEntity_t *e) { tf("AddRefEntityToScene\n"); tp("ent", e, sizeof(refEntity_t)); }
static void r_addpoly(qhandle_t shader, int numVerts, const polyVert_t *verts, int num) {
	tf("AddPolyToScene %d %d %d\n", shader, numVerts, num);
	tp("verts", verts, numVerts > 0 && num > 0 ? (long)numVerts * num * (long)sizeof(polyVert_t) : 0);
}
static int r_lightforpoint(vec3_t point, vec3_t ambient, vec3_t directed, vec3_t dir) {
	tf("LightForPoint\n");
	tp("point", point, 12);
	tp("ambient", ambient, 0);
	tp("directed", directed, 0);
	tp("dir", dir, 0);
	fill(ambient, 12);
	fill(directed, 12);
	fill(dir, 12);
	return rv() & 1;
}
static void r_light(const char *what, const vec3_t org, float i, float r, float g, float b) {
	float f[4] = { i, r, g, b };
	tf("%s\n", what);
	th(f, sizeof(f));
	tp("org", org, 12);
}
static void r_addlight(const vec3_t org, float i, float r, float g, float b) { r_light("AddLightToScene", org, i, r, g, b); }
static void r_addaddlight(const vec3_t org, float i, float r, float g, float b) { r_light("AddAdditiveLightToScene", org, i, r, g, b); }
static void r_renderscene(const refdef_t *fd) { tf("RenderScene\n"); tp("fd", fd, sizeof(refdef_t)); }
static void r_setcolor(const float *rgba) { tf("SetColor\n"); tp("rgba", rgba, 16); }
static void r_drawstretchpic(float x, float y, float w, float h, float s1, float t1, float s2, float t2, qhandle_t shader) {
	float f[8] = { x, y, w, h, s1, t1, s2, t2 };
	tf("DrawStretchPic %d\n", shader);
	th(f, sizeof(f));
}
static void r_modelbounds(qhandle_t model, vec3_t mins, vec3_t maxs) {
	tf("ModelBounds %d\n", model);
	tp("mins", mins, 0);
	tp("maxs", maxs, 0);
	fill(mins, 12);
	fill(maxs, 12);
}
static int r_lerptag(orientation_t *tag, qhandle_t model, int startFrame, int endFrame, float frac, const char *tagName) {
	tf("LerpTag %d %d %d %s\n", model, startFrame, endFrame, tagName);
	th(&frac, 4);
	tp("tag", tag, 0);
	fill(tag, sizeof(orientation_t));
	return rv() & 1;
}
static int r_markfragments(int numPoints, const vec3_t *points, const vec3_t projection, int maxPoints, vec3_t pointBuffer, int maxFragments, markFragment_t *fragmentBuffer) {
	tf("MarkFragments %d %d %d\n", numPoints, maxPoints, maxFragments);
	tp("points", points, 12L * (numPoints < 1 ? 1 : numPoints));
	tp("projection", projection, 12);
	tp("pointBuffer", pointBuffer, 0);
	tp("fragmentBuffer", fragmentBuffer, 0);
	if (maxPoints > 0) fill(pointBuffer, 12L * maxPoints);
	if (maxFragments > 0) fill(fragmentBuffer, (long)sizeof(markFragment_t) * maxFragments);
	return rv() & 15;
}
static void r_registerfont(const char *name, int size, fontInfo_t *font) {
	tf("RegisterFont %s %d\n", name, size);
	tp("font", font, 0);
	fill(font, sizeof(fontInfo_t));
}
static void r_remap(const char *a, const char *b, const char *c) { tf("RemapShader %s %s %s\n", a, b, c); }
static qboolean r_entitytoken(char *buffer, int size) {
	tf("GetEntityToken %ld %d\n", P(buffer), size);
	if (buffer && size > 0) {
		int n = rv() & 31;
		if (n >= size) n = size - 1;
		memset(buffer, 'k', n);
		buffer[n] = 0;
	}
	return rv() & 1;
}
static qboolean r_inpvs(const vec3_t p1, const vec3_t p2) {
	tf("inPVS\n");
	tp("p1", p1, 12);
	tp("p2", p2, 12);
	return rv() & 1;
}

/* the bot library's script parser */
static int pc_define(char *s) { tf("PC_AddGlobalDefine %s\n", s); return rv() & 1; }
static int pc_load(const char *s) { tf("PC_LoadSourceHandle %s\n", s); return rv() & 63; }
static int pc_free(int h) { tf("PC_FreeSourceHandle %d\n", h); return rv() & 1; }
static int pc_read(int h, pc_token_t *t) {
	tf("PC_ReadTokenHandle %d\n", h);
	tp("token", t, 0);
	if (t) {
		fill(t, sizeof(pc_token_t));
		t->string[rv() & 255] = 0;
	}
	return rv() & 1;
}
static int pc_fileline(int h, char *filename, int *line) {
	int n = (rv() & 0x7fffffff) % 300;
	tf("PC_SourceFileAndLine %d\n", h);
	memset(filename, 'a' + (rv() & 15), n);
	filename[n] = 0;
	*line = rv();
	return (rv() & 7) != 0;
}
static botlib_export_t bl;

/* ---- random numbers -------------------------------------------------- */

static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }
static unsigned long long rnd64(void) { return (unsigned long long)rnd() << 32 | rnd(); }

static const char textchars[] = "abcdefghijklmnopqrstuvwxyz0123456789 _-.\\\"%;/:@^*";
static void rstring(char *out, int len) {
	int i;
	for (i = 0; i < len; i++) out[i] = rn(16) ? textchars[rn(sizeof(textchars) - 1)] : (char)(1 + rn(255));
	out[len] = 0;
}

static int pick_float_bits(void) {
	static const float odd[] = { 0.0f, -0.0f, 1.0f, -1.0f, 0.5f, 3.14159265f, 1e30f, -1e30f, 1e-40f, 65535.5f, 2147483648.0f, -2147483904.0f };
	float f;
	int v;
	switch (rn(6)) {
	case 0: f = odd[rn(12)]; break;
	case 1: v = (int)rnd(); return v; /* anything, NaNs included */
	case 2: f = INFINITY; if (rn(2)) f = -f; break;
	default: f = (float)(rn(200000) - 100000) / (1 + rn(64)); break;
	}
	memcpy(&v, &f, 4);
	return v;
}


/* ---- the client's state, the same on both sides ---------------------- */

#define BOTH(stmt) do { int s_; for (s_ = 0; s_ < 2; s_++) { side = s_; stmt; } } while (0)

static const char *adrpool[] = { "1.2.3.4:27960", "10.0.0.1:27961", "urt.example:27960", "localhost", "192.168.1.20:27960",
	"5.6.7.8", "bad address", "", "203.0.113.7:1", "198.51.100.2:27962", "a:b:c", "255.255.255.255:65535" };
#define NADR ((int)(sizeof(adrpool) / sizeof(adrpool[0])))

/* a random string into a field, mostly ended inside it */
static void rfield(char *f, int size) {
	int n = rn(4) ? rn(size < 40 ? size : 40) : rn(size);
	rstring(f, n);
	if (rn(30) == 0) memset(f, 'z', size); /* no end */
}
static void rand_server(serverInfo_t *s) {
	unsigned long long *w = (unsigned long long *)s;
	int i;
	for (i = 0; i < (int)(sizeof(*s) / 8); i++) w[i] = rnd64();
	adr_of(adrpool[rn(NADR)], &s->adr);
	rfield(s->hostName, sizeof(s->hostName));
	rfield(s->mapName, sizeof(s->mapName));
	rfield(s->game, sizeof(s->game));
	rfield(s->modversion, sizeof(s->modversion));
	if (rn(4)) { s->clients = rn(20); s->ping = rn(4) ? rn(300) : -1; s->gameType = rn(10); s->visible = rn(2); }
}
static int pick_count(int max) {
	switch (rn(10)) {
	case 0: return -1;
	case 1: return 0;
	case 2: return max;
	case 3: return max - 1;
	default: return rn(rn(2) ? 6 : max);
	}
}
/* a list: random servers, a count */
static void make_list(serverInfo_t *s, int max, int *count) {
	int i, n = max < 160 ? max : 40 + rn(200);
	for (i = 0; i < n; i++) rand_server(&s[i]);
	if (n < max && rn(4) == 0) { for (; i < max; i++) rand_server(&s[i]); }
	*count = pick_count(max);
}

/* configstring i, set in the gamestate the same way as the client does */
static void set_cs(int i, const char *s) {
	gameState_t *gs = &CL->gameState;
	gameState_t old = *gs;
	int j;
	memset(gs, 0, sizeof(*gs));
	gs->dataCount = 1;
	for (j = 0; j < MAX_CONFIGSTRINGS; j++) {
		const char *d = j == i ? s : old.stringData + old.stringOffsets[j];
		int len = strlen(d);
		if (!d[0]) continue;
		if (len + 1 + gs->dataCount > MAX_GAMESTATE_CHARS) continue;
		gs->stringOffsets[j] = gs->dataCount;
		memcpy(gs->stringData + gs->dataCount, d, len + 1);
		gs->dataCount += len + 1;
	}
}

static void state_reset(void) {
	int i;
	memset(&cl, 0, sizeof(cl));
	memset(&ref_cl, 0, sizeof(cl));
	memset(&clc, 0, sizeof(clc));
	memset(&ref_clc, 0, sizeof(clc));
	memset(&ref_cls, 0, sizeof(cls));
	uivm = ref_uivm = NULL;
	{
		byte *b = (byte *)&ref_cls.glconfig;
		for (i = 0; i < (int)sizeof(glconfig_t); i++) b[i] = (byte)rnd();
	}
	make_list(ref_cls.localServers, MAX_OTHER_SERVERS, &ref_cls.numlocalservers);
	make_list(ref_cls.globalServers, MAX_GLOBAL_SERVERS, &ref_cls.numglobalservers);
	make_list(ref_cls.favoriteServers, MAX_OTHER_SERVERS, &ref_cls.numfavoriteservers);
	make_list(ref_cls.mplayerServers, MAX_OTHER_SERVERS, &ref_cls.nummplayerservers);
	ref_cls.numGlobalServerAddresses = rn(100);
	ref_cls.state = rn(CA_ACTIVE + 1);
	ref_cls.realtime = rn(1000000);
	ref_cls.keyCatchers = rn(16);
	rfield(ref_cls.servername, sizeof(ref_cls.servername));
	rfield(ref_cls.updateInfoString, sizeof(ref_cls.updateInfoString));
	rfield(ref_clc.serverMessage, sizeof(ref_clc.serverMessage));
	adr_of(adrpool[rn(NADR)], &ref_clc.serverAddress);
	ref_clc.connectPacketCount = rn(10);
	ref_clc.demoplaying = rn(4) == 0;
	ref_cl.snap.ps.clientNum = rn(4) ? rn(MAX_CLIENTS) : (int)rnd();
	cl = ref_cl;
	clc = ref_clc;
	cls = ref_cls;
	BOTH(set_cs(CS_SERVERINFO, "\\mapname\\ut4_abbey\\sv_hostname\\test"));
	for (i = 0; i < 40; i++) {
		char b[1100];
		int k = rn(MAX_CONFIGSTRINGS);
		rstring(b, rn(10) ? rn(60) : rn(1050));
		BOTH(set_cs(k, b));
	}
	if (rn(2)) BOTH(set_cs(MAX_CONFIGSTRINGS - 1, "last"));
	for (i = 0; i < 34; i++) ref_cl_cdkey[i] = rn(3) ? 'A' + rn(26) : (char)rnd();
	memcpy(cl_cdkey, ref_cl_cdkey, sizeof(cl_cdkey));
	cvar_modifiedFlags = ref_cvar_modifiedFlags = rn(2) ? 0 : (int)rnd() & ~CVAR_ARCHIVE;

	memset(tok, 0, sizeof(tok));
	BOTH(ncvars[side] = 0; memset(cvars[side], 0, sizeof(cvars[side])); memset(cvar_ret[side], 0, sizeof(cvar_ret[side]));
		cv_make("vm_ui", "2", 0); cv_make("fs_game", "q3ut4", 0); cv_make("ui_modversion", "4.3.4", 0));
	msec[0] = msec[1] = rn(100000);
	cl_connectedToPureServer = rn(2);
	cl_connectedToCheatServer = rn(2);
	vm_fail = clip_mode = cache_mode = 0;
	api_mode = rn(4) ? 0 : rn(5);
	vmcall_hi = rn(3) ? 0 : (int)rnd();
	if (rn(3)) {
		/* a ui already running */
		uivm = fakevm[1];
		ref_uivm = fakevm[0];
		cls.uiStarted = ref_cls.uiStarted = qtrue;
	}
	for (i = 0; i < VMSIZE; i++) vmmem[0][i] = rn(4) ? 0 : (byte)rnd();
	memcpy(vmmem[1], vmmem[0], VMSIZE);
}

/* servercache.dat for the next read: missing, whole, short, or the wrong
   size; its counts good or not */
static void cache_make(void) {
	int k = rn(10);
	static const int odd[] = { -1, -2, MAX_OTHER_SERVERS + 1, MAX_GLOBAL_SERVERS + 1, 0x7fffffff, (int)0x80000000, 100000 };
	cache_mode = k != 0;
	cache_hdr[0] = rn(3) ? rn(MAX_GLOBAL_SERVERS + 1) : rn(2) ? MAX_GLOBAL_SERVERS : odd[rn(7)];
	cache_hdr[1] = rn(3) ? rn(MAX_OTHER_SERVERS + 1) : rn(2) ? MAX_OTHER_SERVERS : odd[rn(7)];
	cache_hdr[2] = rn(3) ? rn(MAX_OTHER_SERVERS + 1) : rn(2) ? MAX_OTHER_SERVERS : odd[rn(7)];
	cache_hdr[3] = rn(6) ? CACHE_LISTS : rn(2) ? CACHE_LISTS - 1 : (int)rnd();
	cache_len = 16 + CACHE_LISTS;
	if (k == 1) cache_len = rn(16); /* short: in the header */
	if (k == 2) cache_len = 16 + rn(CACHE_LISTS); /* short: in the lists */
	if (rn(8) == 0) {
		/* new lists */
		serverInfo_t *s = (serverInfo_t *)cache_data;
		int i, n = CACHE_LISTS / (int)sizeof(serverInfo_t);
		for (i = 0; i < n; i += 1 + rn(40)) rand_server(&s[i]);
	}
}

/* ---- system calls ---------------------------------------------------- */

static intptr_t args[16];

static void vm_put(intptr_t addr, const void *data, int n) {
	if (addr <= 0 || addr >= VMSIZE) return;
	if (n > VMSIZE - addr) n = VMSIZE - addr;
	memcpy(vmmem[0] + addr, data, n);
	memcpy(vmmem[1] + addr, data, n);
}

/* an address for room bytes: mostly inside, sometimes not */
static intptr_t gaddr(long room, int allow0, int aligned) {
	int k = rn(60);
	intptr_t a;
	if (room > VMSIZE - 64) room = VMSIZE - 64;
	if (room < 0) room = 0;
	if (k == 0 && allow0) return 0;
	if (k == 1) return VMSIZE - rn(room + 8);
	if (k == 2) return rn(2) ? -1 - rn(1000) : (intptr_t)VMSIZE + rn(1000);
	if (k == 3) return (intptr_t)(rnd64() | 16);
	a = 8 + rn(VMSIZE - room - 16);
	return aligned ? a & ~3 : a;
}

static const char *strpool[] = { "snd_restart", "vid_restart", "quit", "quit\n", "snd_restartx", "SND_RESTART", "quitx", "vid_restar",
	"ui_modversion", "fs_game", "vm_ui", "", "%s%s%n", "music/a.wav", "video/x.roq", "ui/menus.txt", "connect 1.2.3.4" };
/* a string in the VM's memory (never 0) */
static intptr_t gstr_s(const char *s) {
	int len = strlen(s);
	intptr_t a;
	if (rn(40) == 0) {
		/* no terminator before the end */
		a = VMSIZE - len;
		if (a <= 0 || len == 0) a = VMSIZE - 1 - rn(8);
		else { vm_put(a, s, len); return a; }
	} else a = gaddr(len + 1, 0, 0);
	if (a == 0) a = 8;
	vm_put(a, s, len + 1);
	return a;
}
static intptr_t gstr(void) {
	char s[1200];
	if (rn(3)) Q_strncpyz(s, strpool[rn(sizeof(strpool) / sizeof(strpool[0]))], sizeof(s));
	else rstring(s, rn(10) ? rn(60) : rn(1100));
	return gstr_s(s);
}
static intptr_t gadr(void) { return rn(8) ? gstr_s(adrpool[rn(NADR)]) : gstr(); }
static intptr_t gvec(int allow0) {
	intptr_t a = gaddr(12, allow0, rn(4));
	int v[3];
	v[0] = pick_float_bits();
	v[1] = pick_float_bits();
	v[2] = pick_float_bits();
	vm_put(a, v, 12);
	return a;
}
static intptr_t gint(void) {
	switch (rn(10)) {
	case 0: return (intptr_t)rnd64();
	case 1: return (int)rnd();
	case 2: return -rn(100);
	default: return rn(rn(2) ? 16 : 5000);
	}
}
static intptr_t gflt(void) {
	intptr_t v = (unsigned)pick_float_bits();
	if (rn(8) == 0) v |= (intptr_t)((unsigned long long)rnd() << 32);
	return v;
}
/* a buffer length (0 is Q_strncpyz's ERR_FATAL, an error like another here) */
static intptr_t glen1(void) {
	switch (rn(14)) {
	case 0: return 1;
	case 1: return -1 - rn(100);
	case 2: return VMSIZE + rn(1000);
	case 3: return (intptr_t)rnd64();
	case 4: return 2;
	default: return 1 + rn(rn(4) ? 64 : 2000);
	}
}
static intptr_t glen(void) { return rn(10) == 0 ? 0 : glen1(); }
#define glen1 glen
static intptr_t gcount(int max) {
	switch (rn(12)) {
	case 0: return -1 - rn(4);
	case 1: return 0;
	case 2: return (intptr_t)rnd64();
	case 3: return 100000 + rn(100000);
	default: return rn(max);
	}
}
static intptr_t gsource(void) {
	switch (rn(16)) {
	case 0: return -1;
	case 1: return AS_FAVORITES + 1;
	case 2: return (intptr_t)rnd64();
	default: return rn(AS_FAVORITES + 1);
	}
}
/* a server number for a source: in its list, at its ends, outside */
static intptr_t gserver(intptr_t source) {
	int max = source == AS_GLOBAL ? MAX_GLOBAL_SERVERS : MAX_OTHER_SERVERS, count = 0;
	if (source == AS_LOCAL) count = ref_cls.numlocalservers;
	if (source == AS_GLOBAL) count = ref_cls.numglobalservers;
	if (source == AS_FAVORITES) count = ref_cls.numfavoriteservers;
	if (source == AS_MPLAYER) count = ref_cls.nummplayerservers;
	switch (rn(14)) {
	case 0: return -1;
	case 1: return max;
	case 2: return max - 1;
	case 3: return count;
	case 4: return (intptr_t)rnd64();
	case 5: return -2 - rn(100);
	case 6: return MAX_GLOBAL_SERVERS - 1;
	default: return count > 0 ? rn(count) : rn(4);
	}
}
/* the room for len bytes, for picking an address that fits */
static long room(intptr_t len) { return len < 0 || len > VMSIZE ? 0 : (long)len; }
static intptr_t gbuf(intptr_t len) { return gaddr(room(len), 0, 0); }

static const int handled[] = {
	UI_ERROR, UI_PRINT, UI_MILLISECONDS, UI_CVAR_REGISTER, UI_CVAR_UPDATE, UI_CVAR_SET, UI_CVAR_VARIABLEVALUE,
	UI_CVAR_VARIABLESTRINGBUFFER, UI_CVAR_SETVALUE, UI_CVAR_RESET, UI_CVAR_CREATE, UI_CVAR_INFOSTRINGBUFFER, UI_ARGC,
	UI_ARGV, UI_CMD_EXECUTETEXT, UI_FS_FOPENFILE, UI_FS_READ, UI_FS_WRITE, UI_FS_FCLOSEFILE, UI_FS_GETFILELIST,
	UI_FS_SEEK, UI_R_REGISTERMODEL, UI_R_REGISTERSKIN, UI_R_REGISTERSHADERNOMIP, UI_R_CLEARSCENE,
	UI_R_ADDREFENTITYTOSCENE, UI_R_ADDPOLYTOSCENE, UI_R_ADDLIGHTTOSCENE, UI_R_RENDERSCENE, UI_R_SETCOLOR,
	UI_R_DRAWSTRETCHPIC, UI_R_MODELBOUNDS, UI_UPDATESCREEN, UI_CM_LERPTAG, UI_S_REGISTERSOUND, UI_S_STARTLOCALSOUND,
	UI_KEY_KEYNUMTOSTRINGBUF, UI_KEY_GETBINDINGBUF, UI_KEY_SETBINDING, UI_KEY_ISDOWN, UI_KEY_GETOVERSTRIKEMODE,
	UI_KEY_SETOVERSTRIKEMODE, UI_KEY_CLEARSTATES, UI_KEY_GETCATCHER, UI_KEY_SETCATCHER, UI_GETCLIPBOARDDATA,
	UI_GETCLIENTSTATE, UI_GETGLCONFIG, UI_GETCONFIGSTRING, UI_LAN_LOADCACHEDSERVERS, UI_LAN_SAVECACHEDSERVERS,
	UI_LAN_ADDSERVER, UI_LAN_REMOVESERVER, UI_LAN_GETPINGQUEUECOUNT, UI_LAN_CLEARPING, UI_LAN_GETPING,
	UI_LAN_GETPINGINFO, UI_LAN_GETSERVERCOUNT, UI_LAN_GETSERVERADDRESSSTRING, UI_LAN_GETSERVERINFO,
	UI_LAN_GETSERVERPING, UI_LAN_MARKSERVERVISIBLE, UI_LAN_SERVERISVISIBLE, UI_LAN_UPDATEVISIBLEPINGS,
	UI_LAN_RESETPINGS, UI_LAN_SERVERSTATUS, UI_LAN_COMPARESERVERS, UI_MEMORY_REMAINING, UI_GET_CDKEY, UI_SET_CDKEY,
	UI_SET_PBCLSTATUS, UI_R_REGISTERFONT, UI_MEMSET, UI_MEMCPY, UI_STRNCPY, UI_SIN, UI_COS, UI_ATAN2, UI_SQRT,
	UI_FLOOR, UI_CEIL, UI_PC_ADD_GLOBAL_DEFINE, UI_PC_LOAD_SOURCE, UI_PC_FREE_SOURCE, UI_PC_READ_TOKEN,
	UI_PC_SOURCE_FILE_AND_LINE, UI_S_STOPBACKGROUNDTRACK, UI_S_STARTBACKGROUNDTRACK, UI_REAL_TIME,
	UI_CIN_PLAYCINEMATIC, UI_CIN_STOPCINEMATIC, UI_CIN_RUNCINEMATIC, UI_CIN_DRAWCINEMATIC, UI_CIN_SETEXTENTS,
	UI_R_REMAP_SHADER, UI_VERIFY_CDKEY, UI_NET_STRINGTOADR, UI_Q_VSNPRINTF, UI_NET_SENDPACKET, UI_COPYSTRING,
};
#define NHANDLED ((int)(sizeof(handled) / sizeof(handled[0])))
static int trap_ok[256], trap_calls[256];

static void gen_syscall(void) {
	int t, i;
	int k = rn(100);
	if (k < 5) {
		static const int bad[] = { UI_CM_LOADMODEL, UI_SYS_STARTPROCESS, UI_NET_COMPAREBASEADR, UI_NET_COMPAREBASEADR + 1, 99, UI_CEIL + 1, -1, 255 };
		args[0] = rn(4) ? bad[rn(8)] : (intptr_t)rnd64();
		return;
	}
	t = handled[rn(NHANDLED)];
	if (k < 30) {
		/* the server lists */
		static const int lan[] = { UI_LAN_ADDSERVER, UI_LAN_REMOVESERVER, UI_LAN_GETSERVERCOUNT, UI_LAN_GETSERVERADDRESSSTRING,
			UI_LAN_GETSERVERINFO, UI_LAN_GETSERVERPING, UI_LAN_MARKSERVERVISIBLE, UI_LAN_SERVERISVISIBLE, UI_LAN_RESETPINGS,
			UI_LAN_COMPARESERVERS, UI_LAN_ADDSERVER, UI_LAN_REMOVESERVER, UI_LAN_COMPARESERVERS, UI_GETCONFIGSTRING, UI_GET_CDKEY,
			UI_SET_CDKEY, UI_CMD_EXECUTETEXT };
		t = lan[rn(sizeof(lan) / sizeof(lan[0]))];
		if (rn(40) == 0) t = rn(2) ? UI_LAN_LOADCACHEDSERVERS : UI_LAN_SAVECACHEDSERVERS;
	}
	if ((t == UI_LAN_LOADCACHEDSERVERS || t == UI_LAN_SAVECACHEDSERVERS) && rn(4)) t = UI_LAN_GETSERVERCOUNT;
	memset(args, 0, sizeof(args));
	for (i = 1; i < 16; i++) args[i] = (intptr_t)rnd64(); /* what a call doesn't use */
	args[0] = t;
	switch (t) {
	case UI_PRINT: case UI_ERROR: case UI_CVAR_VARIABLEVALUE: case UI_CVAR_RESET: case UI_R_REGISTERMODEL: case UI_R_REGISTERSKIN:
	case UI_R_REGISTERSHADERNOMIP: case UI_PC_ADD_GLOBAL_DEFINE: case UI_PC_LOAD_SOURCE: case UI_COPYSTRING:
		args[1] = gstr();
		break;
	case UI_CVAR_REGISTER: args[1] = gaddr(sizeof(vmCvar_t), 1, rn(2)); args[2] = gstr(); args[3] = gstr(); args[4] = gint(); break;
	case UI_CVAR_UPDATE: {
		int h = rn(10) ? rn(8) : (int)rnd();
		args[1] = gaddr(sizeof(vmCvar_t), 1, 1);
		vm_put(args[1], &h, 4);
		break;
	}
	case UI_CVAR_SET: case UI_S_STARTBACKGROUNDTRACK: args[1] = gstr(); args[2] = gstr(); break;
	case UI_CVAR_SETVALUE: args[1] = gstr(); args[2] = gflt(); break;
	case UI_CVAR_CREATE: args[1] = rn(3) ? gstr_s(rn(2) ? "fs_game" : va("cv%d", rn(80))) : gstr(); args[2] = gstr(); args[3] = gint(); break;
	case UI_CVAR_VARIABLESTRINGBUFFER: args[1] = gstr(); args[3] = glen1(); args[2] = gbuf(args[3]); break;
	case UI_CVAR_INFOSTRINGBUFFER: case UI_ARGV: case UI_KEY_KEYNUMTOSTRINGBUF:
		args[1] = t == UI_KEY_KEYNUMTOSTRINGBUF && rn(2) ? rn(300) - 20 : gint();
		args[3] = glen1();
		args[2] = gbuf(args[3]);
		break;
	case UI_KEY_GETBINDINGBUF: args[1] = gint(); args[3] = glen1(); args[2] = gbuf(args[3]); break;
	case UI_CMD_EXECUTETEXT: args[1] = rn(4) ? rn(3) : gint(); args[2] = rn(3) ? gstr_s(strpool[rn(8)]) : gstr(); break;
	case UI_FS_FOPENFILE: args[1] = gstr(); args[2] = gaddr(4, 1, 1); args[3] = gint(); break;
	case UI_FS_READ: case UI_FS_WRITE: args[2] = glen(); args[1] = gaddr(room(args[2]), 1, 0); args[3] = rn(4) ? rn(64) : 0; break;
	case UI_FS_GETFILELIST: args[1] = gstr(); args[2] = gstr(); args[4] = glen(); args[3] = gaddr(room(args[4]), 1, 0); break;
	case UI_FS_FCLOSEFILE: case UI_KEY_ISDOWN: case UI_KEY_SETOVERSTRIKEMODE: case UI_KEY_SETCATCHER: case UI_LAN_CLEARPING:
	case UI_PC_FREE_SOURCE: case UI_CIN_STOPCINEMATIC: case UI_CIN_RUNCINEMATIC: case UI_CIN_DRAWCINEMATIC: case UI_LAN_UPDATEVISIBLEPINGS:
		args[1] = gint();
		break;
	case UI_FS_SEEK: args[1] = gint(); args[2] = gint(); args[3] = gint(); break;
	case UI_R_ADDREFENTITYTOSCENE: args[1] = gaddr(sizeof(refEntity_t), 1, 1); break;
	case UI_R_ADDPOLYTOSCENE: args[1] = gint(); args[2] = gcount(30); args[3] = gaddr(sizeof(polyVert_t) * room(args[2] > 1000 ? 0 : args[2]), 1, 1); break;
	case UI_R_ADDLIGHTTOSCENE: args[1] = gvec(1); for (i = 2; i <= 5; i++) args[i] = gflt(); break;
	case UI_R_RENDERSCENE: args[1] = gaddr(sizeof(refdef_t), 1, 1); break;
	case UI_R_SETCOLOR: args[1] = gaddr(16, 1, 1); break;
	case UI_R_DRAWSTRETCHPIC: for (i = 1; i <= 8; i++) args[i] = gflt(); args[9] = gint(); break;
	case UI_R_MODELBOUNDS: args[1] = gint(); args[2] = gvec(1); args[3] = gvec(1); break;
	case UI_CM_LERPTAG: args[1] = gaddr(sizeof(orientation_t), 1, 1); args[2] = gint(); args[3] = gint(); args[4] = gint(); args[5] = gflt(); args[6] = gstr(); break;
	case UI_S_REGISTERSOUND: args[1] = gstr(); args[2] = gint(); break;
	case UI_S_STARTLOCALSOUND: args[1] = gint(); args[2] = gint(); break;
	case UI_KEY_SETBINDING: args[1] = gint(); args[2] = gstr(); break;
	/* what cl_ui.c writes itself: never NULL (it would crash both) */
	case UI_GETCLIPBOARDDATA: args[2] = glen1(); args[1] = gbuf(args[2]); break;
	case UI_GETCLIENTSTATE: args[1] = gaddr(sizeof(uiClientState_t), 0, rn(4)); break;
	case UI_GETGLCONFIG: args[1] = gaddr(sizeof(glconfig_t), 0, rn(4)); break;
	case UI_GETCONFIGSTRING:
		args[1] = rn(3) == 0 ? CS_SERVERINFO : rn(10) ? rn(MAX_CONFIGSTRINGS) : rn(2) ? -1 - rn(3) : MAX_CONFIGSTRINGS + rn(3);
		args[3] = glen1();
		args[2] = gbuf(args[3]);
		break;
	case UI_LAN_ADDSERVER: args[1] = gsource(); args[2] = gstr(); args[3] = gadr(); break;
	case UI_LAN_REMOVESERVER: args[1] = gsource(); args[2] = gadr(); break;
	case UI_LAN_GETSERVERCOUNT: case UI_LAN_RESETPINGS: args[1] = gsource(); break;
	case UI_LAN_GETPING: args[1] = gint(); args[3] = glen(); args[2] = gaddr(room(args[3]), 1, 0); args[4] = gaddr(4, 0, rn(4)); break;
	case UI_LAN_GETPINGINFO: args[1] = gint(); args[3] = glen(); args[2] = gaddr(room(args[3]), 1, 0); break;
	case UI_LAN_GETSERVERADDRESSSTRING: case UI_LAN_GETSERVERINFO:
		args[1] = gsource();
		args[2] = gserver(args[1]);
		args[4] = glen1();
		args[3] = gbuf(args[4]);
		if (t == UI_LAN_GETSERVERINFO && rn(30) == 0) args[3] = 0; /* no buffer: nothing written */
		break;
	case UI_LAN_GETSERVERPING: case UI_LAN_SERVERISVISIBLE: args[1] = gsource(); args[2] = gserver(args[1]); break;
	case UI_LAN_MARKSERVERVISIBLE: args[1] = gsource(); args[2] = rn(4) ? gserver(args[1]) : -1; args[3] = rn(3) ? rn(2) : gint(); break;
	case UI_LAN_SERVERSTATUS:
		args[1] = rn(6) ? gadr() : 0;
		args[3] = glen();
		args[2] = rn(6) ? gaddr(room(args[3]), 0, 0) : 0;
		break;
	case UI_LAN_COMPARESERVERS:
		args[1] = gsource();
		args[2] = rn(8) ? rn(SORT_PING + 1) : gint();
		args[3] = rn(3) ? rn(2) : gint();
		args[4] = gserver(args[1]);
		args[5] = gserver(args[1]);
		break;
	case UI_GET_CDKEY: args[1] = gaddr(17, 0, 0); args[2] = gint(); break;
	case UI_SET_CDKEY: {
		char key[16];
		int j;
		for (j = 0; j < 16; j++) key[j] = 'a' + rn(26);
		args[1] = gaddr(16, 0, 0);
		vm_put(args[1], key, 16);
		break;
	}
	case UI_R_REGISTERFONT: args[1] = gstr(); args[2] = gint(); args[3] = gaddr(sizeof(fontInfo_t), 1, 1); break;
	case UI_MEMSET: args[3] = glen(); args[1] = gbuf(args[3]); args[2] = gint(); break;
	case UI_MEMCPY: args[3] = glen(); args[1] = gbuf(args[3]); args[2] = gbuf(args[3]); break;
	case UI_STRNCPY: args[3] = glen(); args[1] = gbuf(args[3]); args[2] = gstr(); break;
	case UI_SIN: case UI_COS: case UI_SQRT: case UI_FLOOR: case UI_CEIL: args[1] = gflt(); break;
	case UI_ATAN2: args[1] = gflt(); args[2] = gflt(); break;
	case UI_PC_READ_TOKEN: args[1] = gint(); args[2] = gaddr(sizeof(pc_token_t), 1, 1); break;
	case UI_PC_SOURCE_FILE_AND_LINE: args[1] = gint(); args[2] = gint(); args[3] = gint(); break;
	case UI_REAL_TIME: args[1] = gaddr(sizeof(qtime_t), 1, 1); break;
	case UI_CIN_PLAYCINEMATIC: args[1] = gstr(); for (i = 2; i <= 6; i++) args[i] = gint(); break;
	case UI_CIN_SETEXTENTS: for (i = 1; i <= 5; i++) args[i] = gint(); break;
	case UI_R_REMAP_SHADER: args[1] = gstr(); args[2] = gstr(); args[3] = gstr(); break;
	case UI_VERIFY_CDKEY: args[1] = gstr(); args[2] = rn(4) ? gstr() : 0; break;
	case UI_NET_STRINGTOADR: args[1] = gadr(); args[2] = gaddr(sizeof(netadr_t), 1, rn(2)); break;
	default: break; /* no arguments */
	}
}

/* ---- operations ------------------------------------------------------- */

enum { OP_SYSCALL, OP_STATE, OP_INIT, OP_SHUTDOWN, OP_GAMECOMMAND, OP_UNIQUE, OP_LOAD, OP_SAVE, OP_CATCHER, OP_LIST, OP_TOKENIZE, OP_KINDS };
static const char *opname[] = { "syscall", "state", "init", "shutdown", "gamecommand", "usesUniqueCDKey", "loadcache", "savecache", "catcher", "list", "tokenize" };

static int opkind, catcher;
static unsigned long long opsalt; /* what the engine returns varies from operation to operation */
static intptr_t rets[2], args_after[2][16];
static char tokline[600];

static void gen_op(void) {
	int k = rn(100);
	opsalt = rnd64();
	if (k < 70) opkind = OP_SYSCALL;
	else if (k < 80) opkind = OP_STATE;
	else if (k < 83) opkind = OP_INIT;
	else if (k < 84) opkind = OP_SHUTDOWN;
	else if (k < 86) opkind = OP_GAMECOMMAND;
	else if (k < 88) opkind = OP_UNIQUE;
	else if (k < 90) opkind = OP_LOAD;
	else if (k < 91) opkind = OP_SAVE;
	else if (k < 93) opkind = OP_CATCHER;
	else if (k < 97) opkind = OP_LIST;
	else opkind = OP_TOKENIZE;
	if (rn(6) == 0) cache_make();

	switch (opkind) {
	case OP_SYSCALL: gen_syscall(); break;
	case OP_STATE: {
		int w = rn(100);
		switch (rn(10)) {
		case 0: BOTH(CLS->state = w % (CA_ACTIVE + 2)); break;
		case 1: BOTH(CLC->demoplaying = w & 1); break;
		case 2: vm_fail = w < 20; cl_connectedToPureServer = rn(2); cl_connectedToCheatServer = rn(2); break;
		case 3: api_mode = rn(5); vmcall_hi = rn(3) ? 0 : (int)rnd(); break;
		case 4: { const char *g = w < 40 ? "" : w < 80 ? "q3ut4" : "x"; BOTH(cv_set("fs_game", g)); } break;
		case 5: { const char *v = rn(4) ? "2" : rn(2) ? "-1" : rn(2) ? "1e20" : "nan"; BOTH(cv_set("vm_ui", v)); } break;
		case 6: clip_mode = rn(3); break;
		case 7: BOTH(CLS->realtime += w); break;
		case 8: { int c = rn(4) ? rn(MAX_CLIENTS) : (int)rnd(); BOTH(CL->snap.ps.clientNum = c); } break;
		case 9: { char b[1100]; int i = rn(MAX_CONFIGSTRINGS); rstring(b, rn(4) ? rn(40) : rn(1050)); BOTH(set_cs(i, b)); } break;
		}
		break;
	}
	case OP_CATCHER: catcher = rn(4) ? rn(16) : (int)rnd(); break;
	case OP_LIST: {
		/* a count changes: the master's answer awaited (-1), full, empty */
		int which = rn(4), c = pick_count(which == 1 ? MAX_GLOBAL_SERVERS : MAX_OTHER_SERVERS);
		BOTH(*(which == 0 ? &CLS->numlocalservers : which == 1 ? &CLS->numglobalservers : which == 2 ? &CLS->numfavoriteservers : &CLS->nummplayerservers) = c);
		break;
	}
	case OP_TOKENIZE: {
		/* a console command, for UI_ARGC and UI_ARGV */
		int n = rn(5), i;
		tokline[0] = 0;
		for (i = 0; i < n; i++) {
			char w[200];
			rstring(w, rn(10) ? rn(20) : rn(190));
			Q_strcat(tokline, sizeof(tokline), w);
			Q_strcat(tokline, sizeof(tokline), " ");
		}
		break;
	}
	default: break;
	}
}

static void run_op(void) {
	intptr_t a[16];
	memcpy(a, args, sizeof(a));
	rets[side] = -12345;
	switch (opkind) {
	case OP_SYSCALL:
		rets[side] = side ? CL_UISystemCalls(a) : ref_CL_UISystemCalls(a);
		if (!side && args[0] >= 0 && args[0] < 256) trap_ok[args[0]]++;
		break;
	case OP_INIT: if (side) CL_InitUI(); else ref_CL_InitUI(); break;
	case OP_SHUTDOWN: if (side) CL_ShutdownUI(); else ref_CL_ShutdownUI(); break;
	case OP_GAMECOMMAND: rets[side] = side ? UI_GameCommand() : ref_UI_GameCommand(); break;
	case OP_UNIQUE: rets[side] = side ? UI_usesUniqueCDKey() : ref_UI_usesUniqueCDKey(); break;
	case OP_LOAD: if (side) LAN_LoadCachedServers(); else ref_LAN_LoadCachedServers(); break;
	case OP_SAVE: if (side) LAN_SaveServersToCache(); else ref_LAN_SaveServersToCache(); break;
	case OP_CATCHER:
		if (side) Key_SetCatcher(catcher); else ref_Key_SetCatcher(catcher);
		rets[side] = side ? Key_GetCatcher() : ref_Key_GetCatcher();
		break;
	case OP_TOKENIZE: Cmd_TokenizeString(tokline); break;
	default: break;
	}
	memcpy(args_after[side], a, sizeof(a));
}

/* memcmp(a, b, n) != 0, a word at a time (memcmp becomes bcmp, a byte at a
   time in compiler_rt) */
static int differs(const unsigned char *a, const unsigned char *b, size_t n) {
	size_t i = 0;
	while (i + 64 <= n) {
		unsigned long long x[8], y[8], d = 0;
		int k;
		memcpy(x, a + i, 64);
		memcpy(y, b + i, 64);
		for (k = 0; k < 8; k++) d |= x[k] ^ y[k];
		if (d) return 1;
		i += 64;
	}
	for (; i < n; i++) if (a[i] != b[i]) return 1;
	return 0;
}
static long diff_range(const void *x, const void *y, size_t off, size_t n) {
	const unsigned char *a = x, *b = y;
	size_t i;
	if (!differs(a + off, b + off, n)) return -1;
	for (i = off; i < off + n; i++) if (a[i] != b[i]) return (long)i;
	return -1;
}

static int counts_before[4];
static void count_stats(void) {
	/* what the C did: 1 errors, 2 servers added, 3 removed, 4 caches read
	   whole, 5 counts from the cache refused, 6 own CD key, 7 configstrings
	   read, 8 commands turned into EXEC_INSERT, 9 servers found already there,
	   10 refused by a list waiting for the master */
	if (errs[0]) ui_stats[1]++;
	if (opkind == OP_SYSCALL && !errs[0]) {
		if (args[0] == UI_LAN_ADDSERVER && rets[0] == 1) ui_stats[2]++;
		if (args[0] == UI_LAN_ADDSERVER && rets[0] == 0) ui_stats[9]++;
		if (args[0] == UI_LAN_ADDSERVER && rets[0] == -1 && args[1] >= 0 && args[1] <= AS_FAVORITES &&
			counts_before[args[1]] == -1) ui_stats[10]++;
		if (args[0] == UI_LAN_REMOVESERVER && args[1] >= 0 && args[1] <= AS_FAVORITES) {
			int now[4] = { ref_cls.numlocalservers, ref_cls.nummplayerservers, ref_cls.numglobalservers, ref_cls.numfavoriteservers };
			if (now[args[1]] < counts_before[args[1]]) ui_stats[3]++;
		}
		if (args[0] == UI_GETCONFIGSTRING && rets[0]) ui_stats[7]++;
		if (args[0] == UI_CMD_EXECUTETEXT && args_after[0][1] != args[1]) ui_stats[8]++;
	}
	if ((opkind == OP_LOAD || (opkind == OP_SYSCALL && args[0] == UI_LAN_LOADCACHEDSERVERS)) && !errs[0] && cache_mode &&
		cache_len == 16 + CACHE_LISTS) {
		if (cache_hdr[3] == CACHE_LISTS) ui_stats[4]++;
		if (cache_hdr[0] < 0 || cache_hdr[0] > MAX_GLOBAL_SERVERS || cache_hdr[1] < 0 || cache_hdr[1] > MAX_OTHER_SERVERS ||
			cache_hdr[2] < 0 || cache_hdr[2] > MAX_OTHER_SERVERS) ui_stats[5]++;
	}
}

int ui_run(unsigned seed, int nops, int verb, char *why, int whylen) {
	int i, s;
	long d;
	rs = 0x853c49e6748fea9bULL ^ ((unsigned long long)seed << 17) ^ seed;
	rnd();
	verbose = verb;
	{
		/* the cache's lists, new each scenario (so UI_FIRST repeats one) */
		serverInfo_t *sv;
		int n = CACHE_LISTS / (int)sizeof(serverInfo_t);
		if (!cache_data) cache_data = malloc(CACHE_LISTS);
		sv = (serverInfo_t *)cache_data;
		for (i = 0; i < n; i++) rand_server(&sv[i]);
	}
	state_reset();
	memset(&re, 0, sizeof(re));
	re.RegisterModel = r_model;
	re.RegisterSkin = r_skin;
	re.RegisterShader = r_shader;
	re.RegisterShaderNoMip = r_shadernomip;
	re.LoadWorld = r_loadworld;
	re.EndRegistration = r_endreg;
	re.ClearScene = r_clearscene;
	re.AddRefEntityToScene = r_addrefentity;
	re.AddPolyToScene = r_addpoly;
	re.LightForPoint = r_lightforpoint;
	re.AddLightToScene = r_addlight;
	re.AddAdditiveLightToScene = r_addaddlight;
	re.RenderScene = r_renderscene;
	re.SetColor = r_setcolor;
	re.DrawStretchPic = r_drawstretchpic;
	re.ModelBounds = r_modelbounds;
	re.LerpTag = r_lerptag;
	re.MarkFragments = r_markfragments;
	re.RegisterFont = r_registerfont;
	re.RemapShader = r_remap;
	re.GetEntityToken = r_entitytoken;
	re.inPVS = r_inpvs;
	memset(&bl, 0, sizeof(bl));
	bl.PC_AddGlobalDefine = pc_define;
	bl.PC_LoadSourceHandle = pc_load;
	bl.PC_FreeSourceHandle = pc_free;
	bl.PC_ReadTokenHandle = pc_read;
	bl.PC_SourceFileAndLine = pc_fileline;
	botlib_export = &bl;

	for (i = 0; i < nops; i++) {
		gen_op();
		counts_before[AS_LOCAL] = ref_cls.numlocalservers;
		counts_before[AS_MPLAYER] = ref_cls.nummplayerservers;
		counts_before[AS_GLOBAL] = ref_cls.numglobalservers;
		counts_before[AS_FAVORITES] = ref_cls.numfavoriteservers;
		if (verbose >= 2) fprintf(stderr, " op %d %s %ld %ld\n", i, opname[opkind], (long)args[0], (long)args[1]);
		for (s = 0; s < 2; s++) {
			side = s;
			trace[s] = 0xcbf29ce484222325ULL ^ opsalt;
			errs[s] = 0;
			errmsg[s][0] = 0;
			if (!setjmp(env)) run_op();
		}
		if (opkind == OP_SYSCALL) {
			if (args[0] >= 0 && args[0] < 256) trap_calls[args[0]]++;
			/* UI_ERROR's success is its own error, and UI_Q_VSNPRINTF's */
			if (args[0] == UI_ERROR && errs[0] && strncmp(errmsg[0], "VM_Arg", 6)) trap_ok[UI_ERROR]++;
			if (args[0] == UI_Q_VSNPRINTF && errs[0]) trap_ok[UI_Q_VSNPRINTF]++;
		}
		if (verbose >= 2) fprintf(stderr, "  returned %ld %ld\n", (long)rets[0], (long)rets[1]);
		ui_stats[0]++;
		count_stats();

#define FAIL(...) do { snprintf(why, whylen, __VA_ARGS__); return i + 1; } while (0)
		if (errs[0] != errs[1] || strcmp(errmsg[0], errmsg[1]))
			FAIL("%s %ld: error C %d \"%s\", Zig %d \"%s\"", opname[opkind], (long)args[0], errs[0], errmsg[0], errs[1], errmsg[1]);
		if (trace[0] != trace[1]) FAIL("%s %ld: the calls and prints differ (UI_VERBOSE=2 to see them)", opname[opkind], (long)args[0]);
		if (!errs[0] && rets[0] != rets[1]) FAIL("%s %ld: returned %ld and %ld", opname[opkind], (long)args[0], (long)rets[0], (long)rets[1]);
		if (!errs[0] && memcmp(args_after[0], args_after[1], sizeof(args_after[0]))) FAIL("%s %ld: the arguments differ after", opname[opkind], (long)args[0]);
		if ((d = diff_range(&ref_cl, &cl, 0, sizeof(cl))) >= 0) FAIL("%s %ld: cl differs at byte %ld", opname[opkind], (long)args[0], d);
		if ((d = diff_range(&ref_clc, &clc, 0, sizeof(clc))) >= 0) FAIL("%s %ld: clc differs at byte %ld", opname[opkind], (long)args[0], d);
		/* all of cls every 8th operation and at the end; in between, all but
		   the global list's servers past the first 300 */
		if (i % 8 == 7 || i == nops - 1) {
			if ((d = diff_range(&ref_cls, &cls, 0, sizeof(cls))) >= 0) FAIL("%s %ld: cls differs at byte %ld", opname[opkind], (long)args[0], d);
		} else {
			size_t g = offsetof(clientStatic_t, globalServers) + 300 * sizeof(serverInfo_t), e = offsetof(clientStatic_t, numGlobalServerAddresses);
			if ((d = diff_range(&ref_cls, &cls, 0, g)) >= 0 || (d = diff_range(&ref_cls, &cls, e, sizeof(cls) - e)) >= 0)
				FAIL("%s %ld: cls differs at byte %ld", opname[opkind], (long)args[0], d);
		}
		if ((ref_uivm == fakevm[0]) != (uivm == fakevm[1]) || (ref_uivm == NULL) != (uivm == NULL)) FAIL("%s: uivm differs", opname[opkind]);
		if (memcmp(ref_cl_cdkey, cl_cdkey, sizeof(cl_cdkey))) FAIL("%s %ld: cl_cdkey differs", opname[opkind], (long)args[0]);
		if (ref_cvar_modifiedFlags != cvar_modifiedFlags) FAIL("%s %ld: cvar_modifiedFlags differs", opname[opkind], (long)args[0]);
		if ((d = diff_range(vmmem[0], vmmem[1], 0, VMSIZE)) >= 0) FAIL("%s %ld: the VM's memory differs at %ld", opname[opkind], (long)args[0], d);
		if (tok_hash(0) != tok_hash(1)) FAIL("%s %ld: the tokenized command differs", opname[opkind], (long)args[0]);
		if (ncvars[0] != ncvars[1] || differs((const unsigned char *)cvars[0], (const unsigned char *)cvars[1], sizeof(cvars[0]))) FAIL("%s: the cvars differ", opname[opkind]);
		if (msec[0] != msec[1]) FAIL("%s: Sys_Milliseconds calls differ", opname[opkind]);
#undef FAIL
	}
	return 0;
}

/* the first path no scenario took, or NULL */
const char *ui_unmarked(void) {
	static const char *stat_names[] = { NULL, "an error", "a server added", "a server removed", "a cache read whole",
		"a cache count refused", NULL, "a configstring read", "EXEC_NOW turned", "a server already there", "a list waiting for the master" };
	int i;
	for (i = 0; i < NMARKS; i++) if (!mark_hits[i]) return marks[i];
	for (i = 1; i <= 10; i++) if (stat_names[i] && !ui_stats[i]) return stat_names[i];
	return NULL;
}

/* the first system call the C handles that no scenario made succeed, or -1 */
int ui_uncovered(void) {
	int i;
	for (i = 0; i < NHANDLED; i++) if (trap_ok[handled[i]] <= 0) return handled[i];
	return -1;
}
