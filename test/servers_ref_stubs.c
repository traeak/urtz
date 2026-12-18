/* Stubs and the scenario driver for src/client/servers_test.zig: the
 * engine's calls traced, a net of a few dozen addresses, and the random
 * operations both sides run. */
#include <limits.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include "../code/client/client.h"

clientStatic_t cls, ref_cls;
clientConnection_t clc, ref_clc;
static cvar_t mcv[2][CL_MAX_MASTER_SERVERS];
static char mname[CL_MAX_MASTER_SERVERS][16], mstring[2][CL_MAX_MASTER_SERVERS][64];
cvar_t *cl_masters[CL_MAX_MASTER_SERVERS], *ref_cl_masters[CL_MAX_MASTER_SERVERS];
static cvar_t cv_resend;
cvar_t *cl_serverStatusResendTime = &cv_resend;

void ref_CL_ServersResponsePacket(netadr_t from, msg_t *msg);
void ref_CL_CheckMasters(void);
void ref_CL_GlobalServers_f(void);
void ref_CL_ServerInfoPacket(netadr_t from, msg_t *msg);
void ref_CL_LocalServers_f(void);
int ref_CL_ServerStatus(char *a, char *s, int n);
void ref_CL_ServerStatusResponse(netadr_t from, msg_t *msg);
void ref_CL_ServerStatus_f(void);
void ref_CL_GetPing(int n, char *buf, int buflen, int *pingtime);
void ref_CL_GetPingInfo(int n, char *buf, int buflen);
void ref_CL_ClearPing(int n);
int ref_CL_GetPingQueueCount(void);
void ref_CL_Ping_f(void);
qboolean ref_CL_UpdateVisiblePings_f(int source);
void ref_CL_ShowIP_f(void);
qboolean ref_CL_CDKeyValidate(const char *key, const char *checksum);
void *ref_srv_pings(int *size), *ref_srv_statuses(int *size);
void ref_srv_reset(void), ref_srv_masters(byte *out);
int ref_srv_asked(netadr_t *adr);
void *zig_srv_pings(int *size), *zig_srv_statuses(int *size), *zig_srv_masters(int *size);

#define CALL(f, ...) (side ? f(__VA_ARGS__) : ref_##f(__VA_ARGS__))
static int side; /* 0: the C, 1: the Zig */
int srv_stats[8];
static int verbose;

static unsigned long long trace[2];
static void th(const void *p, size_t n) {
	const unsigned char *b = p;
	unsigned long long h = trace[side];
	size_t i;
	for (i = 0; i < n; i++) { h ^= b[i]; h *= 0x100000001b3ULL; }
	trace[side] = h;
}
static const char *marks[] = {
	"Ignoring a server list", "servers parsed", "Different protocol", "ping time", "MAX_OTHER_SERVERS hit", "Server settings",
	"Players:", "unknown", "Resolving", "Couldn't resolve", "did not answer", "No master server answered", "No master server to ask",
	"usage: globalservers", "Usage: ping", "You are not connected", "too short, require", "addresses full", "256 servers parsed",
	"a long reply", "status given", "pings full", "pings replaced", "key good", "key bad", "a server replaced", " demo", "Sys_ShowIP",
};
#define NMARKS ((int)(sizeof(marks) / sizeof(marks[0])))
static int mark_hits[NMARKS];
static void tr(const char *fmt, ...) {
	static char b[20000];
	va_list ap;
	int i;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	th(b, strlen(b) + 1);
	if (!side) for (i = 0; i < NMARKS; i++) if (!mark_hits[i] && strstr(b, marks[i])) mark_hits[i]++;
	if (verbose >= 3) fprintf(stderr, "  %d: %s\n", side, b);
}

static unsigned rng;
static unsigned rnd(void) { rng = rng * 1103515245u + 12345u; return (rng >> 8) & 0xffffff; }
static int pick(int n) { return n <= 0 ? 0 : (int)(rnd() % (unsigned)n); }

