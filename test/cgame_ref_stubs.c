/* Stubs and the scenario driver for src/client/cgame_test.zig: the client
 * state for both sides (cl, clc, cls, cgvm for the Zig, ref_* for the C),
 * a cgame VM's memory a side for the system calls to point into, the
 * engine calls cl_cgame.c makes (each traced into the calling side's
 * digest, what they read hashed, what they write the same on both sides),
 * the command tokenizer a side, and the random operations both sides run:
 * system calls with arguments good and bad, server commands, frames, and
 * the client's state changing under them. */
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
vm_t *cgvm, *ref_cgvm;
int cl_connectedToPureServer, cl_connectedToCheatServer;
refexport_t re;
botlib_export_t *botlib_export;

/* the Zig's (src/client/cgame.zig) and the C's (test/cgame_ref.c) */
intptr_t CL_CgameSystemCalls(intptr_t *args);
intptr_t ref_CL_CgameSystemCalls(intptr_t *args);
void ref_CL_InitCGame(void);
void ref_CL_ShutdownCGame(void);
qboolean ref_CL_GameCommand(void);
void ref_CL_CGameRendering(stereoFrame_t stereo);
void ref_CL_SetCGameTime(void);
void ref_CL_FirstSnapshot(void);

static int side; /* 0: the C, 1: the Zig */
int cgame_stats[16];
static int verbose;
#define CL (side ? &cl : &ref_cl)
#define CLC (side ? &clc : &ref_clc)
#define CLS (side ? &cls : &ref_cls)
#define CGVM (side ? &cgvm : &ref_cgvm)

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
	"ERROR 2 Server Disconnected - ", "ERROR 2 Server disconnected", "bcs exceeded BIG_INFO_STRING", "MAX_GAMESTATE_CHARS exceeded",
	"configstring > MAX_CONFIGSTRINGS", "a reliable command was cycled out", "requested a command not received",
	"CL_GetSnapshot: truncated", "CL_GetSnapshot: snapshotNumber >", "CL_GetUserCmd: ", "Bad cgame system trap",
	"CG_R_ADDPOLYSTOSCENE: ", "VM_Create on cgame failed", "4.3 mode", "4.2 mode", "4.1 mode", "non-optimized",
	"removing CVAR_CHEAT", "Cmd_TokenizeString chat \"^", "CL_SystemInfoChanged", "screenshot levelshot", "Con_ClearNotify",
	"<RESET>", "<FAST>", "!cl.snap.valid", "cl.snap.serverTime < cl.oldFrameServerTime", "CL_ReadDemoMessage",
	"demo: read 40", "CL_CheckPaused", "Cvar_SetCheatState", "Cbuf_AddText timedemo", "NetStats_ClientSync",
	"Sys_BeginProfiling", "VM_Call 1 2", "VM_Call 1 3", "VM_Free 1", "Cmd_TokenizeString cs ", "\"^7",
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
	if (addr <= 0 || addr >= VMSIZE || !memchr(vmmem[side] + addr, 0, VMSIZE - addr))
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

/* the client's own cvars, a set a side (the pointers are switched) */
typedef struct {
	cvar_t chatArrow, sv_running, paused, timeNudge, freezeDemo, timedemo, activeAction, showTimeDelta, timeSync, timescale, netstats, snaps;
	char action[64];
	int has_snaps;
} scv_t;
static scv_t scv[2];
cvar_t *cl_chatArrow, *com_sv_running, *sv_paused, *cl_timeNudge, *cl_freezeDemo, *cl_timedemo, *cl_activeAction,
	*cl_showTimeDelta, *cl_timeSync, *com_timescale, *cl_netstats;
static void point_cvars(void) {
	scv_t *v = &scv[side];
	cl_chatArrow = &v->chatArrow;
	com_sv_running = &v->sv_running;
	sv_paused = &v->paused;
	cl_timeNudge = &v->timeNudge;
	cl_freezeDemo = &v->freezeDemo;
	cl_timedemo = &v->timedemo;
	cl_activeAction = &v->activeAction;
	cl_showTimeDelta = &v->showTimeDelta;
	cl_timeSync = &v->timeSync;
	com_timescale = &v->timescale;
	cl_netstats = &v->netstats;
	v->activeAction.string = v->action;
	v->snaps.name = "snaps";
}
static int scv_same(void) {
	const cvar_t *a = &scv[0].chatArrow, *b = &scv[1].chatArrow;
	int i, n = (int)(offsetof(scv_t, action) / sizeof(cvar_t));
	for (i = 0; i < n; i++)
		if (a[i].integer != b[i].integer || a[i].flags != b[i].flags || a[i].modified != b[i].modified ||
			memcmp(&a[i].value, &b[i].value, 4)) return 0;
	return !strcmp(scv[0].action, scv[1].action) && scv[0].has_snaps == scv[1].has_snaps;
}

