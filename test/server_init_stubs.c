/* The engine around the server's start and end (src/server/init_test.zig): the
 * cvars, memory, files, the game and the rest of the server, which answer at
 * random but the same for both sides, and note every call.  Side 0 is the C
 * (ref_*), side 1 the Zig.  Memory is counted: what is freed twice or never, or
 * is the other side's, is an error.  The pure list is decoded again and has to
 * be what the files are. */
#include "../code/server/server.h"
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>

server_t sv, ref_sv;
serverStatic_t svs, ref_svs;
vm_t *gvm, *ref_gvm;
int cvar_modifiedFlags, com_frameTime;
qboolean com_errorEntered;
#ifdef DEDICATED
const int com_dedicatedBuild = 1;
#else
const int com_dedicatedBuild = 0;
#endif

#define REF(f) ref_##f
#define CALL(f) (side ? f : REF(f))
#define S_ (side ? &sv : &ref_sv)
#define SS_ (side ? &svs : &ref_svs)
void ref_SV_UpdateConfigstrings(client_t *); void ref_SV_SetConfigstring(int, const char *); void ref_SV_GetConfigstring(int, char *, int);
void ref_SV_SetUserinfo(int, const char *); void ref_SV_GetUserinfo(int, char *, int); void ref_SV_CreateBaseline(void); void SV_CreateBaseline(void);
void ref_SV_ChangeMaxClients(void); int ref_SV_MakeCompressedPureList(void); void ref_SV_SpawnServer(char *, qboolean);
void ref_SV_Init(void); void ref_SV_Shutdown(char *);

static int side, verbose;
#define STATS(X) X(OPS, "operations") X(INJECT, "injected errors") X(SPAWN, "maps started") X(SPAWNBAD, "maps not started") X(FIRST, "first maps") X(KILLBOTS, "bots killed") \
 X(BOT, "bots brought along") X(BROUGHT, "clients brought along") X(DENIED, "clients denied") X(CHANGED, "slots changed") X(SAME, "slots changed to the same") \
 X(BOUNDED, "slots kept for a client") X(CLAMPED, "more slots than there can be") X(NOSLOTS, "no slots") X(FORCED, "slots set by the menu") X(HELD, "a client who left still held something") \
 X(QUEUEMOVED, "a queue moved") X(EMPTYMOVED, "an empty queue moved") X(SHUTDOWN, "servers ended") X(SHUTHELD, "servers ended with downloads or messages") \
 X(NOTRUNNING, "no server to end") X(KILL2, "client stays after the end") X(FINAL, "last message") X(LOOPBACK, "last message not to our client") \
 X(CSSAME, "configstring not changed") X(CSSET, "configstring set") X(CSLONG, "configstring in parts") X(CSTHREE, "configstring in more than two") X(CSEDGE, "configstring of just a part's length") \
 X(CSNULL, "null configstring") X(CSBAD, "bad configstring index") X(PRIMED, "configstring for later") X(NOINFO, "client not told serverinfo") X(UPDATED, "configstrings for a client that enters") \
 X(GETNONE, "configstring before there are any") X(USERBAD, "bad client index") X(SIZEBAD, "bad buffer size") X(GHOST, "ghosts kept up") \
 X(PURE, "pure list") X(PUREBIG, "pure list past 4 configstrings") X(PUREFULL, "pure list too big") X(PURESUMS, "too many checksums") X(PURENAMES, "too many names") X(PUREBYTE, "name with a byte past 127") \
 X(PURECHAR, "character that can't be sent") X(PUREPIECE, "piece of a name with its own code") X(PURESHORTER, "shorter list after a longer") X(PUREEXACT, "pure list that fills its last configstring") X(NOTPURE, "not pure") X(CGAME, "cgame touched") X(NOCGAME, "no cgame") \
 X(WARN, "lists that don't match") X(DEMOS, "demos stopped") X(BASELINE, "baselines") X(UNLINKED, "entities not linked") X(INIT, "cvars made") X(VOTE, "failed vote time cleared") X(KILLSERVER, "killserver dropped") X(GAMECS, "configstrings from the game")
#define X(id, text) ST_##id,
enum { STATS(X) NSTATS };
#undef X
#define X(id, text) text,
static const char *stat_names[] = { STATS(X) 0 };
#undef X
int init_stats[NSTATS];
const char *init_stat_name(int i) { return i < NSTATS ? stat_names[i] : 0; }
#define HIT(id) do { if (!side) init_stats[ST_##id]++; } while (0)

static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }
static void seed(unsigned s) { int i; rs = s * 0x9E3779B97F4A7C15ull + 0x1234567; for (i = 0; i < 4; i++) rnd(); }

