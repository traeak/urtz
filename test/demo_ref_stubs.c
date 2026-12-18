/* Stubs and the scenario driver for src/client/demo_test.zig: the engine's
 * calls traced, demo files made up in memory, and the random operations both
 * sides run. */
#include <limits.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include "../code/client/client.h"

clientActive_t cl, ref_cl;
clientStatic_t cls, ref_cls;
clientConnection_t clc, ref_clc;
static cvar_t cv_timedemo;
cvar_t *cl_timedemo;

void ref_CL_WriteDemoMessage(msg_t *msg, int headerBytes);
void ref_CL_StopRecord_f(void), ref_CL_Record_f(void), ref_CL_ReadDemoMessage(void), ref_CL_PlayDemo_f(void);
void ref_CL_StartDemoLoop(void), ref_CL_NextDemo(void);

#define CALL(f, ...) (side ? f(__VA_ARGS__) : ref_##f(__VA_ARGS__))
static int side; /* 0: the C, 1: the Zig */
#define CL (side ? &cl : &ref_cl)
#define CLC (side ? &clc : &ref_clc)
#define CLS (side ? &cls : &ref_cls)
int demo_stats[4];
static int verbose;

static unsigned long long trace[2];
static void th(const void *p, int n) {
	const byte *b = p;
	unsigned long long h = trace[side];
	while (n-- > 0) h = (h ^ *b++) * 1099511628211ull;
	trace[side] = h;
}
/* what the scenarios must have met, or they test less than they seem to */
static const char *marks[] = {
	"not recording", "Stopped recording", "already recording", "already, unsaid", "You can't record", "must be in a level",
	"Started recording", "ERROR^7: couldn't", "FS_FileExists 1 demos", "Output length", "_2.urtdemo", "a long name",
	"frames, ", "demo file was truncated", "demoMsglen", "Usage", "Not found", "Demo file", "Com_Error 1 couldn't open",
	"not supported", "d1", "nested", "wrong length below", "header length below", "header too long", "lengths differ",
	"played to the end", "the argument lost", "cut short", "an error in a message", "no time for", "a full message",
};
#define NMARKS ((int)(sizeof(marks) / sizeof(marks[0])))
static int mark_hits[NMARKS];
static void mark(const char *b) {
	int i;
	if (!side) for (i = 0; i < NMARKS; i++) if (!mark_hits[i] && strstr(b, marks[i])) mark_hits[i]++;
}
static void tr(const char *fmt, ...) {
	static char b[20000];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	th(b, strlen(b) + 1);
	mark(b);
	if (verbose >= 3) fprintf(stderr, "  %d: %s\n", side, b);
}

static unsigned rng;
static unsigned rnd(void) { rng = rng * 1103515245u + 12345u; return (rng >> 8) & 0xffffff; }
static int pick(int n) { return n <= 0 ? 0 : (int)(rnd() % (unsigned)n); }

/* ---- the engine ------------------------------------------------------------ */
static jmp_buf errjmp;
static char bad[2][200]; /* what no side may do */
static int now_ms, nargs[2], depth[2], opens[2], exists_left[2];
static char args[2][3][MAX_OSPATH + 200], nextdemo[2][1100], cbuf[2][2400];
static int op_exists, op_open_fails, op_write_fails;
static float record_sp;
static qtime_t op_time;
static char player[64];

