/* The engine around the server's snapshots, connections and world
 * (src/server/server_test.zig): a collision map, game memory, network and
 * allocator that answer at random but the same for both sides, and note
 * every call.  Side 0 is the C (ref_*), side 1 the Zig. */
#include "../code/server/server.h"
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>

#define FRAG 1300
#define MAXC 4
#define LEAFS 300
#define CLUSTERS 256

server_t sv, ref_sv;
serverStatic_t svs, ref_svs;

static int side, verbose, nops_done;
int server_stats[32];
static const char *stat_names[32] = { "operations", "errors", "injected errors", "snapshots and gamestates sent", "fragments",
	"messages queued", "messages from the queue", "overflowed messages", "out-of-date deltas", "out-of-date entities", "forced full frames", "demo frames",
	"portals", "userinfos", "linked", "outside the map", "areas cut short", "entity traces", "point contents", "deltas",
	"over 16 clusters", "three areas", "clients moved", "packets decoded", "rates corrected", "stale sectors" };
const char *server_stat_name(int i) { return stat_names[i]; }
#define HIT(i) do { if (!side) server_stats[i]++; } while (0)

/* ---- random numbers: the same for both sides -------------------------- */
static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }
static void seed(unsigned s) { int i; rs = s * 0x9E3779B97F4A7C15ull + 0x1234567; for (i = 0; i < 4; i++) rnd(); }

/* ---- the trace -------------------------------------------------------- */
static unsigned long long hash[2];
static jmp_buf jb;
static int calls, fail_at, errored;
static char errtext[2][256];
static void th(const void *p, int n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
static void note(const char *what) {
	th(what, strlen(what) + 1);
	if (verbose > 2) fprintf(stderr, "  %d %016llx %s%s", side, hash[side], what, strchr(what, '\n') ? "" : "\n");
}
static void boom(const char *s) { Q_strncpyz(errtext[side], s, sizeof(errtext[0])); errored = 1; longjmp(jb, 1); }
static void tf(const char *fmt, ...) {
	char b[4096]; va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	note(b);
	if (++calls == fail_at) { HIT(2); boom("injected"); }
}

static void seen(const char *f) {
	if (strstr(f, "msg overflowed")) HIT(7);
	if (strstr(f, "out of date packet")) HIT(8);
	if (strstr(f, "out of date entities")) HIT(9);
	if (strstr(f, "Forced a full")) HIT(10);
	if (strstr(f, "MAXCOUNT")) HIT(16);
	if (strstr(f, "popping a queued")) HIT(6);
	if (strstr(f, "stacked")) HIT(5);
	if (strstr(f, "touching 3")) HIT(21);
	if (strstr(f, "not found in world")) HIT(25);
}
void QDECL Com_Printf(const char *fmt, ...) { char b[4096]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); seen(fmt); tf("print %s", b); }
void QDECL Com_DPrintf(const char *fmt, ...) { char b[4096]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); seen(fmt); tf("dprint %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) {
	char b[1024]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	note("ERROR"); th(&code, 4); note(b); HIT(1); boom(b);
	abort();
}

/* ---- cvars ------------------------------------------------------------ */
static cvar_t cv[16], cvsave[16];
static int nslots, nslots_save; /* svs.numClients */
cvar_t *com_timescale = &cv[0], *sv_fps = &cv[1], *sv_maxclients = &cv[2], *sv_padPackets = &cv[3], *sv_minRate = &cv[4], *sv_maxRate = &cv[5],
	*sv_lanForceRate = &cv[6], *sv_floodProtect = &cv[7], *cl_shownet = &cv[8], *sv_antiWallhack = &cv[9], *sv_antiWallhackLead = &cv[10],
	*sv_antiWallhackSounds = &cv[11], *sv_antiWallhackLog = &cv[12], *sv_pingFloor = &cv[13], *com_dedicated = &cv[14]; /* 0 but in src/server/hide_test.zig and watch_test.zig */
/* src/net/netsim.zig; not called with sv_pingFloor 0: src/server/pingfloor_test.zig tests it */
long long NetSim_Now(void) { abort(); }
void NetSim_HoldUntil(long long us) { abort(); }
void NetSim_SendAll(void) { abort(); }
void Cvar_Set(const char *n, const char *v) {
	tf("Cvar_Set %s %s", n, v); HIT(24);
	if (!Q_stricmp(n, "sv_maxRate")) sv_maxRate->integer = atoi(v);
	if (!Q_stricmp(n, "sv_minRate")) sv_minRate->integer = atoi(v);
}

