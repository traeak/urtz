/* The engine around src/sys/unix.zig (side 1) and the C it replaces (side 0,
 * ref_*), on real directories: each scenario makes a tree of files, links,
 * pipes and sockets in a directory of its own, with the player's HOME in it.
 * Signals are caught in a child process, whose output is compared.  The trace
 * of a side is a hash of all that it calls and returns. */
#define _GNU_SOURCE 1
#include <errno.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <ftw.h>
#include <math.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"

#define DECL(ret, name, par) ret ref_##name par; ret name par
DECL(int, Sys_Milliseconds, (void)); DECL(void, Sys_SnapVector, (float *)); DECL(void, Sys_Mkdir, (const char *)); DECL(qboolean, Sys_RandomBytes, (byte *, int));
DECL(char **, Sys_ListFiles, (const char *, const char *, char *, int *, qboolean)); DECL(void, Sys_FreeFileList, (char **)); DECL(char *, Sys_Cwd, (void));
DECL(void, Sys_SetDefaultCDPath, (const char *)); DECL(char *, Sys_DefaultCDPath, (void)); DECL(void, Sys_SetDefaultInstallPath, (const char *)); DECL(char *, Sys_DefaultInstallPath, (void));
DECL(void, Sys_SetDefaultHomePath, (const char *)); DECL(char *, Sys_DefaultHomePath, (void)); DECL(char *, Sys_GetCurrentUser, (void)); DECL(void, Sys_ShowConsole, (int, qboolean)); DECL(void, InitSig, (void));
#define CALL(f) (side ? f : ref_##f)

#define STATS(X) X(OPS, "operations") X(LIST, "lists") X(NONE, "empty lists") X(NODIR, "lists of no directory") X(EXT, "by extension") X(EXTCASE, "extensions in another case") X(DIRS, "lists of directories") X(FILTER, "filtered lists") X(DEEP, "filtered names from below") \
 X(FULL, "more files than fit") X(FULLFILTER, "more filtered files than fit") X(LONG, "paths too long") X(DANGLING, "links to nothing") X(LOOP, "links to a directory above") X(ODD, "pipes and sockets") X(CWD, "working directories") X(CWDGONE, "working directories that are gone") \
 X(HOME, "homes") X(HOMEMADE, "homes made") X(HOMESET, "homes set") X(NOHOME, "no HOME") X(HOMEBAD, "homes that can't be made") X(INSTALL, "install paths") X(INSTALLCWD, "install paths not set") X(CD, "cd paths") X(MKDIR, "directories made") X(RANDOM, "random bytes") \
 X(SNAP, "vectors") X(CLOCK, "times") X(SIGNAL, "signals") X(TWICE, "signals while ending") X(USER, "users")
#define X(id, text) ST_##id,
enum { STATS(X) NSTATS };
#undef X
#define X(id, text) text,
static const char *stat_names[] = { STATS(X) 0 };
#undef X
int su_stats[160]; /* (as unix_test.zig has it) */
const char *su_stat_name(int i) { return i < NSTATS ? stat_names[i] : 0; }
#define HIT(id) do { if (!side) su_stats[ST_##id]++; } while (0)

static int side, verbose;
static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 16); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }
static void seed(unsigned s) { int i; rs = 0x9e3779b97f4a7c15ull * (s + 1ull) | 1; for (i = 0; i < 8; i++) rnd(); }

