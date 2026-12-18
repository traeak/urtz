/* Stubs and the scenario driver for src/client/scrn_test.zig: the client
 * state for both sides (cl, clc, cls for the Zig, ref_* for the C), the
 * cvars SCR_Init makes, a set a side, the engine and renderer calls
 * cl_scrn.c makes (each traced into the calling side's digest with what it
 * was handed, floats by their bits), and the random operations both sides
 * run: every drawing function with sizes, places and strings of every kind
 * (colour codes, bytes past 127, NaN, huge), the debug graph, and frames in
 * every connection state, screen shape and set of cvars. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <math.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include "../code/client/client.h"

clientActive_t cl, ref_cl;
clientConnection_t clc, ref_clc;
clientStatic_t cls, ref_cls;
vm_t *uivm;
refexport_t re;
cvar_t *cl_paused, *cl_debugMove, *com_speeds;
int time_frontend, time_backend;

extern qboolean scr_initialized, ref_scr_initialized;
extern cvar_t *cl_timegraph, *cl_debuggraph, *cl_graphheight, *cl_graphscale, *cl_graphshift, *cl_drawClock, *cl_demoBlink, *cl_drawSpree;
extern cvar_t *ref_cl_timegraph, *ref_cl_debuggraph, *ref_cl_graphheight, *ref_cl_graphscale, *ref_cl_graphshift, *ref_cl_drawClock, *ref_cl_demoBlink, *ref_cl_drawSpree;
void *ref_scrn_values(void);
int *ref_scrn_current(void);
void *zig_scrn_values(void);
int *zig_scrn_current(void);

void ref_SCR_DrawNamedPic(float x, float y, float width, float height, const char *picname);
void ref_SCR_AdjustFrom640(float *x, float *y, float *w, float *h);
void ref_SCR_FillRect(float x, float y, float width, float height, const float *color);
void ref_SCR_DrawPic(float x, float y, float width, float height, qhandle_t hShader);
void ref_SCR_DrawSmallChar(int x, int y, int ch);
void ref_SCR_DrawStringExt(int x, int y, float size, const char *string, float *setColor, qboolean forceColor);
void ref_SCR_DrawStringExtNoShadow(int x, int y, float size, const char *string, float *setColor, qboolean forceColor);
void ref_SCR_DrawBigString(int x, int y, const char *s, float alpha);
void ref_SCR_DrawBigStringColor(int x, int y, const char *s, vec4_t color);
void ref_SCR_DrawSmallStringExt(int x, int y, const char *string, float *setColor, qboolean forceColor);
int ref_SCR_GetSmallStringWidth(const char *str);
int ref_SCR_GetBigStringWidth(const char *str);
void ref_SCR_DrawDemoRecording(void);
void ref_SCR_DrawClock(void);
void ref_SCR_DrawSpree(void);
void ref_SCR_DebugGraph(float value, int color);
void ref_SCR_DrawDebugGraph(void);
void ref_SCR_Init(void);
void ref_SCR_DrawScreenField(stereoFrame_t stereoFrame);
void ref_SCR_UpdateScreen(void);
void SCR_DrawStringExtNoShadow(int x, int y, float size, const char *string, float *setColor, qboolean forceColor);
void SCR_DrawClock(void);
void SCR_DrawDemoRecording(void);
void SCR_DrawSpree(void);
void SCR_DrawDebugGraph(void);
void SCR_DrawScreenField(stereoFrame_t stereoFrame);
void SCR_DrawNamedPic(float x, float y, float width, float height, const char *picname);
void SCR_DrawPic(float x, float y, float width, float height, qhandle_t hShader);

#define CALL(f, ...) (side ? f(__VA_ARGS__) : ref_##f(__VA_ARGS__))
#define CL (side ? &cl : &ref_cl)
#define CLC (side ? &clc : &ref_clc)
#define CLS (side ? &cls : &ref_cls)

static int side; /* 0: the C, 1: the Zig */
int scrn_stats[32];
static int verbose;

/* ---- the digest and the marks ------------------------------------------ */

