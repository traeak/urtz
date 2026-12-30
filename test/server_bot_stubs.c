/* The engine around the bots (src/server/bot_test.zig): the server, memory,
 * cvars, the game and the bot library, which answer at random but the same for
 * both sides and note what they are given.  Side 0 is the C (ref_*), side 1 the
 * Zig.  The table that each side gives the bot library (GetBotLibAPI) is kept
 * and everything in it called.  The debug polygons' memory has a guard after it,
 * and the clients one slot too many at both ends. */
#include "../code/server/server.h"
#include "../code/botlib/botlib.h"
#include <math.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>

serverStatic_t svs, ref_svs;
vm_t *gvm, *ref_gvm;
extern int bot_enable, ref_bot_enable;
botlib_export_t *botlib_export, *ref_botlib_export;
static cvar_t maxclients, privates; cvar_t *sv_maxclients = &maxclients, *sv_privateClients = &privates;
#define CALL(f) (side ? f : ref_##f)
#define SS_ (side ? &svs : &ref_svs)
#define GVM (side ? &gvm : &ref_gvm)
#define ENABLE (side ? &bot_enable : &ref_bot_enable)
#define LIB (side ? &botlib_export : &ref_botlib_export)
typedef void (*draw_t)(int, int, float *);
int ref_SV_BotAllocateClient(void); void ref_SV_BotFreeClient(int); int ref_SV_BotGetConsoleMessage(int, char *, int); int ref_SV_BotGetSnapshotEntity(int, int); void ref_SV_BotFrame(int);
int ref_SV_BotLibSetup(void); int ref_SV_BotLibShutdown(void); void ref_SV_BotInitCvars(void); void ref_SV_BotInitBotLib(void); void SV_BotInitBotLib(void);
int ref_BotImport_DebugPolygonCreate(int, int, vec3_t *); void ref_BotImport_DebugPolygonDelete(int); void ref_BotDrawDebugPolygons(draw_t, int); void BotDrawDebugPolygons(draw_t, int);

static int side, verbose;
#define STATS(X) X(OPS, "operations") X(INJECT, "injected errors") X(ALLOC, "bots given a slot") X(NOSLOT, "no slot for a bot") X(PRIVATE, "bots kept from private slots") X(PRIVATEBIG, "more private slots than slots") X(PRIVATENEG, "private slots below 0") \
 X(FREED, "bots removed") X(FREEBAD, "bad bots removed") X(NOENTITY, "a bot without an entity") X(MSG, "commands read") X(NOMSG, "no command to read") X(EMPTYMSG, "empty commands") X(ENT, "snapshot entities") X(NOENT, "no such snapshot entity") X(ENTWRAP, "snapshot entities past the ring's end") \
 X(FRAME, "frames") X(OFF, "bots off") X(NOGAME, "no game") X(NOLIB, "no bot library") X(SETUP, "bot library set up") X(SHUTDOWN, "bot library shut down") X(INIT, "bot library given the engine") X(CVARS, "cvars made") \
 X(MAXNEG, "polygons below 0") X(MAXNONE, "no polygons at all") X(MAXBIG, "too many polygons") X(NOMEM, "polygons not allocated") X(POLY, "polygons") X(POLYFULL, "no polygon left") X(POLYNONE, "polygons without memory") X(POLYBAD, "bad number of points") X(POLYMOST, "polygons of 128 points") \
 X(BADID, "bad polygon numbers") X(LINE, "lines") X(LINEUP, "upright lines") X(LINEPOINT, "lines of no length") X(LINENAN, "lines that aren't numbers") X(DRAWN, "polygons drawn") X(AREAS, "areas shown") X(NOHOST, "areas without a host") X(NOSERVER, "areas without a server") \
 X(CMD, "bots' commands") X(CMDBAD, "commands of nobody") X(TRACE, "traces") X(TURNED, "turned models") X(STRAIGHT, "models not turned") X(PRINT, "prints") X(EXITS, "errors of the bot library") X(MARKED, "hunk marked") X(MEMORY, "memory taken")
#define X(id, text) ST_##id,
enum { STATS(X) NSTATS };
#undef X
#define X(id, text) text,
static const char *stat_names[] = { STATS(X) 0 };
#undef X
int bot_stats[NSTATS];
const char *bot_stat_name(int i) { return i < NSTATS ? stat_names[i] : 0; }
#define HIT(id) do { if (!side) bot_stats[ST_##id]++; } while (0)

