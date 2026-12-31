/* Stubs and the scenario driver for src/client/connect_test.zig: the
 * engine's calls traced, some of which do what they may do to the client in
 * the middle of a call, and the random operations both sides run. */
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

void ref_CL_AddReliableCommand(const char *cmd), ref_CL_ForwardCommandToServer(const char *s), ref_CL_UpdateGUID(char *p, int n);
void ref_CL_MapLoading(void), ref_CL_ClearState(void), ref_CL_Disconnect(qboolean b), ref_CL_ForwardToServer_f(void), ref_CL_Disconnect_f(void);
void ref_CL_Reconnect_f(void), ref_CL_Connect_f(void), ref_CL_Rcon_f(void), ref_CL_SendPureChecksums(void), ref_CL_ResetPureClientAtServer(void);
void ref_CL_OpenedPK3List_f(void), ref_CL_ReferencedPK3List_f(void), ref_CL_Configstrings_f(void), ref_CL_Clientinfo_f(void);
void ref_CL_InitDownloads(void), ref_CL_NextDownload(void), ref_CL_DownloadMenu(int key), ref_CL_CheckForResend(void);
void ref_CL_PacketEvent(netadr_t from, msg_t *msg), ref_CL_CheckTimeout(void), ref_CL_CheckUserinfo(void), ref_conn_reset(void);
qboolean ref_CL_IsDownloading(void), ref_CL_CheckPaused(void);

#define CALL(f, ...) (side ? f(__VA_ARGS__) : ref_##f(__VA_ARGS__))
static int side; /* 0: the C, 1: the Zig */
#define CL (side ? &cl : &ref_cl)
#define CLC (side ? &clc : &ref_clc)
#define CLS (side ? &cls : &ref_cls)
int conn_stats[4];
static int verbose;

/* cvars; the two that change hands are each side's own */
static cvar_t cv_auto, cv_rconpw, cv_rconadr, cv_guid, cv_timeout, cv_cl_running, cv_sv_running, cv_paused, cv_svpaused, cv_last;
cvar_t *cl_autoDownload = &cv_auto, *rcon_client_password = &cv_rconpw, *rconAddress = &cv_rconadr, *cl_guidServerUniq = &cv_guid;
cvar_t *cl_timeout = &cv_timeout, *com_cl_running = &cv_cl_running, *com_sv_running = &cv_sv_running, *cl_paused = &cv_paused, *sv_paused = &cv_svpaused;
cvar_t *cl_lastServerAddress = &cv_last;
static char last[2][100];
int cvar_modifiedFlags, cl_connectedToPureServer;
static int flags[2], pure[2];
static int a_vm;
vm_t *uivm;

static unsigned long long trace[2];
static void th(const void *p, int n) {
	const byte *b = p;
	unsigned long long h = trace[side];
	while (n-- > 0) h = (h ^ *b++) * 1099511628211ull;
	trace[side] = h;
}
/* what the scenarios must have met, or they test less than they seem to */
static const char *marks[] = {
	"1 Client command overflow", "full, and disconnected", "unknown command", "You are not connected", "Disconnected from server", "Can't reconnect",
	"connect 1", "Usage: connect", "Server quit", "bad server address", "localhost resolved to 0.0.0.0:27960", ":-", "cut short guid", "You must set 'rconpass", "'rconAddress' cvar",
	"rcon with nothing", "NET_OutOfBandPrint 0 4/10.1.2.3:27960 getchallenge", "connect \"", "disconnected for unknown reason", "disconnect while downloading", "disconnect too early",
	"Unwanted challenge", "challengeResponse: ", "Dup connect", "while not connecting", "a different address", "Netchan_Setup", "CL_ServerInfoPacket",
	"CL_ServerStatusResponse", "CL_ServersResponsePacket", "VM_Call auth", "no ui for auth", "Unknown connectionless", "Runt packet", "without connection",
	"CL_Netchan_Process 0", "CL_WriteDemoMessage", "timed out", "missing some files", "Need paks", "To play on this server", "does not have a download URL",
	"CL_HTTP_BeginDownload", "donedl", "loaded in the event loop", "CL_InitCGame", "FS_Restart", "only the map", "not the map", "a list cut short", "userinfo \"",
	"Com_MD5File 0", "Com_MD5File 1", "cl_guid ", "stay connected", "leave our own game", "end our own server", "connect to ourselves", "said yes", "said no", "a yes left over", "closed the download", "a chat's %",
	"packet of the last connection", "late fragments 0", "late fragments 1",
};
#define NMARKS ((int)(sizeof(marks) / sizeof(marks[0])))
static int mark_hits[NMARKS];
static void mark(const char *b) {
	int i;
	if (!side) for (i = 0; i < NMARKS; i++) if (!mark_hits[i] && strstr(b, marks[i])) mark_hits[i]++;
}
static void tr(const char *fmt, ...) {
	static char b[40000];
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
static int in_error, depth[2], nested_calls[2];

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
	char b[2048];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_Error %d %s", level, b);
	if (in_error) snprintf(bad[side], sizeof(bad[side]), "an error in an error: %.100s", b);
	longjmp(errjmp, 1);
}
/* as cmd.c: one buffer, so that an argument from before another line reads
 * something else */