/* ---- the game's memory ------------------------------------------------ */
static byte *gents[2], *gclients[2];
static client_t *clbuf[2][2];
static int curbuf;
static entityState_t *ring[2];
#define RINGMAX 2048
#define S_ (side ? &sv : &ref_sv)
#define SS_ (side ? &svs : &ref_svs)
int SV_NumForGentity(sharedEntity_t *e) { return (int)(((byte *)e - (byte *)S_->gentities) / S_->gentitySize); }
sharedEntity_t *SV_GentityNum(int n) {
	if (n < 0 || n >= MAX_GENTITIES) { fprintf(stderr, "side %d: entity %d\n", side, n); abort(); }
	return (sharedEntity_t *)((byte *)S_->gentities + S_->gentitySize * n);
}
playerState_t *SV_GameClientNum(int n) { return (playerState_t *)((byte *)S_->gameClients + S_->gameClientSize * n); }
svEntity_t *SV_SvEntityForGentity(sharedEntity_t *e) {
	if (!e || e->s.number < 0 || e->s.number >= MAX_GENTITIES) Com_Error(ERR_DROP, "SV_SvEntityForGentity: bad gEnt");
	return &S_->svEntities[e->s.number];
}
sharedEntity_t *SV_GEntityForSvEntity(svEntity_t *e) { return SV_GentityNum((int)(e - S_->svEntities)); }

/* ---- the map ---------------------------------------------------------- */
static int leaf_area[LEAFS], leaf_cluster[LEAFS];
static byte pvs[CLUSTERS + 1][CLUSTERS / 8], areas[16][16];
static vec3_t wmins, wmaxs;
static void tv(const char *n, const float *v) { tf("%s", n); if (v) th(v, 12); }
clipHandle_t CM_InlineModel(int i) { tf("CM_InlineModel %d", i); return i + 1; }
clipHandle_t CM_TempBoxModel(const vec3_t a, const vec3_t b, int cap) { tf("CM_TempBoxModel %d", cap); th(a, 12); th(b, 12); return 255 - cap; }
void CM_ModelBounds(clipHandle_t h, vec3_t a, vec3_t b) { tf("CM_ModelBounds %d", h); VectorCopy(wmins, a); VectorCopy(wmaxs, b); }
static int eyes;
/* sv_antiWallhack is off here: src/server/hide_test.zig tests it */
void CM_SightBetween( int viewer, int other ) { (void)viewer; (void)other; }
int CM_SightLineBlocked(const vec3_t a, const vec3_t b) { abort(); }
int CM_SightBoxHidden(const vec3_t a, const vec3_t b, const vec3_t c, float spacing) { abort(); }
int CM_PointLeafnum(const vec3_t p) { tv("CM_PointLeafnum", p); if (eyes++) HIT(12); return rn(LEAFS); }
int CM_LeafArea(int l) { return leaf_area[l]; }
int CM_LeafCluster(int l) { return leaf_cluster[l]; }
int CM_WriteAreaBits(byte *b, int area) { int i; tf("CM_WriteAreaBits %d", area); for (i = 0; i < 3; i++) b[i] |= 1 << rn(8); return 1 + rn(3); }
byte *CM_ClusterPVS(int c) { tf("CM_ClusterPVS %d", c); return pvs[c + 1]; }
qboolean CM_AreasConnected(int a, int b) { if (a < 0 || b < 0) return qfalse; return areas[a][b]; }
int CM_BoxLeafnums(const vec3_t a, const vec3_t b, int *list, int size, int *last) {
	int i, n = rn(14) == 0 ? 0 : rn(4) ? 1 + rn(8) : 1 + rn(size);
	tf("CM_BoxLeafnums %d", size); th(a, 12); th(b, 12);
	for (i = 0; i < n; i++) list[i] = rn(LEAFS);
	*last = rn(LEAFS);
	if (!n) HIT(15); else HIT(14);
	return n;
}
static void fill(trace_t *t) {
	int i; float *f = (float *)t;
	for (i = 0; i < (int)(sizeof(*t) / 4); i++) f[i] = (float)rn(1000);
	t->allsolid = rn(12) == 0; t->startsolid = rn(5) == 0;
	t->fraction = rn(5) == 0 ? 1 : rn(20) == 0 ? 0 : (float)rn(1000) / 1000;
	if (rn(200) == 0) t->fraction = (float)(0.0 / (sv_fps->integer * 0.0));
}
static void args(const vec3_t s, const vec3_t e, const vec3_t a, const vec3_t b) { th(s, 12); th(e, 12); if (a) th(a, 12); if (b) th(b, 12); }
void CM_BoxTrace(trace_t *r, const vec3_t s, const vec3_t e, vec3_t a, vec3_t b, clipHandle_t h, int mask, int cap) {
	tf("CM_BoxTrace %d %d %d", h, mask, cap); args(s, e, a, b); fill(r);
}
void CM_TransformedBoxTrace(trace_t *r, const vec3_t s, const vec3_t e, vec3_t a, vec3_t b, clipHandle_t h, int mask, const vec3_t o, const vec3_t ang, int cap) {
	tf("CM_TransformedBoxTrace %d %d %d", h, mask, cap); args(s, e, a, b); th(o, 12); th(ang, 12); fill(r); HIT(17);
}
int CM_PointContents(const vec3_t p, clipHandle_t h) { tv("CM_PointContents", p); th(&h, 4); return 1 << rn(31); }
int CM_TransformedPointContents(const vec3_t p, clipHandle_t h, const vec3_t o, const vec3_t a) { tv("CM_TransformedPointContents", p); th(&h, 4); th(o, 12); th(a, 12); HIT(18); return 1 << rn(31); }

