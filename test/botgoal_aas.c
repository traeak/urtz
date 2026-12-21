/* A made-up AAS world for src/botlib/goal_test.zig: what the bot library's
 * goals (be_ai_goal.c and goal.zig, both sides of the test) ask of the AAS
 * and the move code.  The map's entities and their keys, the game's
 * entities and the time are set by the test; areas, contents, traces,
 * reachabilities and travel times are made up from the points asked of,
 * through a hash of the scenario's own.  The calls go to the log.  As the
 * real ones do: the keys' values are cut to their size, a vector, float or
 * int not there is 0, entities past the range are told of and 0. */
#include <stdio.h>
#include <string.h>
#include <math.h>
#include "../code/qcommon/q_shared.h"
#include "../code/botlib/l_utils.h"
#include "../code/botlib/l_memory.h"
#include "../code/botlib/aasfile.h"
#include "../code/botlib/botlib.h"
#include "../code/botlib/be_aas.h"
#include "../code/botlib/be_aas_funcs.h"
#include "../code/botlib/be_interface.h"
#include "../code/botlib/be_ai_goal.h"
#include "../code/botlib/be_ai_move.h"

void u_log(const char *fmt, ...);

#define MAXBSP 128
#define MAXPAIRS 12
static struct { int n; char key[MAXPAIRS][64]; char value[MAXPAIRS][200]; } bsp[MAXBSP];
static int numbsp = 1;

#define MAXENTS 64
static aas_entityinfo_t ents[MAXENTS];

static unsigned wseed;
static int wareas = 40, wloaded = 1;
static float wtime;

static unsigned fb(float f) { unsigned u; memcpy(&u, &f, 4); return u; }
static unsigned h(unsigned x)
{
	x ^= wseed;
	x *= 0x9E3779B1u;
	x ^= x >> 15;
	x *= 0x85EBCA77u;
	x ^= x >> 13;
	return x;
}

void g_world(unsigned seed, int areas, int loaded, float time)
{
	wseed = seed;
	wareas = areas < 1 ? 1 : areas;
	wloaded = loaded;
	wtime = time;
	numbsp = 1;
	memset(bsp, 0, sizeof(bsp));
	memset(ents, 0, sizeof(ents));
}
void g_time(float t) { wtime = t; }
int g_bsp_ent(void) { return numbsp < MAXBSP ? numbsp++ : 0; }
void g_bsp_pair(int e, const char *k, const char *v)
{
	if (e <= 0 || e >= numbsp || bsp[e].n == MAXPAIRS) return;
	snprintf(bsp[e].key[bsp[e].n], 64, "%s", k);
	snprintf(bsp[e].value[bsp[e].n], 200, "%s", v);
	bsp[e].n++;
}
void g_ent(int n, int valid, int type, int model, const float *origin, const float *lastvis, float ltime)
{
	if (n < 0 || n >= MAXENTS) return;
	memset(&ents[n], 0, sizeof(ents[n]));
	ents[n].valid = valid;
	ents[n].type = type;
	ents[n].modelindex = model;
	ents[n].number = n;
	VectorCopy(origin, ents[n].origin);
	VectorCopy(lastvis, ents[n].lastvisorigin);
	ents[n].ltime = ltime;
}

/* the area of a point: 0 (solid) now and then, and below -4000 */
static int area_of(const float *p)
{
	unsigned k;
	if (p[2] < -4000) return 0;
	k = h(fb(floorf(p[0] / 64)) ^ h(fb(floorf(p[1] / 64)) + 7) ^ (h(fb(floorf(p[2] / 64))) * 3));
	if (k % 11 == 0) return 0;
	return 1 + (int)(k % (unsigned)wareas);
}
static int reach(int a) { return a > 0 && a % 7 ? 1 + a % 3 : 0; }

int AAS_Loaded(void) { return wloaded; }
float AAS_Time(void) { return wtime; }

int AAS_NextBSPEntity(int ent)
{
	ent++;
	if (ent >= 1 && ent < numbsp) return ent;
	return 0;
}
int AAS_ValueForBSPEpairKey(int ent, char *key, char *value, int size)
{
	int i;
	value[0] = '\0';
	if (ent <= 0 || ent >= numbsp) {
		botimport.Print(PRT_MESSAGE, "bsp entity out of range\n");
		return qfalse;
	}
	for (i = 0; i < bsp[ent].n; i++) {
		if (strcmp(bsp[ent].key[i], key)) continue;
		if (size <= 0) return qtrue;
		strncpy(value, bsp[ent].value[i], size - 1);
		value[size - 1] = '\0';
		return qtrue;
	}
	return qfalse;
}
int AAS_VectorForBSPEpairKey(int ent, char *key, vec3_t v)
{
	char buf[MAX_EPAIRKEY];
	double v1 = 0, v2 = 0, v3 = 0;
	VectorClear(v);
	if (!AAS_ValueForBSPEpairKey(ent, key, buf, MAX_EPAIRKEY)) return qfalse;
	sscanf(buf, "%lf %lf %lf", &v1, &v2, &v3);
	v[0] = v1;
	v[1] = v2;
	v[2] = v3;
	return qtrue;
}
int AAS_FloatForBSPEpairKey(int ent, char *key, float *value)
{
	char buf[MAX_EPAIRKEY];
	*value = 0;
	if (!AAS_ValueForBSPEpairKey(ent, key, buf, MAX_EPAIRKEY)) return qfalse;
	*value = atof(buf);
	return qtrue;
}
int AAS_IntForBSPEpairKey(int ent, char *key, int *value)
{
	char buf[MAX_EPAIRKEY];
	*value = 0;
	if (!AAS_ValueForBSPEpairKey(ent, key, buf, MAX_EPAIRKEY)) return qfalse;
	*value = atoi(buf);
	return qtrue;
}

