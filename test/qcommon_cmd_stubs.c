/* The engine around the command buffer and the cvars (src/qcommon/cmd_test.zig):
 * the zone, the files, the game modules and the console, which answer at
 * random but the same for both sides and note every call.  Side 0 is the C
 * (ref_*), side 1 the Zig.  The commands added to run are the test's: they
 * look at their arguments and do what commands do in the game, from inside
 * the buffer running them: put more text in, run some now, tokenize another
 * line, add and remove commands (themselves too), set cvars and throw. */
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include <setjmp.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <ctype.h>
#include <math.h>

/* ---- the two sides ------------------------------------------------------ */
cvar_t *Cvar_Set2(const char *var_name, const char *value, qboolean force);
void Cbuf_InsertText(const char *text);
int Cvar_Flags(const char *var_name);
char *Cvar_InfoString_Big(int bit);
#define APIS(X) \
	X(void, Cbuf_Init, (void)) X(void, Cbuf_AddText, (const char *)) X(void, Cbuf_InsertText, (const char *)) \
	X(void, Cbuf_ExecuteText, (int, const char *)) X(void, Cbuf_Execute, (void)) X(int, Cmd_Argc, (void)) \
	X(char *, Cmd_Argv, (int)) X(void, Cmd_ArgvBuffer, (int, char *, int)) X(char *, Cmd_Args, (void)) \
	X(char *, Cmd_ArgsFrom, (int)) X(char *, Cmd_ArgsFromRaw, (int)) X(void, Cmd_ArgsBuffer, (char *, int)) \
	X(char *, Cmd_Cmd, (void)) X(void, Cmd_Args_Sanitize, (void)) X(void, Cmd_TokenizeString, (const char *)) \
	X(void, Cmd_TokenizeStringIgnoreQuotes, (const char *)) X(void, Cmd_AddCommand, (const char *, xcommand_t)) \
	X(void, Cmd_RemoveCommand, (const char *)) X(void, Cmd_CommandCompletion, (void (*)(const char *))) \
	X(void, Cmd_ExecuteString, (const char *)) X(void, Cmd_Init, (void)) X(cvar_t *, Cvar_FindVar, (const char *)) \
	X(float, Cvar_VariableValue, (const char *)) X(int, Cvar_VariableIntegerValue, (const char *)) \
	X(char *, Cvar_VariableString, (const char *)) X(void, Cvar_VariableStringBuffer, (const char *, char *, int)) \
	X(int, Cvar_Flags, (const char *)) X(void, Cvar_CommandCompletion, (void (*)(const char *))) \
	X(cvar_t *, Cvar_Get, (const char *, const char *, int)) X(cvar_t *, Cvar_Set2, (const char *, const char *, qboolean)) \
	X(void, Cvar_Set, (const char *, const char *)) X(void, Cvar_SetLatched, (const char *, const char *)) \
	X(void, Cvar_SetValue, (const char *, float)) X(void, Cvar_Reset, (const char *)) X(void, Cvar_ForceReset, (const char *)) \
	X(void, Cvar_SetCheatState, (void)) X(qboolean, Cvar_Command, (void)) X(void, Cvar_WriteVariables, (fileHandle_t)) \
	X(void, Cvar_Restart_f, (void)) X(char *, Cvar_InfoString, (int)) X(char *, Cvar_InfoString_Big, (int)) \
	X(void, Cvar_InfoStringBuffer, (int, char *, int)) X(void, Cvar_Register, (vmCvar_t *, const char *, const char *, int)) \
	X(void, Cvar_Update, (vmCvar_t *)) X(void, Cvar_Init, (void))
#define DECL(r, n, a) r ref_##n a;
APIS(DECL)
#define FIELD(r, n, a) r (*n) a;
typedef struct { APIS(FIELD) cvar_t *indexes; int *num; cvar_t **vars; cvar_t **cheats; int *modified; } api_t;
extern cvar_t ref_cvar_indexes[], cvar_indexes[], *ref_cvar_vars, *ref_cvar_cheats;
extern int ref_cvar_numIndexes, cvar_numIndexes, ref_cvar_modifiedFlags;
extern cvar_t *cvar_vars, *cvar_cheats;
#define REFI(r, n, a) ref_##n,
#define ZIGI(r, n, a) n,
static const api_t apis[2] = {
	{ APIS(REFI) ref_cvar_indexes, &ref_cvar_numIndexes, &ref_cvar_vars, &ref_cvar_cheats, &ref_cvar_modifiedFlags },
	{ APIS(ZIGI) cvar_indexes, &cvar_numIndexes, &cvar_vars, &cvar_cheats, &cvar_modifiedFlags },
};
void Cmd_PVstr_f(void); void ref_Cmd_PVstr_f(void);
void ref_cmd_reset(void); void ref_cvar_reset(void); void cmd_zig_reset(void); void cvar_zig_reset(void);
void ref_cmd_state(unsigned char **data, int *size, int *max, int *wait);
void cmd_zig_state(unsigned char **data, int *size, int *max, int *wait, int *pushed);

static int side, verbose;
#define A (&apis[side])
int cmd_stats[96];
static const char *stat_names[96] = { "operations", "injected errors", "command run", "command threw", "file execed", "file not found",
	"+vstr usage", "vstr usage", "buffer overflow (add)", "buffer overflow (insert)", "unexpected +vstr character", "command added twice",
	"cmdlist", "invalid cvar name", "two initial values", "read only", "write protected", "latched", "cheat protected", "cvar printed",
	"cvar at its default", "cvar not at its default", "latched printed", "toggle usage", "set usage", "setu usage", "sets usage",
	"seta usage", "reset usage", "too long to write", "cvarlist", "cvarsearch usage", "cvarsearch with a default", "info string full",
	"exec usage", "MAX_CVARS", "handle out of range", "vm value too long", "bad exec_when", "client game command", "server game command",
	"ui command", "forwarded to the server", "config line written", "tokens at the limit", "text past 8191", "Cmd_Args cut",
	"line cut", "wait holding the buffer", "user cvars thrown out", "latched value taken at Cvar_Get", "command removed itself",
	"run now from a command", "vm cvar updated", "cheat cvar reset", "set cut", "buffer filled exactly", "file with a 0 in it",
	0, 0, 0, "SetValue %f", "SetValue %i", "default from the code", 0,
	"Cmd_ArgsFrom cut", "a buffer run inside a command", "buffer before Cbuf_Init", 0, "line of 1023 exactly", 0 };