/* ---- the network and memory ------------------------------------------- */
static int live[2];
void *Z_Malloc(int n) { tf("Z_Malloc %d", n); live[side]++; return calloc(1, n); }
void Z_Free(void *p) { tf("Z_Free"); live[side]--; memset(p, 0x5a, sizeof(netchan_buffer_t)); free(p); }
void Netchan_TransmitNextFragment(netchan_t *c) {
	int n = FRAG;
	if (c->unsentFragmentStart + n > c->unsentLength) n = c->unsentLength - c->unsentFragmentStart;
	tf("fragment %d %d+%d", c->outgoingSequence, c->unsentFragmentStart, n); HIT(4);
	if (n > 0) th(c->unsentBuffer + c->unsentFragmentStart, n);
	c->unsentFragmentStart += n;
	if (c->unsentFragmentStart == c->unsentLength && n != FRAG) { c->outgoingSequence = (int)((unsigned)c->outgoingSequence + 1); c->unsentFragments = qfalse; }
}
void Netchan_Transmit(netchan_t *c, int len, const byte *d) {
	if (len > MAX_MSGLEN) Com_Error(ERR_DROP, "Netchan_Transmit: length = %i", len);
	tf("Netchan_Transmit %d %d", c->outgoingSequence, len); HIT(3);
	if (len > 0) th(d, len);
	c->unsentFragmentStart = 0;
	if (len >= FRAG) { c->unsentFragments = qtrue; c->unsentLength = len; memcpy(c->unsentBuffer, d, len); Netchan_TransmitNextFragment(c); return; }
	c->outgoingSequence = (int)((unsigned)c->outgoingSequence + 1);
}
qboolean Netchan_Process(netchan_t *c, msg_t *m) {
	int s, q;
	MSG_BeginReadingOOB(m);
	s = MSG_ReadLong(m); q = MSG_ReadShort(m);
	tf("Netchan_Process %d %d", s, q);
	if (rn(5) == 0) return qfalse;
	HIT(23);
	return qtrue;
}
qboolean Sys_IsLANAddress(netadr_t a) { tf("Sys_IsLANAddress %d", a.type); return rn(2); }
void SV_WriteDownloadToClient(client_t *cl, msg_t *m) {
	int n;
	tf("SV_WriteDownloadToClient %d", (int)(cl - SS_->clients)); th(&m->cursize, 4); th(&m->overflowed, 4);
	if (!cl->downloadName[0]) return;
	for (n = rn(6) ? rn(2000) : rn(20000); n > 0; n--) MSG_WriteByte(m, rn(256));
}
void SVD_WriteDemoFile(const client_t *cl, const msg_t *m) { tf("SVD_WriteDemoFile %d", m->cursize); th(m->data, m->bit & 7 ? m->cursize : m->cursize - 1); HIT(11); }
void Cmd_TokenizeString(const char *s) { tf("Cmd_TokenizeString %s", s); }
void SV_UpdateUserinfo_f(client_t *cl) { tf("SV_UpdateUserinfo_f %d", (int)(cl - SS_->clients)); HIT(13); if (rn(3)) cl->userinfobuffer[0] = 0; }

/* ---- what the two sides are asked ------------------------------------- */
#define DECL(ret, name, par) extern ret ref_##name par
DECL(void, SV_Netchan_TransmitNextFragment, (client_t *)); DECL(void, SV_Netchan_Transmit, (client_t *, msg_t *)); DECL(qboolean, SV_Netchan_Process, (client_t *, msg_t *));
DECL(void, SV_UpdateServerCommandsToClient, (client_t *, msg_t *)); DECL(void, SV_SendMessageToClient, (msg_t *, client_t *)); DECL(void, SV_SendClientSnapshot, (client_t *));
DECL(void, SV_SendClientMessages, (void)); DECL(void, SV_CheckClientUserinfoTimer, (void)); DECL(clipHandle_t, SV_ClipHandleForEntity, (const sharedEntity_t *));
DECL(void, SV_SectorList_f, (void)); DECL(void, SV_ClearWorld, (void)); DECL(void, SV_UnlinkEntity, (sharedEntity_t *)); DECL(void, SV_LinkEntity, (sharedEntity_t *));
DECL(int, SV_AreaEntities, (const vec3_t, const vec3_t, int *, int)); DECL(int, SV_PointContents, (const vec3_t, int));
DECL(void, SV_ClipToEntity, (trace_t *, const vec3_t, const vec3_t, const vec3_t, const vec3_t, int, int, int));
DECL(void, SV_Trace, (trace_t *, const vec3_t, vec3_t, vec3_t, const vec3_t, int, int, int));
#define CALL(name) (side ? name : ref_##name)
extern int server_zig_sector(const void *p);
typedef struct { int axis; float dist; void *children[2]; void *entities; } refsector_t;
extern refsector_t ref_sv_worldSectors[64];
static int sector_of(const void *p) { if (!p) return -1; return side ? server_zig_sector(p) : (int)((const refsector_t *)p - ref_sv_worldSectors); }