/* ---- the trace -------------------------------------------------------- */
static unsigned long long hash[2];
static jmp_buf jb;
static int calls, fail_at;
static char errtext[2][256], wrong[256];
static void th(const void *p, int n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
static void note(const char *what) { th(what, strlen(what) + 1); if (verbose > 2) fprintf(stderr, "  %d %016llx %.300s%s", side, hash[side], what, strchr(what, '\n') ? "" : "\n"); }
static void boom(const char *s) { Q_strncpyz(errtext[side], s, sizeof(errtext[0])); longjmp(jb, 1); }
static void tf(const char *fmt, ...) { static char b[40000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); note(b); }
/* a call that may end in an error */
static void can_fail(void) { if (++calls == fail_at) { HIT(INJECT); boom("injected"); } }
#define TF(...) do { tf(__VA_ARGS__); can_fail(); } while (0)
#define FMT(b) char b[40000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap)
static int pure_count; /* of configstrings, as printed */
static void bad(const char *what) { if (!wrong[0]) Com_sprintf(wrong, sizeof(wrong), "side %d: %s", side, what); }
void QDECL Com_Printf(const char *fmt, ...) {
	FMT(b); tf("print %s", b);
	if (strstr(fmt, "to store pure filelist")) sscanf(b, "Using %d", &pure_count);
	if (strstr(fmt, "inconsistency")) HIT(WARN);
	if (strstr(fmt, "invalid character")) HIT(PURECHAR);
	if (strstr(fmt, "doesn't fit")) HIT(PUREFULL);
	if (strstr(fmt, "size of checksums")) HIT(PURESUMS);
	if (strstr(fmt, "target buffer overflow")) HIT(PURENAMES);
}
void QDECL Com_DPrintf(const char *fmt, ...) { FMT(b); tf("dprint %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) { FMT(b); tf("ERROR %d %s", code, b); boom(b); abort(); }

/* ---- memory ------------------------------------------------------------- */
#define MAXM 8192
static struct { void *p; int size; } mem[2][MAXM]; static int nmem[2];
static void *hunk_temp[2]; static void *hunk[2];
static void *take(int size, int clear) {
	void *p = malloc(size + 1);
	if (nmem[side] == MAXM) { bad("too much memory"); boom("memory"); }
	memset(p, clear ? 0 : 0xcd, size + 1); mem[side][nmem[side]].p = p; mem[side][nmem[side]++].size = size; return p;
}
static int held(const void *p) { int i; for (i = nmem[side] - 1; i >= 0; i--) if (mem[side][i].p == p) return i; return -1; }
void *Z_Malloc(int size) { tf("Z_Malloc %d", size); if (size <= 0) { bad("no size"); boom("size"); } return take(size, 1); }
char *CopyString(const char *s) { char *p = take(strlen(s) + 1, 0); strcpy(p, s); return p; }
void Z_Free(void *p) {
	int i = held(p);
	if (i < 0) { bad("freed what isn't held"); boom("free"); }
	memset(p, 0xaa, mem[side][i].size); free(p); mem[side][i] = mem[side][--nmem[side]];
}
void *Hunk_AllocateTempMemory(int size) { TF("Hunk_AllocateTempMemory %d", size); if (hunk_temp[side]) bad("temporary memory twice"); hunk_temp[side] = malloc(size); memset(hunk_temp[side], 0xcd, size); return hunk_temp[side]; }
void Hunk_FreeTempMemory(void *p) { tf("Hunk_FreeTempMemory"); if (p != hunk_temp[side]) bad("not the temporary memory"); free(hunk_temp[side]); hunk_temp[side] = NULL; }
#undef Hunk_Alloc
void *Hunk_Alloc(int size, ha_pref pref) { TF("Hunk_Alloc %d %d", size, pref); return hunk[side]; }
void *Hunk_AllocDebug(int size, ha_pref pref, char *label, char *f, int line) { return Hunk_Alloc(size, pref); }
void Hunk_Clear(void) { TF("Hunk_Clear"); free(hunk_temp[side]); hunk_temp[side] = NULL; }
void Hunk_SetMark(void) { TF("Hunk_SetMark"); }

/* ---- cvars, which hold their values as the engine's do -------------------- */
#define NCV 100
typedef struct { cvar_t v; char name[40], text[2048], latched[64]; } stubcvar_t;
static stubcvar_t cvs[2][NCV];
static cvar_t shownet = { .string = "0" };
cvar_t *com_sv_running, *com_dedicated, *cl_shownet = &shownet;
#define PTRS(X) X(sv_fps) X(sv_netstats) X(sv_timeout) X(sv_zombietime) X(sv_rconPassword) X(sv_rconRecoveryPassword) X(sv_rconAllowedSpamIP) X(sv_privatePassword) X(sv_allowDownload) \
 X(sv_maxclients) X(sv_privateClients) X(sv_hostname) X(sv_reconnectlimit) X(sv_showloss) X(sv_padPackets) X(sv_killserver) X(sv_mapname) X(sv_mapChecksum) X(sv_serverid) X(sv_minRate) X(sv_maxRate) \
 X(sv_minPing) X(sv_maxPing) X(sv_gametype) X(sv_pure) X(sv_floodProtect) X(sv_lanForceRate) X(sv_strictAuth) X(sv_clientsPerIp) X(sv_demoNotice) X(sv_tellPrefix) X(sv_sayPrefix) X(sv_demoFolder) \
 X(sv_authServerIP) X(sv_auth_engine) X(sv_disableRadio) X(sv_callvoteWaitTime) X(sv_ghostRadius) X(sv_hideChatCmd) X(sv_autoDemo) X(sv_noStamina) X(sv_noKnife) X(sv_dropSuffix) X(sv_dropSignature) X(sv_checkClientGuid) X(sv_antiWallhack) X(sv_antiWallhackLead) X(sv_antiWallhackSounds) X(sv_antiWallhackLog) X(sv_maxRewind) X(sv_pingFloor)
#define X(n) cvar_t *n;
PTRS(X)
#undef X
/* src/net/netsim.zig; not called with sv_pingFloor 0: src/server/pingfloor_test.zig tests it */
long long NetSim_Now(void) { abort(); }
void NetSim_HoldUntil(long long us) { abort(); }
void NetSim_SendAll(void) { abort(); }
cvar_t *sv_master[MAX_MASTER_SERVERS];
#define X(n) &n,
static cvar_t **const ptrs[] = { PTRS(X) &sv_master[0], &sv_master[1], &sv_master[2], &sv_master[3], &sv_master[4] };
#undef X
#define NPTR ((int)(sizeof(ptrs) / sizeof(ptrs[0])))
static cvar_t *kept[2][sizeof(ptrs) / sizeof(ptrs[0])];
static stubcvar_t *find(const char *name, int make) {
	int i; stubcvar_t *c;
	for (i = 0; i < NCV && cvs[side][i].name[0]; i++) if (!Q_stricmp(cvs[side][i].name, name)) return &cvs[side][i];
	if (!make) return NULL;
	if (i == NCV) abort();
	c = &cvs[side][i]; memset(c, 0, sizeof(*c)); Q_strncpyz(c->name, name, sizeof(c->name)); c->v.name = c->name; c->v.string = c->text; return c;
}
static void value(stubcvar_t *c, const char *s) { Q_strncpyz(c->text, s, sizeof(c->text)); c->v.value = atof(s); c->v.integer = atoi(s); c->v.modified = qtrue; c->v.modificationCount++; }
cvar_t *Cvar_Get(const char *name, const char *s, int flags) {
	stubcvar_t *c = find(name, 0);
	tf("Cvar_Get %s '%s' %d", name, s, flags);
	if (!c) { c = find(name, 1); value(c, s); }
	else if (c->latched[0]) { value(c, c->latched); c->latched[0] = 0; }
	c->v.flags |= flags; cvar_modifiedFlags |= flags;
	return &c->v;
}
void Cvar_Set(const char *name, const char *s) { stubcvar_t *c = find(name, 1); tf("Cvar_Set %s '%s'", name, s); c->latched[0] = 0; cvar_modifiedFlags |= c->v.flags; if (strcmp(c->text, s)) value(c, s); if (!strcmp(name, "sv_killserver")) HIT(KILLSERVER); if (!strcmp(name, "g_failedvotetime")) HIT(VOTE); }
float Cvar_VariableValue(const char *name) { stubcvar_t *c = find(name, 0); tf("Cvar_VariableValue %s", name); return c ? c->v.value : 0; }
static int spaces_a, spaces_b;
char *Cvar_InfoString_Big(int bit) {
	static char b[9000]; int i; tf("Cvar_InfoString_Big %d", bit);
	strcpy(b, "\\sv_serverid\\1\\sv_paks\\"); for (i = 0; i < spaces_a; i++) strcat(b, "1 "); if (!spaces_a) strcat(b, "*");
	strcat(b, "\\sv_pakNames\\"); for (i = 0; i < spaces_b; i++) strcat(b, "a "); if (!spaces_b) strcat(b, "*");
	return b;
}
char *Cvar_InfoString(int bit) { static char b[2000]; tf("Cvar_InfoString %d", bit); Com_sprintf(b, sizeof(b), "\\sv_hostname\\%d\\sv_maxclients\\%d", spaces_a, sv_maxclients->integer); return b; }
static void pointers(int keep) { int i; for (i = 0; i < NPTR; i++) if (keep) kept[side][i] = *ptrs[i]; else *ptrs[i] = kept[side][i]; com_sv_running = &find("sv_running", 1)->v; com_dedicated = &find("dedicated", 1)->v; }

/* ---- the files ------------------------------------------------------------- */
static int npaks, sums[8000]; static char names[BIG_INFO_STRING * 4];
int FS_LoadedPakChecksumsBlob(unsigned char *dst, int len) { int n; TF("FS_LoadedPakChecksumsBlob %d", len); for (n = 0; n < npaks; n++) { if (len <= n * 4 + 4) return 0; memcpy(dst + n * 4, &sums[n], 4); } return n * 4; }
const char *FS_LoadedPakNames(void) { TF("FS_LoadedPakNames"); return names; }
const char *FS_ReferencedPakChecksums(void) { TF("FS_ReferencedPakChecksums"); return "12 -7 "; }
const char *FS_ReferencedPakNames(void) { TF("FS_ReferencedPakNames"); return "q3ut4/a q3ut4/b"; }
void FS_ClearPakReferences(int flags) { TF("FS_ClearPakReferences %d", flags); }
void FS_Restart(int feed) { TF("FS_Restart %d", feed); }
static int cgame;
int FS_FOpenFileRead(const char *name, fileHandle_t *f, qboolean unique) { TF("FS_FOpenFileRead %s %d", name, unique); if ((*f = cgame)) HIT(CGAME); else HIT(NOCGAME); return cgame ? 10 : -1; }
void FS_FCloseFile(fileHandle_t f) { TF("FS_FCloseFile %d", f); }

/* ---- the rest ---------------------------------------------------------- */
static int ms[2];
int Com_Milliseconds(void) { tf("Com_Milliseconds"); return ms[side] += 7; }
void CL_MapLoading(void) { TF("CL_MapLoading"); }
void CL_ShutdownAll(void) { TF("CL_ShutdownAll"); }
void CL_StartHunkUsers(void) { TF("CL_StartHunkUsers"); }
void CL_Disconnect(qboolean show) { TF("CL_Disconnect %d", show); }
void CM_ClearMap(void) { TF("CM_ClearMap"); }
void CM_LoadMap(const char *name, qboolean cl, int *sum) { *sum = 1234 + strlen(name); TF("CM_LoadMap %s %d", name, cl); }
void Cbuf_ExecuteText(int when, const char *text) { int i; TF("Cbuf_ExecuteText %d %s", when, text); if (strstr(text, "stopserverdemo")) HIT(DEMOS); for (i = 0; SS_->clients && i < SS_->numClients; i++) SS_->clients[i].demo_recording = qfalse; }
void SV_AddOperatorCommands(void) { TF("SV_AddOperatorCommands"); }
void SV_RemoveOperatorCommands(void) { TF("SV_RemoveOperatorCommands"); }
void SV_MasterShutdown(void) { TF("SV_MasterShutdown"); }
void SV_Heartbeat_f(void) { TF("SV_Heartbeat_f %d %d", S_->state, S_->lastVoteTime); }
void SV_ClearWorld(void) { TF("SV_ClearWorld %d %d %d %d", S_->state, S_->serverId, S_->restartedServerId, S_->checksumFeedServerId); }
void SV_BotFrame(int time) { TF("SV_BotFrame %d", time); }
void SV_BotInitCvars(void) { TF("SV_BotInitCvars"); }
void SV_BotInitBotLib(void) { TF("SV_BotInitBotLib"); }
static int slot(client_t *c) { return (int)(c - SS_->clients); }
qboolean SV_IsClientGhost(client_t *c) { TF("SV_IsClientGhost %d", slot(c)); HIT(GHOST); return rn(2); }
void SV_LoadPositionFromFile(client_t *c, char *map) { TF("SV_LoadPositionFromFile %d %s %g", slot(c), map, c->savedPosition[0] + c->savedPosition[1] + c->savedPosition[2]); if (rn(2)) c->savedPosition[1] = 5; }
void SV_SavePositionToFile(client_t *c, char *map) { TF("SV_SavePositionToFile %d %s", slot(c), map); }
void SV_SendClientSnapshot(client_t *c) { TF("SV_SendClientSnapshot %d %d", slot(c), c->nextSnapshotTime); }
void QDECL SV_SendServerCommand(client_t *c, const char *fmt, ...) {
	FMT(b); TF("command to %d: %s", slot(c), b);
	if (strlen(b) >= MAX_STRING_CHARS) bad("a command that is too long");
	if (!strncmp(b, "bcs0", 4)) HIT(CSLONG);
	if (!strncmp(b, "bcs1", 4)) HIT(CSTHREE);
}
void SV_BroadcastMessageToClient(client_t *c, const char *fmt, ...) { FMT(b); TF("message to %d: %s", slot(c), b); HIT(FINAL); }
/* as client.zig's */
void SV_ClearClient(client_t *c) {
	int i; tf("SV_ClearClient %d", slot(c));
	if (c->download) tf("closes %d", c->download);
	for (i = 0; i < MAX_DOWNLOAD_WINDOW; i++) if (c->downloadBlocks[i]) Z_Free(c->downloadBlocks[i]);
	while (c->netchan_start_queue) { netchan_buffer_t *n = c->netchan_start_queue->next; Z_Free(c->netchan_start_queue); c->netchan_start_queue = n; }
	memset(c, 0, sizeof(*c));
}
void SV_DropClient(client_t *c, const char *reason) {
	TF("SV_DropClient %d %s", slot(c), reason);
	if (!reason[0]) HIT(KILLBOTS); else HIT(DENIED);
	CALL(SV_SetUserinfo)(slot(c), ""); c->state = CS_ZOMBIE;
}
#define MAXE 300
static sharedEntity_t ents[2][MAXE];
sharedEntity_t *SV_GentityNum(int n) { if (n < 0 || n >= MAXE) bad("entity"); return &ents[side][n]; }
static char *text(int len) { static char b[4][5000]; static int k; char *s = b[k++ & 3]; int i; for (i = 0; i < len; i++) s[i] = "abcxyz019 _\\^"[rn(13)]; s[len] = 0; return s; }
static int length(void) { static const int edge[] = { 998, 999, 1000, 1001, 1997, 1998, 1999, 2000, 2001, 2997, 2998, 0, 1, 1500, 4000 }; int n = rn(3) ? rn(60) : edge[rn(15)]; if (n == 1000 || n == 1999) HIT(CSEDGE); return n; }
static int csindex(void) { return rn(3) ? rn(MAX_CONFIGSTRINGS - PURE_COMPRESS_NUMCS) : rn(6); }
static void set_configstring(void) { int i = csindex(), n = length(); char *s = text(n); if (!strcmp(S_->configstrings[i], s)) HIT(CSSAME); else HIT(CSSET); CALL(SV_SetConfigstring)(i, s); if (strcmp(S_->configstrings[i], s)) bad("the configstring isn't set"); }
static int denies; static char denial[] = "no";
static void game(void) {
	char b[MAX_INFO_STRING]; int i;
	for (i = rn(3); i > 0; i--) { HIT(GAMECS); set_configstring(); }
	if (rn(3) == 0) { CALL(SV_GetUserinfo)(rn(SS_->numClients), b, sizeof(b)); tf("info %s", b); }
}
void SV_ShutdownGameProgs(void) { vm_t **v = side ? &gvm : &ref_gvm; tf("SV_ShutdownGameProgs %d", *v != NULL); if (*v) { can_fail(); game(); *v = NULL; } }
void SV_InitGameProgs(void) {
	int i; TF("SV_InitGameProgs %d %d", S_->state, S_->time);
	*(side ? &gvm : &ref_gvm) = (vm_t *)(size_t)(0x1000 + side);
	for (i = 0; i < SS_->numClients; i++) SS_->clients[i].gentity = NULL;
	S_->num_entities = rn(MAXE + 1); S_->gentitySize = sizeof(sharedEntity_t);
	memset(ents[side], 0, sizeof(ents[side]));
	for (i = 0; i < S_->num_entities; i++) { sharedEntity_t *e = &ents[side][i]; e->r.linked = rn(2); if (i) { if (e->r.linked) HIT(BASELINE); else HIT(UNLINKED); } e->s.number = rn(20); e->s.eType = rn(9); e->s.modelindex = rn(99); e->s.pos.trBase[rn(3)] = rn(999); if (rn(3) == 0) e->r.svFlags = SVF_NOSERVERINFO; }
	game();
}
intptr_t QDECL VM_Call(vm_t *vm, int call, ...) {
	va_list ap; int a = 0, b = 0, c = 0;
	if (vm != (side ? gvm : ref_gvm) || !vm) bad("the other's game");
	va_start(ap, call); a = va_arg(ap, int); if (call == GAME_CLIENT_CONNECT) { b = va_arg(ap, int); c = va_arg(ap, int); } va_end(ap);
	TF("VM_Call %d %d %d %d", call, a, b, c); game();
	if (call == GAME_CLIENT_CONNECT) { if (c) HIT(BOT); else HIT(BROUGHT); }
	return call == GAME_CLIENT_CONNECT && rn(100) < denies ? 77 : 0;
}
char *VM_ExplicitArgString(vm_t *vm, intptr_t p) { TF("VM_ExplicitArgString %d", (int)p); return p ? denial : NULL; }

/* ---- the pure list, decoded as a client does -------------------------------- */
static void expect_names(char *out) {
	static const char ok[] = " !#%&'()+,-.0123456789;=@[]^_`abcdefghijklmnopqrstuvwxyz{}~"; int i;
	for (i = 0; names[i] && i < BIG_INFO_STRING * 4 - 2; i++) { int ch = (unsigned char)names[i]; if (ch >= 'A' && ch <= 'Z') ch += 32; out[i] = strchr(ok, ch) ? ch : '~'; }
	out[i] = 0;
}
static void check_pure(void) {
	static const char *const pieces[] = { " ut4_", " ut_", "_beta", "jumps" }; static const char letters[] = " !#%&'()+,-.0123456789;=@[]^_`abcdefghijklmnopqrstuvwxyz{}~";
	static byte buf[PURE_COMPRESS_BUFFER * 2]; static char got[70000], want[BIG_INFO_STRING * 4]; unsigned acc = 0; int n = 0, bits = 0, i, esc = 0, at; msg_t m; char *g = got;
	for (i = 0; i < PURE_COMPRESS_NUMCS; i++) {
		const unsigned char *s = (unsigned char *)S_->configstrings[MAX_CONFIGSTRINGS - PURE_COMPRESS_NUMCS + i];
		if (i == 4 && *s) HIT(PUREBIG);
		for (; *s; s++) { int v = *s; if (v == '"' || v == '%' || v > 127) bad("a character that a command can't have"); if (esc) { v--; esc = 0; } else if (v == '@') { esc = 1; continue; } acc = acc << 7 | v; bits += 7; if (bits >= 8) { bits -= 8; buf[n++] = acc >> bits; } }
	}
	for (i = 0; i < PURE_COMPRESS_NUMCS && S_->configstrings[MAX_CONFIGSTRINGS - PURE_COMPRESS_NUMCS + i][0]; i++) {}
	if (pure_count != i) bad("pure list: the number of configstrings");
	if (esc) bad("pure list: an escape of nothing");
	at = (buf[0] | buf[1] << 8) * 4 + 2;
	if (at != npaks * 4 + 2 || memcmp(buf + 2, sums, npaks * 4)) { bad("pure list: the checksums"); return; }
	memset(&m, 0, sizeof(m)); m.data = buf; m.maxsize = sizeof(buf); m.cursize = n; Huff_Decompress(&m, at);
	for (i = at; i < m.cursize; i++) { if (buf[i] == 0) break; if (buf[i] >= 60) { strcpy(g, pieces[(buf[i] - 60) & 3]); g += strlen(g); HIT(PUREPIECE); } else *g++ = letters[buf[i] - 1]; }
	*g = 0; expect_names(want);
	if (i != m.cursize - 1) bad("pure list: no end");
	if (got[0] != ' ' || strcmp(got + 1, want)) { bad("pure list: the names"); if (verbose > 1) fprintf(stderr, "got  '%.200s'\nwant '%.200s'\n", got + 1, want); }
}
static void change_paks(void) {
	static const char *const words[] = { "ut4_", "ut_", "_beta", "jumps", "Casa", "map", "UT4_", "-", "1", "~", "`", "u", "ut4", "jump", "_bet", "{}", "@", "%" }; int i, k, n = 0, room = sizeof(names), old = strlen(names);
	npaks = rn(6) ? 1 + rn(60) : rn(4) ? rn(900) : rn(3) ? rn(5200) : 0;
	for (i = 0; i < npaks; i++) sums[i] = rn(4) ? (int)rnd() : rn(3);
	for (i = 0; i < npaks; i++) {
		if (i) names[n++] = ' ';
		for (k = npaks > 900 ? 1 : 1 + rn(7); k > 0; k--) {
			const char *w = words[rn(18)]; if (n + 20 >= room) break;
			if (rn(40) == 0) { names[n++] = 1 + rn(255); if ((names[n - 1] & 128)) HIT(PUREBYTE); } else if (npaks > 900 && rn(4)) names[n++] = 'a' + rn(26); else { strcpy(names + n, w); n += strlen(w); }
		}
		if (n + 25 >= room) break;
	}
	/* as long as it can be */
	if (rn(25) == 0) { for (i = n; i < room - 1; i++) names[i] = "aab\xe9 "[rn(5)]; n = room - 1; if (rn(2)) npaks = 10; }
	else if (rn(25) == 0) { for (n = 0; n < room - 1; n++) names[n] = "ut4_ "[n % 5]; } /* and fits, in its short codes */
	names[n] = 0; if (n < old) HIT(PURESHORTER);
}

static int pure_list(void) { int i; for (i = 0; i < PURE_COMPRESS_NUMCS; i++) CALL(SV_SetConfigstring)(MAX_CONFIGSTRINGS - 1 - i, ""); i = CALL(SV_MakeCompressedPureList)(); tf("= %d", i); return i; }
/* names added until the text just fills its last configstring */
static void exact_list(void) {
	int tries, i, n, left;
	npaks = 100 + rn(150); strcpy(names, "ut4_casa ut4_abbey");
	for (tries = 0; tries < 60; tries++) {
		if (pure_list()) return;
		for (n = 0, i = 0; i < PURE_COMPRESS_NUMCS; i++) n += strlen(S_->configstrings[MAX_CONFIGSTRINGS - PURE_COMPRESS_NUMCS + i]);
		check_pure();
		if (n % 1024 == 0) { HIT(PUREEXACT); return; }
		left = (1024 - n % 1024) / 2; if (left < 1) left = 1;
		for (n = strlen(names); left > 0; left--) names[n++] = 'a' + rn(26);
		names[n] = 0;
	}
}

/* ---- operations ------------------------------------------------------------ */
static char result[2][2048]; static const char *opname;
static void client(int i) {
	client_t *c = &SS_->clients[i]; int k; netchan_buffer_t **end; static const clientState_t st[] = { CS_ACTIVE, CS_ACTIVE, CS_ACTIVE, CS_PRIMED, CS_PRIMED, CS_CONNECTED, CS_ZOMBIE, CS_FREE };
	SV_ClearClient(c);
	c->state = st[rn(8)]; c->netchan.remoteAddress.type = rn(4) ? NA_IP : rn(2) ? NA_BOT : NA_LOOPBACK;
	c->gentity = rn(4) ? SV_GentityNum(i) : NULL; if (c->gentity) c->gentity->r.svFlags = rn(3) ? 0 : SVF_NOSERVERINFO;
	Q_strncpyz(c->name, text(rn(40)), sizeof(c->name)); Q_strncpyz(c->userinfo, text(rn(1100)), sizeof(c->userinfo));
	for (k = rn(30); k > 0; k--) c->csUpdated[csindex()] = qtrue;
	c->csUpdated[MAX_CONFIGSTRINGS] = rn(2); /* of no configstring */
	c->reliableSequence = rnd(); Q_strncpyz(c->reliableCommands[rn(MAX_RELIABLE_COMMANDS)], text(rn(90)), 100); c->savedPosition[rn(3)] = rn(90); c->captain = rn(2); c->ghost = rn(2); c->oldServerTime = rn(999); c->deltaMessage = rn(99); c->nextSnapshotTime = rn(999);
	c->netchan_end_queue = &c->netchan_start_queue;
	if (c->state != CS_FREE) {
		if (rn(3) == 0) { c->download = 1 + rn(50); for (k = rn(MAX_DOWNLOAD_WINDOW + 1); k > 0; k--) if (!c->downloadBlocks[k - 1]) c->downloadBlocks[k - 1] = take(64, 1); }
		if (rn(3) == 0) for (end = &c->netchan_start_queue, k = 1 + rn(3); k > 0; k--) { *end = take(sizeof(netchan_buffer_t), 1); end = &(*end)->next; c->netchan_end_queue = end; }
	}
}
static int holds(int below) { int i; for (i = 0; i < SS_->numClients; i++) if (SS_->clients[i].state < below && (SS_->clients[i].netchan_start_queue || SS_->clients[i].download)) return 1; return 0; }
static void cvar(const char *name, int v) { char b[20]; sprintf(b, "%d", v); value(find(name, 1), b); find(name, 1)->v.modified = rn(2); }
static void change_cvars(void) {
	static const int slots[] = { 1, 2, 3, 4, 5, 6, 7, 8, 0, -3, 64, 65, 90 }; int running = com_sv_running->integer, k;
	if (!running) cvar("dedicated", com_dedicatedBuild ? 1 + rn(2) : rn(3)); /* it takes a restart */
	 cvar("sv_pure", rn(4) != 0); cvar("g_gametype", rn(2) ? GT_JUMP : GT_CTF); cvar("sv_killserver", rn(3)); cvar("sv_callvoteWaitTime", rn(3) - 1);
	Q_strncpyz(find("mapname", 1)->text, rn(2) ? "ut4_casa" : text(rn(100)), 200);
	k = slots[rn(12) ? rn(10) : rn(13)];
	if (rn(2) || !running) { stubcvar_t *c = find("sv_maxclients", 1); sprintf(c->latched, "%d", k); c->v.modified = qtrue; }
	else if (rn(3) == 0) { find("sv_maxclients", 1)->v.modified = qtrue; }
	else if (rn(2)) { HIT(FORCED); cvar("sv_maxclients", k); find("sv_maxclients", 1)->v.modified = qtrue; find("sv_maxclients", 1)->latched[0] = 0; } /* as the menu does */
	denies = rn(3) ? 0 : rn(60); cgame = rn(3) ? 5 : 0; spaces_a = rn(2) ? 0 : rn(9); spaces_b = rn(3) ? spaces_a : rn(9); com_frameTime = rn(3) ? com_frameTime + rn(5000) : (int)rnd();
	if (rn(9) == 0) SS_->time = S_->time = 0x7fffffff - rn(300);
}
static void end_server(int after_error) {
	char msg[100]; int i, n = nmem[side]; if (com_sv_running->integer == 0) HIT(NOTRUNNING); else HIT(SHUTDOWN);
	if (com_sv_running->integer) { if (holds(99)) HIT(SHUTHELD); if (sv_killserver->integer == 2) HIT(KILL2); for (i = 0; !after_error && i < SS_->numClients; i++) if (SS_->clients[i].state >= CS_CONNECTED && SS_->clients[i].netchan.remoteAddress.type == NA_LOOPBACK) HIT(LOOPBACK); }
	com_errorEntered = after_error; Com_sprintf(msg, sizeof(msg), rn(2) ? "Server quit" : "100%% %%s%%n %s", text(5));
	i = com_sv_running->integer; CALL(SV_Shutdown)(msg); com_errorEntered = qfalse;
	if (!i ? nmem[side] != n : nmem[side] != 0) bad("memory held after the end");
	if (com_sv_running->integer) bad("still running");
}
static void op(void) {
	int running = com_sv_running->integer && S_->configstrings[0], i, k = rn(100); server_t *S = S_; serverStatic_t *SS = SS_; char b[5000];
	memset(b, 0x77, sizeof(b));
	if (!running) k = k < 50 ? 100 : k < 60 ? 101 : k < 70 ? 102 : k < 75 ? 103 : k < 85 ? 104 : 105;
	if (k < 25) { opname = "set configstring"; i = rn(20); if (i == 0) { HIT(CSBAD); CALL(SV_SetConfigstring)(rn(2) ? -1 : MAX_CONFIGSTRINGS, "x"); } else if (i == 1) { HIT(CSNULL); CALL(SV_SetConfigstring)(csindex(), NULL); } else set_configstring();
		for (i = 0; i < SS_->numClients; i++) if (SS->clients[i].state == CS_PRIMED) HIT(PRIMED); }
	else if (k < 32) { opname = "get configstring"; i = rn(12) ? csindex() : rn(2) ? -1 : MAX_CONFIGSTRINGS; if (i < 0 || i >= MAX_CONFIGSTRINGS) HIT(CSBAD); CALL(SV_GetConfigstring)(i, b, rn(12) ? 1 + rn(rn(3) ? 4000 : 3) : rn(2) ? 0 : -5); th(b, sizeof(b)); }
	else if (k < 38) { opname = "userinfo"; i = rn(8) ? rn(SS_->numClients) : rn(2) ? -1 : SS_->numClients; if (i < 0 || i >= SS_->numClients) HIT(USERBAD); if (rn(3)) { Com_sprintf(b, sizeof(b), "\\name\\%s\\a\\%s", rn(2) ? "Bob" : "a-long-name-that-is-longer-than-it-may-be", text(rn(5) ? 20 : 900)); CALL(SV_SetUserinfo)(i, rn(9) ? b : NULL); } else { int n = rn(8) ? 1 + rn(rn(3) ? 1100 : 3) : -rn(2); if (n < 1) HIT(SIZEBAD); CALL(SV_GetUserinfo)(i, b, n); th(b, sizeof(b)); } }
	else if (k < 48) { opname = "update configstrings"; i = rn(SS_->numClients); if (SS->clients[i].csUpdated[CS_SERVERINFO] && SS->clients[i].gentity && (SS->clients[i].gentity->r.svFlags & SVF_NOSERVERINFO)) HIT(NOINFO); HIT(UPDATED); CALL(SV_UpdateConfigstrings)(&SS->clients[i]); }
	else if (k < 66) { opname = "clients"; for (i = rn(5); i >= 0; i--) client(rn(SS_->numClients)); }
	else if (k < 72) { opname = "cvars"; change_cvars(); }
	else if (k < 78) { opname = "paks"; change_paks(); }
	else if (k < 84) { opname = "pure list"; if (rn(12) == 0) { exact_list(); return; } i = pure_list(); if (!i) { HIT(PURE); check_pure(); } }
	else if (k < 86) { opname = "state"; S->state = rn(4) ? SS_GAME : SS_LOADING; S->restarting = rn(3) == 0; }
	else if (k < 95 || k == 100) {
		int before = SS_->numClients, changed, old = com_sv_running->integer;
		opname = "new map"; changed = old && sv_maxclients->modified;
		if (changed && holds(CS_CONNECTED)) HIT(HELD);
		if (changed) { for (i = 0; i < before; i++) if (SS->clients[i].state >= CS_CONNECTED) { if (SS->clients[i].netchan_start_queue) HIT(QUEUEMOVED); else HIT(EMPTYMOVED); } }
		if (!old) HIT(FIRST); HIT(SPAWNBAD); i = atoi(find("sv_maxclients", 1)->latched); if (find("sv_maxclients", 1)->latched[0]) { if (i < 1) HIT(NOSLOTS); if (i > 64) HIT(CLAMPED); }
		if (!sv_pure->integer) HIT(NOTPURE);
		CALL(SV_SpawnServer)(text(1 + rn(50)), rn(2)); HIT(SPAWN); if (!side) init_stats[ST_SPAWNBAD]--;
		if (changed) { if (before == SS_->numClients) HIT(SAME); else HIT(CHANGED); if (i != SS_->numClients && i > 0 && i < 64) HIT(BOUNDED); }
		if (S->state != SS_GAME) bad("not in the game");
		if (SS->numClients != sv_maxclients->integer) bad("the number of slots");
		if (sv_pure->integer && !strcmp(find("sv_paks", 1)->text, "*")) check_pure();
		if (SS->snapshotEntities != hunk[side]) bad("snapshot entities");
		if (SS->numSnapshotEntities != SS_->numClients * 64 * (com_dedicated->integer ? PACKET_BACKUP : 4)) bad("the number of snapshot entities");
	}
	else if (k < 99 || k == 101) { opname = "end"; end_server(0); }
	else if (k == 102) { opname = "start"; for (i = 0; i < NPTR; i++) *ptrs[i] = NULL; CALL(SV_Init)(); HIT(INIT); }
	else if (k == 103) { opname = "no configstrings"; HIT(GETNONE); CALL(SV_GetConfigstring)(csindex(), b, 50); th(b, 60); }
	else if (k == 104) { opname = "paks, no server"; change_paks(); }
	else { opname = "cvars, no server"; change_cvars(); }
}

static void plain(client_t *c) {
	netchan_buffer_t *n = c->netchan_start_queue; size_t count = 0, i; static netchan_buffer_t **end; end = NULL;
	for (; n; n = n->next) { count++; end = &n->next; }
	c->gentity = (void *)(size_t)(c->gentity ? 1 + (c->gentity - ents[side]) : 0);
	c->netchan_end_queue = (void *)(size_t)(!c->netchan_end_queue ? 0 : c->netchan_end_queue == end ? 2 : 3); c->netchan_start_queue = (void *)count;
	for (i = 0; i < MAX_DOWNLOAD_WINDOW; i++) c->downloadBlocks[i] = (void *)(size_t)(c->downloadBlocks[i] != NULL);
}
static int compare(char *why, int len) {
	static client_t a, b; static server_t sa, sb; static serverStatic_t ssa, ssb; int i;
	if (wrong[0]) { Com_sprintf(why, len, "%s: %s", opname, wrong); return 1; }
	if (hash[0] != hash[1]) { Com_sprintf(why, len, "%s: the calls or results differ", opname); return 1; }
	if (strcmp(errtext[0], errtext[1])) { Com_sprintf(why, len, "%s: error '%s' / '%s'", opname, errtext[0], errtext[1]); return 1; }
	for (i = 0; i < NCV; i++) { stubcvar_t *x = &cvs[0][i], *y = &cvs[1][i]; if (strcmp(x->name, y->name) || strcmp(x->text, y->text) || strcmp(x->latched, y->latched) || x->v.modified != y->v.modified || x->v.integer != y->v.integer || x->v.flags != y->v.flags) { Com_sprintf(why, len, "%s: cvar %s", opname, x->name); return 1; } }
	for (i = 0; i < NPTR; i++) if ((kept[0][i] ? (char *)kept[0][i] - (char *)cvs[0] : -1) != (kept[1][i] ? (char *)kept[1][i] - (char *)cvs[1] : -1)) { Com_sprintf(why, len, "%s: cvar pointer %d", opname, i); return 1; }
	for (i = 0; i < MAX_CONFIGSTRINGS; i++) { const char *x = ref_sv.configstrings[i], *y = sv.configstrings[i]; if (!x != !y || (x && strcmp(x, y))) { Com_sprintf(why, len, "%s: configstring %d", opname, i); return 1; } }
	memcpy(&sa, &ref_sv, sizeof(sa)); memcpy(&sb, &sv, sizeof(sb)); memset(sa.configstrings, 0, sizeof(sa.configstrings)); memset(sb.configstrings, 0, sizeof(sb.configstrings));
	if (memcmp(&sa, &sb, sizeof(sa))) { Com_sprintf(why, len, "%s: sv", opname); return 1; }
	memcpy(&ssa, &ref_svs, sizeof(ssa)); memcpy(&ssb, &svs, sizeof(ssb));
	if (!ssa.clients != !ssb.clients || !ssa.snapshotEntities != !ssb.snapshotEntities) { Com_sprintf(why, len, "%s: svs pointers", opname); return 1; }
	ssa.clients = ssb.clients = NULL; ssa.snapshotEntities = ssb.snapshotEntities = NULL;
	if (memcmp(&ssa, &ssb, sizeof(ssa))) { Com_sprintf(why, len, "%s: svs", opname); return 1; }
	if (memcmp(ents[0], ents[1], sizeof(ents[0]))) { Com_sprintf(why, len, "%s: entities", opname); return 1; }
	for (i = 0; svs.clients && i < svs.numClients; i++) {
		int s, n = MAX_CONFIGSTRINGS + 1; memcpy(&a, &ref_svs.clients[i], sizeof(a)); memcpy(&b, &svs.clients[i], sizeof(b));
		for (s = 0; s < 2; s++) { client_t *c = s ? &svs.clients[i] : &ref_svs.clients[i]; if (c->state >= CS_CONNECTED && !c->netchan_start_queue && c->netchan_end_queue != &c->netchan_start_queue) { Com_sprintf(why, len, "%s: side %d: client %d's queue ends elsewhere", opname, s, i); return 1; } if (!c->netchan_start_queue) c = s ? &b : &a, c->netchan_end_queue = NULL; }
		side = 0; plain(&a); side = 1; plain(&b); (void)n;
		if (memcmp(&a, &b, sizeof(a))) { size_t o; for (o = 0; ((char *)&a)[o] == ((char *)&b)[o]; o++) {} Com_sprintf(why, len, "%s: client %d, byte %d", opname, i, (int)o); return 1; }
	}
	/* what is held is the clients, what they hold, and the configstrings */
	for (side = 0; side < 2; side++) {
		int want = 0, k; server_t *S = S_; serverStatic_t *SS = SS_;
		for (i = 0; i < MAX_CONFIGSTRINGS; i++) if (S->configstrings[i]) { want++; }
		if (SS->clients) { want++; for (i = 0; i < SS->numClients; i++) { netchan_buffer_t *q; for (q = SS->clients[i].netchan_start_queue; q; q = q->next) want++; for (k = 0; k < MAX_DOWNLOAD_WINDOW; k++) want += SS->clients[i].downloadBlocks[k] != NULL; } }
		if (want != nmem[side]) { Com_sprintf(why, len, "%s: side %d: %d blocks held, %d in use", opname, side, nmem[side], want); return 1; }
	}
	return 0;
}

int init_run(unsigned s, int nops, int verb, char *why, int whylen) {
	int i, failed = 0; unsigned long long keep; int flags = 0, frame = 0;
	verbose = verb; wrong[0] = 0; cvar_modifiedFlags = 0; com_frameTime = 1000; npaks = 3; strcpy(names, "a b c");
	for (side = 0; side < 2; side++) {
		seed(s); ms[side] = 5000; memset(cvs[side], 0, sizeof(cvs[side])); memset(kept[side], 0, sizeof(kept[side])); memset(S_, 0, sizeof(*S_)); memset(SS_, 0, sizeof(*SS_)); if (!hunk[side]) hunk[side] = malloc(16);
		memset(ents[side], 0, sizeof(ents[side])); *(side ? &gvm : &ref_gvm) = NULL; fail_at = 0; hash[side] = 1; errtext[side][0] = 0; pointers(0); value(find("sv_running", 1), "0"); value(find("dedicated", 1), com_dedicatedBuild ? "2" : "0"); CALL(SV_Init)(); pointers(1);
	}
	seed(s ^ 0x5555); flags = cvar_modifiedFlags; frame = com_frameTime;
	for (i = 0; i < nops && !failed; i++) {
		unsigned os = rnd(); int inject = rn(8) == 0 ? 1 + rn(rn(2) ? 60 : 15) : 0, np = npaks; static int ks[8000]; static char kn[sizeof(names)]; int others[5];
		keep = rs; memcpy(ks, sums, sizeof(sums)); memcpy(kn, names, sizeof(names)); others[0] = denies; others[1] = cgame; others[2] = spaces_a; others[3] = spaces_b;
		for (side = 0; side < 2; side++) {
			npaks = np; memcpy(sums, ks, sizeof(sums)); memcpy(names, kn, sizeof(names)); denies = others[0]; cgame = others[1]; spaces_a = others[2]; spaces_b = others[3]; cvar_modifiedFlags = flags; com_frameTime = frame;
			pointers(0); calls = 0; fail_at = inject; hash[side] = 1; errtext[side][0] = 0; seed(os); srand(os);
			if (setjmp(jb) == 0) op();
			fail_at = 0; com_errorEntered = qfalse;
			/* an error ends the server */
			if (errtext[side][0]) { char e[256]; strcpy(e, errtext[side]); if (*ptrs[9] && setjmp(jb) == 0) end_server(1); else if (strcmp(e, errtext[side])) bad("an error while it ends"); strcpy(errtext[side], e); free(hunk_temp[side]); hunk_temp[side] = NULL;
				if (!*ptrs[NPTR - 1]) { if (setjmp(jb) == 0) CALL(SV_Init)(); } }
			th(&cvar_modifiedFlags, 4); pointers(1);
		}
		flags = cvar_modifiedFlags; frame = com_frameTime; side = 0; HIT(OPS);
		if (verbose > 1) fprintf(stderr, "op %d: %s%s%s\n", i, opname, errtext[0][0] ? ", error: " : "", errtext[0]);
		failed = compare(why, whylen); rs = keep;
	}
	if (!failed) for (side = 0; side < 2; side++) { pointers(0); if (setjmp(jb) == 0) end_server(0); if (nmem[side] || wrong[0]) { Com_sprintf(why, whylen, "at the end: side %d holds %d %s", side, nmem[side], wrong); failed = 1; } }
	return failed ? i : 0; /* (the loop has counted on) */
}
