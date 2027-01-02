/* The engine around the game (src/server/game_test.zig): a game VM's memory a
 * side, the engine, the server and the bot library that its system calls reach,
 * which answer at random but the same for both sides and note what they are
 * given, and the calls, every one with arguments good and bad.  Side 0 is the C
 * (ref_*), side 1 the Zig.  What is handed to the engine has to be inside the
 * VM's memory to the end of what the engine may touch.  The bot library's
 * functions and the list of the calls' arguments follow sv_game.c's switch. */
#include "../code/server/server.h"
#include "../code/botlib/botlib.h"
#include "../code/botlib/be_aas.h"
#include "../code/botlib/be_ai_chat.h"
#include "../code/botlib/be_ai_goal.h"
#include "../code/botlib/be_ai_move.h"
#include "../code/botlib/be_ai_weap.h"
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>

server_t sv, ref_sv;
serverStatic_t svs, ref_svs;
vm_t *gvm, *ref_gvm;
int bot_enable, ref_bot_enable;
static cvar_t maxrewind; cvar_t *sv_maxRewind = &maxrewind; /* 0 here: src/server/lagcap_test.zig tests it */
cvar_t *sv_maxclients, *ref_sv_maxclients, *sv_master[MAX_MASTER_SERVERS], *ref_sv_master[MAX_MASTER_SERVERS];
extern botlib_export_t *botlib_export, *ref_botlib_export;

#define CALL(f) (side ? f : ref_##f)
#define S_ (side ? &sv : &ref_sv)
#define SS_ (side ? &svs : &ref_svs)
#define GVM (side ? &gvm : &ref_gvm)
int ref_SV_NumForGentity(sharedEntity_t *); sharedEntity_t *ref_SV_GentityNum(int); playerState_t *ref_SV_GameClientNum(int);
svEntity_t *ref_SV_SvEntityForGentity(sharedEntity_t *); sharedEntity_t *ref_SV_GEntityForSvEntity(svEntity_t *);
qboolean ref_SV_inPVS(const vec3_t, const vec3_t); qboolean ref_SV_GameCommand(void); intptr_t ref_SV_GameSystemCalls(intptr_t *); intptr_t SV_GameSystemCalls(intptr_t *);
void ref_SV_InitGameProgs(void); void ref_SV_ShutdownGameProgs(void); void ref_SV_RestartGameProgs(void);

static int side, verbose;
#define STATS(X) X(OPS, "operations") X(INJECT, "injected errors") X(CAP, "captains made") X(UNCAP, "captains unmade") X(NOCAP, "captains not found") X(OTHERTEAM, "players in other teams") \
 X(READY, "scores noted") X(SCOREBAD, "scores of nobody") X(AUTHNEW, "auth names") X(AUTHSAME, "auth names known") X(AUTHNONE, "no auth name") X(TOALL, "commands to all") X(TOONE, "commands to one") X(TONOBODY, "commands to nobody") \
 X(KEPT, "cvars kept from the game") X(SOLID, "points in solid") X(NOMASK, "no visibility") X(SEEN, "points seen") X(UNSEEN, "points not seen") X(DOOR, "doors in between") \
 X(NOPORTAL, "entities in one area") X(PORTAL, "doors moved") X(BADENT, "bad entity numbers") X(BRUSH, "brush models") X(NOTBRUSH, "not brush models") X(LASTTOKEN, "no more entities") X(TOKEN, "entity tokens") \
 X(LOCATED, "entities located") X(LOCATEBAD, "bad entities refused") X(BADBOT, "bad bot numbers refused") X(BADTRAP, "bad calls refused") X(OUTSIDE, "pointers outside refused") X(NOFILE, "no file to read") \
 X(NULLS, "null pointers") X(HELPERS, "entities and clients found") X(INIT, "games started") X(NOINIT, "games not started") X(RESTART, "games restarted") X(NORESTART, "games not restarted") X(SHUTDOWN, "games ended") X(NOGAME, "no game to end") \
 X(COMMAND, "commands for the game") X(NOCOMMAND, "no game for commands") X(MASTER, "masters looked up") X(LINE, "source lines") X(NOLINE, "no source line") X(NOLIB, "no bot library")
#define X(id, text) ST_##id,
enum { STATS(X) NSTATS };
#undef X
#define X(id, text) text,
static const char *stat_names[] = { STATS(X) 0 };
#undef X
int game_stats[NSTATS];
const char *game_stat_name(int i) { return i < NSTATS ? stat_names[i] : 0; }
#define HIT(id) do { if (!side) game_stats[ST_##id]++; } while (0)

static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }
static void seed(unsigned s) { int i; rs = s * 0x9E3779B97F4A7C15ull + 0x1234567; for (i = 0; i < 4; i++) rnd(); }
static int rv(void) { return rn(3) ? rn(9) - 2 : (int)rnd(); }
static float rf(void) { return rn(4) ? (rn(20001) - 10000) / 64.0f : rn(2) ? -0.0f : (int)rnd() * 1e20f; }

