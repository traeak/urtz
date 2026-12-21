/* A made-up AAS world for src/botlib/travel_test.zig: what the bots' movement
 * (be_ai_move.c and travel.zig, both sides of the test) asks of the AAS, and
 * the elementary actions it takes.  The test sets the reachabilities, the
 * entities, models and map entities, what is under the bot, ahead of it and
 * around it, and the time; areas, floors, traces, travel times and predicted
 * moves are made up from the points asked of, through a hash of the
 * scenario's own.  All calls go to the log, floats as their bits. */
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

static int lastreach;
#include "../code/botlib/be_ea.h"

void u_log(const char *fmt, ...);

#define MAXBSP 64
static struct { int n; char key[4][32]; char value[4][64]; } bsp[MAXBSP];
static int numbsp = 1;
#define MAXENTS 64
static aas_entityinfo_t ents[MAXENTS];
#define MAXREACH 64
static aas_reachability_t reaches[MAXREACH];
static int reachfrom[MAXREACH], numreach = 1;
static struct { vec3_t mins, maxs; } models[8];

static unsigned wseed;
static int wareas = 8;
static float wtime;
/* about the bot: where it is and the area it is in there (0: made up) */
static vec3_t w_at;
static int w_area, w_onground, w_swimming, w_ladder, w_under, w_ahead, w_flat;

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
static unsigned hp(const float *p, unsigned salt)
{
	return h(fb(p[0]) ^ h(fb(p[1]) + salt) ^ h(fb(p[2]) * 3 + salt));
}
#define P3(p) fb((p)[0]), fb((p)[1]), fb((p)[2])

void t_world(unsigned seed, int areas, float time)
{
	lastreach = 0;
	wseed = seed;
	wareas = areas;
	wtime = time;
	numbsp = 1;
	numreach = 1;
	memset(bsp, 0, sizeof(bsp));
	memset(ents, 0, sizeof(ents));
	memset(reaches, 0, sizeof(reaches));
	memset(models, 0, sizeof(models));
}
void t_time(float t) { wtime = t; }
void t_about(const float *at, int area, int onground, int swimming, int ladder, int under, int ahead, int flat)
{
	VectorCopy(at, w_at);
	w_area = area;
	w_onground = onground;
	w_swimming = swimming;
	w_ladder = ladder;
	w_under = under;
	w_ahead = ahead;
	w_flat = flat;
}
void t_reach(int from, const aas_reachability_t *r)
{
	if (numreach == MAXREACH) return;
	reachfrom[numreach] = from;
	reaches[numreach++] = *r;
}
void t_model(int n, const float *mins, const float *maxs)
{
	VectorCopy(mins, models[n].mins);
	VectorCopy(maxs, models[n].maxs);
}
void t_ent(int n, int valid, int type, int model, int weapon, const float *origin)
{
	memset(&ents[n], 0, sizeof(ents[n]));
	ents[n].valid = valid;
	ents[n].type = type;
	ents[n].modelindex = model;
	ents[n].weapon = weapon;
	ents[n].number = n;
	VectorCopy(origin, ents[n].origin);
}
void t_bsp(const char *classname, const char *model)
{
	int e;
	if (numbsp == MAXBSP) return;
	e = numbsp++;
	if (classname) {
		strcpy(bsp[e].key[bsp[e].n], "classname");
		snprintf(bsp[e].value[bsp[e].n++], 64, "%s", classname);
	}
	if (model) {
		strcpy(bsp[e].key[bsp[e].n], "model");
		snprintf(bsp[e].value[bsp[e].n++], 64, "%s", model);
	}
}

/* the move states: the big blocks asked for, to log what is in them */
static void *(*real_getmemory)(int size);
static unsigned char *blocks[MAX_CLIENTS + 1];
static int sizes[MAX_CLIENTS + 1], numblocks;
static void *t_getmemory(int size)
{
	void *p = real_getmemory(size);
	if (p && size > 600 && numblocks <= MAX_CLIENTS) {
		blocks[numblocks] = p;
		sizes[numblocks++] = size;
	}
	return p;
}
void t_watch(void)
{
	if (botimport.GetMemory != t_getmemory) {
		real_getmemory = botimport.GetMemory;
		botimport.GetMemory = t_getmemory;
	}
	numblocks = 0;
}
int t_watched(void) { return numblocks; }
void t_log_state(int i)
{
	unsigned x = 2166136261u;
	int k;
	for (k = 16; k < sizes[i]; k++) x = (x ^ blocks[i][k]) * 16777619u;
	u_log("state block %d: %08x\n", i, x);
}