void QDECL Com_Printf(const char *fmt, ...) {
	static char b[16000];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_Printf %s", b);
}
void QDECL Com_DPrintf(const char *fmt, ...) {
	static char b[16000];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_DPrintf %s", b);
}
void QDECL Com_Error(int level, const char *fmt, ...) {
	char b[1024];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_Error %d %s", level, b);
	longjmp(errjmp, 1);
}
int Sys_Milliseconds(void) { tr("Sys_Milliseconds"); return now_ms; }
int Com_RealTime(qtime_t *t) { *t = op_time; return 0; }
int Cmd_Argc(void) { return nargs[side]; }
char *Cmd_Argv(int i) { return i < 0 || i >= nargs[side] ? "" : args[side][i]; }
void Con_Close(void) { tr("Con_Close"); }
void Cvar_Set(const char *name, const char *value) {
	tr("Cvar_Set %s %s", name, value);
	if (!strcmp(name, "nextdemo")) Q_strncpyz(nextdemo[side], value, sizeof(nextdemo[side]));
}
char *Cvar_VariableString(const char *name) { tr("Cvar_VariableString %s", name); return nextdemo[side]; }
void Cvar_VariableStringBuffer(const char *name, char *buffer, int size) { tr("Cvar_VariableStringBuffer %s %d", name, size); Q_strncpyz(buffer, player, size); }
float Cvar_VariableValue(const char *name) { tr("Cvar_VariableValue %s", name); return record_sp; }
void Cbuf_AddText(const char *text) { tr("Cbuf_AddText %s", text); Q_strcat(cbuf[side], sizeof(cbuf[side]), text); }
void Cbuf_Execute(void) {
	char cmd[1100];
	tr("Cbuf_Execute %s", cbuf[side]);
	Q_strncpyz(cmd, cbuf[side], sizeof(cmd));
	cbuf[side][0] = 0;
	if (strncmp(cmd, "demo ", 5) || depth[side] >= 3) return;
	tr("nested");
	depth[side]++;
	cmd[strcspn(cmd, "\n")] = 0;
	nargs[side] = 2;
	strcpy(args[side][0], "demo");
	Q_strncpyz(args[side][1], cmd + 5, sizeof(args[side][1]));
	CALL(CL_PlayDemo_f);
	depth[side]--;
}

/* ---- files -------------------------------------------------------------------- */
#define NFILES 6
static byte content[NFILES][80000];
static int length[NFILES], pos[2][NFILES], is_open[2][NFILES], writing[2];
#define WRITER (NFILES + 1)

int FS_FOpenFileRead(const char *name, fileHandle_t *file, qboolean unique) {
	int i;
	tr("FS_FOpenFileRead %s %d", name, unique);
	*file = 0;
	if (op_open_fails && opens[side]++ % 2 == op_open_fails - 1) return -1;
	for (i = 0; i < NFILES && is_open[side][i]; i++) ;
	if (i == NFILES) { strcpy(bad[side], "ran out of files"); return -1; }
	is_open[side][i] = 1;
	pos[side][i] = 0;
	*file = i + 1;
	if (side) demo_stats[1]++;
	return length[i];
}
fileHandle_t FS_FOpenFileWrite(const char *name) {
	tr("FS_FOpenFileWrite %s", name);
	if (op_write_fails) return 0;
	if (writing[side]) strcpy(bad[side], "a second file to write");
	writing[side] = 1;
	if (side) demo_stats[3]++;
	return WRITER;
}
void FS_FCloseFile(fileHandle_t f) {
	tr("FS_FCloseFile %d", f);
	if (f == WRITER) { if (!writing[side]) strcpy(bad[side], "closed what isn't open"); writing[side] = 0; return; }
	if (f < 1 || f > NFILES || !is_open[side][f - 1]) { strcpy(bad[side], "closed what isn't open"); return; }
	is_open[side][f - 1] = 0;
}
int FS_Read(void *buffer, int len, fileHandle_t f) {
	int i = f - 1, n;
	tr("FS_Read %d %d", len, f);
	if (len < 0 || len > MAX_MSGLEN) { snprintf(bad[side], sizeof(bad[side]), "read %d bytes", len); return 0; }
	if (f == WRITER || !f) return 0;
	if (f < 1 || f > NFILES || !is_open[side][i]) { strcpy(bad[side], "read what isn't open"); return 0; }
	n = length[i] - pos[side][i];
	if (n > len) n = len;
	memcpy(buffer, content[i] + pos[side][i], n);
	pos[side][i] += n;
	return n;
}
int FS_Write(const void *buffer, int len, fileHandle_t f) {
	tr("FS_Write %d %d", len, f);
	if (len < 0 || f != WRITER || !writing[side]) { strcpy(bad[side], "wrote what it can't"); return 0; }
	th(buffer, len);
	return len;
}
qboolean FS_FileExists(const char *file) {
	int there = exists_left[side] > 0;
	exists_left[side]--;
	tr("FS_FileExists %d %s", there, file);
	if (strchr(file + 6, '/') || strchr(file, '\\') || strlen(file) < 8 || strcmp(file + strlen(file) - 8, ".urtdemo")) snprintf(bad[side], sizeof(bad[side]), "a demo named %.150s", file);
	if (strlen(file) > 200) mark("a long name");
	return there;
}