/* ---- the engine ------------------------------------------------------------ */
static jmp_buf errjmp;
static int now_ms, fs_restrict, max_ping;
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
int Com_Milliseconds(void) { return now_ms; }
void Sys_ShowIP(void) { tr("Sys_ShowIP"); }
static int nargs;
static char args[6][1200];
int Cmd_Argc(void) { return nargs; }
char *Cmd_Argv(int i) { return i < 0 || i >= nargs ? "" : args[i]; }
void Cvar_Set(const char *name, const char *value) {
	int i;
	tr("Cvar_Set %s %s", name, value);
	for (i = 0; i < CL_MAX_MASTER_SERVERS; i++) if (!strcmp(name, mname[i])) {
		Q_strncpyz(mstring[side][i], value, sizeof(mstring[side][i]));
		mcv[side][i].modified = qtrue;
	}
}
float Cvar_VariableValue(const char *name) { tr("Cvar_VariableValue %s", name); return fs_restrict; }
int Cvar_VariableIntegerValue(const char *name) { tr("Cvar_VariableIntegerValue %s", name); return max_ping; }

/* ---- the net ----------------------------------------------------------------- */
qboolean NET_CompareAdr(netadr_t a, netadr_t b) {
	if (a.type != b.type) return qfalse;
	if (a.type == NA_LOOPBACK) return qtrue;
	if (a.type == NA_IP) return !memcmp(a.ip, b.ip, 4) && a.port == b.port;
	return qfalse;
}
const char *NET_AdrToString(netadr_t a) {
	static char s[64];
	snprintf(s, sizeof(s), "%d/%d.%d.%d.%d:%d", a.type, a.ip[0], a.ip[1], a.ip[2], a.ip[3], a.port);
	return s;
}
qboolean NET_StringToAdr(const char *s, netadr_t *a) {
	int ip[4], port = 27960, n = sscanf(s, "%d.%d.%d.%d:%d", &ip[0], &ip[1], &ip[2], &ip[3], &port), i;
	tr("NET_StringToAdr %s", s);
	memset(a, 0, sizeof(*a));
	if (!strcmp(s, "localhost")) { a->type = NA_LOOPBACK; return qtrue; }
	if (n < 4) { a->type = NA_BAD; return qfalse; }
	a->type = NA_IP;
	for (i = 0; i < 4; i++) a->ip[i] = ip[i];
	a->port = BigShort((short)port);
	return qtrue;
}
void QDECL NET_OutOfBandPrint(netsrc_t sock, netadr_t adr, const char *fmt, ...) {
	char b[4096];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("NET_OutOfBandPrint %d %s %s", sock, NET_AdrToString(adr), b);
}
void NET_SendPacket(netsrc_t sock, int length, const void *data, netadr_t to) {
	tr("NET_SendPacket %d %d %s", sock, length, NET_AdrToString(to));
	th(data, length);
}
static char *readstring(msg_t *m, int line) {
	static char s[2][MAX_STRING_CHARS];
	int l = 0, ch;
	do {
		ch = m->readcount < m->cursize ? m->data[m->readcount++] : 0;
		if (!ch || (line && ch == '\n')) break;
		if (ch == '%') ch = '.';
		s[line][l++] = ch;
	} while (l < MAX_STRING_CHARS - 1);
	s[line][l] = 0;
	return s[line];
}
char *MSG_ReadString(msg_t *m) { return readstring(m, 0); }
char *MSG_ReadStringLine(msg_t *m) { return readstring(m, 1); }

/* ---- the operations ------------------------------------------------------------ */
enum {
	OP_LIST, OP_CHECK, OP_GLOBAL, OP_INFO, OP_LOCAL, OP_STATUS, OP_STATUSRESP, OP_STATUSCMD, OP_GETPING, OP_PINGINFO,
	OP_CLEAR, OP_COUNT, OP_PING, OP_VISIBLE, OP_SHOWIP, OP_KEY, NOPS
};
static byte packet[MAX_MSGLEN + 16];
static int packet_len, op_n, op_len, op_null;
static netadr_t op_from;
static char op_key[40], op_sum[8], out[2][9000];
static int out_time[2];