int t_area_of(const float *p)
{
	unsigned k;
	if (p[2] < -4000) return 0;
	k = h(fb(floorf(p[0] / 64)) ^ h(fb(floorf(p[1] / 64)) + 7));
	if (k % 13 == 0) return 0;
	return 1 + (int)(k % (unsigned)wareas);
}
static int area_at(const float *p)
{
	if (w_area >= 0 && fabs(p[0] - w_at[0]) < 40 && fabs(p[1] - w_at[1]) < 40) return w_area;
	return t_area_of(p);
}
static int reachable(int a)
{
	int i, n = 0;
	for (i = 1; i < numreach; i++) n += reachfrom[i] == a;
	return n;
}
/* the floor under a point: level with the bot's, a step, a barrier, a gap */
static float floor_at(const float *p)
{
	static const float steps[] = { 0, 0, 0, 0, 0, -8, 12, 18, 24, 31, -26, -27, -70, -200 };
	float cell[3];
	if (w_flat) return w_at[2] - 24;
	cell[0] = floorf(p[0] / 24);
	cell[1] = floorf(p[1] / 24);
	cell[2] = 0;
	return w_at[2] - 24 + steps[hp(cell, 11) % 14];
}

float AAS_Time(void) { return wtime; }
int AAS_NextBSPEntity(int ent)
{
	ent++;
	return ent >= 1 && ent < numbsp ? ent : 0;
}
int AAS_ValueForBSPEpairKey(int ent, char *key, char *value, int size)
{
	int i;
	value[0] = '\0';
	for (i = 0; i < bsp[ent].n; i++) {
		if (strcmp(bsp[ent].key[i], key)) continue;
		strncpy(value, bsp[ent].value[i], size - 1);
		value[size - 1] = '\0';
		return qtrue;
	}
	return qfalse;
}

