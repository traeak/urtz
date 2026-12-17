/* Stubs and the scenario driver for src/client/input_test.zig: the client
 * state for both sides (cl, clc, cls for the Zig, ref_* for the C), the
 * cvars a side (cl_main.c's and cl_input.c's, behind pointers each side
 * has its own of), the engine calls cl_input.c makes (each traced into
 * the calling side's digest; the packet it hands CL_Netchan_Transmit
 * hashed up to its size), and the random operations both sides run: the
 * key commands by name with their key and time arguments, mouse and
 * joystick events, frames of usercmds and packets, and the client's state
 * and cvars changing under them.  The messages are written by the
 * engine's own MSG_* (src/net/msg_c.zig), the same for both sides. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <stddef.h>
#include <math.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include "../code/client/client.h"

clientActive_t cl, ref_cl;
clientConnection_t clc, ref_clc;
clientStatic_t cls, ref_cls;
vm_t *uivm, *cgvm;
int com_frameTime;
int anykeydown;
static cvar_t shownet; /* 0: the MSG_* code prints nothing */
cvar_t *cl_shownet = &shownet;

/* the C's (test/input_ref.c); the Zig's (src/client/input.zig) are
   client.h's names */
extern kbutton_t ref_in_left;
extern kbutton_t ref_in_right;
extern kbutton_t ref_in_forward;
extern kbutton_t ref_in_back;
extern kbutton_t ref_in_lookup;
extern kbutton_t ref_in_lookdown;
extern kbutton_t ref_in_moveleft;
extern kbutton_t ref_in_moveright;
extern kbutton_t ref_in_strafe;
extern kbutton_t ref_in_speed;
extern kbutton_t ref_in_up;
extern kbutton_t ref_in_down;
extern kbutton_t in_left, in_right, in_forward, in_back, in_lookup, in_lookdown, in_moveleft, in_moveright, in_strafe, in_speed, in_up, in_down;
extern kbutton_t ref_in_buttons[16], in_buttons[16];
extern qboolean ref_in_mlooking, in_mlooking;
extern unsigned ref_frame_msec, frame_msec;
extern int ref_old_com_frameTime, old_com_frameTime;
void ref_CL_InitInput(void);
void ref_CL_SendCmd(void);
void ref_CL_WritePacket(void);
void ref_CL_MouseEvent(int dx, int dy, int time);
void ref_CL_JoystickEvent(int axis, int value, int time);
float ref_CL_KeyState(kbutton_t *key);
void ref_IN_CenterView(void);

/* the cvars: cl_input.c's own (the C's and the Zig's) and the rest
   (defined here, a set a side) */
