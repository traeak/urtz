/* Both file systems (src/qcommon/files_test.zig): side 0 is the C (ref_*),
 * side 1 the Zig.  Each scenario is a process with a folder of its own in the
 * temporary one: a base path with games in it, folders and pk3 files made up at
 * random, and for each side a home path that begins the same.  What both
 * return, print and call must be the same, and at the end what is in the home
 * paths.  An error ends the operation, and the next goes on from there. */
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include <dirent.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif
#include <fcntl.h>
#include <fnmatch.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define APIS(X) X(FS_Initialized) X(FS_InitFilesystem) X(FS_Shutdown) X(FS_ConditionalRestart) X(FS_Restart) X(FS_ListFiles) X(FS_FreeFileList) X(FS_FileExists) \
	X(FS_SV_FileExists) X(FS_BuildOSPath) X(FS_LoadStack) X(FS_GetFileList) X(FS_GetModList) X(FS_FOpenFileWrite) X(FS_filelength) X(FS_SV_FOpenFileWrite) \
	X(FS_FOpenFileAppend) X(FS_SV_FOpenFileRead) X(FS_SV_Rename) X(FS_FOpenFileRead) X(FS_FileIsInPAK) X(FS_Write) X(FS_Read2) X(FS_Read) X(FS_FCloseFile) X(FS_ReadFile) \
	X(FS_ForceFlush) X(FS_FreeFile) X(FS_WriteFile) X(FS_FSeek) X(FS_FTell) X(FS_Flush) X(FS_Printf) X(FS_FOpenFileByMode) X(FS_Seek) X(FS_FilenameCompare) \
	X(FS_GamePureChecksum) X(FS_LoadedPakNames) X(FS_LoadedPakChecksums) X(FS_LoadedPakPureChecksums) X(FS_LoadedPakChecksumsBlob) X(FS_ReferencedPakNames) \
	X(FS_ReferencedPakChecksums) X(FS_ReferencedPakPureChecksums) X(FS_ClearPakReferences) X(FS_PureServerSetReferencedPaks) X(FS_PureServerSetLoadedPaks) \
	X(FS_CheckDirTraversal) X(FS_idPak) X(FS_ComparePaks) X(FS_Rename) X(FS_Remove) X(FS_HomeRemove) X(FS_FilenameCompletion)
qboolean FS_SV_FileExists(const char *file);
#define DECL(n) extern __typeof__(n) ref_##n;
APIS(DECL)
#define FIELD(n) __typeof__(n) *n;
typedef struct { APIS(FIELD) } api_t;
#define REFI(n) ref_##n,
#define ZIGI(n) n,
static const api_t apis[2] = { { APIS(REFI) }, { APIS(ZIGI) } };
static int side, verbose;
#define A (&apis[side])

#define STATS(X) X(OPS, "operations") X(ERR, "errors") X(FOUNDPAK, "read from a pk3") X(FOUNDDIR, "read from a folder") X(NOTFOUND, "not found") X(DAMAGED, "damaged in a pk3") X(REPL, "replacement") \
	X(KEY, "key asked for") X(ISDIR, "folder asked for") X(WRITTEN, "opened to write") X(NOWRITE, "not opened to write") X(RELATIVE, "relative path refused") X(APPENDED, "appended") X(FULL, "no handle free") \
	X(BADHANDLE, "bad handle") X(CLOSEDHANDLE, "handle not open") X(BADLEN, "bad length") X(READZIP, "read in a pk3") X(READFILE, "read in a file") X(WRITEFAIL, "nothing written") X(SEEKZIP, "seek in a pk3") \
	X(SEEKCUR, "seek from here, streamed") X(BADSEEK, "bad seek") X(WHOLE, "whole file") X(NOMEM, "file too big for the memory") X(JWRITE, "config to the journal") X(JREAD, "config from the journal") \
	X(JBAD, "bad length in the journal") X(LIST, "files listed") X(LISTFULL, "more than fit") X(LISTMANY, "more than 4095 files") X(MODS, "mods listed") X(MODSFULL, "mods more than fit") X(LONGPATH, "path past 255 to list") \
	X(EMPTYPATH, "empty path to list") X(FDIR, "listed by filter") X(COPIED, "renamed by a copy") X(NOCOPY, "not copied") X(PURE, "pure server") X(NOTPURE, "pk3 that doesn't count") X(REORDER, "put in order") \
	X(UNPURE, "pure no more") X(RESTART, "restart") X(GAME, "another game") X(INVALID, "invalid game folder") X(NODEFAULT, "no default.cfg") X(MISSING, "pk3s missing") X(TAKEN, "name taken") X(ATNAME, "@ in a name") \
	X(CUT, "downloads cut off") X(IDPAK, "sold pk3") X(DOWN, "called after the end") X(ZIPOPEN, "open in a pk3 at the end") X(MANY, "pk3 with more than 1024 files") X(FAKE, "file from a folder noted") \
	X(HAVE, "pk3 here already") X(HUGE, "2 GB file asked for") X(COPYFULL, "copied to where nothing fits") X(HOMES, "other paths") X(MUSIC, "music stopped at the end") X(COMPLETE, "completed") X(UPDIR, "download outside") X(END, "nothing lost")
#define SENUM(a, b) H_##a,
#define SNAME(a, b) b,
enum { STATS(SENUM) NH };
int fq_stats[160];
static const char *snames[NH] = { STATS(SNAME) };
const char *fq_stat_name(int i) { return i < NH ? snames[i] : 0; }
#define HIT(i) do { if (!side) fq_stats[H_##i]++; } while (0)