static char cmd_cmd[2][8192], cmd_tokenized[2][8192 + 1024], *cmd_argv[2][1024];
static int cmd_argc[2];
void Cmd_TokenizeString(const char *text) {
	char *out = cmd_tokenized[side];
	tr("Cmd_TokenizeString");
	cmd_argc[side] = 0;
	if (!text) return;
	Q_strncpyz(cmd_cmd[side], text, sizeof(cmd_cmd[side]));
	while (cmd_argc[side] < 1024) {
		while (*text && (byte)*text <= ' ') text++;
		if (!*text) return;
		cmd_argv[side][cmd_argc[side]++] = out;
		if (*text == '"') { text++; while (*text && *text != '"') *out++ = *text++; if (*text) text++; }
		else while ((byte)*text > ' ' && *text != '"') *out++ = *text++;
		*out++ = 0;
	}
}
int Cmd_Argc(void) { return cmd_argc[side]; }
char *Cmd_Argv(int i) { return i < 0 || i >= cmd_argc[side] ? "" : cmd_argv[side][i]; }
char *Cmd_Args(void) {
	static char b[8192];
	int i;
	b[0] = 0;
	for (i = 1; i < cmd_argc[side]; i++) { Q_strcat(b, sizeof(b), cmd_argv[side][i]); if (i != cmd_argc[side] - 1) Q_strcat(b, sizeof(b), " "); }
	return b;
}
char *Cmd_ArgsFromRaw(int n) {
	char *s = cmd_cmd[side];
	tr("Cmd_ArgsFromRaw %d", n);
	while (*s && (byte)*s <= ' ') s++;
	while ((byte)*s > ' ') s++;
	while (*s && (byte)*s <= ' ') s++;
	if (!*s) mark("rcon with nothing");
	return s;
}
void Cbuf_AddText(const char *text) { tr("Cbuf_AddText %s", text); }
static char infostr[1100], checksums[1400];
static float qport;
void Cvar_Set(const char *name, const char *value) {
	tr("Cvar_Set %s %s", name, value);
	if (!strcmp(name, "cl_lastServerAddress")) Q_strncpyz(last[side], value, sizeof(last[side]));
}
char *Cvar_InfoString(int bit) { static char s[1100]; tr("Cvar_InfoString %d", bit); strcpy(s, infostr); return s; }
float Cvar_VariableValue(const char *name) { tr("Cvar_VariableValue %s", name); return qport; }
void Info_Print(const char *s) { tr("Info_Print %s", s); }

intptr_t QDECL VM_Call(vm_t *vm, int n, ...) {
	va_list ap;
	int a, b;
	va_start(ap, n); a = va_arg(ap, int); b = n == UI_AUTHSERVER_PACKET ? va_arg(ap, int) : 0; va_end(ap);
	if (!vm) Com_Error(ERR_FATAL, "VM_Call with NULL vm");
	tr("VM_Call %s %d %d %d", n == UI_AUTHSERVER_PACKET ? "auth" : "ui", n, a, b);
	CLS->keyCatchers |= 2; /* as the menus do */
	return 0;
}

