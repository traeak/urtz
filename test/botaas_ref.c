/* What the AAS layer's test (src/botlib/aas_test.zig) links in place of the
 * rest of the bot library and the engine, besides test/botroute_ref.c: the
 * engine's traces, contents, PVS, models, entity string and debug lines and
 * polygons, and the routing, reachability, sampling and movement that the
 * AAS layer calls.  Each logs its call and gives back a fixed function of
 * what it is called with (or a count that starts again with each side), so
 * that both sides see the same and are seen to call the same. */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include "../code/qcommon/q_shared.h"
#include "../code/botlib/l_memory.h"
#include "../code/botlib/aasfile.h"
#include "../code/botlib/botlib.h"
#include "../code/botlib/be_aas.h"
#include "../code/botlib/be_aas_funcs.h"
#include "../code/botlib/be_interface.h"
#include "../code/botlib/be_aas_def.h"

void u_log(const char *fmt, ...);

static unsigned u_salt;
static int u_lines, u_polygons, u_links, u_reach_frames;
static const char *u_entities = "";

void u_aas_salt(unsigned s) { u_salt = s; }
void u_aas_entities(const char *s) { u_entities = s; }
void u_aas_reach_frames(int n) { u_reach_frames = n; }
/* the counts start again for a side */
void u_aas_side(void) { u_lines = 0; u_polygons = 0; u_links = 0; }

static unsigned u_mix(unsigned h, unsigned v)
{
	h ^= v + 0x9e3779b9u + (h << 6) + (h >> 2);
	h *= 0x85ebca6bu;
	h ^= h >> 13;
	return h;
}

static unsigned u_fbits(float f) { unsigned u; memcpy(&u, &f, 4); return u; }

static unsigned u_vec(unsigned h, const float *v)
{
	if (!v) return u_mix(h, 0xdeadu);
	return u_mix(u_mix(u_mix(h, u_fbits(v[0])), u_fbits(v[1])), u_fbits(v[2]));
}

#define V3(v) (v) ? u_fbits((v)[0]) : 0, (v) ? u_fbits((v)[1]) : 0, (v) ? u_fbits((v)[2]) : 0

/* ---- botimport ---- */

static void u_trace(bsp_trace_t *t, vec3_t start, vec3_t mins, vec3_t maxs, vec3_t end, int passent, int contentmask)
{
	unsigned h = u_vec(u_vec(u_vec(u_vec(u_mix(u_salt, passent), start), mins), maxs), end);
	int i;
	u_log("trace %08x %08x %08x %08x %08x %08x %08x %08x %08x > %08x %08x %08x %d %x\n",
		V3(start), V3(mins), V3(maxs), V3(end), passent, contentmask);
	memset(t, 0, sizeof(*t));
	t->fraction = (h % 3) ? 1 : ((h >> 8) % 1000) / 1000.0f;
	for (i = 0; i < 3; i++) t->endpos[i] = start[i] + (end[i] - start[i]) * t->fraction;
	t->startsolid = (h >> 4) % 7 == 0;
	t->ent = (h >> 12) % 5;
	t->contents = h >> 20;
}

static void u_entitytrace(bsp_trace_t *t, vec3_t start, vec3_t mins, vec3_t maxs, vec3_t end, int entnum, int contentmask)
{
	unsigned h = u_vec(u_vec(u_vec(u_vec(u_mix(u_salt ^ 0x5555u, entnum), start), mins), maxs), end);
	int i;
	u_log("entity trace %d %08x %08x %08x %08x %08x %08x %08x %08x %08x > %08x %08x %08x %x\n",
		entnum, V3(start), V3(mins), V3(maxs), V3(end), contentmask);
	memset(t, 0, sizeof(*t));
	t->fraction = ((h >> 8) % 1001) / 1000.0f;
	for (i = 0; i < 3; i++) t->endpos[i] = start[i] + (end[i] - start[i]) * t->fraction;
	t->startsolid = h % 5 == 0;
	t->ent = entnum;
}

static int u_pointcontents(vec3_t point)
{
	unsigned h = u_vec(u_salt, point);
	u_log("contents %08x %08x %08x\n", V3(point));
	return h & 0x7fff;
}

static int u_inpvs(vec3_t p1, vec3_t p2)
{
	unsigned h = u_vec(u_vec(u_salt, p1), p2);
	u_log("pvs %08x %08x %08x %08x %08x %08x\n", V3(p1), V3(p2));
	return h % 2;
}

static char *u_entitydata(void) { return (char *) u_entities; }

static void u_bspmodel(int modelnum, vec3_t angles, vec3_t mins, vec3_t maxs, vec3_t origin)
{
	unsigned h = u_vec(u_mix(u_salt, modelnum), angles);
	int i;
	u_log("model %d %08x %08x %08x %s\n", modelnum, V3(angles), origin ? "origin" : "");
	for (i = 0; i < 3; i++) {
		if (mins) mins[i] = -(float) ((h >> (i * 4)) % 64);
		if (maxs) maxs[i] = (float) ((h >> (i * 4 + 12)) % 64);
		if (origin) origin[i] = (float) (h % 100);
	}
}

static int u_linecreate(void) { u_log("line create %d\n", u_lines + 1); return ++u_lines; }
static void u_linedelete(int line) { u_log("line delete %d\n", line); }
static void u_lineshow(int line, vec3_t start, vec3_t end, int color)
{
	u_log("line show %d %08x %08x %08x > %08x %08x %08x %d\n", line, V3(start), V3(end), color);
}