int AAS_PointAreaNum(vec3_t p)
{
	int a = area_of(p);
	u_log("aas area %08x %08x %08x: %d\n", fb(p[0]), fb(p[1]), fb(p[2]), a);
	return a;
}
int AAS_PointContents(vec3_t p)
{
	int a = area_of(p);
	int contents = a == 0 ? CONTENTS_SOLID : a % 5 == 0 ? CONTENTS_WATER : 0;
	u_log("aas contents %08x %08x %08x: %d\n", fb(p[0]), fb(p[1]), fb(p[2]), contents);
	return contents;
}
bsp_trace_t AAS_Trace(vec3_t start, vec3_t mins, vec3_t maxs, vec3_t end, int passent, int contentmask)
{
	bsp_trace_t t;
	memset(&t, 0, sizeof(t));
	{
		static const float fractions[] = { 0.25f, 0.5f, 0.999f, 1.0f, 1.0f, 1.0f };
		t.fraction = fractions[h(fb(end[0]) ^ fb(end[1]) * 5 ^ fb(end[2]) * 3) % 6];
	}
	VectorCopy(end, t.endpos);
	t.ent = ENTITYNUM_NONE;
	u_log("aas trace %08x %08x %08x %s %08x %08x %08x %d %d: %08x\n", fb(start[0]), fb(start[1]), fb(start[2]),
		mins && maxs ? "box" : "point", fb(end[0]), fb(end[1]), fb(end[2]), passent, contentmask, fb(t.fraction));
	return t;
}
int AAS_BestReachableFromJumpPadArea(vec3_t origin, vec3_t mins, vec3_t maxs)
{
	int a = area_of(origin);
	int r = a % 4 == 0 ? a : 0;
	u_log("aas jumppad area %08x %08x %08x: %d\n", fb(origin[0]), fb(origin[1]), fb(origin[2]), r);
	return r;
}
int AAS_DropToFloor(vec3_t origin, vec3_t mins, vec3_t maxs)
{
	int a = area_of(origin);
	u_log("aas drop %08x %08x %08x\n", fb(origin[0]), fb(origin[1]), fb(origin[2]));
	if (!a) return qfalse;
	origin[2] -= (float)(h(a) % 24);
	return qtrue;
}
int AAS_BestReachableArea(vec3_t origin, vec3_t mins, vec3_t maxs, vec3_t goalorigin)
{
	int a = area_of(origin);
	VectorCopy(origin, goalorigin);
	goalorigin[2] += 1;
	u_log("aas best area %08x %08x %08x: %d\n", fb(origin[0]), fb(origin[1]), fb(origin[2]), reach(a) ? a : 0);
	return reach(a) ? a : 0;
}
int AAS_AreaReachability(int areanum) { return reach(areanum); }
int AAS_AreaJumpPad(int areanum) { return areanum > 0 && areanum % 6 == 0; }
int AAS_AreaTravelTimeToGoalArea(int areanum, vec3_t origin, int goalareanum, int travelflags)
{
	unsigned k;
	int t = 0;
	if (areanum > 0 && goalareanum > 0) {
		k = h((unsigned)areanum * 977u + (unsigned)goalareanum * 131u + (unsigned)travelflags);
		/* (in hundreds now and then, to meet a maximum time) */
		t = k % 9 == 0 ? 0 : (k >> 5) % 2 ? 100 * (1 + (int)(k % 30)) : 1 + (int)(k % 3000);
	}
	u_log("aas travel %d %08x %08x %08x %d %d: %d\n", areanum, fb(origin[0]), fb(origin[1]), fb(origin[2]), goalareanum, travelflags, t);
	return t;
}
void AAS_PresenceTypeBoundingBox(int presencetype, vec3_t mins, vec3_t maxs)
{
	VectorSet(mins, -15, -15, -24);
	VectorSet(maxs, 15, 15, presencetype == PRESENCE_CROUCH ? 16 : 32);
}
int BotReachabilityArea(vec3_t origin, int client)
{
	int a = area_of(origin);
	if (h((unsigned)a + (unsigned)client * 31u) % 8 == 0) a = 0;
	u_log("bot area %08x %08x %08x %d: %d\n", fb(origin[0]), fb(origin[1]), fb(origin[2]), client, a);
	return a;
}

int AAS_NextEntity(int entnum)
{
	if (!wloaded) return 0;
	if (entnum < 0) entnum = -1;
	while (++entnum < MAXENTS) {
		if (ents[entnum].valid) return entnum;
	}
	return 0;
}
static int out_of_range(int entnum) { return entnum < 0 || entnum >= MAXENTS; }
void AAS_EntityInfo(int entnum, aas_entityinfo_t *info)
{
	if (out_of_range(entnum)) {
		botimport.Print(PRT_FATAL, "AAS_EntityInfo: entnum %d out of range\n", entnum);
		memset(info, 0, sizeof(*info));
		return;
	}
	*info = ents[entnum];
}
int AAS_EntityModelindex(int entnum)
{
	if (out_of_range(entnum)) {
		botimport.Print(PRT_FATAL, "AAS_EntityModelindex: entnum %d out of range\n", entnum);
		return 0;
	}
	return ents[entnum].modelindex;
}
int AAS_EntityType(int entnum)
{
	if (out_of_range(entnum)) {
		botimport.Print(PRT_FATAL, "AAS_EntityType: entnum %d out of range\n", entnum);
		return 0;
	}
	return ents[entnum].type;
}