static unsigned long long trace[2];
static void th(const void *p, size_t n) {
	const unsigned char *b = p;
	unsigned long long h = trace[side];
	size_t i;
	for (i = 0; i < n; i++) { h ^= b[i]; h *= 0x100000001b3ULL; }
	trace[side] = h;
}
static const char *marks[] = {
	"DrawStretchPic", "RegisterShader skull.tga", "invalid picture size", "SetColor NULL", "SetColor 0 0 0",
	"BeginFrame 0", "BeginFrame 1", "BeginFrame 2", "EndFrame times", "EndFrame NULL", "Com_Error 0 SCR_DrawScreenField",
	"SCR_DrawCinematic", "S_StopAllSounds", "VM_Call fullscreen", "VM_Call menu 1", "VM_Call connect 0",
	"VM_Call connect 1", "VM_Call refresh", "CL_CGameRendering", "Con_DrawConsole", "draw screen without UI", "FS_FTell",
	"Com_RealTime", "Cvar_VariableValue cl_drawClock", "Cvar_VariableValue cg_draw2D", "Cvar_VariableValue cl_paused",
	"Cvar_VariableIntegerValue cg_draw2d", "UpdateScreen before init", "Cvar_Get timegraph", "Cvar_Get cl_drawSpree", "Com_Printf Com_sprintf: Output length",
	"SetColor 1 0 0", "graph bar", "graph tall",
};
#define NMARKS ((int)(sizeof(marks) / sizeof(marks[0])))
static int mark_hits[NMARKS];
static void tr(const char *fmt, ...) {
	char b[2048];
	va_list ap;
	int i;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	th(b, strlen(b) + 1);
	if (!side) for (i = 0; i < NMARKS; i++) if (strstr(b, marks[i])) mark_hits[i]++;
	if (verbose >= 3) fprintf(stderr, "  %d: %s\n", side, b);
}
static unsigned fb(float f) { unsigned u; memcpy(&u, &f, 4); return u; }

/* ---- what the scenario sets, the same for both ---------------------------- */

static unsigned rng;
static unsigned rnd(void) { rng = rng * 1103515245u + 12345u; return (rng >> 8) & 0xffffff; }
static int pick(int n) { return n <= 0 ? 0 : (int)(rnd() % (unsigned)n); }

static int ftell_ret, fullscreen_ret;
static float vv_clock, vv_draw2D, vv_paused;
static int vi_draw2d;
static qtime_t now;
static jmp_buf *errjmp;

/* the cvars SCR_Init asks for, a set a side; and the shared ones */
static const char *cvnames[] = { "timegraph", "debuggraph", "graphheight", "graphscale", "graphshift", "cl_drawClock", "cl_demoBlink", "cl_drawSpree" };
#define NCV 8
static cvar_t cvars[2][NCV];
static cvar_t shared_cv[3];
static void setcv(cvar_t *v, int i) { v->integer = i; v->value = (float)i; }

/* ---- the engine ----------------------------------------------------------- */

void QDECL Com_Printf(const char *fmt, ...) {
	char b[4096];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_Printf %s", b);
}
void QDECL Com_DPrintf(const char *fmt, ...) {
	char b[4096];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_DPrintf %s", b);
}
void QDECL Com_Error(int level, const char *fmt, ...) {
	char b[4096];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_Error %d %s", level, b);
	scrn_stats[2]++;
	longjmp(*errjmp, 1);
}
int FS_FTell(fileHandle_t f) { tr("FS_FTell %d", f); return ftell_ret; }
float Cvar_VariableValue(const char *name) {
	tr("Cvar_VariableValue %s", name);
	if (!strcmp(name, "cl_drawClock")) return vv_clock;
	if (!strcmp(name, "cg_draw2D")) return vv_draw2D;
	if (!strcmp(name, "cl_paused")) return vv_paused;
	return 0;
}
int Cvar_VariableIntegerValue(const char *name) {
	tr("Cvar_VariableIntegerValue %s", name);
	return !strcmp(name, "cg_draw2d") ? vi_draw2d : 0;
}
int Com_RealTime(qtime_t *qtime) { tr("Com_RealTime"); if (qtime) *qtime = now; return 1234; }
cvar_t *Cvar_Get(const char *name, const char *value, int flags) {
	int i;
	tr("Cvar_Get %s %s %d", name, value, flags);
	for (i = 0; i < NCV; i++) if (!strcmp(name, cvnames[i])) return &cvars[side][i];
	return &shared_cv[0];
}
intptr_t QDECL VM_Call(vm_t *vm, int callnum, ...) {
	va_list ap;
	int a = 0;
	va_start(ap, callnum);
	if (callnum == UI_SET_ACTIVE_MENU || callnum == UI_REFRESH || callnum == UI_DRAW_CONNECT_SCREEN) a = va_arg(ap, int);
	va_end(ap);
	tr("VM_Call %s %d %d", callnum == UI_IS_FULLSCREEN ? "fullscreen" : callnum == UI_SET_ACTIVE_MENU ? "menu" : callnum == UI_REFRESH ? "refresh" : callnum == UI_DRAW_CONNECT_SCREEN ? "connect" : "other", a, vm == uivm);
	return callnum == UI_IS_FULLSCREEN ? fullscreen_ret : 0;
}
void S_StopAllSounds(void) { tr("S_StopAllSounds"); }
void SCR_DrawCinematic(void) { tr("SCR_DrawCinematic"); }
void CL_CGameRendering(stereoFrame_t s) { tr("CL_CGameRendering %d", s); }
void Con_DrawConsole(void) { tr("Con_DrawConsole"); }