extern cvar_t *ref_cl_upspeed, *cl_upspeed;
extern cvar_t *ref_cl_forwardspeed, *cl_forwardspeed;
extern cvar_t *ref_cl_sidespeed, *cl_sidespeed;
extern cvar_t *ref_cl_yawspeed, *cl_yawspeed;
extern cvar_t *ref_cl_pitchspeed, *cl_pitchspeed;
extern cvar_t *ref_cl_run, *cl_run;
extern cvar_t *ref_cl_anglespeedkey, *cl_anglespeedkey;
cvar_t *ref_cl_nodelta, *cl_nodelta;
cvar_t *ref_cl_debugMove, *cl_debugMove;
cvar_t *ref_cl_freelook, *cl_freelook;
cvar_t *ref_m_filter, *m_filter;
cvar_t *ref_cl_mouseAccel, *cl_mouseAccel;
cvar_t *ref_cl_mouseAccelStyle, *cl_mouseAccelStyle;
cvar_t *ref_cl_mouseAccelOffset, *cl_mouseAccelOffset;
cvar_t *ref_cl_sensitivity, *cl_sensitivity;
cvar_t *ref_cl_showMouseRate, *cl_showMouseRate;
cvar_t *ref_m_side, *m_side;
cvar_t *ref_m_yaw, *m_yaw;
cvar_t *ref_m_pitch, *m_pitch;
cvar_t *ref_m_forward, *m_forward;
cvar_t *ref_cl_lanForcePackets, *cl_lanForcePackets;
cvar_t *ref_cl_maxpackets, *cl_maxpackets;
cvar_t *ref_cl_packetdup, *cl_packetdup;
cvar_t *ref_cl_showSend, *cl_showSend;
cvar_t *ref_com_sv_running, *com_sv_running;
cvar_t *ref_sv_paused, *sv_paused;
cvar_t *ref_cl_paused, *cl_paused;
static const struct { const char *name, *def; cvar_t **p[2]; } cvdef[] = {
	{ "cl_upspeed", "400", { &ref_cl_upspeed, &cl_upspeed } },
	{ "cl_forwardspeed", "200", { &ref_cl_forwardspeed, &cl_forwardspeed } },
	{ "cl_sidespeed", "200", { &ref_cl_sidespeed, &cl_sidespeed } },
	{ "cl_yawspeed", "140", { &ref_cl_yawspeed, &cl_yawspeed } },
	{ "cl_pitchspeed", "140", { &ref_cl_pitchspeed, &cl_pitchspeed } },
	{ "cl_run", "1", { &ref_cl_run, &cl_run } },
	{ "cl_anglespeedkey", "1.5", { &ref_cl_anglespeedkey, &cl_anglespeedkey } },
	{ "cl_nodelta", "0", { &ref_cl_nodelta, &cl_nodelta } },
	{ "cl_debugMove", "0", { &ref_cl_debugMove, &cl_debugMove } },
	{ "cl_freelook", "1", { &ref_cl_freelook, &cl_freelook } },
	{ "m_filter", "0", { &ref_m_filter, &m_filter } },
	{ "cl_mouseAccel", "0", { &ref_cl_mouseAccel, &cl_mouseAccel } },
	{ "cl_mouseAccelStyle", "0", { &ref_cl_mouseAccelStyle, &cl_mouseAccelStyle } },
	{ "cl_mouseAccelOffset", "5", { &ref_cl_mouseAccelOffset, &cl_mouseAccelOffset } },
	{ "cl_sensitivity", "5", { &ref_cl_sensitivity, &cl_sensitivity } },
	{ "cl_showMouseRate", "0", { &ref_cl_showMouseRate, &cl_showMouseRate } },
	{ "m_side", "0.25", { &ref_m_side, &m_side } },
	{ "m_yaw", "0.022", { &ref_m_yaw, &m_yaw } },
	{ "m_pitch", "0.022", { &ref_m_pitch, &m_pitch } },
	{ "m_forward", "0.25", { &ref_m_forward, &m_forward } },
	{ "cl_lanForcePackets", "0", { &ref_cl_lanForcePackets, &cl_lanForcePackets } },
	{ "cl_maxpackets", "30", { &ref_cl_maxpackets, &cl_maxpackets } },
	{ "cl_packetdup", "1", { &ref_cl_packetdup, &cl_packetdup } },
	{ "cl_showSend", "0", { &ref_cl_showSend, &cl_showSend } },
	{ "com_sv_running", "0", { &ref_com_sv_running, &com_sv_running } },
	{ "sv_paused", "0", { &ref_sv_paused, &sv_paused } },
	{ "cl_paused", "0", { &ref_cl_paused, &cl_paused } },
};
#define NCV ((int)(sizeof(cvdef) / sizeof(cvdef[0])))

static int side; /* 0: the C, 1: the Zig */
int input_stats[16];
static int verbose;
#define CL (side ? &cl : &ref_cl)
#define CLC (side ? &clc : &ref_clc)
#define CLS (side ? &cls : &ref_cls)

/* the buttons a side, in one list: the twelve, then in_buttons */
static kbutton_t *button(int s, int i) {
	static kbutton_t *const b[2][12] = {
		{ &ref_in_left, &ref_in_right, &ref_in_forward, &ref_in_back, &ref_in_lookup, &ref_in_lookdown, &ref_in_moveleft, &ref_in_moveright, &ref_in_strafe, &ref_in_speed, &ref_in_up, &ref_in_down },
		{ &in_left, &in_right, &in_forward, &in_back, &in_lookup, &in_lookdown, &in_moveleft, &in_moveright, &in_strafe, &in_speed, &in_up, &in_down },
	};
	if (i < 12) return b[s][i];
	return s ? &in_buttons[i - 12] : &ref_in_buttons[i - 12];
}
#define NBUTTONS 28

/* ---- the digest ------------------------------------------------------- */

static unsigned long long trace[2];
static void th(const void *p, size_t n) {
	const unsigned char *b = p;
	unsigned long long h = trace[side];
	size_t i;
	for (i = 0; i < n; i++) { h ^= b[i]; h *= 0x100000001b3ULL; }
	trace[side] = h;
}
static void ts(const char *s) { th(s, strlen(s) + 1); }
/* what the C's calls and prints must have included somewhere: the paths */
static const char *marks[] = {
	"Three keys down for a button", "bad axis", "P rate: ", "P ratex: ", "P (", "P . ", "MAX_PACKET_USERCMDS",
	"Cvar_Set cl_maxpackets 15", "Cvar_Set cl_maxpackets 125", "Cvar_Set cl_packetdup 0", "Cvar_Set cl_packetdup 5",
	"SCR_DebugGraph", "WARNING: #462", "TransmitNextFragment", "Sys_IsLANAddress 1", "Sys_IsLANAddress 0",
	"VM_Call ui ", "VM_Call cgame ", "Com_HashKey", "Cvar_Get cl_nodelta", "Cvar_Get cl_debugMove",
	"Transmit 1 ",
};
#define NMARKS ((int)(sizeof(marks) / sizeof(marks[0])))
static int mark_hits[NMARKS];
static void tf(const char *fmt, ...) {
	char b[9000];
	va_list ap;
	int i;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	ts(b);
	if (!side) for (i = 0; i < NMARKS; i++) if (strstr(b, marks[i])) mark_hits[i]++;
	if (verbose >= 2) fprintf(stderr, "  [%s] %s", side ? "zig" : "C", b);
}