static int run_op(int op) {
	static byte data[MAX_MSGLEN + 16];
	msg_t m;
	char *o = out[side];
	memset(&m, 0, sizeof(m));
	memcpy(data, packet, sizeof(data));
	m.data = data; m.maxsize = MAX_MSGLEN; m.cursize = packet_len; m.readcount = 4;
	out_time[side] = -7;
	if (setjmp(errjmp)) return -1;
	switch (op) {
	case OP_LIST: CALL(CL_ServersResponsePacket, op_from, &m); return m.readcount;
	case OP_CHECK: CALL(CL_CheckMasters); break;
	case OP_GLOBAL: CALL(CL_GlobalServers_f); break;
	case OP_INFO: CALL(CL_ServerInfoPacket, op_from, &m); return m.readcount;
	case OP_LOCAL: CALL(CL_LocalServers_f); break;
	case OP_STATUS: return CALL(CL_ServerStatus, op_null & 1 ? NULL : args[1], op_null & 2 ? NULL : o, op_len);
	case OP_STATUSRESP: CALL(CL_ServerStatusResponse, op_from, &m); return m.readcount;
	case OP_STATUSCMD: CALL(CL_ServerStatus_f); break;
	case OP_GETPING: CALL(CL_GetPing, op_n, o, op_len ? op_len : 1, &out_time[side]); break;
	case OP_PINGINFO: CALL(CL_GetPingInfo, op_n, o, op_len); break;
	case OP_CLEAR: CALL(CL_ClearPing, op_n); break;
	case OP_COUNT: return CALL(CL_GetPingQueueCount);
	case OP_PING: CALL(CL_Ping_f); break;
	case OP_VISIBLE: return CALL(CL_UpdateVisiblePings_f, op_n);
	case OP_SHOWIP: CALL(CL_ShowIP_f); break;
	case OP_KEY: return CALL(CL_CDKeyValidate, op_key, op_null ? NULL : op_sum);
	}
	return 0;
}

static void address(char *to, int size) {
	int k = pick(60);
	if (k < 4) Q_strncpyz(to, "localhost", size);
	else if (k == 4) Q_strncpyz(to, "nowhere", size);
	else snprintf(to, size, "10.0.%d.%d:%d", pick(2), pick(12), 27960 + pick(2));
}
static netadr_t someone(void) {
	netadr_t a;
	char s[64];
	int t = side, v = verbose;
	unsigned long long h = trace[0];
	do address(s, sizeof(s)); while (s[0] == 'n');
	side = 0; verbose = 0;
	NET_StringToAdr(s, &a);
	side = t; verbose = v; trace[0] = h;
	if (!pick(25)) a.type = NA_BROADCAST;
	return a;
}
static void put(const void *p, int n) {
	if (packet_len + n > MAX_MSGLEN) n = MAX_MSGLEN - packet_len;
	memcpy(packet + packet_len, p, n);
	packet_len += n;
}
static void puts_(const char *s) { put(s, strlen(s)); }
static void junk(int n) { while (n-- > 0) { byte b = " abz%0719\\\\\"^-_"[pick(17)]; put(&b, 1); } }
static void words(int n) { while (n-- > 0) { byte b = " abcxyz%0719^-_"[pick(15)]; put(&b, 1); } }
static void infostring(int protocol) {
	static const char *keys[] = { "clients", "bots", "hostname", "mapname", "sv_maxclients", "game", "gametype", "nettype", "minping", "maxping", "punkbuster", "auth", "password", "modversion", "other" };
	char b[64];
	int i;
	if (protocol) { snprintf(b, sizeof(b), "\\protocol\\%d", pick(15) ? PROTOCOL_VERSION : 60 + pick(10)); puts_(b); }
	for (i = 0; i < 15; i++) if (pick(5)) {
		puts_("\\"); puts_(keys[i]); puts_("\\");
		if (pick(2)) { snprintf(b, sizeof(b), "%d", pick(300) - 20); puts_(b); } else words(pick(8) ? pick(40) : pick(300));
	}
}
static void make_packet(int op) {
	int i, n;
	packet_len = 0;
	puts_("\377\377\377\377");
	if (op == OP_LIST) {
		puts_("getserversResponse");
		n = !pick(6) ? 250 + pick(20) : pick(40);
		for (i = 0; i < n; i++) {
			byte e[7] = { '\\', 10, 0, (byte)pick(2), (byte)pick(12), 0x6d, (byte)(0x38 + pick(2)) };
			if (!pick(3)) e[1 + pick(6)] = (byte)rnd();
			if (!pick(60)) e[1 + pick(6)] = '\\';
			put(e, pick(80) ? 7 : pick(7));
		}
		if (pick(5)) puts_("\\EOT"); else if (pick(2)) puts_("\\");
		if (pick(3)) put("\0\0\0", 3);
		if (!pick(6)) puts_("\\abcdef\\ghijkl\\"); /* nothing more counts */
	} else if (op == OP_INFO) {
		if (!pick(20)) junk(pick(100)); else infostring(1);
		if (pick(8)) {
			put("", 1);
			n = pick(6);
			if (n == 0) words(1010 + pick(40)); else if (n < 5) words(pick(80));
			if (pick(2)) puts_("\n");
			if (pick(4)) put("", 1);
		}
	} else {
		if (!pick(25)) words(1000 + pick(60)); else if (pick(6)) infostring(0); else junk(pick(1200));
		if (pick(10)) puts_("\n");
		n = pick(5) ? pick(20) : 12 + pick(20);
		for (i = pick(8) ? 0 : 1; i < n; i++) {
			char b[64];
			if (pick(10)) { snprintf(b, sizeof(b), "%d %d \"", pick(100) - 10, pick(400)); puts_(b); words(n > 20 ? 600 : pick(30)); puts_("\"\n"); }
			else { junk(1 + pick(30)); puts_("\n"); }
		}
	}
	if (!pick(10)) packet_len = 4 + pick(packet_len - 3);
	/* what an earlier one left after it */
	memset(packet + packet_len, "E\\0O"[pick(4)], sizeof(packet) - packet_len);
}