/* ---- the net ----------------------------------------------------------------- */
static const char *adr(netadr_t a) { static char s[2][64]; static int i; i ^= 1; snprintf(s[i], sizeof(s[i]), "%d/%d.%d.%d.%d:%d", a.type, a.ip[0], a.ip[1], a.ip[2], a.ip[3], (unsigned short)BigShort(a.port)); return s[i]; }
const char *NET_AdrToString(netadr_t a) { static char s[64]; strcpy(s, adr(a)); return s; }
qboolean NET_CompareBaseAdr(netadr_t a, netadr_t b) { return a.type == b.type && (a.type == NA_LOOPBACK || (a.type == NA_IP && !memcmp(a.ip, b.ip, 4))); }
qboolean NET_CompareAdr(netadr_t a, netadr_t b) { return NET_CompareBaseAdr(a, b) && (a.type == NA_LOOPBACK || a.port == b.port); }
qboolean NET_IsLocalAddress(netadr_t a) { return a.type == NA_LOOPBACK; }
static qboolean parse(const char *s, netadr_t *a) {
	int ip[4], port = 27960, n = sscanf(s, "%d.%d.%d.%d:%d", &ip[0], &ip[1], &ip[2], &ip[3], &port), i;
	memset(a, 0, sizeof(*a));
	if (!strcmp(s, "localhost")) { a->type = NA_LOOPBACK; return qtrue; }
	if (n < 4) { a->type = NA_BAD; return qfalse; }
	a->type = NA_IP;
	for (i = 0; i < 4; i++) a->ip[i] = ip[i];
	a->port = BigShort((short)port);
	return qtrue;
}
qboolean NET_StringToAdr(const char *s, netadr_t *a) { tr("NET_StringToAdr %s", s); return parse(s, a); }
void QDECL NET_OutOfBandPrint(netsrc_t sock, netadr_t a, const char *fmt, ...) {
	char b[4096];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("NET_OutOfBandPrint %d %s %s", sock, adr(a), b);
}
void NET_OutOfBandData(netsrc_t sock, netadr_t a, byte *data, int len) { tr("NET_OutOfBandData %d %s %d %.*s", sock, adr(a), len, len, data); }
void NET_SendPacket(netsrc_t sock, int len, const void *data, netadr_t to) { tr("NET_SendPacket %d %d %s", sock, len, adr(to)); th(data, len); }
void Netchan_Setup(netsrc_t sock, netchan_t *chan, netadr_t a, int port) {
	tr("Netchan_Setup %d %s %d", sock, adr(a), port);
	memset(chan, 0, sizeof(*chan));
	chan->sock = sock; chan->remoteAddress = a; chan->qport = port;
	if (side) conn_stats[2]++;
}
void MSG_BeginReadingOOB(msg_t *m) { tr("MSG_BeginReadingOOB"); m->readcount = 0; m->bit = 0; m->oob = qtrue; }
int MSG_ReadLong(msg_t *m) { int v = -1; if (m->readcount + 4 <= m->cursize) memcpy(&v, m->data + m->readcount, 4); m->readcount += 4; return v; }
static char *readstring(msg_t *m, int line) {
	static char s[2][MAX_STRING_CHARS];
	int l = 0, ch;
	do {
		ch = m->readcount < m->cursize ? m->data[m->readcount++] : 0;
		if (!ch || (line && ch == '\n')) break;
		s[line][l++] = ch;
	} while (l < MAX_STRING_CHARS - 1);
	s[line][l] = 0;
	return s[line];
}
char *MSG_ReadString(msg_t *m) { return readstring(m, 0); }
char *MSG_ReadStringLine(msg_t *m) { return readstring(m, 1); }

/* ---- files -------------------------------------------------------------------- */
static int qkey_len, op_paks, f_open[2];
static char paks[1100];
int FS_SV_FOpenFileRead(const char *name, fileHandle_t *f) { tr("FS_SV_FOpenFileRead %s", name); *f = qkey_len > 0 ? 9 : 0; return qkey_len; }
void FS_FCloseFile(fileHandle_t f) { tr("FS_FCloseFile %d", f); if (f == 7) mark("closed the download"); }
char *Com_MD5File(const char *fn, int len, const char *prefix, int prefix_len) {
	static char s[40];
	tr("Com_MD5File %d %s %d %d", prefix != NULL, fn, len, prefix_len);
	if (prefix) { th(prefix, prefix_len + 1); if (prefix_len == 21 && strstr(prefix, ":-")) mark("cut short guid"); if (strstr(prefix, ":-")) mark(":-"); }
	strcpy(s, "a hash");
	return s;
}
const char *FS_ReferencedPakPureChecksums(void) { tr("FS_ReferencedPakPureChecksums"); return checksums; }
const char *FS_ReferencedPakNames(void) { return "the referenced"; }
const char *FS_LoadedPakNames(void) { return "the loaded"; }
qboolean FS_ComparePaks(char *out, int len, qboolean dl) { tr("FS_ComparePaks %d %d", len, dl); Q_strncpyz(out, paks, len); return op_paks; }
void FS_Restart(int feed) { tr("FS_Restart %d", feed); }