static qhandle_t rs_register(const char *name) { tr("RegisterShader %s", name); return 77 + (int)strlen(name); }
static void mark(const char *m) {
	int i;
	if (!side) for (i = 0; i < NMARKS; i++) if (!strcmp(marks[i], m)) mark_hits[i]++;
}
/* the most called, so hashed as it is rather than printed */
static void rs_stretch(float x, float y, float w, float h, float s1, float t1, float s2, float t2, qhandle_t sh) {
	float f[8] = { x, y, w, h, s1, t1, s2, t2 };
	th("DSP", 4);
	th(f, sizeof(f));
	th(&sh, sizeof(sh));
	scrn_stats[3]++;
	if (!side && !mark_hits[0]) mark("DrawStretchPic");
	if (sh == 5 && w == 1.0f) mark(h > 20 ? "graph tall" : "graph bar");
	if (verbose >= 3) fprintf(stderr, "  %d: DrawStretchPic %g %g %g %g %g %g %g %g %d\n", side, x, y, w, h, s1, t1, s2, t2, sh);
}
static void rs_setcolor(const float *c) {
	if (!c) tr("SetColor NULL");
	else tr("SetColor %g %g %g %08x", c[0], c[1], c[2], fb(c[3]));
}
static void rs_begin(stereoFrame_t s) { tr("BeginFrame %d", s); }
static void rs_end(int *a, int *b) {
	if (a == &time_frontend && b == &time_backend) tr("EndFrame times");
	else if (!a && !b) tr("EndFrame NULL");
	else tr("EndFrame bad");
}

/* ---- the operations ------------------------------------------------------- */

static float rfloat(void) {
	switch (pick(12)) {
	case 0: return NAN;
	case 1: return pick(2) ? INFINITY : -INFINITY;
	case 2: return (float)(pick(2) ? 1 : -1) * ldexpf(1.0f + pick(1000) / 1000.0f, 20 + pick(80));
	case 3: return 0;
	case 4: return -(float)pick(100);
	case 5: return pick(100000) / 7.0f - 5000;
	default: return pick(64000) / 100.0f;
	}
}
static int rint_(void) {
	switch (pick(10)) {
	case 0: return (int)(rnd() << 8) ^ (int)rnd();
	case 1: return pick(2) ? 0x7fffffff - pick(100) : (int)0x80000000 + pick(100);
	case 2: return -pick(100);
	default: return pick(700);
	}
}
static void rstring(char *s, int max) {
	int n = pick(pick(4) ? 40 : max), i;
	for (i = 0; i < n; i++) {
		switch (pick(10)) {
		case 0: s[i] = '^'; break;
		case 1: s[i] = (char)('0' + pick(12) - 1); break;
		case 2: s[i] = (char)(128 + pick(128)); break;
		case 3: s[i] = ' '; break;
		case 4: s[i] = (char)(1 + pick(31)); break;
		default: s[i] = (char)(33 + pick(94));
		}
	}
	s[n] = 0;
}
static void rcolor(float *c) {
	int i;
	for (i = 0; i < 4; i++) c[i] = pick(8) ? pick(1001) / 1000.0f : rfloat();
}