/* ---- messages ------------------------------------------------------------------ */
void MSG_Init(msg_t *m, byte *data, int size) { memset(m, 0, sizeof(*m)); m->data = data; m->maxsize = size; tr("MSG_Init %d", size); }
void MSG_Bitstream(msg_t *m) { tr("MSG_Bitstream"); m->oob = qfalse; }
static void out(msg_t *m, const void *p, int n) {
	if (m->cursize + n > m->maxsize) { m->overflowed = qtrue; return; }
	memcpy(m->data + m->cursize, p, n);
	m->cursize += n;
}
void MSG_WriteLong(msg_t *m, int v) { tr("MSG_WriteLong %d", v); out(m, &v, 4); }
void MSG_WriteShort(msg_t *m, int v) { tr("MSG_WriteShort %d", v); out(m, &v, 2); }
void MSG_WriteByte(msg_t *m, int v) { tr("MSG_WriteByte %d", v); out(m, &v, 1); }
void MSG_WriteBigString(msg_t *m, const char *s) { tr("MSG_WriteBigString %s", s); out(m, s, strlen(s) + 1); }
void MSG_WriteDeltaEntity(msg_t *m, struct entityState_s *from, struct entityState_s *to, qboolean force) {
	tr("MSG_WriteDeltaEntity %d", force);
	th(from, sizeof(*from));
	th(to, sizeof(*to));
	out(m, &to->number, 4);
}

/* ---- the rest of the client ---------------------------------------------------- */
void CL_ParseServerMessage(msg_t *m) {
	int what = m->data[0];
	tr("CL_ParseServerMessage %d %d of %d, %d %d %d, in state %d", m->cursize, m->readcount, m->maxsize, m->bit, m->oob, m->overflowed, CLS->state);
	th(m->data, m->cursize);
	if (m->cursize == MAX_MSGLEN) mark("a full message");
	if (side) demo_stats[2]++;
	CLC->timeDemoFrames += what;
	CLC->firstDemoFrameSkipped = qtrue;
	if (what < 60) CLS->state = CA_PRIMED;
	else if (what < 65) CLS->state = CA_LOADING;
	else if (what < 70) { tr("an error in a message"); Com_Error(ERR_DROP, "in the message"); }
	else if (what < 75) { CL_Disconnect(qfalse); }
}
void CL_Disconnect(qboolean showMainMenu) {
	tr("CL_Disconnect %d", showMainMenu);
	if (CLC->demorecording) CALL(CL_StopRecord_f);
	if (CLC->demofile) FS_FCloseFile(CLC->demofile);
	if (CLS->state >= CA_CONNECTED) {
		nargs[side] = 1;
		strcpy(args[side][0], "disconnect");
		args[side][1][0] = 0;
		mark("the argument lost");
	}
	memset(CL, 0, sizeof(cl));
	memset(CLC, 0, sizeof(clc));
	CLS->state = CA_DISCONNECTED;
}

/* ---- the operations ------------------------------------------------------------ */
enum { OP_RECORD, OP_STOP, OP_WRITE, OP_READ, OP_PLAY, OP_LOOP, OP_NEXT, NOPS };
static byte packet[MAX_MSGLEN];
static int packet_len, op_header;

static void run_op(int op) {
	msg_t m;
	memset(&m, 0, sizeof(m));
	m.data = packet; m.maxsize = MAX_MSGLEN; m.cursize = packet_len; m.readcount = op_header;
	depth[side] = opens[side] = 0;
	exists_left[side] = op_exists;
	cbuf[side][0] = 0;
	if (setjmp(errjmp)) {
		/* as Com_Error does; without nextdemo, which it leaves alone */
		if (setjmp(errjmp) == 0) CL_Disconnect(qtrue);
		return;
	}
	switch (op) {
	case OP_RECORD:
		if (CLC->demorecording && CLC->spDemoRecording) mark("already, unsaid");
		CALL(CL_Record_f); break;
	case OP_STOP: CALL(CL_StopRecord_f); break;
	case OP_WRITE: CALL(CL_WriteDemoMessage, &m, op_header); break;
	case OP_READ: CALL(CL_ReadDemoMessage); break;
	case OP_PLAY: CALL(CL_PlayDemo_f); break;
	case OP_LOOP: CALL(CL_StartDemoLoop); break;
	case OP_NEXT: CALL(CL_NextDemo); break;
	}
}

