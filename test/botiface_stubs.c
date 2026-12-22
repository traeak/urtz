/* What src/botlib/interface_test.zig needs over test/botai_ref.c: the
 * engine's traces and models for the AAS, its entity string, and clock(). */
#include <time.h>
#include "../code/qcommon/q_shared.h"
#include "../code/botlib/botlib.h"
#include "../code/botlib/be_interface.h"

void u_log(const char *fmt, ...);

static clock_t now, step;
clock_t clock(void) { clock_t t = now; now += step; return t; }
void i_clock(long t, long s) { now = t; step = s; }

static void trace(bsp_trace_t *t, vec3_t start, vec3_t mins, vec3_t maxs, vec3_t end, int passent, int mask)
{
	memset(t, 0, sizeof(*t));
	t->fraction = 1;
	VectorCopy(end, t->endpos);
}
static int contents(vec3_t point) { return 0; }
static int pvs(vec3_t a, vec3_t b) { return 1; }
static char *entities(void)
{
	return "{\n\"classname\" \"worldspawn\"\n}\n"
		"{\n\"classname\" \"weapon_test\"\n\"origin\" \"8 8 8\"\n}\n"
		"{\n\"classname\" \"func_plat\"\n\"model\" \"*5000\"\n}\n"
		"{\n\"classname\" \"unheard_of\"\n}\n";
}
static void model(int num, vec3_t angles, vec3_t mins, vec3_t maxs, vec3_t origin)
{
	u_log("model %d\n", num);
	VectorSet(mins, -8, -8, -8);
	VectorSet(maxs, 8, 8, 8);
	if (origin) VectorClear(origin);
}
static void command(int client, char *text) { u_log("command %d: %s\n", client, text); }
static int line(void) { return 1; }
static void undraw(int id) { }
static void show(int id, vec3_t a, vec3_t b, int color) { }
static int polygon(int color, int n, vec3_t *points) { return 1; }

/* the engine's side, as test/botai_ref.c began it (in *t, for the library) */
void i_import(botlib_import_t *t)
{
	*t = botimport;
	t->Trace = trace;
	t->PointContents = contents;
	t->inPVS = pvs;
	t->BSPEntityData = entities;
	t->BSPModelMinsMaxsOrigin = model;
	t->BotClientCommand = command;
	t->DebugLineCreate = line;
	t->DebugLineDelete = undraw;
	t->DebugLineShow = show;
	t->DebugPolygonCreate = polygon;
	t->DebugPolygonDelete = undraw;
}