/* ---- the rest of the client and the server -------------------------------------- */
static int op_loop, op_parse, op_http, op_process, op_avi;
void SCR_UpdateScreen(void) { tr("SCR_UpdateScreen %d %d", CLS->state, CLS->keyCatchers); }
void SCR_StopCinematic(void) { tr("SCR_StopCinematic"); }
void S_ClearSoundBuffer(void) { tr("S_ClearSoundBuffer"); }
void Con_Close(void) { tr("Con_Close"); }
qboolean CL_VideoRecording(void) { return op_avi; }
qboolean CL_CloseAVI(void) { tr("CL_CloseAVI"); return qtrue; }
void CL_StopRecord_f(void) { tr("CL_StopRecord_f"); CLC->demorecording = qfalse; CLC->demofile = 0; }
void CL_WriteDemoMessage(msg_t *m, int header) { tr("CL_WriteDemoMessage %d %d", m->cursize, header); }
void CL_WritePacket(void) {
	clientConnection_t *k = CLC;
	tr("CL_WritePacket %d %d %s", k->reliableSequence, k->reliableAcknowledge, k->reliableCommands[k->reliableSequence & (MAX_RELIABLE_COMMANDS - 1)]);
	if (k->reliableSequence - k->reliableAcknowledge > MAX_RELIABLE_COMMANDS) mark("full, and disconnected");
}
void CL_HTTP_Stop(void) { tr("CL_HTTP_Stop"); }
void CL_HTTP_BeginDownload(const char *local, const char *url) {
	tr("CL_HTTP_BeginDownload %s %s", local, url);
	if (side) conn_stats[3]++;
	CLC->httpUsed = qtrue;
	if (op_http == 1) Com_Error(ERR_DROP, "couldn't start");
	if (op_http == 2) { CLC->httpDisconnected = qtrue; va("another"); va("another"); }
}
void CL_ServerInfoPacket(netadr_t from, msg_t *m) { tr("CL_ServerInfoPacket %s %d", adr(from), m->readcount); }
void CL_ServerStatusResponse(netadr_t from, msg_t *m) { tr("CL_ServerStatusResponse %s %d", adr(from), m->readcount); }
void CL_ServersResponsePacket(netadr_t from, msg_t *m) { tr("CL_ServersResponsePacket %s %d", adr(from), m->readcount); }
void CL_FlushMemory(void) { tr("CL_FlushMemory"); }
void CL_InitCGame(void) { tr("CL_InitCGame %d", CLS->cgameStarted); CLS->state = CA_PRIMED; }
void SV_Shutdown(char *why) { tr("SV_Shutdown %s", why); Cmd_TokenizeString("the server went"); }
void SV_Frame(int msec) { tr("SV_Frame %d", msec); Cmd_TokenizeString("a server's frame 1 2 3"); }
int Com_EventLoop(void) {
	tr("Com_EventLoop %d", CLS->state);
	if (depth[side]++ < 2) {
		if (op_loop == 1) { CALL(CL_InitDownloads); if (CLS->state != CA_LOADING) mark("loaded in the event loop"); }
		else if (op_loop == 2) CALL(CL_Disconnect, qtrue);
		else if (op_loop == 3) CLS->state = CA_ACTIVE;
	}
	return 0;
}
qboolean CL_Netchan_Process(netchan_t *chan, msg_t *m) {
	tr("CL_Netchan_Process %d", op_process); tr("late fragments %d", chan->lateFragments);
	m->readcount = op_process == 2 ? 8 : 4;
	return op_process != 0;
}
void CL_ParseServerMessage(msg_t *m) {
	tr("CL_ParseServerMessage %d %d %d %d", m->readcount, m->cursize, CLC->serverMessageSequence, CLC->lastPacketTime);
	m->readcount = m->cursize;
	if (op_parse == 1) CALL(CL_Disconnect, qfalse);
	else if (op_parse == 2) Com_Error(ERR_DROP, "in the message");
	else if (op_parse == 3) CLC->demowaiting = qfalse;
	else if (op_parse == 4) { CALL(CL_ClearState); CALL(CL_InitDownloads); }
	else if (op_parse == 5) CLC->reliableAcknowledge = CLC->reliableSequence;
}

/* ---- the operations ------------------------------------------------------------ */
enum {
	OP_PACKET, OP_ADD, OP_FORWARD, OP_CMD, OP_MAP, OP_CLEAR, OP_GUID, OP_DISCONNECT, OP_DISCONNECT_F, OP_RECONNECT, OP_CONNECT, OP_RCON,
	OP_PURE, OP_RESET, OP_INFO, OP_INITDL, OP_NEXTDL, OP_MENU, OP_RESEND, OP_TIMEOUT, OP_USERINFO, NOPS
};
static byte packet[MAX_MSGLEN];
static int packet_len, op_n;
static netadr_t op_from;
static char line[9000];