/* a word for a name, some with what names shouldn't have */
static void word(char *to, int n) { while (n-- > 0) *to++ = pick(12) ? "abcXYZ019_-"[pick(11)] : "^1/.\\ %\351|"[pick(9)]; *to = 0; }
static void demo_name(char *to) {
	int k = pick(12);
	if (k == 0) strcpy(to, "");
	else if (k == 1) strcpy(to, ".urtdemo");
	else if (k == 2) strcpy(to, "urtdemo");
	else { word(to, k == 3 ? (pick(2) ? MAX_OSPATH : MAX_QPATH) - 30 + pick(60) : k == 4 ? 60 + pick(8) : 1 + pick(12)); if (!pick(2)) strcat(to, pick(3) ? ".urtdemo" : pick(2) ? ".URTDEMO" : ".UrtDemo"); }
}
static int fl, ff;
static void put(const void *p, int n) { if (fl + n <= (int)sizeof(content[0])) { if (p) memcpy(content[ff] + fl, p, n); fl += n; } }
static void put4(int v) { put(&v, 4); }
static void make_demo(int f) {
	int i, n, len;
	ff = f; fl = 0;
	len = pick(8) ? pick(20) : pick(2) ? 8192 : 0;
	if (!pick(25)) { n = pick(4); put4(n == 0 ? -1 : n == 1 ? INT_MIN : n == 2 ? 8193 : INT_MAX); } else put4(len);
	for (i = 0; i < len; i++) content[f][fl + i] = 33 + i % 90;
	put(NULL, len);
	put4(pick(20) ? DEMO_VERSION : 60 + pick(20));
	put4(pick(30) ? 0 : 1 + pick(5));
	put4(pick(30) ? 0 : 1 + pick(5));
	n = pick(6) ? 1 + pick(12) : 0;
	while (n--) {
		byte first = !pick(4) ? pick(60) : pick(20) ? 75 + pick(180) : 60 + pick(15);
		len = pick(12) ? 1 + pick(300) : pick(3) ? MAX_MSGLEN - pick(2) : 1;
		put4(pick(100000));
		if (!pick(40)) { static const int odd[] = { -2, 0, INT_MIN, MAX_MSGLEN + 1, INT_MAX, -1000 }; put4(odd[pick(6)]); } else put4(len);
		content[f][fl] = first;
		for (i = 1; i < len && i < 64; i++) content[f][fl + i] = rnd();
		put(NULL, len);
		put4(pick(40) ? len : len + pick(3) - 1);
	}
	if (pick(5)) { put4(-1); put4(-1); }
	length[f] = fl;
	if (!pick(4)) length[f] = pick(3) ? pick(fl) : pick(fl < 60 ? fl : 60);
}
/* what's in a demo, for the marks: the C's own checks say nothing */
static void describe(int f) {
	int p = 0, v, n;
	side = 0;
	#define GET4 { if (p + 4 > length[f]) { mark("cut short"); return; } memcpy(&v, content[f] + p, 4); p += 4; }
	GET4
	if (v < 0) { mark("header length below"); return; }
	if (v > 8192) { mark("header too long"); return; }
	p += v; GET4 if (v != DEMO_VERSION) return;
	GET4 GET4
	for (;;) {
		GET4 GET4
		if (v == -1) { mark("played to the end"); return; }
		if (v < 0) { mark("wrong length below"); return; }
		if (!v || v > MAX_MSGLEN) return;
		if (content[f][p] < 60) return;
		n = v; p += v; GET4
		if (v != n) { mark("lengths differ"); return; }
	}
}

