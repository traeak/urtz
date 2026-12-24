/* Stubs and the scenario driver for src/client/main_test.zig: the engine's
 * calls traced with the state they find, some of which do what they may do
 * to the client in the middle of a call, and the random operations both
 * sides run. */
#include <limits.h>
#include <math.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include "../code/client/client.h"

extern clientActive_t ref_cl;
extern clientConnection_t ref_clc;
extern clientStatic_t ref_cls;
extern refexport_t ref_re;
extern vm_t *ref_cgvm;
void ref_CL_CDDialog(void), ref_CL_ShutdownAll(void), ref_CL_FlushMemory(void), ref_CL_Frame(int msec), ref_CL_ShutdownRef(void);
void ref_CL_StartHunkUsers(void), ref_CL_Init(void), ref_CL_Shutdown(void), ref_main_reset(void), zig_main_reset(void);
int ref_CL_ScaledMilliseconds(void), CL_ScaledMilliseconds(void);
void QDECL CL_RefPrintf(int level, const char *fmt, ...);

#define CALL(f, ...) (side ? f(__VA_ARGS__) : ref_##f(__VA_ARGS__))
static int side; /* 0: the C, 1: the Zig */
#define CL (side ? &cl : &ref_cl)
#define CLC (side ? &clc : &ref_clc)
#define CLS (side ? &cls : &ref_cls)
#define CGVM (side ? &cgvm : &ref_cgvm)
int main_stats[4];
static int verbose;

/* the cvars cl_main.c keeps */
#define KEPT(X) X(cl_noprint) X(cl_timeout) X(cl_timeNudge) X(cl_shownet) X(cl_showSend) X(cl_showTimeDelta) X(cl_netstats) X(cl_timeSync) X(cl_freezeDemo) X(rcon_client_password) X(cl_activeAction) X(cl_timedemo) X(cl_autoRecordDemo) X(cl_aviFrameRate) X(cl_aviMotionJpeg) X(rconAddress) X(cl_maxpackets) X(cl_packetdup) X(cl_sensitivity) X(cl_platformSensitivity) X(cl_mouseAccel) X(cl_freelook) X(cl_mouseAccelStyle) X(cl_mouseAccelOffset) X(cl_showMouseRate) X(cl_lastServerAddress) X(cl_chatArrow) X(cl_autoDownload) X(cl_conXOffset) X(cl_inGameVideo) X(cl_serverStatusResendTime) X(m_pitch) X(m_yaw) X(m_forward) X(m_side) X(m_filter) X(cl_lanForcePackets) X(cl_guidServerUniq) X(cl_altTab)
#define X(n) extern cvar_t *n, *ref_##n;
KEPT(X)
#undef X
extern cvar_t *ref_cl_masters[CL_MAX_MASTER_SERVERS];
#define X(n) { #n, { &ref_##n, &n } },
static struct { const char *name; cvar_t **p[2]; } kept[] = { KEPT(X)
	{ "master1", { &ref_cl_masters[0], &cl_masters[0] } }, { "master2", { &ref_cl_masters[1], &cl_masters[1] } },
	{ "master3", { &ref_cl_masters[2], &cl_masters[2] } }, { "master4", { &ref_cl_masters[3], &cl_masters[3] } } };
#undef X
#define NKEPT ((int)(sizeof(kept) / sizeof(kept[0])))

/* other files' */
cvar_t *cl_yawspeed, *cl_pitchspeed, *cl_anglespeedkey, *cl_run, *cl_timegraph;
static cvar_t **others[] = { &cl_yawspeed, &cl_pitchspeed, &cl_anglespeedkey, &cl_run };
static cvar_t cv_timegraph, cv_timescale, cv_running, cv_server;
cvar_t *com_timescale = &cv_timescale, *com_cl_running = &cv_running, *com_sv_running = &cv_server;
vm_t *uivm;
int g_console_field_width;
field_t g_consoleField;
static int a_vm, b_vm;

/* each side's */
static vm_t *ui[2];
static int running[2], avi[2];