static jmp_buf env;
static char errmsg[2][1024];
static int errs[2];

void QDECL Com_Error(int level, const char *fmt, ...) {
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(errmsg[side], sizeof(errmsg[side]), fmt, ap);
	va_end(ap);
	errs[side] = 1 + level;
	tf("ERROR %d %s\n", level, errmsg[side]);
	longjmp(env, 1);
}
/* a NaN's sign is the compiler's choice (x86 hands back the first operand's
   NaN, and an add or multiply's operands go either way): one NaN, printed
   and kept */
static void nan_one(char *b) {
	char *p;
	while ((p = strstr(b, "-nan"))) memmove(p, p + 1, strlen(p));
}
static void nan_angles(vec3_t v) {
	int i;
	for (i = 0; i < 3; i++) if (v[i] != v[i]) v[i] = NAN;
}
void QDECL Com_Printf(const char *fmt, ...) {
	char b[9000];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	nan_one(b);
	tf("P %s", b);
}
void QDECL Com_DPrintf(const char *fmt, ...) {
	char b[9000];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	tf("D %s", b);
}

/* what the engine returns: the same on both sides while their calls are */
static int rv(void) { return (int)(trace[side] >> 23); }

/* ---- cvars ------------------------------------------------------------ */

static cvar_t cvs[2][64];
static char cvstr[2][64][64];
static int cv_index(const char *name) {
	int i;
	for (i = 0; i < NCV; i++) if (!Q_stricmp(cvdef[i].name, name)) return i;
	return -1;
}
static void cv_put(int s, int i, const char *value) {
	cvar_t *c = &cvs[s][i];
	Q_strncpyz(cvstr[s][i], value, sizeof(cvstr[s][i]));
	c->name = (char *)cvdef[i].name;
	c->string = cvstr[s][i];
	c->value = atof(cvstr[s][i]);
	c->integer = atoi(cvstr[s][i]);
	c->modificationCount++;
}
void Cvar_Set(const char *name, const char *value) {
	int i = cv_index(name);
	tf("Cvar_Set %s %s\n", name, value);
	if (i >= 0) cv_put(side, i, value);
}
cvar_t *Cvar_Get(const char *name, const char *value, int flags) {
	int i = cv_index(name);
	tf("Cvar_Get %s %s %d\n", name, value, flags);
	if (i < 0) Com_Error(ERR_FATAL, "Cvar_Get: no %s here", name);
	return &cvs[side][i];
}
static void cvars_reset(void) {
	int s, i;
	memset(cvs, 0, sizeof(cvs));
	for (s = 0; s < 2; s++)
		for (i = 0; i < NCV; i++) {
			cv_put(s, i, cvdef[i].def);
			*cvdef[i].p[s] = &cvs[s][i];
		}
}

/* ---- the command line the key commands read ------------------------- */

static int targc;
static char targv[3][64];
int Cmd_Argc(void) { return targc; }
char *Cmd_Argv(int arg) {
	if ((unsigned)arg >= (unsigned)targc) return "";
	return targv[arg];
}

/* the commands a side registered */
static struct { char name[32]; xcommand_t f; } cmds[2][96];
static int ncmds[2];
void Cmd_AddCommand(const char *name, xcommand_t f) {
	int i;
	tf("Cmd_AddCommand %s\n", name);
	for (i = 0; i < ncmds[side]; i++) if (!strcmp(cmds[side][i].name, name)) break;
	if (i == ncmds[side]) {
		if (i == 96) return;
		ncmds[side]++;
		Q_strncpyz(cmds[side][i].name, name, sizeof(cmds[side][i].name));
	}
	cmds[side][i].f = f;
}

/* ---- the rest of the engine ------------------------------------------ */