/* the rest, a table a side */
typedef struct { char name[64]; char value[256]; int flags, mods; } scvar_t;
static scvar_t cvars[2][64];
static int ncvars[2];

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
	if (!Q_stricmp(name, "activeAction")) Q_strncpyz(scv[side].action, value, sizeof(scv[side].action));
}
void Cvar_Set(const char *name, const char *value) {
	tf("Cvar_Set %s %s\n", name, value);
	cv_set(name, value);
}
float Cvar_VariableValue(const char *name) {
	scvar_t *s = cv_find(name);
	tf("Cvar_VariableValue %s\n", name);
	return s ? atof(s->value) : 0;
}
char *Cvar_VariableString(const char *name) {
	scvar_t *s = cv_find(name);
	tf("Cvar_VariableString %s\n", name);
	return s ? s->value : "";
}
void Cvar_VariableStringBuffer(const char *name, char *buffer, int len) {
	scvar_t *s = cv_find(name);
	tf("Cvar_VariableStringBuffer %s %ld %d\n", name, P(buffer), len);
	Q_strncpyz(buffer, s ? s->value : "", len);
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
cvar_t *Cvar_FindVar(const char *name) {
	tf("Cvar_FindVar %s\n", name);
	return !strcmp(name, "snaps") && scv[side].has_snaps ? &scv[side].snaps : NULL;
}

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

static int lowmem, paused, vm_fail, demo_mode, demo_reads, vmcall_hi, init_error;
static int msec[2];
static vm_t *fakevm[2] = { (vm_t *)&fakevm[0], (vm_t *)&fakevm[1] };

/* common.c's */
float Q_acos(float c) {
	float angle = acos(c);
	if (angle > M_PI) return (float)M_PI;
	if (angle < -M_PI) return (float)M_PI;
	return angle;
}
int Sys_Milliseconds(void) { tf("Sys_Milliseconds\n"); return msec[side] += 17; }
qboolean Sys_LowPhysicalMemory(void) { tf("Sys_LowPhysicalMemory\n"); return lowmem; }
void Com_TouchMemory(void) { tf("Com_TouchMemory\n"); }
void Sys_BeginProfiling(void) { tf("Sys_BeginProfiling\n"); }
qboolean CL_CheckPaused(void) { tf("CL_CheckPaused\n"); return paused; }
void Con_Close(void) { tf("Con_Close\n"); }
void Con_ClearNotify(void) { tf("Con_ClearNotify\n"); }
void Cbuf_AddText(const char *text) { tf("Cbuf_AddText %s\n", text); }
void Cmd_AddCommand(const char *name, xcommand_t fn) { tf("Cmd_AddCommand %s %d\n", name, fn != NULL); }
void Cmd_RemoveCommand(const char *name) { tf("Cmd_RemoveCommand %s\n", name); }
void CL_AddReliableCommand(const char *cmd) { tf("CL_AddReliableCommand %s\n", cmd); }
void SCR_UpdateScreen(void) { tf("SCR_UpdateScreen\n"); }
char *CopyString(const char *in) { tf("CopyString %s\n", in); return strdup(in); }
void CL_SystemInfoChanged(void) {
	gameState_t *gs = &CL->gameState;
	tf("CL_SystemInfoChanged %s\n", gs->stringData + gs->stringOffsets[CS_SYSTEMINFO]);
}
void CL_ReadDemoMessage(void) {
	clientActive_t *a = CL;
	tf("CL_ReadDemoMessage\n");
	if (++demo_reads > 40) Com_Error(ERR_DROP, "demo: read 40 messages in a frame");
	if (demo_mode == 1 && demo_reads > 2) { CLS->state = CA_DISCONNECTED; return; }
	if (demo_mode == 2) return; /* nothing new: only the cap ends it */
	a->snap.serverTime += 5 + (demo_reads * 7) % 60;
	a->snap.valid = qtrue;
	if (demo_reads & 1) a->newSnapshots = qtrue;
}
int NetSync_Adjust(int mode, int snapServerTime, int realtime, int delta, int extrapolated, int frameMsec, int timescaleIs1, int *kind) {
	unsigned h;
	tf("NetSync_Adjust %d %d %d %d %d %d %d\n", mode, snapServerTime, realtime, delta, extrapolated, frameMsec, timescaleIs1);
	h = (unsigned)mode * 31 + (unsigned)snapServerTime * 7 + (unsigned)realtime * 3 + (unsigned)delta + (unsigned)extrapolated * 5 + (unsigned)frameMsec * 11 + (unsigned)timescaleIs1 * 13;
	*kind = (int)(h % 5);
	return delta + (int)(h % 7) - 3;
}
void NetStats_ClientSnapshot(void) { tf("NetStats_ClientSnapshot\n"); }
void NetStats_ClientSync(int kind) { tf("NetStats_ClientSync %d\n", kind); }
void NetStats_ClientFrame(int snapServerTime, int serverTime, int extrapolated, int enabled) {
	tf("NetStats_ClientFrame %d %d %d %d\n", snapServerTime, serverTime, extrapolated, enabled);
}

vm_t *VM_Create(const char *module, intptr_t (*systemCalls)(intptr_t *), vmInterpret_t interpret) {
	tf("VM_Create %s %d %d\n", module, (int)interpret, systemCalls == (side ? CL_CgameSystemCalls : ref_CL_CgameSystemCalls));
	return vm_fail ? NULL : fakevm[side];
}
void VM_Free(vm_t *vm) { tf("VM_Free %d\n", vm == fakevm[side] ? 1 : vm ? 2 : 0); }
void VM_Debug(int level) { tf("VM_Debug %d\n", level); }
intptr_t QDECL VM_Call(vm_t *vm, int callnum, ...) {
	va_list ap;
	tf("VM_Call %d %d\n", vm == fakevm[side] ? 1 : vm ? 2 : 0, callnum);
	va_start(ap, callnum);
	if (callnum == CG_INIT || callnum == CG_DRAW_ACTIVE_FRAME) {
		int x = va_arg(ap, int), y = va_arg(ap, int), z = va_arg(ap, int);
		tf("  %d %d %d\n", x, y, z);
	}
	va_end(ap);
	/* the cgame failing as it loads (trap_Error) */
	if (callnum == CG_INIT && init_error) Com_Error(ERR_DROP, "cgame: CG_Init failed");
	return (intptr_t)((unsigned long long)(unsigned)vmcall_hi << 32 | (unsigned)(rv() & 3));
}

/* the collision model */
void CM_LoadMap(const char *name, qboolean clientload, int *checksum) {
	tf("CM_LoadMap %s %d %ld\n", name, clientload, P(checksum));
	*checksum = rv();
}
int CM_NumInlineModels(void) { tf("CM_NumInlineModels\n"); return rv() & 255; }
clipHandle_t CM_InlineModel(int index) { tf("CM_InlineModel %d\n", index); return rv() & 255; }
clipHandle_t CM_TempBoxModel(const vec3_t mins, const vec3_t maxs, int capsule) {
	tf("CM_TempBoxModel %d\n", capsule);
	tp("mins", mins, 12);
	tp("maxs", maxs, 12);
	return rv() & 255;
}
int CM_PointContents(const vec3_t p, clipHandle_t model) {
	tf("CM_PointContents %d\n", model);
	tp("p", p, 12);
	return rv();
}
int CM_TransformedPointContents(const vec3_t p, clipHandle_t model, const vec3_t origin, const vec3_t angles) {
	tf("CM_TransformedPointContents %d\n", model);
	tp("p", p, 12);
	tp("origin", origin, 12);
	tp("angles", angles, 12);
	return rv();
}
void CM_BoxTrace(trace_t *results, const vec3_t start, const vec3_t end, vec3_t mins, vec3_t maxs, clipHandle_t model, int brushmask, int capsule) {
	tf("CM_BoxTrace %d %d %d\n", model, brushmask, capsule);
	tp("start", start, 12);
	tp("end", end, 12);
	tp("mins", mins, 12);
	tp("maxs", maxs, 12);
	tp("results", results, 0);
	fill(results, sizeof(trace_t));
}
void CM_TransformedBoxTrace(trace_t *results, const vec3_t start, const vec3_t end, vec3_t mins, vec3_t maxs, clipHandle_t model, int brushmask, const vec3_t origin, const vec3_t angles, int capsule) {
	tf("CM_TransformedBoxTrace %d %d %d\n", model, brushmask, capsule);
	tp("start", start, 12);
	tp("end", end, 12);
	tp("mins", mins, 12);
	tp("maxs", maxs, 12);
	tp("origin", origin, 12);
	tp("angles", angles, 12);
	tp("results", results, 0);
	fill(results, sizeof(trace_t));
}

/* sound */
void S_StartSound(vec3_t origin, int entnum, int entchannel, sfxHandle_t sfx) {
	tf("S_StartSound %d %d %d\n", entnum, entchannel, sfx);
	tp("origin", origin, 12);
}
void S_StartLocalSound(sfxHandle_t sfx, int channelNum) { tf("S_StartLocalSound %d %d\n", sfx, channelNum); }
void S_ClearLoopingSounds(qboolean killall) { tf("S_ClearLoopingSounds %u\n", (unsigned)killall); }
void S_AddLoopingSound(int entityNum, const vec3_t origin, const vec3_t velocity, sfxHandle_t sfx) {
	tf("S_AddLoopingSound %d %d\n", entityNum, sfx);
	tp("origin", origin, 12);
	tp("velocity", velocity, 12);
}
void S_AddRealLoopingSound(int entityNum, const vec3_t origin, const vec3_t velocity, sfxHandle_t sfx) {
	tf("S_AddRealLoopingSound %d %d\n", entityNum, sfx);
	tp("origin", origin, 12);
	tp("velocity", velocity, 12);
}
void S_StopLoopingSound(int entityNum) { tf("S_StopLoopingSound %d\n", entityNum); }
void S_UpdateEntityPosition(int entityNum, const vec3_t origin) {
	tf("S_UpdateEntityPosition %d\n", entityNum);
	tp("origin", origin, 12);
}
void S_Respatialize(int entityNum, const vec3_t origin, vec3_t axis[3], int inwater) {
	tf("S_Respatialize %d %d\n", entityNum, inwater);
	tp("origin", origin, 12);
	tp("axis", axis, 36);
}
sfxHandle_t S_RegisterSound(const char *sample, qboolean compressed) { tf("S_RegisterSound %s %u\n", sample, (unsigned)compressed); return rv() & 1023; }
void S_StartBackgroundTrack(const char *intro, const char *loop) { tf("S_StartBackgroundTrack %s %s\n", intro, loop); }
void S_StopBackgroundTrack(void) { tf("S_StopBackgroundTrack\n"); }

int Hunk_MemoryRemaining(void) { tf("Hunk_MemoryRemaining\n"); return rv(); }
qboolean Key_IsDown(int keynum) { tf("Key_IsDown %d\n", keynum); return rv() & 1; }
int Key_GetCatcher(void) { tf("Key_GetCatcher\n"); return CLS->keyCatchers; }
void Key_SetCatcher(int catcher) { tf("Key_SetCatcher %d\n", catcher); CLS->keyCatchers = catcher; }
int Key_GetKey(const char *binding) { tf("Key_GetKey %s\n", binding); return rv() & 255; }
int Com_RealTime(qtime_t *qtime) { tf("Com_RealTime\n"); tp("qtime", qtime, 0); fill(qtime, sizeof(qtime_t)); return rv(); }
void Sys_SnapVector(float *v) {
	tf("Sys_SnapVector\n");
	tp("v", v, 12);
	if (v) { v[0] = rintf(v[0]); v[1] = rintf(v[1]); v[2] = rintf(v[2]); }
}

int CIN_PlayCinematic(const char *name, int x, int y, int w, int h, int bits) { tf("CIN_PlayCinematic %s %d %d %d %d %d\n", name, x, y, w, h, bits); return rv() % 16; }
e_status CIN_StopCinematic(int handle) { tf("CIN_StopCinematic %d\n", handle); return (e_status)(rv() & 7); }
e_status CIN_RunCinematic(int handle) { tf("CIN_RunCinematic %d\n", handle); return (e_status)(rv() & 7); }
void CIN_DrawCinematic(int handle) { tf("CIN_DrawCinematic %d\n", handle); }
void CIN_SetExtents(int handle, int x, int y, int w, int h) { tf("CIN_SetExtents %d %d %d %d %d\n", handle, x, y, w, h); }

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
	return len;
}
void FS_FCloseFile(fileHandle_t f) { tf("FS_FCloseFile %d\n", f); }
int FS_Seek(fileHandle_t f, long offset, int origin) { tf("FS_Seek %d %ld %d\n", f, offset, origin); return rv(); }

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