/* ---- the trace -------------------------------------------------------- */
static unsigned long long hash[2];
static jmp_buf jb;
static int calls, fail_at;
static char errtext[2][256], wrong[256];
static void th(const void *p, long n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
static void note(const char *what) { th(what, strlen(what) + 1); if (verbose > 2) fprintf(stderr, "  %d %016llx %.300s\n", side, hash[side], what); }
static void boom(const char *s) { Q_strncpyz(errtext[side], s, sizeof(errtext[0])); longjmp(jb, 1); }
static void bad(const char *what) { if (!wrong[0]) Com_sprintf(wrong, sizeof(wrong), "side %d: %s", side, what); }
static void tf(const char *fmt, ...) { static char b[40000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); note(b); }
/* a call that may end in an error */
static void can_fail(void) { if (++calls == fail_at) { HIT(INJECT); boom("injected"); } }
#define TF(...) do { tf(__VA_ARGS__); can_fail(); } while (0)
#define FMT(b) static char b[40000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap)
void QDECL Com_Printf(const char *fmt, ...) { FMT(b); TF("print %s", b); }
void QDECL Com_DPrintf(const char *fmt, ...) { FMT(b); TF("dprint %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) {
	FMT(b); tf("ERROR %d %s", code, b);
	if (strstr(b, "bad clientNum") && strstr(b, "Game system call")) HIT(BADBOT);
	if (strstr(b, "no bot library")) HIT(NOLIB);
	if (strstr(b, "Bad game system trap")) HIT(BADTRAP);
	if (strstr(b, "G_LOCATE_GAME_DATA")) HIT(LOCATEBAD);
	if (strstr(b, "bad gEnt")) HIT(BADENT);
	if (strstr(b, "isn't a brush")) HIT(NOTBRUSH);
	if (strstr(b, "outside")) HIT(OUTSIDE);
	boom(b); abort();
}

/* ---- the VM's memory ------------------------------------------------------ */
#define VMS_ 0x100000
static byte vmem[2][VMS_] __attribute__((aligned(64)));
static long P(const void *p) { const byte *b = p; return !p ? -1 : b >= vmem[side] && b < vmem[side] + VMS_ ? (long)(b - vmem[side]) : -2; }
void *VM_ArgBlock(intptr_t call, intptr_t addr, intptr_t len) {
	tf("block %ld %ld %ld", (long)call, (long)addr, (long)len); if (!addr) { HIT(NULLS); return NULL; }
	if (addr < 0 || addr >= VMS_ || len < 0 || len > VMS_ - addr) Com_Error(ERR_DROP, "call %ld: %ld bytes at %ld outside", (long)call, (long)len, (long)addr);
	return vmem[side] + addr;
}
void *VM_ArgArray(intptr_t call, intptr_t addr, intptr_t count, intptr_t size) {
	tf("array %ld %ld %ld %ld", (long)call, (long)addr, (long)count, (long)size); if (!addr) { HIT(NULLS); return NULL; }
	if (count < 0 || size < 0 || (size && count > VMS_ / size)) Com_Error(ERR_DROP, "call %ld: %ld of %ld bytes outside", (long)call, (long)count, (long)size);
	return VM_ArgBlock(call, addr, count * size);
}
char *VM_ArgString(intptr_t call, intptr_t addr) {
	tf("string %ld %ld", (long)call, (long)addr); if (!addr) { HIT(NULLS); return NULL; }
	if (addr < 0 || addr >= VMS_ || !memchr(vmem[side] + addr, 0, VMS_ - addr)) Com_Error(ERR_DROP, "call %ld: a string at %ld outside", (long)call, (long)addr);
	return (char *)vmem[side] + addr;
}
char *VM_ArgStringN(intptr_t call, intptr_t addr, intptr_t n) {
	tf("stringN %ld %ld %ld", (long)call, (long)addr, (long)n); if (!addr) { HIT(NULLS); return NULL; }
	if (addr < 0 || addr >= VMS_ || n < 0 || (n > VMS_ - addr && !memchr(vmem[side] + addr, 0, VMS_ - addr))) Com_Error(ERR_DROP, "call %ld: a string at %ld outside", (long)call, (long)addr);
	return (char *)vmem[side] + addr;
}
int VM_ArgRoom(intptr_t call, intptr_t addr) { tf("room %ld %ld", (long)call, (long)addr); return addr ? VMS_ - (int)addr : 0; }
/* what the engine is given */
static void N(const char *name) { note(name); }
static void I(int i) { tf("%d", i); }
static void F(float f) { th(&f, 4); }
static void S(const char *s) { long o = P(s); if (o < 0) tf("%ld %s", o, s ? s : "(null)"); else tf("%ld %.*s", o, (int)(VMS_ - o), s); } /* (a string may have lost its end to a write since it was checked) */
/* memory to read and write: as far as it may be touched */
static void D(const void *p, long n) {
	byte *b = (byte *)p; long o = P(p); tf("%ld of %ld", n, o); if (o == -1) return;
	if (o < 0 || n < 0 || n > VMS_ - o) { bad("the engine was given memory outside the VM's"); boom("outside"); }
	if (!n) return; th(p, n); b[0] += 1 + rn(200); b[n - 1] ^= 1 + rn(200); b[rn(n)] = rnd();
}

/* ---- the engine and the server ------------------------------------------------ */
int Sys_Milliseconds(void) { TF("Sys_Milliseconds"); return rv(); }
int Com_Milliseconds(void) { TF("Com_Milliseconds"); return rv(); }
void Cvar_Register(vmCvar_t *v, const char *n, const char *d, int f) { N("Cvar_Register"); D(v, sizeof(*v)); S(n); S(d); I(f); can_fail(); }
void Cvar_Update(vmCvar_t *v) { N("Cvar_Update"); D(v, sizeof(*v)); can_fail(); }
void Cvar_Set(const char *n, const char *v) { N("Cvar_Set"); S(n); S(v); can_fail(); if (n && (!Q_stricmp(n, "sv_fps") || !Q_stricmp(n, "g_failedvotetime"))) bad("a cvar that is the operator's was set"); }
int Cvar_VariableIntegerValue(const char *n) { N("Cvar_VariableIntegerValue"); S(n); can_fail(); return rv(); }
void Cvar_VariableStringBuffer(const char *n, char *b, int len) { N("Cvar_VariableStringBuffer"); S(n); D(b, len); I(len); can_fail(); }
char *Cvar_InfoString(int bit) { static char b[2][300]; int n = rn(290); TF("Cvar_InfoString %d", bit); memset(b[side], 'a' + rn(9), n); b[side][n] = 0; return b[side]; }
static cvar_t enable[2], maxclients[2], masters[2][MAX_MASTER_SERVERS]; static char *const hosts[] = { "", "master.example", "" }; static int no_enable; static float vm_game;
cvar_t *Cvar_Get(const char *n, const char *v, int f) { TF("Cvar_Get %s %s %d", n, v, f); return no_enable ? NULL : &enable[side]; }
float Cvar_VariableValue(const char *n) { TF("Cvar_VariableValue %s", n); return vm_game; }
int Cmd_Argc(void) { TF("Cmd_Argc"); return rv(); }
void Cmd_ArgvBuffer(int n, char *b, int len) { N("Cmd_ArgvBuffer"); I(n); D(b, len); I(len); can_fail(); }
void Cbuf_ExecuteText(int when, const char *s) { N("Cbuf_ExecuteText"); I(when); S(s); can_fail(); }
int FS_FOpenFileByMode(const char *n, fileHandle_t *f, fsMode_t m) { N("FS_FOpenFileByMode"); S(n); D(f, 4); I(m); can_fail(); return rv(); }
int FS_Read2(void *b, int len, fileHandle_t f) { N("FS_Read2"); if (b) D(b, len); else { I(-1); if (!f) HIT(NOFILE); } I(len); I(f); can_fail(); return rv(); }
int FS_Write(const void *b, int len, fileHandle_t f) { N("FS_Write"); if (b) D(b, len); else I(-1); I(len); I(f); can_fail(); return rv(); }
void FS_FCloseFile(fileHandle_t f) { TF("FS_FCloseFile %d", f); }
int FS_GetFileList(const char *p, const char *e, char *b, int len) { N("FS_GetFileList"); S(p); S(e); D(b, len); I(len); can_fail(); return rv(); }
int FS_Seek(fileHandle_t f, long o, int from) { TF("FS_Seek %d %ld %d", f, o, from); return rv(); }
static int slot(client_t *c) { return c ? (int)(c - SS_->clients) : -1; }
void SV_DropClient(client_t *c, const char *r) { N("SV_DropClient"); I(slot(c)); S(r); can_fail(); }
void SV_Auth_DropClient(client_t *c, const char *r, const char *m) { N("SV_Auth_DropClient"); I(slot(c)); S(r); S(m); can_fail(); }
void QDECL SV_SendServerCommand(client_t *c, const char *fmt, ...) { FMT(b); TF("send %d %s", slot(c), b); if (c) HIT(TOONE); else HIT(TOALL); }
static int captain; static int teams[64];
client_t *SV_GetPlayerByParam(const char *s) { TF("SV_GetPlayerByParam %s", s); if (captain < 0) HIT(NOCAP); return captain < 0 ? NULL : &SS_->clients[captain]; }
int SV_GetClientTeam(int i) { TF("SV_GetClientTeam %d", i); return teams[i]; }
void SV_LinkEntity(sharedEntity_t *e) { N("SV_LinkEntity"); D(e, sizeof(*e)); can_fail(); }
void SV_UnlinkEntity(sharedEntity_t *e) { N("SV_UnlinkEntity"); D(e, sizeof(*e)); can_fail(); }
int SV_AreaEntities(const vec3_t a, const vec3_t b, int *l, int n) { N("SV_AreaEntities"); D(a, 12); D(b, 12); D(l, n * 4L); I(n); can_fail(); return rv(); }
clipHandle_t SV_ClipHandleForEntity(const sharedEntity_t *e) { N("SV_ClipHandleForEntity"); D(e, sizeof(*e)); can_fail(); return rv(); }
void SV_Trace(trace_t *t, const vec3_t a, vec3_t b, vec3_t c, const vec3_t d, int pass, int mask, int capsule) { N("SV_Trace"); D(t, sizeof(*t)); D(a, 12); D(b, 12); D(c, 12); D(d, 12); I(pass); I(mask); I(capsule); can_fail(); }
int SV_PointContents(const vec3_t p, int pass) { N("SV_PointContents"); D(p, 12); I(pass); can_fail(); return rv(); }
clipHandle_t CM_InlineModel(int i) { TF("CM_InlineModel %d", i); return rv(); }
void CM_ModelBounds(clipHandle_t h, vec3_t a, vec3_t b) { int i; TF("CM_ModelBounds %d", h); for (i = 0; i < 3; i++) { a[i] = rf(); b[i] = rf(); } HIT(BRUSH); }
int CM_PointLeafnum(const vec3_t p) { N("CM_PointLeafnum"); D(p, 12); can_fail(); return rn(900); }
static byte pvs[2][48]; static int masked;
int CM_LeafCluster(int leaf) { int c = rn(4) ? rn(256) : -1; TF("CM_LeafCluster %d", leaf); if (c < 0 && masked == 1) HIT(SOLID); return c; }
int CM_LeafArea(int leaf) { TF("CM_LeafArea %d", leaf); return rn(90) - 1; }
/* (bytes before and after that say "seen", and would show) */
byte *CM_ClusterPVS(int cluster) { int i; TF("CM_ClusterPVS %d", cluster); memset(pvs[side], 0xff, 48); for (i = 0; i < 32; i++) pvs[side][8 + i] = rnd() | (rn(3) ? 0 : 255); masked = rn(8) != 0; return masked ? pvs[side] + 8 : NULL; }
static int door; qboolean CM_AreasConnected(int a, int b) { TF("CM_AreasConnected %d %d", a, b); door = rn(3) ? rn(2) : (int)rnd(); return door; }
void CM_AdjustAreaPortalState(int a, int b, qboolean open) { TF("CM_AdjustAreaPortalState %d %d %d", a, b, open); HIT(PORTAL); }
void CM_TransformedBoxTrace(trace_t *t, const vec3_t a, const vec3_t b, vec3_t mins, vec3_t maxs, clipHandle_t m, int brush, const vec3_t o, const vec3_t ang, int capsule) {
	N("CM_TransformedBoxTrace"); th(a, 12); th(b, 12); D(mins, 12); D(maxs, 12); I(m); I(brush); I(P(o)); th(o, 12); I(P(ang)); th(ang, 12); I(capsule); can_fail(); memset(t, 0x5a, sizeof(*t)); t->startsolid = rn(3) ? rn(2) : (int)rnd();
}
static char entities[2][4096];
char *CM_EntityString(void) { TF("CM_EntityString"); return entities[side]; }
void SV_SetConfigstring(int i, const char *s) { N("SV_SetConfigstring"); I(i); S(s); can_fail(); }
void SV_GetConfigstring(int i, char *b, int n) { N("SV_GetConfigstring"); I(i); D(b, n); I(n); can_fail(); }
void SV_SetUserinfo(int i, const char *s) { N("SV_SetUserinfo"); I(i); S(s); can_fail(); }
void SV_GetUserinfo(int i, char *b, int n) { N("SV_GetUserinfo"); I(i); D(b, n); I(n); can_fail(); }
int SV_BotAllocateClient(void) { TF("SV_BotAllocateClient"); return rv(); }
void SV_BotFreeClient(int i) { TF("SV_BotFreeClient %d", i); }
int SV_BotLibSetup(void) { TF("SV_BotLibSetup"); return rv(); }
int SV_BotLibShutdown(void) { TF("SV_BotLibShutdown"); return rv(); }
static void is_client(int i) { if (i < 0 || i >= SS_->numClients) bad("not a client"); }
int SV_BotGetSnapshotEntity(int i, int n) { TF("SV_BotGetSnapshotEntity %d %d", i, n); is_client(i); return rv(); }
int SV_BotGetConsoleMessage(int i, char *b, int n) { N("SV_BotGetConsoleMessage"); I(i); D(b, n); I(n); can_fail(); is_client(i); return rv(); }
void SV_ClientThink(client_t *c, usercmd_t *u) { N("SV_ClientThink"); I(slot(c)); D(u, sizeof(*u)); can_fail(); is_client(slot(c)); }
int BotImport_DebugPolygonCreate(int color, int n, vec3_t *p) { N("DebugPolygonCreate"); I(color); I(n); D(p, n * 12L); can_fail(); return rv(); }
void BotImport_DebugPolygonDelete(int i) { TF("DebugPolygonDelete %d", i); }
int Com_RealTime(qtime_t *t) { N("Com_RealTime"); D(t, sizeof(*t)); can_fail(); return rv(); }
void Sys_SnapVector(float *v) { N("Sys_SnapVector"); D(v, 12); can_fail(); }
qboolean NET_StringToAdr(const char *s, netadr_t *a) { N("NET_StringToAdr"); S(s); D(a, sizeof(*a)); can_fail(); return rv(); }
void NET_VMSendPacket(intptr_t *args) { N("NET_VMSendPacket"); th(args, 8 * sizeof(*args)); can_fail(); }

/* ---- the game ---------------------------------------------------------------- */
static int created, freed;
intptr_t QDECL VM_Call(vm_t *vm, int call, ...) {
	va_list ap; int a[3] = { 0 }, i, n = call == GAME_INIT ? 3 : call == GAME_SHUTDOWN ? 1 : 0;
	if (vm != *GVM || !vm) bad("not this game");
	va_start(ap, call); for (i = 0; i < n; i++) a[i] = va_arg(ap, int); va_end(ap);
	TF("VM_Call %d %d %d %d", call, a[0], a[1], a[2]);
	if (call == GAME_INIT) { if (a[2]) HIT(RESTART); else HIT(INIT); if (S_->entityParsePoint != entities[side]) bad("the entities aren't at their start"); for (i = 0; i < SS_->numClients; i++) if (SS_->clients[i].gentity) bad("a client has an entity"); }
	return rn(2) ? rv() : (intptr_t)rnd() << 32 | rn(2);
}
static vm_t *running[2];	/* the game that was started last */
vm_t *VM_Create(const char *name, intptr_t (*f)(intptr_t *), vmInterpret_t how) { TF("VM_Create %s %u", name, (unsigned)how); if (f != (side ? SV_GameSystemCalls : ref_SV_GameSystemCalls)) bad("the other's system calls"); if (rn(8) == 0) { HIT(NOINIT); return NULL; } created++; return running[side] = (vm_t *)(size_t)(0x1000 * created + side); }
void VM_Free(vm_t *vm) { TF("VM_Free"); if (vm != *GVM) bad("freed another game"); freed++; HIT(SHUTDOWN); }
/* As with VM_Create, a failure is mostly an error, and by then the vm is empty: nobody may call it */
vm_t *VM_Restart(vm_t *vm) {
	TF("VM_Restart");
	if (vm != running[side]) bad("restarted another game");
	if (*GVM) bad("the game can still be called while it is restarted");
	if (rn(6) == 0) { HIT(NORESTART); if (rn(3)) Com_Error(ERR_DROP, "VM_Restart failed.\n"); return NULL; }
	return running[side] = (vm_t *)((size_t)vm + 0x100000);
}

/* ---- the bot library -------------------------------------------------------- */
static void bl_AAS_EntityInfo(int entnum, struct aas_entityinfo_s *info) { N("AAS_EntityInfo"); I(entnum); D(info, sizeof(aas_entityinfo_t)); can_fail(); }
static int bl_AAS_Initialized(void) { N("AAS_Initialized");  can_fail(); return rv(); }
static void bl_AAS_PresenceTypeBoundingBox(int presencetype, vec3_t mins, vec3_t maxs) { N("AAS_PresenceTypeBoundingBox"); I(presencetype); D(mins, 12); D(maxs, 12); can_fail(); }
static float bl_AAS_Time(void) { N("AAS_Time");  can_fail(); return rf(); }
static int bl_AAS_PointAreaNum(vec3_t point) { N("AAS_PointAreaNum"); D(point, 12); can_fail(); return rv(); }
static int bl_AAS_PointReachabilityAreaIndex(vec3_t point) { N("AAS_PointReachabilityAreaIndex"); D(point, 12); can_fail(); return rv(); }
static int bl_AAS_TraceAreas(vec3_t start, vec3_t end, int *areas, vec3_t *points, int maxareas) { N("AAS_TraceAreas"); D(start, 12); D(end, 12); D(areas, (long)maxareas * sizeof(int)); D(points, (long)maxareas * sizeof(vec3_t)); I(maxareas); can_fail(); return rv(); }
static int bl_AAS_BBoxAreas(vec3_t absmins, vec3_t absmaxs, int *areas, int maxareas) { N("AAS_BBoxAreas"); D(absmins, 12); D(absmaxs, 12); D(areas, (long)maxareas * sizeof(int)); I(maxareas); can_fail(); return rv(); }
static int bl_AAS_AreaInfo(int areanum, struct aas_areainfo_s *info) { N("AAS_AreaInfo"); I(areanum); D(info, sizeof(aas_areainfo_t)); can_fail(); return rv(); }
static int bl_AAS_PointContents(vec3_t point) { N("AAS_PointContents"); D(point, 12); can_fail(); return rv(); }
static int bl_AAS_NextBSPEntity(int ent) { N("AAS_NextBSPEntity"); I(ent); can_fail(); return rv(); }
static int bl_AAS_ValueForBSPEpairKey(int ent, char *key, char *value, int size) { N("AAS_ValueForBSPEpairKey"); I(ent); S(key); D(value, size); I(size); can_fail(); return rv(); }
static int bl_AAS_VectorForBSPEpairKey(int ent, char *key, vec3_t v) { N("AAS_VectorForBSPEpairKey"); I(ent); S(key); D(v, 12); can_fail(); return rv(); }
static int bl_AAS_FloatForBSPEpairKey(int ent, char *key, float *value) { N("AAS_FloatForBSPEpairKey"); I(ent); S(key); D(value, sizeof(float)); can_fail(); return rv(); }
static int bl_AAS_IntForBSPEpairKey(int ent, char *key, int *value) { N("AAS_IntForBSPEpairKey"); I(ent); S(key); D(value, sizeof(int)); can_fail(); return rv(); }
static int bl_AAS_AreaReachability(int areanum) { N("AAS_AreaReachability"); I(areanum); can_fail(); return rv(); }
static int bl_AAS_AreaTravelTimeToGoalArea(int areanum, vec3_t origin, int goalareanum, int travelflags) { N("AAS_AreaTravelTimeToGoalArea"); I(areanum); D(origin, 12); I(goalareanum); I(travelflags); can_fail(); return rv(); }
static int bl_AAS_EnableRoutingArea(int areanum, int enable) { N("AAS_EnableRoutingArea"); I(areanum); I(enable); can_fail(); return rv(); }
static int bl_AAS_PredictRoute(struct aas_predictroute_s *route, int areanum, vec3_t origin, int goalareanum, int travelflags, int maxareas, int maxtime, int stopevent, int stopcontents, int stoptfl, int stopareanum) { N("AAS_PredictRoute"); D(route, sizeof(aas_predictroute_t)); I(areanum); D(origin, 12); I(goalareanum); I(travelflags); I(maxareas); I(maxtime); I(stopevent); I(stopcontents); I(stoptfl); I(stopareanum); can_fail(); return rv(); }
static int bl_AAS_AlternativeRouteGoals(vec3_t start, int startareanum, vec3_t goal, int goalareanum, int travelflags, struct aas_altroutegoal_s *altroutegoals, int maxaltroutegoals, int type) { N("AAS_AlternativeRouteGoals"); D(start, 12); I(startareanum); D(goal, 12); I(goalareanum); I(travelflags); D(altroutegoals, (long)maxaltroutegoals * sizeof(aas_altroutegoal_t)); I(maxaltroutegoals); I(type); can_fail(); return rv(); }
static int bl_AAS_Swimming(vec3_t origin) { N("AAS_Swimming"); D(origin, 12); can_fail(); return rv(); }
static int bl_AAS_PredictClientMovement(struct aas_clientmove_s *move, int entnum, vec3_t origin, int presencetype, int onground, vec3_t velocity, vec3_t cmdmove, int cmdframes, int maxframes, float frametime, int stopevent, int stopareanum, int visualize) { N("AAS_PredictClientMovement"); D(move, sizeof(aas_clientmove_t)); I(entnum); D(origin, 12); I(presencetype); I(onground); D(velocity, 12); D(cmdmove, 12); I(cmdframes); I(maxframes); F(frametime); I(stopevent); I(stopareanum); I(visualize); can_fail(); return rv(); }
static void bl_EA_Command(int client, char *command) { N("EA_Command"); I(client); S(command); can_fail(); }
static void bl_EA_Say(int client, char *str) { N("EA_Say"); I(client); S(str); can_fail(); }
static void bl_EA_SayTeam(int client, char *str) { N("EA_SayTeam"); I(client); S(str); can_fail(); }
static void bl_EA_Action(int client, int action) { N("EA_Action"); I(client); I(action); can_fail(); }
static void bl_EA_Gesture(int client) { N("EA_Gesture"); I(client); can_fail(); }
static void bl_EA_Talk(int client) { N("EA_Talk"); I(client); can_fail(); }
static void bl_EA_Attack(int client) { N("EA_Attack"); I(client); can_fail(); }
static void bl_EA_Use(int client) { N("EA_Use"); I(client); can_fail(); }
static void bl_EA_Respawn(int client) { N("EA_Respawn"); I(client); can_fail(); }
static void bl_EA_MoveUp(int client) { N("EA_MoveUp"); I(client); can_fail(); }
static void bl_EA_MoveDown(int client) { N("EA_MoveDown"); I(client); can_fail(); }
static void bl_EA_MoveForward(int client) { N("EA_MoveForward"); I(client); can_fail(); }
static void bl_EA_MoveBack(int client) { N("EA_MoveBack"); I(client); can_fail(); }
static void bl_EA_MoveLeft(int client) { N("EA_MoveLeft"); I(client); can_fail(); }
static void bl_EA_MoveRight(int client) { N("EA_MoveRight"); I(client); can_fail(); }
static void bl_EA_Crouch(int client) { N("EA_Crouch"); I(client); can_fail(); }
static void bl_EA_SelectWeapon(int client, int weapon) { N("EA_SelectWeapon"); I(client); I(weapon); can_fail(); }
static void bl_EA_Jump(int client) { N("EA_Jump"); I(client); can_fail(); }
static void bl_EA_DelayedJump(int client) { N("EA_DelayedJump"); I(client); can_fail(); }
static void bl_EA_Move(int client, vec3_t dir, float speed) { N("EA_Move"); I(client); D(dir, 12); F(speed); can_fail(); }
static void bl_EA_View(int client, vec3_t viewangles) { N("EA_View"); I(client); D(viewangles, 12); can_fail(); }
static void bl_EA_EndRegular(int client, float thinktime) { N("EA_EndRegular"); I(client); F(thinktime); can_fail(); }
static void bl_EA_GetInput(int client, float thinktime, bot_input_t *input) { N("EA_GetInput"); I(client); F(thinktime); D(input, sizeof(bot_input_t)); can_fail(); }
static void bl_EA_ResetInput(int client) { N("EA_ResetInput"); I(client); can_fail(); }
static int bl_BotLoadCharacter(char *charfile, float skill) { N("BotLoadCharacter"); S(charfile); F(skill); can_fail(); return rv(); }
static void bl_BotFreeCharacter(int character) { N("BotFreeCharacter"); I(character); can_fail(); }
static float bl_Characteristic_Float(int character, int index) { N("Characteristic_Float"); I(character); I(index); can_fail(); return rf(); }
static float bl_Characteristic_BFloat(int character, int index, float min, float max) { N("Characteristic_BFloat"); I(character); I(index); F(min); F(max); can_fail(); return rf(); }
static int bl_Characteristic_Integer(int character, int index) { N("Characteristic_Integer"); I(character); I(index); can_fail(); return rv(); }
static int bl_Characteristic_BInteger(int character, int index, int min, int max) { N("Characteristic_BInteger"); I(character); I(index); I(min); I(max); can_fail(); return rv(); }
static void bl_Characteristic_String(int character, int index, char *buf, int size) { N("Characteristic_String"); I(character); I(index); D(buf, size); I(size); can_fail(); }
static int bl_BotAllocChatState(void) { N("BotAllocChatState");  can_fail(); return rv(); }
static void bl_BotFreeChatState(int handle) { N("BotFreeChatState"); I(handle); can_fail(); }
static void bl_BotQueueConsoleMessage(int chatstate, int type, char *message) { N("BotQueueConsoleMessage"); I(chatstate); I(type); S(message); can_fail(); }
static void bl_BotRemoveConsoleMessage(int chatstate, int handle) { N("BotRemoveConsoleMessage"); I(chatstate); I(handle); can_fail(); }
static int bl_BotNextConsoleMessage(int chatstate, struct bot_consolemessage_s *cm) { N("BotNextConsoleMessage"); I(chatstate); D(cm, offsetof(bot_consolemessage_t, prev)); can_fail(); return rv(); }
static int bl_BotNumConsoleMessages(int chatstate) { N("BotNumConsoleMessages"); I(chatstate); can_fail(); return rv(); }
static void bl_BotInitialChat(int chatstate, char *type, int mcontext, char *var0, char *var1, char *var2, char *var3, char *var4, char *var5, char *var6, char *var7) { N("BotInitialChat"); I(chatstate); S(type); I(mcontext); S(var0); S(var1); S(var2); S(var3); S(var4); S(var5); S(var6); S(var7); can_fail(); }
static int bl_BotNumInitialChats(int chatstate, char *type) { N("BotNumInitialChats"); I(chatstate); S(type); can_fail(); return rv(); }
static int bl_BotReplyChat(int chatstate, char *message, int mcontext, int vcontext, char *var0, char *var1, char *var2, char *var3, char *var4, char *var5, char *var6, char *var7) { N("BotReplyChat"); I(chatstate); S(message); I(mcontext); I(vcontext); S(var0); S(var1); S(var2); S(var3); S(var4); S(var5); S(var6); S(var7); can_fail(); return rv(); }
static int bl_BotChatLength(int chatstate) { N("BotChatLength"); I(chatstate); can_fail(); return rv(); }
static void bl_BotEnterChat(int chatstate, int client, int sendto) { N("BotEnterChat"); I(chatstate); I(client); I(sendto); can_fail(); }
static void bl_BotGetChatMessage(int chatstate, char *buf, int size) { N("BotGetChatMessage"); I(chatstate); D(buf, size); I(size); can_fail(); }
static int bl_StringContains(char *str1, char *str2, int casesensitive) { N("StringContains"); S(str1); S(str2); I(casesensitive); can_fail(); return rv(); }
static int bl_BotFindMatch(char *str, struct bot_match_s *match, unsigned long int context) { N("BotFindMatch"); S(str); D(match, sizeof(bot_match_t)); I(context); can_fail(); return rv(); }
static void bl_BotMatchVariable(struct bot_match_s *match, int variable, char *buf, int size) { N("BotMatchVariable"); D(match, sizeof(bot_match_t)); I(variable); D(buf, size); I(size); can_fail(); }
static void bl_UnifyWhiteSpaces(char *string) { N("UnifyWhiteSpaces"); S(string); can_fail(); }
static void bl_BotReplaceSynonyms(char *string, int size, unsigned long int context) { N("BotReplaceSynonyms"); S(string); I(size); I(context); can_fail(); }
static int bl_BotLoadChatFile(int chatstate, char *chatfile, char *chatname) { N("BotLoadChatFile"); I(chatstate); S(chatfile); S(chatname); can_fail(); return rv(); }
static void bl_BotSetChatGender(int chatstate, int gender) { N("BotSetChatGender"); I(chatstate); I(gender); can_fail(); }
static void bl_BotSetChatName(int chatstate, char *name, int client) { N("BotSetChatName"); I(chatstate); S(name); I(client); can_fail(); }
static void bl_BotResetGoalState(int goalstate) { N("BotResetGoalState"); I(goalstate); can_fail(); }
static void bl_BotResetAvoidGoals(int goalstate) { N("BotResetAvoidGoals"); I(goalstate); can_fail(); }
static void bl_BotRemoveFromAvoidGoals(int goalstate, int number) { N("BotRemoveFromAvoidGoals"); I(goalstate); I(number); can_fail(); }
static void bl_BotPushGoal(int goalstate, struct bot_goal_s *goal) { N("BotPushGoal"); I(goalstate); D(goal, sizeof(bot_goal_t)); can_fail(); }
static void bl_BotPopGoal(int goalstate) { N("BotPopGoal"); I(goalstate); can_fail(); }
static void bl_BotEmptyGoalStack(int goalstate) { N("BotEmptyGoalStack"); I(goalstate); can_fail(); }
static void bl_BotDumpAvoidGoals(int goalstate) { N("BotDumpAvoidGoals"); I(goalstate); can_fail(); }
static void bl_BotDumpGoalStack(int goalstate) { N("BotDumpGoalStack"); I(goalstate); can_fail(); }
static void bl_BotGoalName(int number, char *name, int size) { N("BotGoalName"); I(number); D(name, size); I(size); can_fail(); }
static int bl_BotGetTopGoal(int goalstate, struct bot_goal_s *goal) { N("BotGetTopGoal"); I(goalstate); D(goal, sizeof(bot_goal_t)); can_fail(); return rv(); }
static int bl_BotGetSecondGoal(int goalstate, struct bot_goal_s *goal) { N("BotGetSecondGoal"); I(goalstate); D(goal, sizeof(bot_goal_t)); can_fail(); return rv(); }
static int bl_BotChooseLTGItem(int goalstate, vec3_t origin, int *inventory, int travelflags) { N("BotChooseLTGItem"); I(goalstate); D(origin, 12); D(inventory, 1024); I(travelflags); can_fail(); return rv(); }
static int bl_BotChooseNBGItem(int goalstate, vec3_t origin, int *inventory, int travelflags, struct bot_goal_s *ltg, float maxtime) { N("BotChooseNBGItem"); I(goalstate); D(origin, 12); D(inventory, 1024); I(travelflags); D(ltg, sizeof(bot_goal_t)); F(maxtime); can_fail(); return rv(); }
static int bl_BotTouchingGoal(vec3_t origin, struct bot_goal_s *goal) { N("BotTouchingGoal"); D(origin, 12); D(goal, sizeof(bot_goal_t)); can_fail(); return rv(); }
static int bl_BotItemGoalInVisButNotVisible(int viewer, vec3_t eye, vec3_t viewangles, struct bot_goal_s *goal) { N("BotItemGoalInVisButNotVisible"); I(viewer); D(eye, 12); D(viewangles, 12); D(goal, sizeof(bot_goal_t)); can_fail(); return rv(); }
static int bl_BotGetLevelItemGoal(int index, char *classname, struct bot_goal_s *goal) { N("BotGetLevelItemGoal"); I(index); S(classname); D(goal, sizeof(bot_goal_t)); can_fail(); return rv(); }
static int bl_BotGetNextCampSpotGoal(int num, struct bot_goal_s *goal) { N("BotGetNextCampSpotGoal"); I(num); D(goal, sizeof(bot_goal_t)); can_fail(); return rv(); }
static int bl_BotGetMapLocationGoal(char *name, struct bot_goal_s *goal) { N("BotGetMapLocationGoal"); S(name); D(goal, sizeof(bot_goal_t)); can_fail(); return rv(); }
static float bl_BotAvoidGoalTime(int goalstate, int number) { N("BotAvoidGoalTime"); I(goalstate); I(number); can_fail(); return rf(); }
static void bl_BotSetAvoidGoalTime(int goalstate, int number, float avoidtime) { N("BotSetAvoidGoalTime"); I(goalstate); I(number); F(avoidtime); can_fail(); }
static void bl_BotInitLevelItems(void) { N("BotInitLevelItems");  can_fail(); }
static void bl_BotUpdateEntityItems(void) { N("BotUpdateEntityItems");  can_fail(); }
static int bl_BotLoadItemWeights(int goalstate, char *filename) { N("BotLoadItemWeights"); I(goalstate); S(filename); can_fail(); return rv(); }
static void bl_BotFreeItemWeights(int goalstate) { N("BotFreeItemWeights"); I(goalstate); can_fail(); }
static void bl_BotInterbreedGoalFuzzyLogic(int parent1, int parent2, int child) { N("BotInterbreedGoalFuzzyLogic"); I(parent1); I(parent2); I(child); can_fail(); }
static void bl_BotSaveGoalFuzzyLogic(int goalstate, char *filename) { N("BotSaveGoalFuzzyLogic"); I(goalstate); S(filename); can_fail(); }
static void bl_BotMutateGoalFuzzyLogic(int goalstate, float range) { N("BotMutateGoalFuzzyLogic"); I(goalstate); F(range); can_fail(); }
static int bl_BotAllocGoalState(int client) { N("BotAllocGoalState"); I(client); can_fail(); return rv(); }
static void bl_BotFreeGoalState(int handle) { N("BotFreeGoalState"); I(handle); can_fail(); }
static void bl_BotResetMoveState(int movestate) { N("BotResetMoveState"); I(movestate); can_fail(); }
static void bl_BotMoveToGoal(struct bot_moveresult_s *result, int movestate, struct bot_goal_s *goal, int travelflags) { N("BotMoveToGoal"); D(result, sizeof(bot_moveresult_t)); I(movestate); D(goal, sizeof(bot_goal_t)); I(travelflags); can_fail(); }
static int bl_BotMoveInDirection(int movestate, vec3_t dir, float speed, int type) { N("BotMoveInDirection"); I(movestate); D(dir, 12); F(speed); I(type); can_fail(); return rv(); }
static void bl_BotResetAvoidReach(int movestate) { N("BotResetAvoidReach"); I(movestate); can_fail(); }
static void bl_BotResetLastAvoidReach(int movestate) { N("BotResetLastAvoidReach"); I(movestate); can_fail(); }
static int bl_BotReachabilityArea(vec3_t origin, int testground) { N("BotReachabilityArea"); D(origin, 12); I(testground); can_fail(); return rv(); }
static int bl_BotMovementViewTarget(int movestate, struct bot_goal_s *goal, int travelflags, float lookahead, vec3_t target) { N("BotMovementViewTarget"); I(movestate); D(goal, sizeof(bot_goal_t)); I(travelflags); F(lookahead); D(target, 12); can_fail(); return rv(); }
static int bl_BotPredictVisiblePosition(vec3_t origin, int areanum, struct bot_goal_s *goal, int travelflags, vec3_t target) { N("BotPredictVisiblePosition"); D(origin, 12); I(areanum); D(goal, sizeof(bot_goal_t)); I(travelflags); D(target, 12); can_fail(); return rv(); }
static int bl_BotAllocMoveState(void) { N("BotAllocMoveState");  can_fail(); return rv(); }
static void bl_BotFreeMoveState(int handle) { N("BotFreeMoveState"); I(handle); can_fail(); }
static void bl_BotInitMoveState(int handle, struct bot_initmove_s *initmove) { N("BotInitMoveState"); I(handle); D(initmove, sizeof(bot_initmove_t)); can_fail(); }
static void bl_BotAddAvoidSpot(int movestate, vec3_t origin, float radius, int type) { N("BotAddAvoidSpot"); I(movestate); D(origin, 12); F(radius); I(type); can_fail(); }
static int bl_BotChooseBestFightWeapon(int weaponstate, int *inventory) { N("BotChooseBestFightWeapon"); I(weaponstate); D(inventory, 1024); can_fail(); return rv(); }
static void bl_BotGetWeaponInfo(int weaponstate, int weapon, struct weaponinfo_s *weaponinfo) { N("BotGetWeaponInfo"); I(weaponstate); I(weapon); D(weaponinfo, sizeof(weaponinfo_t)); can_fail(); }
static int bl_BotLoadWeaponWeights(int weaponstate, char *filename) { N("BotLoadWeaponWeights"); I(weaponstate); S(filename); can_fail(); return rv(); }
static int bl_BotAllocWeaponState(void) { N("BotAllocWeaponState");  can_fail(); return rv(); }
static void bl_BotFreeWeaponState(int weaponstate) { N("BotFreeWeaponState"); I(weaponstate); can_fail(); }
static void bl_BotResetWeaponState(int weaponstate) { N("BotResetWeaponState"); I(weaponstate); can_fail(); }
static int bl_GeneticParentsAndChildSelection(int numranks, float *ranks, int *parent1, int *parent2, int *child) { N("GeneticParentsAndChildSelection"); I(numranks); D(ranks, (long)numranks * sizeof(float)); D(parent1, sizeof(int)); D(parent2, sizeof(int)); D(child, sizeof(int)); can_fail(); return rv(); }
static int bl_BotLibVarSet(char *var_name, char *value) { N("BotLibVarSet"); S(var_name); S(value); can_fail(); return rv(); }
static int bl_BotLibVarGet(char *var_name, char *value, int size) { N("BotLibVarGet"); S(var_name); D(value, size); I(size); can_fail(); return rv(); }
static int bl_PC_AddGlobalDefine(char *string) { N("PC_AddGlobalDefine"); S(string); can_fail(); return rv(); }
static int bl_PC_LoadSourceHandle(const char *filename) { N("PC_LoadSourceHandle"); S(filename); can_fail(); return rv(); }
static int bl_PC_FreeSourceHandle(int handle) { N("PC_FreeSourceHandle"); I(handle); can_fail(); return rv(); }
static int bl_PC_ReadTokenHandle(int handle, pc_token_t *pc_token) { N("PC_ReadTokenHandle"); I(handle); D(pc_token, sizeof(pc_token_t)); can_fail(); return rv(); }
static int bl_PC_SourceFileAndLine(int handle, char *filename, int *line) { int n; tf("PC_SourceFileAndLine %d", handle); n = rn(4) ? rn(60) : rn(600); memset(filename, 'f', n); filename[n] = 0; *line = rnd(); can_fail(); return rn(4) ? 1 + rn(9) : 0; }
static int bl_BotLibStartFrame(float time) { N("BotLibStartFrame"); F(time); can_fail(); return rv(); }
static int bl_BotLibLoadMap(const char *mapname) { N("BotLibLoadMap"); S(mapname); can_fail(); return rv(); }
static int bl_BotLibUpdateEntity(int ent, bot_entitystate_t *state) { N("BotLibUpdateEntity"); I(ent); D(state, sizeof(bot_entitystate_t)); can_fail(); return rv(); }
static int bl_Test(int parm0, char *parm1, vec3_t parm2, vec3_t parm3) { N("Test"); I(parm0); S(parm1); D(parm2, 12); D(parm3, 12); can_fail(); return rv(); }
static botlib_export_t botlib = {
	.aas.AAS_EntityInfo = bl_AAS_EntityInfo,
	.aas.AAS_Initialized = bl_AAS_Initialized,
	.aas.AAS_PresenceTypeBoundingBox = bl_AAS_PresenceTypeBoundingBox,
	.aas.AAS_Time = bl_AAS_Time,
	.aas.AAS_PointAreaNum = bl_AAS_PointAreaNum,
	.aas.AAS_PointReachabilityAreaIndex = bl_AAS_PointReachabilityAreaIndex,
	.aas.AAS_TraceAreas = bl_AAS_TraceAreas,
	.aas.AAS_BBoxAreas = bl_AAS_BBoxAreas,
	.aas.AAS_AreaInfo = bl_AAS_AreaInfo,
	.aas.AAS_PointContents = bl_AAS_PointContents,
	.aas.AAS_NextBSPEntity = bl_AAS_NextBSPEntity,
	.aas.AAS_ValueForBSPEpairKey = bl_AAS_ValueForBSPEpairKey,
	.aas.AAS_VectorForBSPEpairKey = bl_AAS_VectorForBSPEpairKey,
	.aas.AAS_FloatForBSPEpairKey = bl_AAS_FloatForBSPEpairKey,
	.aas.AAS_IntForBSPEpairKey = bl_AAS_IntForBSPEpairKey,
	.aas.AAS_AreaReachability = bl_AAS_AreaReachability,
	.aas.AAS_AreaTravelTimeToGoalArea = bl_AAS_AreaTravelTimeToGoalArea,
	.aas.AAS_EnableRoutingArea = bl_AAS_EnableRoutingArea,
	.aas.AAS_PredictRoute = bl_AAS_PredictRoute,
	.aas.AAS_AlternativeRouteGoals = bl_AAS_AlternativeRouteGoals,
	.aas.AAS_Swimming = bl_AAS_Swimming,
	.aas.AAS_PredictClientMovement = bl_AAS_PredictClientMovement,
	.ea.EA_Command = bl_EA_Command,
	.ea.EA_Say = bl_EA_Say,
	.ea.EA_SayTeam = bl_EA_SayTeam,
	.ea.EA_Action = bl_EA_Action,
	.ea.EA_Gesture = bl_EA_Gesture,
	.ea.EA_Talk = bl_EA_Talk,
	.ea.EA_Attack = bl_EA_Attack,
	.ea.EA_Use = bl_EA_Use,
	.ea.EA_Respawn = bl_EA_Respawn,
	.ea.EA_MoveUp = bl_EA_MoveUp,
	.ea.EA_MoveDown = bl_EA_MoveDown,
	.ea.EA_MoveForward = bl_EA_MoveForward,
	.ea.EA_MoveBack = bl_EA_MoveBack,
	.ea.EA_MoveLeft = bl_EA_MoveLeft,
	.ea.EA_MoveRight = bl_EA_MoveRight,
	.ea.EA_Crouch = bl_EA_Crouch,
	.ea.EA_SelectWeapon = bl_EA_SelectWeapon,
	.ea.EA_Jump = bl_EA_Jump,
	.ea.EA_DelayedJump = bl_EA_DelayedJump,
	.ea.EA_Move = bl_EA_Move,
	.ea.EA_View = bl_EA_View,
	.ea.EA_EndRegular = bl_EA_EndRegular,
	.ea.EA_GetInput = bl_EA_GetInput,
	.ea.EA_ResetInput = bl_EA_ResetInput,
	.ai.BotLoadCharacter = bl_BotLoadCharacter,
	.ai.BotFreeCharacter = bl_BotFreeCharacter,
	.ai.Characteristic_Float = bl_Characteristic_Float,
	.ai.Characteristic_BFloat = bl_Characteristic_BFloat,
	.ai.Characteristic_Integer = bl_Characteristic_Integer,
	.ai.Characteristic_BInteger = bl_Characteristic_BInteger,
	.ai.Characteristic_String = bl_Characteristic_String,
	.ai.BotAllocChatState = bl_BotAllocChatState,
	.ai.BotFreeChatState = bl_BotFreeChatState,
	.ai.BotQueueConsoleMessage = bl_BotQueueConsoleMessage,
	.ai.BotRemoveConsoleMessage = bl_BotRemoveConsoleMessage,
	.ai.BotNextConsoleMessage = bl_BotNextConsoleMessage,
	.ai.BotNumConsoleMessages = bl_BotNumConsoleMessages,
	.ai.BotInitialChat = bl_BotInitialChat,
	.ai.BotNumInitialChats = bl_BotNumInitialChats,
	.ai.BotReplyChat = bl_BotReplyChat,
	.ai.BotChatLength = bl_BotChatLength,
	.ai.BotEnterChat = bl_BotEnterChat,
	.ai.BotGetChatMessage = bl_BotGetChatMessage,
	.ai.StringContains = bl_StringContains,
	.ai.BotFindMatch = bl_BotFindMatch,
	.ai.BotMatchVariable = bl_BotMatchVariable,
	.ai.UnifyWhiteSpaces = bl_UnifyWhiteSpaces,
	.ai.BotReplaceSynonyms = bl_BotReplaceSynonyms,
	.ai.BotLoadChatFile = bl_BotLoadChatFile,
	.ai.BotSetChatGender = bl_BotSetChatGender,
	.ai.BotSetChatName = bl_BotSetChatName,
	.ai.BotResetGoalState = bl_BotResetGoalState,
	.ai.BotResetAvoidGoals = bl_BotResetAvoidGoals,
	.ai.BotRemoveFromAvoidGoals = bl_BotRemoveFromAvoidGoals,
	.ai.BotPushGoal = bl_BotPushGoal,
	.ai.BotPopGoal = bl_BotPopGoal,
	.ai.BotEmptyGoalStack = bl_BotEmptyGoalStack,
	.ai.BotDumpAvoidGoals = bl_BotDumpAvoidGoals,
	.ai.BotDumpGoalStack = bl_BotDumpGoalStack,
	.ai.BotGoalName = bl_BotGoalName,
	.ai.BotGetTopGoal = bl_BotGetTopGoal,
	.ai.BotGetSecondGoal = bl_BotGetSecondGoal,
	.ai.BotChooseLTGItem = bl_BotChooseLTGItem,
	.ai.BotChooseNBGItem = bl_BotChooseNBGItem,
	.ai.BotTouchingGoal = bl_BotTouchingGoal,
	.ai.BotItemGoalInVisButNotVisible = bl_BotItemGoalInVisButNotVisible,
	.ai.BotGetLevelItemGoal = bl_BotGetLevelItemGoal,
	.ai.BotGetNextCampSpotGoal = bl_BotGetNextCampSpotGoal,
	.ai.BotGetMapLocationGoal = bl_BotGetMapLocationGoal,
	.ai.BotAvoidGoalTime = bl_BotAvoidGoalTime,
	.ai.BotSetAvoidGoalTime = bl_BotSetAvoidGoalTime,
	.ai.BotInitLevelItems = bl_BotInitLevelItems,
	.ai.BotUpdateEntityItems = bl_BotUpdateEntityItems,
	.ai.BotLoadItemWeights = bl_BotLoadItemWeights,
	.ai.BotFreeItemWeights = bl_BotFreeItemWeights,
	.ai.BotInterbreedGoalFuzzyLogic = bl_BotInterbreedGoalFuzzyLogic,
	.ai.BotSaveGoalFuzzyLogic = bl_BotSaveGoalFuzzyLogic,
	.ai.BotMutateGoalFuzzyLogic = bl_BotMutateGoalFuzzyLogic,
	.ai.BotAllocGoalState = bl_BotAllocGoalState,
	.ai.BotFreeGoalState = bl_BotFreeGoalState,
	.ai.BotResetMoveState = bl_BotResetMoveState,
	.ai.BotMoveToGoal = bl_BotMoveToGoal,
	.ai.BotMoveInDirection = bl_BotMoveInDirection,
	.ai.BotResetAvoidReach = bl_BotResetAvoidReach,
	.ai.BotResetLastAvoidReach = bl_BotResetLastAvoidReach,
	.ai.BotReachabilityArea = bl_BotReachabilityArea,
	.ai.BotMovementViewTarget = bl_BotMovementViewTarget,
	.ai.BotPredictVisiblePosition = bl_BotPredictVisiblePosition,
	.ai.BotAllocMoveState = bl_BotAllocMoveState,
	.ai.BotFreeMoveState = bl_BotFreeMoveState,
	.ai.BotInitMoveState = bl_BotInitMoveState,
	.ai.BotAddAvoidSpot = bl_BotAddAvoidSpot,
	.ai.BotChooseBestFightWeapon = bl_BotChooseBestFightWeapon,
	.ai.BotGetWeaponInfo = bl_BotGetWeaponInfo,
	.ai.BotLoadWeaponWeights = bl_BotLoadWeaponWeights,
	.ai.BotAllocWeaponState = bl_BotAllocWeaponState,
	.ai.BotFreeWeaponState = bl_BotFreeWeaponState,
	.ai.BotResetWeaponState = bl_BotResetWeaponState,
	.ai.GeneticParentsAndChildSelection = bl_GeneticParentsAndChildSelection,
	.BotLibVarSet = bl_BotLibVarSet,
	.BotLibVarGet = bl_BotLibVarGet,
	.PC_AddGlobalDefine = bl_PC_AddGlobalDefine,
	.PC_LoadSourceHandle = bl_PC_LoadSourceHandle,
	.PC_FreeSourceHandle = bl_PC_FreeSourceHandle,
	.PC_ReadTokenHandle = bl_PC_ReadTokenHandle,
	.PC_SourceFileAndLine = bl_PC_SourceFileAndLine,
	.BotLibStartFrame = bl_BotLibStartFrame,
	.BotLibLoadMap = bl_BotLibLoadMap,
	.BotLibUpdateEntity = bl_BotLibUpdateEntity,
	.Test = bl_Test,
};

/* ---- the system calls: each argument's kind (i an int, n a length, f a float,
 * s a string, p memory), and p's size, times the argument that counts it ------ */
typedef struct { char kind; int size, count; } arg_t;
static const struct { int call; const char *name; int n; arg_t a[14]; } traps[] = {
	{ G_PRINT, "G_PRINT", 1, { { 's', 0, 0 } } },
	{ G_ERROR, "G_ERROR", 1, { { 's', 0, 0 } } },
	{ G_MILLISECONDS, "G_MILLISECONDS", 0, { { 0, 0, 0 } } },
	{ G_CVAR_REGISTER, "G_CVAR_REGISTER", 4, { { 'p', sizeof(vmCvar_t), 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 'i', 0, 0 } } },
	{ G_CVAR_UPDATE, "G_CVAR_UPDATE", 1, { { 'p', sizeof(vmCvar_t), 0 } } },
	{ G_CVAR_SET, "G_CVAR_SET", 2, { { 's', 0, 0 }, { 's', 0, 0 } } },
	{ G_CVAR_VARIABLE_INTEGER_VALUE, "G_CVAR_VARIABLE_INTEGER_VALUE", 1, { { 's', 0, 0 } } },
	{ G_CVAR_VARIABLE_STRING_BUFFER, "G_CVAR_VARIABLE_STRING_BUFFER", 3, { { 's', 0, 0 }, { 'p', 1, 3 }, { 'n', 0, 0 } } },
	{ G_ARGC, "G_ARGC", 0, { { 0, 0, 0 } } },
	{ G_ARGV, "G_ARGV", 3, { { 'i', 0, 0 }, { 'p', 1, 3 }, { 'n', 0, 0 } } },
	{ G_SEND_CONSOLE_COMMAND, "G_SEND_CONSOLE_COMMAND", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ G_FS_FOPEN_FILE, "G_FS_FOPEN_FILE", 3, { { 's', 0, 0 }, { 'p', sizeof(fileHandle_t), 0 }, { 'i', 0, 0 } } },
	{ G_FS_READ, "G_FS_READ", 3, { { 'p', 1, 2 }, { 'n', 0, 0 }, { 'i', 0, 0 } } },
	{ G_FS_WRITE, "G_FS_WRITE", 3, { { 'p', 1, 2 }, { 'n', 0, 0 }, { 'i', 0, 0 } } },
	{ G_FS_FCLOSE_FILE, "G_FS_FCLOSE_FILE", 1, { { 'i', 0, 0 } } },
	{ G_FS_GETFILELIST, "G_FS_GETFILELIST", 4, { { 's', 0, 0 }, { 's', 0, 0 }, { 'p', 1, 4 }, { 'n', 0, 0 } } },
	{ G_FS_SEEK, "G_FS_SEEK", 3, { { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ G_LOCATE_GAME_DATA, "G_LOCATE_GAME_DATA", 5, { { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ G_DROP_CLIENT, "G_DROP_CLIENT", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ G_AUTH_DROP_CLIENT, "G_AUTH_DROP_CLIENT", 3, { { 'i', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 } } },
	{ G_SEND_SERVER_COMMAND, "G_SEND_SERVER_COMMAND", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ G_LINKENTITY, "G_LINKENTITY", 1, { { 'p', sizeof(sharedEntity_t), 0 } } },
	{ G_UNLINKENTITY, "G_UNLINKENTITY", 1, { { 'p', sizeof(sharedEntity_t), 0 } } },
	{ G_ENTITIES_IN_BOX, "G_ENTITIES_IN_BOX", 4, { { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', sizeof(int), 4 }, { 'n', 0, 0 } } },
	{ G_ENTITY_CONTACT, "G_ENTITY_CONTACT", 3, { { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', sizeof(sharedEntity_t), 0 } } },
	{ G_ENTITY_CONTACTCAPSULE, "G_ENTITY_CONTACTCAPSULE", 3, { { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', sizeof(sharedEntity_t), 0 } } },
	{ G_TRACE, "G_TRACE", 7, { { 'p', sizeof(trace_t), 0 }, { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', 12, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ G_TRACECAPSULE, "G_TRACECAPSULE", 7, { { 'p', sizeof(trace_t), 0 }, { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', 12, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ G_POINT_CONTENTS, "G_POINT_CONTENTS", 2, { { 'p', 12, 0 }, { 'i', 0, 0 } } },
	{ G_SET_BRUSH_MODEL, "G_SET_BRUSH_MODEL", 2, { { 'p', sizeof(sharedEntity_t), 0 }, { 's', 0, 0 } } },
	{ G_IN_PVS, "G_IN_PVS", 2, { { 'p', 12, 0 }, { 'p', 12, 0 } } },
	{ G_IN_PVS_IGNORE_PORTALS, "G_IN_PVS_IGNORE_PORTALS", 2, { { 'p', 12, 0 }, { 'p', 12, 0 } } },
	{ G_SET_CONFIGSTRING, "G_SET_CONFIGSTRING", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ G_GET_CONFIGSTRING, "G_GET_CONFIGSTRING", 3, { { 'i', 0, 0 }, { 'p', 1, 3 }, { 'n', 0, 0 } } },
	{ G_SET_USERINFO, "G_SET_USERINFO", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ G_GET_USERINFO, "G_GET_USERINFO", 3, { { 'i', 0, 0 }, { 'p', 1, 3 }, { 'n', 0, 0 } } },
	{ G_GET_SERVERINFO, "G_GET_SERVERINFO", 2, { { 'p', 1, 2 }, { 'n', 0, 0 } } },
	{ G_ADJUST_AREA_PORTAL_STATE, "G_ADJUST_AREA_PORTAL_STATE", 2, { { 'p', sizeof(sharedEntity_t), 0 }, { 'i', 0, 0 } } },
	{ G_AREAS_CONNECTED, "G_AREAS_CONNECTED", 2, { { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ G_BOT_ALLOCATE_CLIENT, "G_BOT_ALLOCATE_CLIENT", 0, { { 0, 0, 0 } } },
	{ G_BOT_FREE_CLIENT, "G_BOT_FREE_CLIENT", 1, { { 'i', 0, 0 } } },
	{ G_GET_USERCMD, "G_GET_USERCMD", 2, { { 'i', 0, 0 }, { 'p', sizeof(usercmd_t), 0 } } },
	{ G_GET_ENTITY_TOKEN, "G_GET_ENTITY_TOKEN", 2, { { 'p', 1, 2 }, { 'n', 0, 0 } } },
	{ G_DEBUG_POLYGON_CREATE, "G_DEBUG_POLYGON_CREATE", 3, { { 'i', 0, 0 }, { 'n', 0, 0 }, { 'p', sizeof(vec3_t), 2 } } },
	{ G_DEBUG_POLYGON_DELETE, "G_DEBUG_POLYGON_DELETE", 1, { { 'i', 0, 0 } } },
	{ G_REAL_TIME, "G_REAL_TIME", 1, { { 'p', sizeof(qtime_t), 0 } } },
	{ G_SNAPVECTOR, "G_SNAPVECTOR", 1, { { 'p', 12, 0 } } },
	{ BOTLIB_SETUP, "BOTLIB_SETUP", 0, { { 0, 0, 0 } } },
	{ BOTLIB_SHUTDOWN, "BOTLIB_SHUTDOWN", 0, { { 0, 0, 0 } } },
	{ BOTLIB_LIBVAR_SET, "BOTLIB_LIBVAR_SET", 2, { { 's', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_LIBVAR_GET, "BOTLIB_LIBVAR_GET", 3, { { 's', 0, 0 }, { 'p', 1, 3 }, { 'n', 0, 0 } } },
	{ BOTLIB_PC_ADD_GLOBAL_DEFINE, "BOTLIB_PC_ADD_GLOBAL_DEFINE", 1, { { 's', 0, 0 } } },
	{ BOTLIB_PC_LOAD_SOURCE, "BOTLIB_PC_LOAD_SOURCE", 1, { { 's', 0, 0 } } },
	{ BOTLIB_PC_FREE_SOURCE, "BOTLIB_PC_FREE_SOURCE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_PC_READ_TOKEN, "BOTLIB_PC_READ_TOKEN", 2, { { 'i', 0, 0 }, { 'p', sizeof(pc_token_t), 0 } } },
	{ BOTLIB_PC_SOURCE_FILE_AND_LINE, "BOTLIB_PC_SOURCE_FILE_AND_LINE", 3, { { 'i', 0, 0 }, { 'p', 600, 0 }, { 'p', 4, 0 } } },
	{ BOTLIB_START_FRAME, "BOTLIB_START_FRAME", 1, { { 'f', 0, 0 } } },
	{ BOTLIB_LOAD_MAP, "BOTLIB_LOAD_MAP", 1, { { 's', 0, 0 } } },
	{ BOTLIB_UPDATENTITY, "BOTLIB_UPDATENTITY", 2, { { 'i', 0, 0 }, { 'p', sizeof(bot_entitystate_t), 0 } } },
	{ BOTLIB_TEST, "BOTLIB_TEST", 4, { { 'i', 0, 0 }, { 's', 0, 0 }, { 'p', 12, 0 }, { 'p', 12, 0 } } },
	{ BOTLIB_GET_SNAPSHOT_ENTITY, "BOTLIB_GET_SNAPSHOT_ENTITY", 2, { { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_GET_CONSOLE_MESSAGE, "BOTLIB_GET_CONSOLE_MESSAGE", 3, { { 'i', 0, 0 }, { 'p', 1, 3 }, { 'n', 0, 0 } } },
	{ BOTLIB_USER_COMMAND, "BOTLIB_USER_COMMAND", 2, { { 'i', 0, 0 }, { 'p', sizeof(usercmd_t), 0 } } },
	{ BOTLIB_AAS_BBOX_AREAS, "BOTLIB_AAS_BBOX_AREAS", 4, { { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', sizeof(int), 4 }, { 'n', 0, 0 } } },
	{ BOTLIB_AAS_AREA_INFO, "BOTLIB_AAS_AREA_INFO", 2, { { 'i', 0, 0 }, { 'p', sizeof(aas_areainfo_t), 0 } } },
	{ BOTLIB_AAS_ALTERNATIVE_ROUTE_GOAL, "BOTLIB_AAS_ALTERNATIVE_ROUTE_GOAL", 8, { { 'p', 12, 0 }, { 'i', 0, 0 }, { 'p', 12, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'p', sizeof(aas_altroutegoal_t), 7 }, { 'n', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AAS_ENTITY_INFO, "BOTLIB_AAS_ENTITY_INFO", 2, { { 'i', 0, 0 }, { 'p', sizeof(aas_entityinfo_t), 0 } } },
	{ BOTLIB_AAS_INITIALIZED, "BOTLIB_AAS_INITIALIZED", 0, { { 0, 0, 0 } } },
	{ BOTLIB_AAS_PRESENCE_TYPE_BOUNDING_BOX, "BOTLIB_AAS_PRESENCE_TYPE_BOUNDING_BOX", 3, { { 'i', 0, 0 }, { 'p', 12, 0 }, { 'p', 12, 0 } } },
	{ BOTLIB_AAS_TIME, "BOTLIB_AAS_TIME", 0, { { 0, 0, 0 } } },
	{ BOTLIB_AAS_POINT_AREA_NUM, "BOTLIB_AAS_POINT_AREA_NUM", 1, { { 'p', 12, 0 } } },
	{ BOTLIB_AAS_POINT_REACHABILITY_AREA_INDEX, "BOTLIB_AAS_POINT_REACHABILITY_AREA_INDEX", 1, { { 'p', 12, 0 } } },
	{ BOTLIB_AAS_TRACE_AREAS, "BOTLIB_AAS_TRACE_AREAS", 5, { { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', sizeof(int), 5 }, { 'p', sizeof(vec3_t), 5 }, { 'n', 0, 0 } } },
	{ BOTLIB_AAS_POINT_CONTENTS, "BOTLIB_AAS_POINT_CONTENTS", 1, { { 'p', 12, 0 } } },
	{ BOTLIB_AAS_NEXT_BSP_ENTITY, "BOTLIB_AAS_NEXT_BSP_ENTITY", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AAS_VALUE_FOR_BSP_EPAIR_KEY, "BOTLIB_AAS_VALUE_FOR_BSP_EPAIR_KEY", 4, { { 'i', 0, 0 }, { 's', 0, 0 }, { 'p', 1, 4 }, { 'n', 0, 0 } } },
	{ BOTLIB_AAS_VECTOR_FOR_BSP_EPAIR_KEY, "BOTLIB_AAS_VECTOR_FOR_BSP_EPAIR_KEY", 3, { { 'i', 0, 0 }, { 's', 0, 0 }, { 'p', 12, 0 } } },
	{ BOTLIB_AAS_FLOAT_FOR_BSP_EPAIR_KEY, "BOTLIB_AAS_FLOAT_FOR_BSP_EPAIR_KEY", 3, { { 'i', 0, 0 }, { 's', 0, 0 }, { 'p', sizeof(float), 0 } } },
	{ BOTLIB_AAS_INT_FOR_BSP_EPAIR_KEY, "BOTLIB_AAS_INT_FOR_BSP_EPAIR_KEY", 3, { { 'i', 0, 0 }, { 's', 0, 0 }, { 'p', sizeof(int), 0 } } },
	{ BOTLIB_AAS_AREA_REACHABILITY, "BOTLIB_AAS_AREA_REACHABILITY", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AAS_AREA_TRAVEL_TIME_TO_GOAL_AREA, "BOTLIB_AAS_AREA_TRAVEL_TIME_TO_GOAL_AREA", 4, { { 'i', 0, 0 }, { 'p', 12, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AAS_ENABLE_ROUTING_AREA, "BOTLIB_AAS_ENABLE_ROUTING_AREA", 2, { { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AAS_PREDICT_ROUTE, "BOTLIB_AAS_PREDICT_ROUTE", 11, { { 'p', sizeof(aas_predictroute_t), 0 }, { 'i', 0, 0 }, { 'p', 12, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AAS_SWIMMING, "BOTLIB_AAS_SWIMMING", 1, { { 'p', 12, 0 } } },
	{ BOTLIB_AAS_PREDICT_CLIENT_MOVEMENT, "BOTLIB_AAS_PREDICT_CLIENT_MOVEMENT", 13, { { 'p', sizeof(aas_clientmove_t), 0 }, { 'i', 0, 0 }, { 'p', 12, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'p', 12, 0 }, { 'p', 12, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'f', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_EA_SAY, "BOTLIB_EA_SAY", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_EA_SAY_TEAM, "BOTLIB_EA_SAY_TEAM", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_EA_COMMAND, "BOTLIB_EA_COMMAND", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_EA_ACTION, "BOTLIB_EA_ACTION", 2, { { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_EA_GESTURE, "BOTLIB_EA_GESTURE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_TALK, "BOTLIB_EA_TALK", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_ATTACK, "BOTLIB_EA_ATTACK", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_USE, "BOTLIB_EA_USE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_RESPAWN, "BOTLIB_EA_RESPAWN", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_CROUCH, "BOTLIB_EA_CROUCH", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_MOVE_UP, "BOTLIB_EA_MOVE_UP", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_MOVE_DOWN, "BOTLIB_EA_MOVE_DOWN", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_MOVE_FORWARD, "BOTLIB_EA_MOVE_FORWARD", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_MOVE_BACK, "BOTLIB_EA_MOVE_BACK", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_MOVE_LEFT, "BOTLIB_EA_MOVE_LEFT", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_MOVE_RIGHT, "BOTLIB_EA_MOVE_RIGHT", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_SELECT_WEAPON, "BOTLIB_EA_SELECT_WEAPON", 2, { { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_EA_JUMP, "BOTLIB_EA_JUMP", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_DELAYED_JUMP, "BOTLIB_EA_DELAYED_JUMP", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_EA_MOVE, "BOTLIB_EA_MOVE", 3, { { 'i', 0, 0 }, { 'p', 12, 0 }, { 'f', 0, 0 } } },
	{ BOTLIB_EA_VIEW, "BOTLIB_EA_VIEW", 2, { { 'i', 0, 0 }, { 'p', 12, 0 } } },
	{ BOTLIB_EA_END_REGULAR, "BOTLIB_EA_END_REGULAR", 2, { { 'i', 0, 0 }, { 'f', 0, 0 } } },
	{ BOTLIB_EA_GET_INPUT, "BOTLIB_EA_GET_INPUT", 3, { { 'i', 0, 0 }, { 'f', 0, 0 }, { 'p', sizeof(bot_input_t), 0 } } },
	{ BOTLIB_EA_RESET_INPUT, "BOTLIB_EA_RESET_INPUT", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_LOAD_CHARACTER, "BOTLIB_AI_LOAD_CHARACTER", 2, { { 's', 0, 0 }, { 'f', 0, 0 } } },
	{ BOTLIB_AI_FREE_CHARACTER, "BOTLIB_AI_FREE_CHARACTER", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_CHARACTERISTIC_FLOAT, "BOTLIB_AI_CHARACTERISTIC_FLOAT", 2, { { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_CHARACTERISTIC_BFLOAT, "BOTLIB_AI_CHARACTERISTIC_BFLOAT", 4, { { 'i', 0, 0 }, { 'i', 0, 0 }, { 'f', 0, 0 }, { 'f', 0, 0 } } },
	{ BOTLIB_AI_CHARACTERISTIC_INTEGER, "BOTLIB_AI_CHARACTERISTIC_INTEGER", 2, { { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_CHARACTERISTIC_BINTEGER, "BOTLIB_AI_CHARACTERISTIC_BINTEGER", 4, { { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_CHARACTERISTIC_STRING, "BOTLIB_AI_CHARACTERISTIC_STRING", 4, { { 'i', 0, 0 }, { 'i', 0, 0 }, { 'p', 1, 4 }, { 'n', 0, 0 } } },
	{ BOTLIB_AI_ALLOC_CHAT_STATE, "BOTLIB_AI_ALLOC_CHAT_STATE", 0, { { 0, 0, 0 } } },
	{ BOTLIB_AI_FREE_CHAT_STATE, "BOTLIB_AI_FREE_CHAT_STATE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_QUEUE_CONSOLE_MESSAGE, "BOTLIB_AI_QUEUE_CONSOLE_MESSAGE", 3, { { 'i', 0, 0 }, { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_AI_REMOVE_CONSOLE_MESSAGE, "BOTLIB_AI_REMOVE_CONSOLE_MESSAGE", 2, { { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_NEXT_CONSOLE_MESSAGE, "BOTLIB_AI_NEXT_CONSOLE_MESSAGE", 2, { { 'i', 0, 0 }, { 'p', offsetof(bot_consolemessage_t, prev), 0 } } },
	{ BOTLIB_AI_NUM_CONSOLE_MESSAGE, "BOTLIB_AI_NUM_CONSOLE_MESSAGE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_INITIAL_CHAT, "BOTLIB_AI_INITIAL_CHAT", 11, { { 'i', 0, 0 }, { 's', 0, 0 }, { 'i', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_AI_NUM_INITIAL_CHATS, "BOTLIB_AI_NUM_INITIAL_CHATS", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_AI_REPLY_CHAT, "BOTLIB_AI_REPLY_CHAT", 12, { { 'i', 0, 0 }, { 's', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_AI_CHAT_LENGTH, "BOTLIB_AI_CHAT_LENGTH", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_ENTER_CHAT, "BOTLIB_AI_ENTER_CHAT", 3, { { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_GET_CHAT_MESSAGE, "BOTLIB_AI_GET_CHAT_MESSAGE", 3, { { 'i', 0, 0 }, { 'p', 1, 3 }, { 'n', 0, 0 } } },
	{ BOTLIB_AI_STRING_CONTAINS, "BOTLIB_AI_STRING_CONTAINS", 3, { { 's', 0, 0 }, { 's', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_FIND_MATCH, "BOTLIB_AI_FIND_MATCH", 3, { { 's', 0, 0 }, { 'p', sizeof(bot_match_t), 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_MATCH_VARIABLE, "BOTLIB_AI_MATCH_VARIABLE", 4, { { 'p', sizeof(bot_match_t), 0 }, { 'i', 0, 0 }, { 'p', 1, 4 }, { 'n', 0, 0 } } },
	{ BOTLIB_AI_UNIFY_WHITE_SPACES, "BOTLIB_AI_UNIFY_WHITE_SPACES", 1, { { 's', 0, 0 } } },
	{ BOTLIB_AI_REPLACE_SYNONYMS, "BOTLIB_AI_REPLACE_SYNONYMS", 2, { { 's', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_LOAD_CHAT_FILE, "BOTLIB_AI_LOAD_CHAT_FILE", 3, { { 'i', 0, 0 }, { 's', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_AI_SET_CHAT_GENDER, "BOTLIB_AI_SET_CHAT_GENDER", 2, { { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_SET_CHAT_NAME, "BOTLIB_AI_SET_CHAT_NAME", 3, { { 'i', 0, 0 }, { 's', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_RESET_GOAL_STATE, "BOTLIB_AI_RESET_GOAL_STATE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_RESET_AVOID_GOALS, "BOTLIB_AI_RESET_AVOID_GOALS", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_REMOVE_FROM_AVOID_GOALS, "BOTLIB_AI_REMOVE_FROM_AVOID_GOALS", 2, { { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_PUSH_GOAL, "BOTLIB_AI_PUSH_GOAL", 2, { { 'i', 0, 0 }, { 'p', sizeof(bot_goal_t), 0 } } },
	{ BOTLIB_AI_POP_GOAL, "BOTLIB_AI_POP_GOAL", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_EMPTY_GOAL_STACK, "BOTLIB_AI_EMPTY_GOAL_STACK", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_DUMP_AVOID_GOALS, "BOTLIB_AI_DUMP_AVOID_GOALS", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_DUMP_GOAL_STACK, "BOTLIB_AI_DUMP_GOAL_STACK", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_GOAL_NAME, "BOTLIB_AI_GOAL_NAME", 3, { { 'i', 0, 0 }, { 'p', 1, 3 }, { 'n', 0, 0 } } },
	{ BOTLIB_AI_GET_TOP_GOAL, "BOTLIB_AI_GET_TOP_GOAL", 2, { { 'i', 0, 0 }, { 'p', sizeof(bot_goal_t), 0 } } },
	{ BOTLIB_AI_GET_SECOND_GOAL, "BOTLIB_AI_GET_SECOND_GOAL", 2, { { 'i', 0, 0 }, { 'p', sizeof(bot_goal_t), 0 } } },
	{ BOTLIB_AI_CHOOSE_LTG_ITEM, "BOTLIB_AI_CHOOSE_LTG_ITEM", 4, { { 'i', 0, 0 }, { 'p', 12, 0 }, { 'p', 1024, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_CHOOSE_NBG_ITEM, "BOTLIB_AI_CHOOSE_NBG_ITEM", 6, { { 'i', 0, 0 }, { 'p', 12, 0 }, { 'p', 1024, 0 }, { 'i', 0, 0 }, { 'p', sizeof(bot_goal_t), 0 }, { 'f', 0, 0 } } },
	{ BOTLIB_AI_TOUCHING_GOAL, "BOTLIB_AI_TOUCHING_GOAL", 2, { { 'p', 12, 0 }, { 'p', sizeof(bot_goal_t), 0 } } },
	{ BOTLIB_AI_ITEM_GOAL_IN_VIS_BUT_NOT_VISIBLE, "BOTLIB_AI_ITEM_GOAL_IN_VIS_BUT_NOT_VISIBLE", 4, { { 'i', 0, 0 }, { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', sizeof(bot_goal_t), 0 } } },
	{ BOTLIB_AI_GET_LEVEL_ITEM_GOAL, "BOTLIB_AI_GET_LEVEL_ITEM_GOAL", 3, { { 'i', 0, 0 }, { 's', 0, 0 }, { 'p', sizeof(bot_goal_t), 0 } } },
	{ BOTLIB_AI_GET_NEXT_CAMP_SPOT_GOAL, "BOTLIB_AI_GET_NEXT_CAMP_SPOT_GOAL", 2, { { 'i', 0, 0 }, { 'p', sizeof(bot_goal_t), 0 } } },
	{ BOTLIB_AI_GET_MAP_LOCATION_GOAL, "BOTLIB_AI_GET_MAP_LOCATION_GOAL", 2, { { 's', 0, 0 }, { 'p', sizeof(bot_goal_t), 0 } } },
	{ BOTLIB_AI_AVOID_GOAL_TIME, "BOTLIB_AI_AVOID_GOAL_TIME", 2, { { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_SET_AVOID_GOAL_TIME, "BOTLIB_AI_SET_AVOID_GOAL_TIME", 3, { { 'i', 0, 0 }, { 'i', 0, 0 }, { 'f', 0, 0 } } },
	{ BOTLIB_AI_INIT_LEVEL_ITEMS, "BOTLIB_AI_INIT_LEVEL_ITEMS", 0, { { 0, 0, 0 } } },
	{ BOTLIB_AI_UPDATE_ENTITY_ITEMS, "BOTLIB_AI_UPDATE_ENTITY_ITEMS", 0, { { 0, 0, 0 } } },
	{ BOTLIB_AI_LOAD_ITEM_WEIGHTS, "BOTLIB_AI_LOAD_ITEM_WEIGHTS", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_AI_FREE_ITEM_WEIGHTS, "BOTLIB_AI_FREE_ITEM_WEIGHTS", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_INTERBREED_GOAL_FUZZY_LOGIC, "BOTLIB_AI_INTERBREED_GOAL_FUZZY_LOGIC", 3, { { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_SAVE_GOAL_FUZZY_LOGIC, "BOTLIB_AI_SAVE_GOAL_FUZZY_LOGIC", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_AI_MUTATE_GOAL_FUZZY_LOGIC, "BOTLIB_AI_MUTATE_GOAL_FUZZY_LOGIC", 2, { { 'i', 0, 0 }, { 'f', 0, 0 } } },
	{ BOTLIB_AI_ALLOC_GOAL_STATE, "BOTLIB_AI_ALLOC_GOAL_STATE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_FREE_GOAL_STATE, "BOTLIB_AI_FREE_GOAL_STATE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_RESET_MOVE_STATE, "BOTLIB_AI_RESET_MOVE_STATE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_ADD_AVOID_SPOT, "BOTLIB_AI_ADD_AVOID_SPOT", 4, { { 'i', 0, 0 }, { 'p', 12, 0 }, { 'f', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_MOVE_TO_GOAL, "BOTLIB_AI_MOVE_TO_GOAL", 4, { { 'p', sizeof(bot_moveresult_t), 0 }, { 'i', 0, 0 }, { 'p', sizeof(bot_goal_t), 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_MOVE_IN_DIRECTION, "BOTLIB_AI_MOVE_IN_DIRECTION", 4, { { 'i', 0, 0 }, { 'p', 12, 0 }, { 'f', 0, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_RESET_AVOID_REACH, "BOTLIB_AI_RESET_AVOID_REACH", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_RESET_LAST_AVOID_REACH, "BOTLIB_AI_RESET_LAST_AVOID_REACH", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_REACHABILITY_AREA, "BOTLIB_AI_REACHABILITY_AREA", 2, { { 'p', 12, 0 }, { 'i', 0, 0 } } },
	{ BOTLIB_AI_MOVEMENT_VIEW_TARGET, "BOTLIB_AI_MOVEMENT_VIEW_TARGET", 5, { { 'i', 0, 0 }, { 'p', sizeof(bot_goal_t), 0 }, { 'i', 0, 0 }, { 'f', 0, 0 }, { 'p', 12, 0 } } },
	{ BOTLIB_AI_PREDICT_VISIBLE_POSITION, "BOTLIB_AI_PREDICT_VISIBLE_POSITION", 5, { { 'p', 12, 0 }, { 'i', 0, 0 }, { 'p', sizeof(bot_goal_t), 0 }, { 'i', 0, 0 }, { 'p', 12, 0 } } },
	{ BOTLIB_AI_ALLOC_MOVE_STATE, "BOTLIB_AI_ALLOC_MOVE_STATE", 0, { { 0, 0, 0 } } },
	{ BOTLIB_AI_FREE_MOVE_STATE, "BOTLIB_AI_FREE_MOVE_STATE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_INIT_MOVE_STATE, "BOTLIB_AI_INIT_MOVE_STATE", 2, { { 'i', 0, 0 }, { 'p', sizeof(bot_initmove_t), 0 } } },
	{ BOTLIB_AI_CHOOSE_BEST_FIGHT_WEAPON, "BOTLIB_AI_CHOOSE_BEST_FIGHT_WEAPON", 2, { { 'i', 0, 0 }, { 'p', 1024, 0 } } },
	{ BOTLIB_AI_GET_WEAPON_INFO, "BOTLIB_AI_GET_WEAPON_INFO", 3, { { 'i', 0, 0 }, { 'i', 0, 0 }, { 'p', sizeof(weaponinfo_t), 0 } } },
	{ BOTLIB_AI_LOAD_WEAPON_WEIGHTS, "BOTLIB_AI_LOAD_WEAPON_WEIGHTS", 2, { { 'i', 0, 0 }, { 's', 0, 0 } } },
	{ BOTLIB_AI_ALLOC_WEAPON_STATE, "BOTLIB_AI_ALLOC_WEAPON_STATE", 0, { { 0, 0, 0 } } },
	{ BOTLIB_AI_FREE_WEAPON_STATE, "BOTLIB_AI_FREE_WEAPON_STATE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_RESET_WEAPON_STATE, "BOTLIB_AI_RESET_WEAPON_STATE", 1, { { 'i', 0, 0 } } },
	{ BOTLIB_AI_GENETIC_PARENTS_AND_CHILD_SELECTION, "BOTLIB_AI_GENETIC_PARENTS_AND_CHILD_SELECTION", 5, { { 'n', 0, 0 }, { 'p', sizeof(float), 1 }, { 'p', sizeof(int), 0 }, { 'p', sizeof(int), 0 }, { 'p', sizeof(int), 0 } } },
	{ G_NET_STRINGTOADR, "G_NET_STRINGTOADR", 2, { { 's', 0, 0 }, { 'p', sizeof(netadr_t), 0 } } },
	{ G_NET_SENDPACKET, "G_NET_SENDPACKET", 7, { { 'n', 0, 0 }, { 'p', 1, 1 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 }, { 'i', 0, 0 } } },
	{ TRAP_MEMSET, "TRAP_MEMSET", 3, { { 'p', 1, 3 }, { 'i', 0, 0 }, { 'n', 0, 0 } } },
	{ TRAP_MEMCPY, "TRAP_MEMCPY", 3, { { 'p', 1, 3 }, { 'p', 1, 3 }, { 'n', 0, 0 } } },
	{ TRAP_STRNCPY, "TRAP_STRNCPY", 3, { { 'p', 1, 3 }, { 'p', 1, 3 }, { 'n', 0, 0 } } },
	{ TRAP_SIN, "TRAP_SIN", 1, { { 'f', 0, 0 } } },
	{ TRAP_COS, "TRAP_COS", 1, { { 'f', 0, 0 } } },
	{ TRAP_ATAN2, "TRAP_ATAN2", 2, { { 'f', 0, 0 }, { 'f', 0, 0 } } },
	{ TRAP_SQRT, "TRAP_SQRT", 1, { { 'f', 0, 0 } } },
	{ TRAP_MATRIXMULTIPLY, "TRAP_MATRIXMULTIPLY", 3, { { 'p', 36, 0 }, { 'p', 36, 0 }, { 'p', 36, 0 } } },
	{ TRAP_ANGLEVECTORS, "TRAP_ANGLEVECTORS", 4, { { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', 12, 0 }, { 'p', 12, 0 } } },
	{ TRAP_PERPENDICULARVECTOR, "TRAP_PERPENDICULARVECTOR", 2, { { 'p', 12, 0 }, { 'p', 12, 0 } } },
	{ TRAP_FLOOR, "TRAP_FLOOR", 1, { { 'f', 0, 0 } } },
	{ TRAP_CEIL, "TRAP_CEIL", 1, { { 'f', 0, 0 } } },
};
#define NTRAPS ((int)(sizeof(traps) / sizeof(traps[0])))
static int done[NTRAPS];
const char *game_uncovered(void) { int i; for (i = 0; i < NTRAPS; i++) if (!done[i] && traps[i].call != G_ERROR) return traps[i].name; return NULL; }

static const char *opname; static intptr_t result;
/* where the engine can't take NULL */
static int needs(int call) {
	switch (call) { case G_CVAR_VARIABLE_STRING_BUFFER: case G_SEND_SERVER_COMMAND: case G_SET_BRUSH_MODEL: case G_ENTITY_CONTACT: case G_ENTITY_CONTACTCAPSULE: case G_GET_USERCMD: case BOTLIB_PC_SOURCE_FILE_AND_LINE:
	case TRAP_MEMSET: case TRAP_MEMCPY: case TRAP_STRNCPY: case TRAP_MATRIXMULTIPLY: case TRAP_PERPENDICULARVECTOR: case TRAP_ANGLEVECTORS: return 1; } return 0;
}
static intptr_t place(int size, int need) {
	int k = rn(60);
	if (k == 0) return rn(2) ? VMS_ - size + 1 + rn(size) : rn(2) ? VMS_ + 4 + rn(99) : -1 - rn(99);
	if (k == 1 && !need) return 0;
	if (size >= VMS_ - 16) return 16;
	return k < 22 ? VMS_ - size : 16 + (rn(VMS_ - size - 16) & (k < 28 ? ~0 : ~3)); /* (UrT's game passes unaligned pointers too) */
}
static intptr_t string(const char *s, int need) { int n = strlen(s) + 1; intptr_t at = place(n, need); if (at > 0 && at <= VMS_ - n) memcpy(vmem[side] + at, s, n); else if (at > 0 && at < VMS_) memset(vmem[side] + at, 'x', VMS_ - at); return at; }
static const char *text(int len) { static char b[4][3000]; static int k; char *s = b[k++ & 3]; int i; for (i = 0; i < len; i++) s[i] = "abcxyz019 _\\^%\"\xe9"[rn(16)]; s[len] = 0; return s; }
static const char *command(int call, intptr_t to) {
	static char b[600]; static const char *const auths[] = { "---", "bob", "Bob", "a_name_that_is_longer_than_thirty_one_characters" }; int i, n;
	if (to == -1) {
		static const char *const words[] = { "ccprint", "ccprint", "ccprint", "CCprint", "ccprin", "cp" }, *const names[] = { "bob", "a_name_that_is_longer_than_thirty_one_characters" };
		i = rn(4) ? 9 + rn(2) : rn(2) ? 8 + rn(4) : (int)rnd();
		Com_sprintf(b, sizeof(b), rn(8) ? "%s %d %s 3" : rn(2) ? "%s 0x%x %s 7 and more" : "%s %d %s", words[rn(6)], i, names[rn(2)]); return b;
	}
	i = rn(5) ? rn(6) : rn(2) ? -1 : 6 + rn(80);
	Com_sprintf(b, sizeof(b), rn(9) ? "%s %d 1 2 3 4 5 %d 7 8 9 %s" : rn(2) ? "%s %d 1 2 3 4 5 %d 7 8 9" : "%s %d x 2 3 4 5 %d 7 8 9 %s", rn(9) ? "scoress" : rn(2) ? "SCORESS" : "scores", i, rn(3) ? rn(2) : (int)rnd(), auths[rn(4)]);
	return b;
}
/* which of the server's two readings of a command this is (for the counts) */
static void note_text(int to, intptr_t at) {
	const char *s = (char *)vmem[side] + at; int w, v[2], i; char name[32], x[32];
	if (at <= 0 || at >= VMS_ || !memchr(s, 0, VMS_ - at)) return;
	if (to == -1 && sscanf(s, "%31s %i %31s %i", x, &w, name, v) == 4 && !Q_stricmp(x, "ccprint") && (w == MATCH_CAP || w == MATCH_UNCAP) && captain >= 0) {
		if (w == MATCH_CAP) HIT(CAP); else HIT(UNCAP);
		for (i = 0; i < SS_->numClients; i++) if (SS_->clients[i].state == CS_ACTIVE && teams[i] != teams[captain] && SS_->clients[i].captain) HIT(OTHERTEAM);
	}
	if (to >= 0 && to < SS_->numClients && sscanf(s, "%31s %i 1 2 3 4 5 %i 7 8 9 %31s", x, &w, v, name) == 4 && !Q_stricmp(x, "scoress")) {
		if (w < 0 || w >= SS_->numClients) { HIT(SCOREBAD); return; }
		HIT(READY); if (!strcmp(name, "---")) HIT(AUTHNONE); else if (!Q_stricmp(name, SS_->clients[w].auth)) HIT(AUTHSAME); else HIT(AUTHNEW);
	}
}
static void system_call(int t) {
	static const char *const cvars[] = { "sv_fps", "SV_FPS", "g_failedvotetime", "G_FailedVoteTime", "sv_fpsx", "g_gametype", "", "sv_fp" };
	intptr_t a[14]; int i, call = traps[t].call, need = needs(call);
	opname = traps[t].name; memset(a, 0, sizeof(a)); a[0] = call;
	for (i = 0; i < traps[t].n; i++) { /* (lengths first) */
		float f; arg_t k = traps[t].a[i]; intptr_t *v = &a[i + 1]; int n, c;
		if (k.kind == 'n') { n = rn(25) ? rn(rn(3) ? 60 : 700) + 1 : rn(3) ? 0 : rn(2) ? -rn(9) : VMS_ + rn(9); if (n < 1 && (call == G_GET_SERVERINFO || call == G_GET_ENTITY_TOKEN) && rn(2)) n = 1; *v = n; }
		else if (k.kind == 'f') { f = rf(); memcpy(&c, &f, 4); *v = rn(2) ? c : (intptr_t)(unsigned)c; }
		else if (k.kind == 'i') { *v = rn(4) ? rn(7) - (rn(9) == 0) : (int)rnd(); if (rn(12) == 0) *v += (intptr_t)(1 + rn(9)) << 32; } /* (a native game's int may come with anything above it) */
	}
	for (i = 0; i < traps[t].n; i++) {
		arg_t k = traps[t].a[i]; intptr_t *v = &a[i + 1], n;
		if (k.kind == 'p') { n = k.count ? a[k.count] * k.size : k.size; if (n < 0) n = 0; if (n > VMS_) n = VMS_; *v = place(n, need); }
		else if (k.kind == 's') *v = string(call == G_SEND_SERVER_COMMAND && rn(5) ? command(call, (int)a[1]) : call == G_CVAR_SET && i == 0 && rn(2) ? cvars[rn(8)] : call == G_SET_BRUSH_MODEL && rn(6) ? va("*%d", rn(60)) : text(rn(5) ? rn(40) : rn(1200)), need);
	}
	if (call == G_SEND_SERVER_COMMAND && rn(2)) { a[1] = -1; a[2] = string(command(call, -1), 1); }
	if (call == G_ADJUST_AREA_PORTAL_STATE && a[1] > 0 && a[1] <= VMS_ - (int)sizeof(sharedEntity_t)) { i = rn(8) ? rn(MAX_GENTITIES) : rn(2) ? -1 - rn(9) : MAX_GENTITIES + rn(2); memcpy(vmem[side] + a[1], &i, 4); if (i >= 0 && i < MAX_GENTITIES && S_->svEntities[i].areanum2 == -1) HIT(NOPORTAL); }
	if (call == G_LOCATE_GAME_DATA) { a[2] = rn(8) ? rn(5) ? rn(MAX_GENTITIES + 1) : rn(2) * MAX_GENTITIES : rn(2) ? -1 : MAX_GENTITIES + 1; a[3] = rn(8) ? sizeof(sharedEntity_t) + 4 * (rn(5) ? rn(60) : 0) : rn(3) ? sizeof(sharedEntity_t) - 1 : rnd(); a[5] = rn(8) ? sizeof(playerState_t) + 4 * (rn(5) ? rn(60) : 0) : rn(3) ? sizeof(playerState_t) - 1 : rnd(); a[1] = rn(12) ? VMS_ - MAX_GENTITIES * a[3] - 4 * rn(9) + 4 * (rn(12) == 0) : 0; if (a[1] < 0) a[1] = 64; a[4] = rn(12) ? 16 + 4 * rn(9000) : rn(2) ? 0 : VMS_ - MAX_CLIENTS * a[5] + 4 * rn(2); }
	if ((call == TRAP_MEMCPY || call == TRAP_STRNCPY) && a[3] > 0 && a[1] < a[2] + a[3] && a[2] < a[1] + a[3]) a[2] = a[1] >= a[3] + 16 ? a[1] - a[3] : a[1] + a[3]; /* (C's copies can't overlap) */
	if (call == TRAP_PERPENDICULARVECTOR && a[2] > 0 && a[2] <= VMS_ - 12) { vec3_t v; for (i = 0; i < 3; i++) v[i] = 1 + rn(99) - 50 * rn(2) + 0.5f; VectorNormalize(v); memcpy(vmem[side] + a[2], v, 12); } /* (a normal: it asserts) */
	if (call >= BOTLIB_EA_SAY && call <= BOTLIB_EA_RESET_INPUT && rn(30) == 0) a[1] = rn(2) ? -1 : SS_->numClients;
	if (call == G_IN_PVS || call == G_IN_PVS_IGNORE_PORTALS) { door = -1; masked = 2; } /* (2: not asked yet) */
	if (!side && call == G_SEND_SERVER_COMMAND) note_text((int)a[1], a[2]);
	result = CALL(SV_GameSystemCalls)(a);
	tf("= %ld", (long)result);
	if (!side) done[t]++;
	if (call == G_IN_PVS || call == G_IN_PVS_IGNORE_PORTALS) { if (!masked) HIT(NOMASK); if (result) HIT(SEEN); else HIT(UNSEEN); if (door == 0) HIT(DOOR); }
	if (call == G_LOCATE_GAME_DATA) { HIT(LOCATED); if (a[3] != S_->gentitySize || a[5] != S_->gameClientSize) bad("sizes"); }
	if (call == G_CVAR_SET && a[1] && (!Q_stricmp((char *)vmem[side] + a[1], "sv_fps") || !Q_stricmp((char *)vmem[side] + a[1], "g_failedvotetime"))) HIT(KEPT);
	if (call == G_GET_ENTITY_TOKEN) { if (result) HIT(TOKEN); else HIT(LASTTOKEN); }
	if (call == BOTLIB_PC_SOURCE_FILE_AND_LINE) { if (result) HIT(LINE); else HIT(NOLINE); }
	if (call == G_SEND_SERVER_COMMAND && ((int)a[1] < -1 || (int)a[1] >= SS_->numClients)) HIT(TONOBODY);
}
static void helpers(void) {
	server_t *S = S_; int i = rn(MAX_GENTITIES), k; sharedEntity_t *e, own; svEntity_t *s; opname = "entities and clients";
	if (!S->gentities) return;
	HIT(HELPERS); e = CALL(SV_GentityNum)(i); I(P(e)); if (P(e) < 0) bad("an entity outside"); if (CALL(SV_NumForGentity)(e) != i) bad("the entity's number");
	I(CALL(SV_NumForGentity)((sharedEntity_t *)((byte *)S->gentities + rn(90000) - 4000)));
	I(P(CALL(SV_GameClientNum)(rn(MAX_CLIENTS)))); I(P(CALL(SV_GentityNum)(-1 - rn(3))) >= -2);
	if (CALL(SV_GEntityForSvEntity)(&S->svEntities[i]) != e) bad("the entity of the server's");
	memset(&own, 0, sizeof(own)); k = rn(5) ? rn(MAX_GENTITIES) : rn(2) ? -1 : MAX_GENTITIES; own.s.number = k;
	s = CALL(SV_SvEntityForGentity)(rn(20) ? &own : NULL); if (s != &S->svEntities[k]) bad("the server's entity");
}
static void world(void) {
	int i, n = SS_->numClients; server_t *S = S_; opname = "world";
	captain = rn(5) - 1 < 0 ? -1 : rn(n); for (i = 0; i <= n; i++) { client_t *c = &SS_->clients[i]; teams[i] = rn(3); c->state = rn(3) || i == n ? CS_ACTIVE : rn(5); c->captain = rn(2) || i == n; c->ready = rn(2); Q_strncpyz(c->auth, rn(2) ? "bob" : "", sizeof(c->auth)); c->lastUsercmd.serverTime = rnd(); c->lastUsercmd.buttons = rn(99); c->gentity = rn(2) || i == n ? (void *)c : NULL; }
	for (i = 0; i < MAX_GENTITIES; i++) { S->svEntities[i].areanum = rn(20); S->svEntities[i].areanum2 = rn(3) - 1; }
	for (i = 0; i < 200; i++) vmem[side][rn(VMS_)] = rnd();
	S->time = rnd(); S->state = rn(3) ? SS_GAME : rn(2); no_enable = rn(6) == 0; enable[side].integer = rn(3); vm_game = rn(4) ? rn(4) : rf();
	for (i = 0; i < MAX_MASTER_SERVERS; i++) { masters[side][i].string = hosts[rn(3)]; masters[side][i].modified = qfalse; }
	entities[side][0] = 0; for (i = rn(12); i > 0; i--) Q_strcat(entities[side], sizeof(entities[0]), rn(3) ? va("{ \"classname\" \"%s\" }\n", text(rn(30))) : rn(2) ? " // note\n\"a b\" /* x */ " : " \"\" ");
	if (rn(3)) S->entityParsePoint = entities[side];
	*(side ? &botlib_export : &ref_botlib_export) = rn(10) ? &botlib : NULL;
}
static void op(void) {
	int k = rn(100), i; vm_t **vm = GVM; intptr_t a[14];
	if (k < 80) system_call(rn(6) ? rn(NTRAPS) : rn(45)); /* (the first are the server's own) */
	else if (k < 84) helpers();
	else if (k < 88) world();
	else if (k < 90) { int t; opname = "bad call"; memset(a, 0, sizeof(a)); do { a[0] = rn(9) ? rn(620) - 2 : (int)rnd(); for (t = 0; t < NTRAPS && traps[t].call != a[0]; t++) {} } while (t < NTRAPS); if (rn(5) == 0) a[0] = G_ARGC + ((intptr_t)1 << 32); CALL(SV_GameSystemCalls)(a); bad("a bad call was taken"); }
	else if (k < 92) { vec3_t p, q; opname = "SV_inPVS"; i = place(12, 1); if (i < 0 || i > VMS_ - 24) i = 16; memcpy(p, vmem[side] + i, 12); memcpy(q, vmem[side] + i + 12, 12); I(CALL(SV_inPVS)((float *)(vmem[side] + i), (float *)(vmem[side] + i + 12))); }
	else if (k < 95) { opname = "init"; for (i = 0; i < MAX_MASTER_SERVERS; i++) if (masters[side][i].string[0]) HIT(MASTER); if (*vm) CALL(SV_ShutdownGameProgs)(); CALL(SV_InitGameProgs)(); if (!*vm) bad("no game"); }
	else if (k < 97) { opname = "restart"; CALL(SV_RestartGameProgs)(); }
	else if (k < 98) { opname = "end"; if (!*vm) HIT(NOGAME); CALL(SV_ShutdownGameProgs)(); if (*vm) bad("still a game"); }
	else { opname = "command"; if (!*vm) S_->state = SS_DEAD; if (S_->state == SS_GAME) HIT(COMMAND); else HIT(NOCOMMAND); I(CALL(SV_GameCommand)()); }
}

static int compare(char *why, int len) {
	int i; static server_t a, b; long o[2][3];
	if (wrong[0]) { Com_sprintf(why, len, "%s: %s", opname, wrong); return 1; }
	if (strcmp(errtext[0], errtext[1])) { Com_sprintf(why, len, "%s: error '%s' / '%s'", opname, errtext[0], errtext[1]); return 1; }
	if (hash[0] != hash[1]) { Com_sprintf(why, len, "%s: the calls or results differ", opname); return 1; }
	if (memcmp(vmem[0], vmem[1], VMS_)) { for (i = 0; vmem[0][i] == vmem[1][i]; i++) {} Com_sprintf(why, len, "%s: the game's memory at %d", opname, i); return 1; }
	for (side = 0; side < 2; side++) { server_t *S = S_; o[side][0] = P(S->gentities); o[side][1] = P(S->gameClients); o[side][2] = S->entityParsePoint ? S->entityParsePoint - entities[side] : -1; }
	a = ref_sv; b = sv; a.gentities = b.gentities = NULL; a.gameClients = b.gameClients = NULL; a.entityParsePoint = b.entityParsePoint = NULL;
	if (memcmp(o[0], o[1], sizeof(o[0])) || memcmp(&a, &b, sizeof(a))) { Com_sprintf(why, len, "%s: sv", opname); return 1; }
	for (i = 0; i <= svs.numClients; i++) { client_t *x = &ref_svs.clients[i], *y = &svs.clients[i]; if (x->state != y->state || x->captain != y->captain || x->ready != y->ready || memcmp(x->auth, y->auth, sizeof(x->auth)) || !x->gentity != !y->gentity || memcmp(&x->lastUsercmd, &y->lastUsercmd, sizeof(x->lastUsercmd))) { Com_sprintf(why, len, "%s: client %d", opname, i); return 1; } }
	for (i = 0; i < MAX_MASTER_SERVERS; i++) if (masters[0][i].modified != masters[1][i].modified) { Com_sprintf(why, len, "%s: master %d", opname, i); return 1; }
	if (!gvm != !ref_gvm || (gvm && (size_t)gvm != (size_t)ref_gvm + 1) || bot_enable != ref_bot_enable) { Com_sprintf(why, len, "%s: the game or bot_enable", opname); return 1; }
	return 0;
}

/* sv_maxclients is only for the next map: before every operation each side finds
 * another wrong number in it, so whatever goes by it does different things */
static int decoy(int i, int n) { unsigned h = (i + 1) * 2654435761u; int d[7] = { n, n - 1, 0, -1, n + 1, 64, 1 << 20 }; return d[((h >> 16) % 7 + (side ? 1 + (h >> 8) % 6 : 0)) % 7]; }
int game_run(unsigned s, int nops, int verb, char *why, int whylen) {
	static client_t *slots[2]; int i, failed = 0; unsigned long long keep; int n;
	verbose = verb; wrong[0] = 0; created = 0; seed(s); n = 1 + rn(8); captain = -1; no_enable = 0; vm_game = 2;
	for (side = 0; side < 2; side++) {
		cvar_t **m = side ? sv_master : ref_sv_master;
		seed(s); memset(S_, 0, sizeof(*S_)); memset(SS_, 0, sizeof(*SS_)); if (!slots[side]) slots[side] = malloc(sizeof(client_t) * 9); memset(slots[side], 0, sizeof(client_t) * 9); /* (one more than there can be: nobody may touch it) */
		SS_->clients = slots[side]; SS_->numClients = n; if (side) sv_maxclients = &maxclients[1]; else ref_sv_maxclients = &maxclients[0];
		for (i = 0; i < MAX_MASTER_SERVERS; i++) { m[i] = &masters[side][i]; m[i]->string = ""; m[i]->modified = qfalse; }
		for (i = 0; i < VMS_; i++) vmem[side][i] = i & 3 ? 0 : rnd();
		*GVM = NULL; fail_at = 0; calls = 0; world();
	}
	bot_enable = ref_bot_enable = 0; seed(s ^ 0x5555);
	for (i = 0; i < nops && !failed; i++) {
		unsigned os = rnd(); int inject = rn(10) == 0 ? 1 + rn(rn(2) ? 12 : 3) : 0, cr = created, cap = captain; int tm[64]; memcpy(tm, teams, sizeof(tm)); keep = rs;
		for (side = 0; side < 2; side++) {
			calls = 0; fail_at = inject; created = cr; captain = cap; memcpy(teams, tm, sizeof(tm)); hash[side] = 1; errtext[side][0] = 0; seed(os); maxclients[side].integer = decoy(i, n);
			if (setjmp(jb) == 0) op(); else if (opname[0] == 'i' || opname[0] == 'r') { I(*GVM != NULL); *GVM = NULL; } /* (the server ends) */
			if (verbose > 1 && !side) fprintf(stderr, "op %d: %s%s%s\n", i, opname, errtext[0][0] ? ", error: " : "", errtext[0]);
		}
		side = 0; HIT(OPS); failed = compare(why, whylen); rs = keep;
	}
	return failed ? i : 0; /* (the loop has counted on) */
}

// (src/server/botroutes.zig: no route file but the map's own)
int FS_ReadFile( const char *qpath, void **buffer ) {
	return -1;
}
