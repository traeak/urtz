/* Both commons (src/qcommon/common_test.zig): side 0 is the C (ref_*), side 1
 * the Zig with code/qcommon/com_varargs.c.  Everything they call in the rest
 * of the engine is here, one for both: it notes the call, and answers with
 * random numbers that are the same for both sides as long as they make the
 * same calls.  The engine starts (Com_Init), then each operation is a frame
 * (Com_Frame) with something done in the middle of it, so that errors come
 * back where they do in the game.  Sys_Error and Sys_Quit end the scenario. */
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include <setjmp.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#ifndef _WIN32
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#endif

#define APIS(X) \
	X(void, Com_Init, (char *)) X(void, Com_Frame, (void)) X(void, Com_Shutdown, (void)) X(void, Com_Printf, (const char *, ...)) \
	X(void, Com_DPrintf, (const char *, ...)) X(void, Com_Error, (int, const char *, ...)) X(void, Com_BeginRedirect, (char *, int, void (*)(char *))) \
	X(void, Com_EndRedirect, (void)) X(void, Com_Quit_f, (void)) X(qboolean, Com_SafeMode, (void)) X(void, Com_StartupVariable, (const char *)) \
	X(void, Info_Print, (const char *)) X(int, Com_Filter, (char *, char *, int)) X(int, Com_FilterPath, (char *, char *, int)) \
	X(int, Com_HashKey, (char *, int)) X(int, Com_RealTime, (qtime_t *)) X(float, Q_acos, (float)) X(void, Com_RandomBytes, (byte *, int)) \
	X(int, Com_EventLoop, (void)) X(int, Com_Milliseconds, (void)) X(void, Com_ReadCDKey, (const char *)) X(void, Com_AppendCDKey, (const char *)) \
	X(void *, Z_TagMalloc, (int, int)) X(void *, Z_Malloc, (int)) X(void *, S_Malloc, (int)) X(void, Z_Free, (void *)) X(void, Z_FreeTags, (int)) \
	X(int, Z_AvailableMemory, (void)) X(void, Z_CheckHeap, (void)) X(char *, CopyString, (const char *)) X(void, Com_TouchMemory, (void)) \
	X(void, Hunk_Clear, (void)) X(void, Hunk_ClearToMark, (void)) X(void, Hunk_SetMark, (void)) X(qboolean, Hunk_CheckMark, (void)) \
	X(void, Hunk_ClearTempMemory, (void)) X(void *, Hunk_Alloc, (int, ha_pref)) X(void *, Hunk_AllocateTempMemory, (int)) \
	X(void, Hunk_FreeTempMemory, (void *)) X(int, Hunk_MemoryRemaining, (void)) X(void, Field_Clear, (field_t *)) X(void, Field_AutoComplete, (field_t *))
#define VARS(X) X(qboolean, com_errorEntered) X(qboolean, com_fullyInitialized) X(int, com_frameTime) X(int, com_frameMsec) X(int, time_game) X(int, time_frontend) \
	X(int, time_backend) X(fileHandle_t, com_journalFile) X(fileHandle_t, com_journalDataFile) X(int, cvar_modifiedFlags) \
	X(int, c_traces) X(int, c_brush_traces) X(int, c_patch_traces) X(int, c_pointcontents)
#define RDECL(r, n, a) r ref_##n a;
#define ZDECL(r, n, a) r n a;
#define EVAR(t, n) extern t n, ref_##n;
APIS(RDECL) APIS(ZDECL) VARS(EVAR)
extern char ref_cl_cdkey[34];
int cvar_modifiedFlags, ref_cvar_modifiedFlags, c_traces, c_brush_traces, c_patch_traces, c_pointcontents;
int ref_c_traces, ref_c_brush_traces, ref_c_patch_traces, ref_c_pointcontents;
#define FIELD(r, n, a) r (*n) a;
#define VFIELD(t, n) t *n;
typedef struct { APIS(FIELD) VARS(VFIELD) char *cl_cdkey; } api_t;
#define REFI(r, n, a) ref_##n,
#define ZIGI(r, n, a) n,
#define REFV(t, n) &ref_##n,
#define ZIGV(t, n) &n,
static const api_t apis[2] = { { APIS(REFI) VARS(REFV) ref_cl_cdkey }, { APIS(ZIGI) VARS(ZIGV) cl_cdkey } };

static int side, verbose;
#define A (&apis[side])
enum { H_OPS, H_FRAMES, H_INITDEAD, H_DEAD, H_QUIT, H_RECURSIVE, H_STORM, H_DROP, H_DISCONNECT, H_NEEDCD, H_NEEDCDCL, H_FATAL, H_LONGERROR, H_REDIRECT, H_REDIRFLUSH,
	H_LOGOPEN, H_LOGFAIL, H_LOGFLUSH, H_LOGWRITE, H_SAFE, H_MANYLINES, H_STARTCMD, H_CINEMATIC, H_MISSING, H_LONGKEY, H_LONGVALUE, H_MATCH, H_NOMATCH, H_LONGFILTER,
	H_JWRITE, H_JREAD, H_JFAIL, H_JSHORT, H_JBADLEN, H_PUSHED, H_PUSHOVER, H_KEY, H_CHAR, H_MOUSE, H_JOY, H_CONSOLE, H_CONSOLENULL, H_PACKETSV, H_PACKETCL, H_ANSWERSV, H_ANSWERCL, H_OVERSIZE, H_NOADR,
	H_BADEVENT, H_LOOPCL, H_LOOPSV, H_SPEEDS, H_SPEEDS3, H_TRACE, H_KEYREAD, H_KEYBAD, H_KEYWRITTEN, H_KEYFAIL, H_LONGGAME, H_CONFIG, H_CONFIGFAIL, H_WRITECONFIG, H_WCUSAGE,
	H_ALTIVEC, H_HITCH, H_DEDTOCL, H_CLTODED, H_VIEWLOG, H_ZALLOC, H_ZFREE, H_ZBAD, H_ZFULL, H_ZTRASH, H_ZTWICE, H_ZNOID, H_ZNULL, H_ZTAGS, H_ZTAG0, H_STATIC, H_COPY, H_HUNK,
	H_HUNKFULL, H_HUNKBAD, H_TEMP, H_TEMPFULL, H_TEMPORDER, H_TEMPMAGIC, H_SWAPPED, H_MARK, H_HCLEAR, H_MEMINFO, H_MEMBLOCKS, H_HUNKMIN, H_HUNKHUGE, H_WEAK, H_ONE, H_SOME, H_NONE,
	H_FULLLINE, H_KEYNAME, H_FILES, H_CVARS, H_EMPTYLINE, H_ERRORCMD, H_FREEZE, H_FREEZENAN, H_MSECWILD, H_TOUCH, H_ZHEAP, H_HUNKEXACT, H_TEMPEXACT, H_END, H_WAIT, H_TIMING, NH };