static unsigned long long trace[2];
static int ncalls[2], op_errat;
static jmp_buf errjmp;
static void th(const void *p, int n) {
	const byte *b = p;
	unsigned long long h = trace[side];
	while (n-- > 0) h = (h ^ *b++) * 1099511628211ull;
	trace[side] = h;
}
/* what the scenarios must have met, or they test less than they seem to */
static const char *marks[] = {
	"Couldn't initialize refresh", "recursive shutdown", "S_Init in the middle", "an error in the middle", "VM_Call 0", "no menus", "no menus for the cd", "left to download",
	"re.TakeVideoFrame forced", "an endless frame", "a short frame", "a long frame", "Cbuf_ExecuteText 0 record", "CL_StopRecord_f", "SCR_DebugGraph", "new spawn", "CL_InitCGame", "a cinematic",
	"CM_ClearMap", "Hunk_ClearToMark", "Hunk_Clear ", "undefined", "CLMAIN_TEST=", "Sys_SetEnv", "model is set to", "Cvar_Set headmodel", "only be used when playing", "no free file name", "videos/video0003", "videos/video9999",
	"QKEY: found", "QKEY: file size", "QKEY: could not open", "QKEY: generated", "scaled -2147483648", "scaled 2147483647", "scaled 0", "Cmd_RemoveCommand reconnect", "started twice", "not running", "the renderer again",
};
#define NMARKS ((int)(sizeof(marks) / sizeof(marks[0])))
static int mark_hits[NMARKS];
static void mark(const char *b) {
	int i;
	if (!side) for (i = 0; i < NMARKS; i++) if (!mark_hits[i] && strstr(b, marks[i])) mark_hits[i]++;
}
static void tr(const char *fmt, ...) {
	static char b[20000];
	int s[18];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	th(b, strlen(b) + 1);
	mark(b);
	s[0] = CLS->state; s[1] = CLS->keyCatchers; s[2] = CLS->realtime; s[3] = CLS->framecount; s[4] = CLS->frametime; s[5] = CLS->realFrametime;
	s[6] = CLS->rendererStarted; s[7] = CLS->soundStarted; s[8] = CLS->soundRegistered; s[9] = CLS->uiStarted; s[10] = CLS->cgameStarted; s[11] = CLS->cddialog;
	s[12] = CLC->demorecording; s[13] = CL->spawnCount; s[14] = CL->spreeCount; memcpy(&s[15], &CLC->aviVideoFrameRemainder, 4);
	s[16] = (uivm != NULL) | (*CGVM != NULL) << 1 | ((side ? &re : &ref_re)->Shutdown != NULL) << 2; s[17] = cv_running.integer;
	th(s, sizeof(s));
	if (verbose >= 3) fprintf(stderr, "  %d: %s [state %d catch %d time %d frame %d %d/%d on %d%d%d%d%d cd %d rec %d vms %d]\n", side, b, s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7], s[8], s[9], s[10], s[11], s[12], s[16]);
	if (++ncalls[side] == op_errat) { mark("an error in the middle"); if (!side) main_stats[3]++; longjmp(errjmp, 1); }
}

static unsigned rng;
static unsigned rnd(void) { rng = rng * 1103515245u + 12345u; return (rng >> 8) & 0xffffff; }
static int pick(int n) { return n <= 0 ? 0 : (int)(rnd() % (unsigned)n); }

/* what the calls do in this operation */
static int op_http, op_httpleft, op_rec, op_timeout, op_active, op_cd, op_recurse, op_noref, op_width, op_ms, op_qlen, op_qopen, op_nfiles, op_argc, op_shader;
static const char *op_argv[8];
static char op_args[4000];