static unsigned long long hash[2]; static jmp_buf jb; static char errtext[2][400], wrong[300]; static int live[2], longname;
static void note(const char *s) { const unsigned char *b = (const unsigned char *)s; unsigned long long h = hash[side]; do h = (h ^ *b) * 1099511628211ull; while (*b++); hash[side] = h; if (verbose > 2) fprintf(stderr, "  %d %016llx %.300s\n", side, h, s); }
static void tf(const char *fmt, ...) { static char b[9000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); note(b); }
static void bad(const char *what) { if (!wrong[0]) snprintf(wrong, sizeof(wrong), "side %d: %s", side, what); }
void QDECL Com_Printf(const char *fmt, ...) { char b[9000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); if (strstr(b, "overflow")) longname = 1; tf("print %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) { fprintf(stderr, "Com_Error %s\n", fmt); abort(); }
void QDECL Sys_Error(const char *fmt, ...) { va_list ap; va_start(ap, fmt); vsnprintf(errtext[side], sizeof(errtext[0]), fmt, ap); va_end(ap); longjmp(jb, 1); }
void *Z_Malloc(int size) { void *p = malloc(size); tf("Z_Malloc %d", size); live[side]++; memset(p, 0, size); return p; }
void Z_Free(void *p) { if (!p) bad("freed nothing"); live[side]--; free(p); }
char *CopyString(const char *s) { tf("CopyString %s", s); live[side]++; return strdup(s); }
int Com_FilterPath(char *f, char *n, int cs) { int r = fnmatch(f, n, 0) == 0; tf("Com_FilterPath %s %s %d = %d", f, n, cs, r); return r; }

/* ---- signals, in a child ------------------------------------------------------- */
static int again, hang;
void Sys_EndIfAsked(void);
void CL_Shutdown(void) { if (hang == 1) for (;;) pause(); if (write(1, "CL_Shutdown\n", 12) < 0) _exit(9); if (again == 1) raise(SIGTERM); }
void SV_Shutdown(char *s) { if (write(1, "SV_Shutdown ", 12) < 0 || write(1, s, strlen(s)) < 0) _exit(9); if (again == 2) raise(SIGFPE); }
void Sys_Exit(int code) { _exit(40 + code); }
static void signals(void) {
	static const int sigs[] = { SIGHUP, SIGQUIT, SIGILL, SIGTRAP, SIGABRT, SIGBUS, SIGFPE, SIGSEGV, SIGTERM, SIGUSR1, SIGCHLD, SIGINT }; int p[2], s = sigs[rn(12)], st, n, len = 0; pid_t pid; static char out[600];
	again = rn(3) ? 0 : 1 + rn(2); HIT(SIGNAL); if (again) HIT(TWICE);
	/* (asked twice to end, the C gave up what it was doing) */
	if (again == 1 && (s == SIGHUP || s == SIGQUIT)) again = 0;
	/* (and asked while it dealt with a crash, too) */
	if (again == 1 && s != SIGTERM) again = 2;
	if (pipe(p)) abort(); pid = fork();
	if (!pid) { dup2(p[1], 1); close(p[0]); close(p[1]); signal(SIGINT, SIG_DFL); CALL(InitSig)(); raise(s); if (side) Sys_EndIfAsked(); _exit(77); }
	close(p[1]); while ((n = read(p[0], out + len, sizeof(out) - 1 - len)) > 0) len += n; out[len] = 0; close(p[0]); waitpid(pid, &st, 0);
	tf("signal %d: status %x, %s", s, st, out); if (s != SIGUSR1 && s != SIGCHLD && s != SIGINT && !strstr(out, "Received signal")) bad("nothing said of the signal");
}

/* What the C did not do: whatever hangs, the process ends.  Returns the status,
 * or -1 if it had to be killed. */
extern unsigned sys_endTime;
int su_hang(int sig, int how) {
	int st, i; pid_t pid = fork();
	if (!pid) {
		int fd = open("/dev/null", O_WRONLY); dup2(fd, 1); sys_endTime = 1; InitSig(); hang = how; again = 0;
		raise(sig); if (how == 2) _exit(55); /* back from the handler: it only made a note */
		raise(sig); if (how == 3) for (;;) pause(); /* a frame that doesn't end */
		Sys_EndIfAsked(); _exit(77);
	}
	for (i = 0; i < 600; i++) { if (waitpid(pid, &st, WNOHANG) == pid) return WIFEXITED(st) ? WEXITSTATUS(st) : 1000 + WTERMSIG(st); usleep(10000); }
	kill(pid, SIGKILL); waitpid(pid, &st, 0); return -1;
}

/* ---- the tree ----------------------------------------------------------------------- */
static char base[200], root[204], dirs[40][300]; static int ndirs, nloops, nodd, ndangling, brim;
static void name(char *b) { static const char *const ext[] = { ".pk3", ".PK3", ".cfg", "", ".bsp", "pk3", ".urtdemo", ".Cfg" }; int i, n = rn(30) ? 1 + rn(8) : 60 + rn(150); for (i = 0; i < n; i++) b[i] = "abcXYZ0_ .-"[i ? rn(11) : rn(7)]; strcpy(b + n, ext[rn(8)]); }
static void tree(int many) {
	char b[400], p[900]; int i, k, fd; ndirs = 1; nloops = nodd = ndangling = 0; strcpy(dirs[0], root);
	if (brim) { snprintf(p, sizeof(p), "%s/%0250d", root, 5); if (symlink(".", p)) abort(); nloops++; } /* (16 of them fill MAX_OSPATH to the brim: su_run) */
	for (i = many ? 4200 : 5 + rn(60); i > 0; i--) {
		const char *d = dirs[many ? 0 : rn(ndirs)]; if (many) sprintf(b, "file%d.pk3", i); else name(b); snprintf(p, sizeof(p), "%s/%s", d, b); k = many ? 0 : rn(20);
		if (k < 12) { if ((fd = open(p, O_CREAT | O_EXCL | O_WRONLY, 0644)) >= 0) close(fd); }
		else if (k < 16) { if (ndirs < 40 && strlen(p) < 240 && !mkdir(p, 0755)) strcpy(dirs[ndirs++], p); }
		else if (k == 16) { if (!symlink("nowhere", p)) ndangling++; }
		else if (k == 17) { /* (one, as they multiply, with a long name, so that a path is cut short, at MAX_OSPATH, after 16 of them.  The kernel allows 40, but counts them again when it tries a path again, as it may at any time: with more, what is there would differ from one look to the next.) */
			snprintf(p, sizeof(p), "%s/%0250d", d, 5); if (!nloops && !symlink(rn(2) ? ".." : ".", p)) nloops++; }
		else if (k == 18) { if (!mkfifo(p, 0644)) nodd++; }
		else { struct sockaddr_un a; int s; memset(&a, 0, sizeof(a)); a.sun_family = AF_UNIX; if (strlen(p) < sizeof(a.sun_path)) { strcpy(a.sun_path, p); s = socket(AF_UNIX, SOCK_STREAM, 0); if (s >= 0) { if (!bind(s, (struct sockaddr *)&a, sizeof(a))) nodd++; close(s); } } }
	}
}
static int rm1(const char *p, const struct stat *st, int t, struct FTW *f) { remove(p); return 0; }
static void wipe(const char *p) { nftw(p, rm1, 16, FTW_DEPTH | FTW_PHYS); }

static const char *opname;
static void list(int many) {
	static const char *const exts[] = { ".pk3", "", "/", ".cfg", ".CFG", "pk3", "//", NULL, "a very long extension, longer than any of the names there are in these directories, but for the longest of them all, perhaps" };
	static char *const filters[] = { "*", "*.pk3", "*/*b*", "/*", "*.cfg", "nothing", "[a-c]*", "/?*/*" }; char dir[400]; const char *e = exts[rn(9)]; char *f = rn(3) ? NULL : filters[rn(8)]; int n = -5, i, k, subs = rn(5) == 0; char **l;
	if (many) { e = ".pk3"; f = rn(2) ? "*.pk3" : NULL; subs = 0; }
	opname = "list"; strcpy(dir, dirs[many ? 0 : rn(ndirs)]); if (rn(15) == 0) { strcat(dir, "/not there"); HIT(NODIR); }
	if (brim && rn(3) == 0) { strcpy(dir, root); if (!f) f = filters[rn(8)]; HIT(LONG); }
	i = dup(0); close(i); longname = 0; l = CALL(Sys_ListFiles)(dir, e, f, &n, subs); k = dup(0); close(k); if (i != k) bad("a directory left open"); HIT(LIST); if (longname) bad("a path cut short");
	if (!l != !n) bad("a list of none"); if (!n) HIT(NONE); else if (f) HIT(FILTER); else if (subs || (e && !strcmp(e, "/"))) HIT(DIRS); else if (e && *e) HIT(EXT);
	if (nloops) HIT(LOOP); if (nodd) HIT(ODD); if (ndangling) HIT(DANGLING); if (n == 4095) { if (f) HIT(FULLFILTER); else HIT(FULL); }
	for (i = 0; i < n; i++) { if (!l[i]) { bad("a hole in the list"); break; } note(l[i]); if (f && strchr(l[i] + 1, '/')) HIT(DEEP); if (!f && e && strlen(e) == 4 && strlen(l[i]) >= 4 && strcmp(l[i] + strlen(l[i]) - 4, e)) HIT(EXTCASE); }
	tf("%d files", n); if (l && l[n]) bad("no end of the list"); CALL(Sys_FreeFileList)(l); if (live[side]) bad("memory not freed");
}
static void path(char *b) { int i, n = rn(6) ? rn(40) : 250 + rn(20); for (i = 0; i < n; i++) b[i] = "/abc"[rn(4)]; b[n] = 0; }
static void op(void) {
	int k = rn(100), i; char b[600], p[900]; struct stat st;
	if (k < 35) list(0);
	else if (k < 45) {
		opname = "cwd"; HIT(CWD); if (chdir(dirs[rn(ndirs)])) abort();
		if (rn(3) == 0) { snprintf(p, sizeof(p), "%s/gone", root); mkdir(p, 0755); if (chdir(p)) abort(); rmdir(p); HIT(CWDGONE); }
		tf("cwd %s", CALL(Sys_Cwd)()); if (chdir("/")) abort();
	}
	else if (k < 62) {
		opname = "home"; HIT(HOME); i = rn(8); CALL(Sys_SetDefaultHomePath)("");
		if (i == 0) { path(b); if (*b) HIT(HOMESET); CALL(Sys_SetDefaultHomePath)(b); if (!*b) return; }
		else if (i == 1) { unsetenv("HOME"); HIT(NOHOME); }
		else if (i == 2) { snprintf(p, sizeof(p), "%s/not/there", root); setenv("HOME", p, 1); HIT(HOMEBAD); }
		else if (i == 3) { snprintf(p, sizeof(p), "%s/%0*d", root, 230 + rn(40), 7); setenv("HOME", p, 1); HIT(HOMEBAD); }
		else { setenv("HOME", root, 1); snprintf(p, sizeof(p), "%s/.q3a", root); if (rn(2)) { rmdir(p); HIT(HOMEMADE); } else mkdir(p, 0755); }
		tf("home %s", CALL(Sys_DefaultHomePath)()); if (i > 3) { if (stat(p, &st) || !S_ISDIR(st.st_mode)) bad("no home made"); else tf("mode %o", st.st_mode); }
		tf("again %s", CALL(Sys_DefaultHomePath)());
	}
	else if (k < 70) { opname = "install path"; HIT(INSTALL); path(b); if (!*b || rn(4) == 0) { *b = 0; HIT(INSTALLCWD); } CALL(Sys_SetDefaultInstallPath)(b); tf("%s", CALL(Sys_DefaultInstallPath)()); }
	else if (k < 76) { opname = "cd path"; HIT(CD); path(b); CALL(Sys_SetDefaultCDPath)(b); tf("%s", CALL(Sys_DefaultCDPath)()); }
	else if (k < 80) { opname = "mkdir"; HIT(MKDIR); snprintf(p, sizeof(p), "%s/made", root); rmdir(p); CALL(Sys_Mkdir)(p); if (stat(p, &st)) bad("not made"); else tf("%o", st.st_mode); rmdir(p); }
	else if (k < 84) { byte r[300]; opname = "random"; HIT(RANDOM); i = 8 + rn(250); memset(r, 0, sizeof(r)); tf("%d", CALL(Sys_RandomBytes)(r, i)); for (k = i; k < 300; k++) if (r[k]) bad("too many bytes"); for (k = 0; k < i && !r[k]; k++); if (k == i) bad("no random bytes"); for (k = i - 8; k < i && !r[k]; k++); if (k == i) bad("not enough bytes"); }
	else if (k < 94) { float v[4]; opname = "snap"; HIT(SNAP); for (i = 0; i < 4; i++) v[i] = rn(8) ? (rn(200001) - 100000) / (rn(2) ? 2.0f : 64.0f) : rn(3) ? (float)(rnd() * 1e9) : rn(2) ? NAN : -INFINITY; CALL(Sys_SnapVector)(v); for (i = 0; i < 4; i++) tf("%a", isnan(v[i]) ? 0.5 : v[i]); }
	else if (k < 96) { opname = "user"; HIT(USER); tf("%s", CALL(Sys_GetCurrentUser)()); CALL(Sys_ShowConsole)(rn(3), rn(2)); }
	else { opname = "signal"; signals(); }
}

/* the two clocks started in the same second tell the same time */
static int clocks(char *why, int len) {
	static int started; struct timespec t; int a, b, c, i; side = 0;
	if (!started) {
		for (;;) { clock_gettime(CLOCK_MONOTONIC, &t); if (t.tv_nsec < 500000000) break; usleep(20000); }
		started = 1; a = ref_Sys_Milliseconds(); b = Sys_Milliseconds(); c = (int)(t.tv_nsec / 1000000); if (a < c || b < a || b > 999) { snprintf(why, len, "the first times %d and %d, not %d", a, b, c); return 1; }
	}
	for (i = 0; i < 3; i++) { a = ref_Sys_Milliseconds(); b = Sys_Milliseconds(); c = ref_Sys_Milliseconds(); HIT(CLOCK); if (b < a || c < b) { snprintf(why, len, "the time is %d between %d and %d", b, a, c); return 1; } usleep(1500); }
	return 0;
}

int su_run(unsigned s, int nops, int verb, char *why, int whylen) {
	int i, failed = 0, many = s % 20 == 1; unsigned long long keep; static const char *tmp;
	if (!tmp) { tmp = getenv("TMPDIR"); tmp = tmp && strlen(tmp) <= 60 ? strdup(tmp) : "/tmp"; }
	verbose = verb; wrong[0] = 0; live[0] = live[1] = 0; brim = s % 4 == 2;
	/* (brim: a directory's path and 16 times 251 are MAX_OSPATH - 1, or one less) */
	i = brim ? MAX_OSPATH - 1 - 16 * 251 - (int)(s / 4 % 2) - (int)strlen(tmp) - 17 : 0; snprintf(base, sizeof(base), "%.150s/urt-sys%.*s-XXXXXX", tmp, i, "------------------------------------------------------------------------------"); if (!mkdtemp(base)) { snprintf(why, whylen, "no directory for the test"); return 1; }
	/* (one further down, as ".." of it is listed too) */
	snprintf(root, sizeof(root), "%s/t", base); if (mkdir(root, 0755)) abort();
	umask(022); seed(s); tree(many); failed = clocks(why, whylen);
	for (i = 0; i < nops && !failed; i++) {
		unsigned os = rnd(); keep = rs;
		for (side = 0; side < 2; side++) { hash[side] = 1; errtext[side][0] = 0; seed(os); if (setjmp(jb) == 0) { if (many && i < 4) list(1); else op(); } if (verbose > 1 && !side) fprintf(stderr, "op %d: %s %s\n", i, opname, errtext[0]); }
		side = 0; HIT(OPS); rs = keep;
		if (wrong[0]) { snprintf(why, whylen, "%s: %s", opname, wrong); failed = 1; }
		else if (strcmp(errtext[0], errtext[1])) { snprintf(why, whylen, "%s: error '%s' / '%s'", opname, errtext[0], errtext[1]); failed = 1; }
		else if (hash[0] != hash[1]) { snprintf(why, whylen, "%s: the calls or results differ", opname); failed = 1; }
	}
	if (chdir("/")) abort(); wipe(base); return failed ? i + !i : 0;
}