static int run_op(int op) {
	static byte data[MAX_MSGLEN];
	msg_t m;
	volatile int r = 0;
	memset(&m, 0, sizeof(m));
	memcpy(data, packet, sizeof(data));
	m.data = data; m.maxsize = MAX_MSGLEN; m.cursize = packet_len;
	depth[side] = 0;
	cv_last.string = last[side];
	cvar_modifiedFlags = flags[side]; cl_connectedToPureServer = pure[side];
	in_error = 0;
	if (setjmp(errjmp)) {
		if (in_error) return -2;
		/* what Com_Error does */
		in_error = 1;
		CALL(CL_Disconnect, qtrue);
		in_error = 0;
		r = -1;
		goto done;
	}
	Cmd_TokenizeString(line);
	switch (op) {
	case OP_PACKET: CALL(CL_PacketEvent, op_from, &m); r = m.readcount; break;
	case OP_ADD: CALL(CL_AddReliableCommand, line); break;
	case OP_FORWARD: CALL(CL_ForwardCommandToServer, line); break;
	case OP_CMD: CALL(CL_ForwardToServer_f); break;
	case OP_MAP: CALL(CL_MapLoading); break;
	case OP_CLEAR: CALL(CL_ClearState); break;
	case OP_GUID: CALL(CL_UpdateGUID, NULL, 0); break;
	case OP_DISCONNECT: CALL(CL_Disconnect, op_n & 1); break;
	case OP_DISCONNECT_F: CALL(CL_Disconnect_f); break;
	case OP_RECONNECT: CALL(CL_Reconnect_f); break;
	case OP_CONNECT: CALL(CL_Connect_f); break;
	case OP_RCON: CALL(CL_Rcon_f); break;
	case OP_PURE: CALL(CL_SendPureChecksums); break;
	case OP_RESET: CALL(CL_ResetPureClientAtServer); break;
	case OP_INFO: CALL(CL_Configstrings_f); CALL(CL_Clientinfo_f); CALL(CL_OpenedPK3List_f); CALL(CL_ReferencedPK3List_f); break;
	case OP_INITDL: CALL(CL_InitDownloads); break;
	case OP_NEXTDL: CALL(CL_NextDownload); break;
	case OP_MENU: CALL(CL_DownloadMenu, op_n); break;
	case OP_RESEND: CALL(CL_CheckForResend); break;
	case OP_TIMEOUT: CALL(CL_CheckTimeout); r = CALL(CL_CheckPaused); break;
	case OP_USERINFO: CALL(CL_CheckUserinfo); r = CALL(CL_IsDownloading); break;
	}
done:
	flags[side] = cvar_modifiedFlags; pure[side] = cl_connectedToPureServer;
	return r;
}

static void address(char *to, int size) {
	int k = pick(30);
	if (k < 3) Q_strncpyz(to, "localhost", size);
	else if (k == 3) Q_strncpyz(to, "nowhere", size);
	else if (k == 4) snprintf(to, size, "255.255.255.%d:%d", 250 + pick(6), 50000 + pick(15000));
	else if (k == 5) snprintf(to, size, "255.255.255.255:%d", 55000 + pick(500));
	else if (k == 6) snprintf(to, size, "10.1.2.%d:0", 3 + pick(3));
	else if (k < 10) snprintf(to, size, "10.1.2.%d:%d", 3 + pick(3), 32766 + pick(5));
	else snprintf(to, size, pick(2) ? "10.1.2.%d:27960" : "10.1.2.%d", 3 + pick(3));
}
static void junk(char *to, int n) { while (n-- > 0) *to++ = "abcxyz 019%_-\"/.@;^"[pick(20)]; *to = 0; }
static void put(const char *s) { int n = strlen(s); memcpy(packet + packet_len, s, n); packet_len += n; }
static void make_packet(void) {
	static const char *kinds[] = { "challengeResponse", "connectResponse", "infoResponse", "statusResponse", "disconnect", "echo", "keyAuthorize", "motd", "print",
		"getserversResponse", "AUTH:CL", "what", "CHALLENGERESPONSE", "connectresponse", "Disconnect", "getserversresponse", "xAUTH:CLx", "" };
	char w[1300];
	int k;
	packet_len = 0;
	memset(packet, 0xff, 4);
	if (pick(2)) {
		packet_len = 4;
		k = pick(18);
		if (clc.httpDisconnected && pick(2)) k = 4;
		if (cls.state == CA_CONNECTING && pick(2)) k = 0;
		if (cls.state == CA_CHALLENGING && pick(2)) k = 1;
		put(kinds[k]);
		if (k == 9) { put("\\abcdef"); return; }
		if (k == 0 || pick(2)) { snprintf(w, sizeof(w), " %d", pick(6) ? (int)rnd() - 8000000 : pick(2) ? INT_MAX : 0); put(w); }
		if (pick(3)) { put("\n"); junk(w, pick(10) ? pick(60) : 1000 + pick(200)); put(w); }
		if (!pick(12)) packet_len = 4 + pick(packet_len - 3);
	} else {
		int seq = pick(20) ? pick(100000) : INT_MIN + pick(5);
		memcpy(packet, &seq, 4);
		packet_len = pick(15) ? 4 + pick(300) : pick(5);
	}
}

/* an address copied from the stack brings along whatever was in the two
 * bytes after its port */
static void clean(netadr_t *a) { memset((byte *)&a->port + 2, 0, 2); }

static int differs(int whole, char *why, int whylen) {
	int s, n;
	for (s = 0; s < 2; s++) if (bad[s][0]) { snprintf(why, whylen, "%s: %s", s ? "the Zig" : "the C", bad[s]); return 1; }
	if (trace[0] != trace[1]) { snprintf(why, whylen, "the calls differ"); return 1; }
	clean(&clc.serverAddress); clean(&ref_clc.serverAddress); clean(&clc.netchan.remoteAddress); clean(&ref_clc.netchan.remoteAddress);
	if (memcmp(&clc, &ref_clc, sizeof(clc))) {
		for (n = 0; ((byte *)&clc)[n] == ((byte *)&ref_clc)[n]; n++) ;
		snprintf(why, whylen, "clc differs at byte %d (the list is at %d)", n, (int)((byte *)clc.downloadList - (byte *)&clc));
		return 1;
	}
	if (cls.state != ref_cls.state || cls.keyCatchers != ref_cls.keyCatchers || strcmp(cls.servername, ref_cls.servername) || cls.cgameStarted != ref_cls.cgameStarted || cl.timeoutcount != ref_cl.timeoutcount) { snprintf(why, whylen, "cls differs"); return 1; }
	if (flags[0] != flags[1] || pure[0] != pure[1] || strcmp(last[0], last[1])) { snprintf(why, whylen, "the cvars differ"); return 1; }
	if (whole && (memcmp(&cls, &ref_cls, sizeof(cls)) || memcmp(&cl, &ref_cl, sizeof(cl)))) { snprintf(why, whylen, "cls or cl differs"); return 1; }
	return 0;
}