int cq_stats[160];
static const char *snames[NH] = { "operations", "frames to their end", "start ended by Sys_Error", "Sys_Error", "quit", "recursive error", "errors one after the other", "drop", "disconnect",
	"need CD", "need CD with a client", "fatal error", "error past 4095", "redirected print", "redirect flushed", "log opened", "log not opened", "log flushed", "log written",
	"safe", "more than 32 lines", "startup command", "startup cinematic", "info string without a value", "info key past 511", "info value past 511", "filter matches",
	"filter doesn't match", "filter too long", "journal written", "journal read", "journal not opened", "journal short", "journal length bad", "event pushed", "pushed events overflow",
	"key", "char", "mouse", "joystick", "console line", "console without text", "packet for the server", "packet for the client", "answer for the server", "answer for the client", "packet too long", "packet without an address",
	"bad event", "loopback for the client", "loopback for the server", "com_speeds", "com_speeds 3", "com_showtrace", "CD key read", "CD key not valid", "CD key written",
	"CD key not written", "fs_game too long", "config written", "config not written", "writeconfig", "writeconfig usage", "altivec", "hitch", "dedicated to client", "client to dedicated",
	"viewlog changed", "zone block", "zone free", "zone bad size", "zone full", "zone block written past", "zone freed twice", "zone freed without id", "zone freed null", "zone tags freed",
	"zone tag 0", "static string freed", "string copied", "hunk block", "hunk full", "hunk bad size", "temp block", "temp full", "temp freed out of order", "temp bad magic",
	"hunk sides changed", "hunk marked", "hunk cleared", "meminfo", "meminfo with blocks", "hunk below the least", "hunk past the most", "weak random bytes", "one match", "more matches",
	"no match", "line full", "key completed", "file completed", "cvar completed", "empty line", "error command", "freeze", "freeze nan", "msec past an int", "memory touched", "zone heap damaged", "hunk filled to the end", "temp to the end", "alive at the end, nothing lost", "wait for the next frame", "times a demo" };
#ifdef DEDICATED
static const int ded_build = 1;
#else
static const int ded_build = 0;
#endif
/* what only one of the two binaries does */
const char *cq_stat_name(int i) {
	if (i >= NH) return 0;
	if (ded_build && (i == H_KEYWRITTEN || i == H_KEYFAIL || i == H_KEYNAME)) return 0;
	return snames[i];
}
#define HIT(i) do { if (!side) cq_stats[i]++; } while (0)

/* ---- random numbers, the trace ------------------------------------------- */
static unsigned long long rs, hash[2];
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return (int)(rnd() % (unsigned)n); }
static jmp_buf jb;
static int dead[2], armed;
static char endtext[2][5000], bad[256];
static void th(const void *p, size_t n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
static void note(const char *what) { th(what, strlen(what) + 1); if (verbose > 2) fprintf(stderr, "  %d %016llx %.300s%s", side, hash[side], what, strchr(what, '\n') ? "" : "\n"); }
static void notef(const char *fmt, ...) { static char b[40000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); note(b); }
static void bads(const char *s) { if (!bad[0]) snprintf(bad, sizeof(bad), "%s: %s", side ? "Zig" : "C", s); }

/* q_shared.c's, which both sides use */
void QDECL sh_Com_Error(int code, const char *fmt, ...) { static char b[8192]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); A->Com_Error(code, "%s", b); }
void QDECL sh_Com_Printf(const char *fmt, ...) { static char b[8192]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); A->Com_Printf("%s", b); }

/* an error out of any call the engine makes, now and then */
static int throws = 400;
static void maybe(void) {
	static const int codes[] = { ERR_DROP, ERR_DROP, ERR_DROP, ERR_DISCONNECT, ERR_SERVERDISCONNECT, ERR_NEED_CD, ERR_DROP, ERR_FATAL };
	if (!armed || rn(throws)) return;
	if (rn(10) == 0) { static char l[6000]; HIT(H_LONGERROR); memset(l, 'e', sizeof(l) - 1); A->Com_Error(ERR_DROP, "long %s", l); }
	A->Com_Error(rn(8) ? codes[rn(7)] : codes[rn(8)], "thrown %d", rn(100));
}