static vm_t *const fakeui = (vm_t *)&uivm, *const fakecg = (vm_t *)&cgvm;
intptr_t QDECL VM_Call(vm_t *vm, int callnum, ...) {
	va_list ap;
	int a, b;
	va_start(ap, callnum);
	a = va_arg(ap, int);
	b = va_arg(ap, int);
	va_end(ap);
	tf("VM_Call %s %d %d %d\n", vm == fakeui ? "ui" : vm == fakecg ? "cgame" : vm ? "?" : "NULL", callnum, a, b);
	return rv();
}
void SCR_DebugGraph(float value, int color) {
	tf("SCR_DebugGraph %.9g %d\n", value, color);
	th(&value, sizeof(value));
}
qboolean Sys_IsLANAddress(netadr_t adr) {
	int r = rv() & 1;
	/* (the fields: a copy's padding is whatever the caller had there) */
	th(&adr.type, sizeof(adr.type));
	th(adr.ip, sizeof(adr.ip));
	th(&adr.port, sizeof(adr.port));
	tf("Sys_IsLANAddress %d\n", r);
	return r;
}
int Com_HashKey(char *string, int maxlen) {
	int hash = 0, i;
	tf("Com_HashKey %.*s %d\n", maxlen, string, maxlen);
	for (i = 0; i < maxlen && string[i] != '\0'; i++) hash += string[i] * (119 + i);
	return hash ^ (hash >> 10) ^ (hash >> 20);
}
static int packets[2];
void CL_Netchan_Transmit(netchan_t *chan, msg_t *msg) {
	tf("Transmit %d %d %d %d %d %d\n", chan == &CLC->netchan, msg->cursize, msg->bit, msg->overflowed, msg->oob, msg->maxsize);
	if (msg->cursize > 0 && msg->cursize <= msg->maxsize) {
		/* a bitstream's bytes up to its bit: cursize can count a byte past
		   it, still what the stack had */
		int whole = msg->oob ? msg->cursize : msg->bit >> 3;
		if (whole > msg->cursize) whole = msg->cursize;
		th(msg->data, whole);
		if (!msg->oob && (msg->bit & 7) && whole < msg->cursize) {
			byte last = msg->data[whole] & ((1 << (msg->bit & 7)) - 1);
			th(&last, 1);
		}
	}
	if (verbose >= 3) {
		int i;
		for (i = 0; i < msg->cursize && i < msg->maxsize; i++) fprintf(stderr, "%02x", msg->data[i]);
		fprintf(stderr, "\n");
		for (i = 0; i < 3; i++) fprintf(stderr, "  cmd %d: %d %d %d %d %d %d %d %d\n", i, CL->cmds[(CL->cmdNumber - i) & CMD_MASK].serverTime,
			CL->cmds[(CL->cmdNumber - i) & CMD_MASK].angles[0], CL->cmds[(CL->cmdNumber - i) & CMD_MASK].angles[1], CL->cmds[(CL->cmdNumber - i) & CMD_MASK].angles[2],
			CL->cmds[(CL->cmdNumber - i) & CMD_MASK].buttons, CL->cmds[(CL->cmdNumber - i) & CMD_MASK].forwardmove, CL->cmds[(CL->cmdNumber - i) & CMD_MASK].rightmove,
			CL->cmds[(CL->cmdNumber - i) & CMD_MASK].weapon);
	}
	packets[side]++;
	chan->outgoingSequence++;
	/* now and then a packet in fragments */
	chan->unsentFragments = (rv() & 15) == 0 ? 1 + ((rv() >> 4) & 1) : 0;
}
void CL_Netchan_TransmitNextFragment(netchan_t *chan) {
	tf("TransmitNextFragment %d %d\n", chan == &CLC->netchan, chan->unsentFragments);
	if (chan->unsentFragments > 0) chan->unsentFragments--;
}

/* ---- the random operations ------------------------------------------- */

static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int pick(int n) { return (int)(rnd() % (unsigned)n); }
static int gint(void) {
	switch (pick(8)) {
	case 0: return pick(11) - 5;
	case 1: case 2: return pick(2001) - 1000;
	case 3: return (int)rnd();
	case 4: return pick(2) ? 0x7fffffff - pick(4) : (int)0x80000000 + pick(4);
	default: return pick(100);
	}
}
static float gfloat(void) {
	switch (pick(12)) {
	case 0: return 0;
	case 1: return NAN;
	case 2: return pick(2) ? INFINITY : -INFINITY;
	case 3: return (pick(2) ? 1 : -1) * 3e9f * (1 + pick(1000));
	case 4: return (float)gint();
	default: return (pick(20001) - 10000) / 37.0f;
	}
}
static const char *cvar_values[] = { "0", "1", "2", "3", "-1", "0.5", "5", "14", "15", "16", "125", "126", "200", "6", "1e30", "-1e30", "nan", "inf", "0.022", "0.25", "abc", "" };

enum { OP_INIT, OP_CMD, OP_MOUSE, OP_JOY, OP_SEND, OP_WRITE, OP_KEYSTATE, OP_CENTER, OP_STATE, OP_CVAR, OP_MOUSECFG, NOPS };
static const char *opname[] = { "init", "command", "mouse", "joystick", "send", "write", "keystate", "centerview", "state", "cvar", "mouse cvars" };

/* the mouse's cvars together, so every style meets every sign of its
   acceleration and offset */