int AAS_PointAreaNum(vec3_t p)
{
	int a = area_at(p);
	u_log("aas area %08x %08x %08x: %d\n", P3(p), a);
	return a;
}
int AAS_PointContents(vec3_t p)
{
	static const int contents[] = { 0, 0, 0, CONTENTS_WATER, CONTENTS_WATER, CONTENTS_LAVA, CONTENTS_SLIME, CONTENTS_SOLID };
	int k = contents[hp(p, 5) % 8];
	u_log("aas contents %08x %08x %08x: %d\n", P3(p), k);
	return k;
}
int AAS_TraceAreas(vec3_t start, vec3_t end, int *areas, vec3_t *points, int maxareas)
{
	int i, n = 0;
	for (i = 0; i <= 4 && n < maxareas; i++) {
		vec3_t p;
		int a;
		p[0] = start[0] + (end[0] - start[0]) * (i * 0.25f);
		p[1] = start[1] + (end[1] - start[1]) * (i * 0.25f);
		p[2] = start[2] + (end[2] - start[2]) * (i * 0.25f);
		/* (a point in solid that has areas around it) */
		a = w_area == 0 ? (hp(p, 3) % 5 ? 0 : 1 + (int)(hp(p, 4) % (unsigned)wareas)) : area_at(p);
		if (!a || (n && areas[n - 1] == a)) continue;
		if (points) VectorCopy(p, points[n]);
		areas[n++] = a;
	}
	u_log("aas areas %08x %08x %08x %08x %08x %08x %d: %d\n", P3(start), P3(end), maxareas, n);
	return n;
}
static void lerp(const float *a, const float *b, float f, float *out)
{
	int i;
	for (i = 0; i < 3; i++) out[i] = a[i] + (b[i] - a[i]) * f;
}
bsp_trace_t AAS_Trace(vec3_t start, vec3_t mins, vec3_t maxs, vec3_t end, int passent, int contentmask)
{
	static const float fractions[] = { 0, 0.25f, 0.5f, 0.999f, 1 };
	bsp_trace_t t;
	unsigned k = hp(end, 21);
	int down = start[0] == end[0] && start[1] == end[1] && end[2] < start[2];
	memset(&t, 0, sizeof(t));
	t.ent = down ? w_under : w_ahead;
	if (!mins) t.ent = k % 3 ? ENTITYNUM_NONE : ENTITYNUM_WORLD;
	t.fraction = t.ent == ENTITYNUM_NONE ? 1 : fractions[(k >> 4) % (down ? 3 : 5)];
	t.startsolid = (k >> 8) % 24 == 0;
	t.allsolid = (k >> 8) % 24 == 1;
	lerp(start, end, t.fraction, t.endpos);
	u_log("aas trace %08x %08x %08x %08x %08x %08x %d %d", P3(start), P3(end), passent, contentmask);
	if (mins) u_log(" box %08x %08x %08x %08x %08x %08x", P3(mins), P3(maxs));
	u_log(": %d %08x\n", t.ent, fb(t.fraction));
	return t;
}
aas_trace_t AAS_TraceClientBBox(vec3_t start, vec3_t end, int presencetype, int passent)
{
	aas_trace_t t;
	unsigned k = hp(end, 31);
	memset(&t, 0, sizeof(t));
	t.fraction = 1;
	VectorCopy(end, t.endpos);
	if (start[0] == end[0] && start[1] == end[1] && end[2] <= start[2]) {
		/* down: to the floor (24 below an origin on it) */
		float z = floor_at(start) + 24;
		if (start[2] < z) t.startsolid = qtrue;
		else if (end[2] < z) {
			t.fraction = (start[2] - z) / (start[2] - end[2]);
			t.endpos[2] = z;
		}
	} else if (k % (w_flat ? 64 : 8) == 0) {
		t.fraction = 0.5f;
		lerp(start, end, 0.5f, t.endpos);
	}
	if ((k >> 9) % 40 == 0) t.startsolid = qtrue;
	u_log("aas client trace %08x %08x %08x %08x %08x %08x %d %d: %d %08x\n", P3(start), P3(end), presencetype, passent, t.startsolid, fb(t.fraction));
	return t;
}
void AAS_PresenceTypeBoundingBox(int presencetype, vec3_t mins, vec3_t maxs)
{
	VectorSet(mins, -15, -15, -24);
	VectorSet(maxs, 15, 15, presencetype == PRESENCE_CROUCH ? 16 : 32);
}
int AAS_OnGround(vec3_t origin, int presencetype, int passent)
{
	u_log("aas onground %08x %08x %08x %d %d\n", P3(origin), presencetype, passent);
	return w_onground;
}
int AAS_Swimming(vec3_t origin) { u_log("aas swimming %08x %08x %08x\n", P3(origin)); return w_swimming; }
int AAS_AgainstLadder(vec3_t origin) { u_log("aas ladder %08x %08x %08x\n", P3(origin)); return w_ladder; }
void AAS_ProjectPointOntoVector(vec3_t point, vec3_t vStart, vec3_t vEnd, vec3_t vProj)
{
	vec3_t pVec, vec;
	VectorSubtract(point, vStart, pVec);
	VectorSubtract(vEnd, vStart, vec);
	VectorNormalize(vec);
	VectorMA(vStart, DotProduct(pVec, vec), vec, vProj);
}
void AAS_JumpReachRunStart(aas_reachability_t *reach, vec3_t runstart)
{
	unsigned k = hp(reach->start, 41);
	vec3_t dir;
	VectorSubtract(reach->start, reach->end, dir);
	dir[2] = 0;
	VectorNormalize(dir);
	VectorMA(reach->start, (float)(k % 90), dir, runstart);
	u_log("aas runstart %08x %08x %08x\n", P3(runstart));
}
int AAS_HorizontalVelocityForJump(float zvel, vec3_t start, vec3_t end, float *velocity)
{
	unsigned k = hp(start, 43);
	*velocity = (float)(k % 500);
	u_log("aas jump velocity %08x %08x %08x %08x %08x %08x %08x\n", fb(zvel), P3(start), P3(end));
	return k % 3 != 0;
}
int AAS_PredictClientMovement(struct aas_clientmove_s *move, int entnum, vec3_t origin, int presencetype, int onground,
	vec3_t velocity, vec3_t cmdmove, int cmdframes, int maxframes, float frametime, int stopevent, int stopareanum, int visualize)
{
	static const int events[] = { 0, 0, SE_HITGROUND, SE_HITGROUND, SE_HITGROUND, SE_ENTERWATER, SE_ENTERSLIME, SE_ENTERLAVA, SE_HITGROUNDDAMAGE };
	static const float far[] = { 0, 0.4f, 0.5f, 0.6f, 1, 1, 1, 2 };
	unsigned k = hp(origin, fb(cmdmove[0]) ^ fb(cmdmove[1]) ^ (unsigned)maxframes);
	float f = far[(k >> 5) % 8] * 0.1f;
	memset(move, 0, sizeof(*move));
	move->stopevent = events[k % 9] & stopevent;
	move->frames = move->stopevent ? 1 + (int)((k >> 9) % (unsigned)maxframes) : maxframes;
	if ((k >> 14) % 6 == 0) move->frames = maxframes - 1;
	move->endpos[0] = origin[0] + cmdmove[0] * f;
	move->endpos[1] = origin[1] + cmdmove[1] * f;
	move->endpos[2] = origin[2];
	VectorCopy(cmdmove, move->velocity);
	move->velocity[0] += (float)(k % 7);
	u_log("aas predict %d %08x %08x %08x %d %d %08x %08x %08x %08x %08x %08x %d %d %08x %d %d %d: %d %d\n", entnum, P3(origin), presencetype, onground,
		P3(velocity), P3(cmdmove), cmdframes, maxframes, fb(frametime), stopevent, stopareanum, visualize, move->stopevent, move->frames);
	return qtrue;
}