static void make_paks(void) {
	static const char *odd[] = { "zmap", "Zmap", "1map", "_x", "yy" };
	const char *name;
	char b[100], numbered[20];
	int i, n = pick(5);
	paks[0] = 0;
	op_paks = pick(10) != 0;
	if (!pick(12)) { junk(paks, pick(300)); return; }
	if (!pick(12)) return;
	for (i = 0; i < n; i++) {
		snprintf(numbered, sizeof(numbered), "ut4_map%d", i);
		name = pick(4) ? numbered : odd[pick(5)];
		snprintf(b, sizeof(b), "@q3ut4/%s.pk3@q3ut4/%s%s.pk3", name, name, pick(3) ? "" : ".0badc0de");
		strcat(paks, b);
	}
	if (!pick(6)) { paks[pick(strlen(paks) + 1)] = 0; side = 0; mark("a list cut short"); }
	if (!pick(8) && paks[0] == '@') memmove(paks, paks + 1, strlen(paks));
}

int conn_run(unsigned seed, int nops, int verb, char *why, int whylen) {
	static const int weights[NOPS] = { 40, 14, 4, 4, 3, 1, 1, 1, 1, 2, 8, 4, 3, 3, 1, 8, 5, 10, 14, 14, 5 };
	static char b1[300], b2[300];
	int o, i, j, total = 0, yes = 0;
	verbose = verb;
	rng = seed;
	for (i = 0; i < NOPS; i++) total += weights[i];
	memset(&cl, 0, sizeof(cl)); memset(&ref_cl, 0, sizeof(cl));
	memset(&cls, 0, sizeof(cls)); memset(&ref_cls, 0, sizeof(cls));
	memset(&clc, 0, sizeof(clc)); memset(&ref_clc, 0, sizeof(clc));
	memset(bad, 0, sizeof(bad)); memset(last, 0, sizeof(last)); memset(flags, 0, sizeof(flags)); memset(pure, 0, sizeof(pure));
	ref_conn_reset();
	trace[0] = trace[1] = 0;
	cls.state = CA_DISCONNECTED;
	cls.realtime = pick(100000);
	/* a yes left over from the last scenario: with nothing to download it's used up */
	for (side = 0; side < 2; side++) { uivm = (vm_t *)&a_vm; op_loop = 2; com_cl_running = &cv_cl_running; cv_cl_running.integer = 0; if (!setjmp(errjmp)) CALL(CL_NextDownload); }
	side = 0;
	cls.state = ref_cls.state = CA_DISCONNECTED;
	for (o = 0; o < nops; o++) {
		int op, r[2];
		for (op = 0, j = pick(total); j >= weights[op]; op++) j -= weights[op];
		if (clc.dlquerying && !pick(3)) op = OP_MENU;
		cls.realtime += pick(5) ? pick(300) : pick(5000);
		if (!pick(400)) cls.realtime = INT_MAX - pick(6000);
		if (cls.realtime < 0) cls.realtime = pick(1000);
		cls.keyCatchers = pick(16);
		/* most of the time what the client got itself into */
		if (!pick(25)) {
			cls.state = 1 + pick(CA_CINEMATIC);
			if (cls.state >= CA_CONNECTED) { address(b1, sizeof(b1)); parse(b1, &clc.netchan.remoteAddress); clc.lastPacketTime = cls.realtime - pick(6000); }
		}
		if (cls.state >= CA_CONNECTED && !pick(4)) cls.state = CA_CONNECTED + pick(5);
		if (!pick(30)) clc.demoplaying = !clc.demoplaying;
		if (!pick(8)) { clc.demorecording = !clc.demoplaying && pick(2); clc.demowaiting = pick(2); clc.demofile = clc.demorecording || clc.demoplaying ? 5 : 0; }
		if (!pick(25)) clc.reliableSequence = clc.reliableAcknowledge + MAX_RELIABLE_COMMANDS - 2 + pick(3);
		if (!pick(60)) { clc.reliableSequence = pick(100000); clc.reliableAcknowledge = clc.reliableSequence - pick(MAX_RELIABLE_COMMANDS + 1); }
		clc.checksumFeed = pick(1000); cl.serverId = rnd();
		if (!pick(10)) { clc.httpUsed = pick(2); clc.httpDisconnected = clc.httpUsed && pick(2); clc.downloadRestart = pick(2); clc.download = pick(2) ? 7 : 0; }
		if (!pick(4)) { static const char *maps[] = { "ut4_map1", "ut4_map0", "ut4_map3", "zmap", "Zmap", "yy", "", "UT4_MAP1", "_x", "1map" }; strcpy(clc.mapname, maps[pick(3) ? pick(3) : pick(10)]); }
		if (!pick(4)) strcpy(clc.sv_dlURL, pick(5) ? "http://maps.example" : "");
		if (!pick(5) && (op == OP_NEXTDL || op == OP_MENU)) { make_paks(); strcpy(clc.downloadList, paks); }
		make_paks();
		if (!pick(20)) { /* a level */
			memset(&cl.gameState, 0, sizeof(cl.gameState));
			for (i = j = 0; i < 20; i++) { cl.gameState.stringOffsets[i ? pick(MAX_CONFIGSTRINGS) : MAX_CONFIGSTRINGS - 1] = 1 + j; junk(cl.gameState.stringData + 1 + j, 10); j += 11; }
		}
		cv_auto.integer = pick(4) ? 1 + 2 * pick(2) : 2 * pick(2);
		cv_guid.integer = pick(2);
		cv_timeout.value = pick(3) ? pick(8) : pick(2) ? 0.5f : 2.0005f;
		cv_cl_running.integer = pick(40) != 0; com_cl_running = pick(60) ? &cv_cl_running : op == OP_MAP ? &cv_cl_running : NULL;
		cv_sv_running.integer = pick(2);
		cv_paused.integer = !pick(5); cv_paused.modified = !pick(8); cv_svpaused.integer = pick(2);
		if (op == OP_TIMEOUT && pick(2)) clc.lastPacketTime = cls.realtime - (int)(cv_timeout.value * 1000) - pick(3) + 1;
		if (op == OP_TIMEOUT && pick(2)) cl.timeoutcount = 4 + pick(3);
		cv_rconpw.string = pick(6) ? "secret" : ""; 
		address(b2, sizeof(b2)); cv_rconadr.string = pick(4) ? b2 : "";
		uivm = pick(12) ? (vm_t *)&a_vm : NULL;
		if (!pick(6)) flags[0] = flags[1] = CVAR_USERINFO | pick(8);
		pure[0] = pure[1] = pick(2);
		qport = pick(20) ? pick(65536) : 3e9f;
		qkey_len = pick(4) ? 2048 : pick(2) ? -1 : pick(3000);
		op_loop = pick(3) ? 0 : pick(4); op_parse = pick(2) ? 0 : pick(6); op_http = pick(3) ? 2 : pick(3); op_process = pick(5) ? 1 + pick(2) : 0; op_avi = !pick(10);
		snprintf(infostr, sizeof(infostr), "\\name\\Tester %d\\rate\\25000%s", pick(100), pick(5) ? "" : "\\protocol\\1\\qport\\2");
		if (!pick(15)) { strcat(infostr, "\\x\\"); i = strlen(infostr); j = 900 + pick(123); while (i < j) infostr[i++] = 'x'; infostr[i] = 0; }
		checksums[0] = 0; for (i = pick(12) ? pick(10) : 130; i > 0; i--) { snprintf(b1, sizeof(b1), "%d ", (int)rnd()); Q_strcat(checksums, sizeof(checksums), b1); }
		if (!pick(8)) address(last[0], sizeof(last[0])), strcpy(last[1], last[0]);
		if (!pick(40)) strcpy(last[0], "x"), strcpy(last[1], "x");
		if (!pick(20)) { strcpy(cls.updateInfoString, "news"); strcpy(ref_cls.updateInfoString, "news"); }

		op_n = pick(2);
		strcpy(line, "something else");
		switch (op) {
		case OP_PACKET:
			make_packet();
			do address(b1, sizeof(b1)); while (!parse(b1, &op_from));
			if (pick(5)) op_from = cls.state >= CA_CONNECTED ? clc.netchan.remoteAddress : clc.serverAddress;
			if (op_from.type != NA_IP && op_from.type != NA_LOOPBACK) { op_from.type = NA_IP; }
			if (!pick(3)) clc.lastPacketTime = cls.realtime - 2998 - pick(4);
			if (!pick(20)) cls.state = CA_UNINITIALIZED + pick(4);
			if (packet_len >= 4 && *(int *)packet != -1 && pick(2)) {	/* near the number of a packet of the last connection */
				int since = pick(4) ? pick(3000) : 2998 + pick(4) - 3000 * pick(2);
				if (pick(2)) cls.state = CA_CONNECTED;
				clc.connectTime = cls.realtime - since;
				*(int *)packet = (16 + since / 8 + pick(4) - 1) | (pick(2) ? 0x80000000 : 0);
			}
			conn_stats[1]++;
			break;
		case OP_ADD: case OP_FORWARD: {
			static const char *words[] = { "say", "SAY_TEAM", "ut_radio", "tell", "tell_target", "tell_attacker", "sayx", "sa", "kill", "+attack", "-attack", "\"say\"", "  say", "\"tell\" ", "tell_attackers", "a_command_with_a_long_name", "" };
			i = pick(17);
			strcpy(line, words[i]);
			if (pick(5)) { strcat(line, " "); junk(line + strlen(line), pick(10) ? pick(40) : 1000 + pick(100)); if (i < 6 && strchr(line, '%')) { side = 0; mark("a chat's %"); } }
			break;
		}
		case OP_CMD: case OP_RCON:
			strcpy(line, op == OP_CMD ? "cmd" : "rcon");
			if (!pick(8)) memmove(line + 1, line, 5), line[0] = ' ';
			if (pick(5)) { strcat(line, " "); junk(line + strlen(line), pick(10) ? pick(40) : 1000 + pick(100)); }
			break;
		case OP_CONNECT:
			strcpy(line, "connect ");
			if (pick(12)) { address(b1, sizeof(b1)); strcat(line, b1); } else if (pick(2)) strcat(line, "one two");
			break;
		case OP_MAP: if (pick(2)) { strcpy(cls.servername, "localhost"); cls.state = CA_CONNECTED + pick(4); } break;
		case OP_MENU: op_n = pick(3) ? 'x' : K_ESCAPE; break;
		case OP_RESEND:
			if (pick(2)) { cls.state = CA_CONNECTING + pick(2); clc.demoplaying = pick(10) == 0; address(b1, sizeof(b1)); parse(b1, &clc.serverAddress); clc.challenge = (int)rnd() - 8000000; }
			if (!pick(3)) clc.connectTime = cls.realtime - RETRANSMIT_TIMEOUT - 1 + pick(3);
			break;
		}
		memcpy(&ref_clc, &clc, sizeof(clc));
		memcpy(&ref_cl.gameState, &cl.gameState, sizeof(cl.gameState)); ref_cl.serverId = cl.serverId; ref_cl.timeoutcount = cl.timeoutcount;
		ref_cls.realtime = cls.realtime; ref_cls.keyCatchers = cls.keyCatchers; ref_cls.state = cls.state; strcpy(ref_cls.servername, cls.servername);
		{ /* marks for what the calls don't say */
			side = 0;
			if (op == OP_PACKET && packet_len >= 14 && !memcmp(packet + 4, "disconnect", 10) && cls.state >= CA_CONNECTED) {
				if (clc.httpDisconnected) mark("disconnect while downloading");
				else if (cls.realtime - clc.lastPacketTime == 2999) mark("disconnect too early");
			}
			if (op == OP_PACKET && !uivm && packet_len >= 11 && !memcmp(packet + 4, "AUTH:CL", 7)) mark("no ui for auth");
			if (op == OP_MAP && cls.state >= CA_CONNECTED && !strcmp(cls.servername, "localhost")) mark("stay connected");
			if (op == OP_DISCONNECT_F && cv_sv_running.integer) mark(cls.state >= CA_CONNECTED ? "leave our own game" : "end our own server");
			if (op == OP_CONNECT && cv_sv_running.integer && !strcmp(line, "connect localhost")) mark("connect to ourselves");
			if (op == OP_MENU) mark(op_n == 'x' ? "said yes" : "said no");
			if (yes && op == OP_INITDL) mark("a yes left over");
			yes = op == OP_MENU && op_n == 'x' && !clc.downloadList[0];
			if (op == OP_INITDL && (cv_auto.integer & 1) && op_paks && clc.mapname[0]) { snprintf(b1, sizeof(b1), "/%s.pk3@", clc.mapname); mark(strstr(paks, b1) ? "only the map" : "not the map"); }
		}
		if (verbose >= 2) fprintf(stderr, "op %d: %d\n", o, op);
		for (side = 0; side < 2; side++) r[side] = run_op(op);
		side = 0;
		conn_stats[0]++;
		if (r[0] != r[1]) { snprintf(why, whylen, "op %d returned %d and %d", op, r[0], r[1]); return o + 1; }
		if (differs(o % 16 == 15 || verbose >= 2 || o == nops - 1, why, whylen)) { char w[300]; Q_strncpyz(w, why, sizeof(w)); snprintf(why, whylen, "op %d: %s", op, w); return o + 1; }
	}
	return 0;
}

const char *conn_unmarked(void) {
	static char b[4096];
	int i;
	b[0] = 0;
	for (i = 0; i < NMARKS; i++) if (!mark_hits[i]) {
		if (b[0]) Q_strcat(b, sizeof(b), "\", \"");
		Q_strcat(b, sizeof(b), marks[i]);
	}
	return b[0] ? b : NULL;
}