static void set_state(void) {
	clientActive_t *a = CL;
	clientConnection_t *n = CLC;
	clientStatic_t *s = CLS;
	unsigned save = rng;
	static const int widths[] = { 640, 800, 1024, 1280, 1920, 2560, 3840, 1366, 1600 };
	static const int heights[] = { 480, 600, 768, 720, 1080, 1440, 2160, 1024, 900 };
	int k = pick(9);
	/* a screen of any shape, but the debug graph draws a bar a pixel */
	s->glconfig.vidWidth = pick(6) ? widths[k] : (pick(3) ? rint_() % 5000 : (int)0x80000000 + pick(1000));
	s->glconfig.vidHeight = pick(6) ? heights[pick(3) ? k : pick(9)] : rint_();
	if (!pick(6)) s->glconfig.vidWidth = pick(2) ? 0 : 1 + pick(5000);
	s->glconfig.stereoEnabled = !pick(5);
	s->state = pick(10) ? pick(CA_CINEMATIC + 1) : (pick(2) ? CA_UNINITIALIZED : CA_CINEMATIC + 1 + pick(5));
	s->keyCatchers = pick(16);
	s->realtime = pick(4) ? pick(100000) : rint_();
	s->whiteShader = 5;
	s->charSetShader = 9;
	n->demorecording = !pick(3);
	n->spDemoRecording = !pick(4);
	n->demofile = pick(5);
	n->clientNum = pick(3);
	a->snap.ps.persistant[PERS_TEAM] = pick(4);
	a->snap.ps.pm_type = pick(8);
	a->snap.ps.clientNum = pick(3);
	a->spreeCount = pick(5) ? pick(16) - 2 : rint_();
	ftell_ret = pick(4) ? pick(50000000) : rint_();
	fullscreen_ret = !pick(4);
	vv_clock = (float)!pick(3);
	vv_draw2D = (float)!!pick(5);
	vv_paused = (float)!pick(5);
	vi_draw2d = !!pick(5);
	now.tm_hour = pick(5) ? pick(24) : rint_();
	now.tm_min = pick(60);
	now.tm_sec = pick(5) ? pick(60) : rint_();
	uivm = pick(8) ? (vm_t *)&shared_cv[2] : NULL;
	{
		int i;
		for (i = 0; i < NCV; i++) {
			int v = pick(i < 2 ? 12 : 3) ? (i == 2 ? 32 : i == 3 ? 1 : i == 6 || i == 7 ? 1 : 0) : (pick(3) ? pick(80) - 10 : rint_());
			if (i == 2 && !pick(4)) v = pick(4) - 2;
			setcv(&cvars[side][i], v);
		}
		setcv(cl_paused, !pick(5));
		setcv(cl_debugMove, !pick(12));
		setcv(com_speeds, !pick(3));
	}
	if (!side) rng = save;
}

static int op_a1, op_a2, op_a3, op_a4, inited;
static float op_f[4];
static float op_col[4];
static char op_str[1200];

enum { OP_STATE, OP_INIT, OP_PIC, OP_ADJ, OP_FILL, OP_CHAR, OP_STR, OP_WIDTH, OP_HUD, OP_GRAPH, OP_DRAWGRAPH, OP_FIELD, OP_UPDATE, OP_N };