/* an address copied from the stack brings along whatever was in the two
 * bytes after its port */
static void clean(netadr_t *a) { memset((byte *)&a->port + 2, 0, sizeof(*a) - offsetof(netadr_t, port) - 2); }
static void clean_all(int whole) {
	int i, s, n;
	for (s = 0; s < 2; s++) {
		clientStatic_t *k = s ? &cls : &ref_cls;
		ping_t *p = s ? zig_srv_pings(&n) : ref_srv_pings(&n);
		byte *t = s ? zig_srv_statuses(&n) : ref_srv_statuses(&n);
		for (i = 0; i < MAX_PINGREQUESTS; i++) clean(&p[i].adr);
		for (i = 0; i < MAX_SERVERSTATUSREQUESTS; i++) clean((netadr_t *)(t + i * (n / MAX_SERVERSTATUSREQUESTS) + BIG_INFO_STRING));
		for (i = 0; i < MAX_OTHER_SERVERS; i++) { clean(&k->localServers[i].adr); clean(&k->favoriteServers[i].adr); clean(&k->mplayerServers[i].adr); }
		for (i = 0; i < (whole ? MAX_GLOBAL_SERVERS : 60); i++) clean(&k->globalServers[i].adr);
	}
}

static int differs(int whole, char *why, int whylen) {
	static byte masters[4096];
	int n, n2, i;
	void *a, *b;
	if (trace[0] != trace[1]) { snprintf(why, whylen, "the calls differ"); return 1; }
	clean_all(whole);
	a = ref_srv_pings(&n); b = zig_srv_pings(&n2);
	if (n != n2 || memcmp(a, b, n)) { snprintf(why, whylen, "the pings differ"); return 1; }
	b = zig_srv_masters(&n); ref_srv_masters(masters);
	if (memcmp(masters, b, n)) { snprintf(why, whylen, "the masters differ"); return 1; }
	if (memcmp(out[0], out[1], sizeof(out[0])) || out_time[0] != out_time[1]) { snprintf(why, whylen, "what was written differs"); return 1; }
	for (n = 0; n < CL_MAX_MASTER_SERVERS; n++)
		if (mcv[0][n].modified != mcv[1][n].modified || strcmp(mstring[0][n], mstring[1][n])) { snprintf(why, whylen, "cl_master%d differs", n + 1); return 1; }
	if (cls.numglobalservers != ref_cls.numglobalservers || cls.numGlobalServerAddresses != ref_cls.numGlobalServerAddresses) { snprintf(why, whylen, "the counts differ"); return 1; }
	/* every time, as the driver hands these from the one to the other */
	#define DIFF(f) memcmp(&cls.f, &ref_cls.f, sizeof(cls.f))
	if (DIFF(localServers) || DIFF(favoriteServers) || memcmp(cls.globalServers, ref_cls.globalServers, 60 * sizeof(serverInfo_t)) || memcmp(cls.mplayerServers, ref_cls.mplayerServers, 60 * sizeof(serverInfo_t))
		|| DIFF(numlocalservers) || DIFF(numfavoriteservers) || DIFF(nummplayerservers) || DIFF(masterNum) || DIFF(pingUpdateSource)) { snprintf(why, whylen, "the servers differ"); return 1; }
	if (!whole) return 0;
	a = ref_srv_statuses(&n); b = zig_srv_statuses(&n2);
	if (n != n2 || memcmp(a, b, n)) {
		int one = n / MAX_SERVERSTATUSREQUESTS;
		for (i = 0; ((byte *)a)[i] == ((byte *)b)[i]; i++) ;
		snprintf(why, whylen, "status %d differs at byte %d of %d: %d %d", i / one, i % one, one, ((byte *)a)[i], ((byte *)b)[i]);
		return 1;
	}
	if (memcmp(&cls, &ref_cls, sizeof(cls))) {
		for (n = 0; ((byte *)&cls)[n] == ((byte *)&ref_cls)[n]; n++) ;
		i = (n - (int)offsetof(clientStatic_t, globalServers)) / (int)sizeof(serverInfo_t);
		snprintf(why, whylen, "cls differs at byte %d (global server %d byte %d of %d: %d %d)", n, i, (n - (int)offsetof(clientStatic_t, globalServers)) % (int)sizeof(serverInfo_t), (int)sizeof(serverInfo_t), ((byte *)&ref_cls)[n], ((byte *)&cls)[n]);
		return 1;
	}
	return 0;
}