static int u_polygoncreate(int color, int numpoints, vec3_t *points)
{
	unsigned h = u_salt;
	int i;
	for (i = 0; i < numpoints; i++) h = u_vec(h, points[i]);
	u_log("polygon create %d %d %d %08x\n", u_polygons + 1, color, numpoints, h);
	return ++u_polygons;
}
static void u_polygondelete(int id) { u_log("polygon delete %d\n", id); }

void u_aas_start(void)
{
	botimport.Trace = u_trace;
	botimport.EntityTrace = u_entitytrace;
	botimport.PointContents = u_pointcontents;
	botimport.inPVS = u_inpvs;
	botimport.BSPEntityData = u_entitydata;
	botimport.BSPModelMinsMaxsOrigin = u_bspmodel;
	botimport.DebugLineCreate = u_linecreate;
	botimport.DebugLineDelete = u_linedelete;
	botimport.DebugLineShow = u_lineshow;
	botimport.DebugPolygonCreate = u_polygoncreate;
	botimport.DebugPolygonDelete = u_polygondelete;
}

/* ---- the rest of the bot library ---- */

#define U_CALL(name) void name(void) { u_log("call %s\n", #name); }
U_CALL(AAS_WriteRouteCache)
U_CALL(AAS_RoutingInfo)
U_CALL(AAS_FreeRoutingCaches)
U_CALL(AAS_InitSettings)
U_CALL(AAS_InitAASLinkHeap)
U_CALL(AAS_InitAASLinkedEntities)
U_CALL(AAS_InitReachability)
U_CALL(AAS_InitAlternativeRouting)
U_CALL(AAS_ShutdownAlternativeRouting)
U_CALL(AAS_FreeAASLinkHeap)
U_CALL(AAS_FreeAASLinkedEntities)
U_CALL(AAS_InitRouting)

int AAS_ContinueInitReachability(float time)
{
	u_log("call AAS_ContinueInitReachability %08x (%d to go)\n", u_fbits(time), u_reach_frames);
	if (u_reach_frames <= 0) return qfalse;
	u_reach_frames--;
	return qtrue;
}

/* links are numbers made pointers: they are only passed back */
aas_link_t *AAS_LinkEntityClientBBox(vec3_t absmins, vec3_t absmaxs, int entnum, int presencetype)
{
	u_log("link %08x %08x %08x %08x %08x %08x %d %d: %d\n", V3(absmins), V3(absmaxs), entnum, presencetype, u_links + 1);
	return (aas_link_t *) (uintptr_t) (16 * ++u_links);
}

void AAS_UnlinkFromAreas(aas_link_t *areas)
{
	u_log("unlink %d\n", (int) ((uintptr_t) areas / 16));
}

int AAS_BestReachableLinkArea(aas_link_t *areas)
{
	u_log("best link area %d\n", (int) ((uintptr_t) areas / 16));
	return (int) ((uintptr_t) areas / 16) * 3;
}

int AAS_AreaReachability(int areanum)
{
	if (areanum < 0 || areanum >= aasworld.numareas) {
		u_log("AAS_AreaReachability: areanum %d out of range\n", areanum);
		return 0;
	}
	return aasworld.areasettings[areanum].numreachableareas;
}

int AAS_AreaCluster(int areanum)
{
	if (areanum <= 0 || areanum >= aasworld.numareas) {
		u_log("AAS_AreaCluster: invalid area number %d\n", areanum);
		return 0;
	}
	return aasworld.areasettings[areanum].cluster;
}

int AAS_PointAreaNum(vec3_t point)
{
	unsigned h = u_vec(u_salt, point);
	u_log("point area %08x %08x %08x\n", V3(point));
	if (aasworld.numareas <= 1) return 0;
	return 1 + h % (aasworld.numareas - 1);
}

int AAS_HorizontalVelocityForJump(float zvel, vec3_t start, vec3_t end, float *velocity)
{
	unsigned h = u_vec(u_vec(u_mix(u_salt, u_fbits(zvel)), start), end);
	u_log("jump velocity %08x %08x %08x %08x > %08x %08x %08x\n", u_fbits(zvel), V3(start), V3(end));
	*velocity = (float) (h % 400);
	return h % 4 != 0;
}

int AAS_PredictClientMovement(struct aas_clientmove_s *move, int entnum, vec3_t origin, int presencetype,
	int onground, vec3_t velocity, vec3_t cmdmove, int cmdframes, int maxframes, float frametime,
	int stopevent, int stopareanum, int visualize)
{
	u_log("predict %d %08x %08x %08x %d %d %08x %08x %08x %08x %08x %08x %d %d %08x %x %d %d\n", entnum, V3(origin),
		presencetype, onground, V3(velocity), V3(cmdmove), cmdframes, maxframes, u_fbits(frametime), stopevent,
		stopareanum, visualize);
	memset(move, 0, sizeof(*move));
	return qfalse;
}

void AAS_JumpReachRunStart(struct aas_reachability_s *reach, vec3_t runstart)
{
	u_log("run start %d\n", reach->areanum);
	runstart[0] = reach->start[0] + 1;
	runstart[1] = reach->start[1] + 2;
	runstart[2] = reach->start[2];
}

float AAS_RocketJumpZVelocity(vec3_t origin)
{
	u_log("rocket jump %08x %08x %08x\n", V3(origin));
	return 500 + (float) (u_vec(u_salt, origin) % 100);
}