/* ---- the system ----------------------------------------------------------- */
static int clock_[2];
int Sys_Milliseconds(void) { return clock_[side]++; }
static void seen(const char *s) {
	static const struct { const char *s; int i; } t[] = { { "\nERROR: ", H_DROP }, { "Server didn't have CD", H_NEEDCD }, { "logfile opened", H_LOGOPEN }, { "failed!", H_LOGFAIL },
		{ "MISSING VALUE", H_MISSING }, { "Couldn't open journal", H_JFAIL }, { "Com_PushEvent overflow", H_PUSHOVER }, { "oversize packet", H_OVERSIZE }, { "SV_PacketEvent time", H_SPEEDS3 },
		{ "frame:", H_SPEEDS }, { " traces  (", H_TRACE }, { "Couldn't write CD key", H_KEYFAIL }, { "Couldn't write ", H_CONFIGFAIL }, { "Usage: writeconfig", H_WCUSAGE },
		{ "Hitch warning", H_HITCH }, { "not the final block", H_TEMPORDER }, { "bytes total hunk", H_MEMINFO }, { "block:", H_MEMBLOCKS }, { "Minimum com_hunkMegs", H_HUNKMIN },
		{ "weak randomization", H_WEAK }, { "Com_TouchMemory", H_TOUCH }, { "freeze <", H_FREEZE } };
	int i; for (i = 0; i < (int)(sizeof(t) / sizeof(t[0])); i++) if (strstr(s, t[i].s)) HIT(t[i].i);
}
/* what differs from side to side and from run to run */
static void text(const char *how, const char *s) {
	seen(s);
	if (!strncmp(s, "block:", 6)) { s = strstr(s, "size:"); how = "a block"; }
	else if (!strncmp(s, "logfile opened on", 17)) s = "logfile opened";
	notef("%s %s", how, s);
}
void Sys_Print(const char *msg) { text("print", msg); }
void CL_ConsolePrint(char *txt) { text("console", txt); }
static void ends(const char *s) { Q_strncpyz(endtext[side], s, sizeof(endtext[0])); dead[side] = 1; armed = 0; longjmp(jb, 1); }
void QDECL Sys_Error(const char *fmt, ...) {
	static char b[5000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	HIT(H_DEAD); if (strstr(b, "recursive error")) HIT(H_RECURSIVE); else HIT(H_FATAL);
	if (strstr(b, "wrote past end")) HIT(H_ZTRASH); if (strstr(b, "freed a freed")) HIT(H_ZTWICE); if (strstr(b, "without ZONEID")) HIT(H_ZNOID); if (strstr(b, "0 tag")) HIT(H_ZTAG0);
	if (strstr(b, "failed on allocation")) HIT(H_ZFULL); if (strstr(b, "bad magic")) HIT(H_TEMPMAGIC); if (strstr(b, "bad event type")) HIT(H_BADEVENT);
	if (strstr(b, "reading from journal")) HIT(H_JSHORT);
	notef("Sys_Error %s", b); ends(b);
}
void Sys_Quit(void) { HIT(H_QUIT); note("Sys_Quit"); ends("quit"); }
void Sys_Init(void) { note("Sys_Init"); maybe(); }
void Sys_ShowConsole(int level, qboolean q) { notef("showconsole %d %d", level, q); HIT(H_VIEWLOG); }
qboolean Sys_DetectAltivec(void) { HIT(H_ALTIVEC); note("altivec?"); return qfalse; }
static int weak;
qboolean Sys_RandomBytes(byte *s, int len) { int i; notef("random %d", len); if (weak) return qfalse; for (i = 0; i < len; i++) s[i] = rnd(); return qtrue; }

/* ---- cvars and commands ---------------------------------------------------- */
#define NCV 96
static struct { cvar_t c; char name[64], str[9100]; } cv[2][NCV];
static int ncv[2];
static int findcv(const char *n) { int i; for (i = 0; i < ncv[side]; i++) if (!Q_stricmp(cv[side][i].name, n)) return i; return -1; }
static void setcv(int i, const char *v) {
	cvar_t *c = &cv[side][i].c; Q_strncpyz(cv[side][i].str, v, sizeof(cv[0][0].str)); c->string = cv[side][i].str; c->value = atof(v); c->integer = atoi(v); c->modified = qtrue; }
cvar_t *Cvar_Get(const char *n, const char *v, int flags) {
	int i = findcv(n); notef("cvar %s=%s %d", n, v, flags);
	if (i < 0) { if (ncv[side] == NCV) { bads("too many cvars"); return &cv[side][0].c; } i = ncv[side]++; memset(&cv[side][i], 0, sizeof(cv[0][0])); Q_strncpyz(cv[side][i].name, n, 64); cv[side][i].c.name = cv[side][i].name; setcv(i, v); }
	cv[side][i].c.flags |= flags; return &cv[side][i].c;
}
void Cvar_Set(const char *n, const char *v) { int i; notef("cvar_set %s=%s", n, v); Cvar_Get(n, v, 0); if ((i = findcv(n)) >= 0) setcv(i, v); }
void Cvar_SetValue(const char *n, float v) { char b[32]; snprintf(b, sizeof(b), "%g", v); Cvar_Set(n, b); }
void Cvar_Init(void) { note("Cvar_Init"); }
char *Cvar_VariableString(const char *n) { int i = findcv(n); return i < 0 ? "" : cv[side][i].str; }
void Cvar_WriteVariables(fileHandle_t f) { notef("cvars to %d", f); maybe(); }
static char args[2][40][1100]; static int nargs[2];
static void tokens(const char *s, int quotes) {
	int n = 0; nargs[side] = 0;
	while (nargs[side] < 40) {
		while (*s && *s <= ' ') s++;
		if (!*s) return;
		n = 0;
		if (quotes && *s == '"') { s++; while (*s && *s != '"') { if (n < 1099) args[side][nargs[side]][n++] = *s; s++; } if (*s) s++; }
		else while (*s > ' ' && !(quotes && *s == '"')) { if (n < 1099) args[side][nargs[side]][n++] = *s; s++; }
		args[side][nargs[side]++][n] = 0;
	}
}
void Cmd_TokenizeString(const char *s) { tokens(s, 1); }
void Cmd_TokenizeStringIgnoreQuotes(const char *s) { tokens(s, 0); }
int Cmd_Argc(void) { return nargs[side]; }
char *Cmd_Argv(int i) { return (unsigned)i >= (unsigned)nargs[side] ? "" : args[side][i]; }
static struct { char name[32]; xcommand_t f; } cmds[2][16]; static int ncmds[2];
void Cmd_AddCommand(const char *n, xcommand_t f) { int i; notef("command %s", n); for (i = 0; i < ncmds[side]; i++) if (!strcmp(cmds[side][i].name, n)) { cmds[side][i].f = f; return; }
	Q_strncpyz(cmds[side][ncmds[side]].name, n, 32); cmds[side][ncmds[side]++].f = f; }
static void runcmd(const char *line) { int i; tokens(line, 1); for (i = 0; i < ncmds[side]; i++) if (!strcmp(cmds[side][i].name, Cmd_Argv(0))) { notef("run %s", line); cmds[side][i].f(); return; } }
void Cmd_Init(void) { note("Cmd_Init"); }
void Cbuf_Init(void) { note("Cbuf_Init"); }
void Cbuf_AddText(const char *s) { notef("cbuf %s", s); if (strstr(s, "idlogo")) HIT(H_CINEMATIC); if (!strncmp(s, "map", 3)) HIT(H_STARTCMD); }
static void spot(int where);
void Cbuf_Execute(void) { note("execute"); maybe(); spot(1); }
void MSG_ReportChangeVectors_f(void) { note("vectors"); }

/* what can be completed */
static const char *names[] = { "map", "map_restart", "mapname", "Map_rotate", "set", "seta", "sets", "setu", "say", "say_team", "bind", "bindlist", "demo", "rcon", "rconpassword", "toggle", "vstr", "exec",
	"writeconfig", "condump", "devmap", "spmap", "spdevmap", "quit", "g_gametype", "g_gear", "g_gravity", "cg_fov", "cg_drawfps", "\xe9t\xe9", "x", 0 };
static const char *files[] = { "ut4_abbey", "ut4_abbeyctf", "UT4_casa", "autoexec.cfg", "autoexec2.cfg", "dump.txt", "a_very_long_name_for_a_file_that_goes_on_and_on_until_the_line_has_no_more_room_for_it_and_then_some_more_"
	"a_very_long_name_for_a_file_that_goes_on_and_on_until_the_line_has_no_more_room_for_it_and_then_some_more_x", 0 };
static const char *keys[] = { "MOUSE1", "MOUSE2", "MWHEELUP", "TAB", "F1", "F10", "SPACE", 0 };
static int nmatch;
static void all(const char **l, void (*cb)(const char *)) { for (; *l; l++) { nmatch++; cb(*l); } }
void Cmd_CommandCompletion(void (*cb)(const char *)) { note("complete commands"); all(names, cb); }
void Cvar_CommandCompletion(void (*cb)(const char *)) { HIT(H_CVARS); note("complete cvars"); all(names + 18, cb); }
void Key_KeynameCompletion(void (*cb)(const char *)) { HIT(H_KEYNAME); note("complete keys"); all(keys, cb); }
void FS_FilenameCompletion(const char *dir, const char *ext, qboolean strip, void (*cb)(const char *)) { HIT(H_FILES); notef("complete files %s %s %d", dir, ext, strip); all(files, cb); }

/* ---- files ------------------------------------------------------------------ */
static int fsinit[2], loadstack, keyvalid[2];
qboolean FS_Initialized(void) { return fsinit[side]; }
static fileHandle_t opened(const char *how, const char *name) { int h = rn(6) ? 1 + rn(40) : 0; notef("%s %s: %d", how, name, h); maybe(); return h; }
fileHandle_t FS_FOpenFileWrite(const char *n) { int h = opened("write", n); if (h && strstr(n, "config.cfg")) HIT(H_CONFIG); return h; }
fileHandle_t FS_SV_FOpenFileWrite(const char *n) {
#ifndef _WIN32
	mode_t m = umask(0); umask(m); notef("umask %o", (int)m);	/* the key is for nobody else to read */
#endif
	int h = opened("sv write", n); if (h) HIT(H_KEYWRITTEN); return h; }
int FS_FOpenFileRead(const char *n, fileHandle_t *f, qboolean u) { *f = opened("read", n); return *f ? 100 : -1; }
int FS_SV_FOpenFileRead(const char *n, fileHandle_t *f) { *f = opened("sv read", n); if (strlen(n) > 4090) HIT(H_LONGGAME); return *f ? 100 : -1; }
void FS_FCloseFile(fileHandle_t f) { notef("close %d", f); }
void FS_ForceFlush(fileHandle_t f) { HIT(H_LOGFLUSH); notef("flush %d", f); }
int FS_LoadStack(void) { return loadstack; }
void FS_InitFilesystem(void) { void *p; note("FS_Init"); fsinit[side] = 1; p = A->Hunk_AllocateTempMemory(1000); memset(p, 1, 1000); A->Hunk_FreeTempMemory(p); maybe(); }
void FS_Shutdown(qboolean c) { notef("FS_Shutdown %d", c); fsinit[side] = 0; }
void FS_PureServerSetLoadedPaks(const char *a, const char *b) { notef("pure '%s' '%s'", a, b); }
void QDECL FS_Printf(fileHandle_t f, const char *fmt, ...) { static char b[8192]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); notef("file %d: %s", f, b); }
#define FIELDS(X) X(evTime) X(evType) X(evValue) X(evValue2) X(evPtrLength)
int FS_Write(const void *p, int len, fileHandle_t f) {
	if (len > 6 && !strncmp(p, "block:", 6)) notef("fwrite a block %d", f); else notef("fwrite %d %d", len, f);	/* (its address can be shorter) */
	if (len == sizeof(sysEvent_t) && f == *A->com_journalFile) { const sysEvent_t *e = p;	/* (not the pointer, nor what is between) */
		HIT(H_JWRITE);
#define F(n) th(&e->n, sizeof(e->n));
		FIELDS(F)
	} else if (!strncmp(p, "logfile opened on", 17)) { HIT(H_LOGWRITE); } else if (!(len > 6 && !strncmp(p, "block:", 6))) { th(p, len); HIT(H_LOGWRITE); }
	return rn(8000) ? len : len - 1;
}
static int anylen(void) { static const int l[] = { -1, 0x10000, 0x10001, 0x7fffffff, -2147483647 }; HIT(H_JBADLEN); return l[rn(5)]; }
static int reading[2];	/* bytes of an event's data still to come */
int FS_Read(void *p, int len, fileHandle_t f) {
	int i; byte *b = p; notef("fread %d %d", len, f);
	if (f == *A->com_journalFile && len == sizeof(sysEvent_t) && !reading[side]) {
		sysEvent_t e; memset(&e, 0, sizeof(e)); HIT(H_JREAD);
		e.evTime = clock_[side] += rn(30); e.evType = rn(3) ? SE_NONE : rn(5000) ? 1 + rn(6) : 7 + rn(3); e.evValue = rnd(); e.evValue2 = rn(2);
		if (e.evType == SE_CONSOLE || e.evType == SE_PACKET) e.evPtrLength = rn(30) ? rn(60) : rn(12) ? 0 : anylen();
		e.evPtr = (void *)(intptr_t)rnd();	/* was one */
		reading[side] = e.evPtrLength; *(sysEvent_t *)p = e;
		return rn(1500) ? len : len / 2;
	}
	reading[side] = 0;
	for (i = 0; i < len; i++) b[i] = 'a' + rn(26);
	if (f == *A->com_journalFile && len > 4) memset(b, 0, 4);
	return len;
}