static int run_op(int op, float *adj_out, int *ret) {
	jmp_buf jb;
	jmp_buf *saved = errjmp;
	errjmp = &jb;
	*ret = 0;
	if (setjmp(jb)) { errjmp = saved; return 1; }
	switch (op) {
	case OP_INIT: CALL(SCR_Init); break;
	case OP_PIC:
		if (op_a1 & 1) CALL(SCR_DrawNamedPic, op_f[0], op_f[1], op_f[2], op_f[3], op_str);
		else CALL(SCR_DrawPic, op_f[0], op_f[1], op_f[2], op_f[3], op_a2);
		break;
	case OP_ADJ: {
		float v[4];
		memcpy(v, op_f, sizeof(v));
		CALL(SCR_AdjustFrom640, op_a1 & 1 ? &v[0] : NULL, op_a1 & 2 ? &v[1] : NULL, op_a1 & 4 ? &v[2] : NULL, op_a1 & 8 ? &v[3] : NULL);
		memcpy(adj_out, v, sizeof(v));
		break;
	}
	case OP_FILL: CALL(SCR_FillRect, op_f[0], op_f[1], op_f[2], op_f[3], op_a1 & 1 ? op_col : NULL); break;
	case OP_CHAR: CALL(SCR_DrawSmallChar, op_a2, op_a3, op_a4); break;
	case OP_STR:
		switch (op_a1 % 6) {
		case 0: CALL(SCR_DrawStringExt, op_a2, op_a3, op_f[0], op_str, op_col, op_a4 & 1); break;
		case 1: CALL(SCR_DrawStringExtNoShadow, op_a2, op_a3, op_f[0], op_str, op_col, op_a4 & 1); break;
		case 2: CALL(SCR_DrawBigString, op_a2, op_a3, op_str, op_f[0]); break;
		case 3: CALL(SCR_DrawBigStringColor, op_a2, op_a3, op_str, op_col); break;
		default: CALL(SCR_DrawSmallStringExt, op_a2, op_a3, op_str, op_col, op_a4 & 1); break;
		}
		break;
	case OP_WIDTH: *ret = op_a1 & 1 ? CALL(SCR_GetBigStringWidth, op_str) : CALL(SCR_GetSmallStringWidth, op_str); break;
	case OP_HUD:
		switch (op_a1 % 3) {
		case 0: CALL(SCR_DrawDemoRecording); break;
		case 1: CALL(SCR_DrawClock); break;
		default: CALL(SCR_DrawSpree); break;
		}
		break;
	case OP_GRAPH: {
		int i;
		unsigned save = rng;
		for (i = 0; i < op_a1; i++) {
			float v = pick(6) ? (float)pick(200) - 20 : rfloat();
			CALL(SCR_DebugGraph, v, pick(5));
		}
		if (!side) rng = save;
		break;
	}
	case OP_DRAWGRAPH: CALL(SCR_DrawDebugGraph); break;
	case OP_FIELD: CALL(SCR_DrawScreenField, op_a1); break;
	case OP_UPDATE: if (!inited) tr("UpdateScreen before init"); CALL(SCR_UpdateScreen); break;
	}
	errjmp = saved;
	return 0;
}

/* cl, clc and cls are megabytes, and nothing here writes them: compared
 * every so often and at the end */
static int differs(char *why, int whylen, int all) {
	if (trace[0] != trace[1]) { snprintf(why, whylen, "the calls differ"); return 1; }
	if (all && memcmp(&cl, &ref_cl, sizeof(cl))) { snprintf(why, whylen, "cl differs"); return 1; }
	if (all && memcmp(&clc, &ref_clc, sizeof(clc))) { snprintf(why, whylen, "clc differs"); return 1; }
	if (all && memcmp(&cls, &ref_cls, sizeof(cls))) { snprintf(why, whylen, "cls differs"); return 1; }
	if (scr_initialized != ref_scr_initialized) { snprintf(why, whylen, "scr_initialized differs"); return 1; }
	if (memcmp(zig_scrn_values(), ref_scrn_values(), 1024 * 8)) { snprintf(why, whylen, "the graph's values differ"); return 1; }
	if (*zig_scrn_current() != *ref_scrn_current()) { snprintf(why, whylen, "the graph's current differs"); return 1; }
	{
		cvar_t **z[] = { &cl_timegraph, &cl_debuggraph, &cl_graphheight, &cl_graphscale, &cl_graphshift, &cl_drawClock, &cl_demoBlink, &cl_drawSpree };
		cvar_t **r[] = { &ref_cl_timegraph, &ref_cl_debuggraph, &ref_cl_graphheight, &ref_cl_graphscale, &ref_cl_graphshift, &ref_cl_drawClock, &ref_cl_demoBlink, &ref_cl_drawSpree };
		int i;
		for (i = 0; i < NCV; i++) {
			int zi = *z[i] ? (int)(*z[i] - cvars[1]) : -1, ri = *r[i] ? (int)(*r[i] - cvars[0]) : -1;
			if (zi != ri) { snprintf(why, whylen, "cvar %d differs", i); return 1; }
		}
	}
	return 0;
}