/* ---- the engine ------------------------------------------------------------ */
void QDECL Com_Printf(const char *fmt, ...) {
	static char b[16000];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_Printf %s", b);
}
void QDECL Com_DPrintf(const char *fmt, ...) {
	static char b[16000];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_DPrintf %s", b);
}
void QDECL Com_Error(int level, const char *fmt, ...) {
	char b[2048];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_Error %d %s", level, b);
	longjmp(errjmp, 1);
}
#define MAXCV 120
static cvar_t cv[2][MAXCV];
static char cvname[2][MAXCV][64];
static int ncv[2];
static cvar_t *find(int s, const char *name) {
	int i;
	for (i = 0; i < ncv[s]; i++) if (!Q_stricmp(cvname[s][i], name)) return &cv[s][i];
	return NULL;
}
static void value(cvar_t *v, float f) { v->value = f; v->integer = f != f || fabsf(f) > 2e9f ? INT_MIN : (int)f; }
cvar_t *Cvar_Get(const char *name, const char *val, int flags) {
	cvar_t *v = find(side, name);
	tr("Cvar_Get %s %s %d", name, val, flags);
	if (!v) {
		if (ncv[side] == MAXCV) abort();
		v = &cv[side][ncv[side]];
		Q_strncpyz(cvname[side][ncv[side]++], name, 64);
		value(v, atof(val));
		v->name = cvname[side][v - cv[side]];
	}
	v->flags |= flags;
	return v;
}
/* the same value on both sides */
static void set(const char *name, float f) { int s; for (s = 0; s < 2; s++) { cvar_t *v = find(s, name); if (v) value(v, f); } }
void Cvar_Set(const char *name, const char *val) {
	tr("Cvar_Set %s %s", name, val);
	if (!strcmp(name, "cl_running")) cv_running.integer = atoi(val);
}
void Cvar_VariableStringBuffer(const char *name, char *b, int size) { tr("Cvar_VariableStringBuffer %s %d", name, size); Q_strncpyz(b, "sarge/krusade", size); }
int Cmd_Argc(void) { return op_argc; }
char *Cmd_Argv(int i) { return (char *)(i < 0 || i >= op_argc ? "" : op_argv[i]); }
char *Cmd_ArgsFrom(int n) { tr("Cmd_ArgsFrom %d", n); return op_args; }
void Cmd_RemoveCommand(const char *name) { tr("Cmd_RemoveCommand %s", name); }
void Cbuf_ExecuteText(int when, const char *text) { tr("Cbuf_ExecuteText %d %s", when, text); if (op_rec) CLC->demorecording = qtrue; }
void Cbuf_Execute(void) { tr("Cbuf_Execute"); }
void Sys_SetEnv(const char *name, const char *val) { tr("Sys_SetEnv %s %s", name, val); }
int Sys_Milliseconds(void) { return op_ms; }
void Com_RandomBytes(byte *b, int len) { int i; tr("Com_RandomBytes %d", len); for (i = 0; i < len; i++) b[i] = i * 7 + op_ms; }
intptr_t QDECL VM_Call(vm_t *vm, int n, ...) {
	va_list ap;
	int a;
	va_start(ap, n); a = va_arg(ap, int); va_end(ap);
	if (!vm) tr("VM_Call with NULL vm");
	tr("VM_Call %d %d %d", vm != uivm, n, a);
	CLS->keyCatchers |= KEYCATCH_UI;
	return 0;
}
void Hunk_Clear(void) { tr("Hunk_Clear "); }
void Hunk_ClearToMark(void) { tr("Hunk_ClearToMark"); }
void *Hunk_Alloc(int size, ha_pref p) { return NULL; }
void *Hunk_AllocateTempMemory(int size) { return NULL; }
void Hunk_FreeTempMemory(void *p) { }
void *Z_TagMalloc(int size, int tag) { tr("Z_TagMalloc %d %d", size, tag); return &a_vm; }
void Z_Free(void *p) { }
void CM_ClearMap(void) { tr("CM_ClearMap"); }
void CM_DrawDebugSurface(void (*d)(int, int, float *)) { }

