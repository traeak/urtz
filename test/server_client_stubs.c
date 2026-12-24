/* The engine around the server's clients (src/server/client_test.zig): the
 * game, files, the network and other people's clients, which answer at random
 * but the same for both sides, and note every call.  Side 0 is the C (ref_*),
 * side 1 the Zig.  The command tokenizer is the engine's own. */
#include "../code/server/server.h"
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>

#define MAXC 4
#define FRAG 1300
server_t sv, ref_sv;
serverStatic_t svs, ref_svs;
vm_t *gvm;

static int side, verbose;
int client_stats[64];
static const char *stat_names[64] = { "operations", "injected errors", "connected", "reconnected", "no challenge", "too soon", "server full",
	"only bots", "too many from an ip", "bad guid", "ping too low", "ping too high", "no room for the ip", "game refuses", "dropped for the game's userinfo",
	"dropped", "dropped for pending commands", "gamestates", "gamestates held back", "gamestates without commands", "enters the world", "block acknowledged",
	"download complete", "broken download", "download begins", "not referenced", "id pk3", "team arena", "disabled", "not found", "no room for a block", "resent",
	"pure", "unpure", "old cp", "userinfo delayed", "userinfo too long", "position saved", "position loaded", "tell", "hidden chat", "vote too soon (seconds)",
	"vote too soon (minutes)", "too long", "ignored by flood protection", "lost commands", "touching", "thinks", "missing cp", "outdated message", "dropped gamestate",
	"acknowledged gamestate", "bad command byte", "demo stopped", "authorized", 0, 0, "bad usercmd count",
	"challenge", "dropped in the game", "blocks written and acknowledged", "download read error", 0, "auth dropped" };
const char *client_stat_name(int i) { return i < 64 ? stat_names[i] : 0; }
#define HIT(i) do { if (!side) client_stats[i]++; } while (0)

/* ---- random numbers: the same for both sides -------------------------- */
static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }
static void seed(unsigned s) { int i; rs = s * 0x9E3779B97F4A7C15ull + 0x1234567; for (i = 0; i < 4; i++) rnd(); }

