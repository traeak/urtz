/* The engine around src/sys/unix_main.zig, terminal.zig and events.zig (side 1)
 * and the C they replace (side 0, ref_*).  Each scenario is a process of its
 * own, with a terminal (a pty), a pipe or a file as stdin for either side, and
 * a file as its stdout and stderr; what ends the process is done in one more.
 * The trace of a side is a hash of all that it calls, returns and prints, and
 * of the state it leaves the terminal in. */
#define _GNU_SOURCE 1
#include <errno.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <ftw.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"

typedef intptr_t (*entry_t)(int, ...); typedef intptr_t (*calls_t)(intptr_t, ...);
#define DECL(ret, name, par) ret ref_##name par; ret name par
DECL(void, Sys_Init, (void)); DECL(void, Sys_Quit, (void)); DECL(void, Sys_Exit, (int)); DECL(void, Sys_Print, (const char *)); DECL(void, Sys_SetEnv, (const char *, const char *)); DECL(char *, Sys_GetClipboardData, (void));
DECL(void *, Sys_LoadDll, (const char *, char *, entry_t *, calls_t)); DECL(void, Sys_UnloadDll, (void *)); DECL(void, Sys_QueEvent, (int, sysEventType_t, int, int, int, void *)); DECL(sysEvent_t, Sys_GetEvent, (void));
DECL(qboolean, Sys_LowPhysicalMemory, (void)); DECL(qboolean, Sys_DetectAltivec, (void)); DECL(int, Sys_StreamedRead, (void *, int, int, fileHandle_t)); DECL(void, Sys_BeginStreamedFile, (fileHandle_t, int)); DECL(void, Sys_EndStreamedFile, (fileHandle_t)); DECL(void, Sys_BeginProfiling, (void));
void ref_Sys_Error(const char *, ...), Sys_ErrorMessage(const char *), ref_Sys_ConsoleInputInit(void), um_init(void); int ref_main(int, char **), Sys_Main(int, char **); char *ref_Sys_StripAppBundle(char *); void um_strip(const char *, char *);
extern int ref_eventHead, ref_eventTail;
#define CALL(f) (side ? f : ref_##f)

#define STATS(X) X(OPS, "operations") X(TTY, "terminals") X(PIPE, "pipes") X(AFILE, "files") X(NOTTYCON, "ttycon 0") X(LINE, "lines") X(KEYS, "keys typed") X(UP, "up and down") X(TAB, "completed") X(BACK, "erased") X(FULLLINE, "full lines") X(ODDKEY, "unknown sequences") X(LONGPIPE, "much through a pipe") X(LONGLINE, "lines too long") \
 X(HALF, "lines in parts") X(END, "the end of stdin") X(GONE, "terminal gone") X(HUNGUP, "terminal hung up") X(CHANGED, "ttycon changed") X(NONE, "no event") X(EVENTS, "events") X(PACKET, "packets") X(OVER, "overflows") X(WRAP, "indices near their end") X(PRINT, "prints") X(COLOR, "prints in colour") X(LONGPRINT, "long prints") X(NOWRITE, "prints that fail") \
 X(CLIP, "clipboards") X(NOCLIP, "no clipboard") X(DLL, "modules loaded") X(NODLL, "no module") X(BADDLL, "incomplete modules") X(UNLOADNULL, "no module unloaded") X(ENV, "environment") X(QUIT, "quits") X(EXITED, "exits") X(ERROR, "errors") X(MAIN, "starts") X(VERSION, "versions") X(FRAMES, "frames") X(BUNDLE, "bundles") X(INIT, "Sys_Init") X(STREAM, "streamed")
#define X(id, text) ST_##id,
enum { STATS(X) NSTATS };
#undef X
#define X(id, text) text,
static const char *stat_names[] = { STATS(X) 0 };
#undef X
int um_stats[160];	/* (as unix_main_test.zig has it) */
const char *um_stat_name(int i) { return i < NSTATS ? stat_names[i] : 0; }
/* what the processes of a scenario share */
static struct { unsigned long long hash[2]; int stats[NSTATS], at; char wrong[300], opname[40]; } *sh;
static int side, verbose, logfd;
#define HIT(id) do { if (!side) sh->stats[ST_##id]++; } while (0)