/* ---- files ------------------------------------------------------------------- */
int FS_ReadFile(const char *n, void **b) { return -1; }
int FS_ReadHidden(const char *n, int which, void **b) { return -1; }
void FS_FreeFile(void *b) { }
void FS_WriteFile(const char *n, const void *b, int size) { }
char **FS_ListFiles(const char *d, const char *e, int *n) { return NULL; }
void FS_FreeFileList(char **l) { }
int FS_FileIsInPAK(const char *n, int *sum) { return -1; }
qboolean FS_FileExists(const char *n) {
	int i = -1;
	if (op_nfiles < 9990 || op_errat) tr("FS_FileExists %s", n); else th(n, strlen(n));
	sscanf(n, "videos/video%d", &i);
	return i < op_nfiles;
}
int FS_SV_FOpenFileRead(const char *n, fileHandle_t *f) { *f = op_qlen < 0 ? 0 : 7; tr("FS_SV_FOpenFileRead %s", n); return op_qlen; }
fileHandle_t FS_SV_FOpenFileWrite(const char *n) { tr("FS_SV_FOpenFileWrite %s", n); return op_qopen; }
int FS_Write(const void *b, int len, fileHandle_t f) { tr("FS_Write %d %d", len, f); th(b, len); return len; }
void FS_FCloseFile(fileHandle_t f) { tr("FS_FCloseFile %d", f); }
void FS_ClearPakReferences(int flags) { tr("FS_ClearPakReferences %d", flags); }
qboolean FS_ConditionalRestart(int feed) { tr("FS_ConditionalRestart %d", feed); return qtrue; }