/* ---- the client and the server ----------------------------------------------- */
static void *anchor[2][3];
void CL_InitKeyCommands(void) { note("CL_InitKeyCommands"); }
void CL_Init(void) { note("CL_Init"); HIT(H_DEDTOCL); maybe(); }
void CL_Shutdown(void) { note("CL_Shutdown"); maybe(); }
void CL_Disconnect(qboolean m) { notef("CL_Disconnect %d", m); HIT(H_DISCONNECT); maybe(); }
void CL_FlushMemory(void) { note("CL_FlushMemory"); }
void CL_CDDialog(void) { HIT(H_NEEDCDCL); note("CL_CDDialog"); }
void CL_StartHunkUsers(void) { note("CL_StartHunkUsers"); maybe(); }
void CL_Frame(int msec) { notef("CL_Frame %d", msec); *A->time_frontend = rn(9); *A->time_backend = rn(9); maybe(); spot(2); }
qboolean CL_IsDownloading(void) { return rn(8) == 0; }
qboolean CL_TimingDemo(void) {
	if (atoi(Cvar_VariableString("dedicated"))) bads("a dedicated server times a demo");
	if (rn(8)) return qfalse;
	HIT(H_TIMING); note("times a demo");
	return qtrue;
}
/* (not in the C: src/client/fpslog.zig) */
void CL_FrameDue(void) { }
/* (the clock goes on in Sys_GetEvent) */
void Sys_Wait(int msec) {
	notef("wait %d", msec); HIT(H_WAIT);
	if (msec != 1) bads("waits for longer than until the next look at the packets");
	if (atoi(Cvar_VariableString("com_yieldCPU")) == 0) bads("waits with com_yieldCPU 0");
	if (atoi(Cvar_VariableString("dedicated"))) bads("a dedicated server waits here");
	if (atoi(Cvar_VariableString("timedemo"))) bads("a timedemo waits");
	if (atoi(Cvar_VariableString("com_maxfps")) <= 0) bads("waits with no com_maxfps");
}
void CL_KeyEvent(int k, qboolean d, unsigned t) { HIT(H_KEY); notef("key %d %d %u", k, d, t); maybe(); }
void CL_CharEvent(int k) { HIT(H_CHAR); notef("char %d", k); maybe(); }
void CL_MouseEvent(int x, int y, int t) { HIT(H_MOUSE); notef("mouse %d %d %d", x, y, t); maybe(); }
void CL_JoystickEvent(int a, int v, int t) { HIT(H_JOY); notef("joy %d %d %d", a, v, t); maybe(); }
static void packet(const char *to, netadr_t *a, msg_t *m) {
	notef("packet %s %d %d.%d.%d.%d:%d size %d of %d", to, a->type, a->ip[0], a->ip[1], a->ip[2], a->ip[3], a->port, m->cursize, m->maxsize);
	if (m->cursize >= 0 && m->cursize <= m->maxsize) th(m->data, m->cursize); else bads("a packet longer than its buffer");
	/* the room Netchan_Process takes */
	if (m->maxsize != MAX_MSGLEN + 4) bads("the buffer has another size"); else memset(m->data, 0x77, m->maxsize);
	maybe();
}
static qboolean answer(msg_t *m) { return m->cursize > 20 && !memcmp(m->data, "\xff\xff\xff\xff", 4) && (!memcmp(m->data + 4, "getserversResponse", 18) || !memcmp(m->data + 4, "infoResponse", 12) || !memcmp(m->data + 4, "statusResponse", 14)); }
void CL_PacketEvent(netadr_t from, msg_t *m) { if (answer(m)) HIT(H_ANSWERCL); HIT(H_PACKETCL); packet("client", &from, m); }
void SV_PacketEvent(netadr_t from, msg_t *m) { if (answer(m)) HIT(H_ANSWERSV); HIT(H_PACKETSV); packet("server", &from, m); }
qboolean CL_CDKeyValidate(const char *k, const char *c) { notef("valid? %s %d", k, c != 0); HIT(keyvalid[side] ? H_KEYREAD : H_KEYBAD); return keyvalid[side]; }
qboolean UI_usesUniqueCDKey(void) { return rn(2); }
void Key_WriteBindings(fileHandle_t f) { notef("bindings to %d", f); maybe(); }
void CL_ShutdownCGame(void) { note("CL_ShutdownCGame"); }
void CL_ShutdownUI(void) { note("CL_ShutdownUI"); }
void CIN_CloseAllVideos(void) { note("CIN_CloseAllVideos"); }
void SV_ShutdownGameProgs(void) { note("SV_ShutdownGameProgs"); }
void SV_Init(void) { note("SV_Init"); maybe(); }
void SV_Shutdown(char *m) { notef("SV_Shutdown %s", m); maybe(); }
void SV_Frame(int msec) { notef("SV_Frame %d", msec); *A->time_game = rn(9); maybe(); spot(0); }
void VM_Init(void) { note("VM_Init"); }
void VM_Clear(void) { note("VM_Clear"); }
void Netchan_Init(int p) { notef("Netchan_Init %d", p); }
void NET_FlushPacketQueue(void) { }
void MSG_Init(msg_t *m, byte *d, int n) { memset(m, 0, sizeof(*m)); m->data = d; m->maxsize = n; }
static void anadr(netadr_t *a) { int i; memset(a, 0, sizeof(*a)); a->type = NA_IP; for (i = 0; i < 4; i++) a->ip[i] = rnd(); a->port = rnd(); }
qboolean NET_GetLoopPacket(netsrc_t s, netadr_t *from, msg_t *m) {
	int i; if (rn(8)) return qfalse;
	HIT(s == NS_CLIENT ? H_LOOPCL : H_LOOPSV);
	memset(from, 0, sizeof(*from)); from->type = NA_LOOPBACK; m->cursize = rn(100); for (i = 0; i < m->cursize; i++) m->data[i] = rnd(); return qtrue;
}