static unsigned long long rs, hash[2];
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return (int)(rnd() % (unsigned)n); }
static jmp_buf jb;
static char root[200], bad[300]; static int rootlen, lossy, zlive[2], many;
extern int ref_in_pk3(int f);	/* of the C's handles, for the stats */
static void th(const void *p, size_t n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
/* each side's home is called the same */
static void note(const char *s) {
	static char b[70000]; char *p; size_t n = strlen(s); if (n >= sizeof(b)) n = sizeof(b) - 1; memcpy(b, s, n); b[n] = 0;
	for (p = b; (p = strstr(p, root)); p += rootlen) if (p[rootlen] == '/' && (p[rootlen + 1] == '0' || p[rootlen + 1] == '1')) p[rootlen + 1] = 'H';
	th(b, n + 1); if (verbose > 2) fprintf(stderr, "  %d %016llx %.400s%s", side, hash[side], b, strchr(b, '\n') ? "" : "\n");
}
static void notef(const char *fmt, ...) { static char b[70000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); note(b); }
static void bads(const char *s) { if (!bad[0]) snprintf(bad, sizeof(bad), "%s: %s", side ? "Zig" : "C", s); }

static void seen(const char *s) {
#define SEE(t, i) if (strstr(s, t)) HIT(i);
	SEE("damaged or in", DAMAGED) SEE("refusing to create", RELATIVE) SEE("none free", FULL) SEE("out of reange", BADHANDLE) SEE("FileForHandle: NULL", CLOSEDHANDLE) SEE("bad length", BADLEN)
	SEE("0 bytes written", WRITEFAIL) SEE("Bad origin", BADSEEK) SEE("no memory", NOMEM) SEE("journalDataFile failed", JBAD) SEE("not on the pure", NOTPURE) SEE("reorder is", UNPURE)
	if (strstr(s, "found in '")) { if (strstr(s, ".pk3')")) HIT(FOUNDPAK); else HIT(FOUNDDIR); }
	if (strstr(s, "none free")) lossy = 1;	/* lists being made are lost */
	SEE("Invalid game folder", INVALID) SEE("load default.cfg", NODEFAULT) SEE("without initialization", DOWN)
}
void QDECL Com_Printf(const char *fmt, ...) { static char b[70000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); seen(b); notef("print %s", b); }
void QDECL Com_DPrintf(const char *fmt, ...) { static char b[70000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); seen(b); notef("dprint %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) { static char b[9000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); seen(b); HIT(ERR); notef("error %d %s", code, b); longjmp(jb, 1); }
int rand(void) { unsigned r = rnd() & 0x7fffffff; return rn(4) ? r & ~1u : r | 0x7fff; }

/* ---- memory, cvars, commands ---------------------------------------------------- */
void *Z_Malloc(int n) { if (n < 0) bads("Z_Malloc of less than nothing"); zlive[side]++; return calloc(1, n ? n : 1); }
void *S_Malloc(int n) { return Z_Malloc(n); }
void Z_Free(void *p) { if (!p) bads("Z_Free(NULL)"); zlive[side]--; free(p); }
char *CopyString(const char *s) { char *p = Z_Malloc(strlen(s) + 1); strcpy(p, s); return p; }
static void *temps[2][64]; static int ntemps[2];
void *Hunk_AllocateTempMemory(int n) { void *p; notef("temp %d", n); if (n < 0) bads("temp memory of less than nothing"); if (n > 40000000 || ntemps[side] == 64) Com_Error(ERR_DROP, "no memory"); p = malloc(n ? n : 1); temps[side][ntemps[side]++] = p; return p; }
void Hunk_FreeTempMemory(void *p) { int i; note("free temp"); for (i = 0; i < ntemps[side]; i++) if (temps[side][i] == p) { free(p); temps[side][i] = temps[side][--ntemps[side]]; return; } bads("temp freed that isn't there"); }
void Hunk_ClearTempMemory(void) { note("clear temp"); while (ntemps[side]) free(temps[side][--ntemps[side]]); }
#define NCV 32
static struct { cvar_t c; char name[32], str[5000]; } cv[2][NCV]; static int ncv[2];
static int findcv(const char *n) { int i; for (i = 0; i < ncv[side]; i++) if (!Q_stricmp(cv[side][i].name, n)) return i; return -1; }
static void setcv(int i, const char *v) { cvar_t *c = &cv[side][i].c; Q_strncpyz(cv[side][i].str, v, 5000); c->string = cv[side][i].str; c->value = atof(v); c->integer = atoi(v); c->modified = qtrue; }
cvar_t *Cvar_Get(const char *n, const char *v, int flags) {
	int i = findcv(n); notef("cvar %s=%s %d", n, v, flags);
	if (i < 0) { if (ncv[side] == NCV) { bads("too many cvars"); return &cv[side][0].c; } i = ncv[side]++; Q_strncpyz(cv[side][i].name, n, 32); cv[side][i].c.name = cv[side][i].name; setcv(i, v); }
	cv[side][i].c.flags |= flags; return &cv[side][i].c; }
void Cvar_Set(const char *n, const char *v) { int i; notef("cvar_set %s=%s", n, v); Cvar_Get(n, v, 0); if ((i = findcv(n)) >= 0) setcv(i, v); }
cvar_t *com_journal; fileHandle_t com_journalDataFile; qboolean com_fullyInitialized; static cvar_t journal;
static char argbuf[2][70000], *args[2][1024]; static int nargs[2];
void Cmd_TokenizeString(const char *s) { char *t = argbuf[side]; nargs[side] = 0; if (!s) return;
	while (nargs[side] < 1024) { while (*s && (unsigned char)*s <= ' ') s++; if (!*s) return; args[side][nargs[side]++] = t; if (s[0] == '"' && s[1] == '"') { s += 2; *t++ = 0; continue; } while ((unsigned char)*s > ' ' && t < argbuf[side] + 69990) *t++ = *s++; *t++ = 0; } }
int Cmd_Argc(void) { return nargs[side]; }
char *Cmd_Argv(int i) { return (unsigned)i >= (unsigned)nargs[side] ? "" : args[side][i]; }
static struct { char name[32]; xcommand_t f; } cmds[2][8];
void Cmd_AddCommand(const char *n, xcommand_t f) { int i; notef("command %s", n); for (i = 0; i < 8; i++) if (!cmds[side][i].f) { Q_strncpyz(cmds[side][i].name, n, 32); cmds[side][i].f = f; return; } bads("too many commands"); }
void Cmd_RemoveCommand(const char *n) { int i; notef("no command %s", n); for (i = 0; i < 8; i++) if (!strcmp(cmds[side][i].name, n)) { cmds[side][i].f = 0; cmds[side][i].name[0] = 0; } }
static void runcmd(const char *line) { int i; Cmd_TokenizeString(line); for (i = 0; i < 8; i++) if (cmds[side][i].f && !strcmp(cmds[side][i].name, Cmd_Argv(0))) { notef("run %s", line); cmds[side][i].f(); return; } }
void Cbuf_AddText(const char *s) { notef("cbuf %s", s); }
void Com_ReadCDKey(const char *s) { notef("key %s", s); }
void Com_AppendCDKey(const char *s) { notef("key too %s", s); }
void Com_StartupVariable(const char *s) { notef("startup %s", s); }
qboolean Com_SafeMode(void) { return rn(2); }
void S_ClearSoundBuffer(void) { note("no sound"); }
void S_StopBackgroundTrack(void);	/* below: it closes a file */
int Com_FilterPath(char *f, char *n, int cs) { char a[300], b[300]; int i; Q_strncpyz(a, f, 300); Q_strncpyz(b, n, 300); for (i = 0; b[i]; i++) if (b[i] == '\\') b[i] = '/'; return !fnmatch(a, b, FNM_CASEFOLD | FNM_NOESCAPE); }

/* ---- the system, in one order for both --------------------------------------------- */
static char home[2][256], base[256];
static int nohome; char *Sys_DefaultHomePath(void) { return nohome == 1 ? NULL : nohome == 2 ? "" : home[side]; }
char *Sys_DefaultInstallPath(void) { return base; }
void Sys_Mkdir(const char *p) { mkdir(p, 0777); }
static int byname(const void *a, const void *b) { return strcmp(*(char **)a, *(char **)b); }
static void scan(const char *dir, const char *sub, const char *ext, char *filter, char **l, int *n, int dirs) {
	char p[2 * PATH_MAX], r[2 * PATH_MAX]; DIR *d; struct dirent *e; struct stat st;
	snprintf(p, sizeof(p), "%s/%s", dir, sub); if (!(d = opendir(p))) return;
	while ((e = readdir(d)) && *n < 4000) { snprintf(r, sizeof(r), "%s%s%s", sub, *sub ? "/" : "", e->d_name); snprintf(p, sizeof(p), "%s/%s", dir, r); if (stat(p, &st)) continue;
		if (filter) { if (S_ISDIR(st.st_mode)) { if (e->d_name[0] != '.') scan(dir, r, ext, filter, l, n, 0); } else if (Com_FilterPath(filter, r, 0)) l[(*n)++] = CopyString(r); continue; }
		if (!dirs != !S_ISDIR(st.st_mode)) continue;
		if (*ext && (strlen(r) < strlen(ext) || Q_stricmp(r + strlen(r) - strlen(ext), ext))) continue;
		l[(*n)++] = CopyString(r); }
	closedir(d);
}
char **Sys_ListFiles(const char *dir, const char *ext, char *filter, int *num, qboolean dirs) {
	static char *l[4100]; int n = 0; char **c; notef("list %s %s %s %d", dir, ext ? ext : "", filter ? filter : "", dirs); scan(dir, "", ext ? ext : "", filter, l, &n, dirs); *num = n; if (!n) return 0;
	qsort(l, n, sizeof(*l), byname); c = Z_Malloc((n + 1) * sizeof(*c)); memcpy(c, l, n * sizeof(*c)); return c; }
void Sys_FreeFileList(char **l) { int i; if (!l) return; for (i = 0; l[i]; i++) Z_Free(l[i]); Z_Free(l); }

/* ---- making it up ---------------------------------------------------------------------- */
static const char *const games[] = { "q3ut4", "mod", "Mod2", "nothing", "emptymod" };
static const char *const names[] = { "default.cfg", "autoexec.cfg", "q3key", "maps/ut4_a.bsp", "maps/ut4_b.bsp", "maps/UT4_C.bsp", "maps/deep/er/x.bsp", "maps/deep/er/and/deeper/y.bsp", "scripts/a.shader",
	"scripts/arenas.txt", "levelshots/ut4_a.tga", "vm/qagame.qvm", "vm/cgame.qvm", "vm/ui.qvm", "skull.tga", "gfx/2d/bigchars.tga", "demos/one.urtdemo", "demos/two.dm_68", "journal.dat", "servercache.dat", "a", "b.c", "x.ui",
	"menu", "ui/main.menu", "save.game", "bots/a.bot", "scripts/x.arena", "big.bin", "empty.txt", "textures/\xe9t\xe9.jpg", "sound/a.wav", "folder.cfg", "folder", "description.txt", "dump.txt", "demo/a.config", "maps2/no.bsp", ".cfg", ".menu" };
#define NN ((int)(sizeof(names) / sizeof(names[0])))
static void folders(const char *p) { char b[2048]; char *s; snprintf(b, sizeof(b), "%s", p); for (s = b + 1; *s; s++) if (*s == '/') { *s = 0; mkdir(b, 0777); *s = '/'; } }
static void put(const char *path, int n) { FILE *f; int i; folders(path); if (!(f = fopen(path, "wb"))) return; for (i = 0; i < n; i++) fputc('a' + (rnd() & 15), f); fclose(f); }
static void le(FILE *f, unsigned v, int n) { while (n--) { fputc(v & 255, f); v >>= 8; } }
static void pk3(const char *path, int nf, int must) {
	static struct { char name[300]; unsigned crc, size, csize, off; int method, flags; } e[1200]; FILE *f; int i, j, n; unsigned cd;
	folders(path); if (!(f = fopen(path, "wb"))) return;
	if (rn(30) == 0 && !must) { fprintf(f, "this is no zip file"); fclose(f); return; }
	for (i = 0; i < nf; i++) {
		strcpy(e[i].name, i == 0 && must ? "default.cfg" : names[rn(NN)]);
		if (i > 60) sprintf(e[i].name, "many/file%d.x", i);
		if (rn(12) == 0) for (j = 0; e[i].name[j]; j++) e[i].name[j] = toupper((unsigned char)e[i].name[j]);
		if (rn(12) == 0) for (j = 0; e[i].name[j]; j++) if (e[i].name[j] == '/') e[i].name[j] = '\\';
		if (rn(40) == 0) { memset(e[i].name, 'n', 255); memcpy(e[i].name, "maps/", 5); e[i].name[255] = 0; }
		n = rn(6) ? rn(3000) : 0; if (rn(40) == 0) n = 60000; if (i == 0 && must) n = 50;
		e[i].method = rn(3) ? 0 : 8; e[i].flags = 0; e[i].crc = rnd(); e[i].size = n; e[i].csize = e[i].method ? n + 5 : n;
		if (i || !must) { int k = rn(40); if (k == 0) e[i].method = 99; else if (k == 1) e[i].flags = 1; else if (k == 2) { e[i].method = 8; e[i].csize = n + 5; e[i].size = rn(2) ? 0x7fffffffu : rn(2) ? 0x80000000u + n : 0x50000000u; } }
		e[i].off = ftell(f);
		le(f, 0x04034b50, 4); le(f, 20, 2); le(f, e[i].flags, 2); le(f, e[i].method, 2); le(f, 0, 4); le(f, e[i].crc, 4); le(f, e[i].csize, 4); le(f, e[i].size, 4); le(f, strlen(e[i].name), 2); le(f, 0, 2); fputs(e[i].name, f);
		if (e[i].csize != n) { fputc(1, f); le(f, n, 2); le(f, ~n, 2); }
		for (j = 0; j < n; j++) fputc('A' + (rnd() & 15), f);
	}
	cd = ftell(f);
	for (i = 0; i < nf; i++) { le(f, 0x02014b50, 4); le(f, 20, 2); le(f, 20, 2); le(f, e[i].flags, 2); le(f, e[i].method, 2); le(f, 0, 4); le(f, e[i].crc, 4); le(f, e[i].csize, 4); le(f, e[i].size, 4); le(f, strlen(e[i].name), 2);
		le(f, 0, 2); le(f, 0, 2); le(f, 0, 2); le(f, 0, 2); le(f, 0, 4); le(f, e[i].off, 4); fputs(e[i].name, f); }
	i = ftell(f); le(f, 0x06054b50, 4); le(f, 0, 4); le(f, nf, 2); le(f, nf, 2); le(f, i - cd, 4); le(f, cd, 4); le(f, 0, 2); fclose(f);
	if (nf > 1024) HIT(MANY);
}
static const char *const paks[] = { "pak0.pk3", "pak1.pk3", "zUrT43_001.pk3", "zUrT43_002.pk3", "B.PK3", "a.pk3", "c_map.pk3", ".pk3" };
static void tree(const char *dir, int isbase, int many) {
	char p[1024]; int g, i;
	for (g = 0; g < 5; g++) {
		if (g && rn(3) == 0) continue;
		snprintf(p, sizeof(p), "%s/%s/x", dir, games[g]); folders(p);
		if (g == 3) continue;
		for (i = 0; i < (g ? 2 : 5); i++) if (rn(2) || (isbase && !g && !i)) { snprintf(p, sizeof(p), "%s/%s/%s", dir, games[g], paks[i == 0 ? rn(2) ? 0 : 2 : rn(8)]); pk3(p, many && isbase && !g && !i ? 1100 : 1 + rn(25), isbase && !g && !i); }
		for (i = rn(12); i > 0; i--) { const char *n = names[rn(NN)]; if (!strncmp(n, "folder", 6) || !strcmp(n, "default.cfg")) continue; snprintf(p, sizeof(p), "%s/%s/%s", dir, games[g], n); put(p, rn(5) ? rn(3000) : rn(2) ? 0 : 70000); }
		snprintf(p, sizeof(p), "%s/%s/folder.cfg/in.txt", dir, games[g]); if (rn(2)) put(p, 10);
		snprintf(p, sizeof(p), "%s/%s/folder/in.txt", dir, games[g]); if (rn(2)) put(p, 10);
		if (g == 4) { snprintf(p, sizeof(p), "%s/%s/description.txt", dir, games[g]); put(p, rn(2) ? 0 : rn(90)); }
	}
	if (!isbase) { snprintf(p, sizeof(p), "%s/q3ut4/full.txt", dir); if (symlink("/dev/full", p)) {} snprintf(p, sizeof(p), "%s/q3ut4/.dev", dir); if (symlink("/dev", p)) {} }
	if (isbase && rn(2)) { FILE *f; static const long long s[] = { 0x7ffffffe, 0x7fffffff, 0x80000001ll, 0x100000005ll }; snprintf(p, sizeof(p), "%s/q3ut4/huge.bin", dir); if ((f = fopen(p, "wb"))) { if (ftruncate(fileno(f), s[rn(4)])) {} fclose(f); } }
	if (isbase && many) for (i = 0; i < 14; i++) { char l[201]; memset(l, 'q', 200); l[200] = 0; snprintf(p, sizeof(p), "%s/q3ut4/%s%d.pk3", dir, l, i); pk3(p, 2, 0); }
	if (isbase && rn(3) == 0) { snprintf(p, sizeof(p), "%s/q3ut4/unreadable.txt", dir); put(p, 5); chmod(p, 0); }
	if (many && isbase) for (i = 0; i < 3990; i++) { snprintf(p, sizeof(p), "%s/q3ut4/many/f%d.x", dir, i); put(p, 0); }
}
static void wipe(const char *dir, int depth) {
	char p[PATH_MAX + 300]; DIR *d; struct dirent *e; struct stat st;
	if (depth > 40 || strncmp(dir, root, rootlen) || !(d = opendir(dir))) return;
	while ((e = readdir(d))) { if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue; snprintf(p, sizeof(p), "%s/%s", dir, e->d_name); if (lstat(p, &st)) continue; if (S_ISDIR(st.st_mode)) wipe(p, depth + 1); else unlink(p); }
	closedir(d); rmdir(dir);
}
/* what is in a home path, in order */
static void looktree(const char *dir, const char *sub) {
	char p[2 * PATH_MAX], *l[4200]; int n = 0, i; DIR *d; struct dirent *e; struct stat st; FILE *f;
	snprintf(p, sizeof(p), "%s%s", dir, sub); if (!(d = opendir(p))) return;
	while ((e = readdir(d)) && n < 4200) if (strcmp(e->d_name, ".") && strcmp(e->d_name, "..")) l[n++] = strdup(e->d_name);
	closedir(d); qsort(l, n, sizeof(*l), byname);
	for (i = 0; i < n; i++) { char s[PATH_MAX + 300]; snprintf(s, sizeof(s), "%s/%s", sub, l[i]); snprintf(p, sizeof(p), "%s%s", dir, s); free(l[i]); if (lstat(p, &st)) continue;
		notef("has %s %ld %o", s, S_ISREG(st.st_mode) ? (long)st.st_size : -1l, (int)(st.st_mode & 0777));
		if (S_ISDIR(st.st_mode)) looktree(dir, s); else if (S_ISREG(st.st_mode) && (f = fopen(p, "rb"))) { static char b[70000]; size_t k = fread(b, 1, sizeof(b), f); th(b, k); fclose(f); } }
}
static int openfds(void) { int i, n = 0; for (i = 0; i < 400; i++) if (fcntl(i, F_GETFD) != -1) n++; return n; }

/* ---- the operations ------------------------------------------------------------------------ */
/* copies with nothing before or behind, for valgrind */
static char *keep[64]; static int nkeep;
static char *ex(const char *s) { char *p = malloc(strlen(s) + 1); strcpy(p, s); if (nkeep < 64) keep[nkeep++] = p; return p; }
static void unkeep(void) { while (nkeep) free(keep[--nkeep]); }
static char *name(void) {
	static char b[400]; int k = rn(40), i; strcpy(b, names[rn(NN)]);
	if (k == 0) strcpy(b, "../up.txt"); else if (k == 1) strcpy(b, "c::x"); else if (k == 2) sprintf(b, "/%s", names[rn(NN)]); else if (k == 3) sprintf(b, "\\%s", names[rn(NN)]); else if (k == 4) strcpy(b, "unreadable.txt");
	else if (k == 5) strcpy(b, "full.txt"); else if (k == 6) { memset(b, 'n', 300); memcpy(b, "maps/", 5); b[rn(2) ? 255 : 300] = 0; } else if (k == 7) sprintf(b, "new/dir%d/f.txt", rn(5)); else if (k == 8) sprintf(b, "many/file%d.x", rn(1100));
	else if (k == 9) strcpy(b, "maps:ut4_a.bsp"); else if (k == 10) b[0] = 0; else if (k == 11) strcpy(b, "no/such.thing"); else if (k == 12) { strcpy(b, "huge.bin"); HIT(HUGE); }
	if (rn(8) == 0) for (i = 0; b[i]; i++) b[i] = toupper((unsigned char)b[i]); if (rn(10) == 0) for (i = 0; b[i]; i++) if (b[i] == '/') b[i] = '\\';
	if (strstr(b, "q3key")) HIT(KEY); if (!strncmp(b, "folder", 6)) HIT(ISDIR);
	return ex(b);
}
static char *rootname(void) { char b[500]; snprintf(b, sizeof(b), "%s/%s", games[rn(5)], name()); return ex(b); }
static int held[64], nheld;	/* both have the same */
static int newheld; static void hold(int h) { if (h) newheld = h; }
static int handle(void) { static const int b[] = { -1, 0, 64, 65, 1000000, -2147483647 - 1, 63 }; return rn(40) == 0 ? b[rn(7)] : rn(40) == 0 || !nheld ? rn(64) : held[rn(nheld)]; }
static char iobuf[2][200000];
static int music[2];
void S_StopBackgroundTrack(void) { notef("no music %d", music[side]); if (music[side] && A->FS_Initialized() && A->FS_FTell(music[side]) != -1) { static char b[2][16]; int n = A->FS_Read(b[side], 16, music[side]); notef("music had %d", n); th(b[side], n); HIT(MUSIC); A->FS_FCloseFile(music[side]); } music[side] = 0; }
static void opens(void) {
	fileHandle_t f = -77; int r = -5, k = rn(12); char *n = name();
	if (k < 4) { int m = rn(60) ? rn(5) ? FS_READ : 1 + rn(3) : 9; if (rn(30) == 0) { r = A->FS_FOpenFileByMode(n, NULL, m); f = 0; } else r = A->FS_FOpenFileByMode(n, &f, m); if (f > 0 && m > 1) HIT(APPENDED); }
	else if (k < 7) { r = A->FS_FOpenFileRead(n, rn(8) ? &f : NULL, rn(2)); if (f == -77) f = 0; else if (!f) HIT(NOTFOUND); }
	else if (k == 7) { f = A->FS_FOpenFileWrite(n); if (f) HIT(WRITTEN); else HIT(NOWRITE); } else if (k == 8) f = A->FS_FOpenFileAppend(n); else if (k == 9) f = A->FS_SV_FOpenFileWrite(rootname()); else r = A->FS_SV_FOpenFileRead(rootname(), &f);
	notef("opened %s %d %d", n, f, r); if (f > 0 && r >= 0 && !side) { if (ref_in_pk3(f)) HIT(FOUNDPAK); else HIT(FOUNDDIR); } if (f > 0) { hold(f); if (!Q_stricmp(n, "skull.tga") && r == 8261) HIT(REPL); }
}
static void io(void) {
	int h = handle(), n = rn(6) ? rn(3000) : rn(150000), r, k = rn(20);
	if (rn(60) == 0) n = rn(2) ? -1 : -2147483647;
	if (k < 8) { if (!side && n > 0 && h > 0 && h < 64) { if (ref_in_pk3(h)) HIT(READZIP); else HIT(READFILE); } memset(iobuf[side], 0x55, sizeof(iobuf[0])); r = rn(2) ? A->FS_Read(iobuf[side], n, h) : A->FS_Read2(iobuf[side], n, h); notef("read %d of %d from %d", r, n, h); th(iobuf[side], sizeof(iobuf[0])); }
	else if (k < 12) { int i; for (i = 0; i < (n < 0 ? 0 : n); i++) iobuf[side][i] = 'a' + (rnd() & 15); r = A->FS_Write(iobuf[side], n, h); notef("wrote %d of %d to %d", r, n, h); if (rn(3) == 0) A->FS_Printf(h, "%s %d\n", "printed", n); }
	else if (k < 15) { int o = rn(30) ? rn(3) : 7; long off = rn(12) == 0 ? rn(3) * 65536 : rn(5) ? rn(3000) : rn(140000) - 500; if (o == FS_SEEK_CUR) HIT(SEEKCUR); if (!side && h > 0 && h < 64 && ref_in_pk3(h)) HIT(SEEKZIP); r = A->FS_Seek(h, off, o); notef("seek %d %ld %d: %d", h, off, o, r); notef("now %d", A->FS_FTell(h)); }
	else if (k == 15) notef("at %d", A->FS_FTell(h)); else if (k == 16) A->FS_Flush(h); else if (k == 17) A->FS_ForceFlush(h); else if (k == 18) { r = A->FS_filelength(h); notef("length %d", r); }
	else { r = A->FS_FSeek(h, rn(1000), rn(3)); notef("fseek %d", r); }
}
static int reads;
static void whole(void) {
	char *n = rn(3) ? name() : ex(rn(2) ? "default.cfg" : "autoexec.cfg"); void *b = (void *)-1; int r, k = rn(10); journal.integer = 0;
	if (rn(3) == 0) { journal.integer = 1 + rn(2); com_journalDataFile = nheld ? held[rn(nheld)] : 0; if (strstr(n, ".cfg")) { if (journal.integer == 1) HIT(JWRITE); else HIT(JREAD); } }
	if (k == 0) { A->FS_WriteFile(rn(20) ? n : NULL, "some text", rn(10)); return; }
	if (k == 1) { A->FS_FreeFile(NULL); return; }
	if (k < 4) { r = A->FS_ReadFile(n, NULL); notef("there %d", r); return; }
	r = A->FS_ReadFile(rn(60) ? n : NULL, &b); notef("read %s: %d %d, stack %d", n, r, b != 0, A->FS_LoadStack());
	if (b) { HIT(WHOLE); th(b, r + 1); if (rn(10)) A->FS_FreeFile(b); notef("stack %d", A->FS_LoadStack()); }
}
/* journals to replay, with lengths */
static void journalfile(void) {
	int f = A->FS_FOpenFileWrite("journaldata.dat"), i; static const int l[] = { 5, 0, 20, -1, 0x7fffffff, 100000000, 3, -40 }; if (!f) return;
	for (i = 0; i < 8; i++) { int v = l[rn(8)]; A->FS_Write(&v, 4, f); if (v > 0 && v < 100) A->FS_Write("some of the text in the journal, which is enough", v, f); } A->FS_FCloseFile(f);
	A->FS_FOpenFileByMode("journaldata.dat", &f, FS_READ); if (!f) return; hold(f); journal.integer = 2; com_journalDataFile = f;
	for (i = 0; i < 4; i++) { void *b = 0; int r = A->FS_ReadFile("x.cfg", rn(5) ? &b : NULL); notef("journal has %d", r); HIT(JREAD); if (b) { th(b, r + 1); A->FS_FreeFile(b); } }
}
static void cb(const char *s) { HIT(COMPLETE); notef("match %s", s); }
static void list(char **l, int n) { int i; notef("%d files", n); if (n) HIT(LIST); if (n == 4095) HIT(LISTMANY); for (i = 0; i < n; i++) note(l[i]); if (l && l[n]) bads("the list has no end"); A->FS_FreeFileList(l); }
static void lists(void) {
	static const char *const dirs[] = { "maps", "maps/", "maps\\", "", "scripts", "maps/deep", "MAPS", "demos", "vm", "no", "/", "many", "maps/deep/er/and" }, *const exts[] = { "", ".bsp", "bsp", ".pk3", ".cfg", "/", ".x", ".tga" };
	char *d = ex(many && rn(3) == 0 ? "many" : dirs[rn(13)]), *e = ex(exts[rn(8)]); int n = -1, k = rn(12), size = rn(3) ? 1 + rn(300) : 40000;
	if (rn(12) == 0) { char b[2000]; HIT(LONGPATH); memset(b, 'p', 1999); b[rn(2) ? 256 : 1999] = 0; b[10] = '/'; d = ex(b); } if (!*d) HIT(EMPTYPATH);
	if (many && rn(4) == 0) { d = ex("many"); e = ex(""); k = 0; }
	if (k < 4) { char **l = A->FS_ListFiles(rn(30) ? d : NULL, rn(10) ? e : NULL, &n); list(l, n); }
	else if (k < 7) { char *b = malloc(size); memset(b, 0x55, size); n = A->FS_GetFileList(d, e, b, size); notef("%d of them", n); th(b, size); if (size < 100 && n) HIT(LISTFULL); free(b); }
	else if (k < 9) { char *b; if (rn(2)) size = 5 + rn(60); b = malloc(size); memset(b, 0x55, size); n = A->FS_GetFileList("$modlist", "", b, size); notef("%d mods", n); if (n) HIT(MODS); if (size < 60) HIT(MODSFULL); th(b, size); free(b); }
	else if (k < 10) A->FS_FilenameCompletion(d, e, rn(2), cb);
	else { static const char *const c[] = { "path", "dir maps", "dir maps bsp", "dir", "dir a b c", "fdir *.bsp", "fdir *", "fdir MAPS/*", "fdir", "touchFile maps/ut4_a.bsp", "touchFile vm/qagame.qvm", "touchFile", "touchFile none" }; n = rn(13); if (n > 4 && n < 8) HIT(FDIR); runcmd(c[n]); }
}
static void moves(void) {
	char *a = name(), *b = name(); int k = rn(14), i;
	if (k < 4 && rn(6) == 0 && *a) { int there = A->FS_FileExists(a); A->FS_Rename(a, ".dev/full"); if (there) HIT(COPYFULL); notef("to nowhere %d %d", there, A->FS_FileExists(a)); return; }
	if (k < 4 && !strstr(a, "full") && !strstr(a, "FULL")) { int there = A->FS_FileExists(a), after; if (!*a || !*b) return; A->FS_Rename(a, b); after = A->FS_FileExists(a); if (there && !after) HIT(COPIED); if (there && after) HIT(NOCOPY); notef("renamed %d %d", there, after); }
	else if (k < 7) { char *r = rootname(); if (strstr(r, "full") || strstr(r, "FULL")) return; A->FS_SV_Rename(r, rootname()); }
	else if (k == 7) { if (*a && strncmp(a, "full", 4)) A->FS_HomeRemove(a); } else if (k == 8) { char p[1000]; snprintf(p, sizeof(p), "%s/q3ut4/%s", home[side], names[rn(NN)]); A->FS_Remove(ex(p)); }
	else if (k == 9) notef("exists %d", A->FS_FileExists(a)); else if (k == 10) notef("exists %d", A->FS_SV_FileExists(rootname()));
	else if (k == 11) { int s = 7; notef("in a pk3 %d", A->FS_FileIsInPAK(rn(30) ? a : NULL, rn(4) ? &s : NULL)); notef("%d", s); }
	else { char p[5000]; memset(p, 'y', 4999); p[rn(4) ? rn(40) : 4000 + rn(999)] = 0; notef("path %s", A->FS_BuildOSPath(base, rn(3) ? "q3ut4" : rn(2) ? "" : NULL, ex(p))); notef("compare %d %d", A->FS_FilenameCompare(a, b), A->FS_FilenameCompare(a, ex(a))); notef("up %d", A->FS_CheckDirTraversal(a)); { static const char *const p[] = { "q3ut4/pak0", "Q3UT4\\PAK8", "q3ut4/pak9", "q3ut4/pak", "pak0" }; i = rn(5); notef("sold %d", A->FS_idPak(ex(p[i]), rn(4) ? "q3ut4" : "mod")); } }
}
static void strings(void) {
	unsigned char b[200]; int n = rn(200);
	if (rn(3) == 0) { note(A->FS_LoadedPakChecksums()); note(A->FS_LoadedPakNames()); note(A->FS_LoadedPakPureChecksums()); memset(b, 0x55, 200); notef("blob %d", A->FS_LoadedPakChecksumsBlob(b, n)); th(b, 200); }
	if (rn(8) == 0) A->FS_ClearPakReferences(rn(3) ? 1 << rn(4) : 0);
	note(A->FS_GamePureChecksum()); note(A->FS_ReferencedPakChecksums()); note(A->FS_ReferencedPakNames()); { const char *s = A->FS_ReferencedPakPureChecksums(); note(s); if (strstr(s, "@ 1 ") || strstr(s, " 1 @")) HIT(FAKE); }
}
static void pure(void) {
	static char sums[60000], nm[60000], one[40]; char *p; int i, n, k = rn(10); sums[0] = nm[0] = 0;
	if (k < 3) { A->FS_PureServerSetLoadedPaks("", ""); return; }
	Q_strncpyz(sums, A->FS_LoadedPakChecksums(), sizeof(sums));
	if (k < 7) {	/* some of them, in another order */
		static int v[300]; n = 0; for (p = strtok(sums, " "); p && n < 300; p = strtok(0, " ")) v[n++] = atoi(p);
		for (i = 0; i < n; i++) { int j = rn(n), t = v[i]; v[i] = v[j]; v[j] = t; } if (rn(3) == 0) n = rn(n + 1); sums[0] = 0; for (i = 0; i < n; i++) { sprintf(one, "%d ", v[i]); strcat(sums, one); } HIT(PURE); HIT(REORDER);
		A->FS_PureServerSetLoadedPaks(ex(sums), rn(2) ? A->FS_LoadedPakNames() : NULL); if (rn(2)) A->FS_Restart(rnd()); return; }
	if (k == 7) { n = rn(1030); for (i = 0; i < n; i++) strcat(sums, "5 "); A->FS_PureServerSetLoadedPaks(sums, ""); return; }
	/* what the server uses, which may be missing here */
	{ char need[3000]; int size = rn(3) ? 2999 : 20 + rn(300), dl, j;
	static int here[300]; int nhere = 0; for (p = strtok(sums, " "); p && nhere < 300; p = strtok(0, " ")) here[nhere++] = atoi(p);
	n = rn(12); sums[0] = 0; for (i = 0; i < n; i++) {
		static const char *const pk[] = { "q3ut4/pak0", "q3ut4/pak7", "missionpack/pak1", "q3ut4/zUrT43_001", "q3ut4/new_map", "mod/a", "q3ut4/B", "../../evil", "q3ut4/x@q3ut4/autoexec.cfg@y", "q3ut4/c_map", "Q3UT4/PAK3", "q3ut4/z\\..\\y" };
		j = rn(14); if (j == 8) HIT(ATNAME); if (j == 7 || j == 11) HIT(UPDIR); if (j < 3 || j == 10) HIT(IDPAK);
		if (j == 12) { char l[600]; memset(l, 'l', 599); memcpy(l, "q3ut4/", 6); l[230 + rn(60)] = 0; strcat(nm, l); if (rn(2)) { char p2[1200]; snprintf(p2, sizeof(p2), "%s/%s.pk3", home[side], l); put(p2, 3); } } else strcat(nm, j == 13 ? "\"\"" : pk[j]);
		strcat(nm, " "); if (nhere && rn(3) == 0) { HIT(HAVE); sprintf(one, "%d ", here[rn(nhere)]); } else sprintf(one, "%d ", rn(5) ? (int)rnd() : 1566731103); if (rn(10)) strcat(sums, one); }
	A->FS_PureServerSetReferencedPaks(ex(sums), rn(10) ? ex(nm) : NULL);
	for (dl = 0; dl < 2; dl++) { memset(need, 0x55, sizeof(need)); i = A->FS_ComparePaks(need, size, dl); notef("missing %d", i); th(need, sizeof(need)); if (i) { HIT(MISSING); note(need); if (strstr(need, "wrong checksum")) HIT(TAKEN); if (size < 300) HIT(CUT);
		if (dl) { char *q = need + 1; int part = 0; for (;; part++) { char *e = strchr(q, '@'); int l = e ? (int)(e - q) : (int)strlen(q); if (l < 4 || strncmp(q + l - 4, ".pk3", 4)) bads("a download that isn't a pk3"); if (!e) break; q = e + 1; } } } } }
}
static void restarts(void) {
	int k = rn(8), i; if (!side) for (i = 1; i < 64; i++) if (ref_in_pk3(i)) { HIT(ZIPOPEN); break; }
	if (k < 4) { Cvar_Set("fs_game", rn(6) ? games[rn(5)] : ""); HIT(GAME); } if (k == 4) Cvar_Set("fs_basegame", rn(2) ? "" : "mod"); if (k == 5) Cvar_Set("fs_debug", rn(2) ? "1" : "0");
	HIT(RESTART); if (rn(2)) A->FS_Restart(rn(2) ? 0 : rnd()); else notef("restarted %d", A->FS_ConditionalRestart(rn(3)));
}
static void operation(void) {
	int k = rn(200);
	if (k < 55) opens(); else if (k < 110) io(); else if (k < 125) { int h = handle(); notef("close %d", h); A->FS_FCloseFile(h); } else if (k < 145) whole(); else if (k < 147) journalfile(); else if (k < 162) lists(); else if (k < 175) moves(); else if (k < 184) strings(); else if (k < 192) pure(); else if (k < 196) restarts();
	else if (k == 196 || (k == 197 && rn(2))) { if (!music[side]) { A->FS_FOpenFileRead("sound/a.wav", &music[side], 1); notef("music %d", music[side]); } }
	else if (k == 197) { int i; for (i = 0; i < 70; i++) { fileHandle_t f; A->FS_FOpenFileRead("scripts/a.shader", &f, 1); if (!f) break; } }
	else if (k == 198) { A->FS_Shutdown(0); notef("there %d", A->FS_Initialized()); if (rn(2)) opens(); else if (rn(2)) whole(); else { int n; A->FS_ListFiles("", "", &n); } }
	else { int i; for (i = 1; i < 64; i++) A->FS_FCloseFile(i); }
	com_fullyInitialized = rn(8) != 0;
}

static int scenario(unsigned seed, int nops, int verbose_, char *why, int whylen) {
	int op, i; static int fds; static unsigned long long save, end[2];
	verbose = verbose_; rs = seed * 0x9E3779B97F4A7C15ull + 0x1234567; for (op = 0; op < 4; op++) rnd();
	snprintf(base, sizeof(base), "%s/b", root); snprintf(home[0], 256, "%s/0", root); snprintf(home[1], 256, "%s/1", root);
	many = rn(12) == 0; side = 0; tree(base, 1, many); save = rs; for (i = 0; i < 2; i++) { rs = save; tree(home[i], 0, 0); }
	com_journal = &journal; hash[0] = hash[1] = 0; fds = openfds();
	/* only started and ended: the sides would share the folder */
	for (i = 1; i < 6 && seed % 4 == 0; i++) for (side = 0; side < 2; side++) {
		HIT(HOMES); if (!setjmp(jb)) { nohome = i; if (i == 3) Cvar_Get("use_defaultHomePath", "0", 0); if (i == 4) Cvar_Get("fs_homepath", "", 0); if (i == 5) Cvar_Get("fs_basepath", "", 0); A->FS_InitFilesystem(); }
		nohome = 0; if (!setjmp(jb)) { notef("home %s", cv[side][findcv("fs_homepath")].str); A->FS_Shutdown(0); } ncv[side] = 0; memset(cv[side], 0, sizeof(cv[side]));
	}
	for (op = -1; op < nops; op++) {
		save = rs; newheld = 0;
		for (side = 0; side < 2; side++) {
			static int hadzip; rs = save; if (verbose > 1) fprintf(stderr, "op %d side %d\n", op, side); newheld = 0; journal.integer = 0; com_fullyInitialized = rn(8) != 0;
			if (!setjmp(jb)) { if (op < 0 || !A->FS_Initialized()) A->FS_InitFilesystem(); else operation(); }
			unkeep(); end[side] = rs;
		}
		side = 0; fq_stats[H_OPS]++;
		if (newheld) { if (nheld < 64) held[nheld++] = newheld; else held[rn(64)] = newheld; }
		if (bad[0]) { snprintf(why, whylen, "%s", bad); return op + 2; }
		if (hash[0] != hash[1]) { snprintf(why, whylen, "the calls or results differ"); return op + 2; }
		if (end[0] != end[1]) { snprintf(why, whylen, "random numbers used"); return op + 2; }
	}
	for (side = 0; side < 2; side++) {
		if (!setjmp(jb) && !A->FS_Initialized()) A->FS_InitFilesystem();	/* which may fail */
		if (setjmp(jb)) { snprintf(why, whylen, "an error at the end"); side = 0; return op + 2; }
		A->FS_PureServerSetReferencedPaks("", ""); S_StopBackgroundTrack(); for (i = 1; i < 64; i++) A->FS_FCloseFile(i);
		A->FS_Shutdown(0); Hunk_ClearTempMemory(); looktree(home[side], "");
	}
	side = 0;
	if (hash[0] != hash[1]) { snprintf(why, whylen, "the home paths differ"); return op + 2; }
	if (openfds() != fds) { snprintf(why, whylen, "%d files left open", openfds() - fds); return op + 2; }
	if (!lossy && (zlive[0] || zlive[1])) { snprintf(why, whylen, "memory left: %d in C, %d in Zig", zlive[0], zlive[1]); return op + 2; }
	if (!lossy) HIT(END);
	return 0;
}

int fq_run(unsigned seed, int nops, int verbose_, char *why, int whylen) {
	static struct shared { int r, done, stats[160]; char why[512]; } *s; int st = 0; pid_t pid; const char *tmp = getenv("TMPDIR");
	if (!s && (s = mmap(0, sizeof(*s), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0)) == MAP_FAILED) { s = 0; snprintf(why, whylen, "no shared memory"); return 1; }
	memset(s, 0, sizeof(*s)); snprintf(root, sizeof(root), "%s/fq-XXXXXX", tmp && strlen(tmp) < 120 ? tmp : "/tmp"); if (!mkdtemp(root)) { snprintf(why, whylen, "no temporary folder"); return 1; }
	rootlen = strlen(root); if (seed % 3 == 0) nops = 30 + seed % 60; fflush(0);
	if ((pid = fork()) == 0) { s->r = scenario(seed, nops, verbose_, s->why, sizeof(s->why)); memcpy(s->stats, fq_stats, sizeof(fq_stats)); s->done = 1; _exit(0); }
	if (pid < 0 || waitpid(pid, &st, 0) != pid) { wipe(root, 0); snprintf(why, whylen, "no process for the scenario"); return 1; }
	wipe(root, 0);
	if (!s->done) { snprintf(why, whylen, "the scenario crashed (status %#x)", st); return 1; }
	memcpy(fq_stats, s->stats, sizeof(fq_stats)); snprintf(why, whylen, "%s", s->why); return s->r;
}

/* ---- FS_ReadHidden, which the C doesn't have -------------------------------------------------- */
static unsigned textsum(const char *s) { unsigned h = 1; while (*s) h = h * 31 + (unsigned char)*s++; return h; }	/* a CRC of its own, for the pk3's checksum */
/* a pk3 with a default.cfg and the texts as scripts/a.shader; the one called "damaged" can't be read */
static void texts_pk3(const char *path, const char *const *texts) {
	FILE *f; int i, n, off[8]; unsigned cd;
	folders(path); if (!(f = fopen(path, "wb"))) return;
	for (n = 0; texts[n]; n++) {
		const char *nm = n ? "scripts/a.shader" : "default.cfg"; int l = strlen(texts[n]), m = strcmp(texts[n], "damaged") ? 0 : 99;
		off[n] = ftell(f); le(f, 0x04034b50, 4); le(f, 20, 2); le(f, 0, 2); le(f, m, 2); le(f, 0, 4); le(f, textsum(texts[n]), 4); le(f, l, 4); le(f, l, 4); le(f, strlen(nm), 2); le(f, 0, 2); fputs(nm, f); fputs(texts[n], f);
	}
	cd = ftell(f);
	for (i = 0; i < n; i++) {
		const char *nm = i ? "scripts/a.shader" : "default.cfg"; int l = strlen(texts[i]), m = strcmp(texts[i], "damaged") ? 0 : 99;
		le(f, 0x02014b50, 4); le(f, 20, 2); le(f, 20, 2); le(f, 0, 2); le(f, m, 2); le(f, 0, 4); le(f, textsum(texts[i]), 4); le(f, l, 4); le(f, l, 4); le(f, strlen(nm), 2);
		le(f, 0, 2); le(f, 0, 2); le(f, 0, 2); le(f, 0, 2); le(f, 0, 4); le(f, off[i], 4); fputs(nm, f);
	}
	i = ftell(f); le(f, 0x06054b50, 4); le(f, 0, 4); le(f, n, 2); le(f, n, 2); le(f, i - cd, 4); le(f, cd, 4); le(f, 0, 2); fclose(f);
}
static void text_file(const char *path, const char *text) { FILE *f; folders(path); if ((f = fopen(path, "wb"))) { fputs(text, f); fclose(f); } }
/* the file that is found, and those behind it */
static void all_of(const char *n, char *out) {
	void *b = 0; int i, r = FS_ReadFile(n, &b); *out = 0;
	if (b) { if (r != (int)strlen(b)) strcat(out, "(length) "); strcat(out, b); FS_FreeFile(b); }
	for (i = 0; i < 20; i++) { b = &b; r = FS_ReadHidden(n, i, &b); if (!b) { if (r != -1) strcat(out, " (not -1)"); break; } if (r != (int)strlen(b)) strcat(out, " (length)"); strcat(out, " | "); strcat(out, b); FS_FreeFile(b); }
	b = &b; if (FS_ReadHidden(n, i + 1, &b) != -1 || b || FS_ReadHidden(n, -1, &b) != -1) strcat(out, " (more)");
}
static void hidden(char *why, int len) {
	static const char *const p0[] = { "0", "base 0", 0 }, *const p1[] = { "1", "base 1, first", "base 1, last", 0 }, *const h0[] = { "2", "home", 0 }, *const h1[] = { "3", "damaged", 0 };
	char p[600], got[2000], sums[200], names_[400], *s, *n; int fds, i; static const char want[] = "home | home folder | base 1, last | base 1, first | base 0 | base folder";
	snprintf(base, sizeof(base), "%s/b", root); snprintf(home[1], 256, "%s/1", root); com_journal = &journal; side = 1;
	snprintf(p, sizeof(p), "%s/q3ut4/pak0.pk3", base); texts_pk3(p, p0); snprintf(p, sizeof(p), "%s/q3ut4/pak1.pk3", base); texts_pk3(p, p1);
	snprintf(p, sizeof(p), "%s/q3ut4/a.pk3", home[1]); texts_pk3(p, h0); snprintf(p, sizeof(p), "%s/q3ut4/z.pk3", home[1]); texts_pk3(p, h1);
	snprintf(p, sizeof(p), "%s/q3ut4/scripts/a.shader", base); text_file(p, "base folder"); snprintf(p, sizeof(p), "%s/q3ut4/scripts/a.shader", home[1]); text_file(p, "home folder");
	if (setjmp(jb)) { snprintf(why, len, "an error"); return; }
	fds = openfds(); FS_InitFilesystem(); i = openfds();
	all_of("scripts/a.shader", got); if (strcmp(got, want)) { snprintf(why, len, "got %s", got); return; }
	all_of("scripts/A.shader", got); if (strncmp(got, "home | base 1, last | base 1, first | base 0", 44)) { snprintf(why, len, "in capitals: got %s", got); return; }
	all_of("scripts/none.shader", got); if (*got) { snprintf(why, len, "of none: got %s", got); return; }
	all_of("../1/q3ut4/scripts/a.shader", got); if (*got) { snprintf(why, len, "outside: got %s", got); return; }
	if (FS_LoadStack() || openfds() != i) { snprintf(why, len, "left open"); return; }
#ifdef __GLIBC__
	{ size_t before = mallinfo2().uordblks; for (i = 0; i < 100; i++) all_of("scripts/a.shader", got); if (before + 20000 < mallinfo2().uordblks) { snprintf(why, len, "%d bytes lost", (int)(mallinfo2().uordblks - before)); return; } }
#endif
	/* a pure server that has only pak0 and pak1 */
	Q_strncpyz(sums, FS_LoadedPakChecksums(), sizeof(sums)); Q_strncpyz(names_, FS_LoadedPakNames(), sizeof(names_)); got[0] = 0;
	for (s = sums, n = names_; *s && *n; ) { char *se = s + strcspn(s, " "), *ne = n + strcspn(n, " "); if (!strncmp(n, "pak", 3)) { strncat(got, s, se - s); strcat(got, " "); } s = *se ? se + 1 : se; n = *ne ? ne + 1 : ne; }
	FS_PureServerSetLoadedPaks(got, ""); all_of("scripts/a.shader", got);
	if (strcmp(got, "base 1, last | base 1, first | base 0")) { snprintf(why, len, "on a pure server: got %s", got); return; }
	FS_Shutdown(0); if (openfds() != fds) snprintf(why, len, "files left open");
}
int fq_hidden(char *why, int len) {
	int st = 0, fd[2]; pid_t pid; const char *tmp = getenv("TMPDIR"); snprintf(root, sizeof(root), "%s/fq-XXXXXX", tmp && strlen(tmp) < 120 ? tmp : "/tmp");
	if (pipe(fd) || !mkdtemp(root)) { snprintf(why, len, "no temporary folder"); return 1; }
	rootlen = strlen(root); why[0] = 0; fflush(0);
	if ((pid = fork()) == 0) { hidden(why, len); if (write(fd[1], why, len) != len) _exit(1); _exit(0); }
	if (pid < 0 || waitpid(pid, &st, 0) != pid || st || read(fd[0], why, len) != len) snprintf(why, len, "it crashed (status %#x)", st);
	close(fd[0]); close(fd[1]); wipe(root, 0); return why[0] != 0;
}