static float coord(void) {
	static const unsigned odd[] = { 0x7fc00000, 0x7f800000, 0xff800000, 0x7f7fffff, 0xff7fffff, 0x4f000000, 0xcf000000 };
	float f;
	if (rn(150) == 0) { memcpy(&f, &odd[rn(7)], 4); return f; }
	if (rn(3) == 0) return (float)((rn(17) - 8) * 256);
	return (float)(rn(40000) - 20000) / 8;
}
static void size(vec3_t a, vec3_t b) {
	int i, big = rn(8) ? 60 : 3000;
	for (i = 0; i < 3; i++) { a[i] = -(float)rn(big); b[i] = (float)rn(big); if (rn(40) == 0) a[i] = coord(); if (rn(40) == 0) b[i] = coord(); }
}
static int rword(void) {
	float f; int v;
	switch (rn(5)) {
	case 0: return 0;
	case 1: return rn(64);
	case 2: f = (float)(rn(20000) - 10000) / 4; memcpy(&v, &f, 4); return v;
	case 3: return rn(4000) - 2000;
	default: return (int)rnd();
	}
}
static void scatter(void *p, int bytes, int from, int k) { int *w = p; while (k-- > 0) w[from + rn(bytes / 4 - from)] = rword(); }

static void change_entity(int n) {
	static const int flags[] = { SVF_NOCLIENT, SVF_CLIENTMASK, SVF_BROADCAST, SVF_PORTAL, SVF_SINGLECLIENT, SVF_NOTSINGLECLIENT, SVF_CAPSULE, SVF_BOT };
	sharedEntity_t *e = SV_GentityNum(n);
	int i;
	if (rn(3) == 0) scatter(&e->s, sizeof(e->s), 1, rn(6));
	if (rn(300) == 0) e->s.number = rn(3) ? rn(MAX_GENTITIES) : -1; else e->s.number = n;
	e->s.generic1 = rn(3) ? 0 : rn(3000);
	e->r.svFlags = 0;
	if (rn(3) == 0) for (i = rn(3); i >= 0; i--) e->r.svFlags |= flags[rn(8)];
	e->r.singleClient = rn(2) ? rn(6) : (int)rnd();
	e->r.bmodel = rn(6) == 0;
	e->r.contents = rn(5) ? 1 << rn(31) : (rn(2) ? CONTENTS_SOLID : CONTENTS_BODY);
	if (rn(3) == 0) e->r.contents |= CONTENTS_BODY;
	e->r.ownerNum = rn(3) ? ENTITYNUM_NONE : rn(4) ? rn(16) : -1;
	size(e->r.mins, e->r.maxs);
	for (i = 0; i < 3; i++) { e->r.currentOrigin[i] = coord(); e->r.currentAngles[i] = rn(3) ? 0 : (float)rn(360); e->s.origin[i] = coord(); e->s.origin2[i] = coord(); }
}

static client_t *client(void) { return &SS_->clients[rn(nslots)]; }
static void text(char *out, int len) { int i; for (i = 0; i < len; i++) { int c = rn(20) ? 'a' + rn(26) : 1 + rn(255); out[i] = (char)c; } out[len] = 0; }