/* ---- events -------------------------------------------------------------------- */
static int flood;
sysEvent_t Sys_GetEvent(void) {
	sysEvent_t e; int i;
	memset(&e, 0, sizeof(e)); clock_[side] += rn(12); e.evTime = clock_[side];
	if (flood ? --flood == 0 : rn(3)) return e;
	e.evType = rn(30000) ? 1 + rn(6) : 7 + rn(5); e.evValue = (int)rnd() >> rn(32); e.evValue2 = rn(2);
	if (e.evType == SE_CONSOLE && rn(10)) { e.evPtrLength = 1 + rn(40); e.evPtr = A->Z_Malloc(e.evPtrLength); for (i = 0; i < e.evPtrLength - 1; i++) ((char *)e.evPtr)[i] = 'a' + rn(26); HIT(H_CONSOLE); }
	else if (e.evType == SE_CONSOLE) HIT(H_CONSOLENULL);
	if (e.evType == SE_PACKET && rn(20)) {
		int n = rn(6) ? rn(1400) : rn(3) ? MAX_MSGLEN - 4 + rn(12) : -rn(8); e.evPtrLength = (int)sizeof(netadr_t) + n; e.evPtr = A->Z_Malloc(e.evPtrLength);
		if (n < 0) HIT(H_NOADR);
		else { anadr(e.evPtr); for (i = 0; i < n; i++) ((byte *)e.evPtr)[sizeof(netadr_t) + i] = rnd();
			if (n > 0 && !rn(3)) { /* one without a connection: answers, questions, words that only start like them, and cut short */
				static const char *w[] = { "getserversResponse\\", "infoResponse\n", "statusResponse\n", "getinfo x", "getstatus", "getserversRespons", "infoRespons\n", "connect", "print\n" };
				char t[40]; int k; snprintf(t, sizeof(t), "\xff\xff\xff\xff%s", w[rn(9)]); if (!rn(8)) t[rn(4)] = 0x7f; k = strlen(t); memcpy((byte *)e.evPtr + sizeof(netadr_t), t, k < n ? k : n);
			}
		}
	}
	return e;
}

/* ---- memory: what is had, filled, and looked at again ---------------------------- */
#define NL 200
static struct { byte *p; int n, tag; } live[2][NL];
static struct { byte *p; int n; } temps[2][32]; static int ntemps[2], nhunk[2];
static void where(const char *what, int a, const void *p) { notef("%s at %lld", what, p ? (long long)((const byte *)p - (const byte *)anchor[side][a]) : -1ll); if (!p) bads("no memory"); }
static void fill(byte *p, int n, int k) { int i; for (i = 0; i < n; i++) p[i] = k + i; }
static void check(const byte *p, int n, int k, const char *what) { int i; for (i = 0; i < n; i++) if (p[i] != (byte)(k + i)) { if (verbose) fprintf(stderr, "%s at %lld: byte %d of %d is %02x %02x %02x %02x\n", what, (long long)(p - (const byte *)anchor[side][0]), i, n, p[i], p[i + 1], p[i + 2], p[i + 3]); bads(what); return; } }
/* what ends the game */
static void op_zonebad(void) {
	static double b[2][16]; int i = rn(NL), j, k = rn(10);
	for (j = 0; j < NL && !live[side][i].p; j++) i = (i + 1) % NL;
	if (!live[side][i].p && (k == 2 || k == 3)) k = 0;
	switch (k) {
	case 0: A->Z_TagMalloc(10, 0); break;
	case 1: A->Z_TagMalloc(0x7fffffff - 256, TAG_GENERAL); break;
	case 2: {	/* the mark is at the block's end, which can be some way past what was asked for */
		struct { int size, tag; void *next, *prev; int id; } h; byte *p = live[side][i].p; memcpy(&h, p - sizeof(h), sizeof(h));
		p[h.size - (int)sizeof(h) - 4 + rn(4)] ^= 0x11; A->Z_Free(p); bads("a block written past was freed"); break; }
	case 3: A->Z_Free(live[side][i].p); A->Z_Free(live[side][i].p); break;
	case 4: case 9: A->Z_Free(&b[side][8]); break;
	case 5: case 6: case 7: {	/* a block's size, what it was before, or two free ones in a row */
		struct head { int size, tag; struct head *next, *prev; int id; } *h;
		if (!live[side][i].p || live[side][i].tag == TAG_SMALL) { A->Z_TagMalloc(10, 0); break; }
		h = (struct head *)(live[side][i].p - sizeof(*h)); HIT(H_ZHEAP);
		if (k == 5) h->size += 8; else if (k == 6) h->next->prev = h->prev; else h->tag = h->next->tag = 0;
		A->Z_CheckHeap(); note("the heap is thought good"); A->Z_TagMalloc(10, 0); break; }
	default: for (j = 0; j < 40; j++) A->Z_TagMalloc(30000, TAG_SMALL);
	}
}
static void op_zone(void) {
	int i = rn(NL), k = rn(100), n;
	if (k < 2) { static const int l[] = { -1, -33, -36, -40, -2147483647 - 1, 0x7fffffff, 0x7fffffff - 40, 0x7fffffff - 255 }; HIT(H_ZBAD); note("bad size"); A->Z_TagMalloc(l[rn(8)], rn(2) ? TAG_GENERAL : TAG_SMALL); return; }
	if (k < 3 && rn(20) == 0) { op_zonebad(); return; }
	if (k < 4) { HIT(H_ZNULL); A->Z_Free(NULL); return; }
	if (k < 8) { int t = TAG_BOTLIB + rn(3), j; /* (TAG_GENERAL has the events that wait, which are freed later) */ HIT(H_ZTAGS); A->Z_FreeTags(t); for (j = 0; j < NL; j++) if (live[side][j].tag == t) live[side][j].p = NULL; notef("left %d", A->Z_AvailableMemory()); return; }
	if (k < 12) { A->Z_CheckHeap(); return; }
	if (k < 14) { A->Com_TouchMemory(); return; }
	if (live[side][i].p) { HIT(H_ZFREE); check(live[side][i].p, live[side][i].n, i, "a zone block was written over"); A->Z_Free(live[side][i].p); live[side][i].p = NULL; notef("free, left %d", A->Z_AvailableMemory()); return; }
	k = rn(4); live[side][i].tag = k == 3 ? TAG_SMALL : k == 2 ? TAG_BOTLIB + rn(2) : TAG_GENERAL; HIT(H_ZALLOC);
	n = live[side][i].n = k == 3 ? rn(200) : rn(8) ? rn(500) : rn(100000);
	if (k == 0) { int j; live[side][i].p = A->Z_Malloc(n); for (j = 0; j < n; j++) if (live[side][i].p[j]) { bads("Z_Malloc's memory isn't cleared"); break; } }
	else live[side][i].p = k == 3 ? A->S_Malloc(n) : A->Z_TagMalloc(n, live[side][i].tag);
	where("zone", k == 3, live[side][i].p); fill(live[side][i].p, n, i); notef("left %d", A->Z_AvailableMemory());
}
static void op_copy(void) {
	char b[64]; char *s; int n = rn(4) ? rn(4) : rn(60), i; for (i = 0; i < n; i++) b[i] = rn(2) ? '0' + rn(12) : ' ' + rn(200); b[n] = 0;
	HIT(H_COPY); s = A->CopyString(b); note(s); if (s == b) bads("not a copy");
	if (n == 0 || (n == 1 && b[0] >= '0' && b[0] <= '9')) { HIT(H_STATIC); if (A->CopyString(b) != s) bads("another static string"); } else where("string", 1, s);
	A->Z_Free(s); if (!n && s[0]) bads("the empty string isn't");
}
static void op_hunk(void) {
	int k = rn(40), n = rn(6) ? rn(3000) : rn(60000), i; byte *p;
	if (k < 14) {
		static const int l[] = { -1, -32, -2147483647 - 1, 0x7fffffff, 0x7fffffff - 31, 0x7fffffff - 256 };
		if (k == 0) { n = l[rn(6)]; HIT(H_HUNKBAD); } else if (k == 1 && rn(3) == 0) { n = A->Hunk_MemoryRemaining() + 1 + rn(100); HIT(H_HUNKFULL); }
		else if (k == 2 && !ntemps[side] && A->Hunk_MemoryRemaining() < 110000000 && rn(3) == 0) { n = A->Hunk_MemoryRemaining(); HIT(H_HUNKEXACT); }
		p = A->Hunk_Alloc(n, rn(3)); HIT(H_HUNK); where("hunk", 2, p); for (i = 0; i < n; i++) if (p[i]) { bads("Hunk_Alloc's memory isn't cleared"); break; }
		memset(p, 0x99, n); nhunk[side]++; if ((intptr_t)p & 31) bads("not on a cache line");
		if (p < (byte *)anchor[side][2]) HIT(H_SWAPPED); else if (p - (byte *)anchor[side][2] > 40000000) HIT(H_SWAPPED);
	} else if (k < 24 && ntemps[side] < 32) {
		if (k == 14) { static const int l2[] = { -1, -8, 0x7fffffff, 0x7fffffff - 4, 0x7fffffff - 256 }; n = l2[rn(5)]; } else if (k == 15 && rn(3) == 0) { n = A->Hunk_MemoryRemaining() - 7; HIT(H_TEMPFULL); }
		else if (k == 16 && A->Hunk_MemoryRemaining() < 110000000 && rn(3) == 0) { n = A->Hunk_MemoryRemaining() - 8; HIT(H_TEMPEXACT); }
		p = A->Hunk_AllocateTempMemory(n); HIT(H_TEMP); where("temp", 2, p); fill(p, n, n); i = ntemps[side]++; temps[side][i].p = p; temps[side][i].n = n;
	} else if (k < 34 && ntemps[side]) {
		i = rn(8) ? ntemps[side] - 1 : rn(ntemps[side]); p = temps[side][i].p; check(p, temps[side][i].n, temps[side][i].n, "a temp block was written over");
		temps[side][i] = temps[side][--ntemps[side]]; A->Hunk_FreeTempMemory(p);
		if (rn(300) == 0) A->Hunk_FreeTempMemory(p);
	} else if (k == 34) { A->Hunk_ClearTempMemory(); ntemps[side] = 0; }
	else if (k == 35) { A->Hunk_SetMark(); HIT(H_MARK); }
	else if (k == 36) { A->Hunk_ClearToMark(); ntemps[side] = 0; }
	else if (k == 37 && rn(3) == 0) { A->Hunk_Clear(); ntemps[side] = 0; HIT(H_HCLEAR); }
	else if (k > 37) runcmd(rn(8) ? "meminfo" : "meminfo all");
	notef("hunk left %d marked %d", A->Hunk_MemoryRemaining(), A->Hunk_CheckMark());
}