static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }
static void seed(unsigned s) { int i; rs = s * 0x9E3779B97F4A7C15ull + 0x1234567; for (i = 0; i < 4; i++) rnd(); }

/* ---- the trace -------------------------------------------------------- */
static unsigned long long hash[2];
static jmp_buf jb;
static int calls, fail_at;
static char errtext[2][256], wrong[256];
static void th(const void *p, long n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
static void note(const char *what) { th(what, strlen(what) + 1); if (verbose > 2) fprintf(stderr, "  %d %016llx %.300s\n", side, hash[side], what); }
static void boom(const char *s) { Q_strncpyz(errtext[side], s, sizeof(errtext[0])); longjmp(jb, 1); }
static void bad(const char *what) { if (!wrong[0]) Com_sprintf(wrong, sizeof(wrong), "side %d: %s", side, what); }
static void tf(const char *fmt, ...) { static char b[8000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); note(b); }
static void can_fail(void) { if (++calls == fail_at) { HIT(INJECT); boom("injected"); } }
#define TF(...) do { tf(__VA_ARGS__); can_fail(); } while (0)
#define FMT(b) static char b[8000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap)
void QDECL Com_Printf(const char *fmt, ...) { FMT(b); TF("print %s", b); }
void QDECL Com_DPrintf(const char *fmt, ...) { FMT(b); TF("dprint %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) { FMT(b); tf("ERROR %d %s", code, b); boom(b); abort(); }
/* (which NaN it is doesn't matter) */
static void F(const float *f, int n) { for (; n > 0; n--, f++) { float v = *f != *f ? 12345678 : *f; th(&v, 4); } }

/* ---- memory, the polygons' with a guard behind it --------------------------- */
#define GUARD 4096
static struct { byte *p; int size; } mem[2]; static int nomem;
static void guarded(void) { int i; if (mem[side].p) for (i = 0; i < GUARD; i++) if (mem[side].p[mem[side].size + i] != 0xa5) { bad("written past the polygons"); return; } }
void *Z_Malloc(int size) {
	tf("Z_Malloc %d", size); if (size < 0) Com_Error(ERR_DROP, "Z_Malloc: bad size"); if (mem[side].p) bad("the old polygons are still there");
	if (nomem) { HIT(NOMEM); Com_Error(ERR_FATAL, "Z_Malloc: out of memory"); }
	mem[side].p = malloc(size + GUARD); mem[side].size = size; memset(mem[side].p, 0, size); memset(mem[side].p + size, 0xa5, GUARD); return mem[side].p;
}
static char pool[2][64];
void Z_Free(void *p) { tf("Z_Free"); if (p == pool[side]) return; if (!p || p != mem[side].p) { bad("freed what isn't held"); return; } guarded(); memset(p, 0xee, mem[side].size); free(p); mem[side].p = NULL; }
void *Z_TagMalloc(int size, int tag) { TF("Z_TagMalloc %d %d", size, tag); HIT(MEMORY); return pool[side]; }
int Z_AvailableMemory(void) { TF("Z_AvailableMemory"); return rnd(); }
static int marked; qboolean Hunk_CheckMark(void) { TF("Hunk_CheckMark"); if (marked) HIT(MARKED); return marked; }
#undef Hunk_Alloc
void *Hunk_Alloc(int size, ha_pref pref) { TF("Hunk_Alloc %d %d", size, pref); return pool[side]; }
void *Hunk_AllocDebug(int size, ha_pref pref, char *label, char *f, int line) { return Hunk_Alloc(size, pref); }

/* ---- the engine and the server ------------------------------------------------ */
typedef struct { cvar_t v; char name[40]; } stubcvar_t;
static stubcvar_t cvs[2][40]; static char areas[2][20]; static int maxpolys;
static stubcvar_t *find(int s, const char *n) { int i; for (i = 0; cvs[s][i].name[0]; i++) if (!strcmp(cvs[s][i].name, n)) return &cvs[s][i]; if (i >= 38) abort(); Q_strncpyz(cvs[s][i].name, n, 40); cvs[s][i].v.string = areas[s]; return &cvs[s][i]; }
cvar_t *Cvar_Get(const char *n, const char *v, int f) { tf("Cvar_Get %s %s %d", n, v, f); return &find(side, n)->v; } /* (no error: they are kept between scenarios) */
int Cvar_VariableIntegerValue(const char *n) { TF("Cvar_VariableIntegerValue %s", n); return maxpolys; }
#define MAXE 64
static sharedEntity_t ents[2][MAXE];
sharedEntity_t *SV_GentityNum(int n) { TF("SV_GentityNum %d", n); if (n < 0 || n >= SS_->numClients) bad("not a client's entity"); return &ents[side][n & 63]; }
static int slot(client_t *c) { return (int)(c - SS_->clients); }
static float rf(void) { return rn(3) ? (rn(20001) - 10000) / 64.0f : (float)rn(3) - 1; }
static void some_trace(trace_t *t) { int i; memset(t, 0, sizeof(*t)); t->allsolid = rn(3) ? rn(2) : (int)rnd(); t->startsolid = rn(3) ? rn(2) : (int)rnd(); t->fraction = rf(); for (i = 0; i < 3; i++) { t->endpos[i] = rf(); t->plane.normal[i] = rf(); } t->plane.dist = rf(); t->plane.signbits = rnd(); t->plane.type = rnd(); t->surfaceFlags = rnd(); t->contents = rnd(); t->entityNum = rnd(); HIT(TRACE); }
void SV_Trace(trace_t *t, const vec3_t a, vec3_t b, vec3_t c, const vec3_t d, int pass, int mask, int capsule) { tf("SV_Trace %d %d %d", pass, mask, capsule); F(a, 3); if (b) F(b, 3); if (c) F(c, 3); F(d, 3); can_fail(); some_trace(t); }
void SV_ClipToEntity(trace_t *t, const vec3_t a, const vec3_t b, const vec3_t c, const vec3_t d, int num, int mask, int capsule) { tf("SV_ClipToEntity %d %d %d", num, mask, capsule); F(a, 3); if (b) F(b, 3); if (c) F(c, 3); F(d, 3); can_fail(); some_trace(t); }
int SV_PointContents(const vec3_t p, int pass) { tf("SV_PointContents %d", pass); F(p, 3); can_fail(); return rnd(); }
qboolean SV_inPVS(const vec3_t a, const vec3_t b) { tf("SV_inPVS"); F(a, 3); F(b, 3); can_fail(); return rn(3) ? rn(2) : (int)rnd(); }
static char entities[] = "{ }"; char *CM_EntityString(void) { TF("CM_EntityString"); return entities; }
clipHandle_t CM_InlineModel(int i) { TF("CM_InlineModel %d", i); return rnd(); }
void CM_ModelBounds(clipHandle_t h, vec3_t a, vec3_t b) { int i; TF("CM_ModelBounds %d", h); for (i = 0; i < 3; i++) { a[i] = rf(); b[i] = rf(); } }
void SV_ExecuteClientCommand(client_t *c, const char *s, qboolean ok) { TF("SV_ExecuteClientCommand %d %s %d", slot(c), s, ok); HIT(CMD); if (slot(c) < 0 || slot(c) >= SS_->numClients) bad("nobody's command"); }
void SV_SendServerCommandString(client_t *c, const char *s) { bad("SV_SendServerCommand"); }
void SV_LogPrintString(const char *s) { bad("SV_LogPrintf"); }
int FS_FOpenFileByMode(const char *n, fileHandle_t *f, fsMode_t m) { return 0; } int FS_Read2(void *b, int len, fileHandle_t f) { return 0; } int FS_Write(const void *b, int len, fileHandle_t f) { return 0; }
void FS_FCloseFile(fileHandle_t f) {} int FS_Seek(fileHandle_t f, long o, int from) { return 0; }
/* (only for the flag carriers of a game that is known: src/server/botaid_test.zig) */
playerState_t *SV_GameClientNum(int n) { bad("a player asked for"); return 0; }
void *VM_ExplicitArgPtr(vm_t *vm, intptr_t at) { bad("the game's memory looked at"); return 0; }
intptr_t QDECL VM_Call(vm_t *vm, int call, ...) { va_list ap; int a; va_start(ap, call); a = va_arg(ap, int); va_end(ap); TF("VM_Call %d %d", call, a); if (vm != *GVM || !vm) bad("not this game"); HIT(FRAME); return 0; }

/* ---- the bot library ------------------------------------------------------------ */
static int lib_setup(void) { TF("BotLibSetup"); HIT(SETUP); return rnd(); }
static int lib_shutdown(void) { TF("BotLibShutdown"); HIT(SHUTDOWN); return rnd(); }
static int lib_set(char *n, char *v) { TF("BotLibVarSet %s %s", n, v); return 0; }
static int lib_test(int what, char *s, vec3_t o, vec3_t a) { tf("Test %d %d", what, s != NULL); F(o, 3); F(a, 3); if (o != ents[side][0].r.currentOrigin || a != ents[side][0].r.currentAngles) bad("not the host's place"); HIT(AREAS); can_fail(); return 0; }
static botlib_export_t lib = { .BotLibSetup = lib_setup, .BotLibShutdown = lib_shutdown, .BotLibVarSet = lib_set, .Test = lib_test };
static botlib_import_t table[2];
botlib_export_t *GetBotLibAPI(int version, botlib_import_t *t) {
	TF("GetBotLibAPI %d", version); table[side] = *t; HIT(INIT);
	if (t->FS_FOpenFile != FS_FOpenFileByMode || t->FS_Read != FS_Read2 || t->FS_Write != FS_Write || t->FS_FCloseFile != FS_FCloseFile || t->FS_Seek != FS_Seek || t->AvailableMemory != Z_AvailableMemory) bad("the files or the memory");
	return &lib;
}
static void draw(int color, int n, float *p) { tf("poly %d %d", color, n); if (n < 0 || n > 128) bad("points"); else F(p, n * 3); HIT(DRAWN); }

/* ---- operations -------------------------------------------------------------------- */
static const char *opname; static client_t *slots[2];
static int polygon(void) { static const int edge[] = { -1, 0, 1, 2, 8191, 4095, 4096, 0x7fffffff, (int)0x80000000, 60 }; int i = rn(5) ? rn(maxpolys > 0 && maxpolys < 20 ? maxpolys : 8) : edge[rn(10)], n = maxpolys < 0 ? 0 : maxpolys > 4096 ? 4096 : maxpolys; if (i < 0 || i >= n) HIT(BADID); return i; }
static void world(void) {
	int i, k, n = SS_->numClients; serverStatic_t *SS = SS_; opname = "world";
	for (i = 0; i < n; i++) { client_t *c = &slots[side][i + 1]; c->state = rn(3) ? CS_ACTIVE : rn(5); c->reliableAcknowledge = rn(9) ? rn(200) : (int)rnd(); c->reliableSequence = c->reliableAcknowledge + rn(4); for (k = 0; k < 4; k++) Q_strncpyz(c->reliableCommands[rn(MAX_RELIABLE_COMMANDS)], rn(3) ? va("chat \"%d\"", rn(9999)) : "", 99);
		strcpy(c->reliableCommands[(c->reliableAcknowledge + 1) & (MAX_RELIABLE_COMMANDS - 1)], rn(4) ? "print \"a longer one\"" : ""); Q_strncpyz(c->name, "bot", 4); c->gentity = rn(4) ? &ents[side][i] : NULL; c->lastUsercmd.buttons = rn(4); c->netchan.outgoingSequence = rnd();
		{ clientSnapshot_t *f = &c->frames[c->netchan.outgoingSequence & PACKET_MASK]; f->num_entities = rn(40); f->first_entity = rn(3) ? rn(90) : rn(1 << 30); } }
	for (i = 0; i < MAXE; i++) { ents[side][i].r.svFlags = rnd(); for (k = 0; k < 3; k++) { ents[side][i].r.currentOrigin[k] = rf(); ents[side][i].r.currentAngles[k] = rf(); } }
	for (i = 0; i < SS->numSnapshotEntities; i++) SS->snapshotEntities[i].number = rn(1024);
	SS->time = rnd(); SS->clients = rn(12) ? slots[side] + 1 : NULL; *GVM = rn(4) ? (vm_t *)(size_t)(0x1000 + side) : NULL; *ENABLE = rn(4) ? rn(3) : 0; *LIB = rn(6) ? &lib : NULL;
	privates.integer = rn(3) ? rn(n + 1) : rn(2) ? -1 - rn(3) : n + rn(4); marked = rn(4) == 0;
	find(side, "bot_debug")->v.integer = rn(2); find(side, "bot_reachability")->v.integer = rn(2); find(side, "bot_groundonly")->v.integer = rn(2); sprintf(areas[side], "%d", rn(90));
}
static void point(float *p) { int i; for (i = 0; i < 3; i++) p[i] = rf(); }
static void op(void) {
	int k = rn(100), i, n = SS_->numClients; vec3_t a, b, c, d, pts[130]; botlib_import_t *t = &table[side]; char buf[200]; serverStatic_t *SS = SS_;
	memset(buf, 0x77, sizeof(buf)); point(a); point(b); point(c); point(d);
	if (k < 12) world();
	else if (k < 18) {
		opname = "init"; maxpolys = rn(6) ? 1 + rn(9) : rn(3) ? -rn(3) : rn(2) ? 4090 + rn(12) : rn(2) ? 2774500 + rn(99) : (int)rnd(); nomem = rn(6) == 0;
		if (maxpolys < 0) HIT(MAXNEG); else if (maxpolys == 0) HIT(MAXNONE); else if (maxpolys > 4096) HIT(MAXBIG);
		CALL(SV_BotInitBotLib)(); if (*LIB != &lib) bad("the bot library isn't kept");
	}
	else if (k < 24) { opname = "draw"; if (*ENABLE && find(side, "bot_debug")->v.integer && *LIB && mem[side].p) { if (!SS->clients) HIT(NOSERVER); else if (!SS->clients[0].gentity) HIT(NOHOST); } CALL(BotDrawDebugPolygons)(draw, rn(9)); }
	else if (k < 26) { opname = "frame"; if (!*ENABLE) HIT(OFF); else if (!*GVM) HIT(NOGAME); CALL(SV_BotFrame)(rnd()); }
	else if (k < 28) { opname = "set up"; if (!*LIB) HIT(NOLIB); tf("%d", rn(2) ? CALL(SV_BotLibSetup)() : CALL(SV_BotLibShutdown)()); }
	else if (k < 29) { opname = "cvars"; HIT(CVARS); CALL(SV_BotInitCvars)(); }
	else if (k < 34) {
		opname = "print"; HIT(PRINT); i = rn(9) ? rn(8) - 1 : (int)rnd(); if (i == PRT_EXIT) HIT(EXITS);
		if (!t->Print) return; if (rn(4)) t->Print(i, "%s is %d %5.2f\n", "a thing", rn(99), rf()); else { static char lng[3000]; memset(lng, 'y', 2990); t->Print(i, "%s", lng); }
	}
	else if (k < 48) {
		if (k & 1) { opname = "lib polygon"; if (!t->DebugPolygonCreate) return; } else opname = "polygon";
		i = rn(4) ? rn(9) : rn(3) ? 120 + rn(10) : rn(2) ? -1 : (int)rnd(); if (i < 0 || i > 128) HIT(POLYBAD); else if (i == 128) HIT(POLYMOST);
		for (n = 0; n < 130; n++) point(pts[n]);
		n = k & 1 ? t->DebugPolygonCreate(rn(99), i, pts) : CALL(BotImport_DebugPolygonCreate)(rn(99), i, pts); tf("= %d", n); if (n) HIT(POLY); else if (!mem[side].p) HIT(POLYNONE); else if (i >= 0 && i <= 128) HIT(POLYFULL);
	}
	else if (k < 54) { opname = "delete"; i = polygon(); n = rn(3); if (n == 0) CALL(BotImport_DebugPolygonDelete)(i); else if (t->DebugPolygonDelete) { if (n == 1) t->DebugPolygonDelete(i); else t->DebugLineDelete(i); } }
	else if (k < 64 || (k < 88 && !SS->clients)) {
		opname = "line"; if (!t->DebugLineShow) return; i = rn(4) ? polygon() : t->DebugLineCreate(); tf("line %d", i); HIT(LINE); n = rn(9);
		if (n == 0) { VectorCopy(a, b); HIT(LINEPOINT); } else if (n < 3) { VectorCopy(a, b); b[2] += 1 + rf() * rf(); HIT(LINEUP); if (n == 2) { b[0] += (b[2] - a[2]) * (0.14f + rn(30) / 10000.0f); } } /* (0.99 is a slope of 0.1425) */
		else if (n == 3) { (rn(2) ? a : b)[rn(3)] = rn(2) ? NAN : rn(2) ? INFINITY : -INFINITY; HIT(LINENAN); }
		t->DebugLineShow(i, a, b, rn(99));
	}
	else if (k < 69) { int before = -1; opname = "allocate"; if (privates.integer >= n) HIT(PRIVATEBIG); if (privates.integer < 0) HIT(PRIVATENEG); for (i = 0; i < n && i < privates.integer; i++) if (SS->clients[i].state == CS_FREE) before = i;
		i = CALL(SV_BotAllocateClient)(); tf("= %d", i); if (i < 0) HIT(NOSLOT); else { HIT(ALLOC); if (before >= 0) HIT(PRIVATE); if (i >= n || i < privates.integer || SS->clients[i].gentity != &ents[side][i]) bad("the slot"); } }
	else if (k < 73) { opname = "free"; i = rn(6) ? rn(n) : rn(2) ? -1 : n; if (i < 0 || i >= n) HIT(FREEBAD); else if (!SS->clients[i].gentity) HIT(NOENTITY); CALL(SV_BotFreeClient)(i); HIT(FREED); }
	else if (k < 80) { client_t *cl; opname = "message"; cl = &SS->clients[i = rn(n)]; calls = cl->reliableAcknowledge == cl->reliableSequence; k = CALL(SV_BotGetConsoleMessage)(i, buf, 1 + rn(60)); tf("= %d", k); th(buf, sizeof(buf)); if (k) HIT(MSG); else if (calls) HIT(NOMSG); else HIT(EMPTYMSG); }
	else if (k < 85) { clientSnapshot_t *f; opname = "snapshot"; i = rn(n); f = &SS->clients[i].frames[SS->clients[i].netchan.outgoingSequence & PACKET_MASK]; n = rn(5) ? rn(f->num_entities) : rn(3) - 1 + rn(2) * f->num_entities; if (n < 0 || n >= f->num_entities) HIT(NOENT); else { HIT(ENT); if (f->first_entity + n >= SS->numSnapshotEntities) HIT(ENTWRAP); } tf("= %d", CALL(SV_BotGetSnapshotEntity)(i, n)); }
	else if (!t->Trace) return;
	else if (k < 88) { opname = "command"; i = rn(4) ? rn(n) : rn(3) == 0 ? -1 : rn(2) ? n : (int)rnd(); if (i < 0 || i >= n) HIT(CMDBAD); t->BotClientCommand(i, "say hi"); }
	else if (k < 92) { bsp_trace_t r; opname = "trace"; memset(&r, 0x5c, sizeof(r)); if (k & 1) t->Trace(&r, a, rn(3) ? b : NULL, rn(3) ? c : NULL, d, rnd(), rnd()); else t->EntityTrace(&r, a, rn(3) ? b : NULL, rn(3) ? c : NULL, d, rnd(), rnd()); th(&r, sizeof(r)); }
	else if (k < 96) { static vec3_t turned[] = { { 0, 0, 0 }, { 0, 0, 0 }, { 1, 0, 0 }, { 0, -2, 0 }, { 0, 0, 3 }, { -0.0f, 0, 0 } }; vec3_t x, y, z; opname = "model"; i = rn(6); if (i > 1 && i < 5) HIT(TURNED); else HIT(STRAIGHT); memset(x, 7, 12); memset(y, 7, 12); memset(z, 7, 12); n = rn(9);
		t->BSPModelMinsMaxsOrigin(rnd(), turned[i], n == 0 ? NULL : x, n == 1 ? NULL : y, n == 2 ? NULL : z); F(x, 3); F(y, 3); F(z, 3); }
	else { opname = "the engine"; tf("%d", t->PointContents(a)); tf("%d", t->inPVS(a, b)); if (t->BSPEntityData() != entities) bad("the entities"); if (t->GetMemory(rn(2) ? rn(999) : (int)rnd()) != pool[side]) bad("memory"); t->FreeMemory(pool[side]); tf("%d", t->AvailableMemory()); if (t->HunkAlloc(rnd()) != pool[side]) bad("the hunk"); }
}

static int compare(char *why, int len) {
	int i; const client_t *x = slots[0], *y = slots[1];
	if (wrong[0]) { Com_sprintf(why, len, "%s: %s", opname, wrong); return 1; }
	if (strcmp(errtext[0], errtext[1])) { Com_sprintf(why, len, "%s: error '%s' / '%s'", opname, errtext[0], errtext[1]); return 1; }
	if (hash[0] != hash[1]) { Com_sprintf(why, len, "%s: the calls or results differ", opname); return 1; }
	for (i = 0; i < svs.numClients + 2; i++, x++, y++) if (x->state != y->state || strcmp(x->name, y->name) || x->lastPacketTime != y->lastPacketTime || x->rate != y->rate || x->netchan.remoteAddress.type != y->netchan.remoteAddress.type || x->reliableAcknowledge != y->reliableAcknowledge || (x->gentity ? x->gentity - ents[0] : -1) != (y->gentity ? y->gentity - ents[1] : -1)) { Com_sprintf(why, len, "%s: client %d", opname, i - 1); return 1; }
	for (side = 0; side < 2; side++) { const client_t *g = slots[side]; if (g->state || g[svs.numClients + 1].state || g->rate || g[svs.numClients + 1].rate) { Com_sprintf(why, len, "%s: side %d: a client that isn't one", opname, side); return 1; } }
	if (memcmp(ents[0], ents[1], sizeof(ents[0]))) { Com_sprintf(why, len, "%s: entities", opname); return 1; }
	if (mem[0].size != mem[1].size || !mem[0].p != !mem[1].p || bot_enable != ref_bot_enable || (botlib_export != NULL) != (ref_botlib_export != NULL)) { Com_sprintf(why, len, "%s: the polygons, bot_enable or the bot library", opname); return 1; }
	return 0;
}

/* sv_maxclients is only for the next map: before every operation each side finds
 * another wrong number in it, so whatever goes by it does different things */
static int decoy(int i, int n) { unsigned h = (i + 1) * 2654435761u; int d[7] = { n, n - 1, 0, -1, n + 1, 64, 1 << 20 }; return d[((h >> 16) % 7 + (side ? 1 + (h >> 8) % 6 : 0)) % 7]; }
int bot_run(unsigned s, int nops, int verb, char *why, int whylen) {
	int i, failed = 0, n; unsigned long long keep; static entityState_t ring[2][97];
	verbose = verb; wrong[0] = 0; seed(s); n = 1 + rn(8);
	for (side = 0; side < 2; side++) {
		seed(s); memset(SS_, 0, sizeof(*SS_)); if (!slots[side]) slots[side] = malloc(sizeof(client_t) * 10); memset(slots[side], 0, sizeof(client_t) * 10); memset(ents[side], 0, sizeof(ents[side]));
		SS_->numClients = n; SS_->snapshotEntities = ring[side]; SS_->numSnapshotEntities = 97; fail_at = 0; world();
	}
	seed(s ^ 0x5555);
	for (i = 0; i < nops && !failed; i++) {
		unsigned os = rnd(); int inject = rn(10) == 0 ? 1 + rn(4) : 0, mp = maxpolys, nm = nomem, pv = privates.integer, mk = marked; keep = rs;
		for (side = 0; side < 2; side++) {
			maxpolys = mp; nomem = nm; privates.integer = pv; marked = mk; calls = 0; fail_at = inject; hash[side] = 1; errtext[side][0] = 0; seed(os); maxclients.integer = decoy(i, svs.numClients);
			if (setjmp(jb) == 0) op();
			guarded(); if (verbose > 1 && !side) fprintf(stderr, "op %d: %s%s%s\n", i, opname, errtext[0][0] ? ", error: " : "", errtext[0]);
		}
		side = 0; HIT(OPS); failed = compare(why, whylen); rs = keep;
	}
	if (!failed) { /* all of the clients, but for where their entities are */
		for (n = 0; n < 10; n++) slots[0][n].gentity = slots[1][n].gentity = NULL;
		if (memcmp(slots[0], slots[1], sizeof(client_t) * 10)) { Com_sprintf(why, whylen, "at the end: clients"); failed = 1; }
	}
	return failed ? i : 0; /* (the loop has counted on) */
}