static void change_client(int i) {
	client_t *c = &SS_->clients[i];
	playerState_t *ps = SV_GameClientNum(i);
	int k, n;
	c->state = rn(3) ? CS_ACTIVE : rn(5);
	c->gentity = rn(12) ? SV_GentityNum(i) : NULL;
	scatter(ps, sizeof(*ps), 0, rn(8));
	ps->clientNum = rn(8) ? i : rn(60) ? (rn(2) ? 30 + rn(4) : rn(64)) : rn(2) ? -1 : MAX_GENTITIES;
	for (k = 0; k < 3; k++) ps->origin[k] = coord();
	ps->viewheight = rn(60);
	c->deltaMessage = rn(6) ? (int)((unsigned)c->netchan.outgoingSequence - rn(rn(4) ? 8 : 34)) : rn(3) == 0 ? -1 : rn(2) ? (int)rnd() : 0x7fffffff;
	if (c->netchan.outgoingSequence < 60) c->deltaMessage = rn(3);
	/* its entities have only just rolled off, or not quite */
	if (rn(6) == 0) c->frames[c->deltaMessage & PACKET_MASK].first_entity = SS_->nextSnapshotEntities - SS_->numSnapshotEntities + rn(2);
	for (n = rn(3) ? rn(4) : rn(130); n > 0; n--) {
		c->reliableSequence = (int)((unsigned)c->reliableSequence + 1);
		text(c->reliableCommands[c->reliableSequence & (MAX_RELIABLE_COMMANDS - 1)], rn(5) ? rn(40) : rn(1024));
	}
	c->reliableAcknowledge = rn(8) ? (int)((unsigned)c->reliableSequence - rn(rn(4) ? 5 : 129)) : rn(3) == 0 ? (int)((unsigned)c->reliableSequence + rn(5)) : rn(2) ? 0x7fffffff : (int)rnd();
	c->lastClientCommand = rnd();
	text(c->lastClientCommandString, rn(60));
	c->challenge = rnd();
	c->rate = rn(6) ? 1000 + rn(90000) : rn(3) ? rn(10) - 3 : (int)rnd();
	c->snapshotMsec = rn(8) ? 1 + rn(100) : (int)rnd();
	c->oldServerTime = rn(5) ? 0 : (int)rnd();
	c->rateDelayed = rn(2);
	c->nextSnapshotTime = rn(3) ? SS_->time : SS_->time + rn(200) - 100;
	c->nextReliableUserTime = SS_->time + (rn(2) ? 0 : rn(200) - 100);
	if (rn(4) == 0) text(c->userinfobuffer, rn(MAX_INFO_STRING));
	c->downloadName[0] = 0;
	if (rn(8) == 0) strcpy(c->downloadName, "q3ut4/some.pk3");
	c->netchan.remoteAddress.type = rn(5) ? NA_IP : NA_LOOPBACK;
	c->demo_recording = rn(4) == 0;
	c->demo_waiting = rn(3) == 0;
	c->demo_deltas = rn(4);
	c->demo_backoff = rn(2) ? 1 << rn(12) : 1;
	strcpy(c->name, va("player%d", i));
}

static void change_cvars(void) {
	static const float ts[] = { 1, 1, 1, 1, 0.5f, 2, 0, 0.00001f, -1, 1e30f };
	com_timescale->value = ts[rn(10)];
	if (rn(60) == 0) com_timescale->value = (float)(0.0 / (rn(1) * 1.0));
	sv_fps->integer = rn(8) ? 20 + rn(100) : rn(3) - 1;
	sv_padPackets->integer = rn(8) ? 0 : rn(3) ? rn(300) : 40000;
	sv_minRate->integer = rn(3) ? 0 : rn(4000);
	sv_maxRate->integer = rn(3) ? 0 : rn(40000) - 100;
	sv_lanForceRate->integer = rn(3) == 0;
	sv_floodProtect->integer = rn(4) != 0;
}

#define SV_OFTEN(i, often, nops) (often || (i) % 16 == 15 || (i) == (nops) - 1)
static char result[2][4096];
static int result_len;
static const char *opname;