static void mouse_config(void) {
	static const char *const style[] = { "0", "1", "2" };
	static const char *const accel[] = { "0", "-1", "-0.5", "0.5", "1", "2", "nan" };
	static const char *const offset[] = { "5", "0", "-2", "0.1", "1e30" };
	static const char *const sens[] = { "5", "1", "-1", "0.5", "0" };
	const char *v[6];
	const char *names[6] = { "cl_mouseAccelStyle", "cl_mouseAccel", "cl_mouseAccelOffset", "cl_sensitivity", "m_filter", "cl_showMouseRate" };
	int s, i;
	v[0] = style[pick(3)];
	v[1] = accel[pick(7)];
	v[2] = offset[pick(5)];
	v[3] = sens[pick(5)];
	v[4] = pick(3) ? "0" : "1";
	v[5] = pick(2) ? "0" : "1";
	for (i = 0; i < 6; i++)
		for (s = 0; s < 2; s++) cv_put(s, cv_index(names[i]), v[i]);
}
static int opkind, a1, a2, a3;
static const char *cmdname;
static long rets[2];

static const char *const cmdnames[] = {
	"centerview",
	"+moveup",
	"-moveup",
	"+movedown",
	"-movedown",
	"+left",
	"-left",
	"+right",
	"-right",
	"+forward",
	"-forward",
	"+back",
	"-back",
	"+lookup",
	"-lookup",
	"+lookdown",
	"-lookdown",
	"+strafe",
	"-strafe",
	"+moveleft",
	"-moveleft",
	"+moveright",
	"-moveright",
	"+speed",
	"-speed",
	"+attack",
	"-attack",
	"+button0",
	"-button0",
	"+button1",
	"-button1",
	"+button2",
	"-button2",
	"+button3",
	"-button3",
	"+button4",
	"-button4",
	"+button5",
	"-button5",
	"+button6",
	"-button6",
	"+button7",
	"-button7",
	"+button8",
	"-button8",
	"+button9",
	"-button9",
	"+button10",
	"-button10",
	"+button11",
	"-button11",
	"+button12",
	"-button12",
	"+button13",
	"-button13",
	"+button14",
	"-button14",
	"+mlook",
	"-mlook",
	"+button15", "-button15", "+nothing",
};
#define NCMDNAMES ((int)(sizeof(cmdnames) / sizeof(cmdnames[0])))

/* a key's number: a few, so they match and pile up */
static void gkey(char *b) {
	switch (pick(6)) {
	case 0: strcpy(b, "0"); break;
	case 1: sprintf(b, "%d", gint()); break;
	case 2: strcpy(b, "x"); break;
	default: sprintf(b, "%d", 1 + pick(4)); break;
	}
}