static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 16); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }
static void seed(unsigned s) { int i; rs = 0x9e3779b97f4a7c15ull * (s + 1ull) | 1; for (i = 0; i < 8; i++) rnd(); }
static void th(const void *p, size_t n) { const unsigned char *b = p; unsigned long long h = sh->hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; sh->hash[side] = h; }
static void tf(const char *fmt, ...) { static char b[30000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); th(b, strlen(b) + 1); if (verbose > 2) dprintf(logfd, "  %d %016llx %.400s\n", side, sh->hash[side], b); }
static void bad(const char *what) { if (!sh->wrong[0]) snprintf(sh->wrong, sizeof(sh->wrong), "side %d: %s", side, what); }

/* ---- the engine -------------------------------------------------------------------- */
static jmp_buf jb; static int live[2], now[2], frames;
static struct { cvar_t c; char name[32], str[300]; } cv[2][10]; static int ncv[2];
static int findcv(const char *n) { int i; for (i = 0; i < ncv[side]; i++) if (!strcmp(cv[side][i].name, n)) return i; return -1; }
static void setcv(const char *n, const char *v) { int i = findcv(n); if (i < 0) { i = ncv[side]++; Q_strncpyz(cv[side][i].name, n, 32); } Q_strncpyz(cv[side][i].str, v, 300); cv[side][i].c.string = cv[side][i].str; cv[side][i].c.value = atof(v); cv[side][i].c.integer = atoi(v); }
cvar_t *Cvar_Get(const char *n, const char *v, int flags) { tf("Cvar_Get %s %s %d", n, v, flags); if (findcv(n) < 0) setcv(n, v); return &cv[side][findcv(n)].c; }
void Cvar_Set(const char *n, const char *v) { tf("Cvar_Set %s %s", n, v); setcv(n, v); }
char *Cvar_VariableString(const char *n) { int i = findcv(n); tf("Cvar_VariableString %s", n); return i < 0 ? "" : cv[side][i].str; }
static cvar_t dedicated; cvar_t *com_dedicated = &dedicated;
#ifdef DEDICATED
const int com_dedicatedBuild = 1;
#else
const int com_dedicatedBuild = 0;
#endif
const char sys_buildTime[64] = __DATE__ " " __TIME__; const char *const sys_defaultBasedir = 0;
void QDECL Com_Printf(const char *fmt, ...) { char b[9000], *p; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); if ((p = strstr(b, "** at "))) *p = 0; if (strstr(b, "overflow")) HIT(OVER); if (strstr(b, "completely")) HIT(NODLL); if (strstr(b, "dlsym")) HIT(BADDLL); tf("print %s", b); }
void QDECL Com_DPrintf(const char *fmt, ...) { char b[9000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); HIT(ODDKEY); tf("dprint %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) { char b[9000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); if (strstr(b, "dlsym")) HIT(BADDLL); tf("error %d %s", code, b); longjmp(jb, 1); }
void *Z_Malloc(int size) { void *p = malloc(size); tf("Z_Malloc %d", size); live[side]++; memset(p, 0, size); return p; }
void Z_Free(void *p) { if (!p) bad("freed nothing"); live[side]--; free(p); }
int Sys_Milliseconds(void) { return ++now[side]; }
char *Sys_GetCurrentUser(void) { return "me"; }
static char cdp[2][5000]; void Sys_SetDefaultCDPath(const char *p) { tf("cd path %s", p); Q_strncpyz(cdp[side], p, 5000); } char *Sys_DefaultCDPath(void) { return cdp[side]; }
void Sys_SetDefaultInstallPath(const char *p) { tf("install path %s", p); }
void Field_Clear(field_t *f) { tf("Field_Clear"); memset(f->buffer, 0, MAX_EDIT_LINE); f->cursor = f->scroll = 0; }
void Field_AutoComplete(field_t *f) { HIT(TAB); tf("complete %s %d", f->buffer, f->cursor); if (rn(3) == 0) { Q_strncpyz(f->buffer, "\\a completed line ", MAX_EDIT_LINE); f->cursor = 18 - rn(3); } else if (rn(3) == 0) { memset(f->buffer, 0, MAX_EDIT_LINE); f->cursor = 0; } if (rn(2)) CALL(Sys_Print)("what\nthere is\n"); }
void CL_Shutdown(void) { tf("CL_Shutdown"); } void IN_Init(void) { tf("IN_Init"); } void IN_Shutdown(void) { tf("IN_Shutdown"); } void InitSig(void) { tf("InitSig"); }
void NET_Init(void) { tf("NET_Init"); }
void Com_Init(char *line) { tf("Com_Init %s", line); }
void Plat_FrameSleep(void) { tf("sleep"); }
void Sys_FrameSleep(void) {
#ifndef DEDICATED
	Plat_FrameSleep();
#endif
}
void Cmd_AddCommand(const char *n, xcommand_t f) { tf("command %s", n); f(); }
int FS_Read(void *p, int n, fileHandle_t f) { tf("FS_Read %d %d", n, f); memset(p, 1, n); return n - 1; }
int FS_Seek(fileHandle_t f, long o, int w) { return 0; } /* (Sys_StreamSeek: nothing calls it) */
void MSG_Init(msg_t *m, byte *d, int n) { memset(m, 0, sizeof(*m)); m->data = d; m->maxsize = n; tf("MSG_Init %d", n); }
void Sys_SendKeyEvents(void) { tf("keys"); if (rn(4) == 0) CALL(Sys_QueEvent)(0, SE_KEY, 'a' + rn(9), rn(2), 0, 0); }
void IN_Frame(void) { tf("IN_Frame"); if (rn(5) == 0) CALL(Sys_QueEvent)(5 + rn(99), SE_MOUSE, rn(9), rn(9), 0, 0); }
qboolean Sys_GetPacket(netadr_t *a, msg_t *m) { int i; tf("packet?"); if (rn(3)) return qfalse; HIT(PACKET); memset(a, 0, sizeof(*a)); a->type = NA_IP; a->port = rnd(); m->cursize = rn(4) ? rn(60) : rn(MAX_MSGLEN); for (i = 0; i < m->cursize; i++) m->data[i] = i * 7; return qtrue; }
static char dirs[4][300]; char *Sys_Cwd(void) { tf("Sys_Cwd"); return dirs[0]; }
char *FS_BuildOSPath(const char *b, const char *g, const char *n) { static char p[2][5000]; tf("path %s %s %s", b, g, n); snprintf(p[side], 5000, "%s/%s/%s", b, g, n); return p[side]; }
int sim_access(const char *p, int how) { tf("access %s %d", p, how); return rn(2) ? 0 : -1; }
static FILE *memfile(const char *s, int n) { int fd = memfd_create("um", 0); if (fd < 0 || write(fd, s, n) != n) abort(); lseek(fd, 0, SEEK_SET); return fdopen(fd, "r"); }
static int popened; FILE *sim_popen(const char *c, const char *m) { static char b[2600]; int i, n = rn(6) ? rn(60) : rn(2500); tf("popen %s %s", c, m); if (rn(6) == 0) return 0; for (i = 0; i < n; i++) b[i] = "abc ^1\t\xe4\n\r\b"[rn(n > 100 ? 9 : 12)]; popened++; return memfile(b, n); }
int sim_pclose(FILE *f) { tf("pclose"); popened--; return fclose(f); }

/* ---- stdin ----------------------------------------------------------------------------- */
static int in[2], far[2], out[2], fds[2], kind, started, gone, changed; static off_t outat[2];	/* kind: 0 a terminal, 1 a pipe, 2 a file */
static void swap(void) { dup2(in[side], 0); dup2(out[side], 1); dup2(out[side], 2); }
static int waiting(void) { int n = 0; ioctl(in[side], FIONREAD, &n); return n; }
static void drain(void) { static char b[4096]; if (kind == 0 && !gone) while (read(far[side], b, sizeof(b)) > 0); }
static void feed(const char *b, int n) { int had = waiting(), i; if (gone || kind == 2 || !n || had + n > 3000) return; if ((i = write(far[side], b, n)) != n) { char e[90]; snprintf(e, 90, "the test can't write: %d of %d, %s", i, n, strerror(errno)); bad(e); } for (i = 0; waiting() != had + n; i++) { if (i > 100000) { bad("the test's keys don't come"); break; } usleep(20); } drain(); }
static void openin(void) {
	char b[3000]; int p[2], i, n, hash = rn(3) == 0; /* (# erases, on some terminals) */
	for (side = 0; side < 2; side++) {
		if (kind == 0) { if ((far[side] = posix_openpt(O_RDWR | O_NOCTTY | O_NONBLOCK)) < 0 || grantpt(far[side]) || unlockpt(far[side]) || (in[side] = open(ptsname(far[side]), O_RDWR | O_NOCTTY)) < 0) abort(); if (hash) { struct termios t; tcgetattr(in[side], &t); t.c_cc[VERASE] = '#'; tcsetattr(in[side], TCSANOW, &t); } }
		else if (kind == 1) { if (pipe(p)) abort(); in[side] = p[0]; far[side] = p[1]; }
		else { unsigned long long keep = rs; n = rn(3000); for (i = 0; i < n; i++) b[i] = rn(30) ? 'a' + rn(26) : '\n'; in[side] = dup(fileno(memfile(b, n))); far[side] = -1; if (!side) rs = keep; }
		if ((out[side] = memfd_create("out", 0)) < 0) abort(); fcntl(out[side], F_SETFL, O_APPEND); outat[side] = 0;
	}
	side = 0;
}
/* what it printed, and the state of stdin */
static void look(void) {
	static char b[70000]; ssize_t n; struct termios t; off_t end = lseek(out[side], 0, SEEK_END); n = end - outat[side]; if (n > (ssize_t)sizeof(b)) { bad("much printed"); n = sizeof(b); }
	if (n > 0) { if (pread(out[side], b, n, outat[side]) != n) abort(); th(b, n); if (verbose > 2) dprintf(logfd, "  %d %016llx printed %d: %.*s\n", side, sh->hash[side], (int)n, (int)(n > 200 ? 200 : n), b); } outat[side] = end;
	tf("flags %x", fcntl(0, F_GETFL)); if (kind == 0 && !tcgetattr(0, &t)) { tf("terminal %x %x %x %x", t.c_iflag, t.c_oflag, t.c_cflag, t.c_lflag); th(t.c_cc, sizeof(t.c_cc)); }
}

/* ---- operations --------------------------------------------------------------------------- */
static const char *exename;
static void keys(void) {
	char b[2000]; int i, n = 0, want = 1 + rn(14);
	if (kind == 0 && started == 1 && !changed) for (i = 0; i < want; i++) {
		int k = rn(40); HIT(KEYS);
		if (k < 20) b[n++] = "abc /\\x1_"[rn(9)]; else if (k < 23) { b[n++] = "\177\b#"[rn(3)]; HIT(BACK); } else if (k < 27) { b[n++] = '\n'; HIT(LINE); } else if (k < 28) b[n++] = '\t';
		else if (k < 33) { b[n++] = 27; b[n++] = rn(3) ? '[' : 'O'; b[n++] = "AB"[rn(2)]; HIT(UP); if (rn(3)) i = want; } else if (k < 34) { b[n++] = 27; b[n++] = '['; b[n++] = "CD5H"[rn(4)]; } else if (k < 35) { b[n++] = 27; i = want; } else if (k < 36) { b[n++] = 27; b[n++] = rn(2) ? '[' : 'x'; i = want; }
		else if (k < 37) { b[n++] = 0xc3; b[n++] = 0xa4; } else if (k < 38) b[n++] = "\1\2\4\5\0\r"[rn(6)]; else if (k < 39) { int j, m = 240 + rn(40); for (j = 0; j < m; j++) b[n++] = 'l'; HIT(FULLLINE); i = want; } else b[n++] = 'z';
	}
	else if (kind == 0) { n = rn(60); for (i = 0; i < n; i++) b[i] = rn(12) ? 'a' + rn(26) : '\n'; b[n++] = '\n'; }
	else { n = rn(4) ? rn(80) : rn(1900); if (n > 300) HIT(LONGPIPE); { int often = rn(6) ? 20 : 5000; if (often > 99 && n > 1100) HIT(LONGLINE); for (i = 0; i < n; i++) b[i] = rn(often) ? 'a' + rn(26) : '\n'; } if (n && b[n - 1] != '\n') HIT(HALF); }
	feed(b, n);
}
static void event(void) {
	sysEvent_t e = CALL(Sys_GetEvent)(); tf("event %d %d %d %d %d", e.evTime, e.evType, e.evValue, e.evValue2, e.evPtrLength); if (e.evType == SE_NONE) HIT(NONE); else HIT(EVENTS);
	if (e.evPtr) { if (e.evType == SE_CONSOLE) { HIT(LINE); tf("line '%s'", (char *)e.evPtr); if ((int)strlen(e.evPtr) + 1 != e.evPtrLength) bad("the length of a line"); } else th(e.evPtr, e.evPtrLength); Z_Free(e.evPtr); }
}
static const char *dlls[3]; static intptr_t syscalls(intptr_t a, ...) { tf("syscall %ld", (long)a); return 1; }
static void dll(void) {
	char q[MAX_QPATH + 8], n[8]; void *h; entry_t e = 0; sprintf(n, "mod%d", rn(5)); memset(q, 0x55, sizeof(q));
	h = CALL(Sys_LoadDll)(n, q, &e, syscalls); tf("%d %s", !!h, q); if (q[MAX_QPATH] != 0x55) bad("a path too long");
	if (h) { int i, m = 0; HIT(DLL); tf("vmMain %ld", (long)e(3, 4)); CALL(Sys_UnloadDll)(h); { void *l = dlopen(dlls[0], RTLD_NOW | RTLD_NOLOAD); if (l) { m++; dlclose(l); } } /* (an incomplete one stays after Com_Error, in a debug build) */ if (m) bad("still loaded"); }
}
static void print(void) {
	static char b[MAXPRINTMSG]; int i, n = rn(5) ? rn(90) : MAXPRINTMSG - 1 - rn(3), often = rn(8) ? 8 : 1; HIT(PRINT); if (n > 999) HIT(LONGPRINT); if (atoi(Cvar_VariableString("ttycon_ansicolor")) && kind == 0 && started == 1) HIT(COLOR);
	for (i = 0; i < n; i++) b[i] = rn(often) ? "abc def\xe4"[rn(8)] : often == 1 && n > 999 ? '\n' : "^^^01234567x9\n"[rn(14)]; b[n] = 0; if (rn(12) == 0) { int fd = open("/dev/full", O_WRONLY); HIT(NOWRITE); dup2(fd, 1); dup2(fd, 2); close(fd); } CALL(Sys_Print)(b); swap();
}
static void ending(void) {
	int k = rn(10), st; pid_t pid; struct termios t; int fl = fcntl(0, F_GETFL), tty = tcgetattr(0, &t) == 0;
	if (k < 2) HIT(QUIT); else if (k < 4) HIT(EXITED); else if (k < 6) HIT(ERROR); else if (k < 9) HIT(MAIN); else HIT(VERSION);
	if (!(pid = fork())) {
		alarm(20); if (setjmp(jb)) _exit(98);
		if (k < 2) CALL(Sys_Quit)(); else if (k < 4) CALL(Sys_Exit)(rn(5));
		else if (k < 6) { char b[1500]; int n = rn(3) ? rn(50) : 1400; memset(b, 'e', n); b[n] = 0; if (side) { char s[1024]; snprintf(s, sizeof(s), "%s %d", b, 5); Sys_ErrorMessage(s); } else ref_Sys_Error("%s %d", b, 5); }
		else { char *argv[6] = { (char *)exename, "+set", "a", "", "\"b c\"", 0 }; int argc = 1 + rn(5); if (k == 9) { argc = 2 + !rn(4); argv[1] = rn(2) ? "-v" : "--version"; } argv[argc] = 0; /* (with nothing queued before, as the C forgets that) */ for (;;) { sysEvent_t e = CALL(Sys_GetEvent)(); if (e.evType == SE_NONE) break; if (e.evPtr) Z_Free(e.evPtr); } frames = 0; if (side) Sys_Main(argc, argv); else ref_main(argc, argv); }
		_exit(99);
	}
	waitpid(pid, &st, 0); tf("status %x", st); if (st == 99 << 8 || WIFSIGNALED(st)) bad(WIFSIGNALED(st) ? "killed while ending" : "it came back"); look();
	if (fcntl(0, F_GETFL) & O_NONBLOCK) bad("stdin left without waiting");
	fcntl(0, F_SETFL, fl); if (tty) tcsetattr(0, TCSANOW, &t);
}
/* (what our Sys_Main asks before each frame, and the C had no need to) */
static int asked; void Sys_EndIfAsked(void) { asked++; }
void Com_Frame(void) { if (side && asked != frames + 1) _exit(97); tf("frame"); HIT(FRAMES); if (++frames <= 3) event(); else CALL(Sys_Quit)(); }
static void init(void) {
	signal(SIGTTIN, SIG_DFL); signal(SIGTTOU, SIG_DFL); if (side) um_init(); else ref_Sys_ConsoleInputInit();
	tf("background %d %d", signal(SIGTTIN, SIG_IGN) == SIG_IGN, signal(SIGTTOU, SIG_IGN) == SIG_IGN); fcntl(0, F_SETFL, fcntl(0, F_GETFL) | O_NONBLOCK);
}
#define NAME(n) do { if (!side) strcpy(sh->opname, n); } while (0)
static void op(int first) {
	int k = rn(100), i;
	if (first) { NAME("init"); if (kind == 0) HIT(TTY); else if (kind == 1) HIT(PIPE); else HIT(AFILE); if (!atoi(Cvar_VariableString("ttycon"))) HIT(NOTTYCON); init(); }
	else if (k < 22 && started) { NAME("keys"); keys(); }
	else if (k < 60) { int n = 1 + rn(12); NAME("event"); if (kind == 0 && started && waiting() > 200 && rn(2)) n = 300; if (started) while (n--) event(); }
	else if (k < 66) { int n = rn(8) ? 1 + rn(5) : 260 + rn(40); NAME("queue"); while (n--) { void *p = rn(3) ? 0 : Z_Malloc(9); if (p) memset(p, 'q', 8); CALL(Sys_QueEvent)(rn(2) ? 0 : rnd(), p ? SE_CONSOLE : 1 + rn(4), rnd(), rnd(), p ? 9 : 0, p); } }
	else if (k < 76) { NAME("print"); print(); }
	else if (k < 81) { char *s; int had = live[side]; NAME("clipboard"); popened = 0; s = CALL(Sys_GetClipboardData)(); if (s) { HIT(CLIP); tf("text '%s'", s); Z_Free(s); } else HIT(NOCLIP); if (live[side] != had) bad("memory not freed"); if (popened) bad("a pipe left open"); }
	else if (k < 88) { NAME("module"); if (rn(12) == 0) { HIT(UNLOADNULL); CALL(Sys_UnloadDll)(0); } else dll(); }
	else if (k < 90) { char *e; NAME("environment"); HIT(ENV); i = rn(3); CALL(Sys_SetEnv)("UM_TEST", i == 0 ? 0 : i == 1 ? "" : "value"); e = getenv("UM_TEST"); tf("%s", e ? e : "(none)"); setenv("UM_TEST", "before", 1); }
	else if (k < 96) { NAME("ending"); ending(); }
	else if (k < 97) { char b[200]; NAME("Sys_Init"); HIT(INIT); CALL(Sys_Init)(); HIT(STREAM); CALL(Sys_BeginStreamedFile)(1, 2); tf("%d", CALL(Sys_StreamedRead)(b, 2, rn(90), 3)); CALL(Sys_EndStreamedFile)(1); CALL(Sys_BeginProfiling)(); tf("%d %d", CALL(Sys_LowPhysicalMemory)(), CALL(Sys_DetectAltivec)()); }
	else if (k < 98) {
		static const char *const ds[] = { "/Applications/Quake3-UrT.app/Contents/MacOS", "/a/Quake3-UrT.app/Contents/MacOS/", "/Quake3-UrT.app/Contents/MacOS", "Quake3-UrT.app/Contents/MacOS", "Contents/MacOS", "MacOS", "/opt/urt", "/opt/Contents/MacOS", "/x.app/contents/MacOS", ".", "/", "/a/b.app.old/Contents/MacOS", "/a.app/Resources/MacOS" };
		char b[300], r[300]; NAME("bundle"); HIT(BUNDLE); strcpy(b, ds[rn(13)]); if (side) { um_strip(b, r); tf("%s", r); } else tf("%s", ref_Sys_StripAppBundle(b)); }
	else if (k < 99) { NAME("ttycon"); if (started && kind == 0 && !gone) { HIT(CHANGED); setcv("ttycon", rn(2) ? "0" : "1"); } }
	else if (started && !gone && rn(2)) {
		NAME("gone");
		if (kind == 0 && rn(2)) { HIT(HUNGUP); close(far[side]); }
		else if (kind == 0) { static const char *const last[] = { "ab\x1b", "\x1b[", "\x1b[A", "x\x1b[Byz", "\x1bq" , "\x01" }; const char *s = last[rn(6)]; HIT(GONE); in[side] = dup(fileno(memfile(s, strlen(s)))); swap(); close(far[side]); }
		else if (kind == 1) { HIT(END); close(far[side]); }
		if (side) gone = 1;
	}
	if (first && side) started = 1;
}

static int rm1(const char *p, const struct stat *st, int t, struct FTW *f) { remove(p); return 0; }
static void scenario(unsigned s, int nops, const char *root) {
	int i, j, at; char p[900];
	seed(s); kind = rn(8) < 4 ? 0 : rn(5) ? 1 : 2; dedicated.value = rn(5) != 0; started = gone = 0; at = rn(6);
	for (i = 0; i < 4; i++) { static const char *const n[] = { "cwd", "home", "base", "a directory with a very long name, past what fqpath holds" }; snprintf(dirs[i], 300, "%s/%s", root, n[i]); mkdir(dirs[i], 0755); snprintf(p, sizeof(p), "%s/game", dirs[i]); mkdir(p, 0755);
		for (j = 0; j < 10; j++) { int k = rn(14); snprintf(p, sizeof(p), "%s/game/mod%d%s" ARCH_STRING DLL_EXT, dirs[i], j % 5, j < 5 ? "." : ""); if (k < 3) { if (symlink(dlls[k ? 0 : 1 + rn(2)], p)) abort(); } else if (k == 3) { int fd = open(p, O_CREAT | O_WRONLY, 0644); if (write(fd, "junk", 4) != 4) abort(); close(fd); } } }
	j = rn(6) ? 1 : 0; i = rn(2);
	for (side = 0; side < 2; side++) { setcv("fs_homepath", dirs[1]); setcv("fs_basepath", dirs[2]); setcv("fs_cdpath", dirs[3]); setcv("fs_game", "game"); setcv("ttycon", j ? "1" : "0"); setcv("ttycon_ansicolor", i ? "1" : "0"); }
	side = 0; changed = !j; if (rn(3) == 0) { HIT(WRAP); ref_eventHead = ref_eventTail = 0x7fffffff - rn(60); } openin();
	for (i = 0; i < nops; i++) {
		unsigned os = rnd(); unsigned long long keep = rs; sh->at = i + 1; alarm(30);
		for (side = 0; side < 2; side++) { seed(os); swap(); sh->hash[side] = 1; if (setjmp(jb) == 0) op(i == at); look(); if (verbose > 1 && !side) dprintf(logfd, "op %d: %s\n", i, sh->opname); }
		side = 0; rs = keep; HIT(OPS);
		if (sh->wrong[0] || sh->hash[0] != sh->hash[1]) _exit(1);
	}
	_exit(0);
}

int um_run(unsigned s, int nops, int verb, const char *const *paths, char *why, int whylen) {
	char root[300]; const char *tmp = getenv("TMPDIR"); int st, i; pid_t pid; static char exe[300];
	if (!tmp || strlen(tmp) > 200) tmp = "/tmp"; verbose = verb; for (i = 0; i < 3; i++) if (!dlls[i] && !(dlls[i] = realpath(paths[i], 0))) { snprintf(why, whylen, "no module %s", paths[i]); return 1; }
	if (!sh) { sh = mmap(0, sizeof(*sh), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0); logfd = fcntl(2, F_DUPFD, 200); strcpy(exe, "/some/where/urt"); exename = exe; }
	snprintf(root, sizeof(root), "%s/urt-main-XXXXXX", tmp); if (!mkdtemp(root)) { snprintf(why, whylen, "no directory for the test"); return 1; }
	sh->wrong[0] = sh->opname[0] = 0; sh->at = 0; fflush(0);
	if (!(pid = fork())) scenario(s, nops, root);
	waitpid(pid, &st, 0); nftw(root, rm1, 16, FTW_DEPTH | FTW_PHYS); for (i = 0; i < NSTATS; i++) um_stats[i] = sh->stats[i];
	if (st == 0) return 0;
	if (WIFSIGNALED(st)) snprintf(why, whylen, "%s: %s (signal %d)", sh->opname, WTERMSIG(st) == SIGALRM ? "it hangs" : "a crash", WTERMSIG(st));
	else snprintf(why, whylen, "%s: %s", sh->opname, sh->wrong[0] ? sh->wrong : "the calls, output or results differ");
	return sh->at ? sh->at : 1;
}