/* ---- text ------------------------------------------------------------------------- */
/* a copy with nothing behind it, for valgrind to see a read past it */
static char *exact(const char *s) { char *p = malloc(strlen(s) + 1); strcpy(p, s); return p; }
static void op_filter(void) {
	static const char fc[] = "aabAB**??[[]]--z_\\:/\xe9\xff", nc[] = "aabABz_-[]\\:/\xe9\xff"; char f[2000], n[2000], *pf, *pn; int i, l = rn(12), m = rn(10), r, cs = rn(2);
	for (i = 0; i < l; i++) f[i] = fc[rn(sizeof(fc) - 1)]; f[l] = 0; for (i = 0; i < m; i++) n[i] = nc[rn(sizeof(nc) - 1)]; n[m] = 0;
	if (rn(3) == 0) { strcpy(f, n); if (m) f[rn(m)] = "?*"[rn(2)]; }
	if (rn(60) == 0) { HIT(H_LONGFILTER); f[0] = '*'; l = 1020 + rn(10); memset(f + 1, 'a', l); f[1 + l] = 0; }
	if (rn(20) == 0) { m = rn(2) ? 150 : 1020 + rn(10); memset(n, 'a', m); n[m] = 0; if (m > 1000) { l = rn(3) ? m : 1020 + rn(10); HIT(H_LONGFILTER); f[0] = '*'; memset(f + 1, 'a', l); f[1 + l] = 0; } }
	else if (rn(6) == 0) { f[0] = '*'; strcpy(f + 1, n + (m ? rn(m) * rn(2) : 0)); }	/* all of it, or its end */
	pf = exact(f); pn = exact(n); notef("filter '%s' '%s' %d", pf, pn, cs); r = A->Com_Filter(pf, pn, cs); notef("filter %d %d", r, A->Com_FilterPath(pf, pn, cs)); HIT(r ? H_MATCH : H_NOMATCH); free(pf); free(pn);
}
static void op_text(void) {
	static char b[30000]; int i, n = 0, k = rn(7); char *p;
	switch (k) {
	case 0: case 1: {
		int pairs = rn(12), j, big = rn(5) == 0;
		for (j = 0; j < pairs * 2 && n < 4000; j++) { int l = big && rn(3) == 0 ? rn(8) ? rn(3000) : 8180 + rn(30) : rn(28); if (j || rn(4)) b[n++] = '\\'; if (l > 511) HIT(j & 1 ? H_LONGVALUE : H_LONGKEY); for (i = 0; i < l; i++) b[n++] = 'a' + rn(26); }
		b[n] = 0; p = exact(b); A->Info_Print(p); free(p); break; }
	case 2: for (n = 0; n < 40; n++) b[n] = rnd(); b[40] = 0; notef("hash %d", A->Com_HashKey(b, rn(45))); break;
	case 3: { union { unsigned u; float f; } x, y; x.u = rnd(); if (rn(2)) x.f = (float)rnd() / 4294967296.0f * 2 - 1; if (rn(8) == 0) x.f = rn(3) - 1; y.f = A->Q_acos(x.f); notef("acos %08x", y.f != y.f ? 0 : y.u); break; }
	case 4: { qtime_t q; time_t t = time(0), u; int r = A->Com_RealTime(rn(4) ? &q : NULL); struct tm *m; u = r; if (r < (int)t || r > (int)t + 5) bads("another time");
		memset(&q, 0xee, sizeof(q)); r = A->Com_RealTime(&q); u = r; m = localtime(&u);
		if (q.tm_sec != m->tm_sec || q.tm_min != m->tm_min || q.tm_hour != m->tm_hour || q.tm_mday != m->tm_mday || q.tm_mon != m->tm_mon || q.tm_year != m->tm_year || q.tm_wday != m->tm_wday || q.tm_yday != m->tm_yday || q.tm_isdst != m->tm_isdst) bads("another date"); break; }
	case 5: { byte r[40]; n = rn(33); memset(r, 255, 40); weak = rn(4) == 0; A->Com_RandomBytes(r, n); if (!weak) th(r, 40); else for (i = 0; i < 40; i++) if ((r[i] == 255) != (i >= n)) bads("random bytes"); weak = 0; break; }
	default: A->Com_DPrintf("developer %d\n", rn(9)); A->Com_Printf("%s\n", rn(10) ? "text" : memset(b, 'p', 5000)); memset(b, 0, 5001);
	}
}
static char rbuf[2][3000]; static int rsize;
static void flushed(char *s) { HIT(H_REDIRFLUSH); notef("flushed %s", s); if ((int)strlen(s) >= rsize) bads("redirect past its buffer"); }
static void op_redirect(void) {
	int n = 1 + rn(12), i; char t[2000]; rsize = 20 + rn(rn(2) ? 60 : 2900); memset(rbuf[side], 0x55, 3000);
	if (rn(10) == 0) { A->Com_BeginRedirect(rn(2) ? NULL : rbuf[side], rn(2) ? 0 : rsize, rn(2) ? NULL : flushed); A->Com_EndRedirect(); return; }
	HIT(H_REDIRECT); A->Com_BeginRedirect(rbuf[side], rsize, flushed);
	while (n-- > 0) { int l = rn(rn(6) ? 40 : 1900); for (i = 0; i < l; i++) t[i] = 'a' + rn(26); t[l] = 0; A->Com_Printf("%s", t); }
	for (i = rsize; i < 3000; i++) if (rbuf[side][i] != 0x55) { bads("redirect past its buffer"); break; }
	A->Com_EndRedirect();
}
static void op_key(void) {
	static char g[9000]; int i, n = rn(6) ? rn(20) : 4060 + rn(4000); for (i = 0; i < n; i++) g[i] = 'a' + rn(26); g[n] = 0; keyvalid[side] = rn(3) != 0;
	A->Com_ReadCDKey(g); if (rn(2)) A->Com_AppendCDKey(g); if (rn(2)) A->Com_AppendCDKey("again");
	Cvar_Set("fs_game", rn(2) ? g : "");
}