int srv_run(unsigned seed, int nops, int verb, char *why, int whylen) {
	static const int weights[NOPS] = { 14, 8, 5, 22, 2, 16, 16, 5, 6, 6, 5, 2, 12, 12, 1, 4 };
	int o, i, j, n, total = 0, status_due = 0;
	netadr_t due_from;
	verbose = verb;
	rng = seed;
	for (i = 0; i < NOPS; i++) total += weights[i];
	memset(&cls, 0, sizeof(cls));
	memset(&ref_cls, 0, sizeof(ref_cls));
	memset(&clc, 0, sizeof(clc));
	memset(&ref_clc, 0, sizeof(ref_clc));
	ref_srv_reset();
	memset(zig_srv_pings(&n), 0, n);
	memset(zig_srv_statuses(&n), 0, n);
	ref_srv_masters(zig_srv_masters(&n));
	memset(out, 0, sizeof(out));
	trace[0] = trace[1] = 0;
	cls.realtime = pick(100000);
	now_ms = pick(100000);
	cls.pingUpdateSource = pick(4);
	for (i = 0; i < CL_MAX_MASTER_SERVERS; i++) {
		snprintf(mname[i], sizeof(mname[i]), "cl_master%d", i + 1);
		for (side = 0; side < 2; side++) {
			memset(&mcv[side][i], 0, sizeof(cvar_t));
			mcv[side][i].name = mname[i];
			mcv[side][i].string = mstring[side][i];
			mstring[side][i][0] = 0;
			/* cl_main.c has no cvar for the last */
			(side ? cl_masters : ref_cl_masters)[i] = i == 3 && seed % 4 ? NULL : &mcv[side][i];
		}
	}
	for (o = 0; o < nops; o++) {
		int op, r[2];
		for (op = 0, j = pick(total); j >= weights[op]; op++) j -= weights[op];
		/* time goes by, and what the menus and the user change */
		cls.realtime += pick(6) ? pick(60) : pick(1500);
		now_ms += pick(300);
		if (!pick(300)) cls.realtime = INT_MAX - pick(2000);
		else if (cls.realtime < 0) cls.realtime = pick(1000);
		if (!pick(5)) { /* just when something is due, or just not */
			static byte m[4096];
			int size, at;
			ping_t *p = ref_srv_pings(&size);
			byte *s = ref_srv_statuses(&size);
			i = pick(MAX_PINGREQUESTS);
			if (pick(3)) { if (p[i].adr.port) cls.realtime = p[i].start + 498 + pick(4); }
			else {
				zig_srv_masters(&size);
				ref_srv_masters(m);
				memcpy(&at, m + size - 4, 4);
				cls.realtime = at + 1999 + pick(3);
			}
			s += pick(MAX_SERVERSTATUSREQUESTS) * (size / MAX_SERVERSTATUSREQUESTS) + BIG_INFO_STRING;
			memcpy(&at, s + sizeof(netadr_t) + 4, 4); /* its startTime */
			status_due = at;
			memcpy(&due_from, s, sizeof(due_from));
		} else status_due = 0;
		cls.state = pick(3) ? CA_ACTIVE : pick(9);
		clc.demoplaying = !pick(4);
		address(cls.servername, sizeof(cls.servername));
		fs_restrict = !pick(8);
		max_ping = pick(3) ? pick(1000) : 0;
		cv_resend.integer = pick(900);
		if (status_due && status_due <= now_ms) cv_resend.integer = now_ms - status_due + pick(3) - 1;
		if (!pick(12)) {
			char s[64];
			i = pick(CL_MAX_MASTER_SERVERS);
			s[0] = 0;
			if (pick(4)) snprintf(s, sizeof(s), pick(3) ? "10.0.%d.%d" : pick(3) ? "10.0.%d.%d:2%d" : pick(3) ? "localhost" : "master%d.%d", pick(2), pick(12), 7950 + pick(3));
			for (side = 0; side < 2; side++) { strcpy(mstring[side][i], s); mcv[side][i].modified = qtrue; }
		}
		if (!pick(10)) { /* a list as if long in use */
			cls.masterNum = pick(6) ? 0 : pick(3);
			n = pick(5);
			if (n == 0) { cls.numglobalservers = MAX_GLOBAL_SERVERS - pick(300); cls.numGlobalServerAddresses = pick(3) ? MAX_GLOBAL_SERVERS - pick(200) : 0; }
			else if (n == 1) cls.nummplayerservers = MAX_OTHER_SERVERS - pick(30);
			else if (n == 2) { cls.numlocalservers = pick(MAX_OTHER_SERVERS + 1); for (i = 0; i < cls.numlocalservers; i++) { cls.localServers[i].adr = someone(); cls.localServers[i].ping = pick(3) - 1; } }
			else if (n == 3) { cls.numlocalservers = MAX_OTHER_SERVERS; cls.pingUpdateSource = AS_LOCAL; for (i = 0; i < MAX_OTHER_SERVERS; i++) { cls.localServers[i].adr.type = NA_IP; cls.localServers[i].adr.ip[0] = 99; cls.localServers[i].adr.port = 1; } }
			else { cls.numfavoriteservers = pick(MAX_OTHER_SERVERS + 1); for (i = 0; i < cls.numfavoriteservers; i++) { cls.favoriteServers[i].adr = someone(); cls.favoriteServers[i].ping = pick(3) - 1; } }
		}
		if (!pick(5)) {
			n = pick(3) ? pick(60) : 0;
			for (i = 0; i < 60; i++) {
				cls.globalServers[i].visible = i < n; if (!pick(8)) cls.globalServers[i].ping = pick(3) - 1;
				cls.localServers[i].visible = i < n; cls.mplayerServers[i].visible = i < n; cls.favoriteServers[i].visible = i < n;
			}
		}
		memcpy(&ref_clc, &clc, offsetof(clientConnection_t, demoplaying) + 4);
		/* only what was changed here, not the megabyte */
		#define SAME(f) memcpy(&ref_cls.f, &cls.f, sizeof(cls.f))
		SAME(realtime); SAME(state); SAME(servername); SAME(masterNum); SAME(pingUpdateSource);
		SAME(numglobalservers); SAME(numGlobalServerAddresses); SAME(nummplayerservers); SAME(numlocalservers); SAME(numfavoriteservers);
		SAME(localServers); SAME(favoriteServers);
		for (i = 0; i < 60; i++) { SAME(globalServers[i]); SAME(mplayerServers[i]); }

		op_from = someone();
		op_null = pick(40) ? pick(12) ? 0 : 2 : 1;
		op_n = pick(5) ? pick(MAX_PINGREQUESTS) : pick(2) ? pick(60) - 15 : pick(2) ? INT_MAX - pick(9) : INT_MIN + pick(9);
		op_len = pick(4) ? 1024 : pick(3) ? 1 + pick(60) : op == OP_PINGINFO ? 0 : 8192;
		nargs = 2;
		for (i = 0; i < 6; i++) address(args[i], sizeof(args[i]));
		packet_len = 4;
		switch (op) {
		case OP_LIST:
			if (pick(8)) ref_srv_asked(&op_from);
			break;
		case OP_GLOBAL:
			nargs = pick(6) ? 3 + pick(4) : pick(3);
			strcpy(args[1], pick(6) ? pick(3) ? "0" : "1" : "2");
			strcpy(args[2], "68");
			for (i = 3; i < 6; i++) strcpy(args[i], pick(3) ? "full" : "100%s%d%n");
			if (!pick(10)) { memset(args[3], 'k', 1100); args[3][1100] = 0; }
			break;
		case OP_INFO: case OP_STATUSRESP:
			/* from one that was asked */
			if (pick(5)) {
				int size;
				ping_t *p = ref_srv_pings(&size);
				byte *s = ref_srv_statuses(&size);
				for (i = 0; i < 8; i++) {
					if (op == OP_INFO) { j = pick(MAX_PINGREQUESTS); if (p[j].adr.port && !p[j].time) { op_from = p[j].adr; break; } }
					else { j = pick(MAX_SERVERSTATUSREQUESTS); memcpy(&op_from, s + j * (size / MAX_SERVERSTATUSREQUESTS) + BIG_INFO_STRING, sizeof(op_from)); if (op_from.port) break; }
				}
			}
			break;
		case OP_STATUS:
			if (status_due && due_from.type == NA_IP)
				snprintf(args[1], sizeof(args[1]), "%d.%d.%d.%d:%d", due_from.ip[0], due_from.ip[1], due_from.ip[2], due_from.ip[3], (unsigned short)BigShort(due_from.port));
			break;
		case OP_STATUSCMD: case OP_PING: nargs = pick(5) ? 2 : pick(4); break;
		case OP_VISIBLE: op_n = pick(12) ? pick(4) : pick(9) - 3; break;
		case OP_KEY:
			n = pick(5) ? CDKEY_LEN : pick(20);
			for (i = j = 0; i < n; i++) { op_key[i] = pick(80) ? "237ABCDGHJLPRSTWabcdghjlprstw"[pick(29)] : 33 + pick(90); j += op_key[i] >= 'a' && op_key[i] <= 'z' ? op_key[i] - 32 : op_key[i]; }
			op_key[n] = 0;
			snprintf(op_sum, sizeof(op_sum), pick(2) ? "%02x" : "%02X", (j + !pick(4)) & 255);
			if (!pick(8)) op_sum[pick(3)] = 0;
			if (!pick(8)) strcat(op_sum, "0");
			op_null = !pick(4);
			break;
		}
		if (op == OP_LIST || op == OP_INFO || op == OP_STATUSRESP) { make_packet(op); srv_stats[1]++; }
		if (verbose >= 2) fprintf(stderr, "op %d: %d n %d len %d\n", o, op, op_n, op_len);
		{ /* what's about to be met */
			int was = ref_cls.numGlobalServerAddresses, full = ref_CL_GetPingQueueCount();
			for (side = 0; side < 2; side++) r[side] = run_op(op);
			side = 0;
			{
				unsigned long long h = trace[0];
				if (op == OP_LIST && was < MAX_GLOBAL_SERVERS && ref_cls.numGlobalServerAddresses == MAX_GLOBAL_SERVERS) tr("addresses full");
				if (op == OP_INFO && packet_len > 1030) tr("a long reply");
				if (op == OP_STATUS && r[0] == 1) tr("status given");
				if (full == MAX_PINGREQUESTS) tr(op == OP_PING ? "pings replaced" : "pings full");
				if (op == OP_KEY) tr(r[0] ? "key good" : "key bad");
				if (op == OP_VISIBLE && ref_cls.numGlobalServerAddresses < was) tr("a server replaced");
				trace[0] = h;
			}
		}
		srv_stats[0]++;
		if (r[0] != r[1]) { snprintf(why, whylen, "op %d returned %d and %d", op, r[0], r[1]); return o + 1; }
		if (differs(o % 16 == 15 || verbose >= 2 || o == nops - 1, why, whylen)) { char w[300]; Q_strncpyz(w, why, sizeof(w)); snprintf(why, whylen, "op %d: %s", op, w); return o + 1; }
	}
	return 0;
}

const char *srv_unmarked(void) {
	static char b[4096];
	int i;
	b[0] = 0;
	for (i = 0; i < NMARKS; i++) if (!mark_hits[i]) {
		if (b[0]) Q_strcat(b, sizeof(b), "\", \"");
		Q_strcat(b, sizeof(b), marks[i]);
	}
	return b[0] ? b : NULL;
}