/* ---- the client -------------------------------------------------------------- */
void CL_ForwardToServer_f(void) { tr("CL_ForwardToServer_f"); }
void CL_Configstrings_f(void) { tr("CL_Configstrings_f"); }
void CL_Clientinfo_f(void) { tr("CL_Clientinfo_f"); }
void CL_Disconnect_f(void) { tr("CL_Disconnect_f"); }
void CL_Record_f(void) { tr("CL_Record_f"); }
void CL_PlayDemo_f(void) { tr("CL_PlayDemo_f"); }
void CL_PlayCinematic_f(void) { tr("CL_PlayCinematic_f"); }
void CL_Connect_f(void) { tr("CL_Connect_f"); }
void CL_Reconnect_f(void) { tr("CL_Reconnect_f"); }
void CL_LocalServers_f(void) { tr("CL_LocalServers_f"); }
void CL_GlobalServers_f(void) { tr("CL_GlobalServers_f"); }
void CL_Rcon_f(void) { tr("CL_Rcon_f"); }
void CL_Ping_f(void) { tr("CL_Ping_f"); }
void CL_ServerStatus_f(void) { tr("CL_ServerStatus_f"); }
void CL_ShowIP_f(void) { tr("CL_ShowIP_f"); }
void CL_OpenedPK3List_f(void) { tr("CL_OpenedPK3List_f"); }
void CL_ReferencedPK3List_f(void) { tr("CL_ReferencedPK3List_f"); }
void CL_StopRecord_f(void) { tr("CL_StopRecord_f"); CLC->demorecording = qfalse; }
void CL_HTTP_Stop(void) { tr("CL_HTTP_Stop"); }
qboolean CL_HTTP_Active(void) { return op_http; }
void CL_HTTP_PerformDownload(void) { tr("CL_HTTP_PerformDownload"); if (op_httpleft < 2) CLC->httpDisconnected = op_httpleft; if (CLC->httpDisconnected) mark("left to download"); }
void CL_ShutdownCGame(void) { tr("CL_ShutdownCGame"); CLS->keyCatchers &= ~KEYCATCH_CGAME; CLS->cgameStarted = qfalse; *CGVM = NULL; }
void CL_InitCGame(void) { tr("CL_InitCGame"); *CGVM = (vm_t *)&b_vm; CLS->state = CA_PRIMED; }
void CL_ShutdownUI(void) { tr("CL_ShutdownUI"); CLS->keyCatchers &= ~KEYCATCH_UI; CLS->uiStarted = qfalse; uivm = NULL; }
void CL_InitUI(void) { tr("CL_InitUI"); uivm = (vm_t *)&a_vm; }
void CL_SendPureChecksums(void) { tr("CL_SendPureChecksums"); }
void CL_ResetPureClientAtServer(void) { tr("CL_ResetPureClientAtServer"); }
void CL_ClearState(void) { tr("CL_ClearState"); memset(CL, 0, sizeof(cl)); }
void CL_UpdateGUID(char *p, int n) { tr("CL_UpdateGUID %d %d", p != NULL, n); }
void CL_InitInput(void) { tr("CL_InitInput"); }
void CL_Disconnect(qboolean menu) {
	tr("CL_Disconnect %d", menu);
	if (op_recurse) { op_recurse = 0; CALL(CL_Shutdown); op_recurse = 1; }
	memset(CLC, 0, sizeof(clc));
	CLS->state = CA_DISCONNECTED;
}
void CL_CheckMasters(void) { tr("CL_CheckMasters"); if (op_cd) CLS->cddialog = qtrue; }
void CL_CheckUserinfo(void) { tr("CL_CheckUserinfo"); }
void CL_CheckTimeout(void) { tr("CL_CheckTimeout"); if (op_timeout) CLS->state = CA_DISCONNECTED; }
void CL_SendCmd(void) { tr("CL_SendCmd"); }
void CL_CheckForResend(void) { tr("CL_CheckForResend"); }
void CL_SetCGameTime(void) {
	tr("CL_SetCGameTime");
	if (!op_active) return;
	CLS->state = CA_ACTIVE;
	CL->snap.ps.persistant[PERS_SPAWN_COUNT] = op_active;
	if (CL->spawnCount != op_active) mark("new spawn");
}
void Con_Init(void) { tr("Con_Init"); }
void Con_RunConsole(void) { tr("Con_RunConsole"); }
void SCR_Init(void) { tr("SCR_Init"); cl_timegraph = &cv_timegraph; }
void SCR_UpdateScreen(void) { tr("SCR_UpdateScreen"); }
void SCR_RunCinematic(void) { tr("SCR_RunCinematic"); }
void SCR_DebugGraph(float v, int color) { tr("SCR_DebugGraph %a %d", v, color); }
int CIN_PlayCinematic(const char *n, int x, int y, int w, int h, int bits) { return -1; }
e_status CIN_RunCinematic(int h) { return FMV_EOF; }
void CIN_UploadCinematic(int h) { }
void S_Init(void) { tr("S_Init"); if (CLS->rendererStarted && cv_running.integer) mark("S_Init in the middle"); }
void S_Shutdown(void) { tr("S_Shutdown"); }
void S_Update(void) { tr("S_Update"); }
void S_DisableSounds(void) { tr("S_DisableSounds"); }
void S_StopAllSounds(void) { tr("S_StopAllSounds"); }
void S_BeginRegistration(void) { tr("S_BeginRegistration"); }
qboolean CL_VideoRecording(void) { return avi[side]; }
qboolean CL_CloseAVI(void) { tr("CL_CloseAVI"); avi[side] = 0; return qtrue; }
qboolean CL_OpenAVIForWriting(const char *n) { tr("CL_OpenAVIForWriting %s", n); avi[side] = 1; return qtrue; }
void CL_WriteAVIVideoFrame(const byte *b, int size) { }
void CL_TakeVideoFrame(void) { tr("re.TakeVideoFrame %s", CLS->state == CA_ACTIVE ? "" : "forced"); }

/* cl_main.c's own commands, by name */
static const char *own_names[] = { "setenv", "vid_restart", "snd_restart", "model", "video", "stopvideo" };
#define NOWN 6
static xcommand_t own[2][NOWN];
void Cmd_AddCommand(const char *name, xcommand_t f) {
	int i;
	for (i = 0; i < NOWN && strcmp(name, own_names[i]); i++) ;
	tr("Cmd_AddCommand %s", name);
	if (i < NOWN) own[side][i] = f;
	else th(&f, sizeof(f));
}