static void op(void) {
	static byte buf[MAX_MSGLEN];
	server_t *S = S_;
	serverStatic_t *SS = SS_;
	float mem[64];
	msg_t m;
	client_t *c;
	int i, n, k = rn(100);
#define OUT(p, len) do { memcpy(result[side] + result_len, p, len); result_len += (len); } while (0)

	result_len = 0;
	eyes = k < 62 ? 0 : -1000; /* counts portals in a single snapshot */
	memset(result[side], 0, sizeof(result[0]));
	if (rn(3)) SS->time += rn(60);
	S->time += rn(60);
	if (k < 20) {
		opname = "link";
		n = rn(S->num_entities);
		if (rn(2)) change_entity(n);
		CALL(SV_LinkEntity)(SV_GentityNum(n));
		if (S->svEntities[n].numClusters == MAX_ENT_CLUSTERS) HIT(20);
	} else if (k < 23) {
		opname = "unlink";
		CALL(SV_UnlinkEntity)(SV_GentityNum(rn(S->num_entities)));
	} else if (k < 31) {
		int list[MAX_GENTITIES + 1];
		opname = "area";
		memset(list, 0x77, sizeof(list));
		for (i = 0; i < 3; i++) { mem[i] = coord(); mem[3 + i] = mem[i] + rn(rn(2) ? 300 : 6000); }
		n = rn(3) ? MAX_GENTITIES : rn(8) - 2;
		n = CALL(SV_AreaEntities)(mem, mem + 3, list, n);
		OUT(&n, 4); th(list, sizeof(list));
	} else if (k < 45) {
		/* the results may lie over the arguments */
		int at = rn(3) ? 24 : rn(24), pass = rn(3) == 0 ? ENTITYNUM_NONE : rn(4) ? rn(16) : rn(4) - 2;
		opname = "trace";
		memset(mem, 0, sizeof(mem));
		for (i = 0; i < 3; i++) { mem[i] = coord(); mem[3 + i] = rn(3) ? mem[i] + rn(400) - 200 : coord(); }
		size(mem + 6, mem + 9);
		n = rn(3) ? -1 : 1 << rn(31);
		if (rn(4) == 0) CALL(SV_ClipToEntity)((trace_t *)(mem + at), mem, mem + 6, mem + 9, mem + 3, rn(S->num_entities), n, rn(2));
		else CALL(SV_Trace)((trace_t *)(mem + at), mem, rn(4) ? mem + 6 : NULL, rn(4) ? mem + 9 : NULL, mem + 3, pass, n, rn(2));
		OUT(mem, sizeof(mem));
	} else if (k < 49) {
		opname = "contents";
		for (i = 0; i < 3; i++) mem[i] = rn(2) ? coord() : SV_GentityNum(rn(S->num_entities))->r.currentOrigin[i];
		n = CALL(SV_PointContents)(mem, rn(2) ? rn(16) : ENTITYNUM_NONE);
		OUT(&n, 4);
	} else if (k < 62) {
		opname = "snapshot";
		c = client();
		if (c->deltaMessage > 0 && c->state == CS_ACTIVE) HIT(19);
		CALL(SV_SendClientSnapshot)(c);
	} else if (k < 75) {
		opname = "messages";
		CALL(SV_SendClientMessages)();
	} else if (k < 80) {
		opname = "send";
		MSG_Init(&m, buf, sizeof(buf));
		for (n = rn(2) ? rn(100) : rn(9000); n > 0; n--) MSG_WriteByte(&m, rnd() & 255);
		c = client();
		if (rn(3)) CALL(SV_SendMessageToClient)(&m, c); else CALL(SV_Netchan_Transmit)(c, &m);
	} else if (k < 84) {
		opname = "fragment";
		c = client();
		if (rn(40) == 0 && !c->netchan_start_queue) c->netchan_end_queue = NULL;
		CALL(SV_Netchan_TransmitNextFragment)(c);
	} else if (k < 88) {
		opname = "process";
		MSG_Init(&m, buf, sizeof(buf));
		n = rn(400);
		for (i = 0; i < n; i++) buf[i] = (byte)rnd();
		for (i = n; i < n + 64; i++) buf[i] = 0;
		m.cursize = n;
		i = CALL(SV_Netchan_Process)(client(), &m);
		OUT(&i, 4); th(buf, n + 64); OUT(&m.readcount, 4); OUT(&m.bit, 4); OUT(&m.oob, 4);
	} else if (k < 90) {
		opname = "userinfo";
		CALL(SV_CheckClientUserinfoTimer)();
	} else if (k < 92) {
		opname = "commands";
		MSG_Init(&m, buf, sizeof(buf));
		CALL(SV_UpdateServerCommandsToClient)(client(), &m);
		OUT(&m.cursize, 4); OUT(&m.overflowed, 4); th(buf, m.cursize);
	} else if (k < 97) {
		opname = "client";
		change_client(rn(nslots));
		if (rn(4) == 0) change_cvars();
		if (rn(20) == 0) S->state = rn(3);
	} else if (k < 98) {
		opname = "sectors";
		CALL(SV_SectorList_f)();
		n = CALL(SV_ClipHandleForEntity)(SV_GentityNum(rn(S->num_entities)));
		OUT(&n, 4);
		if (rn(4) == 0) CALL(SV_ClearWorld)();
	} else {
		/* what SV_ChangeMaxClients does */
		client_t *to = clbuf[side][SS->clients == clbuf[side][0]];
		opname = "move clients";
		HIT(22);
		memcpy(to, SS->clients, MAXC * sizeof(client_t));
		memset(SS->clients, 0x5a, MAXC * sizeof(client_t));
		SS->clients = to;
	}
}