static void state_change(void) {
	int f = pick(30), v = gint(), k = pick(64), s;
	float fv = gfloat();
	char str[64];
	sprintf(str, "cmd%d %d", pick(1000), gint());
	if (!pick(8)) str[0] = 0;
	a1 = f;
	for (s = 0; s < 2; s++) {
		clientActive_t *a = s ? &cl : &ref_cl;
		clientConnection_t *n = s ? &clc : &ref_clc;
		clientStatic_t *t = s ? &cls : &ref_cls;
		switch (f) {
		case 0: t->state = (connstate_t)(k % (CA_CINEMATIC + 1)); break;
		case 1: t->state = k & 1 ? CA_ACTIVE : CA_PRIMED; break;
		case 2: t->keyCatchers = k & 1 ? 0 : k & (KEYCATCH_CONSOLE | KEYCATCH_UI | KEYCATCH_MESSAGE | KEYCATCH_CGAME | KEYCATCH_RADIO); break;
		case 3: t->frametime = k & 1 ? v : k; break;
		case 4: t->realtime += k & 1 ? v : k * 7; break;
		case 5: n->demoplaying = (k & 7) == 0; n->demowaiting = (k & 6) == 0; break;
		case 6: strcpy(n->downloadTempName, k & 3 ? "" : "maps/x.pk3.tmp"); break;
		case 7: n->netchan.remoteAddress.type = k & 3 ? NA_IP : k & 4 ? NA_LOOPBACK : NA_BOT; n->netchan.remoteAddress.ip[0] = (byte)v; break;
		case 8: n->netchan.outgoingSequence = k & 1 ? v : n->netchan.outgoingSequence + k; break;
		case 9: /* the server's parsing keeps the acknowledge within MAX_RELIABLE_COMMANDS */
			n->reliableSequence = (k & 1 ? v : n->reliableSequence + (k & 7)) & 0x3fffffff;
			n->reliableAcknowledge = n->reliableSequence - (k & 2 ? (k >> 2) % (MAX_RELIABLE_COMMANDS + 1) : -(k >> 3));
			break;
		case 10: Q_strncpyz(n->reliableCommands[k & (MAX_RELIABLE_COMMANDS - 1)], str, MAX_STRING_CHARS); break;
		case 11: Q_strncpyz(n->serverCommands[k & (MAX_RELIABLE_COMMANDS - 1)], str, MAX_STRING_CHARS); break;
		case 12: n->serverMessageSequence = k & 1 ? v : a->snap.messageNum; n->checksumFeed = v ^ k; break;
		case 13: n->serverCommandSequence = k & 1 ? v : k; break;
		case 14: n->lastPacketSentTime = k & 1 ? t->realtime - k * 20 : v; break;
		case 15: a->snap.valid = (k & 3) != 0; a->snap.messageNum = k & 4 ? n->serverMessageSequence : v; break;
		case 16: a->snap.ps.delta_angles[k % 3] = k & 1 ? v : (v & 65535); break;
		case 17: a->serverTime = v; a->serverId = v ^ 0x55; break;
		case 18: a->cgameUserCmdValue = v; break;
		case 19: a->cgameSensitivity = k & 3 ? (k & 7) / 4.0f : fv; break;
		case 20: a->viewangles[k % 3] = k & 4 ? fv : (k - 32) * 1.5f; break;
		case 21: a->cmdNumber = k & 1 ? v : a->cmdNumber + k; break;
		case 22: a->outPackets[k & PACKET_MASK].p_cmdNumber = k & 1 ? a->cmdNumber - (v & 63) : v;
			a->outPackets[k & PACKET_MASK].p_realtime = k & 2 ? t->realtime - (v & 127) : v; break;
		case 23: a->mouseDx[k & 1] = v; a->mouseDy[k & 1] = v ^ k; break;
		case 24: a->mouseIndex = k & 1; break;
		case 25: if (!s) { anykeydown = k & 1; com_frameTime += k & 2 ? v : k; } break;
		case 26: a->joystickAxis[k % MAX_JOYSTICK_AXIS] = k & 1 ? v : k - 32; break;
		case 27: n->netchan.unsentFragments = 0; t->state = CA_ACTIVE; n->demoplaying = 0; break;
		default: /* a packet's worth of usercmds ago */
			a->outPackets[(n->netchan.outgoingSequence - 1 - (k & 7)) & PACKET_MASK].p_cmdNumber = a->cmdNumber - (k >> 1);
			a->outPackets[(n->netchan.outgoingSequence - 1) & PACKET_MASK].p_realtime = t->realtime - (v & 127);
			break;
		}
	}
}

static void gen_op(void) {
	int r = pick(100);
	a1 = a2 = a3 = 0;
	cmdname = NULL;
	if (r < 2) opkind = OP_INIT;
	else if (r < 30) opkind = OP_CMD;
	else if (r < 40) opkind = OP_MOUSE;
	else if (r < 45) opkind = OP_JOY;
	else if (r < 62) opkind = OP_SEND;
	else if (r < 66) opkind = OP_WRITE;
	else if (r < 70) opkind = OP_KEYSTATE;
	else if (r < 71) opkind = OP_CENTER;
	else if (r < 84) opkind = OP_STATE;
	else if (r < 87) opkind = OP_MOUSECFG;
	else opkind = OP_CVAR;
	switch (opkind) {
	case OP_CMD:
		cmdname = cmdnames[pick(NCMDNAMES)];
		targc = 1 + pick(3);
		strcpy(targv[0], cmdname);
		gkey(targv[1]);
		switch (pick(4)) {
		case 0: strcpy(targv[2], "0"); break;
		case 1: sprintf(targv[2], "%d", gint()); break;
		default: sprintf(targv[2], "%d", com_frameTime - pick(300)); break;
		}
		break;
	case OP_MOUSE:
		a1 = pick(3) ? pick(41) - 20 : gint();
		a2 = pick(3) ? pick(41) - 20 : gint();
		if (!pick(4)) { if (pick(2)) a1 = 0; else a2 = 0; }
		a3 = gint();
		break;
	case OP_JOY: a1 = pick(8) ? pick(MAX_JOYSTICK_AXIS) : gint(); a2 = pick(3) ? pick(257) - 128 : gint(); break;
	case OP_SEND:
		/* the frame's time: mostly a few msec, now and then none, a hitch, or
		   back in time */
		switch (pick(10)) {
		case 0: a1 = 0; break;
		case 1: a1 = 200 + pick(400); break;
		case 2: a1 = gint(); break;
		default: a1 = 1 + pick(40); break;
		}
		a2 = pick(4) ? a1 : gint();
		break;
	case OP_KEYSTATE: a1 = pick(NBUTTONS); break;
	case OP_CVAR: a1 = pick(NCV); a2 = pick(4) ? pick((int)(sizeof(cvar_values) / sizeof(cvar_values[0]))) : -1; a3 = gint(); break;
	default: break;
	}
}