int scrn_run(unsigned seed, int nops, int verb, char *why, int whylen) {
	int o;
	verbose = verb;
	rng = seed;
	memset(&cl, 0, sizeof(cl)); memset(&ref_cl, 0, sizeof(cl));
	memset(&clc, 0, sizeof(clc)); memset(&ref_clc, 0, sizeof(clc));
	memset(&cls, 0, sizeof(cls)); memset(&ref_cls, 0, sizeof(cls));
	memset(cvars, 0, sizeof(cvars));
	scr_initialized = ref_scr_initialized = qfalse;
	cl_timegraph = cl_debuggraph = cl_graphheight = cl_graphscale = cl_graphshift = cl_drawClock = cl_demoBlink = cl_drawSpree = NULL;
	ref_cl_timegraph = ref_cl_debuggraph = ref_cl_graphheight = ref_cl_graphscale = ref_cl_graphshift = ref_cl_drawClock = ref_cl_demoBlink = ref_cl_drawSpree = NULL;
	memset(zig_scrn_values(), 0, 1024 * 8); memset(ref_scrn_values(), 0, 1024 * 8);
	*zig_scrn_current() = *ref_scrn_current() = pick(3) ? 0 : rint_();
	trace[0] = trace[1] = 0;
	cl_paused = &shared_cv[0]; cl_debugMove = &shared_cv[1]; com_speeds = &shared_cv[2];
	re.RegisterShader = rs_register;
	re.DrawStretchPic = rs_stretch;
	re.SetColor = rs_setcolor;
	re.BeginFrame = rs_begin;
	re.EndFrame = rs_end;
	/* sometimes not yet SCR_Init: only what doesn't read its cvars, and
	 * frames, which wait for it */
	inited = pick(4);
	for (side = 0; side < 2; side++) { set_state(); if (inited) CALL(SCR_Init); }
	for (o = 0; o < nops; o++) {
		int op = pick(OP_N), r[2], e[2];
		if (op == OP_DRAWGRAPH && pick(5)) op = OP_GRAPH; /* a bar a pixel: drawn less, to keep the test quick */
		if (!inited && (op == OP_HUD || op == OP_DRAWGRAPH || op == OP_FIELD)) op = OP_INIT;
		if (op == OP_INIT) inited = 1;
		float adj[2][4] = { { 0 } };
		/* before init, only what doesn't read the cvars */
		op_a1 = pick(64); op_a2 = rint_(); op_a3 = pick(3) ? pick(500) - 20 : rint_(); op_a4 = pick(3) ? 32 + pick(96) : rint_();
		{ int i; for (i = 0; i < 4; i++) op_f[i] = pick(4) ? (float)pick(700) - 30 + pick(4) / 4.0f : rfloat(); }
		if (op == OP_STR) op_f[0] = pick(3) ? (float)(4 << pick(4)) : rfloat();
		if (op == OP_PIC && !pick(4)) op_f[2 + pick(2)] = 0;
		if (op == OP_GRAPH) op_a1 = pick(4) ? pick(20) : pick(3000);
		if (op == OP_FIELD) op_a1 = pick(3);
		rcolor(op_col);
		rstring(op_str, sizeof(op_str) - 1);
		if (op == OP_PIC && pick(2)) strcpy(op_str, "skull.tga");
		if (verbose >= 2) fprintf(stderr, "op %d: %d a1 %d\n", o, op, op_a1);
		for (side = 0; side < 2; side++) {
			if (op == OP_STATE) { set_state(); r[side] = e[side] = 0; continue; }
			e[side] = run_op(op, adj[side], &r[side]);
		}
		scrn_stats[0]++;
		scrn_stats[4 + op]++;
		if (e[0] != e[1]) { snprintf(why, whylen, "one side failed (C %d, Zig %d)", e[0], e[1]); return o + 1; }
		if (r[0] != r[1]) { snprintf(why, whylen, "returned %d and %d", r[0], r[1]); return o + 1; }
		if (memcmp(adj[0], adj[1], sizeof(adj[0]))) { snprintf(why, whylen, "SCR_AdjustFrom640 gave different values"); return o + 1; }
		if (differs(why, whylen, (o & 63) == 63 || o == nops - 1)) return o + 1;
	}
	return 0;
}

const char *scrn_unmarked(void) {
	static char b[4096];
	int i;
	b[0] = 0;
	for (i = 0; i < NMARKS; i++) {
		if (!mark_hits[i]) {
			if (b[0]) Q_strcat(b, sizeof(b), "\", \"");
			Q_strcat(b, sizeof(b), marks[i]);
		}
	}
	return b[0] ? b : NULL;
}