static int at;
static void cs(int i, const char *s) {
	int n = strlen(s) + 1;
	if (at + n > MAX_GAMESTATE_CHARS) return;
	cl.gameState.stringOffsets[i] = at;
	memcpy(cl.gameState.stringData + at, s, n);
	at += n;
}
static void make_level(void) {
	char info[1200], w[400];
	int i, n;
	memset(&cl, 0, sizeof(cl));
	at = 1;
	info[0] = 0;
	if (pick(10)) sprintf(info + strlen(info), "\\g_gametype\\%d", pick(14) - 1);
	if (pick(10)) { word(w, pick(5) ? 1 + pick(20) : 100 + pick(200)); for (i = 0; w[i]; i++) if (w[i] == '\\') w[i] = '/'; sprintf(info + strlen(info), "\\mapname\\%s", w[0] ? w : "m"); }
	if (pick(10)) sprintf(info + strlen(info), "\\g_modversion\\4.%d.%d", pick(4), pick(9));
	if (pick(12)) cs(CS_SERVERINFO, info);
	for (n = pick(20); n > 0; n--) { word(w, pick(60)); cs(1 + pick(MAX_CONFIGSTRINGS - 1), w); }
	if (!pick(4)) { word(w, 9); cs(MAX_CONFIGSTRINGS - 1, w); }
	for (n = pick(10); n > 0; n--) { i = pick(MAX_GENTITIES); cl.entityBaselines[i].number = i; cl.entityBaselines[i].eType = rnd(); }
	if (!pick(4)) cl.entityBaselines[MAX_GENTITIES - 1].number = MAX_GENTITIES - 1;
	memcpy(&ref_cl, &cl, sizeof(cl));
}

static int differs(int whole, char *why, int whylen) {
	int s, i, n;
	for (s = 0; s < 2; s++) if (bad[s][0]) { snprintf(why, whylen, "%s: %s", s ? "the Zig" : "the C", bad[s]); return 1; }
	if (trace[0] != trace[1]) { snprintf(why, whylen, "the calls differ"); return 1; }
	if (memcmp(&clc, &ref_clc, sizeof(clc))) {
		for (n = 0; ((byte *)&clc)[n] == ((byte *)&ref_clc)[n]; n++) ;
		snprintf(why, whylen, "clc differs at byte %d", n);
		return 1;
	}
	if (cls.state != ref_cls.state || cls.keyCatchers != ref_cls.keyCatchers || strcmp(cls.servername, ref_cls.servername)) { snprintf(why, whylen, "cls differs"); return 1; }
	if (strcmp(nextdemo[0], nextdemo[1])) { snprintf(why, whylen, "nextdemo differs"); return 1; }
	/* nothing left open but what clc has */
	for (s = 0; s < 2; s++) {
		for (n = writing[s], i = 0; i < NFILES; i++) n += is_open[s][i];
		if (n != !!(s ? clc.demofile : ref_clc.demofile)) { snprintf(why, whylen, "%s left %d files open", s ? "the Zig" : "the C", n); return 1; }
	}
	if (whole && (memcmp(&cls, &ref_cls, sizeof(cls)) || memcmp(&cl, &ref_cl, sizeof(cl)))) { snprintf(why, whylen, "cls or cl differs"); return 1; }
	return 0;
}

