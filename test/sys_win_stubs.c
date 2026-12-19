/* The engine around src/sys/windows.zig, windows_main.zig, windows_console.zig
 * and events.zig (side 1) and the C they replace (side 0, ref_*), on real files,
 * pipes and modules of Windows or Wine.  The clipboard, message boxes, the
 * user's name and the like are made up (sim_*).  The trace of a side is a hash
 * of all that it calls, returns and prints. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <direct.h>
#include <fcntl.h>
#include <io.h>
#include <math.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
void sim_exit(int) __attribute__((noreturn));

typedef intptr_t (*entry_t)(int, ...); typedef intptr_t (*calls_t)(intptr_t, ...);
#define DECL(ret, name, par) ret ref_##name par; ret name par
DECL(void, Sys_Init, (void)); DECL(void, Sys_Quit, (void)); DECL(void, Sys_Exit, (int)); DECL(void, Sys_Print, (const char *)); DECL(void, Sys_SetEnv, (const char *, const char *)); DECL(char *, Sys_GetClipboardData, (void));
DECL(void *, Sys_LoadDll, (const char *, char *, entry_t *, calls_t)); DECL(void, Sys_UnloadDll, (void *)); DECL(void, Sys_QueEvent, (int, sysEventType_t, int, int, int, void *)); DECL(sysEvent_t, Sys_GetEvent, (void));
DECL(qboolean, Sys_LowPhysicalMemory, (void)); DECL(qboolean, Sys_DetectAltivec, (void)); DECL(int, Sys_StreamedRead, (void *, int, int, fileHandle_t)); DECL(void, Sys_BeginStreamedFile, (fileHandle_t, int)); DECL(void, Sys_EndStreamedFile, (fileHandle_t)); DECL(void, Sys_BeginProfiling, (void)); DECL(char *, do_dlerror, (void)); DECL(void, InitSig, (void));
DECL(void, Sys_SnapVector, (float *)); DECL(void, Sys_Mkdir, (const char *)); DECL(qboolean, Sys_RandomBytes, (byte *, int)); DECL(char **, Sys_ListFiles, (const char *, const char *, char *, int *, qboolean)); DECL(void, Sys_FreeFileList, (char **)); DECL(char *, Sys_Cwd, (void));
DECL(void, Sys_SetDefaultCDPath, (const char *)); DECL(char *, Sys_DefaultCDPath, (void)); DECL(void, Sys_SetDefaultInstallPath, (const char *)); DECL(char *, Sys_DefaultInstallPath, (void));
DECL(void, Sys_SetDefaultHomePath, (const char *)); DECL(char *, Sys_DefaultHomePath, (void)); DECL(char *, Sys_GetCurrentUser, (void)); DECL(void, Sys_ShowConsole, (int, qboolean));
void ref_Sys_Error(const char *, ...), Sys_ErrorMessage(const char *); int ref_main(int, char **), Sys_Main(int, char **);
void ref_wrap(int); extern int (*ref_Sys_Milliseconds)(void), (*Sys_Milliseconds)(void);
#define CALL(f) (side ? f : ref_##f)

#define STATS(X) X(OPS, "operations") X(LIST, "lists") X(NONEFOUND, "empty lists") X(NODIR, "lists of no directory") X(EXT, "by extension") X(EXTCASE, "extensions in another case") X(DIRS, "lists of directories") X(FILTER, "filtered lists") X(DEEP, "filtered names from below") X(FULL, "more files than fit") X(FULLFILTER, "more filtered files than fit") X(BRIM, "paths about too long") \
 X(CWD, "working directories") X(HOME, "homes") X(HOMESET, "homes set") X(NOHOME, "no homes") X(INSTALL, "install paths") X(INSTALLCWD, "install paths not set") X(CD, "cd paths") X(MKDIR, "directories made") X(RANDOM, "random bytes") X(SNAP, "vectors") X(CLOCK, "times") X(USER, "users") X(NOUSER, "no user") X(LOWMEM, "little memory") X(MUCHMEM, "much memory") \
 X(LINE, "lines") X(LONGLINE, "lines too long") X(NONE, "no event") X(EVENTS, "events") X(PACKET, "packets") X(OVER, "overflows") X(WRAP, "counters near their end") X(PRINT, "prints") X(CLIP, "clipboards") X(LONGCLIP, "much in the clipboard") X(NOCLIP, "no clipboard") X(DLL, "modules loaded") X(NODLL, "no module") X(BADDLL, "incomplete modules") X(UNLOADNULL, "no module unloaded") \
 X(ENV, "environment") X(QUIT, "quits") X(EXITED, "exits") X(ERROR, "errors") X(MAIN, "starts") X(NOEXE, "starts without a path") X(FRAMES, "frames") X(INIT, "Sys_Init")
#define X(id, text) ST_##id,
enum { STATS(X) NSTATS };
#undef X
#define X(id, text) text,
static const char *stat_names[] = { STATS(X) 0 };
#undef X
int sw_stats[160];	/* (as windows_test.zig has it) */
const char *sw_stat_name(int i) { return i < NSTATS ? stat_names[i] : 0; }
static int side, verbose; static FILE *elog;
#define HIT(id) do { if (!side) sw_stats[ST_##id]++; } while (0)