/* ---- the trace -------------------------------------------------------- */
static unsigned long long hash[2];
static jmp_buf jb;
static int calls, fail_at;
static char errtext[2][256];
static void th(const void *p, int n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
static void note(const char *what) {
	th(what, strlen(what) + 1);
	if (verbose > 2) fprintf(stderr, "  %d %016llx %s%s", side, hash[side], what, strchr(what, '\n') ? "" : "\n");
}
static void boom(const char *s) { Q_strncpyz(errtext[side], s, sizeof(errtext[0])); longjmp(jb, 1); }
static void tf(const char *fmt, ...) {
	char b[20000]; va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	note(b);
	if (++calls == fail_at) { HIT(1); boom("injected"); }
}
static void seen(const char *f) {
	static const struct { const char *s; int i; } t[] = { { "SV packet", 0 },
		{ ":reconnect\n", 3 }, { "No or bad challenge", 4 }, { "too soon", 5 }, { "Rejected a connection.", 6 }, { "only bots", 7 }, { "too many connections", 8 },
		{ "Invalid cl_guid", 9 }, { "too low ping", 10 }, { "too high ping", 11 }, { "Userinfo too long", 12 }, { "Game rejected", 13 }, { "CS_FREE to CS_CONNECTED", 2 },
		{ "Going to CS_ZOMBIE", 15 }, { "SV_SendClientGameState() for", 17 }, { "too many messages waiting", 18 }, { "CS_PRIMED to CS_ACTIVE", 20 },
		{ "client acknowledge", 21 }, { "completed", 22 }, { "beginning", 24 }, { "is not referenced", 25 }, { "cannot download id", 26 }, { "download disabled", 28 },
		{ "file not found", 29 }, { "outdated cp", 34 }, { "Buffer overflow", 43 }, { "text ignored", 44 }, { "lost %i", 45 }, { "is touching", 46 }, { "didn't get cp", 48 },
		{ "outdated client message", 49 }, { "dropped gamestate", 50 }, { "acknowledged gamestate", 51 }, { "bad command byte", 52 }, { "cmdCount", 57 } };
	int i;
	for (i = 1; i < (int)(sizeof(t) / sizeof(t[0])); i++) if (strstr(f, t[i].s)) HIT(t[i].i);
}
#define FMT(b) char b[20000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap)
void QDECL Com_Printf(const char *fmt, ...) { FMT(b); seen(fmt); tf("print %s", b); }
void QDECL Com_DPrintf(const char *fmt, ...) { FMT(b); seen(fmt); tf("dprint %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) { FMT(b); note("ERROR"); th(&code, 4); note(b); boom(b); abort(); }
void QDECL NET_OutOfBandPrint(netsrc_t s, netadr_t a, const char *fmt, ...) { FMT(b); seen(fmt); if (strstr(b, "bad challenge")) HIT(4); tf("oob %d %s to %s", s, b, NET_AdrToString(a)); }
void QDECL SV_LogPrintf(const char *fmt, ...) {
	FMT(b); tf("log %s", b);
	/* a line of the log is one line */
	if (strchr(b, '\n') && strchr(b, '\n')[1]) { fprintf(stderr, "forged log line: %s\n", b); abort(); }
	if (strstr(b, "ClientSave")) HIT(37);
	if (strstr(b, "ClientLoad")) HIT(38);
	if (strstr(b, "saytell")) HIT(39);
	if (strstr(b, "say:")) HIT(40);
}

/* ---- cvars ------------------------------------------------------------ */
#define NCV 40
static cvar_t cv[NCV], cvsave[NCV];
static int nslots, nslots_save; /* svs.numClients */
cvar_t *com_dedicated = &cv[0], *com_cl_running = &cv[1], *com_sv_running = &cv[2], *sv_fps = &cv[3], *sv_maxclients = &cv[4], *sv_minRate = &cv[5], *sv_maxRate = &cv[6],
	*sv_lanForceRate = &cv[7], *sv_floodProtect = &cv[8], *sv_checkClientGuid = &cv[9], *sv_reconnectlimit = &cv[10], *sv_clientsPerIp = &cv[11], *sv_minPing = &cv[12],
	*sv_maxPing = &cv[13], *sv_privatePassword = &cv[14], *sv_privateClients = &cv[15], *sv_mapname = &cv[16], *sv_dropSuffix = &cv[17], *sv_dropSignature = &cv[18],
	*sv_gametype = &cv[19], *sv_allowDownload = &cv[20], *sv_pure = &cv[21], *sv_hideChatCmd = &cv[22], *sv_disableRadio = &cv[23], *sv_callvoteWaitTime = &cv[24],
	*sv_ghostRadius = &cv[25], *sv_noStamina = &cv[26], *sv_noKnife = &cv[27], *cl_shownet = &cv[28], *com_developer = &cv[29], *sv_maxRewind = &cv[30], /* 0 here: src/server/lagcap_test.zig tests it */
	*sv_pingFloor = &cv[31];
/* src/net/netsim.zig; not called with sv_pingFloor 0: src/server/pingfloor_test.zig tests it */
long long NetSim_Now(void) { abort(); }
void NetSim_HoldUntil(long long us) { abort(); }
void NetSim_SendAll(void) { abort(); }
void Cvar_Set(const char *n, const char *v) {
	tf("Cvar_Set %s %s", n, v);
	if (!Q_stricmp(n, "sv_maxRate")) sv_maxRate->integer = atoi(v);
	if (!Q_stricmp(n, "sv_minRate")) sv_minRate->integer = atoi(v);
}
void Cvar_Set2(const char *n, const char *v, qboolean f) {}
int Cvar_VariableIntegerValue(const char *n) { tf("Cvar_VariableIntegerValue %s", n); return rn(6) ? 1 : 0; }
char *Cvar_VariableString(const char *n) { return ""; }
void Cvar_Update(vmCvar_t *v) {}
int Com_Filter(char *f, char *n, int c) { return 0; }
void Cvar_CommandCompletion(void (*f)(const char *)) {}
qboolean Cvar_Command(void) {
	client_t *c = &(side ? &svs : &ref_svs)->clients[atoi(Cmd_Argv(1))];
	if (strcmp(Cmd_Argv(0), "stopserverdemo")) return qfalse;
	tf("stopserverdemo %s", Cmd_Argv(1)); HIT(53); c->demo_recording = qfalse;
	return qtrue;
}
qboolean CL_GameCommand(void) { return qfalse; }
qboolean UI_GameCommand(void) { return qfalse; }
qboolean SV_GameCommand(void) { return qfalse; }
void CL_ForwardCommandToServer(const char *s) {}
int FS_ReadFile(const char *q, void **b) { return -1; }
void FS_FreeFile(void *b) {}
char *CopyString(const char *s) { return strdup(s); }

/* ---- memory and files: what is open belongs to somebody --------------- */
static int live[2], opened[2], adrift[2];
void *Z_Malloc(int n) { tf("Z_Malloc %d", n); live[side]++; return calloc(1, n); }
void *S_Malloc(int n) { return Z_Malloc(n); }
void Z_Free(void *p) { tf("Z_Free"); if (!p) abort(); live[side]--; free(p); }
#define MAXF 64
static struct { int used, size, pos; } files[2][MAXF];
static const char *const paks = "q3ut4/zpak000 q3ut4/ut4_map missionpack/pak0 q3ut4/pak0 q3ut4/gone q3ut4/empty q3ut4/small";
const char *FS_ReferencedPakNames(void) { tf("FS_ReferencedPakNames"); return paks; }
const char *FS_LoadedPakPureChecksums(void) { tf("FS_LoadedPakPureChecksums"); return "111 222 -333 444 555 "; }
static int noqvm;
int FS_FileIsInPAK(const char *n, int *sum) { tf("FS_FileIsInPAK %s", n); if (noqvm) return -1; *sum = strstr(n, "cgame") ? 111 : 222; return 1; }
qboolean FS_FilenameCompare(const char *a, const char *b) { return Q_stricmp(a, b); }
qboolean FS_idPak(char *p, char *base) { tf("FS_idPak %s %s", p, base); if (!Q_stricmp(p, va("%s/pak0", base))) { HIT(strcmp(base, "missionpack") ? 26 : 27); return qtrue; } return qfalse; }
int FS_SV_FOpenFileRead(const char *n, fileHandle_t *f) {
	int i;
	tf("FS_SV_FOpenFileRead %s", n);
	*f = 0;
	if (strstr(n, "gone")) return 0;
	for (i = 1; i < MAXF; i++) if (!files[side][i].used) break;
	if (i == MAXF) Com_Error(ERR_DROP, "FS_HandleForFile: none free");
	files[side][i].used = 1; files[side][i].pos = 0;
	files[side][i].size = strstr(n, "empty") ? 0 : strstr(n, "small") ? 1 + rn(3 * 2048) : 2048 * (8 + rn(6)) + rn(3000);
	opened[side]++; *f = i;
	return files[side][i].size;
}
int FS_Read(void *b, int n, fileHandle_t f) {
	int i, left;
	if (f <= 0 || f >= MAXF || !files[side][f].used) { fprintf(stderr, "side %d: read from file %d\n", side, f); abort(); }
	left = files[side][f].size - files[side][f].pos;
	tf("FS_Read %d %d", n, f);
	if (rn(100) == 0) { HIT(61); return -1; }
	if (n > left) n = left;
	for (i = 0; i < n; i++) ((byte *)b)[i] = (byte)((files[side][f].pos + i) * 167 >> 3);
	files[side][f].pos += n;
	return n;
}
void FS_FCloseFile(fileHandle_t f) {
	if (f <= 0 || f >= MAXF || !files[side][f].used) { fprintf(stderr, "side %d: close file %d\n", side, f); abort(); }
	tf("FS_FCloseFile %d", f);
	files[side][f].used = 0; opened[side]--;
}

#include "../code/qcommon/cmd.c"

/* ---- the network ------------------------------------------------------ */
const char *NET_AdrToString(netadr_t a) {
	static char s[64];
	if (a.type == NA_LOOPBACK) return "loopback";
	if (a.type == NA_BOT) return "bot";
	Com_sprintf(s, sizeof(s), "%i.%i.%i.%i:%hu", a.ip[0], a.ip[1], a.ip[2], a.ip[3], a.port);
	return s;
}
qboolean NET_CompareBaseAdr(netadr_t a, netadr_t b) {
	if (a.type != b.type) return qfalse;
	if (a.type == NA_LOOPBACK) return qtrue;
	return a.type == NA_IP && !memcmp(a.ip, b.ip, 4);
}
qboolean NET_CompareAdr(netadr_t a, netadr_t b) {
	if (a.type == NA_IP && a.port != b.port) return qfalse;
	return NET_CompareBaseAdr(a, b);
}
qboolean NET_IsLocalAddress(netadr_t a) { return a.type == NA_LOOPBACK; }
qboolean Sys_IsLANAddress(netadr_t a) { return a.type == NA_LOOPBACK || (a.type == NA_IP && a.ip[3] == 1); }
void Netchan_Setup(netsrc_t s, netchan_t *c, netadr_t a, int q) { tf("Netchan_Setup %d", q); memset(c, 0, sizeof(*c)); c->sock = s; c->remoteAddress = a; c->qport = q; c->outgoingSequence = 1; }
int Com_HashKey(char *s, int max) { int h = 0, i; for (i = 0; i < max && s[i]; i++) h += s[i] * (119 + i); return h ^ (h >> 10) ^ (h >> 20); }
static netadr_t address(void) {
	netadr_t a; int k = rn(12);
	memset(&a, 0, sizeof(a));
	a.type = k == 0 ? NA_LOOPBACK : NA_IP;
	if (k) { a.ip[0] = 10; a.ip[3] = 1 + rn(3); a.port = 1 + rn(3); }
	return a;
}

/* ---- the rest of the server ------------------------------------------- */
#define S_ (side ? &sv : &ref_sv)
#define SS_ (side ? &svs : &ref_svs)
#define CALL(name) (side ? name : ref_##name)
#define DECL(ret, name, par) extern ret ref_##name par
DECL(void, SV_GetChallenge, (netadr_t)); DECL(void, SV_AuthorizeIpPacket, (netadr_t)); DECL(qboolean, SV_ApproveGuid, (const char *)); DECL(void, SV_DirectConnect, (netadr_t));
DECL(void, SV_DropClient, (client_t *, const char *)); DECL(void, SV_Auth_DropClient, (client_t *, const char *, const char *)); DECL(void, SV_ClientEnterWorld, (client_t *, usercmd_t *));
DECL(void, SV_WriteDownloadToClient, (client_t *, msg_t *)); DECL(void, SV_UserinfoChanged, (client_t *)); DECL(void, SV_UpdateUserinfo_f, (client_t *));
DECL(void, SV_ExecuteClientCommand, (client_t *, const char *, qboolean)); DECL(void, SV_GhostThink, (client_t *)); DECL(void, SV_ClientThink, (client_t *, usercmd_t *));
DECL(void, SV_ExecuteClientMessage, (client_t *, msg_t *));
extern qboolean SV_ApproveGuid(const char *);

static byte *gents[2], *gclients[2];
static client_t *clbuf[2];
static int sent; /* gamestates in this operation */
static int num(client_t *c) { return (int)(c - SS_->clients); }
sharedEntity_t *SV_GentityNum(int n) { if (n < 0 || n >= 64) { fprintf(stderr, "side %d: entity %d\n", side, n); abort(); } return (sharedEntity_t *)(gents[side] + n * S_->gentitySize); }
playerState_t *SV_GameClientNum(int n) { if (n < 0 || n >= MAXC) { fprintf(stderr, "side %d: player %d\n", side, n); abort(); } return (playerState_t *)(gclients[side] + n * S_->gameClientSize); }
int SV_GetClientTeam(int n) { return SV_GameClientNum(n)->persistant[3]; }
int SV_AreaEntities(const vec3_t a, const vec3_t b, int *list, int max) { int i, n = rn(6); tf("SV_AreaEntities %d", max); th(a, 12); th(b, 12); for (i = 0; i < n; i++) list[i] = rn(3) ? rn(64) : rn(MAXC); return n; }
static void add(client_t *c, const char *cmd) {
	if (c->state < CS_PRIMED) return;
	c->reliableSequence = (int)((unsigned)c->reliableSequence + 1);
	if ((int)((unsigned)c->reliableSequence - (unsigned)c->reliableAcknowledge) == MAX_RELIABLE_COMMANDS + 1) { HIT(16); CALL(SV_DropClient)(c, "Server command overflow"); return; }
	Q_strncpyz(c->reliableCommands[c->reliableSequence & (MAX_RELIABLE_COMMANDS - 1)], cmd, MAX_STRING_CHARS);
}
static void send_command(client_t *c, const char *b) {
	int i;
	if (strlen(b) > 1022) return;
	if (c) { add(c, b); return; }
	for (i = 0; i < nslots; i++) add(&SS_->clients[i], b);
}
void QDECL SV_SendServerCommand(client_t *c, const char *fmt, ...) { FMT(b); tf("command %d %s", c ? num(c) : -1, b); send_command(c, b); }
void QDECL SV_BroadcastMessageToClient(client_t *c, const char *fmt, ...) {
	FMT(b); tf("message %d %s", c ? num(c) : -1, b);
	if (strstr(b, "delayed")) HIT(35);
	if (strstr(b, "only bots")) HIT(7);
	if (strstr(b, "broken download")) HIT(23);
	if (strstr(b, "Unpure")) HIT(33);
	if (strstr(b, "length exceeded")) HIT(36);
	if (strstr(b, "second")) HIT(41);
	if (strstr(b, "minute")) HIT(42);
	{ char line[1100]; snprintf(line, sizeof(line), "print \"%.900s\n\"", b); send_command(c, line); }
}
void SV_UpdateConfigstrings(client_t *c) { tf("SV_UpdateConfigstrings %d", num(c)); }
void SV_SetUserinfo(int i, const char *v) { client_t *c = &SS_->clients[i]; tf("SV_SetUserinfo %d %s", i, v); Q_strncpyz(c->userinfo, v, sizeof(c->userinfo)); Q_strncpyz(c->name, Info_ValueForKey(v, "name"), sizeof(c->name)); }
void SV_BotFreeClient(int n) { tf("SV_BotFreeClient %d", n); SS_->clients[n].state = CS_FREE; SS_->clients[n].name[0] = 0; }
void SV_LoadPositionFromFile(client_t *c, char *m) { tf("SV_LoadPositionFromFile %d %s", num(c), m); }
void SV_SavePositionToFile(client_t *c, char *m) { tf("SV_SavePositionToFile %d %s", num(c), m); th(c->userinfo, strlen(c->userinfo)); }
qboolean SV_IsClientGhost(client_t *c) { return atoi(Info_ValueForKey(c->userinfo, "cg_ghost")) > 0; }
qboolean SV_CallvoteEnabled(char *t) { tf("SV_CallvoteEnabled %s", t); return rn(5) != 0; }
qboolean SV_CheckCallvoteArgs(void) { tf("SV_CheckCallvoteArgs"); return rn(5) != 0; }
void SV_Heartbeat_f(void) { tf("SV_Heartbeat_f"); }
client_t *SV_GetPlayerByParam(const char *s) { int i = atoi(s); tf("SV_GetPlayerByParam %s", s); return i < 0 || i >= nslots || !SS_->clients[i].state ? NULL : &SS_->clients[i]; }
static int squeezed; /* a gamestate out by the commands before it */
void SV_UpdateServerCommandsToClient(client_t *c, msg_t *m) {
	int n = (int)((unsigned)c->reliableSequence - (unsigned)c->reliableAcknowledge);
	tf("SV_UpdateServerCommandsToClient %d", n);
	for (; n > 0; n--) { int i = c->reliableSequence - n + 1; MSG_WriteByte(m, svc_serverCommand); MSG_WriteLong(m, i); MSG_WriteString(m, c->reliableCommands[i & (MAX_RELIABLE_COMMANDS - 1)]); }
	c->reliableSent = c->reliableSequence;
	if (m->overflowed) squeezed = 1;
}
static netchan_buffer_t *queued(int *n, client_t *c) { netchan_buffer_t *q, *last = NULL; for (*n = 0, q = c->netchan_start_queue; q; last = q, q = q->next) ++*n; return last; }
void SV_SendMessageToClient(msg_t *m, client_t *c) {
	int n;
	tf("SV_SendMessageToClient %d %d %d", num(c), m->cursize, m->overflowed);
	if (squeezed && !m->overflowed) HIT(19);
	squeezed = 0;
	th(m->data, m->bit & 7 ? m->cursize : m->cursize - 1); sent++;
	if (c->netchan.unsentFragments) {
		netchan_buffer_t *b = Z_Malloc(sizeof(*b)), *last = queued(&n, c);
		if (last) last->next = b; else c->netchan_start_queue = b;
		c->netchan_end_queue = &b->next;
		return;
	}
	if (m->cursize >= FRAG) c->netchan.unsentFragments = qtrue;
	c->netchan.outgoingSequence++;
}
void SV_SendClientSnapshot(client_t *c) { tf("SV_SendClientSnapshot %d", num(c)); }

/* a client the game, or somebody's command to it, throws out or floods */
static int depth, toolong;
static void mischief(int n) {
	if (depth) return;
	depth = 1;
	switch (rn(60)) {
	case 0: case 1: HIT(59); CALL(SV_DropClient)(&SS_->clients[n], "kicked"); break;
	case 2: CALL(SV_DropClient)(&SS_->clients[rn(nslots)], "kicked"); break;
	case 3: { int i, k = rn(140); for (i = 0; i < k; i++) SV_SendServerCommand(rn(3) ? NULL : &SS_->clients[n], "cs %d x", i); break; }
	}
	depth = 0;
}
intptr_t QDECL VM_Call(vm_t *vm, int call, ...) {
	int n; va_list ap;
	va_start(ap, call); n = va_arg(ap, int);
	if (call == GAME_CLIENT_CONNECT) { int first = va_arg(ap, int), bot = va_arg(ap, int); tf("CONNECT %d %d %d", n, first, bot); } else tf("VM_Call %d %d", call, n);
	va_end(ap);
	if (call == GAME_CLIENT_COMMAND) { tf("%s: %s", Cmd_Argv(0), Cmd_ArgsFrom(1)); if (SS_->clients[n].state != CS_ACTIVE && strcmp(Cmd_Argv(0), "ready")) { /* that one comes in pairs */ fprintf(stderr, "command %s for a client outside the game\n", Cmd_Argv(0)); abort(); } }
	if (call == GAME_CLIENT_CONNECT) {
		client_t *c = &SS_->clients[n];
		if (rn(12) == 0) return 77;
		if (rn(12) == 0) { toolong = 1; memset(c->userinfo, 'a', 1015); memcpy(c->userinfo, "\\name\\", 6); c->userinfo[1015] = 0; Info_RemoveKey(c->userinfo, "ip"); }
		return 0;
	}
	if (call == GAME_CLIENT_THINK) { HIT(47); SV_GameClientNum(n)->stats[0] = rn(3) ? rn(100) : (int)rnd(); }
	if (call != GAME_CLIENT_DISCONNECT) mischief(n);
	return 0;
}
char *VM_ExplicitArgString(vm_t *vm, intptr_t p) { tf("VM_ExplicitArgString %d", (int)p); return "banned"; }

/* ---- what the two sides are asked ------------------------------------- */
static client_t *client(void) { return &SS_->clients[rn(nslots)]; }
static void text(char *out, int len) { int i; for (i = 0; i < len; i++) out[i] = rn(6) ? 'a' + rn(26) : " $!\\/;:\n\t,.0"[rn(12)]; out[len] = 0; }
static char *userinfo(client_t *c, int from_connect, netadr_t from) {
	static char u[4000];
	int i, k;
	u[0] = 0;
#define ADD(fmt, ...) sprintf(u + strlen(u), fmt, __VA_ARGS__)
	if (from_connect) {
		k = rn(12) ? 0 : rn(9999);
		for (i = 0; i < MAX_CHALLENGES; i++) if (NET_CompareAdr(from, SS_->challenges[i].adr)) { if (rn(12)) k = SS_->challenges[i].challenge; break; }
		ADD("\\protocol\\%d\\challenge\\%d\\qport\\%d", rn(20) ? PROTOCOL_VERSION : 67, k, 1 + rn(2));
		if (rn(3) == 0) ADD("\\password\\%s", rn(2) ? "secret" : "guess");
	}
	ADD("\\name\\player%d", rn(5));
	if (rn(3)) ADD("\\rate\\%d", rn(4) ? rn(120000) : rn(4) ? 25000 : -5);
	if (rn(3)) ADD("\\cl_guid\\%s", rn(4) ? "0123456789ABCDEF0123456789ABCDEF" : rn(2) ? "0123456789abcdef0123456789abcdef" : "1");
	if (rn(4) == 0) ADD("\\ip\\%s", rn(3) ? "1.2.3.4" : "");
	if (rn(2)) ADD("\\cg_ghost\\%d", rn(2));
	if (rn(4) == 0) ADD("\\handicap\\%d", rn(100));
	if (rn(9) == 0) { k = rn(3) ? 900 + rn(110) : rn(900); i = strlen(u); while (i < k) { ADD("\\%c\\", 'a' + rn(26)); k -= 3; for (i = rn(90); i > 0; i--) strcat(u, "x"); i = strlen(u); } if (strlen(u) > 1015) u[1015] = 0; }
	return u;
}
static char *command(client_t *c) {
	static char b[6000]; char t[1200]; int i, n, sum, p[8], k = rn(40);
	static const char *const pk[] = { "q3ut4/ut4_map.pk3", "q3ut4/zpak000.pk3", "q3ut4/small.pk3", "q3ut4/pak0.pk3", "missionpack/pak0.pk3", "q3ut4/gone.pk3", "q3ut4/empty.pk3", "q3ut4/server.cfg", "../x", "q3ut4/other.pk3", "", "Q3UT4/SMALL.PK3" };
	n = rn(5) ? rn(60) : rn(1000); text(t, n);
	switch (k) {
	case 0: case 1: case 2: sprintf(b, "userinfo \"%s\"", userinfo(c, 0, c->netchan.remoteAddress)); break;
	case 3: strcpy(b, rn(6) ? "stopdl" : "disconnect"); break;
	case 4: case 5: case 6:
		n = rn(5); sum = S_->checksumFeed ^ n;
		{ static const int s[] = { 111, 222, -333, 444, 555 }; int at = rn(5); for (i = 0; i < n; i++) { p[i] = rn(30) ? s[(at + i) % 5] : rn(2) ? 111 : 999; sum ^= p[i]; } }
		sprintf(b, "cp %d %d %d %s", S_->checksumFeedServerId - (rn(8) == 0), rn(20) ? 111 : 5, rn(20) ? 222 : 5, rn(20) ? "@" : "x");
		for (i = 0; i < n; i++) sprintf(b + strlen(b), " %d", p[i]);
		if (rn(30)) sprintf(b + strlen(b), " %d", rn(20) ? sum : sum + 1);
		if (rn(60) == 0) { strcpy(b, "cp 99999 111 222 @"); for (i = 0; i < 400; i++) strcat(b, " 1"); }
		break;
	case 7: strcpy(b, "vdr"); break;
	case 8: case 9: case 10: case 11: sprintf(b, "download %s", pk[rn(12)]); break;
	case 12: case 13: sprintf(b, "nextdl %d", rn(6) ? c->downloadClientBlock : rn(12) - 2); break;
	case 14: case 15: strcpy(b, "donedl"); break;
	case 16: case 17: strcpy(b, rn(2) ? "save" : "savepos"); break;
	case 18: case 19: case 35: strcpy(b, rn(2) ? "load" : "LoadPos"); break;
	case 20: case 21: sprintf(b, rn(4) ? "tell %d \"%s\"" : "tell %d", rn(6) - 1, t); break;
	case 22: sprintf(b, rn(4) ? "follow %d" : "follow", rn(6) - 1); break;
	case 23: case 24: case 25: case 26: sprintf(b, "%s %s%s", rn(2) ? "say" : "say_team", rn(3) ? "" : rn(2) ? "!help " : "\"  @x\" ", t); break;
	case 27: case 28: sprintf(b, "ut_radio %d %d \"%s\"", rn(9), rn(9), t); break;
	case 29: case 30: case 31: sprintf(b, rn(6) ? "callvote map ut4_casa" : "callvote"); break;
	case 32: { static const char many[] = "$a$b$c$d$e$f$gxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"; sprintf(b, "say \"%.*s\"", 250 + rn(12), &many[rn(2) ? rn(12) : 14]); break; }
	case 33: sprintf(b, "ut_radio 1 1 %.*s", 112 + rn(10), "yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy"); break;
	case 34: sprintf(b, "say $a $b $c $d $e $f%s", rn(2) ? " $g" : ""); break;
	case 36: b[0] = 0; break;
	default: sprintf(b, "team %s", t); break;
	}
	b[1000] = 0;
	return b;
}

static void change_client(int i) {
	client_t *c = &SS_->clients[i]; playerState_t *ps = SV_GameClientNum(i); int k, n;
	static const clientState_t st[] = { CS_ACTIVE, CS_ACTIVE, CS_ACTIVE, CS_PRIMED, CS_PRIMED, CS_CONNECTED, CS_ZOMBIE, CS_FREE };
	c->state = st[rn(8)];
	if (rn(4) == 0) { c->netchan.remoteAddress = address(); c->netchan.qport = 1 + rn(2); }
	if (rn(6) == 0) { memset(&c->netchan.remoteAddress, 0, sizeof(netadr_t)); c->netchan.remoteAddress.type = NA_BOT; }
	if (rn(4) == 0) { c->pureAuthentic = rn(2); c->gotCP = rn(2); }
	c->gentity = rn(4) ? SV_GentityNum(i) : NULL;
	if (rn(3) == 0) for (n = rn(3) ? rn(20) : rn(128); n > 0 && c->reliableSequence - c->reliableAcknowledge < 128; n--) { c->reliableSequence++; text(c->reliableCommands[c->reliableSequence & 127], rn(3) ? rn(60) : rn(1000)); }
	else c->reliableAcknowledge = c->reliableSequence - rn(4);
	if (c->reliableAcknowledge < 0) c->reliableAcknowledge = 0;
	c->lastReliableTime = rn(3) ? SS_->time - rn(1600) : (int)rnd();
	c->nextReliableUserTime = SS_->time + rn(400) - 200;
	c->lastConnectTime = SS_->time - rn(5000);
	c->oldServerTime = rn(2) ? 0 : rn(1000);
	c->snapshotMsec = rn(6) ? 1 + rn(1000) : (int)rnd(); c->rate = rn(5) ? rn(100000) : rn(2) ? 0 : (int)rnd();
	c->ready = rn(3) == 0; c->ghost = rn(2); c->demo_recording = rn(8) == 0;
	c->lastUsercmd.serverTime = S_->time - rn(300);
	for (k = 0; k < 3; k++) { ps->origin[k] = rn(3) ? (float)rn(4000) / 8 : 0; ps->velocity[k] = rn(12) ? 0 : 5; ps->viewangles[k] = (float)rn(720) - 360; c->savedPositionAngle[k] = rn(9) ? (float)rn(720) : 1e30f; c->savedPosition[k] = rn(3) ? (float)rn(999) : 0; }
	if (rn(60) == 0) { unsigned nan = 0x7fc00000; memcpy(&c->savedPositionAngle[0], &nan, 4); }
	ps->pm_type = rn(9) == 0; ps->pm_flags = rn(6) ? 0 : PMF_DUCKED; ps->groundEntityNum = rn(6) ? ENTITYNUM_WORLD : 3; ps->persistant[3] = rn(4) ? rn(3) : TEAM_SPECTATOR;
	ps->powerups[MAX_POWERUPS - 1] = rnd(); ps->stats[0] = rn(100);
	SV_GentityNum(i)->s.number = rn(20) ? i : rn(4);
}
static void change_cvars(void) {
	com_dedicated->integer = rn(4) ? 1 : rn(3); com_cl_running->integer = rn(4) == 0; com_sv_running->integer = 1;
	sv_fps->integer = rn(6) ? 20 : rn(3) * 1000 - 1; SS_->numClients = nslots = 1 + rn(MAXC);
	if (rn(2)) SS_->numClients = nslots = MAXC;
	sv_minRate->integer = rn(3) ? 0 : rn(2) ? rn(3000) : 95000; sv_maxRate->integer = rn(3) ? 0 : rn(2) ? rn(3000) - 500 : rn(95000);
	sv_lanForceRate->integer = rn(3); sv_floodProtect->integer = rn(4) != 0; sv_checkClientGuid->integer = rn(2); sv_reconnectlimit->integer = rn(4);
	sv_clientsPerIp->integer = rn(3) ? 0 : 1 + rn(2); sv_minPing->value = rn(6) ? 0 : rn(60); sv_maxPing->value = rn(6) ? 0 : rn(60);
	sv_privatePassword->string = "secret"; sv_privateClients->integer = rn(4) ? 0 : rn(3) ? rn(6) : -2; sv_mapname->string = "ut4_casa";
	sv_dropSuffix->string = rn(8) ? "visit us" : NULL; sv_dropSignature->string = "the admins"; sv_gametype->integer = rn(2) ? GT_JUMP : GT_CTF;
	sv_allowDownload->integer = rn(6) ? DLF_ENABLE : rn(8); sv_pure->integer = rn(3) != 0; sv_hideChatCmd->integer = rn(2); sv_disableRadio->integer = rn(3) == 0;
	sv_callvoteWaitTime->integer = rn(3) ? rn(300) : 3; sv_ghostRadius->value = (float)rn(1200); sv_noStamina->integer = rn(3) == 0; sv_noKnife->integer = rn(3) == 0;
}

static char result[2][256];
static const char *opname;

/* a message as a client writes it, or nearly */
static void packet(client_t *c) {
	static byte buf[MAX_MSGLEN]; msg_t m; usercmd_t cmds[40], none; int i, n, seq, ack, rel, key, big = rn(25) == 0;
	MSG_Init(&m, buf, sizeof(buf)); MSG_Bitstream(&m);
	MSG_WriteLong(&m, rn(8) ? S_->serverId : S_->serverId - rn(5) + 1);
	ack = rn(12) ? c->netchan.outgoingSequence - rn(4) + 1 : rn(3) ? 0x7fffffff : -1 - rn(5); MSG_WriteLong(&m, ack);
	rel = rn(12) ? c->reliableSequence - rn(1 + (c->reliableSequence < 5 ? c->reliableSequence : 5)) : c->reliableSequence + rn(300) - 140; MSG_WriteLong(&m, rel);
	seq = c->lastClientCommand;
	if (rn(2) || big) {
		const char *again = rn(2) ? "donedl" : "userinfo \\name\\a";
		for (n = big ? 30 + rn(500) : 1 + rn(3); n > 0; n--) {
			if (rn(20) || big) seq++; else seq += rn(3) - (rn(2));
			if (m.cursize > 14000) break;
			MSG_WriteByte(&m, clc_clientCommand); MSG_WriteLong(&m, seq); MSG_WriteString(&m, big ? again : command(c));
		}
	}
	if (rn(5)) {
		memset(cmds, 0, sizeof(cmds)); memset(&none, 0, sizeof(none));
		key = S_->checksumFeed ^ ack ^ Com_HashKey(c->reliableCommands[rel & (MAX_RELIABLE_COMMANDS - 1)], 32);
		n = rn(12) ? 1 + rn(5) : rn(40);
		MSG_WriteByte(&m, rn(2) ? clc_move : clc_moveNoDelta); MSG_WriteByte(&m, n);
		for (i = 0; i < n; i++) {
			cmds[i].serverTime = S_->time + i * 8 - rn(100); cmds[i].angles[0] = rn(65536); cmds[i].forwardmove = rn(255) - 127; cmds[i].buttons = rn(4096); cmds[i].weapon = rn(20);
			MSG_WriteDeltaUsercmdKey(&m, key, i ? &cmds[i - 1] : &none, &cmds[i]);
		}
	}
	MSG_WriteByte(&m, rn(15) ? clc_EOF : rn(256));
	if (rn(15) == 0) m.cursize = rn(m.cursize);
	if (rn(15) == 0) for (n = rn(4); n >= 0; n--) buf[rn(m.cursize + 1)] = rnd();
	m.readcount = 0; m.bit = 0; m.maxsize = sizeof(buf);
	CALL(SV_ExecuteClientMessage)(c, &m);
	Com_sprintf(result[side], sizeof(result[side]), "%d %d", m.readcount, m.bit);
}

static void op(void) {
	server_t *S = S_; serverStatic_t *SS = SS_; client_t *c; netadr_t from; int k = rn(100), i, n;
	memset(result[side], 0, sizeof(result[0])); depth = 0; sent = 0; squeezed = 0; toolong = 0;
	SS->time += rn(6) ? rn(60) : rn(4000); S->time += rn(60);
	noqvm = rn(60) == 0; c = client(); Cmd_TokenizeString("stale tokens here");
	if (k < 6) { opname = "challenge"; HIT(58); CALL(SV_GetChallenge)(address()); }
	else if (k < 8) {
		static const char *const an[] = { "demo", "accept", "unknown \"go away\"", "unknown", "deny" };
		opname = "authorize"; from = address(); i = rn(MAX_CHALLENGES); for (n = 0; n < MAX_CHALLENGES && rn(5); n++) if (SS->challenges[n].adr.type) { i = n; break; }
		Cmd_TokenizeString(va("ipauthorize %d %s", SS->challenges[i].challenge, an[rn(5)])); if (NET_CompareBaseAdr(from, SS->authorizeAddress)) HIT(54);
		CALL(SV_AuthorizeIpPacket)(from);
	} else if (k < 24) { opname = "connect"; from = address(); if (rn(3) == 0) { CALL(SV_GetChallenge)(from); SS->time += rn(80); } Cmd_TokenizeString(va("connect \"%s\"", userinfo(NULL, 1, from))); CALL(SV_DirectConnect)(from); if (toolong) HIT(14); }
	else if (k < 60) { opname = "packet"; if (c->state <= CS_ZOMBIE) c->state = rn(4) ? CS_ACTIVE : CS_PRIMED; i = c->pureAuthentic; packet(c); if (!i && c->pureAuthentic) HIT(32); }
	else if (k < 70) {
		static byte buf[MAX_MSGLEN]; msg_t m;
		opname = "download"; for (n = 0; n < MAXC; n++) if (SS->clients[n].download && n < nslots && rn(3)) c = &SS->clients[n];
		MSG_Init(&m, buf, sizeof(buf)); m.allowoverflow = qtrue; for (n = rn(3) ? 0 : rn(16000); n > 0; n--) MSG_WriteByte(&m, 0);
		n = c->downloadXmitBlock;
		if (rn(3) == 0 && c->download) { SS->time = c->downloadSendTime + 1000 + rn(2); if (c->downloadXmitBlock == c->downloadCurrentBlock && c->downloadClientBlock != c->downloadCurrentBlock && SS->time - c->downloadSendTime > 1000) HIT(31); }
		CALL(SV_WriteDownloadToClient)(c, &m);
		if (c->download && m.cursize > 12000) HIT(30);
		if (m.overflowed && c->downloadXmitBlock != n) { fprintf(stderr, "a block was lost\n"); abort(); }
		th(buf, m.bit & 7 ? m.cursize : m.cursize - 1); Com_sprintf(result[side], 256, "%d %d", m.cursize, m.overflowed);
		if (c->download && rn(4)) { HIT(60); CALL(SV_ExecuteClientCommand)(c, va("nextdl %d", c->downloadClientBlock), qtrue); }
	} else if (k < 76) { opname = "command"; CALL(SV_ExecuteClientCommand)(c, command(c), rn(5) != 0); }
	else if (k < 78) { opname = "drop"; CALL(SV_DropClient)(c, "timed out"); }
	else if (k < 79) { opname = "auth drop"; HIT(63); CALL(SV_Auth_DropClient)(c, "auth", "banned for a day"); }
	else if (k < 81) { usercmd_t u; memset(&u, 0, sizeof(u)); u.serverTime = rnd(); opname = "think"; CALL(SV_ClientThink)(c, &u); }
	else if (k < 82) { opname = "enter"; CALL(SV_ClientEnterWorld)(c, NULL); }
	else if (k < 84) { opname = "userinfo"; Q_strncpyz(c->userinfo, userinfo(c, 0, c->netchan.remoteAddress), sizeof(c->userinfo)); CALL(SV_UserinfoChanged)(c); }
	else if (k < 86) { opname = "guid"; i = CALL(SV_ApproveGuid)(rn(2) ? "0123456789ABCDEF0123456789ABCDEF" : rn(2) ? "0123456789ABCDEF0123456789ABCDEG" : "0123456789ABCDEF0123456789ABCDEF0"); Com_sprintf(result[side], 256, "%d", i); }
	else if (k < 91) { opname = "fragments"; netchan_buffer_t *q = c->netchan_start_queue; if (q) { c->netchan_start_queue = q->next; if (!q->next) c->netchan_end_queue = &c->netchan_start_queue; Z_Free(q); } else c->netchan.unsentFragments = qfalse; }
	else if (k < 92) {
		opname = "backlog"; if (c->state == CS_ZOMBIE || c->state == CS_FREE) c->state = CS_CONNECTED;
		for (n = rn(100); n > 0 && c->reliableSequence - c->reliableAcknowledge < 100; n--) { c->reliableSequence++; text(c->reliableCommands[c->reliableSequence & 127], 300 + rn(700)); }
		CALL(SV_ExecuteClientCommand)(c, "donedl", qtrue);
	} else if (k < 97) { opname = "client"; change_client(num(c)); }
	else if (k < 98) { opname = "cvars"; for (n = nslots, change_cvars(); n > nslots; n--) SS_->numClients = nslots = n; }
	else { opname = "level"; S->serverId += 1 + rn(3); S->restartedServerId = S->serverId - rn(3); if (rn(2)) S->checksumFeedServerId = S->serverId; S->checksumFeed = rnd(); S->state = rn(12) ? SS_GAME : SS_LOADING; S->lastVoteTime = rn(2) ? 0 : SS->time - rn(1000); }
}

static int owned_blocks(void) { int i, j, n, t = 0; for (i = 0; i < MAXC; i++) { client_t *c = &SS_->clients[i]; queued(&n, c); t += n; for (j = 0; j < MAX_DOWNLOAD_WINDOW; j++) t += c->downloadBlocks[j] != NULL; } return t; }
static int owned_files(void) { int i, t = 0; for (i = 0; i < MAXC; i++) t += SS_->clients[i].download != 0; return t; }

/* without what lies between its fields */
static void tidy(netadr_t *a) { netadr_t t; memset(&t, 0, sizeof(t)); t.type = a->type; memcpy(t.ip, a->ip, sizeof(t.ip)); t.port = a->port; memcpy(a, &t, sizeof(t)); }

static int compare(char *why, int len, int full) {
	static client_t a, b; int i, j, k;
	if (hash[0] != hash[1]) { Com_sprintf(why, len, "%s: the calls differ", opname); return 1; }
	if (strcmp(errtext[0], errtext[1])) { Com_sprintf(why, len, "%s: error '%s' / '%s'", opname, errtext[0], errtext[1]); return 1; }
	if (memcmp(result[0], result[1], sizeof(result[0]))) { Com_sprintf(why, len, "%s: result %s / %s", opname, result[0], result[1]); return 1; }
	if (live[0] != live[1] || opened[0] != opened[1]) { Com_sprintf(why, len, "%s: %d / %d blocks, %d / %d files", opname, live[0], live[1], opened[0], opened[1]); return 1; }
	if (!full) return 0;
	if (sv.lastVoteTime != ref_sv.lastVoteTime || sv.state != ref_sv.state) { Com_sprintf(why, len, "%s: sv", opname); return 1; }
	for (i = 0; i < MAX_CHALLENGES; i++) { tidy(&svs.challenges[i].adr); tidy(&ref_svs.challenges[i].adr); }
	if (memcmp(svs.challenges, ref_svs.challenges, sizeof(svs.challenges))) { Com_sprintf(why, len, "%s: the challenges", opname); return 1; }
	if (memcmp(gents[0], gents[1], 64 * sv.gentitySize)) { Com_sprintf(why, len, "%s: the game's entities", opname); return 1; }
	if (memcmp(gclients[0], gclients[1], MAXC * sv.gameClientSize)) { Com_sprintf(why, len, "%s: the game's clients", opname); return 1; }
	for (i = 0; i < MAXC; i++) {
		client_t *p[2] = { &ref_svs.clients[i], &svs.clients[i] }, *t[2] = { &a, &b };
		for (j = 0; j < 2; j++) {
			netchan_buffer_t *last; int n;
			side = j; memcpy(t[j], p[j], sizeof(a)); tidy(&t[j]->netchan.remoteAddress); last = queued(&n, p[j]);
			t[j]->netchan_start_queue = (void *)(size_t)n;
			t[j]->netchan_end_queue = (void *)(size_t)(!p[j]->netchan_end_queue ? 0 : p[j]->netchan_end_queue == &p[j]->netchan_start_queue ? 1 : last && p[j]->netchan_end_queue == &last->next ? 2 : 3);
			t[j]->gentity = (void *)(size_t)(p[j]->gentity ? 1 + ((byte *)p[j]->gentity - gents[j]) / S_->gentitySize : 0);
			for (k = 0; k < MAX_DOWNLOAD_WINDOW; k++) t[j]->downloadBlocks[k] = p[j]->downloadBlocks[k] ? (void *)1 : NULL;
		}
		for (k = 0; k < MAX_DOWNLOAD_WINDOW; k++) if (p[0]->downloadBlocks[k] && p[1]->downloadBlocks[k] && memcmp(p[0]->downloadBlocks[k], p[1]->downloadBlocks[k], MAX_DOWNLOAD_BLKSIZE)) { Com_sprintf(why, len, "%s: block %d", opname, k); return 1; }
		if (memcmp(&a, &b, sizeof(a))) {
			size_t o; for (o = 0; ((char *)&a)[o] == ((char *)&b)[o]; o++) {}
			Com_sprintf(why, len, "%s: client %d, byte %d (userinfo %d, commands %d, after them %d, download %d, frames %d, netchan %d)", opname, i, (int)o, (int)offsetof(client_t, userinfo), (int)offsetof(client_t, reliableCommands), (int)offsetof(client_t, reliableSequence), (int)offsetof(client_t, downloadName), (int)offsetof(client_t, frames), (int)offsetof(client_t, netchan)); return 1; }
	}
	return 0;
}

/* what holds whatever both sides do */
static int sound(char *why, int len, int injected) {
	int i, n, lost;
	for (side = 0; side < 2; side++) {
		lost = live[side] - owned_blocks() + 1000 * (opened[side] - owned_files());
		if (injected) adrift[side] = lost; /* cut short anywhere */
		if (lost != adrift[side]) { Com_sprintf(why, len, "%s: side %d has %d blocks and %d files, the clients %d and %d", opname, side, live[side], opened[side], owned_blocks(), owned_files()); return 1; }
		if (!injected && errtext[side][0] && !strstr(errtext[side], "server is full on local connect")) { Com_sprintf(why, len, "%s: side %d: error '%s'", opname, side, errtext[side]); return 1; }
		for (i = 0; i < MAXC; i++) { queued(&n, &SS_->clients[i]); if (n > 4) { Com_sprintf(why, len, "%s: side %d: %d messages waiting for client %d", opname, side, n, i); return 1; } }
	}
	if (sent > 6) { Com_sprintf(why, len, "%s: %d messages sent at once", opname, sent); return 1; }
	return 0;
}

static char *strings[4];
static void setup(void) {
	server_t *S = S_; serverStatic_t *SS = SS_; int i, n;
	memset(S, 0, sizeof(*S)); memset(SS, 0, sizeof(*SS)); memset(files[side], 0, sizeof(files[0]));
	live[side] = opened[side] = adrift[side] = 0;
	S->gentitySize = sizeof(sharedEntity_t) + 64; S->gameClientSize = sizeof(playerState_t) + 64;
	gents[side] = calloc(64, S->gentitySize); gclients[side] = calloc(MAXC, S->gameClientSize); clbuf[side] = calloc(MAXC + 60, sizeof(client_t));
	SS->clients = clbuf[side]; SS->time = 100000 + rn(100000); S->time = 5000 + rn(10000); S->serverId = 100 + rn(50); S->restartedServerId = S->serverId - rn(3); S->checksumFeedServerId = S->serverId - rn(2); S->checksumFeed = rnd(); S->state = SS_GAME;
	if (rn(2)) SS->authorizeAddress = address();
	n = rn(3) ? 2000 : rn(3) ? 12000 : 30000;
	for (i = 0; i < 4; i++) { if (!side) { strings[i] = malloc(n / 4 + 1); memset(strings[i], 'a' + i, n / 4); strings[i][n / 4] = 0; } }
	for (i = 0; i < MAX_CONFIGSTRINGS; i++) S->configstrings[i] = i % 256 == 3 ? strings[i / 256] : "";
	for (i = 0; i < 64; i++) { if (rn(3) == 0) { S->svEntities[i].baseline.number = i; S->svEntities[i].baseline.eType = rn(9); S->svEntities[i].baseline.pos.trBase[0] = (float)rn(999); } SV_GentityNum(i)->s.number = i; }
	SS_->numClients = nslots = MAXC; change_cvars(); SS_->numClients = nslots = MAXC;
	for (i = 0; i < MAXC; i++) { SS->clients[i].netchan_end_queue = &SS->clients[i].netchan_start_queue; SS->clients[i].netchan.outgoingSequence = 1; change_client(i); }
}
static void teardown(void) {
	int i, j;
	for (side = 0; side < 2; side++) {
		for (i = 0; i < MAXC; i++) { client_t *c = &SS_->clients[i]; netchan_buffer_t *q = c->netchan_start_queue, *n; for (; q; q = n) { n = q->next; free(q); } for (j = 0; j < MAX_DOWNLOAD_WINDOW; j++) free(c->downloadBlocks[j]); }
		free(gents[side]); free(gclients[side]); free(clbuf[side]);
	}
	for (i = 0; i < 4; i++) free(strings[i]);
}

/* sv_maxclients is only for the next map: before every operation each side finds
 * another wrong number in it, so whatever goes by it does different things */
static int decoy(int i, int n) { unsigned h = (i + 1) * 2654435761u; int d[7] = { n, n - 1, 0, -1, n + 1, 64, 1 << 20 }; return d[((h >> 16) % 7 + (side ? 1 + (h >> 8) % 6 : 0)) % 7]; }
int client_run(unsigned s, int nops, int verb, int often, char *why, int whylen) {
	int i, bad = 0; unsigned long long keep;
	verbose = verb; fail_at = 0;
	for (side = 0; side < 2; side++) { hash[side] = 1; errtext[side][0] = 0; seed(s); setup(); }
	seed(s ^ 0x5555);
	for (i = 0; i < nops && !bad; i++) {
		unsigned os = rnd(); int inject = rn(25) == 0 ? 1 + rn(30) : 0;
		keep = rs; memcpy(cvsave, cv, sizeof(cv)); nslots_save = nslots;
		for (side = 0; side < 2; side++) {
			memcpy(cv, cvsave, sizeof(cv)); SS_->numClients = nslots = nslots_save; sv_maxclients->integer = decoy(i, nslots); calls = 0; fail_at = inject; hash[side] = 1; errtext[side][0] = 0;
			seed(os); srand(os);
			if (setjmp(jb) == 0) op();
			sv_maxclients->integer = 0;
		}
		client_stats[0]++; fail_at = 0;
		if (verbose > 1) fprintf(stderr, "op %d: %s%s\n", i, opname, errtext[0][0] ? va(" (error: %s)", errtext[0]) : "");
		bad = compare(why, whylen, often || i % 16 == 15 || i == nops - 1) || sound(why, whylen, !strcmp(errtext[0], "injected"));
		rs = keep;
	}
	teardown();
	return bad ? i : 0;
}