/* ---- the console line --------------------------------------------------------------- */
static struct { field_t f; byte guard[400]; } ed[2];
static void op_line(void) {
	static const char *bits[] = { " ", " ", " ", " ", ";", "; ", "\"", "\\", "/", "ma", "map ", "MAP ", "devmap ", "set ", "sets g", "toggle cg", "vstr ", "exec a", "bind ", "bind m", "bind tab ", "demo u", "rcon ma", "g_g", "g_ge",
		"cond", "condump d", "spmap a", "ut4_", "sa", "qui", "zzz", "x", "\xe9", "//", "\t" };
	char *b = ed[side].f.buffer; int i, n = rn(6), full = rn(12) == 0;
	memset(&ed[side], 0, sizeof(ed[0])); memset(ed[side].guard, 0x5a, 400);
	if (rn(8) == 0) { memset(&ed[side].f, 0x33, sizeof(field_t)); A->Field_Clear(&ed[side].f); }
	if (full) { int l = 200 + rn(56); memset(b, 'w', l); if (rn(2)) b[0] = '\\'; b[l] = 0; HIT(H_FULLLINE); if (rn(2)) { Q_strncpyz(b, "\\exec ", 256); memset(b + 6, 'a', l - 6); b[5] = ' '; b[l] = 0; } }
	while (n-- > 0) Q_strcat(b, 256, bits[rn(sizeof(bits) / sizeof(bits[0]))]);
	if (!*b) HIT(H_EMPTYLINE);
	ed[side].f.cursor = strlen(b); ed[side].f.widthInChars = rn(2) ? 0x20202020 : 70;
	notef("line %s", b); nmatch = 0;
	i = strlen(b); A->Field_AutoComplete(&ed[side].f); b = ed[side].f.buffer;
	notef("is %s cursor %d", b, ed[side].f.cursor); th(&ed[side].f, sizeof(field_t));
	if (!nmatch) HIT(H_NONE); else if ((int)strlen(b) > i + 1 && b[strlen(b) - 1] == ' ') HIT(H_ONE); else HIT(H_SOME);
	if (ed[side].f.cursor > (int)strlen(b)) bads("the cursor past the line");
	for (i = 0; i < 400; i++) if (ed[side].guard[i] != 0x5a) { bads("written past the line"); break; }
}

/* ---- the rest ------------------------------------------------------------------------- */
static void op_cvars(void) {
	static const char *n[] = { "com_maxfps", "com_speeds", "timescale", "fixedtime", "com_showtrace", "com_dropsim", "viewlog", "timedemo", "com_cameraMode", "sv_running", "cl_running", "com_buildScript", "dedicated", "com_altivec", "logfile", "developer", "com_yieldCPU" };
	static const char *v[] = { "0", "0", "1", "1", "2", "3", "0.5", "-5", "125", "1000", "1e12", "-1e12", "nan", "700", "2147483648" };
	int i = rn(17), j = rn(15);
	if (i == 11 && rn(40)) return;	/* every error fatal */
	if (i == 0 && j == 4) j = 8;
	if (i == 1 && rn(3) == 0) j = 5;
	Cvar_Set(n[i], v[j]); if (i == 2 && ((j >= 10 && j <= 12) || j == 14)) HIT(H_MSECWILD);
	if (rn(40) == 0) *A->com_fullyInitialized = !*A->com_fullyInitialized;	/* no config is written meanwhile */
	if (i == 12) HIT(atoi(v[j]) ? H_CLTODED : H_DEDTOCL);
	if (rn(2)) Cvar_Set("com_buildScript", "0");
	if (rn(3) == 0) { Cvar_Set("timescale", "1"); Cvar_Set("com_speeds", "0"); Cvar_Set("logfile", rn(2) ? "2" : "0"); }
	*A->c_traces = rn(5000); *A->c_patch_traces = rn(50);
	if (rn(2)) *A->cvar_modifiedFlags |= CVAR_ARCHIVE;
}
static void op_command(void) {
	switch (rn(12)) {
	case 0: if (rn(20) == 0) runcmd("quit"); else if (rn(3) == 0) runcmd(rn(2) ? "writeconfig" : "writeconfig a b"); break;
	case 1: case 2: HIT(H_ERRORCMD); runcmd(rn(40) ? "error drop" : "error"); break;
	case 3: HIT(H_FREEZE); runcmd(rn(3) ? rn(2) ? "freeze 0.2" : "freeze 0" : "freeze"); break;
	case 4: HIT(H_FREEZENAN); runcmd("freeze nan"); break;
	case 5: case 6: { char b[200]; int n = rn(90); HIT(H_WRITECONFIG); strcpy(b, "writeconfig "); memset(b + 12, 'c', n); b[12 + n] = 0; runcmd(b); break; }
	case 7: { int t = 5, i; while (t-- > 0) { flood = 300; i = A->Com_Milliseconds(); HIT(H_PUSHED); } flood = 0; notef("time %d", i); break; }
	case 8: notef("safe %d", A->Com_SafeMode()); A->Com_StartupVariable(rn(2) ? NULL : "developer"); break;
	case 9: A->Com_EventLoop(); break;
	default: notef("time %d", A->Com_Milliseconds());
	}
}
static int pending, atspot, last;
static void spot(int where) {
	int k;
	if (!pending || where != atspot) return;
	pending = 0; k = rn(100);
	if (last) { op_zonebad(); return; }
	if (k < 34) { int n = 1 + rn(6); while (n-- > 0) op_zone(); } else if (k < 38) op_copy(); else if (k < 52) { int n = 1 + rn(6); while (n-- > 0) op_hunk(); } else if (k < 60) op_filter();
	else if (k < 67) op_text(); else if (k < 71) op_redirect(); else if (k < 74) op_key(); else if (k < 86) op_line(); else if (k < 95) op_cvars(); else op_command();
}