static unsigned long long rs, hash[2]; static char wrong[300]; static const char *opname = "";
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 16); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }
static void seed(unsigned s) { int i; rs = 0x9e3779b97f4a7c15ull * (s + 1ull) | 1; for (i = 0; i < 8; i++) rnd(); }
static void th(const void *p, size_t n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
static void tf(const char *fmt, ...) { static char b[30000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); th(b, strlen(b) + 1); if (verbose > 2) { fprintf(elog, "  %d %016llx %.400s\n", side, hash[side], b); fflush(elog); } }
static void bad(const char *what) { if (!wrong[0]) snprintf(wrong, sizeof(wrong), "side %d: %s", side, what); }

/* ---- the engine -------------------------------------------------------------------- */
static jmp_buf jb; static int live[2], frames, quiet;
static struct { char name[32], str[300]; } cv[10]; static int ncv;
static void setcv(const char *n, const char *v) { int i; for (i = 0; i < ncv && strcmp(cv[i].name, n); i++) { } if (i == ncv) strcpy(cv[ncv++].name, n); strcpy(cv[i].str, v); }
void Cvar_Set(const char *n, const char *v) { tf("Cvar_Set %s %s", n, v); }
char *Cvar_VariableString(const char *n) { int i; tf("Cvar_VariableString %s", n); for (i = 0; i < ncv; i++) if (!strcmp(cv[i].name, n)) return cv[i].str; return ""; }
#ifdef DEDICATED
const int com_dedicatedBuild = 1;
#else
const int com_dedicatedBuild = 0;
#endif
const char *const sys_defaultBasedir = 0;
void QDECL Com_Printf(const char *fmt, ...) { char b[9000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); if (strstr(b, "Com_sprintf")) bad("a path cut short"); if (strstr(b, "Sys_QueEvent")) HIT(OVER); if (strstr(b, "completely")) HIT(NODLL); if (strstr(b, "GetProcAddress")) HIT(BADDLL); tf("print %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) { tf("error %d %s", code, fmt); longjmp(jb, 1); }
void *Z_Malloc(int size) { void *p = malloc(size); if (!quiet) tf("Z_Malloc %d", size); live[side]++; memset(p, 0, size); return p; }
void Z_Free(void *p) { if (!p) bad("freed nothing"); live[side]--; free(p); }
char *CopyString(const char *s) { tf("CopyString %s", s); live[side]++; return strdup(s); }
static int match(const char *f, const char *n) { if (!*f) return !*n; if (*f == '*') return match(f + 1, n) || (*n && match(f, n + 1)); return *n && (*f == '?' || *f == *n) && match(f + 1, n + 1); }
int Com_FilterPath(char *f, char *n, int cs) { int r = match(f, n); tf("Com_FilterPath %s %s %d = %d", f, n, cs, r); return r; }
static char detail[16]; void CL_Shutdown(void) { tf("CL_Shutdown"); memset(detail, '#', 5); } void IN_Init(void) { tf("IN_Init"); } void IN_Shutdown(void) { tf("IN_Shutdown"); } void NET_Init(void) { tf("NET_Init"); }
void Com_Init(char *line) { tf("Com_Init %s", line); tf("cd %s install %s", CALL(Sys_DefaultCDPath)(), CALL(Sys_DefaultInstallPath)()); }
void Plat_FrameSleep(void) { tf("sleep"); }
void Sys_FrameSleep(void) {
#ifndef DEDICATED
	Plat_FrameSleep();
#endif
}
void Cmd_AddCommand(const char *n, xcommand_t f) { tf("command %s", n); f(); }
int FS_Read(void *p, int n, fileHandle_t f) { tf("FS_Read %d %d", n, f); memset(p, 1, n); return n - 1; } int FS_Seek(fileHandle_t f, long o, int w) { return 0; }
char *FS_BuildOSPath(const char *b, const char *g, const char *n) { static char p[2][5000]; tf("path %s %s %s", b, g, n); snprintf(p[side], 5000, "%s\\%s\\%s", b, g, n); return p[side]; }
void MSG_Init(msg_t *m, byte *d, int n) { memset(m, 0, sizeof(*m)); m->data = d; m->maxsize = n; if (!quiet) tf("MSG_Init %d", n); }
void Sys_SendKeyEvents(void) { if (quiet) return; tf("keys"); if (rn(4) == 0) CALL(Sys_QueEvent)(1 + rn(99), SE_KEY, 'a' + rn(9), rn(2), 0, 0); }
void IN_Frame(void) { if (quiet) return; tf("IN_Frame"); if (rn(5) == 0) CALL(Sys_QueEvent)(5 + rn(99), SE_MOUSE, rn(9), rn(9), 0, 0); }
qboolean Sys_GetPacket(netadr_t *a, msg_t *m) { int i; if (quiet) return qfalse; tf("packet?"); if (rn(3)) return qfalse; HIT(PACKET); memset(a, 0, sizeof(*a)); a->type = NA_IP; a->port = rnd(); m->cursize = rn(4) ? rn(60) : rn(MAX_MSGLEN); for (i = 0; i < m->cursize; i++) m->data[i] = i * 7; return qtrue; }

/* ---- Windows ------------------------------------------------------------------------- */
static char root[300], dirs[40][300], lastext[40]; static int ndirs;
void sim_exit(int code) { tf("exit %d", code); longjmp(jb, 2); }
unsigned WINAPI sim_timeBeginPeriod(unsigned n) { tf("timeBeginPeriod %u", n); return 0; }
DWORD WINAPI sim_GetModuleFileNameA(HMODULE m, char *b, DWORD n) { int k = rn(6); tf("GetModuleFileName %d %u", m == 0, (unsigned)n); if (k == 0) { HIT(NOEXE); return 0; } if (k == 1) { memset(b, 'p', n); if (rn(2)) b[9] = '\\'; if (rn(2)) b[n - 1] = 0; return n; } strcpy(b, k == 2 ? "urt.exe" : "C:\\Games\\Urban Terror\\urt.exe"); return strlen(b); }
BOOL WINAPI sim_GetUserNameA(char *b, DWORD *n) { int k = rn(4); tf("GetUserName %u", (unsigned)*n); if (k < 2) HIT(NOUSER); if (k == 0) { strcpy(b, "junk"); return 0; } strcpy(b, k == 1 ? "" : "Some One"); *n = strlen(b) + 1; return 1; }
HRESULT WINAPI sim_SHGetFolderPathA(HWND w, int f, HANDLE t, DWORD fl, char *p) { tf("SHGetFolderPath %d %d %d %u", !w, f, !t, (unsigned)fl); if (rn(4) == 0) { HIT(NOHOME); return E_FAIL; } strcpy(p, root); if (rn(3) == 0) return S_FALSE; return S_OK; }
BOOL WINAPI sim_GlobalMemoryStatusEx(MEMORYSTATUSEX *m) { static const unsigned long long mb[] = { 64, 255, 256, 257, 8192, 70000 }; int k = rn(6); tf("GlobalMemoryStatusEx %u", (unsigned)m->dwLength); if (k < 3) HIT(LOWMEM); else HIT(MUCHMEM); m->ullTotalPhys = mb[k] << 20; return 1; }
void WINAPI sim_OutputDebugStringA(const char *s) { tf("debug %s", s); }
int WINAPI sim_MessageBoxA(HWND w, const char *t, const char *c, UINT k) { tf("box %d %s %s %u", !w, t, c, k); return 1; }
static int opened, locked; static char clip[6000];
BOOL WINAPI sim_OpenClipboard(HWND w) { tf("OpenClipboard %d", !w); if (rn(6) == 0) return 0; opened++; return 1; }
BOOL WINAPI sim_CloseClipboard(void) { tf("CloseClipboard"); opened--; return 1; }
HANDLE WINAPI sim_GetClipboardData(UINT f) { int i, n = rn(3) ? rn(60) : rn(2) ? 1015 + rn(15) : rn(5900), often = n > 100 ? 1 + rn(400) : 0; tf("GetClipboardData %u", f); if (rn(6) == 0) return 0; if (n > 1100) HIT(LONGCLIP); for (i = 0; i < n; i++) clip[i] = often ? rn(often) ? 'c' : '\n' : "abc ^1\t\xe4\n\r\b"[rn(11)]; clip[n] = 0; return clip; }
void *WINAPI sim_GlobalLock(HANDLE h) { tf("GlobalLock %d", h == clip); if (rn(8) == 0) return 0; locked++; return h; }
BOOL WINAPI sim_GlobalUnlock(HANDLE h) { tf("GlobalUnlock %d", h == clip); locked--; return 1; }

/* ---- the tree -------------------------------------------------------------------------- */
static void wipe(const char *d) { char p[1200]; WIN32_FIND_DATAA f; HANDLE h; snprintf(p, sizeof(p), "%s\\*", d); if ((h = FindFirstFileA(p, &f)) != INVALID_HANDLE_VALUE) { do { if (!strcmp(f.cFileName, ".") || !strcmp(f.cFileName, "..")) continue; snprintf(p, sizeof(p), "%s\\%s", d, f.cFileName); if (f.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) wipe(p); else DeleteFileA(p); } while (FindNextFileA(h, &f)); FindClose(h); } _rmdir(d); }
static const char *dlls[3]; static const char *const bases[] = { "cwd", "home", "base", "a directory with a very long name, past what fqpath holds" };
static void touch(const char *p) { HANDLE h = CreateFileA(p, GENERIC_WRITE, 0, 0, CREATE_NEW, 0, 0); if (h != INVALID_HANDLE_VALUE) CloseHandle(h); }
static void tree(int many) {
	static const char *const ext[] = { ".pk3", ".PK3", ".cfg", "", ".bsp", "pk3", ".urtdemo", ".Cfg", ".cfg_old", ".pk3dir" }; char b[300], p[900]; int i, j, n; ndirs = 1; strcpy(dirs[0], root);
	for (i = many ? 4200 : 5 + rn(50); i > 0; i--) {
		const char *d = dirs[many ? 0 : rn(ndirs)]; if (many) sprintf(b, "file%d.pk3", i); else { n = rn(30) ? 1 + rn(8) : 60 + rn(60); for (j = 0; j < n; j++) b[j] = "abcXYZ0_ -\xe4"[j ? rn(11) : rn(7)]; strcpy(b + n, ext[rn(10)]); }
		snprintf(p, sizeof(p), "%s\\%s", d, b); if (strlen(p) > 230) continue; if (many || rn(4)) touch(p); else if (ndirs < 40 && b[strlen(b) - 1] != ' ' && !_mkdir(p)) strcpy(dirs[ndirs++], p);
	}
	for (i = 0; i < 4; i++) { snprintf(p, sizeof(p), "%s\\%s", root, bases[i]); _mkdir(p); if (i) setcv(i == 1 ? "fs_homepath" : i == 2 ? "fs_basepath" : "fs_cdpath", rn(9) ? p : ""); strcat(p, "\\game"); _mkdir(p); n = strlen(p);
		for (j = 0; j < 5; j++) { int k = rn(14); sprintf(p + n, "\\mod%d" ARCH_STRING DLL_EXT, j); if (k < 3) { if (!CopyFileA(dlls[k ? 0 : 1 + rn(2)], p, 0)) { fprintf(elog, "can't copy %s to %s: %lu\n", dlls[0], p, GetLastError()); bad("no module to copy"); } } else if (k == 3) touch(p); } }
	setcv("fs_game", "game");
}

/* ---- operations ------------------------------------------------------------------------------ */
static void list(int many) {
	static const char *const exts[] = { ".pk3", "", "/", ".cfg", ".CFG", "pk3", "//", NULL, ".nothing has this" }; static char *const filters[] = { "*", "*.pk3", "*\\*b*", "\\*", "*.cfg", "nothing", "\\?*\\*" };
	char dir[600]; const char *e = exts[rn(9)]; char *f = rn(3) ? NULL : filters[rn(7)]; int n = -5, i, subs = rn(5) == 0, brim = 0; char **l;
	opname = "list"; if (many) { e = ".pk3"; f = rn(2) ? "*.pk3" : NULL; subs = 0; } strcpy(dir, dirs[many ? 0 : rn(ndirs)]); if (rn(15) == 0) { strcat(dir, "\\not there"); HIT(NODIR); }
	else if (!many && rn(3) == 0) { int to = MAX_OSPATH - 40 + rn(37); if (!f) f = filters[rn(7)]; while ((int)strlen(dir) + 2 <= to) strcat(dir, "\\."); brim = 1; HIT(BRIM); }
	l = CALL(Sys_ListFiles)(dir, e, f, &n, subs); HIT(LIST); if (!l != !n) bad("a list of none"); if (!n) HIT(NONEFOUND); else if (f) HIT(FILTER); else if (subs || (e && !strcmp(e, "/"))) HIT(DIRS); else if (e && *e) HIT(EXT); if (n == 4095) { if (f) HIT(FULLFILTER); else HIT(FULL); }
	for (i = 0; i < n; i++) { if (!l[i]) { bad("a hole in the list"); break; } tf("%s", l[i]); if (f && strchr(l[i] + 1, '\\')) HIT(DEEP); if (!f && e && strlen(e) == 4 && strlen(l[i]) >= 4 && strcmp(l[i] + strlen(l[i]) - 4, e)) HIT(EXTCASE); }
	tf("%d files", n); if (l && l[n]) bad("no end of the list"); i = live[side]; CALL(Sys_FreeFileList)(l); if (n > 0 && live[side] != i - n - 1) bad("memory not freed"); (void)brim;
}
static void path(char *b) { int i, n = rn(6) ? rn(40) : 250 + rn(20); for (i = 0; i < n; i++) b[i] = "\\abc"[rn(4)]; b[n] = 0; }
static void event(void) {
	sysEvent_t e = CALL(Sys_GetEvent)(); int now = CALL(Sys_Milliseconds)(), byclock = e.evType == SE_NONE || e.evType == SE_PACKET; if (byclock && (now < e.evTime || e.evTime < now - 60000)) bad("the time of an event"); if (e.evType == SE_NONE) { HIT(NONE); if (e.evValue || e.evValue2 || e.evPtrLength || e.evPtr) bad("no event with something"); return; } HIT(EVENTS); tf("event %d %d %d %d %d", byclock ? 0 : e.evTime, e.evType, e.evValue, e.evValue2, e.evPtrLength > 0 && e.evType == SE_PACKET ? 0 : e.evPtrLength);
	if (e.evPtr) { th(e.evPtr, e.evPtrLength); Z_Free(e.evPtr); }
}
static int serial;
static void none(void) { sysEvent_t e; quiet = 1; for (;;) { e = CALL(Sys_GetEvent)(); if (e.evType == SE_NONE) break; if (e.evType == SE_CONSOLE && serial == 1) bad("a line before there is an input"); if (e.evPtr) Z_Free(e.evPtr); } quiet = 0; }
static HANDLE in[2], feed[2];
/* lines for the console, up to one that the test knows */
static void lines(int last) {
	static char b[12000]; char end[40]; int i, n = 0, m = 1 + rn(8), len, slept = 0; DWORD w; opname = "lines"; none();
	for (i = 0; i < m; i++) { len = rn(7) ? rn(50) : 1000 + rn(1300); if (len > 1023) HIT(LONGLINE); while (len--) b[n++] = 'a' + rn(26); if (rn(3) == 0) b[n++] = '\r'; b[n++] = '\n'; }
	sprintf(end, "end %d", serial); n += sprintf(b + n, last ? "%s" : "%s\r\n", end);
	for (i = 0; i < n; i += len) { len = rn(3) ? n - i : 1 + rn(n - i); if (!WriteFile(feed[side], b + i, len, &w, 0) || (int)w != len) { bad("the test can't write"); return; } } if (last) CloseHandle(feed[side]);
	quiet = 1; for (;;) { sysEvent_t e = CALL(Sys_GetEvent)(); if (e.evType == SE_CONSOLE) { int done; HIT(LINE); tf("line '%s'", (char *)e.evPtr); if ((int)strlen(e.evPtr) + 1 != e.evPtrLength) bad("the length of a line"); done = !strcmp(e.evPtr, end); Z_Free(e.evPtr); if (done) break; slept = 0; } else if (e.evType != SE_NONE) bad("another event"); else if (++slept > 3000) { bad("the lines don't come"); break; } else Sleep(1); } if (last) for (i = 0; i < 60; i++) { sysEvent_t e = CALL(Sys_GetEvent)(); if (e.evType != SE_NONE) { bad("a line after the last"); break; } Sleep(1); } quiet = 0;
}
static intptr_t syscalls(intptr_t a, ...) { tf("syscall %d", (int)a); return 1; }
static void dll(void) {
	char q[MAX_QPATH + 8], n[8]; void *h; entry_t e = 0; opname = "module"; sprintf(n, "mod%d", rn(5)); memset(q, 0x55, sizeof(q)); q[0] = 0; _chdir(root); _chdir(bases[0]);
	h = CALL(Sys_LoadDll)(n, rn(5) ? q : 0, &e, syscalls); tf("%d %s", !!h, q); if (q[MAX_QPATH] != 0x55) bad("a path too long");
	if (h) { char p[300]; GetModuleFileNameA(h, p, 300); HIT(DLL); tf("vmMain %d", (int)e(3, 4)); CALL(Sys_UnloadDll)(h); if (GetModuleHandleA(p)) bad("still loaded"); } _chdir("\\");
}
static const char *exename = "urt.exe";
static void start(int first) {
	char *argv[6] = { (char *)exename, "+set", "a", "", "\"b c\"", 0 }; int argc = 1 + rn(5); opname = "start"; HIT(MAIN); argv[argc] = 0; frames = 0; none(); CALL(Sys_SetDefaultCDPath)("before");
	SetStdHandle(STD_INPUT_HANDLE, first ? in[side] : 0); if (side) Sys_Main(argc, argv); else ref_main(argc, argv); bad("it came back");
}
void Com_Frame(void) { tf("frame"); HIT(FRAMES); if (++frames <= 3) event(); else CALL(Sys_Quit)(); }
static void op(int first, int many) {
	int k = rn(100), i; char b[2600], p[900]; struct _stat st;
	if (first) start(1);
	else if (k < 26 || many) list(many);
	else if (k < 30) { opname = "cwd"; HIT(CWD); if (_chdir(dirs[rn(ndirs)])) bad("can't go there"); tf("%s", CALL(Sys_Cwd)()); _chdir("\\"); }
	else if (k < 35) { opname = "home"; HIT(HOME); CALL(Sys_SetDefaultHomePath)(""); if (rn(4) == 0) { path(b); if (*b) HIT(HOMESET); CALL(Sys_SetDefaultHomePath)(b); } snprintf(p, sizeof(p), "%s\\Quake3", root); if (rn(2)) _rmdir(p); { char *h = CALL(Sys_DefaultHomePath)(); tf("home %s", h ? h : "(none)"); } tf("made %d", _stat(p, &st)); { char *h = CALL(Sys_DefaultHomePath)(); tf("again %s", h ? h : "(none)"); } _rmdir(p); }
	else if (k < 38) { opname = "install path"; HIT(INSTALL); path(b); if (!*b || rn(4) == 0) { *b = 0; HIT(INSTALLCWD); } CALL(Sys_SetDefaultInstallPath)(b); tf("%s", CALL(Sys_DefaultInstallPath)()); }
	else if (k < 40) { opname = "cd path"; HIT(CD); path(b); CALL(Sys_SetDefaultCDPath)(b); tf("%s", CALL(Sys_DefaultCDPath)()); }
	else if (k < 42) { opname = "mkdir"; HIT(MKDIR); snprintf(p, sizeof(p), "%s\\made", root); CALL(Sys_Mkdir)(p); if (_stat(p, &st)) bad("not made"); _rmdir(p); }
	else if (k < 44) { byte r[300]; opname = "random"; HIT(RANDOM); i = 8 + rn(250); memset(r, 0, sizeof(r)); tf("%d", CALL(Sys_RandomBytes)(r, i)); for (k = i; k < 300; k++) if (r[k]) bad("too many bytes"); for (k = 0; k < 8 && !r[k]; k++) { } if (k == 8) bad("no random bytes"); for (k = i - 8; k < i && !r[k]; k++) { } if (k == i) bad("not enough bytes"); }
	else if (k < 48) { float v[4]; opname = "snap"; HIT(SNAP); for (i = 0; i < 4; i++) v[i] = (rn(200001) - 100000) / (rn(2) ? 2.0f : 64.0f); CALL(Sys_SnapVector)(v); for (i = 0; i < 4; i++) tf("%g", v[i]); }
	else if (k < 50) { opname = "user"; HIT(USER); tf("%s", CALL(Sys_GetCurrentUser)()); tf("%d", CALL(Sys_LowPhysicalMemory)()); CALL(Sys_ShowConsole)(0, 0); CALL(InitSig)(); tf("%s", CALL(do_dlerror)()); }
	else if (k < 56) { lines(0); }
	else if (k < 68) { int n = 1 + rn(12); opname = "event"; while (n--) event(); }
	else if (k < 73) { int n = rn(8) ? 1 + rn(5) : 260 + rn(40); opname = "queue"; while (n--) { void *q = rn(3) ? 0 : Z_Malloc(9); if (q) memset(q, 'q', 8); CALL(Sys_QueEvent)(1 + rn(9999), q ? SE_CONSOLE : 1 + rn(4), rnd(), rnd(), q ? 9 : 0, q); } }
	else if (k < 77) { int n = rn(5) ? rn(90) : rn(2500); opname = "print"; HIT(PRINT); for (i = 0; i < n; i++) b[i] = "abc ^1\xe4\n"[rn(8)]; b[n] = 0; CALL(Sys_Print)(b); }
	else if (k < 83) { char *s; int had = live[side]; opname = "clipboard"; opened = locked = 0; s = CALL(Sys_GetClipboardData)(); if (s) { HIT(CLIP); tf("text '%s'", s); Z_Free(s); } else HIT(NOCLIP); if (live[side] != had) bad("memory not freed"); if (opened || locked) bad("the clipboard left open"); }
	else if (k < 91) { if (rn(12) == 0) { opname = "module"; HIT(UNLOADNULL); CALL(Sys_UnloadDll)(0); } else dll(); }
	else if (k < 93) { char *e; opname = "environment"; HIT(ENV); i = rn(3); CALL(Sys_SetEnv)("SW_TEST", i == 0 ? 0 : i == 1 ? "" : "value"); e = getenv("SW_TEST"); tf("%s", e ? e : "(none)"); _putenv_s("SW_TEST", "before"); }
	else if (k < 94) { opname = "quit"; HIT(QUIT); CALL(Sys_Quit)(); }
	else if (k < 95) { opname = "exit"; HIT(EXITED); CALL(Sys_Exit)(rn(5)); }
	else if (k < 97) { int n = rn(3) ? rn(50) : 1400; opname = "error"; HIT(ERROR); memset(b, 'e', n); b[n] = 0; strcpy(detail, "value"); if (side) { char s[1024]; snprintf(s, sizeof(s), "%s %s %d", detail, b, 5); Sys_ErrorMessage(s); } else ref_Sys_Error("%s %s %d", detail, b, 5); }
	else if (k < 99) start(0);
	else { opname = "Sys_Init"; HIT(INIT); CALL(Sys_Init)(); CALL(Sys_BeginStreamedFile)(1, 2); tf("%d", CALL(Sys_StreamedRead)(b, 2, rn(90), 3)); CALL(Sys_EndStreamedFile)(1); CALL(Sys_BeginProfiling)(); tf("%d", CALL(Sys_DetectAltivec)()); }
}

/* one clock runs as far ahead of the other as it was started before it */
static int clocks(char *why, int len) {
	static int ahead, started; int a, b, c, i; side = 0; if (!started) { started = 1; a = ref_Sys_Milliseconds(); b = Sys_Milliseconds(); if (a || b) { snprintf(why, len, "the first times are %d and %d", a, b); return 1; } for (i = 0; i < 200; i++) { a = ref_Sys_Milliseconds() - Sys_Milliseconds(); if (!i || a < ahead) ahead = a; } }
	for (i = 0; i < 3; i++) { a = ref_Sys_Milliseconds(); b = Sys_Milliseconds() + ahead; c = ref_Sys_Milliseconds(); HIT(CLOCK); if (b < a - 1 || c + 1 < b) { snprintf(why, len, "the time is %d between %d and %d", b, a, c); return 1; } Sleep(2); }
	return 0;
}
static int out[2]; static long outat[2];
static void look(void) { static char b[70000]; int n; fflush(stderr); _lseek(out[side], outat[side], SEEK_SET); n = _read(out[side], b, sizeof(b)); if (n > 0) { th(b, n); outat[side] += n; if (verbose > 2) fprintf(elog, "  %d %016llx printed %d\n", side, hash[side], n); } _lseek(out[side], 0, SEEK_END); }

int sw_run(unsigned s, int nops, int verb, int last, const char *const *paths, char *why, int whylen) {
	static int begun; int i, failed = 0, many = s % 20 == 1; unsigned long long keep; char tmp[200]; static char full[3][600];
	verbose = verb; wrong[0] = 0;
	if (!begun) {
		setvbuf(stderr, 0, _IONBF, 0); SetHandleInformation((HANDLE)_get_osfhandle(2), HANDLE_FLAG_PROTECT_FROM_CLOSE, HANDLE_FLAG_PROTECT_FROM_CLOSE); elog = _fdopen(_dup(2), "w"); for (i = 0; i < 3; i++) { if (!GetFullPathNameA(paths[i], 600, full[i], 0)) return 1; dlls[i] = full[i]; }
		for (i = 0; i < 2; i++) { char p[400]; GetTempPathA(200, tmp); snprintf(p, sizeof(p), "%surt-win-out-%lu-%d", tmp, GetCurrentProcessId(), i); out[i] = _open(p, _O_CREAT | _O_TRUNC | _O_RDWR | _O_TEMPORARY | _O_BINARY, _S_IREAD | _S_IWRITE); if (out[i] < 0 || !CreatePipe(&in[i], &feed[i], 0, 1 << 16)) { snprintf(why, whylen, "no file or pipe for the test"); return 1; } }
	}
	GetTempPathA(200, tmp); snprintf(root, sizeof(root), "%surt-win-%lu-%u", tmp, GetCurrentProcessId(), s); wipe(root); /* (a run that was killed may have left it) */ if (_mkdir(root)) { snprintf(why, whylen, "no directory for the test, %s", root); return 1; }
	seed(s); tree(many); failed = clocks(why, whylen); live[0] = live[1] = 0; if (rn(3) == 0) { HIT(WRAP); ref_wrap(0x7fffffff - rn(60)); } { int keepfd = _dup(2);
	for (i = 0; i < nops && !failed; i++) {
		unsigned os = rnd(); keep = rs; serial++;
		for (side = 0; side < 2; side++) { if (verbose < 4) _dup2(out[side], 2); hash[side] = 1; seed(os); if (setjmp(jb) == 0) { if (last && i == nops - 1) lines(1); else op(!begun, begun && many && i < 5); } look(); if (verbose > 1 && !side) { fprintf(elog, "op %d: %s\n", i, opname); fflush(elog); } }
		side = 0; HIT(OPS); rs = keep; begun = 1;
		if (wrong[0]) { snprintf(why, whylen, "%s: %s", opname, wrong); failed = 1; } else if (hash[0] != hash[1]) { snprintf(why, whylen, "%s: the calls, output or results differ", opname); failed = 1; }
	}
	for (side = 0; side < 2; side++) none(); side = 0; _dup2(keepfd, 2); _close(keepfd); }
	_chdir("\\"); wipe(root); return failed ? i + !i : 0;
}