/* ---- the renderer ------------------------------------------------------------ */
static void re_shutdown(qboolean destroy) { tr("re.Shutdown %d", destroy); }
static void re_begin(glconfig_t *g) { tr("re.BeginRegistration %d", g == &CLS->glconfig); g->vidWidth = op_width; g->vidHeight = 480; }
static qhandle_t re_shader(const char *n) { tr("re.RegisterShader %s", n); return op_shader + strlen(n); }
refexport_t *GetRefAPI(int version, refimport_t *ri) {
	static refexport_t r;
	refimport_t i = *ri;
	tr("GetRefAPI %d", version);
	if (CLS->rendererStarted && cv_running.integer) mark("the renderer again");
	ri->Printf(PRINT_ALL, "all %s %d %g %g\n", "a picture", -7, 1.5, 2.25);
	ri->Printf(PRINT_WARNING, "warning %g %s %d %d %d %d %d\n", 0.5, "x", 1, 2, 3, 4, 5);
	ri->Printf(PRINT_DEVELOPER, "developer %c\n", 'c');
	ri->Printf(77, "nothing\n");
	if (ri->Error != Com_Error || ri->Printf != CL_RefPrintf) tr("the renderer's Error or Printf is another");
	tr("scaled %d", ri->Milliseconds());
	ri->Malloc(op_width);
	i.Milliseconds = NULL; i.Malloc = NULL; /* each side's own */
	i.FS_ReadHidden = NULL; /* the C has none */
	th(&i, sizeof(i));
	memset(&r, 0, sizeof(r));
	r.Shutdown = re_shutdown; r.BeginRegistration = re_begin; r.RegisterShader = re_shader;
	return op_noref ? NULL : &r;
}

/* ---- the driver -------------------------------------------------------------- */
enum { OP_FRAME, OP_INIT, OP_SHUTDOWN, OP_CD, OP_SHUTDOWNALL, OP_FLUSH, OP_START, OP_SHUTDOWNREF, OP_MS, OP_OWN, OP_N };
static int op_msec, op_own, op_again;

static void run_op(int op) {
	int i;
	ncalls[side] = 0;
	op_recurse = op_again;
	uivm = ui[side];
	cv_running.integer = running[side];
	g_console_field_width = g_consoleField.widthInChars = 0;
	if (op == OP_INIT) for (i = 0; i < 4; i++) *others[i] = NULL;
	if (!setjmp(errjmp)) switch (op) {
	case OP_FRAME: CALL(CL_Frame, op_msec); break;
	case OP_INIT: CALL(CL_Init); break;
	case OP_SHUTDOWN: CALL(CL_Shutdown); break;
	case OP_CD: CALL(CL_CDDialog); break;
	case OP_SHUTDOWNALL: CALL(CL_ShutdownAll); break;
	case OP_FLUSH: CALL(CL_FlushMemory); break;
	case OP_START: CALL(CL_StartHunkUsers); break;
	case OP_SHUTDOWNREF: CALL(CL_ShutdownRef); break;
	case OP_MS: tr("scaled %d", CALL(CL_ScaledMilliseconds)); break;
	case OP_OWN: own[side][op_own](); break;
	}
	th(&g_console_field_width, 4); th(&g_consoleField.widthInChars, 4);
	for (i = 0; i < 4; i++) if (*others[i]) th((*others[i])->name, strlen((*others[i])->name)); else th("-", 1);
	ui[side] = uivm;
	running[side] = cv_running.integer;
}

static int differs(int whole, char *why, int whylen) {
	int i;
	if (trace[0] != trace[1]) { snprintf(why, whylen, "the calls differ"); return 1; }
	for (i = 0; i < NKEPT; i++) {
		cvar_t *a = *kept[i].p[0], *b = *kept[i].p[1];
		if (!a != !b || (a && (a - cv[0] != b - cv[1]))) { snprintf(why, whylen, "cvar %s differs", kept[i].name); return 1; }
	}
	if (ui[0] != ui[1] || cgvm != ref_cgvm || running[0] != running[1] || avi[0] != avi[1]) { snprintf(why, whylen, "the vms, cl_running or the video differ"); return 1; }
	if (memcmp(&re, &ref_re, sizeof(re))) { snprintf(why, whylen, "re differs"); return 1; }
	if (memcmp(&clc.aviVideoFrameRemainder, &ref_clc.aviVideoFrameRemainder, 4) || cls.framecount != ref_cls.framecount || cls.realtime != ref_cls.realtime || cls.state != ref_cls.state) { snprintf(why, whylen, "the frame differs"); return 1; }
	if (whole && (memcmp(&clc, &ref_clc, sizeof(clc)) || memcmp(&cls, &ref_cls, sizeof(cls)) || memcmp(&cl, &ref_cl, sizeof(cl)))) { snprintf(why, whylen, "cl, clc or cls differs"); return 1; }
	return 0;
}