static void start(char *line) {
	static const char *const l[] = { "+set dedicated 1", "+set dedicated 1", "+set dedicated 0", "+set journal 1", "+set journal 2", "+set journal 3", "+safe", "+map ut4_abbey", "+set developer 1", "+set developer 1", "+set logfile 2",
		"+set logfile 1", "+set com_hunkMegs 100", "+set com_hunkMegs 600", "+set com_hunkMegs 4096", "+set com_zoneMegs 40", "+set com_zoneMegs 2048", "+cvar_restart", "+bind x \"say a+b\"", "\n+exec foo", "+", "+set fs_game mod", "+set sv_running 1",
		"+set cl_running 1", "+set com_introplayed 1", "+set com_hunkMegs -1" };
	int n = rn(9); if (rn(12) == 0) { n = 30 + rn(8); HIT(H_MANYLINES); }
	line[0] = 0; if (rn(4) == 0) strcpy(line, "first ");
	while (n-- > 0) { strcat(line, l[rn(sizeof(l) / sizeof(l[0]))]); if (rn(6)) strcat(line, " "); }
	if (strstr(line, "safe")) HIT(H_SAFE); if (strstr(line, "4096")) HIT(H_HUNKHUGE);
}
static const char *compare(void) {
	static char w[300]; int i;
	if (bad[0]) return bad;
	if (dead[0] != dead[1] || strcmp(endtext[0], endtext[1])) { snprintf(w, sizeof(w), "ended: '%.100s' and '%.100s'", endtext[0], endtext[1]); return w; }
	if (hash[0] != hash[1]) return "the calls differ";
#define SAME(t, n) if (*apis[0].n != *apis[1].n) return #n;
	VARS(SAME)
	if (memcmp(apis[0].cl_cdkey, apis[1].cl_cdkey, 34)) return "cl_cdkey";
	if (clock_[0] != clock_[1]) return "the time was asked another number of times";
	if (ncv[0] != ncv[1]) return "the number of cvars";
	for (i = 0; i < ncv[0]; i++) if (strcmp(cv[0][i].str, cv[1][i].str) || cv[0][i].c.flags != cv[1][i].c.flags || cv[0][i].c.modified != cv[1][i].c.modified) return cv[0][i].name;
	return 0;
}

static int scenario(unsigned seed, int nops, int verbose_, char *why, int whylen) {
	int op, i, usual, ending, left = 0; static int avail[2], failed[2]; unsigned long long save, end[2]; const char *w; static char line[2][4000];
#ifndef _WIN32
	static mode_t masks[2]; mode_t mask = umask(022); umask(mask);
#endif
	verbose = verbose_; rs = seed * 0x9E3779B97F4A7C15ull + 0x1234567; for (op = 0; op < 4; op++) rnd();
	hash[0] = hash[1] = 0; bad[0] = 0; clock_[0] = clock_[1] = 1000 + rn(100000); ending = rn(2); usual = rn(4) ? 2000 + rn(8000) : 300 + rn(1000); memset(live, 0, sizeof(live)); memset(dead, 0, sizeof(dead)); memset(failed, 0, sizeof(failed)); memset(endtext, 0, sizeof(endtext));
	memset(cv, 0, sizeof(cv)); memset(ncv, 0, sizeof(ncv)); memset(ncmds, 0, sizeof(ncmds)); memset(ntemps, 0, sizeof(ntemps)); memset(reading, 0, sizeof(reading)); flood = 0; pending = 0;
	loadstack = rn(60) == 0;
	for (op = -1; op < nops; op++) {
		save = rs;
		for (side = 0; side < 2; side++) {
			/* (an error can jump out while these are set) */
			rs = save; flood = 0; weak = 0; throws = usual;
			if (verbose > 1) fprintf(stderr, "op %d side %d\n", op, side);
			if (!setjmp(jb)) {
				if (op < 0) {
					*A->com_errorEntered = 0; *A->com_fullyInitialized = 0; fsinit[side] = 0; start(line[side]); notef("start %s", line[side]);
					armed = rn(8) == 0; A->Com_Init(line[side]);
					armed = 0; anchor[side][0] = A->Z_Malloc(8); anchor[side][1] = A->S_Malloc(8); anchor[side][2] = A->Hunk_Alloc(8, h_low); avail[side] = A->Z_AvailableMemory();
				} else {
					pending = 1; last = ending && op == nops - 1; if (failed[side] && rn(8)) clock_[side] += 100;	/* or they'd be too many */
					failed[side] = 1; atspot = rn(5); if (atspot > 2) atspot = 0; if (*A->com_errorEntered) bads("an error is still being handled");
					armed = 1; if (rn(1500) == 0) { throws = 1 + rn(4); HIT(H_STORM); }
					A->Com_Frame();
					HIT(H_FRAMES); failed[side] = 0;
				}
			}
			armed = 0; end[side] = rs;
#ifndef _WIN32
			masks[side] = umask(mask);	/* an error while the key is written leaves it changed */
#endif
			if (verbose > 2 && !dead[side]) for (i = 0; i < NL; i++) if (live[side][i].p) check(live[side][i].p, live[side][i].n, i, "a live block was freed or written over");
		}
		side = 0; cq_stats[H_OPS]++;
		w = compare(); if (!w && end[0] != end[1]) w = "random numbers used";
		if (w) { snprintf(why, whylen, "%s", w); return op + 2; }
		if (dead[0] && verbose == 1) fprintf(stderr, "ended at %d: %.60s\n", op, endtext[0]);
		if (dead[0]) { if (op < 0) cq_stats[H_INITDEAD]++; break; }
#ifndef _WIN32
		if (masks[0] != masks[1]) { snprintf(why, whylen, "the umask"); return op + 2; }
#endif
	}
	/* with everything given back, the zone must be as it was: nothing lost in
	 * an error.  (Few live through a long scenario: cq_run has short ones.) */
	if (!dead[0]) cq_stats[H_END]++;
	if (!dead[0]) for (side = 0; side < 2; side++) {
		if (setjmp(jb)) { if (strstr(endtext[side], "bad event type")) { side = 0; return 0; }	/* one still waited */
			snprintf(why, whylen, "the end: %s", endtext[side]); return op + 2; }
		throws = 2000000000; flood = 0; pending = 0; armed = 1; Cvar_Set("journal", "0"); Cvar_Set("com_buildScript", "0");
		flood = 1; for (i = 0; i < 4; i++) { flood = 1; A->Com_EventLoop(); }
		for (i = 0; i < NL; i++) if (live[side][i].p) A->Z_Free(live[side][i].p);
		A->Z_CheckHeap();
		i = A->Z_AvailableMemory(); armed = 0;
		/* (more than at first: events that waited since the start) */
		if (i < avail[side] || (side && i != left)) { snprintf(why, whylen, "%s lost %d bytes of the zone", side ? "the Zig" : "the C", avail[side] - i); side = 0; return op + 2; }
		left = i;
	}
	side = 0;
	return 0;
}

/* An engine starts once in a process: each scenario has one of its own, with
 * nothing left of the one before (and the memory given back). */
int cq_run(unsigned seed, int nops, int verbose_, char *why, int whylen) {
#ifdef _WIN32
	return scenario(seed, nops, verbose_, why, whylen);
#else
	if (seed % 3 == 0 && nops > 100) nops = 50 + seed % 100;
	static struct shared { int r, done, stats[160]; char why[512]; } *s;
	int st = 0; pid_t pid;
	if (!s && (s = mmap(0, sizeof(*s), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0)) == MAP_FAILED) { s = 0; snprintf(why, whylen, "no shared memory"); return 1; }
	memset(s, 0, sizeof(*s)); fflush(0);
	if ((pid = fork()) == 0) {
		s->r = scenario(seed, nops, verbose_, s->why, sizeof(s->why)); memcpy(s->stats, cq_stats, sizeof(cq_stats)); s->done = 1; _exit(0);
	}
	if (pid < 0 || waitpid(pid, &st, 0) != pid) { snprintf(why, whylen, "no process for the scenario"); return 1; }
	if (!s->done) { snprintf(why, whylen, "the scenario crashed (status %#x)", st); return 1; }
	memcpy(cq_stats, s->stats, sizeof(cq_stats)); snprintf(why, whylen, "%s", s->why); return s->r;
#endif
}