static int compare(char *why, int len) {
	static client_t a, b;
	int i, j, live0 = 0;
	if (hash[0] != hash[1]) { Com_sprintf(why, len, "%s: the calls differ", opname); return 1; }
	if (strcmp(errtext[0], errtext[1])) { Com_sprintf(why, len, "%s: error '%s' / '%s'", opname, errtext[0], errtext[1]); return 1; }
	if (memcmp(result[0], result[1], sizeof(result[0]))) { Com_sprintf(why, len, "%s: the results differ", opname); return 1; }
	if (live[0] != live[1]) { Com_sprintf(why, len, "%s: %d / %d blocks", opname, live[0], live[1]); return 1; }
#define SAME(x) if (memcmp(&ref_##x, &x, sizeof(x))) { Com_sprintf(why, len, "%s: " #x, opname); return 1; }
	SAME(sv.snapshotCounter) SAME(svs.nextSnapshotEntities) SAME(sv.state) SAME(sv.time) SAME(svs.time)
	if (memcmp(gents[0], gents[1], MAX_GENTITIES * sv.gentitySize)) { Com_sprintf(why, len, "%s: the game's entities", opname); return 1; }
	if (memcmp(gclients[0], gclients[1], MAXC * sv.gameClientSize)) { Com_sprintf(why, len, "%s: the game's clients", opname); return 1; }
	if (memcmp(ring[0], ring[1], RINGMAX * sizeof(entityState_t))) { Com_sprintf(why, len, "%s: snapshot entities", opname); return 1; }
	for (i = 0; i < MAX_GENTITIES; i++) {
		svEntity_t x = ref_sv.svEntities[i], y = sv.svEntities[i];
		side = 0; j = sector_of(x.worldSector); side = 1;
		if (j != sector_of(y.worldSector)) { Com_sprintf(why, len, "%s: entity %d's sector", opname, i); return 1; }
		if ((x.nextEntityInWorldSector ? x.nextEntityInWorldSector - ref_sv.svEntities : -1) != (y.nextEntityInWorldSector ? y.nextEntityInWorldSector - sv.svEntities : -1)) { Com_sprintf(why, len, "%s: entity %d's neighbour", opname, i); return 1; }
		x.worldSector = y.worldSector = NULL; x.nextEntityInWorldSector = y.nextEntityInWorldSector = NULL;
		if (memcmp(&x, &y, sizeof(x))) { Com_sprintf(why, len, "%s: svEntity %d", opname, i); return 1; }
	}
	for (i = 0; i < MAXC; i++) {
		client_t *p[2] = { &ref_svs.clients[i], &svs.clients[i] }, *t[2] = { &a, &b };
		for (j = 0; j < 2; j++) {
			netchan_buffer_t *q, *last = NULL;
			unsigned long long h = 1;
			memcpy(t[j], p[j], sizeof(a));
			side = j; hash[j] = 1;
			for (q = p[j]->netchan_start_queue; q; last = q, q = q->next) { th(&q->msg.cursize, 4); th(q->msg.data, q->msg.cursize); if (q->msg.data != q->msgBuffer) { Com_sprintf(why, len, "%s: a queued message's data", opname); return 1; } h++; if (!j) live0++; }
			t[j]->netchan_start_queue = (void *)(size_t)(hash[j] + h);
			t[j]->netchan_end_queue = (void *)(size_t)(!p[j]->netchan_end_queue ? 0 : p[j]->netchan_end_queue == &p[j]->netchan_start_queue ? 1 : last && p[j]->netchan_end_queue == &last->next ? 2 : 3);
			t[j]->gentity = (void *)(size_t)(p[j]->gentity ? 1 + SV_NumForGentity(p[j]->gentity) : 0);
		}
		if (memcmp(&a, &b, sizeof(a))) {
			size_t o; for (o = 0; ((char *)&a)[o] == ((char *)&b)[o]; o++) {}
			Com_sprintf(why, len, "%s: client %d, byte %d (frames %d, queue %d, netchan %d)", opname, i, (int)o, (int)offsetof(client_t, frames), (int)offsetof(client_t, netchan_start_queue), (int)offsetof(client_t, netchan)); return 1; }
	}
	return 0;
}

static void setup(void) {
	server_t *S = S_; serverStatic_t *SS = SS_;
	int i, stride = sizeof(sharedEntity_t) + 4 * rn(100), pstride = sizeof(playerState_t) + 4 * rn(200), start;
	memset(S, 0, sizeof(*S)); memset(SS, 0, sizeof(*SS));
	gents[side] = calloc(MAX_GENTITIES, stride); gclients[side] = calloc(MAXC, pstride);
	S->gentities = (void *)gents[side]; S->gentitySize = stride;
	S->gameClients = (void *)gclients[side]; S->gameClientSize = pstride;
	S->num_entities = rn(5) ? 20 + rn(100) : MAX_GENTITIES;
	S->state = rn(4) ? SS_GAME : SS_LOADING;
	S->time = rn(100000); SS->time = rn(1000000);
	S->snapshotCounter = 1;
	clbuf[side][0] = calloc(MAXC + 60, sizeof(client_t)); clbuf[side][1] = calloc(MAXC + 60, sizeof(client_t));
	ring[side] = calloc(RINGMAX, sizeof(entityState_t));
	SS->clients = clbuf[side][0]; SS->snapshotEntities = ring[side];
	SS->numSnapshotEntities = rn(2) ? RINGMAX : 100 + rn(400);
	SS->nextSnapshotEntities = rn(15) ? rn(5000) : 0x7FFFFFFE - rn(1500);
	for (i = 0; i < CLUSTERS + 1; i++) { int j, d = 1 + rn(6); for (j = 0; j < CLUSTERS / 8; j++) pvs[i][j] = rn(d) ? 0 : (byte)rnd(); }
	for (i = 0; i < LEAFS; i++) { leaf_cluster[i] = rn(10) ? rn(CLUSTERS) : -1; leaf_area[i] = rn(10) ? rn(4) : -1; }
	for (i = 0; i < 256; i++) areas[i / 16][i % 16] = rn(4) != 0;
	for (i = 0; i < 3; i++) { wmins[i] = -(float)(1 + rn(4000)); wmaxs[i] = (float)(1 + rn(4000)); }
	if (rn(4) == 0) for (i = 0; i < 3; i++) { wmins[i] = -2048; wmaxs[i] = 2048; }
	change_cvars();
	SS_->numClients = nslots = 1 + rn(MAXC);
	CALL(SV_ClearWorld)();
	for (i = 0; i < MAX_GENTITIES; i++) {
		S->svEntities[i].baseline.number = i;
		if (rn(3) == 0) scatter(&S->svEntities[i].baseline, sizeof(entityState_t), 1, 4);
		change_entity(i); SV_GentityNum(i)->s.number = i;
		if (rn(3) == 0) S->svEntities[i].baseline = SV_GentityNum(i)->s; /* nothing new */
		if (i < S->num_entities && rn(4)) CALL(SV_LinkEntity)(SV_GentityNum(i));
	}
	start = rn(5) == 0 ? 1 + rn(4) : rn(10) ? 1 + rn(5000) : 0x7fffffff - rn(300);
	for (i = 0; i < MAXC; i++) {
		client_t *c = &SS->clients[i];
		c->netchan.outgoingSequence = start + (rn(2) ? 0 : 0);
		c->reliableSequence = rn(8) ? rn(1000) : 0x7fffffff - rn(50);
		c->netchan_end_queue = &c->netchan_start_queue;
		change_client(i);
	}
}