int AAS_AreaReachability(int a) { return reachable(a); }
int AAS_AreaJumpPad(int a) { return a > 0 && h(a + 900) % 3 == 0; }
int AAS_AreaDoNotEnter(int a) { return a > 0 && h(a + 500) % 7 == 0; }
int AAS_AreaPresenceType(int a) { return h(a + 700) % 3 ? PRESENCE_NORMAL | PRESENCE_CROUCH : PRESENCE_CROUCH; }
int AAS_AreaContentsTravelFlags(int a) { return h(a + 300) % 6 == 0 ? TFL_WATER | TFL_DONOTENTER : h(a + 300) % 6 == 1 ? 0 : TFL_AIR; }
int AAS_TravelFlagForType(int t)
{
	if (t & TRAVELFLAG_NOTTEAM1) return TFL_NOTTEAM1;
	t &= TRAVELTYPE_MASK;
	return t < 0 || t > 19 ? TFL_INVALID : t == TRAVEL_JUMPPAD ? TFL_JUMPPAD : t == TRAVEL_WALK ? TFL_WALK : 1 << 30;
}
int AAS_AreaTravelTimeToGoalArea(int areanum, vec3_t origin, int goalareanum, int travelflags)
{
	unsigned k = h((unsigned)areanum * 977u + (unsigned)goalareanum * 131u);
	int t = areanum <= 0 || goalareanum <= 0 || k % 9 == 0 ? 0 : 1 + (int)(k % 40);
	u_log("aas travel %d %08x %08x %08x %d %d: %d\n", areanum, P3(origin), goalareanum, travelflags, t);
	return t;
}
/* the last one asked for: mostly the one the bot is on */
int t_lastreach(void) { return lastreach; }

void AAS_ReachabilityFromNum(int num, struct aas_reachability_s *reach)
{
	lastreach = num;
	if (num < 0 || num >= numreach) memset(reach, 0, sizeof(*reach));
	else *reach = reaches[num];
}
int AAS_NextAreaReachability(int areanum, int reachnum)
{
	while (++reachnum < numreach) if (reachfrom[reachnum] == areanum) return reachnum;
	return 0;
}
int AAS_NextModelReachability(int num, int modelnum)
{
	while (++num < numreach) {
		int t = reaches[num].traveltype & TRAVELTYPE_MASK;
		if ((t == TRAVEL_ELEVATOR || t == TRAVEL_FUNCBOB) && (reaches[num].facenum & 0xFFFF) == modelnum) return num;
	}
	return 0;
}

int AAS_NextEntity(int n)
{
	while (++n < MAXENTS) if (ents[n].valid) return n;
	return 0;
}
void AAS_EntityInfo(int n, aas_entityinfo_t *info) { *info = ents[n]; }
int AAS_EntityType(int n) { return ents[n].type; }
int AAS_EntityModelindex(int n) { return n < 0 || n >= MAXENTS ? 0 : ents[n].modelindex; }
int AAS_EntityModelNum(int n) { return AAS_EntityModelindex(n); }
int AAS_OriginOfMoverWithModelNum(int modelnum, vec3_t origin)
{
	int i;
	for (i = 0; i < MAXENTS; i++) {
		if (!ents[i].valid || ents[i].type != 4 || ents[i].modelindex != modelnum) continue;
		VectorCopy(ents[i].origin, origin);
		return qtrue;
	}
	return qfalse;
}
void AAS_BSPModelMinsMaxsOrigin(int modelnum, vec3_t angles, vec3_t mins, vec3_t maxs, vec3_t origin)
{
	int m = modelnum < 0 || modelnum > 7 ? 0 : modelnum;
	u_log("aas model %d %08x %08x %08x\n", modelnum, P3(angles));
	VectorCopy(models[m].mins, mins);
	VectorCopy(models[m].maxs, maxs);
	if (origin) VectorSet(origin, 3, 5, 7);
}

/* the elementary actions */
void EA_Command(int client, char *command) { u_log("ea command %d %s\n", client, command); }
void EA_Crouch(int client) { u_log("ea crouch %d\n", client); }
void EA_Walk(int client) { u_log("ea walk %d\n", client); }
void EA_MoveUp(int client) { u_log("ea up %d\n", client); }
void EA_MoveForward(int client) { u_log("ea forward %d\n", client); }
void EA_Attack(int client) { u_log("ea attack %d\n", client); }
void EA_SelectWeapon(int client, int weapon) { u_log("ea weapon %d %d\n", client, weapon); }
void EA_Jump(int client) { u_log("ea jump %d\n", client); }
void EA_DelayedJump(int client) { u_log("ea delayed jump %d\n", client); }
void EA_Move(int client, vec3_t dir, float speed) { u_log("ea move %d %08x %08x %08x %08x\n", client, P3(dir), fb(speed)); }
void EA_View(int client, vec3_t angles) { u_log("ea view %d %08x %08x %08x\n", client, P3(angles)); }