int demo_run(unsigned seed, int nops, int verb, char *why, int whylen) {
	static const int weights[NOPS] = { 18, 6, 12, 24, 22, 1, 5 };
	int o, i, j, total = 0;
	verbose = verb;
	rng = seed;
	for (i = 0; i < NOPS; i++) total += weights[i];
	memset(&cl, 0, sizeof(cl)); memset(&ref_cl, 0, sizeof(cl));
	memset(&cls, 0, sizeof(cls)); memset(&ref_cls, 0, sizeof(cls));
	memset(&clc, 0, sizeof(clc)); memset(&ref_clc, 0, sizeof(clc));
	memset(is_open, 0, sizeof(is_open)); memset(writing, 0, sizeof(writing));
	memset(bad, 0, sizeof(bad)); memset(nextdemo, 0, sizeof(nextdemo));
	trace[0] = trace[1] = 0;
	for (o = 0; o < nops; o++) {
		int op;
		static char name[MAX_OSPATH + 200];
		for (op = 0, j = pick(total); j >= weights[op]; op++) j -= weights[op];
		now_ms = pick(8) ? pick(1000000) : 0;
		cls.realtime += pick(100);
		cls.keyCatchers = pick(16);
		cl_timedemo = pick(20) ? &cv_timedemo : NULL;
		cv_timedemo.integer = !pick(3);
		if (pick(4)) { clc.timeDemoStart = now_ms - (pick(6) ? pick(60000) : pick(3)); clc.timeDemoFrames = pick(5000); }
		if (clc.timeDemoStart >= now_ms && cl_timedemo && cv_timedemo.integer) { side = 0; mark("no time for"); }
		clc.serverMessageSequence = pick(100) ? pick(1000000) : INT_MIN;
		clc.reliableSequence = pick(1000); clc.serverCommandSequence = pick(1000);
		clc.clientNum = pick(64); clc.checksumFeed = rnd();
		record_sp = pick(4) ? 0 : pick(2) ? 1 : 0.25f;
		op_exists = pick(3) ? 0 : 1 + pick(12);
		op_open_fails = pick(6) ? 0 : 1 + pick(2);
		op_write_fails = !pick(12);
		op_time.tm_year = 100 + pick(40); op_time.tm_mon = pick(12); op_time.tm_mday = 1 + pick(31);
		word(player, pick(8) ? pick(20) : 40 + pick(23));
		for (i = 0; i < NFILES; i++) if (!is_open[0][i] && !pick(2)) { make_demo(i); describe(i); }
		if (op == OP_RECORD) {
			if (!pick(2) || !cl.gameState.stringOffsets[CS_SERVERINFO]) make_level();
			if (!clc.demofile && pick(10)) { cls.state = CA_ACTIVE; clc.demoplaying = qfalse; }
		} else if (op == OP_STOP && !pick(3)) ;
		else if (!pick(6)) cls.state = pick(CA_CINEMATIC + 1);
		if (op == OP_READ && !clc.demorecording && !pick(6) && clc.demofile) cls.state = CA_ACTIVE;
		nextdemo[0][0] = nextdemo[1][0] = 0;
		if (!pick(3)) {
			demo_name(name);
			snprintf(nextdemo[0], sizeof(nextdemo[0]), pick(4) ? "demo %s" : "vstr %s", name);
			if (!pick(8)) { int n = pick(2) ? 1030 : 1; memset(nextdemo[0], 'n', n); nextdemo[0][n] = 0; }
			strcpy(nextdemo[1], nextdemo[0]);
		}
		demo_name(name);
		for (i = 0; i < 2; i++) {
			nargs[i] = 2;
			strcpy(args[i][0], "demo"); strcpy(args[i][1], name); strcpy(args[i][2], "more");
		}
		if (!pick(12)) nargs[0] = nargs[1] = pick(2) ? 1 : 3;
		packet_len = pick(10) ? 4 + pick(400) : MAX_MSGLEN;
		op_header = pick(5) ? 4 : pick(packet_len < 40 ? packet_len : 40);
		for (i = 0; i < 64; i++) packet[pick(packet_len)] = rnd();
		if (op == OP_WRITE && !clc.demorecording) op = OP_READ; /* as in CL_PacketEvent */
		if (op == OP_READ && clc.demorecording) op = OP_WRITE; /* and CL_SetCGameTime */
		memcpy(&ref_clc, &clc, sizeof(clc));
		ref_cls.realtime = cls.realtime; ref_cls.keyCatchers = cls.keyCatchers; ref_cls.state = cls.state;
		if (verbose >= 2) fprintf(stderr, "op %d: %d\n", o, op);
		for (side = 0; side < 2; side++) run_op(op);
		side = 0;
		demo_stats[0]++;
		if (differs(o % 16 == 15 || verbose >= 2 || o == nops - 1, why, whylen)) { char w[300]; Q_strncpyz(w, why, sizeof(w)); snprintf(why, whylen, "op %d: %s", op, w); return o + 1; }
	}
	return 0;
}

const char *demo_unmarked(void) {
	static char b[4096];
	int i;
	b[0] = 0;
	for (i = 0; i < NMARKS; i++) if (!mark_hits[i]) {
		if (b[0]) Q_strcat(b, sizeof(b), "\", \"");
		Q_strcat(b, sizeof(b), marks[i]);
	}
	return b[0] ? b : NULL;
}