static void teardown(void) {
	int i;
	for (side = 0; side < 2; side++) {
		for (i = 0; i < MAXC; i++) { netchan_buffer_t *q = SS_->clients[i].netchan_start_queue, *n; for (; q; q = n) { n = q->next; free(q); } }
		free(gents[side]); free(gclients[side]); free(clbuf[side][0]); free(clbuf[side][1]); free(ring[side]);
		live[side] = 0;
	}
}

/* sv_maxclients is only for the next map: before every operation each side finds
 * another wrong number in it, so whatever goes by it does different things */
static int decoy(int i, int n) { unsigned h = (i + 1) * 2654435761u; int d[7] = { n, n - 1, 0, -1, n + 1, 64, 1 << 20 }; return d[((h >> 16) % 7 + (side ? 1 + (h >> 8) % 6 : 0)) % 7]; }
int server_run(unsigned s, int nops, int verb, int often, char *why, int whylen) {
	int i, bad = 0;
	unsigned long long keep;
	verbose = verb;
	fail_at = 0;
	for (side = 0; side < 2; side++) { hash[side] = 1; errtext[side][0] = 0; seed(s); setup(); }
	opname = "setup"; result_len = 0; memset(result, 0, sizeof(result));
	if (compare(why, whylen)) { teardown(); return 1; }
	seed(s ^ 0x5555);
	for (i = 0; i < nops && !bad; i++) {
		unsigned os = rnd();
		int inject = rn(25) == 0 ? 1 + rn(30) : 0, fatal = 0;
		keep = rs;
		memcpy(cvsave, cv, sizeof(cv)); nslots_save = nslots;
		for (side = 0; side < 2; side++) {
			memcpy(cv, cvsave, sizeof(cv)); SS_->numClients = nslots = nslots_save; sv_maxclients->integer = decoy(i, nslots);
			calls = 0; fail_at = inject; hash[side] = 1; errtext[side][0] = 0;
			seed(os);
			if (setjmp(jb) == 0) op(); else fatal = 1;
			sv_maxclients->integer = 0;
		}
		server_stats[0]++;
		fail_at = 0;
		if (verbose > 1) fprintf(stderr, "op %d: %s%s\n", i, opname, fatal ? va(" (error: %s)", errtext[0]) : "");
		if (SV_OFTEN(i, often, nops)) bad = compare(why, whylen);
		else if (hash[0] != hash[1] || strcmp(errtext[0], errtext[1]) || memcmp(result[0], result[1], sizeof(result[0]))) bad = compare(why, whylen);
		/* a server this old has been restarted */
		if (0x7FFFFFFE <= svs.nextSnapshotEntities) svs.nextSnapshotEntities = ref_svs.nextSnapshotEntities = 1000000;
		rs = keep;
	}
	teardown();
	return bad ? i : 0;
}

size_t server_layout(int i) {
	switch (i) {
	case 0: return sizeof(server_t); case 1: return sizeof(serverStatic_t); case 2: return sizeof(client_t);
	case 3: return offsetof(server_t, svEntities); case 4: return offsetof(server_t, time); case 5: return offsetof(client_t, frames);
	case 6: return offsetof(client_t, netchan); case 7: return offsetof(client_t, demo_recording); case 8: return offsetof(client_t, ghost);
	case 9: return sizeof(sharedEntity_t); case 10: return sizeof(netchan_buffer_t); case 11: return sizeof(trace_t);
	}
	return 0;
}