#define OF(a) a[pick(sizeof(a) / sizeof(*(a)))]
int main_run(unsigned seed, int nops, int verb, char *why, int whylen) {
	static const float rates[] = { 25, 25, 30, 1, 0, -5, 0.5f, 1200, 7.3f, 60, 999.5f };
	static const float scales[] = { 1, 1, 1, 0.5f, 0, 2, -1, 1e-9f, 1e30f, 0.00003f, 40.1f };
	static const int times[] = { 0, 1, 123456, 16777217, 600000000, INT_MAX, INT_MIN, -5 };
	static const int lens[] = { 2048, 2048, 2048, -1, 0, 1, 2047, 2049, 100000 };
	static const char *words[] = { "", "one", "CLMAIN_TEST", "CLMAIN_NOT_THERE", "name with spaces", "../x" };
	int o, op, i, n, inited = 0;
	rng = seed; verbose = verb;
	setenv("CLMAIN_TEST", "here it is", 1);
	memset(&cl, 0, sizeof(cl)); memset(&ref_cl, 0, sizeof(cl)); memset(&clc, 0, sizeof(clc)); memset(&ref_clc, 0, sizeof(clc));
	memset(&cls, 0, sizeof(cls)); memset(&ref_cls, 0, sizeof(cls)); memset(&re, 0, sizeof(re)); memset(&ref_re, 0, sizeof(re));
	cgvm = ref_cgvm = NULL; ui[0] = ui[1] = NULL; running[0] = running[1] = avi[0] = avi[1] = 0;
	ncv[0] = ncv[1] = 0; memset(cv, 0, sizeof(cv)); trace[0] = trace[1] = 14695981039346656037ull;
	for (i = 0; i < NKEPT; i++) *kept[i].p[0] = *kept[i].p[1] = NULL;
	ref_main_reset(); zig_main_reset();
	for (o = 0; o < nops; o++) {
		op_errat = 0; op_noref = 0;
		if (!o) op = OP_INIT;
		else if (pick(3)) op = OP_FRAME;
		else op = pick(3) ? OP_OWN : pick(OP_N);
		if (o && !running[0] && !pick(3)) op = OP_INIT;
		if (o) { op_errat = pick(40) ? 0 : 1 + pick(op == OP_INIT ? 110 : 25); op_noref = !pick(30); }
		op_own = pick(NOWN);
		op_msec = pick(8) ? pick(50) : pick(2) ? 0 : (int)rnd() - 8000000;
		op_http = !pick(6); op_httpleft = pick(3); op_rec = pick(5); op_timeout = !pick(12); op_active = pick(3) ? 0 : 1 + pick(4); op_cd = !pick(25);
		op_again = !pick(6); op_width = pick(5) ? 640 + pick(2000) : pick(20); op_ms = pick(3) ? pick(10000000) : OF(times); op_qlen = OF(lens); op_qopen = pick(4) ? 9 : 0; op_shader = pick(1000);
		op_nfiles = !pick(op_own == 4 && op == OP_OWN ? 25 : 1) ? 9998 + pick(4) : pick(6);
		if (op == OP_OWN && op_own == 4 && op_nfiles > 9990 && op_errat) op_errat = 0;
		op_argc = 1 + pick(5); op_argv[0] = own_names[op_own];
		for (i = 1; i < 8; i++) op_argv[i] = OF(words);
		op_args[0] = 0;
		n = pick(10) ? pick(30) : 1000 + pick(2900);
		for (i = 0; i < n; i++) op_args[i] = ' ' + pick(95);
		op_args[n] = 0;

		cv_server.integer = pick(2);
		com_cl_running = op == OP_FRAME || pick(6) ? &cv_running : NULL;
		if (op == OP_INIT) com_cl_running = &cv_running;
		value(&cv_timescale, pick(20) ? OF(scales) : NAN);
		value(&cv_timegraph, pick(4) == 0);
		set("cl_aviFrameRate", pick(30) ? OF(rates) : NAN); set("cl_forceavidemo", !pick(3)); set("cl_autoRecordDemo", !pick(3));
		if (!pick(3)) { i = pick(CA_CINEMATIC + 1); cls.state = ref_cls.state = i; }
		if (!pick(3)) cls.keyCatchers = ref_cls.keyCatchers = pick(16);
		if (!pick(6)) clc.demoplaying = ref_clc.demoplaying = pick(2);
		if (!pick(6)) clc.demorecording = ref_clc.demorecording = pick(2);
		if (!pick(5)) clc.httpDisconnected = ref_clc.httpDisconnected = pick(2);
		if (!pick(4)) avi[0] = avi[1] = pick(4) != 0;
		if (!pick(20)) cls.realtime = ref_cls.realtime = INT_MAX - pick(100);
		if (!pick(50)) cls.framecount = ref_cls.framecount = INT_MAX;
		if (!pick(10)) ui[0] = ui[1] = NULL;
		clc.checksumFeed = ref_clc.checksumFeed = pick(1000);
		cl.spreeCount = ref_cl.spreeCount = pick(9);
		if (!pick(4)) cl.snap.ps.persistant[PERS_SPAWN_COUNT] = ref_cl.snap.ps.persistant[PERS_SPAWN_COUNT] = pick(5);
		if (op == OP_OWN && op_own == 4 && pick(3)) clc.demoplaying = ref_clc.demoplaying = 1;

		if (op == OP_FRAME) main_stats[1]++;
		if (op == OP_INIT) { main_stats[2]++; if (inited) mark("started twice"); inited = 1; }
		{ /* marks for what the calls don't say */
			side = 0;
			if (op == OP_FRAME && running[0]) {
				cvar_t *r = find(0, "cl_aviFrameRate");
				if (!(op_http && (op_httpleft == 1 || (op_httpleft == 2 && clc.httpDisconnected)))) {
					if (!ui[0] && (cls.cddialog || op_cd)) mark("no menus for the cd");
					else if (!ui[0] && cls.state == CA_DISCONNECTED && !(cls.keyCatchers & KEYCATCH_UI) && !cv_server.integer) mark("no menus");
					if (avi[0] && r->integer && op_msec && cls.state == CA_ACTIVE) mark(cv_timescale.value == 0 ? "an endless frame" : cv_timescale.value == 1 && r->value == 1200 ? "a short frame" : cv_timescale.value == 1 && r->value == 1 ? "a long frame" : "");
				}
			} else if (op == OP_FRAME) mark("not running");
			if (op == OP_OWN && op_own == 1 && cls.state == CA_CINEMATIC) mark("a cinematic");
		}
		if (verbose >= 2) fprintf(stderr, "op %d: %d %s\n", o, op, op == OP_OWN ? own_names[op_own] : "");
		for (side = 0; side < 2; side++) run_op(op);
		side = 0;
		main_stats[0]++;
		if (differs(o % 16 == 15 || verbose >= 2 || o == nops - 1, why, whylen)) { char w[300]; Q_strncpyz(w, why, sizeof(w)); snprintf(why, whylen, "op %d: %s", op, w); return o + 1; }
	}
	return 0;
}

const char *main_unmarked(void) {
	static char b[4096];
	int i;
	b[0] = 0;
	for (i = 0; i < NMARKS; i++) if (!mark_hits[i]) {
		if (b[0]) Q_strcat(b, sizeof(b), "\", \"");
		Q_strcat(b, sizeof(b), marks[i]);
	}
	return b[0] ? b : NULL;
}