static void run_cmd(void) {
	int i;
	for (i = 0; i < ncmds[side]; i++)
		if (!strcmp(cmds[side][i].name, cmdname)) {
			tf("run %s\n", cmdname);
			cmds[side][i].f();
			return;
		}
	tf("no command %s\n", cmdname);
}

static void run_op(void) {
	rets[side] = -12345;
	switch (opkind) {
	case OP_INIT: if (side) CL_InitInput(); else ref_CL_InitInput(); break;
	case OP_CMD: run_cmd(); break;
	case OP_MOUSE: if (side) CL_MouseEvent(a1, a2, a3); else ref_CL_MouseEvent(a1, a2, a3); break;
	case OP_JOY: if (side) CL_JoystickEvent(a1, a2, 0); else ref_CL_JoystickEvent(a1, a2, 0); break;
	case OP_SEND: if (side) CL_SendCmd(); else ref_CL_SendCmd(); break;
	case OP_WRITE: if (side) CL_WritePacket(); else ref_CL_WritePacket(); break;
	case OP_KEYSTATE: {
		float f = side ? CL_KeyState(button(1, a1)) : ref_CL_KeyState(button(0, a1));
		unsigned u;
		memcpy(&u, &f, 4);
		rets[side] = u;
		break;
	}
	case OP_CENTER: if (side) IN_CenterView(); else ref_IN_CenterView(); break;
	default: break;
	}
}