const char *cmd_stat_name(int i) { return i < 96 ? stat_names[i] : 0; }
#define HIT(i) do { if (!side) cmd_stats[i]++; } while (0)

/* ---- random numbers: the same for both sides ---------------------------- */
static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }
static void seed(unsigned s) { int i; rs = s * 0x9E3779B97F4A7C15ull + 0x1234567; for (i = 0; i < 4; i++) rnd(); }

/* ---- the trace ---------------------------------------------------------- */
static unsigned long long hash[2];
static jmp_buf jb;
static int calls, fail_at;
static char errtext[2][256];
static char bad[2][256];	/* what a side did that it may not, whatever the other did */
static void th(const void *p, size_t n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
static void note(const char *what) {
	th(what, strlen(what) + 1);
	if (verbose > 2) fprintf(stderr, "  %d %016llx %.300s%s", side, hash[side], what, strchr(what, '\n') ? "" : "\n");
}
static void notef(const char *fmt, ...) {
	static char b[40000]; va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	note(b);
}
static void boom(const char *s) { Q_strncpyz(errtext[side], s, sizeof(errtext[0])); longjmp(jb, 1); }
/* a call that could throw in the game: an error is injected at the nth */
static void tfail(const char *fmt, ...) {
	static char b[40000]; va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	note(b);
	if (++calls == fail_at) { HIT(1); boom("injected"); }
}
static void bads(const char *s) { if (!bad[side][0]) Q_strncpyz(bad[side], s, sizeof(bad[0])); }

static void seen(const char *f, const char *b) {
	static const struct { const char *s; int i; } t[] = {
		{ "execing", 4 }, { "couldn't exec", 5 }, { "+vstr <variablename1>", 6 }, { "vstr <variablename>", 7 },
		{ "Cbuf_AddText: overflow", 8 }, { "Cbuf_InsertText overflowed", 9 }, { "unexpected leading character", 10 },
		{ "already defined", 11 }, { "%i commands", 12 }, { "invalid cvar name", 13 }, { "given initial values", 14 },
		{ "is read only", 15 }, { "is write protected", 16 }, { "will be changed upon reloading", 17 }, { "is cheat protected", 18 },
		{ "\" is:\"", 19 }, { ", the default", 20 }, { " default:\"", 21 }, { "latched: ", 22 }, { "Usage: toggle", 23 },
		{ "Usage: set <", 24 }, { "Usage: setu", 25 }, { "Usage: sets", 26 }, { "Usage: seta", 27 }, { "Usage: reset", 28 },
		{ "too long to write", 29 }, { "total cvars", 30 }, { "Usage: cvarsearch", 31 }, { "[default=", 32 },
		{ "Info string length exceeded", 33 }, { "exec <filename>", 34 } };
	int i;
	for (i = 0; i < (int)(sizeof(t) / sizeof(t[0])); i++) if (strstr(f, t[i].s)) HIT(t[i].i);
	(void)b;
}

#define FMT(b) char b[40000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap)
void QDECL Com_Printf(const char *fmt, ...) { FMT(b); seen(fmt, b); notef("print %s", b); }
void QDECL Com_DPrintf(const char *fmt, ...) { FMT(b); seen(fmt, b); notef("dprint %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) {
	FMT(b);
	if (strstr(b, "MAX_CVARS")) HIT(35);
	if (strstr(b, "handle out of range")) HIT(36);
	if (strstr(b, "exceeds MAX_CVAR_VALUE_STRING")) HIT(37);
	if (strstr(b, "bad exec_when")) HIT(38);
	note("ERROR"); th(&code, 4); note(b); boom(b); abort();
}

/* ---- the zone: every block is known, and what holds it is checked ------- */
#define HS (1 << 16)
static struct { void *p; int kind; } live[2][HS];	/* kind 1: a small block, 2: a file */
static int nlive[2][3];
static char emptystr[2][1], numstr[2][10][2];
static unsigned hp(const void *p) { unsigned long long x = (uintptr_t)p; x ^= x >> 17; x *= 0x9E3779B97F4A7C15ull; return (unsigned)(x >> 40) & (HS - 1); }
static int find_live(int s, const void *p) { unsigned h = hp(p); while (live[s][h].p) { if (live[s][h].p == p) return (int)h; h = (h + 1) & (HS - 1); } return -1; }
static void track(void *p, int kind) {
	unsigned h = hp(p);
	if (HS / 2 <= nlive[side][1] + nlive[side][2]) { bads("too many blocks"); return; }
	while (live[side][h].p) h = (h + 1) & (HS - 1);
	live[side][h].p = p; live[side][h].kind = kind; nlive[side][kind]++;
}
static int untrack(const void *p, int kind) {
	int i = find_live(side, p), j, k;
	if (i < 0 || live[side][i].kind != kind) return 0;
	nlive[side][kind]--;
	for (j = i;;) {	/* close the gap (linear probing) */
		j = (j + 1) & (HS - 1);
		if (!live[side][j].p) break;
		k = (int)hp(live[side][j].p);
		if ((i <= j) ? (i < k && k <= j) : (i < k || k <= j)) continue;
		live[side][i] = live[side][j]; i = j;
	}
	live[side][i].p = NULL;
	return 1;
}
static int is_static(int s, const void *p) {
	return p == emptystr[s] || ((const char *)p >= &numstr[s][0][0] && (const char *)p < &numstr[s][10][0]);
}
void *S_Malloc(int size) { void *p = malloc(size); memset(p, 0xcd, size); track(p, 1); return p; }
char *CopyString(const char *in) {
	char *out;
	if (!in[0]) return emptystr[side];
	if (!in[1] && in[0] >= '0' && in[0] <= '9') { numstr[side][in[0] - '0'][0] = in[0]; return numstr[side][in[0] - '0']; }
	out = S_Malloc(strlen(in) + 1); strcpy(out, in);
	return out;
}
void Z_Free(void *p) {
	if (!p) Com_Error(ERR_DROP, "Z_Free: NULL pointer");
	if (is_static(side, p)) return;
	if (!untrack(p, 1)) { bads("freed a block it doesn't hold"); return; }
	memset(p, 0xdd, 1); free(p);
}
static void free_all(int s) {
	int i;
	for (i = 0; i < HS; i++) if (live[s][i].p) { free(live[s][i].p); live[s][i].p = NULL; }
	nlive[s][1] = nlive[s][2] = 0;
}

/* ---- the text the console, configs and binds give ----------------------- */
/* What may run what: a cvar's text (vstr) and a config's (exec) may only
 * name those after them, so nothing runs itself over and over, as it would
 * hang the game too.  v0 f0 v1 f1 v2 f2 v3, then the rest (100). */
static const char *ranked[] = { "v0", "f0", "v1", "f1", "v2", "f2", "v3" };
static int rank_of(const char *n) { int i; for (i = 0; i < 7; i++) if (!Q_stricmp(n, ranked[i])) return i; return 100; }
static const char *cvnames[] = { "v0", "V1", "v2", "v3", "a", "B", "sv_cheats", "cl_cdkey", "rconRecoveryPassword", "x\xe9y", "\x80hi",
	"rom1", "init1", "latch1", "cheat1", "arch1", "ui1", "si1", "Latch1", "bad;name", "bad\\name", "bad\"name", "", "user1", "user2",
	"a_rather_long_cvar_name_to_hash_somewhere_else", "MAX", "nr1" };
#define NCV ((int)(sizeof(cvnames) / sizeof(cvnames[0])))
static const char *cvname(void) { return cvnames[rn(NCV)]; }
static const char *hnames[] = { "h0", "h1", "H2", "h3", "h4", "h5", "+h0", "-h0", "echo", "vstr" };
typedef struct { char *p, *end; } out_t;
static void put(out_t *o, const char *s) { while (*s && o->p < o->end) *o->p++ = *s++; }
static void putn(out_t *o, int c, int n) { while (n-- > 0 && o->p < o->end) *o->p++ = (char)c; }
static void gen_value(out_t *o, int rank, int quotable);
static void target(out_t *o, int rank, int file) {	/* something after rank, or nothing */
	int i, n = 0, pick[8];
	for (i = 0; i < 7; i++) if (rank < i && (i & 1) == file) pick[n++] = i;
	if (!file) { if (rank < 100 && rn(3) == 0) { put(o, cvnames[4 + rn(4)]); return; } }
	if (!n) { put(o, file ? "nosuchfile" : "nosuchcvar"); return; }
	put(o, ranked[pick[rn(n)]]);
	if (file && rn(4) == 0) put(o, ".cfg");
}
/* one command's worth of text; flat: no vstr and no exec */
static void gen_cmd(out_t *o, int rank, int flat) {
	static const char *words[] = { "say", "foo", "+attack", "-attack", "kill", "connect", "\"quoted cmd\"", "a", "user1",
		"echo a*b x*", "echo /x a/b", "echo a/*b*/c */", "/slash" };
	char nm[64];
	switch (rn(22)) {
	case 0: case 1: put(o, "echo"); { int n = rn(4); while (n--) { put(o, " "); gen_value(o, 100, 1); } } break;
	case 2: put(o, "wait"); switch (rn(4)) { case 0: put(o, " 2"); break; case 1: put(o, " -3"); break; case 2: put(o, " 0"); break; } break;
	case 3: case 4: {
		static const char *sets[] = { "set", "seta", "sets", "setu", "SET" };
		int n = rn(4);
		put(o, sets[rn(5)]);
		if (rn(8)) { Q_strncpyz(nm, cvname(), sizeof(nm)); put(o, " "); put(o, nm); }
		else nm[0] = 0;
		while (n--) { put(o, " "); gen_value(o, rank_of(nm), 1); }
		if (rn(10) == 0) { put(o, " "); putn(o, 'a', 1); { int k = 300 + rn(500); while (k-- > 0 && o->p < o->end) { *o->p++ = ' '; *o->p++ = 'b'; } } }
		break; }
	case 5: { static const char *one[] = { "toggle", "reset", "toggle", "cvarsearch" }; put(o, one[rn(4)]); if (rn(6)) { put(o, " "); put(o, cvname()); } break; }
	case 6: Q_strncpyz(nm, cvname(), sizeof(nm)); put(o, nm); if (rn(2)) { put(o, " "); gen_value(o, rank_of(nm), 1); } break;
	case 7: put(o, rn(2) ? "cvarlist" : "cmdlist"); if (rn(2)) { static const char *f[] = { " *1", " v?", " h*", " V*", " [h]?" }; put(o, f[rn(5)]); } break;
	case 8: case 9:
		if (flat) { put(o, "echo flat"); break; }
		switch (rn(5)) {
		case 0: put(o, "vstr "); target(o, rank, 0); break;
		case 1: case 2: put(o, rn(2) ? "+vstr " : "-vstr "); target(o, rank, 0); put(o, " "); target(o, rank, 0); if (rn(4)) put(o, " 13 1234"); break;
		case 3: put(o, "vstr"); break;
		default: put(o, "+vstr"); break;
		}
		break;
	case 10:
		if (flat) { put(o, "echo flat"); break; }
		put(o, "exec");
		switch (rn(8)) {
		case 0: break;
		case 1: put(o, " empty"); break;
		case 2: put(o, " nul"); break;
		case 3: put(o, " big"); break;
		case 4: put(o, " a b"); break;
		default: put(o, " "); target(o, rank, 1); break;
		}
		break;
	case 11: case 12: case 13: put(o, hnames[rn(10)]); { int n = rn(4); while (n--) { put(o, " "); gen_value(o, 100, 1); } } break;
	case 14: put(o, words[rn(13)]); if (rn(2)) put(o, " hello there"); break;
	case 15: switch (rn(4)) { case 0: put(o, "// echo hidden"); break; case 1: put(o, "/* c */echo after"); break; case 2: put(o, "/* unterminated"); break; default: put(o, "echo a//b"); } break;
	case 16: put(o, "echo \"a;b\" \"c"); break;
	case 17: put(o, rn(2) ? "echo \xe9t\x01\xff \x7f" : "\xa0" "echo x"); break;
	case 18: put(o, "echo "); putn(o, 'x', rn(1200)); break;
	case 19: put(o, rn(6) ? "echo" : "cvar_restart"); break;
	case 20: put(o, rn(2) ? "cmdlist h" : "echo"); break;
	default: put(o, "echo "); putn(o, 'y', 1013 + rn(14)); break;
	}
}
static const char *seps[] = { " ", ";", "\n", " ; ", "\t;", "\r\n", "\r", ";;", "\n\n" };
static void gen_text(out_t *o, int rank, int flat) {
	int n = 1 + rn(5);
	while (n--) { gen_cmd(o, rank, flat); if (n || rn(2)) put(o, seps[rn(9)]); }
}
/* a value for a cvar of that rank; quotable: as one argument on a line */
static void gen_value(out_t *o, int rank, int quotable) {
	static const char *vals[] = { "0", "1", "-1", "3.5", "1e10", "nan", "-2147483648", "2147483648", "0x10", " 7", "", "word",
		"\xe9t\xe9", "-0", "0.9", "-0.9", "inf", "99999999999", "^1red", "7" };
	int q = quotable && rn(2);
	if (q) put(o, "\"");
	switch (rn(8)) {
	case 0: case 1: case 2: put(o, vals[rn(20)]); break;
	case 3: if (rank < 100) { char t[512]; out_t s = { t, t + (quotable ? 200 : 500) }; gen_text(&s, rank, 0); *s.p = 0;
		/* no quotes in a value: one left open would take in what comes after
		 * it on the line, which could name a cvar before this one; and as
		 * one argument, nothing that ends it */
		{ char *c; for (c = t; *c; c++) if (*c == '"') *c = '_'; }
		if (q) { char *c; for (c = t; *c; c++) if (*c == '\n' || *c == '\r') *c = ' '; }
		else if (quotable) { char *c; for (c = t; *c; c++) if (*c <= ' ' && *c > 0) *c = '_'; }
		put(o, t); } else put(o, "plain"); break;
	case 4: putn(o, 'z', 250 + rn(12)); break;
	case 5: put(o, "two words"); break;
	default: { char t[32]; snprintf(t, sizeof(t), "%d", rn(5) - 1); put(o, t); }
	}
	if (q) put(o, "\"");
}

/* ---- files ---------------------------------------------------------------- */
static int nread;
int FS_ReadFile(const char *qpath, void **buffer) {
	char *b; int r, len;
	tfail("read %s", qpath);
	if (!buffer) { bads("FS_ReadFile without a buffer"); return -1; }
	*buffer = NULL;
	if (40 < ++nread) return -1;
	b = malloc(140000);
	if (!Q_stricmp(qpath, "empty.cfg")) { b[0] = 0; len = 0; }
	else if (!Q_stricmp(qpath, "nul.cfg")) { memcpy(b, "echo before\0echo after\n", 24); len = 23; HIT(57); }
	else if (!Q_stricmp(qpath, "big.cfg")) { len = 100000 + rn(40000); memset(b, 'e', len); b[len] = 0; b[5] = '\n'; }
	else if ((r = rank_of(va("%.2s", qpath))) < 100 && (r & 1) && strlen(qpath) == 6) {
		out_t o = { b, b + 3000 }; gen_text(&o, r, 0); put(&o, "\n"); gen_text(&o, r, 0); *o.p = 0; len = (int)(o.p - b);
	} else { free(b); return -1; }
	track(b, 2);
	*buffer = b;
	return len;
}
void FS_FreeFile(void *buffer) {
	if (!buffer) Com_Error(ERR_FATAL, "FS_FreeFile( NULL )");
	if (!untrack(buffer, 2)) { bads("freed a file it doesn't hold"); return; }
	free(buffer);
}
int FS_Write(const void *buffer, int len, fileHandle_t f) {
	note("write"); th(&f, 4); th(&len, 4); th(buffer, len); HIT(43);
	if (len != (int)strlen(buffer)) bads("wrote other than the line");
	return len;
}

/* Com_Filter as common.c's, on * ? and [..] (not the thing tested) */
int Com_Filter(char *filter, char *name, int casesensitive) {
	if (!*filter) return !*name;
	if (*filter == '*') return Com_Filter(filter + 1, name, casesensitive) || (*name && Com_Filter(filter, name + 1, casesensitive));
	if (!*name) return 0;
	if (*filter == '?' || (casesensitive ? *filter == *name : tolower((unsigned char)*filter) == tolower((unsigned char)*name)))
		return Com_Filter(filter + 1, name + 1, casesensitive);
	return 0;
}

/* ---- the game modules, the client and the server --------------------------- */
static cvar_t clr, svr;
cvar_t *com_cl_running, *com_sv_running;
qboolean CL_GameCommand(void) { HIT(39); tfail("cgame %s", A->Cmd_Argv(0)); return rn(5) == 0; }
qboolean SV_GameCommand(void) { HIT(40); tfail("game %s", A->Cmd_Argv(0)); return rn(5) == 0; }
qboolean UI_GameCommand(void) { HIT(41); tfail("ui %s", A->Cmd_Argv(0)); return rn(5) == 0; }
void CL_ForwardCommandToServer(const char *string) {
	HIT(42); tfail("forward %s", string);
	if (1018 <= strlen(string)) HIT(47);
	if (strlen(string) == 1023) HIT(69);
}

/* ---- the test's commands ------------------------------------------------- */
static int budget, depth;
static void look(void) {
	int i, n = A->Cmd_Argc();
	notef("argc %d", n);
	for (i = 0; i < n; i++) note(A->Cmd_Argv(i));
	note(A->Cmd_Args()); note(A->Cmd_ArgsFrom(rn(4) - 1)); note(A->Cmd_ArgsFromRaw(rn(4) - 1)); note(A->Cmd_Cmd());
}
static void handler(int k) {
	char t[3000]; out_t o = { t, t + sizeof(t) - 1 };
	HIT(2);
	tfail("command h%d", k);
	look();
	if (budget-- <= 0) return;
	switch (rn(14)) {
	case 0: gen_text(&o, 100, 1); *o.p = 0; A->Cbuf_InsertText(t); break;
	case 1: gen_text(&o, 100, 1); *o.p = 0; A->Cbuf_AddText(t); break;
	case 2: gen_text(&o, 100, 1); *o.p = 0; A->Cmd_TokenizeString(t); look(); break;
	case 3: HIT(51); A->Cmd_RemoveCommand(A->Cmd_Argv(0)); break;
	case 4: A->Cmd_AddCommand(hnames[rn(10)], NULL); break;
	case 5: { const char *n = cvname(); gen_value(&o, rank_of(n), 0); *o.p = 0; A->Cvar_Set(n, t); break; }
	case 6: if (depth < 2) { HIT(52); depth++; gen_text(&o, 100, 1); *o.p = 0; A->Cbuf_ExecuteText(EXEC_NOW, t); depth--; } break;
	case 7: if (depth < 2) { HIT(66); depth++; A->Cbuf_ExecuteText(EXEC_NOW, rn(2) ? NULL : ""); depth--; } break;
	case 8: HIT(3); Com_Error(ERR_DROP, "command h%d threw", k); break;
	case 9: A->Cmd_Args_Sanitize(); look(); break;
	case 10: { const char *n = cvname(); gen_value(&o, rank_of(n), 0); *o.p = 0; A->Cvar_Get(n, t, rn(2) ? CVAR_ARCHIVE : 0); break; }
	case 11: notef("argv %s", A->Cmd_Argv(rn(8) - 2)); break;
	default: break;
	}
}
static void h0(void) { handler(0); } static void h1(void) { handler(1); } static void h2(void) { handler(2); }
static void h3(void) { handler(3); } static void h4(void) { handler(4); } static void h5(void) { handler(5); }
static xcommand_t hfns[] = { h0, h1, h2, h3, h4, h5 };

/* ---- what both hold, compared -------------------------------------------- */
static const char *got[2][4200]; static int ngot[2];
static void collect(const char *s) { if (ngot[side] < 4200) got[side][ngot[side]++] = s; }
static int same_str(const char *a, const char *b) { return a == b || (a && b && !strcmp(a, b)); }
static int idx(int s, const cvar_t *v) { return v ? (int)(v - apis[s].indexes) : -1; }
static const char *check_held(int s, const api_t *X) {
	/* every block is held by something, and nothing holds a block that isn't */
	int i, held = 0, j, n = *X->num;
	for (i = 0; i < n; i++) {
		cvar_t *v = &X->indexes[i];
		const char *ss[4] = { v->name, v->string, v->resetString, v->latchedString };
		for (j = 0; j < 4; j++) {
			if (!ss[j] || is_static(s, ss[j])) continue;
			if (find_live(s, ss[j]) < 0) return "a cvar holds a freed block";
			held++;
		}
	}
	for (i = 0; i < ngot[s]; i++) {
		if (is_static(s, got[s][i])) continue;
		if (find_live(s, got[s][i]) < 0) return "a command's name is a freed block";
		held++;
	}
	held += ngot[s];	/* the commands' own blocks */
	if (held != nlive[s][1]) return "a block is held by nothing (a leak)";
	if (nlive[s][2]) return "a file was left read";
	return NULL;
}
static const char *compare(void) {
	unsigned char *d0, *d1; int s0, s1, m0, m1, w0, w1, p1, i, n;
	const char *e;
	ref_cmd_state(&d0, &s0, &m0, &w0); cmd_zig_state(&d1, &s1, &m1, &w1, &p1);
	if (s0 != s1 || m0 != m1 || memcmp(d0, d1, s0)) {
		static char m[200]; int j = 0;
		while (j < s0 && j < s1 && d0[j] == d1[j]) j++;
		snprintf(m, sizeof(m), "the command buffer: %d of %d vs %d of %d, from %d", s0, m0, s1, m1, j);
		return m;
	}
	if (w0 != w1) return "the wait";
	if (w0) HIT(48);
	if (ref_Cmd_Argc() != Cmd_Argc()) return "argc";
	for (i = 0; i < Cmd_Argc(); i++) if (strcmp(ref_Cmd_Argv(i), Cmd_Argv(i))) return "argv";
	if (strcmp(ref_Cmd_Cmd(), Cmd_Cmd())) return "the line";
	for (side = 0; side < 2; side++) { ngot[side] = 0; A->Cmd_CommandCompletion(collect); }
	side = 0;
	if (ngot[0] != ngot[1]) return "the number of commands";
	for (i = 0; i < ngot[0]; i++) if (strcmp(got[0][i], got[1][i])) return "the commands, or their order";
	n = ref_cvar_numIndexes;
	if (n != cvar_numIndexes) return "the number of cvars";
	if (idx(0, ref_cvar_vars) != idx(1, cvar_vars)) return "the first cvar";
	if (idx(0, ref_cvar_cheats) != idx(1, cvar_cheats)) return "sv_cheats";
	if (ref_cvar_modifiedFlags != cvar_modifiedFlags) return "cvar_modifiedFlags";
	for (i = 0; i < n; i++) {
		cvar_t *a = &ref_cvar_indexes[i], *b = &cvar_indexes[i];
		if (!same_str(a->name, b->name) || !same_str(a->string, b->string) || !same_str(a->resetString, b->resetString)
			|| !same_str(a->latchedString, b->latchedString)) return "a cvar's strings";
		if (a->flags != b->flags || a->modified != b->modified || a->modificationCount != b->modificationCount) return "a cvar's flags or count";
		if (memcmp(&a->value, &b->value, 4) || a->integer != b->integer) return "a cvar's numbers";
		if (idx(0, a->next) != idx(1, b->next)) return "the cvar list";
		if (idx(0, a->hashNext) != idx(1, b->hashNext)) return "a hash chain";
		if (!a->name) HIT(49);
	}
	for (side = 0; side < 2; side++) {
		cvar_t *v; int k = 0;
		for (v = *A->vars; v; v = v->next) {
			if (n < ++k) { bads("the cvar list goes round"); break; }
			if (A->Cvar_FindVar(v->name) != v) { bads("a cvar can't be found"); break; }
		}
		if ((e = check_held(side, A))) bads(e);
	}
	side = 0;
	return NULL;
}

/* ---- the operations --------------------------------------------------------- */
static unsigned char vmbuf[2][sizeof(vmCvar_t) + 8];
static const int flagbits[] = { CVAR_ARCHIVE, CVAR_USERINFO, CVAR_SERVERINFO, CVAR_SYSTEMINFO, CVAR_INIT, CVAR_LATCH, CVAR_ROM,
	CVAR_USER_CREATED, CVAR_TEMP, CVAR_CHEAT, CVAR_NORESTART, CVAR_SERVER_CREATED };
static int flags(void) { int f = 0, i; for (i = 0; i < 12; i++) if (rn(6) == 0) f |= flagbits[i]; return f; }
static int namedflags(const char *n) {	/* what the names say, mostly */
	if (rn(4) == 0) return flags();
	if (!Q_stricmpn(n, "rom", 3)) return CVAR_ROM; if (!Q_stricmpn(n, "init", 4)) return CVAR_INIT;
	if (!Q_stricmpn(n, "latch", 5)) return CVAR_LATCH | CVAR_ARCHIVE; if (!Q_stricmpn(n, "cheat", 5)) return CVAR_CHEAT;
	if (!Q_stricmpn(n, "arch", 4)) return CVAR_ARCHIVE; if (!Q_stricmpn(n, "ui", 2)) return CVAR_USERINFO;
	if (!Q_stricmpn(n, "si", 2)) return CVAR_SERVERINFO | CVAR_SYSTEMINFO; if (!Q_stricmpn(n, "nr", 2)) return CVAR_NORESTART;
	return rn(3) ? 0 : CVAR_USER_CREATED;
}
static const float fvals[] = { 0, 1, -1, 0.5f, -0.5f, 1e10f, -2147483648.0f, 2147483648.0f, 2147483520.0f, 3.25f, -0.0f, 1e-7f, 123456789.0f, 16777217.0f, 0.1f };
static int pre_size, pre_max;	/* the buffer before the operation, the same for both sides */
static void op_cbuf(int k, char *t, out_t *o) {
	int size = pre_size, max = pre_max, l;
	if (!max) HIT(67);
	switch (k) {
	case 0: gen_text(o, -1, 0); *o->p = 0; tfail("add"); A->Cbuf_AddText(t); break;
	case 1: gen_text(o, -1, 0); *o->p = 0; tfail("insert"); A->Cbuf_InsertText(t); break;
	case 2: { int w = rn(6) - 1; if (w != EXEC_NOW) gen_text(o, -1, 0); *o->p = 0;
		tfail("execute text %d", w); A->Cbuf_ExecuteText(w, w == EXEC_NOW && rn(3) == 0 ? (rn(2) ? NULL : "") : t); break; }
	case 3: case 4: tfail("execute"); A->Cbuf_Execute(); break;
	case 5: /* to the end of the buffer exactly, and one past */
		l = max - size - 1 + rn(3) - 1;
		if (l < 0 || 140000 < l) l = rn(4);
		if (rn(2)) { memset(t, 'w', l); if (6 <= l) memcpy(t, "echo ", 5); t[l] = 0; A->Cbuf_AddText(t); if (size + l == max - 1) HIT(56); }
		else { l = l > 0 ? l - 1 + rn(2) : 0; memset(t, 'w', l); if (6 <= l) memcpy(t, "echo ", 5); t[l] = 0; A->Cbuf_InsertText(t); }
		break;
	default: /* a line about the limit, and one after it */
		put(o, "echo "); putn(o, 'q', 1012 + rn(14)); put(o, rn(2) ? ";h1 x\n" : "\nh2\n"); *o->p = 0;
		A->Cbuf_AddText(t); A->Cbuf_Execute(); break;
	}
}
static void op_tokens(int k, char *t, out_t *o) {
	char buf[64];
	int i;
	switch (k) {
	case 0: gen_text(o, -1, 0); break;
	case 1: { int n = 1020 + rn(8); for (i = 0; i < n; i++) put(o, rn(8) ? "a " : "\"\" "); break; }	/* about MAX_STRING_TOKENS */
	case 2: { int n = 8185 + rn(14); putn(o, 'b', 5); while (o->p - t < n) put(o, rn(3) ? " bcd" : " \"q x\""); break; }	/* about 8191 */
	case 3: putn(o, 'c', 9300 + rn(3000)); break;	/* past cmd_tokenized */
	case 4: { int n = 3 + rn(300); for (i = 0; i < n; i++) { put(o, "arg"); putn(o, 'd', rn(40)); put(o, " "); } break; }	/* past Cmd_Args */
	case 5: put(o, "  /* c */ \"q a\" b\"c\" d//e\n f"); break;
	case 6: /* fewer tokens than the line before, one with newlines over an old one */
		A->Cmd_TokenizeString("p q r s t u v");
		put(o, rn(2) ? "\"a\nb\nc\nd\" e" : "\"a\rb\rc\nd\ne\nf\""); break;
	case 7: /* MAX_STRING_TOKENS of them in 8191 characters: cmd_tokenized full */
		for (i = 0; i < 1024; i++) { putn(o, 'a' + i % 26, 7); put(o, " "); }
		o->p = t + 8191 - rn(3); break;
	default: if (rn(2)) { tfail("tokenize nothing"); A->Cmd_TokenizeString(NULL); look(); return; }
		put(o, "x"); break;
	}
	*o->p = 0;
	if (8191 < strlen(t)) HIT(45);
	tfail("tokenize");
	(rn(4) ? A->Cmd_TokenizeString : A->Cmd_TokenizeStringIgnoreQuotes)(t);
	if (A->Cmd_Argc() == MAX_STRING_TOKENS) HIT(44);
	if (strlen(A->Cmd_Args()) == MAX_STRING_CHARS - 1) HIT(46);
	if (strlen(A->Cmd_ArgsFrom(0)) == BIG_INFO_STRING - 1) HIT(65);
	look();
	notef("argv %s", A->Cmd_Argv(rn(2) ? -1 : 1 << 20));
	A->Cmd_ArgvBuffer(rn(4), buf, 1 + rn(20)); note(buf);
	A->Cmd_ArgsBuffer(buf, 1 + rn(60)); note(buf);
	if (rn(4) == 0) { A->Cmd_Args_Sanitize(); look(); }
}
static void op_cvar(int k, char *t, out_t *o) {
	const char *n = cvname();
	char buf[300];
	cvar_t *v;
	switch (k) {
	case 0: case 1: { int f; gen_value(o, rank_of(n), 0); *o->p = 0; f = namedflags(n);
		if ((v = ref_Cvar_FindVar(n))) {
			if (v->latchedString) HIT(50);
			if ((v->flags & CVAR_USER_CREATED) && !(f & CVAR_USER_CREATED) && t[0]) HIT(63);
		}
		v = A->Cvar_Get(n, t, f); notef("get %d", idx(side, v)); break; }
	case 2: gen_value(o, rank_of(n), 0); *o->p = 0; v = A->Cvar_Set2(rn(30) ? n : NULL, rn(8) ? t : NULL, rn(2)); notef("set2 %d", idx(side, v)); break;
	case 3: gen_value(o, rank_of(n), 0); *o->p = 0; A->Cvar_Set(n, t); break;
	case 4: gen_value(o, rank_of(n), 0); *o->p = 0; A->Cvar_SetLatched(n, t); break;
	case 5: { float f = rn(3) ? fvals[rn(15)] : (float)(rnd() / 1000.0) - 2e6f; if (rn(20) == 0) f = NAN; if (rn(20) == 0) f = INFINITY;
		A->Cvar_SetValue(n, f); if (f == (int)f && fabsf(f) < 2e9f) HIT(62); else HIT(61); break; }
	case 6: A->Cvar_Reset(n); break;
	case 7: A->Cvar_ForceReset(n); break;
	case 8: A->Cvar_Set("sv_cheats", rn(2) ? "0" : "1");
		for (v = ref_cvar_vars; v; v = v->next) if ((v->flags & CVAR_CHEAT) && strcmp(v->resetString, v->string)) HIT(54);
		A->Cvar_SetCheatState(); break;
	case 9: { float f = A->Cvar_VariableValue(n); th(&f, 4); notef("int %d str %s", A->Cvar_VariableIntegerValue(n), A->Cvar_VariableString(n));
		A->Cvar_VariableStringBuffer(n, buf, 1 + rn(40)); note(buf); notef("flags %d", A->Cvar_Flags(n)); notef("find %d", idx(side, A->Cvar_FindVar(n))); break; }
	case 10: ngot[side] = 0; A->Cvar_CommandCompletion(collect); { int i; for (i = 0; i < ngot[side]; i++) note(got[side][i]); } break;
	case 11: A->Cvar_WriteVariables(1 + rn(3)); break;
	case 12: if (rn(3) == 0) A->Cvar_Restart_f(); break;
	case 13: { static const int bits[] = { CVAR_SERVERINFO, CVAR_SYSTEMINFO, CVAR_USERINFO, CVAR_ARCHIVE, 0, -1 }; int b = bits[rn(6)];
		note(A->Cvar_InfoString(b)); note(A->Cvar_InfoString_Big(b)); A->Cvar_InfoStringBuffer(b, buf, 1 + rn(300)); note(buf); break; }
	case 14: { vmCvar_t *vc = (vmCvar_t *)(vmbuf[side] + rn(5)); gen_value(o, rank_of(n), 0); *o->p = 0;
		memset(vmbuf[side], 0x55, sizeof(vmbuf[0]));
		A->Cvar_Register(rn(6) ? vc : NULL, n, t, namedflags(n)); th(vmbuf[side], sizeof(vmbuf[0])); break; }
	case 15: { vmCvar_t *vc = (vmCvar_t *)(vmbuf[side] + rn(5)); int h = rn(8) ? rn(*A->num + 2) : (rn(2) ? -1 : 1 << 30);
		memset(vmbuf[side], 0, sizeof(vmbuf[0]));
		memcpy(&vc->handle, &h, 4); h = rn(3) - 1; memcpy(&vc->modificationCount, &h, 4);
		A->Cvar_Update(vc); th(vmbuf[side], sizeof(vmbuf[0])); HIT(53); break; }
	case 16: { /* many: up to MAX_CVARS */ int i, m = 100 + rn(700); char nm[16];
		for (i = 0; i < m; i++) { snprintf(nm, sizeof(nm), "m%d", *A->num); A->Cvar_Get(nm, rn(2) ? "1" : "many", rn(4) ? 0 : CVAR_SERVERINFO); } break; }
	case 17: { /* about the info string's limit */ int i; char nm[16];
		for (i = 0; i < 8; i++) { snprintf(nm, sizeof(nm), "si%d", i); memset(buf, 'i', 200); buf[100 + rn(100)] = 0; A->Cvar_Get(nm, buf, CVAR_SERVERINFO); A->Cvar_Set(nm, buf); }
		note(A->Cvar_InfoString(CVAR_SERVERINFO)); break; }
	case 18: { /* about the config line's limit */ memset(buf, 'k', 299); buf[299] = 0; v = A->Cvar_Get("arch1", "", CVAR_ARCHIVE);
		{ int l = 1024 - 10 - 5 + rn(3) - 1; char *s = malloc(l + 1); memset(s, 'K', l); s[l] = 0; A->Cvar_Set("arch1", s); free(s); }
		A->Cvar_WriteVariables(7); break; }
	default: switch (rn(3)) { case 0: A->Cvar_Get(NULL, "x", 0); break; case 1: A->Cvar_Get("x", NULL, 0); break; default: A->Cvar_Get(NULL, NULL, 0); } break;
	}
}
static void op_console(char *t, out_t *o) {
	gen_text(o, -1, 0); *o->p = 0;
	tfail("console");
	A->Cmd_ExecuteString(t);
}
static void op_commands(int k) {
	const char *n = hnames[rn(10)];
	switch (k) {
	case 0: A->Cmd_AddCommand(n, rn(5) ? hfns[rn(6)] : NULL); break;
	case 1: A->Cmd_RemoveCommand(n); break;
	case 2: ngot[side] = 0; A->Cmd_CommandCompletion(collect); { int i; for (i = 0; i < ngot[side]; i++) note(got[side][i]); } break;
	case 3: if (rn(4) == 0) { A->Cmd_Init(); A->Cvar_Init(); } break;
	case 4: A->Cmd_RemoveCommand(rn(2) ? "set" : "vstr"); break;
	default: /* +vstr's own function under another name: it looks at the first character */
		A->Cmd_AddCommand("pvstr", side ? Cmd_PVstr_f : ref_Cmd_PVstr_f); A->Cmd_ExecuteString(rn(2) ? "pvstr a b c d" : "pvstr a b"); break;
	}
}

static void setup(int nobuf) {
	static int once;
	int i;
	cmd_zig_reset(); cvar_zig_reset(); ref_cmd_reset(); ref_cvar_reset();
	free_all(0); free_all(1);
	for (side = 0; side < 2; side++) {
		unsigned long long r = rs;
		A->Cvar_Init();
		if (!nobuf) A->Cbuf_Init();	/* without: the buffer holds nothing */
		A->Cmd_Init();
		for (i = 0; i < 6; i++) A->Cmd_AddCommand(hnames[i], hfns[i]);
		rs = r;
	}
	side = 0;
	/* the first -vstr of all: nothing was pressed (C's flag is static) */
	if (!once) { once = 1; for (side = 0; side < 2; side++) A->Cmd_ExecuteString("-vstr nosuch nosuch 1 2"); side = 0; }
}

int cmd_run(unsigned seed_, int nops, int verbose_, char *why, int whylen) {
	static char t[2][160000];
	int i, s;
	verbose = verbose_;
	seed(seed_);
	setup(rn(8) == 0);
	hash[0] = hash[1] = 0;
	bad[0][0] = bad[1][0] = 0;
	for (i = 0; i < nops; i++) {
		int k = rn(100), fa = rn(4) == 0 ? 1 + rn(10) : 0, cl = rn(3), sv = rn(3);
		unsigned long long save;
		const char *e;
		{ unsigned char *d; int w; ref_cmd_state(&d, &pre_size, &pre_max, &w);
		  if (!pre_max && rn(50) == 0) { for (side = 0; side < 2; side++) A->Cbuf_Init(); side = 0; ref_cmd_state(&d, &pre_size, &pre_max, &w); } }
		save = rs;
		cmd_stats[0]++;
		for (s = 0; s < 2; s++) {
			side = s; rs = save; calls = 0; fail_at = fa; budget = 30; depth = 0; nread = 0; errtext[s][0] = 0;
			clr.integer = cl == 1; svr.integer = sv == 1;
			com_cl_running = cl ? &clr : NULL; com_sv_running = sv ? &svr : NULL;
			if (verbose > 1) fprintf(stderr, "op %d side %d kind %d\n", i, s, k);
			if (!setjmp(jb)) {
				out_t o = { t[s], t[s] + 150000 };
				if (k < 25) op_cbuf(k % 7, t[s], &o);
				else if (k < 37) op_tokens(k % 9, t[s], &o);
				else if (k < 75) op_cvar(k % 20, t[s], &o);
				else if (k < 92) op_console(t[s], &o);
				else op_commands(k % 6);
			}
		}
		side = 0;
		if (strcmp(errtext[0], errtext[1])) { snprintf(why, whylen, "errors: '%s' vs '%s'", errtext[0], errtext[1]); return i + 1; }
		if (hash[0] != hash[1]) { snprintf(why, whylen, "the calls differ"); return i + 1; }
		if ((e = compare())) { snprintf(why, whylen, "%s", e); return i + 1; }
		if (bad[0][0] || bad[1][0]) { snprintf(why, whylen, "C: %s; Zig: %s", bad[0], bad[1]); return i + 1; }
		{ int j; for (j = 0; j < ref_cvar_numIndexes; j++) { const char *s2 = ref_cvar_indexes[j].string; if (s2 && 1000 <= strlen(s2) && strlen(s2) < 1024) HIT(55); } }
	}
	return 0;
}