/* ---- the client's state, the same on both sides ---------------------- */

#define BOTH(stmt) do { int s_; for (s_ = 0; s_ < 2; s_++) { side = s_; stmt; } } while (0)

/* configstring i on this side, as CL_ConfigstringModified sets it */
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

static void player_cs(int n) {
	char b[128];
	Com_sprintf(b, sizeof(b), "n\\Player%d\\t\\%d\\r\\%d", n, rn(5), rn(3));
	BOTH(set_cs(CS_PLAYERS + n, b));
}

static int pick_clientnum(void) {
	static const int odd[] = { -1, 64, 64, 64, 100, 479, -544, -100000, 0x7fffffff, 63 };
	return rn(8) ? rn(MAX_CLIENTS) : odd[rn(10)];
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

static void state_reset(void) {
	int i;
	byte *pe = (byte *)ref_cl.parseEntities;
	memset(&cl, 0, sizeof(cl));
	memset(&ref_cl, 0, sizeof(cl));
	memset(&clc, 0, sizeof(clc));
	memset(&ref_clc, 0, sizeof(clc));
	memset(&cls, 0, sizeof(cls));
	memset(&ref_cls, 0, sizeof(cls));
	cgvm = ref_cgvm = NULL;
	for (i = 0; i < (int)sizeof(ref_cl.parseEntities); i++) pe[i] = (byte)rnd();
	for (i = 0; i < PACKET_BACKUP; i++) {
		clSnapshot_t *s = &ref_cl.snapshots[i];
		byte *b = (byte *)s;
		int k;
		for (k = 0; k < (int)sizeof(*s); k++) b[k] = (byte)rnd();
		s->valid = rn(4) != 0;
		s->numEntities = rn(10) ? rn(120) : rn(2) ? 200 + rn(200) : -rn(5);
	}
	for (i = 0; i < CMD_BACKUP; i++) {
		byte *b = (byte *)&ref_cl.cmds[i];
		int k;
		for (k = 0; k < (int)sizeof(usercmd_t); k++) b[k] = (byte)rnd();
	}
	{
		byte *b = (byte *)&ref_cls.glconfig;
		for (i = 0; i < (int)sizeof(glconfig_t); i++) b[i] = (byte)rnd();
	}
	ref_cl.parseEntitiesNum = rn(4) ? rn(100000) : (int)rnd();
	ref_cl.snap.messageNum = rn(4) ? rn(100000) : (int)rnd();
	ref_cl.snap.serverTime = rn(1000000);
	ref_cl.snap.valid = rn(8) != 0;
	ref_cl.snap.ps.persistant[PERS_TEAM] = rn(4);
	ref_cl.cmdNumber = rn(4) ? rn(100000) : (int)rnd();
	ref_cl.spreeCount = rn(4) ? rn(10) : rn(2) ? 0x7fffffff - rn(3) : 16777216 + rn(1000);
	ref_clc.serverCommandSequence = rn(4) ? rn(100000) : (int)rnd();
	ref_clc.clientNum = pick_clientnum();
	ref_clc.serverMessageSequence = rn(100000);
	ref_cls.mod = rn(4);
	ref_cls.realtime = rn(1000000);
	ref_cls.frametime = rn(100);
	ref_cls.state = rn(3) ? CA_ACTIVE : CA_PRIMED;
	for (i = 0; i < MAX_RELIABLE_COMMANDS; i++) rstring(ref_clc.serverCommands[i], rn(20));
	cl = ref_cl;
	clc = ref_clc;
	cls = ref_cls;
	{
		const char *si = rn(8) ? "\\mapname\\ut4_abbey\\sv_hostname\\test" : "\\sv_hostname\\nomap";
		BOTH(set_cs(CS_SERVERINFO, si));
	}
	BOTH(set_cs(CS_SYSTEMINFO, "\\sv_serverid\\1234\\sv_pure\\0"));
	for (i = 0; i < MAX_CLIENTS; i++) if (rn(3)) player_cs(i);
	if (rn(2)) BOTH(set_cs(CS_PLAYERS + MAX_CLIENTS, "\\t\\1\\n\\notaplayer"));
	if (rn(2)) BOTH(set_cs(CS_PLAYERS - 1, "\\t\\2"));

	memset(scv, 0, sizeof(scv));
	scv[0].timescale.value = 1;
	scv[0].timeNudge.integer = rn(4) ? 0 : rn(100) - 50;
	scv[0].timeSync.integer = rn(3);
	scv[0].has_snaps = rn(2);
	scv[0].snaps.flags = CVAR_CHEAT | CVAR_ARCHIVE;
	scv[1] = scv[0];
	memset(tok, 0, sizeof(tok));
	BOTH(ncvars[side] = 0; memset(cvars[side], 0, sizeof(cvars[side]));
		cv_make("vm_cgame", "2", 0); cv_make("cg_skinAlly", "0", 0); cv_make("cg_skinEnemy", "3", 0);
		cv_make("ui_modversion", "4.3.4", 0); cv_make("activeAction", "", 0));
	msec[0] = msec[1] = rn(100000);
	cl_connectedToPureServer = rn(2);
	cl_connectedToCheatServer = rn(2);
	lowmem = paused = vm_fail = demo_mode = init_error = 0;
	vmcall_hi = rn(2) ? (int)rnd() : 0;
	if (rn(2)) {
		/* a cgame already running */
		cgvm = fakevm[1];
		ref_cgvm = fakevm[0];
		cls.cgameStarted = ref_cls.cgameStarted = qtrue;
		cls.keyCatchers = ref_cls.keyCatchers = rn(16);
	}
	for (i = 0; i < VMSIZE; i++) vmmem[0][i] = rn(4) ? 0 : (byte)rnd();
	memcpy(vmmem[1], vmmem[0], VMSIZE);
}

/* ---- server commands ------------------------------------------------- */

static void server_command(char *out, int size) {
	char t[MAX_STRING_CHARS];
	int k = rn(100), i;
	switch (rn(16)) {
	case 0: rstring(t, rn(10) ? rn(60) : rn(900)); break;
	case 1: Com_sprintf(t, sizeof(t), "%%s%%s%%n bad %%d"); break;
	case 2: t[0] = 0; break;
	default: Com_sprintf(t, sizeof(t), "\\t\\%d\\n\\name%d", rn(4), rn(100)); break;
	}
	if (k < 22) {
		int idx = rn(6) ? rn(MAX_CONFIGSTRINGS) : rn(4) == 0 ? -1 - rn(5) : rn(3) == 0 ? MAX_CONFIGSTRINGS + rn(3) : rn(2) ? CS_SYSTEMINFO : CS_PLAYERS + rn(MAX_CLIENTS);
		if (rn(3) == 0) idx = CS_PLAYERS + rn(MAX_CLIENTS);
		if (rn(10) == 0) Com_sprintf(out, size, "cs %d", idx);
		else Com_sprintf(out, size, "cs %d \"%s\"", idx, t);
	} else if (k < 34) {
		int idx = rn(8) ? CS_PLAYERS + rn(MAX_CLIENTS) : rn(MAX_CONFIGSTRINGS + 4) - 2;
		char piece[MAX_STRING_CHARS];
		int part = rn(10) ? rn(3) : 3;
		rstring(piece, rn(4) ? rn(100) : 900 + rn(100));
		for (i = 0; piece[i]; i++) if (piece[i] == '"') piece[i] = 'q';
		Com_sprintf(out, size, "bcs%d %d \"%s\"", part, idx, piece);
	} else if (k < 38) {
		Com_sprintf(out, size, rn(2) ? "disconnect" : "disconnect \"%s\"", t);
	} else if (k < 42) Q_strncpyz(out, "map_restart", size);
	else if (k < 45) Q_strncpyz(out, "clientLevelShot", size);
	else if (k < 62) {
		/* a kill: victim, then the killer at 12 (4.2) or 13 (4.3) */
		char b[512] = "scoresd";
		int n = 10 + rn(8);
		for (i = 1; i <= n; i++) {
			int v = rn(4) ? rn(MAX_CLIENTS) : rn(3) == 0 ? (rn(2) ? MAX_CLIENTS : -1) : rn(5) == 0 ? -rn(1000) : rn(100000);
			if ((i == 12 || i == 13) && rn(2)) v = ref_clc.clientNum;
			Q_strcat(b, sizeof(b), va(" %d", v));
		}
		Q_strncpyz(out, b, size);
	} else if (k < 80) {
		Com_sprintf(out, size, "%s %d \"%s\"", rn(2) ? "tcchat" : "cchat", rn(5) - (rn(8) == 0 ? 3 : 0), t);
	} else if (k < 90) Com_sprintf(out, size, "print \"%s\"", t);
	else rstring(out, rn(4) ? rn(40) : rn(size - 1));
}

/* ---- system calls ---------------------------------------------------- */

static intptr_t args[16];
static int last_fill; /* the snapshot OP_FILL last wrote */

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

static const char *strpool[] = { "snaps", "SNAPS", "cg_fov", "sound/feet/step1.wav", "models/players/a.md3", "gfx/2d/x", "ui_modversion",
	"4.3", "", "%s%s%n", "vm_cgame", "music/a.wav", "video/x.roq", "botfiles/x.txt" };
static intptr_t gstr(void) {
	char s[1200];
	int len;
	intptr_t a;
	if (rn(3)) Q_strncpyz(s, strpool[rn(sizeof(strpool) / sizeof(strpool[0]))], sizeof(s));
	else rstring(s, rn(10) ? rn(60) : rn(1100));
	len = strlen(s);
	if (rn(40) == 0) {
		/* no terminator before the end */
		a = VMSIZE - len;
		if (a <= 0 || len == 0) return 0;
		vm_put(a, s, len);
		return a;
	}
	a = gaddr(len + 1, 0, 0);
	vm_put(a, s, len + 1);
	return a;
}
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
static intptr_t glen(void) {
	switch (rn(14)) {
	case 0: return 0;
	case 1: return -1 - rn(100);
	case 2: return VMSIZE + rn(1000);
	case 3: return (intptr_t)rnd64();
	case 4: return 1;
	default: return rn(rn(4) ? 64 : 2000);
	}
}
static intptr_t gcount(int max) {
	switch (rn(12)) {
	case 0: return -1 - rn(4);
	case 1: return 0;
	case 2: return (intptr_t)rnd64();
	case 3: return 100000 + rn(100000);
	default: return rn(max);
	}
}
/* the room for len bytes, for picking an address that fits */
static long room(intptr_t len) { return len < 0 || len > VMSIZE ? 0 : (long)len; }

static const int handled[] = {
	CG_PRINT, CG_ERROR, CG_MILLISECONDS, CG_CVAR_REGISTER, CG_CVAR_UPDATE, CG_CVAR_SET, CG_CVAR_VARIABLESTRINGBUFFER,
	CG_ARGC, CG_ARGV, CG_ARGS, CG_FS_FOPENFILE, CG_FS_READ, CG_FS_WRITE, CG_FS_FCLOSEFILE, CG_FS_SEEK,
	CG_SENDCONSOLECOMMAND, CG_ADDCOMMAND, CG_REMOVECOMMAND, CG_SENDCLIENTCOMMAND, CG_UPDATESCREEN, CG_CM_LOADMAP,
	CG_CM_NUMINLINEMODELS, CG_CM_INLINEMODEL, CG_CM_TEMPBOXMODEL, CG_CM_TEMPCAPSULEMODEL, CG_CM_POINTCONTENTS,
	CG_CM_TRANSFORMEDPOINTCONTENTS, CG_CM_BOXTRACE, CG_CM_CAPSULETRACE, CG_CM_TRANSFORMEDBOXTRACE,
	CG_CM_TRANSFORMEDCAPSULETRACE, CG_CM_MARKFRAGMENTS, CG_S_STARTSOUND, CG_S_STARTLOCALSOUND, CG_S_CLEARLOOPINGSOUNDS,
	CG_S_ADDLOOPINGSOUND, CG_S_ADDREALLOOPINGSOUND, CG_S_STOPLOOPINGSOUND, CG_S_UPDATEENTITYPOSITION, CG_S_RESPATIALIZE,
	CG_S_REGISTERSOUND, CG_S_STARTBACKGROUNDTRACK, CG_R_LOADWORLDMAP, CG_R_REGISTERMODEL, CG_R_REGISTERSKIN,
	CG_R_REGISTERSHADER, CG_R_REGISTERSHADERNOMIP, CG_R_REGISTERFONT, CG_R_CLEARSCENE, CG_R_ADDREFENTITYTOSCENE,
	CG_R_ADDPOLYTOSCENE, CG_R_ADDPOLYSTOSCENE, CG_R_LIGHTFORPOINT, CG_R_ADDLIGHTTOSCENE, CG_R_ADDADDITIVELIGHTTOSCENE,
	CG_R_RENDERSCENE, CG_R_SETCOLOR, CG_R_DRAWSTRETCHPIC, CG_R_MODELBOUNDS, CG_R_LERPTAG, CG_GETGLCONFIG,
	CG_GETGAMESTATE, CG_GETCURRENTSNAPSHOTNUMBER, CG_GETSNAPSHOT, CG_GETSERVERCOMMAND, CG_GETCURRENTCMDNUMBER,
	CG_GETUSERCMD, CG_SETUSERCMDVALUE, CG_MEMORY_REMAINING, CG_KEY_ISDOWN, CG_KEY_GETCATCHER, CG_KEY_SETCATCHER,
	CG_KEY_GETKEY, CG_MEMSET, CG_MEMCPY, CG_STRNCPY, CG_SIN, CG_COS, CG_ATAN2, CG_SQRT, CG_FLOOR, CG_CEIL, CG_ACOS,
	CG_PC_ADD_GLOBAL_DEFINE, CG_PC_LOAD_SOURCE, CG_PC_FREE_SOURCE, CG_PC_READ_TOKEN, CG_PC_SOURCE_FILE_AND_LINE,
	CG_S_STOPBACKGROUNDTRACK, CG_REAL_TIME, CG_SNAPVECTOR, CG_CIN_PLAYCINEMATIC, CG_CIN_STOPCINEMATIC,
	CG_CIN_RUNCINEMATIC, CG_CIN_DRAWCINEMATIC, CG_CIN_SETEXTENTS, CG_R_REMAP_SHADER, CG_GET_ENTITY_TOKEN, CG_R_INPVS,
};
#define NHANDLED ((int)(sizeof(handled) / sizeof(handled[0])))
static int trap_ok[256], trap_calls[256];

static void gen_syscall(void) {
	int t, i;
	int k = rn(100);
	if (k < 6) {
		static const int bad[] = { CG_CM_LOADMODEL, CG_FS_SEEK + 1, CG_FS_SEEK + 2, CG_FS_SEEK + 3, CG_TESTPRINTINT, CG_TESTPRINTFLOAT, 99, 112, -1, 255 };
		args[0] = rn(4) ? bad[rn(10)] : (intptr_t)rnd64();
		return;
	}
	if (k < 16) t = CG_GETSERVERCOMMAND;
	else if (k < 22) t = CG_GETSNAPSHOT;
	else if (k < 25) t = CG_GETUSERCMD;
	else t = handled[rn(NHANDLED)];
	memset(args, 0, sizeof(args));
	for (i = 1; i < 16; i++) args[i] = (intptr_t)rnd64(); /* what a call doesn't use */
	args[0] = t;
	switch (t) {
	case CG_PRINT: case CG_ERROR: case CG_SENDCONSOLECOMMAND: case CG_ADDCOMMAND: case CG_REMOVECOMMAND: case CG_SENDCLIENTCOMMAND:
	case CG_CM_LOADMAP: case CG_R_LOADWORLDMAP: case CG_R_REGISTERMODEL: case CG_R_REGISTERSKIN: case CG_R_REGISTERSHADER:
	case CG_R_REGISTERSHADERNOMIP: case CG_KEY_GETKEY: case CG_PC_ADD_GLOBAL_DEFINE: case CG_PC_LOAD_SOURCE:
		args[1] = gstr();
		break;
	case CG_CVAR_REGISTER: args[1] = gaddr(sizeof(vmCvar_t), 1, rn(2)); args[2] = gstr(); args[3] = gstr(); args[4] = gint(); break;
	case CG_CVAR_UPDATE: {
		int h = rn(10) ? rn(8) : (int)rnd();
		args[1] = gaddr(sizeof(vmCvar_t), 1, 1);
		vm_put(args[1], &h, 4);
		break;
	}
	case CG_CVAR_SET: args[1] = gstr(); args[2] = gstr(); break;
	case CG_CVAR_VARIABLESTRINGBUFFER: args[1] = gstr(); args[3] = glen(); args[2] = gaddr(room(args[3]), 1, 0); break;
	case CG_ARGV: args[1] = gint(); args[3] = glen(); args[2] = gaddr(room(args[3]), 1, 0); break;
	case CG_ARGS: case CG_GET_ENTITY_TOKEN: args[2] = glen(); args[1] = gaddr(room(args[2]), 1, 0); break;
	case CG_FS_FOPENFILE: args[1] = gstr(); args[2] = gaddr(4, 1, 1); args[3] = gint(); break;
	case CG_FS_READ: case CG_FS_WRITE: args[2] = glen(); args[1] = gaddr(room(args[2]), 1, 0); args[3] = rn(4) ? rn(64) : 0; break;
	case CG_FS_FCLOSEFILE: case CG_CM_INLINEMODEL: case CG_S_STOPLOOPINGSOUND: case CG_S_CLEARLOOPINGSOUNDS: case CG_KEY_ISDOWN:
	case CG_KEY_SETCATCHER: case CG_PC_FREE_SOURCE: case CG_CIN_STOPCINEMATIC: case CG_CIN_RUNCINEMATIC: case CG_CIN_DRAWCINEMATIC:
		args[1] = gint();
		break;
	case CG_FS_SEEK: args[1] = gint(); args[2] = gint(); args[3] = gint(); break;
	case CG_CM_TEMPBOXMODEL: case CG_CM_TEMPCAPSULEMODEL: case CG_R_INPVS: args[1] = gvec(1); args[2] = gvec(1); break;
	case CG_CM_POINTCONTENTS: args[1] = gvec(1); args[2] = gint(); break;
	case CG_CM_TRANSFORMEDPOINTCONTENTS: args[1] = gvec(1); args[2] = gint(); args[3] = gvec(1); args[4] = gvec(1); break;
	case CG_CM_BOXTRACE: case CG_CM_CAPSULETRACE: case CG_CM_TRANSFORMEDBOXTRACE: case CG_CM_TRANSFORMEDCAPSULETRACE:
		args[1] = gaddr(sizeof(trace_t), 1, rn(2));
		for (i = 2; i <= 5; i++) args[i] = gvec(1);
		args[6] = gint();
		args[7] = gint();
		args[8] = gvec(1);
		args[9] = gvec(1);
		break;
	case CG_CM_MARKFRAGMENTS:
		args[1] = gcount(20);
		args[2] = gaddr(12 * room(args[1] < 1 ? 1 : args[1] > 1000 ? 0 : args[1]), 1, 1);
		args[3] = gvec(1);
		args[4] = gcount(40);
		args[5] = gaddr(12 * room(args[4] > 1000 ? 0 : args[4]), 1, 1);
		args[6] = gcount(20);
		args[7] = gaddr(sizeof(markFragment_t) * room(args[6] > 1000 ? 0 : args[6]), 1, 1);
		break;
	case CG_S_STARTSOUND: args[1] = gvec(1); args[2] = gint(); args[3] = gint(); args[4] = gint(); break;
	case CG_S_STARTLOCALSOUND: case CG_SETUSERCMDVALUE: args[1] = gint(); args[2] = t == CG_SETUSERCMDVALUE ? gflt() : gint(); break;
	case CG_S_ADDLOOPINGSOUND: case CG_S_ADDREALLOOPINGSOUND: args[1] = gint(); args[2] = gvec(1); args[3] = gvec(1); args[4] = gint(); break;
	case CG_S_UPDATEENTITYPOSITION: args[1] = gint(); args[2] = gvec(1); break;
	case CG_S_RESPATIALIZE: args[1] = gint(); args[2] = gvec(1); args[3] = gaddr(36, 1, 1); args[4] = gint(); break;
	case CG_S_REGISTERSOUND: args[1] = gstr(); args[2] = gint(); break;
	case CG_S_STARTBACKGROUNDTRACK: args[1] = gstr(); args[2] = gstr(); break;
	case CG_R_REGISTERFONT: args[1] = gstr(); args[2] = gint(); args[3] = gaddr(sizeof(fontInfo_t), 1, 1); break;
	case CG_R_ADDREFENTITYTOSCENE: args[1] = gaddr(sizeof(refEntity_t), 1, 1); break;
	case CG_R_ADDPOLYTOSCENE: args[1] = gint(); args[2] = gcount(30); args[3] = gaddr(sizeof(polyVert_t) * room(args[2] > 1000 ? 0 : args[2]), 1, 1); break;
	case CG_R_ADDPOLYSTOSCENE: {
		intptr_t nv = gcount(10), np;
		switch (rn(10)) {
		case 0: np = -1 - rn(3); break;
		case 1: np = INT_MAX / (int)sizeof(polyVert_t) + rn(3); break;
		case 2: np = (intptr_t)rnd64(); break;
		default: np = rn(10);
		}
		args[1] = gint();
		args[2] = nv;
		args[4] = np;
		args[3] = gaddr(nv >= 0 && nv <= 1000 && np >= 0 && np <= 1000 ? (long)(nv * np * (long)sizeof(polyVert_t)) : 0, 1, 1);
		break;
	}
	case CG_R_LIGHTFORPOINT: for (i = 1; i <= 4; i++) args[i] = gvec(1); break;
	case CG_R_ADDLIGHTTOSCENE: case CG_R_ADDADDITIVELIGHTTOSCENE: args[1] = gvec(1); for (i = 2; i <= 5; i++) args[i] = gflt(); break;
	case CG_R_RENDERSCENE: args[1] = gaddr(sizeof(refdef_t), 1, 1); break;
	case CG_R_SETCOLOR: args[1] = gaddr(16, 1, 1); break;
	case CG_R_DRAWSTRETCHPIC: for (i = 1; i <= 8; i++) args[i] = gflt(); args[9] = gint(); break;
	case CG_R_MODELBOUNDS: args[1] = gint(); args[2] = gvec(1); args[3] = gvec(1); break;
	case CG_R_LERPTAG: args[1] = gaddr(sizeof(orientation_t), 1, 1); args[2] = gint(); args[3] = gint(); args[4] = gint(); args[5] = gflt(); args[6] = gstr(); break;
	/* what cl_cgame.c writes itself: never NULL (it would crash both) */
	case CG_GETGLCONFIG: args[1] = gaddr(sizeof(glconfig_t), 0, rn(4)); break;
	case CG_GETGAMESTATE: args[1] = gaddr(sizeof(gameState_t), 0, rn(4)); break;
	case CG_GETCURRENTSNAPSHOTNUMBER: args[1] = gaddr(4, 0, rn(4)); args[2] = gaddr(4, 0, rn(4)); break;
	case CG_GETSNAPSHOT:
		args[1] = rn(3) == 0 ? last_fill : rn(10) ? ref_cl.snap.messageNum - rn(40) + rn(2) : rn(2) ? (int)rnd() : (intptr_t)rnd64() | ref_cl.snap.messageNum;
		args[2] = gaddr(sizeof(snapshot_t), 0, rn(4));
		break;
	case CG_GETSERVERCOMMAND:
		args[1] = rn(10) ? ref_clc.serverCommandSequence - (rn(3) ? rn(4) : rn(140)) + rn(2) : rn(2) ? (int)rnd() : (intptr_t)rnd64();
		break;
	case CG_GETUSERCMD:
		args[1] = rn(10) ? ref_cl.cmdNumber - rn(70) + rn(2) : (int)rnd();
		args[2] = gaddr(sizeof(usercmd_t), 0, rn(4));
		break;
	case CG_MEMSET: args[3] = glen(); args[1] = gaddr(room(args[3]), 0, 0); args[2] = gint(); break;
	case CG_MEMCPY: args[3] = glen(); args[1] = gaddr(room(args[3]), 0, 0); args[2] = gaddr(room(args[3]), 0, 0); break;
	case CG_STRNCPY: args[3] = glen(); args[1] = gaddr(room(args[3]), 0, 0); args[2] = gstr(); break;
	case CG_SIN: case CG_COS: case CG_SQRT: case CG_FLOOR: case CG_CEIL: case CG_ACOS: args[1] = gflt(); break;
	case CG_ATAN2: args[1] = gflt(); args[2] = gflt(); break;
	case CG_PC_READ_TOKEN: args[1] = gint(); args[2] = gaddr(sizeof(pc_token_t), 1, 1); break;
	case CG_PC_SOURCE_FILE_AND_LINE: args[1] = gint(); args[2] = gaddr(rn(20) ? 301 : 0, 0, 0); args[3] = gaddr(4, 0, rn(4)); break;
	case CG_REAL_TIME: args[1] = gaddr(sizeof(qtime_t), 1, 1); break;
	case CG_SNAPVECTOR: args[1] = gvec(1); break;
	case CG_CIN_PLAYCINEMATIC: args[1] = gstr(); for (i = 2; i <= 6; i++) args[i] = gint(); break;
	case CG_CIN_SETEXTENTS: for (i = 1; i <= 5; i++) args[i] = gint(); break;
	case CG_R_REMAP_SHADER: args[1] = gstr(); args[2] = gstr(); args[3] = gstr(); break;
	default: break; /* no arguments */
	}
}

/* ---- operations ------------------------------------------------------- */

enum { OP_SYSCALL, OP_COMMANDS, OP_STATE, OP_FRAME, OP_INIT, OP_SHUTDOWN, OP_GAMECOMMAND, OP_RENDER, OP_FIRST, OP_FILL, OP_PLAYER, OP_KINDS };
static const char *opname[] = { "syscall", "commands", "state", "frame", "init", "shutdown", "gamecommand", "render", "firstsnapshot", "fill", "player" };

static int opkind, ncommands;
static unsigned long long opsalt; /* what the engine returns varies from operation to operation */
static intptr_t rets[2];
static int stereo;

static void gen_op(void) {
	int k = rn(100);
	opsalt = rnd64();
	if (k < 62) opkind = OP_SYSCALL;
	else if (k < 72) opkind = OP_COMMANDS;
	else if (k < 80) opkind = OP_STATE;
	else if (k < 89) opkind = OP_FRAME;
	else if (k < 91) opkind = OP_INIT;
	else if (k < 92) opkind = OP_SHUTDOWN;
	else if (k < 94) opkind = OP_GAMECOMMAND;
	else if (k < 95) opkind = OP_RENDER;
	else if (k < 96) opkind = OP_FIRST;
	else if (k < 98) opkind = OP_FILL;
	else opkind = OP_PLAYER;

	switch (opkind) {
	case OP_SYSCALL: gen_syscall(); break;
	case OP_COMMANDS: {
		/* new server commands, the same into both, and the cgame runs them
		   in order; sometimes a big configstring in pieces (bcs0, bcs1s,
		   bcs2), sometimes past BIG_INFO_STRING */
		int n = 1 + rn(4), i, big = rn(5) == 0;
		if (rn(20) == 0) { int j = rn(2) ? 200 : -rn(200); BOTH(CLC->serverCommandSequence += j); }
		int exact = big && rn(2), total = 0, idx = rn(4) ? CS_PLAYERS + rn(MAX_CLIENTS) : rn(MAX_CONFIGSTRINGS);
		if (big) n = exact ? 10 + rn(2) : 2 + rn(rn(3) ? 6 : 12);
		/* exact: the last piece takes the string to BIG_INFO_STRING - 2 .. + 1 */
		total = (int)strlen(va("cs %d \"", idx));
		for (i = 0; i < n; i++) {
			char b[MAX_STRING_CHARS];
			if (big) {
				char piece[1000];
				int len = rn(3) ? 900 + rn(90) : rn(200), k;
				if (exact) {
					int last = i == n - 1;
					len = 950;
					if (last || (rn(4) == 0 && i)) {
						len = BIG_INFO_STRING - 2 + rn(4) - total - (last ? 1 : 0);
						if (len < 0) len = 0;
						if (len > 990) len = 990;
					}
				}
				total += len;
				rstring(piece, len);
				for (k = 0; piece[k]; k++) if (piece[k] == '"') piece[k] = 'q';
				for (k = 0; piece[k]; k++) if ((unsigned char)piece[k] <= ' ') piece[k] = 'w'; /* the token's length is the piece's */
				Com_sprintf(b, sizeof(b), "bcs%d %d \"%s\"", i == 0 ? 0 : i == n - 1 ? 2 : 1, idx, piece);
				if (!exact && rn(30) == 0) server_command(b, sizeof(b));
			} else server_command(b, sizeof(b));
			BOTH(CLC->serverCommandSequence++; Q_strncpyz(CLC->serverCommands[CLC->serverCommandSequence & (MAX_RELIABLE_COMMANDS - 1)], b, MAX_STRING_CHARS));
		}
		ncommands = n;
		args[0] = CG_GETSERVERCOMMAND;
		args[1] = ref_clc.serverCommandSequence - n + 1;
		break;
	}
	case OP_STATE: {
		int v = (int)rnd(), w = rn(100);
		switch (rn(26)) {
		case 0: BOTH(CLC->demoplaying = w < 50 ? !CLC->demoplaying : CLC->demoplaying); break;
		case 1: BOTH(CLS->state = w < 50 ? CA_ACTIVE : w < 85 ? CA_PRIMED : CA_CONNECTED); break;
		case 2: BOTH(CLC->firstDemoFrameSkipped = w & 1); break;
		case 3: BOTH(CL->newSnapshots = w & 1); break;
		case 4: BOTH(CL->snap.valid = w < 90); break;
		case 5: BOTH(CL->snap.serverTime += w - 30); break;
		case 6: BOTH(CL->snap.snapFlags = w < 70 ? 0 : w < 85 ? SNAPFLAG_NOT_ACTIVE : v); break;
		case 7: BOTH(CLS->realtime += w * 3 - 50); break;
		case 8: BOTH(CL->serverTimeDelta = w < 70 ? CL->serverTimeDelta + w - 50 : v); break;
		case 9: BOTH(CL->oldFrameServerTime += w - 80); break;
		case 10: BOTH(scv[side].timeNudge.integer = w < 50 ? w - 25 : v); break;
		case 11: BOTH(scv[side].freezeDemo.integer = w & 1); break;
		case 12: BOTH(scv[side].timedemo.integer = w & 1); break;
		case 13: BOTH(scv[side].showTimeDelta.integer = w < 30); break;
		case 14: BOTH(scv[side].timeSync.integer = w % 3); break;
		case 15: BOTH(scv[side].timescale.value = w < 60 ? 1 : w < 75 ? 0 : (float)w / 37); break;
		case 16: BOTH(scv[side].netstats.integer = w & 1); break;
		case 17: BOTH(scv[side].chatArrow.integer = w < 30); break;
		case 18: BOTH(scv[side].sv_running.integer = w & 1; scv[side].paused.integer = w < 20); paused = rn(2); break;
		case 19: BOTH(Q_strncpyz(scv[side].action, w < 50 ? "" : "timedemo 1; demo x", sizeof(scv[side].action))); break;
		case 20: { int c = pick_clientnum(); BOTH(CLC->clientNum = c); } break;
		case 21: BOTH(CLS->mod = w & 3); break;
		case 22: BOTH(CL->snap.ps.persistant[PERS_TEAM] = w & 3; CL->spreeCount = w < 10 ? 0x7fffffff : w < 20 ? 16777217 + w : CL->spreeCount); break;
		case 23: lowmem = w & 1; vm_fail = w < 15; cl_connectedToPureServer = rn(2); cl_connectedToCheatServer = rn(2); BOTH(scv[side].has_snaps = w & 2); break;
		case 24: demo_mode = rn(3); vmcall_hi = rn(2) ? (int)rnd() : 0; stereo = rn(3); init_error = w < 20; break;
		case 25: {
			static const char *mv[] = { "4.3.4", "4.2.023", "4.1", "", "x4.3", "4.0" };
			const char *m = mv[rn(6)];
			BOTH(cv_set("ui_modversion", m));
			m = rn(4) ? "2" : rn(2) ? "-1" : rn(2) ? "1e20" : "nan";
			BOTH(cv_set("vm_cgame", m));
			m = rn(3) ? va("%d", rn(18) - 2) : "1e12";
			{ const char *which = rn(2) ? "cg_skinAlly" : "cg_skinEnemy"; BOTH(cv_set(which, m)); }
			break;
		}
		}
		break;
	}
	case OP_FILL: {
		/* a snapshot, and entities for it */
		int msg = ref_cl.snap.messageNum - rn(40), slot = msg & PACKET_MASK, n, pe, i;
		clSnapshot_t s;
		byte *b = (byte *)&s;
		for (i = 0; i < (int)sizeof(s); i++) b[i] = (byte)rnd();
		s.valid = rn(6) != 0;
		s.messageNum = msg;
		n = rn(8) ? rn(150) : rn(2) ? MAX_ENTITIES_IN_SNAPSHOT - 1 + rn(rn(2) ? 3 : 100) : -rn(3);
		s.numEntities = n;
		pe = ref_cl.parseEntitiesNum - (rn(4) == 0 ? MAX_PARSE_ENTITIES - 1 + rn(3) : rn(8) ? rn(500) : rn(4000));
		s.parseEntitiesNum = pe;
		last_fill = msg;
		i = rn(4) == 0 ? 50 : 0;
		BOTH(CL->snapshots[slot] = s; CL->parseEntitiesNum += i);
		break;
	}
	case OP_FRAME:
		/* a snapshot came in since the last frame */
		if (rn(3) == 0) {
			int dt = rn(10) ? rn(60) : -rn(60);
			BOTH(CL->newSnapshots = qtrue; CL->snap.valid = qtrue; CL->snap.serverTime += dt; CLS->realtime += 16);
		} else BOTH(CLS->realtime += 16);
		break;
	case OP_PLAYER: {
		int n = rn(MAX_CLIENTS);
		player_cs(n);
		break;
	}
	}
}

static void run_op(void) {
	intptr_t a[16];
	memcpy(a, args, sizeof(a));
	rets[side] = -12345;
	demo_reads = 0;
	switch (opkind) {
	case OP_SYSCALL:
		rets[side] = side ? CL_CgameSystemCalls(a) : ref_CL_CgameSystemCalls(a);
		if (!side && args[0] >= 0 && args[0] < 256) trap_ok[args[0]]++;
		break;
	case OP_COMMANDS: {
		int j;
		rets[side] = 0;
		for (j = 0; j < ncommands; j++) {
			a[1] = args[1] + j;
			rets[side] = rets[side] * 3 + (side ? CL_CgameSystemCalls(a) : ref_CL_CgameSystemCalls(a));
			if (!side) cgame_stats[2] += (int)(rets[side] % 3 != 0);
		}
		break;
	}
	case OP_FRAME: if (side) CL_SetCGameTime(); else ref_CL_SetCGameTime(); break;
	case OP_INIT: if (side) CL_InitCGame(); else ref_CL_InitCGame(); break;
	case OP_SHUTDOWN: if (side) CL_ShutdownCGame(); else ref_CL_ShutdownCGame(); break;
	case OP_GAMECOMMAND: rets[side] = side ? CL_GameCommand() : ref_CL_GameCommand(); break;
	case OP_RENDER: if (side) CL_CGameRendering(stereo); else ref_CL_CGameRendering(stereo); break;
	case OP_FIRST: if (side) CL_FirstSnapshot(); else ref_CL_FirstSnapshot(); break;
	default: break;
	}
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

static void count_stats(void) {
	/* what the C did: 2 errors, 3 commands the cgame saw, 4 snapshots
	   handed over, 5 configstrings changed, 6 demo reads, 7 frames */
	if (errs[0]) cgame_stats[1]++;
	if (opkind == OP_SYSCALL || opkind == OP_COMMANDS) {
		if (opkind == OP_SYSCALL && args[0] == CG_GETSERVERCOMMAND && !errs[0] && rets[0]) cgame_stats[2]++;
		if (args[0] == CG_GETSNAPSHOT && !errs[0] && rets[0]) cgame_stats[3]++;
	}
	cgame_stats[5] += demo_reads;
	if (opkind == OP_FRAME && !errs[0]) cgame_stats[6]++;
}

int cgame_run(unsigned seed, int nops, int verb, char *why, int whylen) {
	int i, s;
	long d;
	rs = 0x853c49e6748fea9bULL ^ ((unsigned long long)seed << 17) ^ seed;
	rnd();
	verbose = verb;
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
		int spree = ref_cl.spreeCount;
		gen_op();
		if (verbose >= 2) fprintf(stderr, " op %d %s %ld %ld\n", i, opname[opkind], (long)args[0], (long)args[1]);
		for (s = 0; s < 2; s++) {
			side = s;
			point_cvars();
			trace[s] = 0xcbf29ce484222325ULL ^ opsalt;
			errs[s] = 0;
			errmsg[s][0] = 0;
			if (!setjmp(env)) run_op();
		}
		if (opkind == OP_SYSCALL || opkind == OP_COMMANDS) {
			if (args[0] >= 0 && args[0] < 256) trap_calls[args[0]]++;
			/* CG_ERROR's success is its own error */
			if (args[0] == CG_ERROR && errs[0] && strncmp(errmsg[0], "VM_Arg", 6)) trap_ok[CG_ERROR]++;
		}
		if (verbose >= 2) fprintf(stderr, "  returned %ld %ld\n", (long)rets[0], (long)rets[1]);
		cgame_stats[0]++;
		count_stats();
		if (ref_cl.spreeCount > spree) cgame_stats[7]++;
		if (ref_cl.spreeCount < spree) cgame_stats[8]++;

#define FAIL(...) do { snprintf(why, whylen, __VA_ARGS__); return i + 1; } while (0)
		if (errs[0] != errs[1] || strcmp(errmsg[0], errmsg[1]))
			FAIL("%s %ld: error C %d \"%s\", Zig %d \"%s\"", opname[opkind], (long)args[0], errs[0], errmsg[0], errs[1], errmsg[1]);
		if (trace[0] != trace[1]) FAIL("%s %ld: the calls and prints differ (CGAME_VERBOSE=2 to see them)", opname[opkind], (long)args[0]);
		if (!errs[0] && rets[0] != rets[1]) FAIL("%s %ld: returned %ld and %ld", opname[opkind], (long)args[0], (long)rets[0], (long)rets[1]);
		/* all of cl and clc every 8th operation and at the end; in between,
		   all but the entity ring and the command strings (nothing here
		   writes those) */
		if (i % 8 == 7 || i == nops - 1) {
			if ((d = diff_range(&ref_cl, &cl, 0, sizeof(cl))) >= 0) FAIL("%s %ld: cl differs at byte %ld", opname[opkind], (long)args[0], d);
			if ((d = diff_range(&ref_clc, &clc, 0, sizeof(clc))) >= 0) FAIL("%s %ld: clc differs at byte %ld", opname[opkind], (long)args[0], d);
		} else {
			if ((d = diff_range(&ref_cl, &cl, 0, offsetof(clientActive_t, entityBaselines))) >= 0 ||
				(d = diff_range(&ref_cl, &cl, offsetof(clientActive_t, spreeCount), sizeof(cl) - offsetof(clientActive_t, spreeCount))) >= 0)
				FAIL("%s %ld: cl differs at byte %ld", opname[opkind], (long)args[0], d);
			if ((d = diff_range(&ref_clc, &clc, 0, offsetof(clientConnection_t, reliableCommands))) >= 0 ||
				(d = diff_range(&ref_clc, &clc, offsetof(clientConnection_t, serverMessageSequence),
					offsetof(clientConnection_t, serverCommands) - offsetof(clientConnection_t, serverMessageSequence))) >= 0 ||
				(d = diff_range(&ref_clc, &clc, offsetof(clientConnection_t, download), sizeof(clc) - offsetof(clientConnection_t, download))) >= 0)
				FAIL("%s %ld: clc differs at byte %ld", opname[opkind], (long)args[0], d);
		}
		if ((d = diff_range(&ref_cls, &cls, 0, sizeof(cls))) >= 0) FAIL("%s %ld: cls differs at byte %ld", opname[opkind], (long)args[0], d);
		if ((ref_cgvm == fakevm[0]) != (cgvm == fakevm[1]) || (ref_cgvm == NULL) != (cgvm == NULL)) FAIL("%s: cgvm differs", opname[opkind]);
		if ((d = diff_range(vmmem[0], vmmem[1], 0, VMSIZE)) >= 0) FAIL("%s %ld: the VM's memory differs at %ld", opname[opkind], (long)args[0], d);
		if (tok_hash(0) != tok_hash(1)) FAIL("%s %ld: the tokenized command differs", opname[opkind], (long)args[0]);
		if (!scv_same()) FAIL("%s: the client's cvars differ", opname[opkind]);
		if (ncvars[0] != ncvars[1] || differs((const unsigned char *)cvars[0], (const unsigned char *)cvars[1], sizeof(cvars[0]))) FAIL("%s: the cvars differ", opname[opkind]);
		if (msec[0] != msec[1]) FAIL("%s: Sys_Milliseconds calls differ", opname[opkind]);
#undef FAIL
	}
	return 0;
}

/* the first path no scenario took, or NULL */
const char *cgame_unmarked(void) {
	int i;
	for (i = 0; i < NMARKS; i++) if (!mark_hits[i]) return marks[i];
	if (!cgame_stats[7]) return "a kill";
	if (!cgame_stats[8]) return "a team kill";
	return NULL;
}

/* the first system call the C handles that no scenario made succeed, or -1 */
int cgame_uncovered(void) {
	int i;
	for (i = 0; i < NHANDLED; i++) if (trap_ok[handled[i]] <= 0) return handled[i];
	return -1;
}