/* the field of cl a byte is in, of those this file touches */
static const char *cl_field(long d) {
	static char b[64];
#define F(f) if (d >= (long)offsetof(clientActive_t, f) && d < (long)(offsetof(clientActive_t, f) + sizeof(ref_cl.f))) { \
		snprintf(b, sizeof(b), "%s+%ld", #f, d - (long)offsetof(clientActive_t, f)); return b; }
	F(viewangles) F(cmds) F(mouseDx) F(mouseDy) F(mouseIndex) F(joystickAxis) F(cmdNumber) F(outPackets) F(snap)
#undef F
	return "?";
}

/* memcmp(a, b, n) != 0, a word at a time */
static int differs(const unsigned char *a, const unsigned char *b, size_t n) {
	size_t i = 0;
	while (i + 64 <= n) {
		unsigned long long x[8], y[8], d = 0;
		int k;
		memcpy(x, a + i, 64);
		memcpy(y, b + i, 64);
		for (k = 0; k < 8; k++) d |= x[k] ^ y[k];
		if (d) return 1;
		i += 64;
	}
	for (; i < n; i++) if (a[i] != b[i]) return 1;
	return 0;
}
static long diff_range(const void *x, const void *y, size_t off, size_t n) {
	const unsigned char *a = x, *b = y;
	size_t i;
	if (!differs(a + off, b + off, n)) return -1;
	for (i = off; i < off + n; i++) if (a[i] != b[i]) return (long)i;
	return -1;
}

static void state_reset(void) {
	int s, i;
	memset(&cl, 0, sizeof(cl)); memset(&ref_cl, 0, sizeof(ref_cl));
	memset(&clc, 0, sizeof(clc)); memset(&ref_clc, 0, sizeof(ref_clc));
	memset(&cls, 0, sizeof(cls)); memset(&ref_cls, 0, sizeof(ref_cls));
	for (s = 0; s < 2; s++) {
		for (i = 0; i < NBUTTONS; i++) memset(button(s, i), 0, sizeof(kbutton_t));
		ncmds[s] = 0;
	}
	ref_in_mlooking = in_mlooking = 0;
	ref_frame_msec = frame_msec = 0;
	ref_old_com_frameTime = old_com_frameTime = 0;
	cvars_reset();
	uivm = fakeui;
	cgvm = fakecg;
	com_frameTime = 1000 + pick(100000);
	anykeydown = 0;
	for (s = 0; s < 2; s++) {
		clientStatic_t *t = s ? &cls : &ref_cls;
		clientConnection_t *n = s ? &clc : &ref_clc;
		t->state = CA_ACTIVE;
		t->realtime = com_frameTime;
		t->frametime = 16;
		n->netchan.remoteAddress.type = NA_IP;
	}
	cl.cgameSensitivity = ref_cl.cgameSensitivity = 1;
}

int input_run(unsigned seed, int nops, int verb, char *why, int whylen) {
	int i, s, b;
	long d;
	rs = 0x853c49e6748fea9bULL ^ ((unsigned long long)seed << 17) ^ seed;
	rnd();
	verbose = verb;
	state_reset();
	for (i = 0; i < nops; i++) {
		int cmds_before = ref_cl.cmdNumber, packets_before = packets[0];
		if (i == 0) opkind = OP_INIT; else gen_op();
		/* changes made once, for both sides */
		if (opkind == OP_STATE) state_change();
		if (opkind == OP_CVAR) {
			char v[64];
			if (a2 < 0) sprintf(v, "%d", a3); else strcpy(v, cvar_values[a2]);
			for (s = 0; s < 2; s++) cv_put(s, a1, v);
		}
		if (opkind == OP_MOUSECFG) mouse_config();
		if (opkind == OP_SEND) { com_frameTime += a1; ref_cls.realtime += a2; cls.realtime += a2; }
		if (verbose >= 2) fprintf(stderr, " op %d %s %s %d %d %d\n", i, opname[opkind], cmdname ? cmdname : "", a1, a2, a3);
		for (s = 0; s < 2; s++) {
			side = s;
			trace[s] = 0xcbf29ce484222325ULL ^ (unsigned)i;
			errs[s] = 0;
			errmsg[s][0] = 0;
			if (!setjmp(env)) run_op();
		}
		nan_angles(ref_cl.viewangles);
		nan_angles(cl.viewangles);
		if (verbose >= 3) {
			unsigned x[3], y[3];
			memcpy(x, ref_cl.viewangles, 12);
			memcpy(y, cl.viewangles, 12);
			fprintf(stderr, "  angles C %08x %08x %08x, Zig %08x %08x %08x\n", x[0], x[1], x[2], y[0], y[1], y[2]);
		}
		input_stats[0]++;
		if (errs[0]) input_stats[1]++;
		if (ref_cl.cmdNumber != cmds_before) input_stats[2]++;
		if (packets[0] != packets_before) input_stats[3]++;
		if (opkind == OP_CMD) input_stats[4]++;

#define FAIL(...) do { snprintf(why, whylen, __VA_ARGS__); return i + 1; } while (0)
		if (errs[0] != errs[1] || strcmp(errmsg[0], errmsg[1]))
			FAIL("%s: error C %d \"%s\", Zig %d \"%s\"", opname[opkind], errs[0], errmsg[0], errs[1], errmsg[1]);
		if (trace[0] != trace[1]) FAIL("%s: the calls and prints differ (INPUT_VERBOSE=2 to see them)", opname[opkind]);
		if (rets[0] != rets[1]) FAIL("%s: returned %lx and %lx", opname[opkind], rets[0], rets[1]);
		if ((d = diff_range(&ref_cl, &cl, 0, sizeof(cl))) >= 0) {
			unsigned x[3], y[3];
			memcpy(x, ref_cl.viewangles, 12);
			memcpy(y, cl.viewangles, 12);
			FAIL("%s: cl differs at byte %ld (%s; angles C %08x %08x %08x, Zig %08x %08x %08x)", opname[opkind], d, cl_field(d), x[0], x[1], x[2], y[0], y[1], y[2]);
		}
		if ((d = diff_range(&ref_clc, &clc, 0, sizeof(clc))) >= 0) FAIL("%s: clc differs at byte %ld", opname[opkind], d);
		if ((d = diff_range(&ref_cls, &cls, 0, sizeof(cls))) >= 0) FAIL("%s: cls differs at byte %ld", opname[opkind], d);
		for (b = 0; b < NBUTTONS; b++)
			if (memcmp(button(0, b), button(1, b), sizeof(kbutton_t))) FAIL("%s: button %d differs", opname[opkind], b);
		if (ref_in_mlooking != in_mlooking) FAIL("%s: in_mlooking differs", opname[opkind]);
		if (ref_frame_msec != frame_msec) FAIL("%s: frame_msec %u and %u", opname[opkind], ref_frame_msec, frame_msec);
		if (ref_old_com_frameTime != old_com_frameTime) FAIL("%s: old_com_frameTime differs", opname[opkind]);
		for (b = 0; b < NCV; b++) {
			cvar_t *x = *cvdef[b].p[0], *y = *cvdef[b].p[1];
			if ((x ? x - cvs[0] : -1) != (y ? y - cvs[1] : -1)) FAIL("%s: %s points elsewhere", opname[opkind], cvdef[b].name);
			if (strcmp(cvstr[0][b], cvstr[1][b]) || cvs[0][b].integer != cvs[1][b].integer ||
				memcmp(&cvs[0][b].value, &cvs[1][b].value, 4) || cvs[0][b].modificationCount != cvs[1][b].modificationCount)
				FAIL("%s: cvar %s differs", opname[opkind], cvdef[b].name);
		}
		if (ncmds[0] != ncmds[1]) FAIL("%s: %d and %d commands", opname[opkind], ncmds[0], ncmds[1]);
		for (b = 0; b < ncmds[0]; b++) if (strcmp(cmds[0][b].name, cmds[1][b].name)) FAIL("%s: command %d differs", opname[opkind], b);
#undef FAIL
	}
	return 0;
}

/* the first path no scenario took, or NULL */
const char *input_unmarked(void) {
	int i;
	for (i = 0; i < NMARKS; i++) if (!mark_hits[i]) return marks[i];
	return NULL;
}
