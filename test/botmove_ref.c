/* What the sampling and movement test (src/botlib/move_test.zig) links in
 * place of the rest of the bot library and the engine, besides
 * test/botroute_ref.c: aasworld, the BSP traces and contents, entity
 * collisions and debug lines.  Each of those gives back a fixed function of
 * what it is called with (a hash, salted per world) and logs the call, so
 * that both sides see the same world and call it the same way. */
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include "../code/qcommon/q_shared.h"
#include "../code/botlib/l_memory.h"
#include "../code/botlib/aasfile.h"
#include "../code/botlib/botlib.h"
#include "../code/botlib/be_aas.h"
#include "../code/botlib/be_aas_def.h"

void u_log(const char *fmt, ...);
extern botlib_import_t botimport;

aas_t aasworld;

static unsigned u_salt;
void u_stub_salt(unsigned s) { u_salt = s; }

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

void QDECL AAS_Error(char *fmt, ...)
{
	char str[1024];
	va_list arglist;

	va_start(arglist, fmt);
	vsnprintf(str, sizeof(str), fmt, arglist);
	va_end(arglist);
	botimport.Print(PRT_FATAL, str);
}

/* be_aas_reach.c's (the reachability's test has reach.zig's) */
#ifndef U_REACH_ZIG
int AAS_AreaReachability(int areanum)
{
	if (areanum < 0 || areanum >= aasworld.numareas)
	{
		AAS_Error("AAS_AreaReachability: areanum %d out of range", areanum);
		return 0;
	}
	return aasworld.areasettings[areanum].numreachableareas;
}
#endif

/* a line or box through the BSP: now and then something is hit */
bsp_trace_t AAS_Trace(vec3_t start, vec3_t mins, vec3_t maxs, vec3_t end, int passent, int contentmask)
{
	bsp_trace_t t;
	unsigned h;
	int i;

	u_log("trace %08x %08x %08x %08x %08x %08x %08x %08x %08x > %08x %08x %08x %d %x\n",
		V3(start), V3(mins), V3(maxs), V3(end), passent, contentmask);
	h = u_vec(u_vec(u_vec(u_vec(u_mix(u_salt, passent), start), mins), maxs), end);
	memset(&t, 0, sizeof(t));
	t.fraction = 1;
	VectorCopy(end, t.endpos);
	if (h % 4 == 0)
	{
		t.startsolid = (h >> 4) % 5 == 0;
		t.fraction = ((h >> 8) % 1000) / 1000.0f;
		for (i = 0; i < 3; i++) t.endpos[i] = start[i] + (end[i] - start[i]) * t.fraction;
		t.plane.normal[2] = 1;
		t.ent = (h >> 20) % 3 ? ENTITYNUM_WORLD : 5;
	}
	return t;
}

/* contents in blocks of 64 units */
int AAS_PointContents(vec3_t point)
{
	unsigned h = u_salt;
	int i, c = 0;

	for (i = 0; i < 3; i++) h = u_mix(h, (unsigned) (int) floor(point[i] / 64));
	if (h % 7 == 0) c |= CONTENTS_WATER;
	if (h % 19 == 0) c |= CONTENTS_LAVA;
	if (h % 23 == 0) c |= CONTENTS_SLIME;
	if (h % 5 == 0) c |= CONTENTS_SOLID;
	u_log("contents %08x %08x %08x: %x\n", V3(point), c);
	return c;
}

/* an entity is hit now and then, nearer than what was hit before */
qboolean AAS_EntityCollision(int entnum, vec3_t start, vec3_t boxmins, vec3_t boxmaxs, vec3_t end, int contentmask, bsp_trace_t *trace)
{
	unsigned h;
	float f;
	int i;

	u_log("entity %d %08x %08x %08x %08x %08x %08x %08x %08x %08x > %08x %08x %08x %x %08x\n", entnum,
		V3(start), V3(boxmins), V3(boxmaxs), V3(end), contentmask, u_fbits(trace->fraction));
	h = u_vec(u_vec(u_vec(u_vec(u_mix(u_salt, entnum), start), boxmins), boxmaxs), end);
	if (h % 3) return qfalse;
	f = ((h >> 8) % 100) / 100.0f;
	if (f >= trace->fraction) return qfalse;
	trace->fraction = f;
	trace->startsolid = (h >> 16) % 9 == 0;
	trace->ent = entnum;
	for (i = 0; i < 3; i++) trace->endpos[i] = start[i] + (end[i] - start[i]) * f;
	return qtrue;
}

void AAS_DebugLine(vec3_t start, vec3_t end, int color)
{
	u_log("line %08x %08x %08x > %08x %08x %08x %d\n", V3(start), V3(end), color);
}

void AAS_ClearShownDebugLines(void)
{
	u_log("lines cleared\n");
}
