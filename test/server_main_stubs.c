/* The engine around the server's main loop and operator commands
 * (src/server/main_test.zig): the network, files, cvars, the game and the rest
 * of the server, which answer at random but the same for both sides, and note
 * every call.  Side 0 is the C (ref_*), side 1 the Zig.  The command tokenizer
 * and buffer are the engine's own (but each side's commands go to a table of
 * its own), and so is the C that formats for the Zig (code/server/sv_varargs.c). */
#include "../code/server/server.h"
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <math.h>

#define MAXC 6
extern server_t ref_sv;
extern serverStatic_t ref_svs;
extern vm_t *ref_gvm;

static int side, verbose;
int main_stats[160];
static const char *stat_names[160] = { "operations", "injected errors", "status sent", "info sent", "blocked: same network", "blocked: flood",
	"blocked: not IPv4", "challenge too long", "rcon runs a command", "rcon: bad password", "rcon: too soon", "rcon: from the allowed address",
	"rcon: from this machine", "recovery: password sent", "recovery: bad", "recovery: too soon", "no rcon password", "connect decompressed",
	"auth packet", "auth packet from elsewhere", "bad connectionless packet", "packet for a client", "port fixed up", "packet from nobody",
	"zombie's packet", "dropped for commands", "command too long", "broadcast print", "log line", "log line cut", "log time past 999 minutes",
	"position loaded", "position saved", "position file without an end", "vote enabled", "vote arguments good", "vote arguments bad", "heartbeat sent",
	"master resolved", "master unresolved", "pings", "bot ping", "timed out", "zombie freed", "paused", "unpaused", "auto demo", "game frames",
	"frame sleeps", "killserver", "time wrap", "snapshot entities wrap", "map restart", "serverinfo", "systeminfo", "timescale fixed", "sv_fps fixed",
	"veto", "frame paused", "server not running", "rcon in quotes or spaced", "ping over 999", "getinfo with reserved slots below 0", "recovery password missing",
	"drdos from LAN",
	/* 65: the operator's commands */
	"command run", "bad client slot", "client slot past 9 digits", "client slot not connected", "no client matches", "several clients match",
	"no client given", "no map matches", "several maps match", "more maps than shown", "no map list", "map restart: variables changed",
	"map restart: client denied", "usage printed", "kicked", "kicked with a reason", "teleported to a place", "teleported to a player",
	"position printed", "client command sent", "spoofed", "cvar forced", "forced cvar too long", "forced cvar bad characters",
	"status: connecting", "status: zombie", "status: ping", "said", "say past 1024", "lone quote", "told", "userinfo dumped",
	"serverinfo printed", "systeminfo printed", "killed the server", "heartbeat command", "sector list", "map spawned",
	"devmap: cheats", "spmap: latched", "map restart delayed", "map restart now", "map restart twice in a frame",
	"map restart already pending", "client entered world without a command", "client entered world", "demo started",
	"demo already recording", "demo of one not active", "demo of a bot", "demo file not opened", "demo not named", "demo stopped",
	"demo not recorded", "named demo", "demo name taken", "demo written", "demo skips connectionless", "demo stopped by a drop",
	"auth whois", "auth ban", "auth disabled", "commands added without dedicated", "commands added", "unknown command",
	"command with the server not running", "client found by auth name", "map found exactly", "forcecvar removes a key", 0 };
const char *main_stat_name(int i) { return i < 160 ? stat_names[i] : 0; }
#define HIT(i) do { if (!side) main_stats[i]++; } while (0)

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
	static char b[40000]; va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	note(b);
	if (++calls == fail_at) { HIT(1); boom("injected"); }
}
static int rcon_printed;
static void seen(const char *f) {
	if (strstr(f, "Rcon from") || strstr(f, "Bad rcon from") || strstr(f, "Rcon recovery from") || strstr(f, "Bad rcon recovery from")) rcon_printed = 1;
	static const struct { const char *s; int i; } t[] = {
		{ "Detected flood", 5 }, { "Possible DRDoS", 4 }, { "Bad rcon from", 9 }, { "Rcon from", -1 }, { "Bad rcon recovery from", 14 },
		{ "rconpassword: %s", 13 }, { "No rconpassword set", 16 }, { "No rcon recovery password", 63 }, { "AUTH not from", 19 }, { "bad connectionless", 20 },
		{ "fixing up a translated port", 22 }, { "===== pending server commands", 25 }, { "broadcast: ", 27 }, { "resolved to", 38 },
		{ "Couldn't resolve", 39 }, { "Sending heartbeat", 37 }, { "Going from CS_ZOMBIE to CS_FREE", 43 },
		{ "Bad client slot: %i", 66 }, { "Bad client slot: %s", 67 }, { "is not connected", 68 }, { "No client found matching", 69 },
		{ "Multiple clients found", 70 }, { "No client specified", 71 }, { "Could not find any map", 72 }, { "Maps found matching", 73 },
		{ "...and more", 74 }, { "Could not retrieve maplist", 75 }, { "variable change -- restarting", 76 }, { "- denied!", 77 },
		{ "Usage:", 78 }, { "%3i - %12f", 83 }, { "Info string length exceeded", 87 }, { "Can't use keys or values", 88 },
		{ "CNCT", 89 }, { "ZMBI", 90 }, { "%4i ", 91 }, { "Server info settings", 97 }, { "System info settings", 98 },
		{ "startserverdemo: recording", 111 }, { "is already being recorded", 112 }, { "startserverdemo: %s is not active", 113 },
		{ "is a bot", 114 }, { "could not open", 115 }, { "could not name a demo", 116 }, { "stopped recording", 117 },
		{ "is not being recorded", 118 }, { "Ignored connectionless packet", 122 }, { "Auth services are disabled", 126 },
		{ "Server is not running", 130 } };
	int i;
	for (i = 0; i < (int)(sizeof(t) / sizeof(t[0])); i++) if (t[i].i >= 0 && strstr(f, t[i].s)) HIT(t[i].i);
	if (!strcmp(f, "userinfo\n")) HIT(96);
}

/* ---- redirected prints, as common.c does them --------------------------- */
static char *rd_buffer; static int rd_buffersize; static void (*rd_flush)(char *);
void Com_BeginRedirect(char *buffer, int buffersize, void (*flush)(char *)) {
	tf("Com_BeginRedirect %d", buffersize);
	if (!buffer || !buffersize || !flush) return;
	rd_buffer = buffer; rd_buffersize = buffersize; rd_flush = flush; *rd_buffer = 0;
}
void Com_EndRedirect(void) { tf("Com_EndRedirect"); if (rd_flush) rd_flush(rd_buffer); rd_buffer = NULL; rd_buffersize = 0; rd_flush = NULL; }
#define FMT(b) char b[40000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap)
void QDECL Com_Printf(const char *fmt, ...) {
	FMT(b); seen(fmt); tf("print %s", b);
	if (rd_buffer) {
		if ((strlen(b) + strlen(rd_buffer)) > (size_t)(rd_buffersize - 1)) { rd_flush(rd_buffer); *rd_buffer = 0; }
		Q_strcat(rd_buffer, rd_buffersize, b);
	}
}
void QDECL Com_DPrintf(const char *fmt, ...) { FMT(b); seen(fmt); tf("dprint %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) { FMT(b); note("ERROR"); th(&code, 4); note(b); boom(b); abort(); }

/* replies to getstatus and getinfo, to check SV_CheckDRDoS by */
#define NREPLY 256
static struct { int time; byte net[3]; int lan; } replies[2][NREPLY];
static int nreplies[2];
qboolean Sys_IsLANAddress(netadr_t a) { return a.type == NA_LOOPBACK || (a.type == NA_IP && a.ip[3] == 1); }
const char *NET_AdrToString(netadr_t a) {
	static char s[64];
	if (a.type == NA_LOOPBACK) return "loopback";
	if (a.type == NA_BOT) return "bot";
	if (a.type != NA_IP) return "bad";
	Com_sprintf(s, sizeof(s), "%i.%i.%i.%i:%hu", a.ip[0], a.ip[1], a.ip[2], a.ip[3], a.port);
	return s;
}
void QDECL NET_OutOfBandPrint(netsrc_t s, netadr_t a, const char *fmt, ...) {
	FMT(b);
	tf("oob %d %s to %s", s, b, NET_AdrToString(a));
	if (!strcmp(b, "disconnect")) HIT(23);
	if (!strncmp(b, "statusResponse", 14) || !strncmp(b, "infoResponse", 12)) {
		int n = nreplies[side]++ % NREPLY;
		HIT(b[0] == 's' ? 2 : 3);
		replies[side][n].time = (side ? &svs : &ref_svs)->time; memcpy(replies[side][n].net, a.ip, 3); replies[side][n].lan = Sys_IsLANAddress(a) || a.type != NA_IP;
	}
}
qboolean NET_CompareBaseAdr(netadr_t a, netadr_t b) {
	if (a.type != b.type) return qfalse;
	if (a.type == NA_LOOPBACK) return qtrue;
	return a.type == NA_IP && !memcmp(a.ip, b.ip, 4);
}
qboolean NET_CompareAdr(netadr_t a, netadr_t b) { if (a.type == NA_IP && a.port != b.port) return qfalse; return NET_CompareBaseAdr(a, b); }
qboolean NET_IsLocalAddress(netadr_t a) { return a.type == NA_LOOPBACK; }
/* names resolve to 9.9.9.9; "bad" and "" don't */
qboolean NET_StringToAdr(const char *s, netadr_t *a) {
	int ip[4], port = 0, n;
	tf("NET_StringToAdr %s", s);
	if (!strcmp(s, "localhost")) { memset(a, 0, sizeof(*a)); a->type = NA_LOOPBACK; return qtrue; }
	n = sscanf(s, "%d.%d.%d.%d:%d", &ip[0], &ip[1], &ip[2], &ip[3], &port);
	if (n < 4) {
		if (!s[0] || strstr(s, "bad")) { a->type = NA_BAD; return qfalse; }
		ip[0] = ip[1] = ip[2] = ip[3] = 9; if (strchr(s, ':')) port = atoi(strchr(s, ':') + 1);
	}
	memset(a, 0, sizeof(*a)); a->type = NA_IP; for (n = 0; n < 4; n++) a->ip[n] = (byte)ip[n];
	a->port = BigShort((short)(port ? port : 27960));
	return qtrue;
}
void NET_Sleep(int msec) { tf("NET_Sleep %d", msec); if (msec >= 0) HIT(48); }
void NetStats_ServerTick(int enabled) { tf("NetStats_ServerTick %d", enabled); }

/* ---- cvars ------------------------------------------------------------ */
#define NCV 72
static cvar_t cv[NCV], cvsave[NCV], cvafter[2][NCV];
static int nslots, nslots_save; /* svs.numClients */
cvar_t *com_dedicated, *com_cl_running, *com_sv_running, *com_timescale, *com_speeds, *cl_paused, *sv_paused, *cl_shownet, *com_developer;
int cvar_modifiedFlags, time_game;
static int env_save[2], env_after[2][2];
static const char *const cvar_names[] = {
	"sv_fps",
	"sv_netstats",
	"sv_timeout",
	"sv_zombietime",
	"sv_rconPassword",
	"sv_rconRecoveryPassword",
	"sv_rconAllowedSpamIP",
	"sv_privatePassword",
	"sv_allowDownload",
	"sv_maxclients",
	"sv_privateClients",
	"sv_hostname",
	"sv_reconnectlimit",
	"sv_showloss",
	"sv_padPackets",
	"sv_killserver",
	"sv_mapname",
	"sv_mapChecksum",
	"sv_serverid",
	"sv_minRate",
	"sv_maxRate",
	"sv_minPing",
	"sv_maxPing",
	"sv_gametype",
	"sv_pure",
	"sv_floodProtect",
	"sv_lanForceRate",
	"sv_strictAuth",
	"sv_clientsPerIp",
	"sv_demoNotice",
	"sv_tellPrefix",
	"sv_sayPrefix",
	"sv_demoFolder",
	"sv_authServerIP",
	"sv_auth_engine",
	"sv_disableRadio",
	"sv_callvoteWaitTime",
	"sv_ghostRadius",
	"sv_hideChatCmd",
	"sv_autoDemo",
	"sv_noStamina",
	"sv_noKnife",
	"sv_dropSuffix",
	"sv_dropSignature",
	"sv_checkClientGuid",
	"sv_antiWallhack",
	"sv_antiWallhackLead",
	"sv_antiWallhackSounds",
	"sv_antiWallhackLog",
	"sv_maxRewind",
	"sv_pingFloor",
	0 };
#define DEF(n) extern cvar_t *ref_##n;
DEF(sv_fps) DEF(sv_netstats) DEF(sv_timeout) DEF(sv_zombietime) DEF(sv_rconPassword) DEF(sv_rconRecoveryPassword) DEF(sv_rconAllowedSpamIP) DEF(sv_privatePassword) DEF(sv_allowDownload) DEF(sv_maxclients) DEF(sv_privateClients) DEF(sv_hostname) DEF(sv_reconnectlimit) DEF(sv_showloss) DEF(sv_padPackets) DEF(sv_killserver) DEF(sv_mapname) DEF(sv_mapChecksum) DEF(sv_serverid) DEF(sv_minRate) DEF(sv_maxRate) DEF(sv_minPing) DEF(sv_maxPing) DEF(sv_gametype) DEF(sv_pure) DEF(sv_floodProtect) DEF(sv_lanForceRate) DEF(sv_strictAuth) DEF(sv_clientsPerIp) DEF(sv_demoNotice) DEF(sv_tellPrefix) DEF(sv_sayPrefix) DEF(sv_demoFolder) DEF(sv_authServerIP) DEF(sv_auth_engine) DEF(sv_disableRadio) DEF(sv_callvoteWaitTime) DEF(sv_ghostRadius) DEF(sv_hideChatCmd) DEF(sv_autoDemo) DEF(sv_noStamina) DEF(sv_noKnife) DEF(sv_dropSuffix) DEF(sv_dropSignature) DEF(sv_checkClientGuid) DEF(sv_antiWallhack) DEF(sv_antiWallhackLead) DEF(sv_antiWallhackSounds) DEF(sv_antiWallhackLog) DEF(sv_maxRewind) DEF(sv_pingFloor)
extern cvar_t *ref_sv_master[MAX_MASTER_SERVERS];
/* src/net/netsim.zig; not called with sv_pingFloor 0: src/server/pingfloor_test.zig tests it */
long long NetSim_Now(void) { abort(); }
/* nor without sv_fairMode: src/server/fairmode_test.zig tests it */
void SV_ClientThink(client_t *c, usercmd_t *u) { abort(); }
void NetSim_HoldUntil(long long us) { abort(); }
void NetSim_SendAll(void) { abort(); }
static cvar_t *named(const char *n) {
	int i;
	for (i = 0; cvar_names[i]; i++) if (!Q_stricmp(n, cvar_names[i])) return &cv[i];
	if (!Q_stricmp(n, "sv_paused")) return sv_paused;
	if (!Q_stricmp(n, "timescale")) return com_timescale;
	for (i = 0; i < MAX_MASTER_SERVERS; i++) if (!Q_stricmp(n, sv_master[i]->name)) return sv_master[i];
	return NULL;
}
static void cvars_init(void) {
	int i, k = 0;
	static char master_names[MAX_MASTER_SERVERS][16];
	sv_fps = ref_sv_fps = &cv[k++];
	sv_netstats = ref_sv_netstats = &cv[k++];
	sv_timeout = ref_sv_timeout = &cv[k++];
	sv_zombietime = ref_sv_zombietime = &cv[k++];
	sv_rconPassword = ref_sv_rconPassword = &cv[k++];
	sv_rconRecoveryPassword = ref_sv_rconRecoveryPassword = &cv[k++];
	sv_rconAllowedSpamIP = ref_sv_rconAllowedSpamIP = &cv[k++];
	sv_privatePassword = ref_sv_privatePassword = &cv[k++];
	sv_allowDownload = ref_sv_allowDownload = &cv[k++];
	sv_maxclients = ref_sv_maxclients = &cv[k++];
	sv_privateClients = ref_sv_privateClients = &cv[k++];
	sv_hostname = ref_sv_hostname = &cv[k++];
	sv_reconnectlimit = ref_sv_reconnectlimit = &cv[k++];
	sv_showloss = ref_sv_showloss = &cv[k++];
	sv_padPackets = ref_sv_padPackets = &cv[k++];
	sv_killserver = ref_sv_killserver = &cv[k++];
	sv_mapname = ref_sv_mapname = &cv[k++];
	sv_mapChecksum = ref_sv_mapChecksum = &cv[k++];
	sv_serverid = ref_sv_serverid = &cv[k++];
	sv_minRate = ref_sv_minRate = &cv[k++];
	sv_maxRate = ref_sv_maxRate = &cv[k++];
	sv_minPing = ref_sv_minPing = &cv[k++];
	sv_maxPing = ref_sv_maxPing = &cv[k++];
	sv_gametype = ref_sv_gametype = &cv[k++];
	sv_pure = ref_sv_pure = &cv[k++];
	sv_floodProtect = ref_sv_floodProtect = &cv[k++];
	sv_lanForceRate = ref_sv_lanForceRate = &cv[k++];
	sv_strictAuth = ref_sv_strictAuth = &cv[k++];
	sv_clientsPerIp = ref_sv_clientsPerIp = &cv[k++];
	sv_demoNotice = ref_sv_demoNotice = &cv[k++];
	sv_tellPrefix = ref_sv_tellPrefix = &cv[k++];
	sv_sayPrefix = ref_sv_sayPrefix = &cv[k++];
	sv_demoFolder = ref_sv_demoFolder = &cv[k++];
	sv_authServerIP = ref_sv_authServerIP = &cv[k++];
	sv_auth_engine = ref_sv_auth_engine = &cv[k++];
	sv_disableRadio = ref_sv_disableRadio = &cv[k++];
	sv_callvoteWaitTime = ref_sv_callvoteWaitTime = &cv[k++];
	sv_ghostRadius = ref_sv_ghostRadius = &cv[k++];
	sv_hideChatCmd = ref_sv_hideChatCmd = &cv[k++];
	sv_autoDemo = ref_sv_autoDemo = &cv[k++];
	sv_noStamina = ref_sv_noStamina = &cv[k++];
	sv_noKnife = ref_sv_noKnife = &cv[k++];
	sv_dropSuffix = ref_sv_dropSuffix = &cv[k++];
	sv_dropSignature = ref_sv_dropSignature = &cv[k++];
	sv_checkClientGuid = ref_sv_checkClientGuid = &cv[k++];
	sv_antiWallhack = ref_sv_antiWallhack = &cv[k++];
	sv_antiWallhackLead = ref_sv_antiWallhackLead = &cv[k++];
	sv_antiWallhackSounds = ref_sv_antiWallhackSounds = &cv[k++];
	sv_antiWallhackLog = ref_sv_antiWallhackLog = &cv[k++];
	sv_maxRewind = ref_sv_maxRewind = &cv[k++];
	sv_pingFloor = ref_sv_pingFloor = &cv[k++];
	for (i = 0; i < MAX_MASTER_SERVERS; i++) { sprintf(master_names[i], "sv_master%d", i + 1); sv_master[i] = ref_sv_master[i] = &cv[k++]; sv_master[i]->name = master_names[i]; }
	com_dedicated = &cv[k++]; com_cl_running = &cv[k++]; com_sv_running = &cv[k++]; com_timescale = &cv[k++]; com_speeds = &cv[k++];
	cl_paused = &cv[k++]; sv_paused = &cv[k++]; cl_shownet = &cv[k++]; com_developer = &cv[k++];
	if (k > NCV) abort();
	for (i = 0; i < NCV; i++) if (!cv[i].string) cv[i].string = "";
}
void Cvar_Set(const char *n, const char *v) {
	cvar_t *c = named(n);
	tf("Cvar_Set %s %s", n, v);
	if (!Q_stricmp(n, "sv_cheats") && !strcmp(v, "1")) HIT(103);
	if (!c) return;
	c->integer = atoi(v); c->value = (float)atof(v); c->modified = qtrue;
	if (!v[0]) c->string = ""; else if (!strcmp(v, "0")) c->string = "0"; else if (!strcmp(v, "1")) c->string = "1"; else if (!strcmp(v, "10")) c->string = "10"; else c->string = "set";
}
void Cvar_Set2(const char *n, const char *v, qboolean f) {}
static cvar_t dummy_cvar;
cvar_t *Cvar_Get(const char *n, const char *v, int flags) { cvar_t *c = named(n); tf("Cvar_Get %s %s %d", n, v, flags); if (!c) { dummy_cvar.string = ""; c = &dummy_cvar; } return c; }
void Cvar_SetValue(const char *n, float v) { cvar_t *c = named(n); tf("Cvar_SetValue %s %g", n, v); if (c) { c->integer = (int)v; c->value = v; c->modified = qtrue; } }
void Cvar_SetLatched(const char *n, const char *v) { tf("Cvar_SetLatched %s %s", n, v); HIT(104); }
void Cvar_Update(vmCvar_t *v) {}
int Com_Filter(char *f, char *n, int c) { return 0; }
void Cvar_CommandCompletion(void (*f)(const char *)) {}
/* what the game's cvars read */
static struct { const char *name; char s[1100]; } vars[] = { { "g_log" }, { "g_logSync" }, { "g_allowPosSaving" }, { "g_persistentPositions" }, { "g_allowvote" },
	{ "g_gametype" }, { "ui_singlePlayerActive" }, { "g_needpass" }, { "fs_game" }, { "g_modversion" }, { "auth" }, { "mapname" }, { "g_doWarmup" }, { 0 } };
static char *var(const char *n) { int i; for (i = 0; vars[i].name; i++) if (!strcmp(n, vars[i].name)) return vars[i].s; return ""; }
char *Cvar_VariableString(const char *n) { tf("Cvar_VariableString %s", n); return var(n); }
int Cvar_VariableIntegerValue(const char *n) { tf("Cvar_VariableIntegerValue %s", n); return atoi(var(n)); }
float Cvar_VariableValue(const char *n) { tf("Cvar_VariableValue %s", n); return (float)atof(var(n)); }
static char infostrings[2][1100]; static int infokind;
void Info_Print(const char *s) { tf("Info_Print %s", s); }
char *Cvar_InfoString(int bit) { tf("Cvar_InfoString %d", bit); return infostrings[infokind]; }
char *Cvar_InfoString_Big(int bit) { tf("Cvar_InfoString_Big %d", bit); return infostrings[!infokind]; }

/* ---- the command line: run by rcon, or else the server's demos -------- */
static int in_rcon, rcon_ok, ran[2];
qboolean Cvar_Command(void) {
	tf("exec %s | %s", Cmd_Argv(0), Cmd_Args());
	ran[side]++;
	if (in_rcon) HIT(8);
	if (in_rcon && !rcon_ok) { fprintf(stderr, "side %d: rcon ran '%s' without the password\n", side, Cmd_Argv(0)); abort(); }
	return qtrue;
}
qboolean CL_GameCommand(void) { return qfalse; }
qboolean UI_GameCommand(void) { return qfalse; }
qboolean SV_GameCommand(void) { return qfalse; }
void CL_ForwardCommandToServer(const char *s) {}
/* the maps there are */
static const char *const known_maps[] = { "ut4_casa", "ut4_turnpike", "ut4_abbey", "ut4_empty", 0 };
static int maplistkind;
int FS_ReadFile(const char *q, void **b) {
	int i; char n[80];
	if (strncmp(q, "maps/", 5)) return -1;
	for (i = 0; known_maps[i]; i++) { Com_sprintf(n, sizeof(n), "maps/%s.bsp", known_maps[i]); if (!Q_stricmp(n, q)) break; }
	tf("FS_ReadFile %s %d", q, known_maps[i] != 0);
	if (known_maps[i]) { HIT(132); return strcmp(known_maps[i], "ut4_empty") ? 1000 : 0; }
	return -1;
}
int FS_GetFileList(const char *path, const char *ext, char *list, int size) {
	static const char *const small[] = { "ut4_casa.bsp", "ut4_turnpike.bsp", "ut4_abbey.bsp", "ut4_abbeyctf.bsp", "ut4_algiers.bsp", "Ut4_Austria.bsp", "ut4_casa_b1.bsp", "noext", "a.b.bsp", 0 };
	char n[40]; int i, count = 0, used = 0;
	tf("FS_GetFileList %s %s %d %d", path, ext, size, maplistkind);
	if (maplistkind == 0) return 0;
	for (i = 0; ; i++) {
		if (maplistkind == 2) { if (i == 29) break; if (i == 20) strcpy(n, "ut4_casa.bsp"); else if (i < 20) sprintf(n, "ut4_map%d.bsp", i); else sprintf(n, "ut4_eight%d.bsp", i - 20); }
		else { if (!small[i]) break; strcpy(n, small[i]); }
		if (used + (int)strlen(n) + 1 > size) break;
		strcpy(list + used, n); used += (int)strlen(n) + 1; count++;
	}
	return count;
}
void FS_FreeFile(void *b) {}
char *CopyString(const char *s) { return strdup(s); }
void *Z_Malloc(int n) { return calloc(1, n); }
void *S_Malloc(int n) { return calloc(1, n); }
void Z_Free(void *p) { free(p); }

/* the commands are added to the tables below, one for each side, and run from there */
#define Cmd_AddCommand cmd_c_AddCommand
#include "../code/qcommon/cmd.c"
#undef Cmd_AddCommand
#define NCMD 40
static struct { char name[32]; xcommand_t fn; } cmds[2][NCMD];
static int ncmds[2];
void Cmd_AddCommand(const char *n, xcommand_t f) {
	tf("Cmd_AddCommand %s", n);
	if (ncmds[side] == NCMD) { fprintf(stderr, "side %d: too many commands\n", side); abort(); }
	Q_strncpyz(cmds[side][ncmds[side]].name, n, sizeof(cmds[0][0].name)); cmds[side][ncmds[side]++].fn = f;
}
static xcommand_t find_cmd(const char *n) { int i; for (i = 0; i < ncmds[side]; i++) if (!Q_stricmp(cmds[side][i].name, n)) return cmds[side][i].fn; return NULL; }
/* what the game or the engine may do in a call: tokenize another command, use va() */
static void perturb(void) { if (rn(4) == 0) { Cmd_TokenizeString("perturbed by the engine"); va("%d", 1); va("%d", 2); } }

/* ---- files: log, saved positions -------------------------------------- */
#define MAXF 16
static struct { int used, size, pos; char data[1200]; } files[2][MAXF];
static int opened[2], fsfail, poskind;
static int open_file(void) {
	int i;
	for (i = 1; i < MAXF; i++) if (!files[side][i].used) break;
	if (i == MAXF) { fprintf(stderr, "side %d: no file free\n", side); abort(); }
	files[side][i].used = 1; files[side][i].pos = 0; files[side][i].size = 0; opened[side]++;
	return i;
}
static void close_file(int f) { if (f > 0 && f < MAXF && files[side][f].used) { files[side][f].used = 0; opened[side]--; } }
fileHandle_t FS_FOpenFileWrite(const char *q) { tf("FS_FOpenFileWrite %s", q); if (fsfail) return 0; return open_file(); }
qboolean FS_FileExists(const char *q) { int r = rn(3) == 0; tf("FS_FileExists %s %d", q, r); if (r) HIT(120); return r; }
int FS_FOpenFileByMode(const char *q, fileHandle_t *f, fsMode_t mode) {
	int i, n;
	tf("FS_FOpenFileByMode %s %d", q, mode);
	*f = 0;
	if (fsfail) return -1;
	*f = i = open_file();
	if (mode == FS_READ) {
		char *d = files[side][i].data;
		switch (poskind) {
		case 0: strcpy(d, "12.500000,-3.000000,88.000000,90.000000,1e30,-45.5"); break;
		case 1: strcpy(d, "7,8,9"); break;
		case 2: strcpy(d, "garbage"); break;
		case 3: memset(d, '1', 1100); HIT(33); break; /* no end */
		case 4: strcpy(d, "nan,inf,-inf,1,2,3"); break;
		default: d[0] = 0; break;
		}
		n = poskind == 3 ? 1100 : (int)strlen(d);
		files[side][i].size = n;
		return n;
	}
	return 0;
}
int FS_Read(void *b, int n, fileHandle_t f) {
	int left;
	if (f <= 0 || f >= MAXF || !files[side][f].used) { fprintf(stderr, "side %d: read from file %d\n", side, f); abort(); }
	tf("FS_Read %d %d", n, f);
	left = files[side][f].size - files[side][f].pos;
	if (n > left) n = left;
	memcpy(b, files[side][f].data + files[side][f].pos, n); files[side][f].pos += n;
	return n;
}
int FS_Write(const void *b, int n, fileHandle_t f) {
	if (f <= 0 || f >= MAXF || !files[side][f].used) { fprintf(stderr, "side %d: write to file %d\n", side, f); abort(); }
	tf("FS_Write %d %d", n, f); th(b, n);
	if (verbose > 2) fprintf(stderr, "   wrote '%.*s'\n", n, (const char *)b);
	return n;
}
void FS_Flush(fileHandle_t f) {
	if (f <= 0 || f >= MAXF || !files[side][f].used) { fprintf(stderr, "side %d: flush file %d\n", side, f); abort(); }
	tf("FS_Flush %d", f);
}
void FS_FCloseFile(fileHandle_t f) {
	if (f <= 0 || f >= MAXF || !files[side][f].used) { fprintf(stderr, "side %d: close file %d\n", side, f); abort(); }
	tf("FS_FCloseFile %d", f);
	files[side][f].used = 0; opened[side]--;
}

/* ---- time ------------------------------------------------------------- */
static int msclock[2], sysclock[2];
int Com_Milliseconds(void) { tf("Com_Milliseconds %d", msclock[side]); return msclock[side]; }
int com_frameTime;
int Com_RealTime(qtime_t *t) { tf("Com_RealTime"); memset(t, 0, sizeof(*t)); t->tm_year = 126; t->tm_mon = 11; t->tm_mday = 18; t->tm_hour = 9; t->tm_min = 5; t->tm_sec = 7; return 1797; }
int Sys_Milliseconds(void) { sysclock[side] += 3; tf("Sys_Milliseconds %d", sysclock[side]); return sysclock[side]; }

/* ---- the rest of the server ------------------------------------------- */
#define S_ (side ? &sv : &ref_sv)
#define SS_ (side ? &svs : &ref_svs)
#define CALL(name) (side ? name : ref_##name)
#define DECL(ret, name, par) extern ret name par; extern ret ref_##name par
DECL(void, SV_BroadcastMessageToClient, (client_t *, const char *, ...)); DECL(void, SV_LogPrintf, (const char *, ...));
DECL(void, SV_LoadPositionFromFile, (client_t *, char *)); DECL(void, SV_SavePositionToFile, (client_t *, char *)); DECL(qboolean, SV_CallvoteEnabled, (char *));
DECL(qboolean, SV_CheckCallvoteArgs, (void)); DECL(int, SV_GetClientTeam, (int)); DECL(int, SV_GetMatchState, (void)); DECL(qboolean, SV_IsClientGhost, (client_t *));
DECL(char *, SV_ExpandNewlines, (char *)); DECL(void, SV_AddServerCommand, (client_t *, const char *)); DECL(void, SV_SendServerCommand, (client_t *, const char *, ...));
DECL(void, SV_MasterHeartbeat, (void)); DECL(void, SV_MasterShutdown, (void)); DECL(void, SVC_Status, (netadr_t)); DECL(void, SVC_Info, (netadr_t));
DECL(void, SV_FlushRedirect, (char *)); DECL(void, SV_ParseGameRemoteCommand, (char *)); DECL(void, SVC_RconRecoveryRemoteCommand, (netadr_t, msg_t *));
DECL(void, SVC_RemoteCommand, (netadr_t, msg_t *)); DECL(qboolean, SV_CheckDRDoS, (netadr_t)); DECL(void, SV_ConnectionlessPacket, (netadr_t, msg_t *));
DECL(void, SV_PacketEvent, (netadr_t, msg_t *)); DECL(void, SV_CalcPings, (void)); DECL(void, SV_CheckTimeouts, (void)); DECL(qboolean, SV_CheckPaused, (void));
DECL(void, SV_CheckDemoRecording, (void)); DECL(void, SV_Frame, (int));
extern void sv_main_reset(void); extern void ref_sv_main_reset(void);
DECL(void, sv_ccmds_reset, (void)); DECL(void, SV_AddOperatorCommands, (void)); DECL(void, SV_RemoveOperatorCommands, (void));
DECL(void, SVD_WriteDemoFile, (const client_t *, const msg_t *)); DECL(void, SV_Heartbeat_f, (void));
static int in_command;

static byte *gents[2], *gclients[2];
static client_t *clbuf[2];
static int num(client_t *c) { return (int)(c - SS_->clients); }
sharedEntity_t *SV_GentityNum(int n) { if (n < 0 || n >= 64) { fprintf(stderr, "side %d: entity %d\n", side, n); abort(); } return (sharedEntity_t *)(gents[side] + n * S_->gentitySize); }
playerState_t *SV_GameClientNum(int n) { if (n < 0 || n >= MAXC) { fprintf(stderr, "side %d: player %d\n", side, n); abort(); } return (playerState_t *)(gclients[side] + n * S_->gameClientSize); }
/* as sv_client.c: everyone hears why, then the client itself */
void SV_DropClient(client_t *c, const char *reason) {
	char r[200];
	tf("SV_DropClient %d %s", num(c), reason);
	if (c->state == CS_ZOMBIE) return;
	Q_strncpyz(r, reason, sizeof(r));
	if (!strcmp(r, "timed out")) HIT(42);
	if (in_command && !Q_stricmpn(r, "was kicked", 10)) { HIT(79); if (r[10]) HIT(80); }
	CALL(SV_SendServerCommand)(NULL, "print \"%s" S_COLOR_WHITE " %s\n\"", c->name, r);
	if (c->state == CS_ZOMBIE) return; /* one command too many dropped it */
	if (com_dedicated->integer && c->demo_recording) {
		/* the demo stops by its command, at once, as Cbuf_ExecuteText(EXEC_NOW) runs it */
		xcommand_t f;
		Cmd_TokenizeString(va("stopserverdemo %d", num(c)));
		f = find_cmd("stopserverdemo");
		tf("run stopserverdemo %d %d", num(c), f != NULL);
		if (f) { f(); if (!c->demo_recording) HIT(123); }
	}
	VM_Call(side ? gvm : ref_gvm, GAME_CLIENT_DISCONNECT, num(c));
	/* the reason after all that, as sv_client.c reads it last */
	Q_strncpyz(r, reason, sizeof(r));
	CALL(SV_SendServerCommand)(c, "disconnect \"%s\"", r);
	c->state = CS_ZOMBIE;
}
void SV_SpawnServer(char *map, qboolean kb) { tf("SV_SpawnServer %s %d", map, kb); HIT(102); perturb(); }
void SV_RestartGameProgs(void) { tf("SV_RestartGameProgs %d %d", S_->state, S_->restarting); HIT(106); perturb(); }
void SV_ClientEnterWorld(client_t *c, usercmd_t *cmd) { tf("SV_ClientEnterWorld %d %d", num(c), cmd != NULL); if (cmd) { th(cmd, sizeof(*cmd)); HIT(110); } else HIT(109); }
void SV_UserinfoChanged(client_t *c) { tf("SV_UserinfoChanged %d %s", num(c), c->userinfo); HIT(86); perturb(); }
void SV_SectorList_f(void) { tf("SV_SectorList_f"); HIT(101); }
char *VM_ExplicitArgString(vm_t *vm, intptr_t a) { tf("VM_ExplicitArgString %d", (int)a); return a ? (a == 1 ? "Banned" : "") : NULL; }
void SV_GetChallenge(netadr_t from) { tf("SV_GetChallenge %s | %s", NET_AdrToString(from), Cmd_Args()); }
void SV_DirectConnect(netadr_t from) { tf("SV_DirectConnect %s | %s", NET_AdrToString(from), Cmd_Argv(1)); if (!strncmp(Cmd_Argv(1), "\\name\\", 6)) HIT(17); }
void SV_AuthorizeIpPacket(netadr_t from) { tf("SV_AuthorizeIpPacket %s | %s", NET_AdrToString(from), Cmd_Args()); }
static int netchan_ok;
qboolean SV_Netchan_Process(client_t *c, msg_t *m) { tf("SV_Netchan_Process %d %d", num(c), m->readcount); if (c->state == CS_ZOMBIE) HIT(24); return netchan_ok; }
void SV_ExecuteClientMessage(client_t *c, msg_t *m) { tf("SV_ExecuteClientMessage %d %d", num(c), m->readcount); HIT(21); }
void SV_SendClientMessages(void) { tf("SV_SendClientMessages"); }
void SV_CheckClientUserinfoTimer(void) { tf("SV_CheckClientUserinfoTimer"); }
void SV_BotFrame(int t) { tf("SV_BotFrame %d", t); }
void SV_Shutdown(char *m) { tf("SV_Shutdown %s", m); if (!strcmp(m, "killserver")) HIT(99); }
void SV_SetConfigstring(int i, const char *v) { tf("SV_SetConfigstring %d %s", i, v); if (i == CS_WARMUP) HIT(105); }
intptr_t QDECL VM_Call(vm_t *vm, int call, ...) {
	int a[4] = { -1, -1, -1, -1 }, n, i; va_list ap; intptr_t r = 0;
	switch (call) {
	case GAME_AUTHSERVER_HEARTBEAT: case GAME_AUTHSERVER_SHUTDOWN: case GAME_AUTHSERVER_PACKET: case GAME_CONSOLE_COMMAND: n = 0; break;
	case GAME_CLIENT_CONNECT: n = 3; break;
	case GAME_AUTH_BAN: n = 4; break;
	default: n = 1; break;
	}
	va_start(ap, call); for (i = 0; i < n; i++) a[i] = va_arg(ap, int); va_end(ap);
	tf("VM_Call %d %d %d %d %d", call, a[0], a[1], a[2], a[3]);
	if (!vm || vm != (side ? gvm : ref_gvm)) { fprintf(stderr, "side %d: the wrong VM\n", side); abort(); }
	if (call == GAME_RUN_FRAME) HIT(47);
	if (call == GAME_AUTHSERVER_PACKET) HIT(18);
	if (call == GAME_CLIENT_COMMAND) { HIT(85); tf("the game reads %s | %s", Cmd_Argv(0), Cmd_Args()); }
	if (call == GAME_AUTH_WHOIS) HIT(124);
	if (call == GAME_AUTH_BAN) HIT(125);
	if (call == GAME_CLIENT_CONNECT && rn(8) == 0) r = 1 + rn(2);
	if (call == GAME_CLIENT_CONNECT || call == GAME_CLIENT_USERINFO_CHANGED || call == GAME_CLIENT_COMMAND || call == GAME_CLIENT_DISCONNECT) perturb();
	return r;
}

/* ---- what the two sides are asked ------------------------------------- */
static netadr_t address(void) {
	netadr_t a; int k = rn(20);
	memset(&a, 0, sizeof(a));
	if (k == 0) { a.type = NA_LOOPBACK; return a; }
	if (k == 1) { a.type = NA_BOT; return a; }
	if (k == 2) { a.type = rn(2) ? NA_BAD : NA_BROADCAST; return a; }
	a.type = NA_IP; a.ip[0] = 10; a.ip[1] = 0; a.ip[2] = k == 3 ? 1 : rn(3); a.ip[3] = rn(8) ? 2 + rn(5) : 1; a.port = (unsigned short)(27960 + rn(3));
	if (k == 3 && rn(2)) a.ip[3] = 5; /* the allowed rcon address */
	if (k == 4) { a.ip[2] = 2; a.ip[3] = 9; } /* the auth server */
	return a;
}
static void text(char *out, int len) { int i; for (i = 0; i < len; i++) out[i] = rn(6) ? 'a' + rn(26) : " $!\\/;:\n\t,.0\"^7"[rn(15)]; out[len] = 0; }
static void name(char *out) { static const char *const n[] = { "Player", "^1Red^7Guy", "x", "", "Max\"Q", "Long_Name_That_Goes_On_And_On_X", "Player2", "player", "a/b:c*?", "^^12^3x", "^0Zero^1.dot^7", "Has Space", "\x7f\x80hi\x01" }; Q_strncpyz(out, n[rn(13)], MAX_NAME_LENGTH); }

static void change_client(int i) {
	client_t *c = &SS_->clients[i]; playerState_t *ps = SV_GameClientNum(i); int k, n;
	static const clientState_t st[] = { CS_ACTIVE, CS_ACTIVE, CS_ACTIVE, CS_PRIMED, CS_PRIMED, CS_CONNECTED, CS_ZOMBIE, CS_FREE };
	c->state = st[rn(8)];
	if (rn(3) == 0) { c->netchan.remoteAddress = address(); c->netchan.qport = 1 + rn(3); }
	c->gentity = rn(5) ? SV_GentityNum(i) : NULL;
	SV_GentityNum(i)->r.svFlags = rn(5) ? 0 : SVF_BOT;
	/* a client that comes back starts clean (sv_client.c clears it) */
	if (c->reliableSequence - c->reliableAcknowledge > MAX_RELIABLE_COMMANDS) c->reliableAcknowledge = c->reliableSequence;
	if (rn(3) == 0) for (n = rn(3) ? rn(20) : rn(129); n > 0 && c->reliableSequence - c->reliableAcknowledge < 128; n--) { c->reliableSequence++; text(c->reliableCommands[c->reliableSequence & 127], rn(3) ? rn(60) : rn(1000)); }
	else c->reliableAcknowledge = c->reliableSequence - rn(4);
	if (c->reliableSequence - c->reliableAcknowledge < 0) c->reliableAcknowledge = c->reliableSequence;
	c->lastPacketTime = rn(3) ? SS_->time - rn(4000) : SS_->time - rn(40000) + rn(2) * 50000;
	c->timeoutCount = rn(3) ? 0 : rn(8);
	{ int want = rn(6) == 0; /* a client recorded holds its file */
	  if (want && !c->demo_recording) { c->demo_file = open_file(); c->demo_recording = qtrue; }
	  else if (!want && c->demo_recording) { close_file(c->demo_file); c->demo_recording = qfalse; c->demo_file = -1; } }
	c->ping = rn(1200); c->ready = rn(5) == 0;
	{ static const char *const auths[] = { "", "", "fenix", "Player", "RED" }; Q_strncpyz(c->auth, auths[rn(5)], sizeof(c->auth)); }
	c->lastClientCommand = rn(1000); c->netchan.outgoingSequence = rn(100000); c->oldServerTime = rn(3) ? 0 : rn(100000);
	for (k = 0; k < PACKET_BACKUP; k++) { c->frames[k].messageSent = SS_->time - rn(3000); c->frames[k].messageAcked = rn(3) ? c->frames[k].messageSent + rn(rn(8) ? 300 : 3000) : rn(2) ? 0 : -1; }
	if (rn(20) == 0) for (k = 0; k < PACKET_BACKUP; k++) { c->frames[k].messageSent = -2000000000; c->frames[k].messageAcked = 2000000000; }
	if (rn(3) == 0) name(c->name);
	Q_strncpyz(c->userinfo, va("\\name\\%s\\cl_guid\\%s\\cg_ghost\\%d", c->name, rn(5) ? "0123456789ABCDEF0123456789ABCDEF" : rn(2) ? "" : "../../x", rn(3) - 1), sizeof(c->userinfo));
	for (k = 0; k < 3; k++) { c->savedPosition[k] = rn(3) ? (float)rn(999) : 0; c->savedPositionAngle[k] = (float)rn(360); }
	ps->persistant[PERS_SCORE] = rn(200) - 50; ps->persistant[PERS_TEAM] = rn(4); ps->ping = 0;
}
static void change_cvars(void) {
	static const char *const pw[] = { "secret", "", "secret", "Secret" }, *const spam[] = { "", "", "10.0.1.5", "bad", "localhost", "spam.example" };
	static const char *const masters[] = { "", "", "1.2.3.4", "master.example:27950", "bad.example", "5.6.7.8:27900" };
	static const char *const hosts[] = { "My Server", "", "^1Colors\\x", "Quote\"d" };
	int i, gts[] = { GT_JUMP, GT_CTF, GT_FFA, GT_SINGLE_PLAYER, GT_FREEZE, GT_TEAM, GT_TEAM, GT_CTF };
	SS_->numClients = nslots = 1 + rn(MAXC); if (rn(2)) SS_->numClients = nslots = MAXC;
	sv_privateClients->integer = rn(4) ? 0 : rn(3) ? rn(8) : -1 - rn(3); if (sv_privateClients->integer < 0) HIT(62);
	sv_hostname->string = (char *)hosts[rn(4)]; sv_mapname->string = "ut4_casa"; sv_gametype->integer = gts[rn(8)];
	sv_pure->integer = rn(2); sv_minPing->integer = rn(4) ? 0 : rn(100); sv_maxPing->integer = rn(4) ? 0 : rn(400);
	sv_rconPassword->string = (char *)pw[rn(4)]; sv_rconRecoveryPassword->string = rn(3) ? "recover" : "";
	sv_rconAllowedSpamIP->string = (char *)spam[rn(6)]; sv_authServerIP->string = rn(3) ? "10.0.2.9" : rn(2) ? "" : "auth.example";
	sv_timeout->integer = rn(6) ? 3 + rn(200) : rn(2) ? 0 : 2147483 + rn(9999); sv_zombietime->integer = rn(6) ? 2 : rn(2) ? 0 : 2147483 + rn(9999);
	sv_callvoteWaitTime->integer = rn(3) ? rn(300) : (int)rnd(); sv_autoDemo->integer = rn(3) - 1; sv_netstats->integer = rn(2); sv_killserver->integer = 0;
	for (i = 0; i < MAX_MASTER_SERVERS; i++) { if (rn(3) == 0) { sv_master[i]->string = (char *)masters[rn(6)]; sv_master[i]->modified = rn(3) != 0; } }
	com_dedicated->integer = rn(4) ? 2 : rn(2); com_sv_running->integer = rn(15) != 0; cl_paused->integer = rn(6) == 0; sv_paused->integer = rn(2);
	com_speeds->integer = rn(4) == 0; sv_fps->integer = rn(6) ? 20 : rn(2) ? 1000 : 1 - rn(3);
	com_timescale->value = rn(6) ? 1 : rn(4) == 0 ? (float)NAN : rn(3) == 0 ? 1e20f : rn(2) ? 0.0001f : 2.5f;
	{ static char long_prefix[1000]; static const char *const folders[] = { "serverdemos", "", "demos/x" }, *const notices[] = { "This game is recorded", "", "100%s %n %d" };
	  if (!long_prefix[0]) { memset(long_prefix, 'p', 900); long_prefix[900] = 0; }
	  sv_demoFolder->string = (char *)folders[rn(3)]; sv_demoNotice->string = (char *)notices[rn(3)];
	  sv_sayPrefix->string = rn(4) ? "^3server: " : rn(2) ? "" : long_prefix; sv_tellPrefix->string = rn(4) ? "^5tell: " : rn(2) ? "" : long_prefix; }
	sv_maxclients->modified = rn(5) == 0; sv_gametype->modified = rn(5) == 0;
}
static void change_vars(void) {
	strcpy(var("g_log"), rn(5) ? "games.log" : ""); strcpy(var("g_logSync"), rn(2) ? "1" : "0");
	strcpy(var("g_allowPosSaving"), rn(5) ? "1" : "0"); strcpy(var("g_persistentPositions"), rn(5) ? "1" : rn(2) ? "-1" : "0");
	sprintf(var("g_allowvote"), "%d", rn(3) ? (int)rnd() : 0); sprintf(var("g_gametype"), "%d", rn(12) ? GT_CTF : GT_SINGLE_PLAYER);
	strcpy(var("ui_singlePlayerActive"), rn(12) ? "0" : "1"); strcpy(var("g_needpass"), rn(2) ? "1" : "0");
	strcpy(var("fs_game"), rn(2) ? "q3ut4" : ""); strcpy(var("g_modversion"), rn(5) ? "4.3.4" : "bad\\ver"); strcpy(var("auth"), rn(2) ? "1" : "0"); strcpy(var("mapname"), "ut4_turnpike");
	infokind = rn(2);
}

static char result[2][256];
static const char *opname;

/* a challenge: short, at the limit, or long */
static const char *challenge(void) {
	static char b[1200]; int n = rn(4) ? rn(12) : rn(2) ? 127 + rn(3) : 400 + rn(700);
	text(b, n); { int i; for (i = 0; i < n; i++) if (b[i] == '\n' || b[i] == '"' || b[i] == ' ' || b[i] == '\\' || b[i] == ';') b[i] = 'c'; }
	if (n > 128) HIT(7);
	return b;
}
/* a packet that starts with four 0xff */
static void oob(msg_t *m, byte *buf, netadr_t *from) {
	char line[2400]; int k = rn(14), n;
	const char *pass;
	static const char *const cmds[] = { "status", "veto", "map ut4_casa", "say \"hi;quit\"", "kick 0", "", "VETO x", "exec server.cfg" };
	*from = address(); in_rcon = 0; rcon_ok = 0;
	switch (k) {
	case 0: case 1: case 2: sprintf(line, "%s %s", rn(5) ? "getstatus" : "GetStatus", challenge()); break;
	case 3: case 4: case 5: sprintf(line, "%s %s", rn(5) ? "getinfo" : "GETINFO", challenge()); break;
	case 6: strcpy(line, "getchallenge 123"); break;
	case 7: sprintf(line, "connect \"\\name\\%s\\protocol\\68\"", rn(2) ? "a" : "bb"); break;
	case 8: sprintf(line, "ipauthorize %d accept", rn(9999)); break;
	case 9: case 10: case 11: {
		const char *spaces = rn(3) ? " " : rn(2) ? "   " : "\t";
		pass = rn(3) ? sv_rconPassword->string : rn(2) ? "wrong" : "";
		in_rcon = 1;
		n = rn(6);
		if (n == 0) sprintf(line, "\"rcon\" %s %s", pass, cmds[rn(8)]);
		else if (n == 1) sprintf(line, " rcon%s%s%s%s", spaces, pass, spaces, cmds[rn(8)]);
		else sprintf(line, "%s%s%s%s%s", rn(4) ? "rcon" : "RCON", spaces, pass, spaces, cmds[rn(8)]);
		if (n < 2 || spaces[0] != ' ' || spaces[1]) HIT(60);
		Cmd_TokenizeString(line); rcon_ok = strlen(sv_rconPassword->string) && !strcmp(Cmd_Argv(1), sv_rconPassword->string);
		if (from->type == NA_LOOPBACK) HIT(12);
		if (!strcmp(sv_rconAllowedSpamIP->string, "10.0.1.5") && from->type == NA_IP && from->ip[2] == 1 && from->ip[3] == 5) HIT(11);
		break; }
	case 12: sprintf(line, "rconrecovery %s %s", rn(2) ? sv_rconRecoveryPassword->string : "nope", rn(2) ? "x" : ""); break;
	default:
		n = rn(5);
		if (n == 0) strcpy(line, "AUTH:SV hello");
		else if (n == 1) strcpy(line, "disconnect");
		else if (n == 2) { text(line, rn(300)); }
		else if (n == 3) line[0] = 0;
		else strcpy(line, "connect");
		break;
	}
	if (!strncmp(line, "AUTH:SV", 7) && rn(2)) { from->ip[2] = 2; from->ip[3] = 9; } /* from the auth server */
	MSG_InitOOB(m, buf, MAX_MSGLEN); /* raw bytes: the header as four 0xff */
	MSG_WriteLong(m, -1);
	n = (int)strlen(line);
	if (rn(3)) line[n++] = '\n';
	memcpy(buf + 4, line, n); m->cursize = 4 + n;
	if (k == 7) Huff_Compress(m, 12);
	if (rn(30) == 0) m->cursize = 4 + rn(m->cursize - 3);
	if (rn(60) == 0) m->cursize = 4; /* the header and nothing */
	if (rn(40) == 0) { int i; for (i = rn(4); i >= 0; i--) buf[4 + rn(m->cursize - 3)] = rnd(); }
	m->readcount = 0; m->bit = 0;
}

/* ---- the operator's commands ------------------------------------------ */
static const char *who(void) {
	static const char *const w[] = { "0", "1", "2", "3", "4", "5", "6", "7", "\"\"", "all", "allbots", "play", "Player", "red", "RED", "^1Red",
		"x", "fenix", "Long", "00000000001", "4294967296", "-1", "1a", "nobody", "player2", "a/b", "000000001", "0000000001" };
	return w[rn(28)];
}
static const char *mapname(void) {
	static const char *const w[] = { "ut4_casa", "casa", "ut4", "turn", "UT4_ABBEY", "nomatch", "abbey", "map", "b", "ut4_map1", "a", "\"\"", "eight", "ut4_empty" };
	return w[rn(14)];
}
/* a command line, of up to about 1000 characters (Cmd_Args() holds 1024) */
static void command_line(char *line) {
	static const char *const names[] = { "kick", "clientkick", "status", "serverinfo", "systeminfo", "dumpuser", "map_restart", "sectorlist",
		"map", "devmap", "spmap", "spdevmap", "teleport", "position", "sendclientcommand", "forcecvar", "spoof", "killserver", "say", "tell",
		"startserverdemo", "stopserverdemo", "auth-whois", "auth-ban", "heartbeat", "KICK", "nosuch", "say", "tell", "kick", "startserverdemo", "teleport", "teleport" };
	static const char *const coords[] = { "12.5", "-3", "1e40", "nan", "abc", "0x10", "7" };
	static const char *const rests[] = { "cp \"hi there\"", "print hi // comment", "/* c */ say x", "\"\"", "a;b", "", "\"", "score" };
	static const char *const keys[] = { "name", "cg_rgb", "\"\"", "bad\\key", "a;b", "racered" };
	static const char *const demos[] = { "mydemo", "my demo name", "../evil", "a/b", "0123456789012345678901234567890123456789012345678901234567890123456789" };
	char t[1100]; const char *cmd = names[rn(33)]; int n = rn(8);
	if (!strcmp(cmd, "kick") || !strcmp(cmd, "clientkick") || !strcmp(cmd, "KICK")) {
		if (n == 0) sprintf(line, "%s", cmd);
		else if (n < 4) sprintf(line, "%s %s", cmd, who());
		else if (n < 7) { text(t, rn(60)); sprintf(line, "%s %s \"%s\"", cmd, who(), t); }
		else sprintf(line, "%s %s a b", cmd, who());
	} else if (!strcmp(cmd, "teleport")) {
		if (n < 3) sprintf(line, "teleport %s %s", who(), who());
		else if (n < 6) sprintf(line, "teleport %s %s %s %s", who(), coords[rn(7)], coords[rn(7)], coords[rn(7)]);
		else sprintf(line, "teleport %s", who());
	} else if (!strcmp(cmd, "position") || !strcmp(cmd, "dumpuser") || !strcmp(cmd, "stopserverdemo") || !strcmp(cmd, "auth-whois")) {
		if (n == 0) sprintf(line, "%s", cmd); else if (n == 1) sprintf(line, "%s %s x", cmd, who()); else sprintf(line, "%s %s", cmd, who());
	} else if (!strcmp(cmd, "sendclientcommand") || !strcmp(cmd, "spoof")) {
		if (n == 0) sprintf(line, "%s %s", cmd, who()); else sprintf(line, "%s %s %s", cmd, who(), rests[rn(8)]);
	} else if (!strcmp(cmd, "forcecvar")) {
		if (n == 0) sprintf(line, "forcecvar %s name", who());
		else { int v = rn(6); if (v == 0) strcpy(t, "\"\""); else if (v == 1) { t[0] = '"'; memset(t + 1, 'v', 990); t[991] = '"'; t[992] = 0; } else if (v == 2) strcpy(t, "bad\\q"); else if (v == 3) strcpy(t, "\"New Name\""); else strcpy(t, "1");
			sprintf(line, "forcecvar %s %s %s", rn(5) ? who() : rn(2) ? "all" : "allbots", keys[rn(6)], t); }
	} else if (!strcmp(cmd, "map") || !strcmp(cmd, "devmap") || !strcmp(cmd, "spmap") || !strcmp(cmd, "spdevmap")) {
		if (n == 0) sprintf(line, "%s", cmd); else sprintf(line, "%s %s", cmd, mapname());
	} else if (!strcmp(cmd, "map_restart")) {
		static const char *const d[] = { "", "0", "5", "-3", "2147483", "x" };
		sprintf(line, "map_restart %s", d[rn(6)]);
	} else if (!strcmp(cmd, "say") || !strcmp(cmd, "tell")) {
		const char *to = !strcmp(cmd, "tell") ? who() : "";
		if (n == 0) sprintf(line, "%s %s", cmd, to);
		else if (n == 1) sprintf(line, "%s %s \"", cmd, to);
		else if (n == 2) { text(t, 150 + rn(100)); sprintf(line, "%s %s %s", cmd, to, t); }
		else { text(t, rn(40)); sprintf(line, "%s %s \"%s\"", cmd, to, t); }
	} else if (!strcmp(cmd, "startserverdemo")) {
		if (n == 0) sprintf(line, "startserverdemo"); else if (n < 4) sprintf(line, "startserverdemo %s %s", who(), demos[rn(5)]); else sprintf(line, "startserverdemo %s", rn(3) ? who() : "all");
	} else if (!strcmp(cmd, "auth-ban")) {
		if (n == 0) sprintf(line, "auth-ban %s 1", who()); else sprintf(line, "auth-ban %s %d %d %d", who(), rn(30), rn(24), rn(60));
	} else {
		if (n == 0) sprintf(line, "%s extra", cmd); else sprintf(line, "%s", cmd);
	}
}
static void command(server_t *S, serverStatic_t *SS) {
	char line[1300], cmd[64], a1[64]; xcommand_t f; int i, argc, seq[MAXC], before = main_stats[111]; vec3_t org[MAXC];
	opname = "command";
	com_frameTime = rn(4) == 0 ? S->serverId : 1000 + rn(100000);
	command_line(line);
	if (rn(8) == 0) Cmd_TokenizeStringIgnoreQuotes(line); else Cmd_TokenizeString(line);
	argc = Cmd_Argc(); Q_strncpyz(cmd, Cmd_Argv(0), sizeof(cmd)); Q_strncpyz(a1, Cmd_Argv(1), sizeof(a1));
	/* what is about to be tested, for the coverage */
	if ((!Q_stricmp(cmd, "say") || !Q_stricmp(cmd, "tell")) && com_sv_running->integer) {
		const char *p = !Q_stricmp(cmd, "say") ? Cmd_Args() : Cmd_ArgsFrom(2);
		if (!strcmp(p, "\"")) HIT(94);
		if (strlen(!Q_stricmp(cmd, "say") ? sv_sayPrefix->string : sv_tellPrefix->string) + strlen(p) >= 1024) HIT(93);
	}
	if (!Q_stricmp(cmd, "map_restart")) { if (com_frameTime == S->serverId) HIT(107); else if (com_sv_running->integer && S->restartTime) HIT(108); }
	if (!Q_stricmp(cmd, "forcecvar") && argc == 4 && !Cmd_Argv(3)[0]) HIT(133);
	if (argc > 1 && com_sv_running->integer) {
		int auth = 0, named_so = 0; char nm[MAX_NAME_LENGTH];
		for (i = 0; i < nslots; i++) {
			if (!SS->clients[i].state) continue;
			if (!Q_stricmp(SS->clients[i].auth, a1)) auth = 1;
			Q_strncpyz(nm, SS->clients[i].name, sizeof(nm)); Q_CleanStr(nm); if (!Q_stricmp(nm, a1)) named_so = 1;
		}
		if (auth && !named_so && a1[0] && (a1[0] < '0' || a1[0] > '9')) HIT(131);
	}
	for (i = 0; i < MAXC; i++) { seq[i] = SS->clients[i].reliableSequence; VectorCopy(SV_GameClientNum(i)->origin, org[i]); }
	f = find_cmd(cmd);
	tf("command %s", line);
	HIT(65);
	in_command = 1;
	if (f) f(); else { tf("unknown command %s", cmd); HIT(129); }
	in_command = 0;
	for (i = 0; i < MAXC; i++) {
		if (!VectorCompare(SV_GameClientNum(i)->origin, org[i]) && !Q_stricmp(cmd, "teleport")) HIT(argc == 3 ? 82 : 81);
		if (SS->clients[i].reliableSequence != seq[i]) {
			if (!Q_stricmp(cmd, "sendclientcommand")) HIT(84);
			if (!Q_stricmp(cmd, "say")) HIT(92);
			if (!Q_stricmp(cmd, "tell")) HIT(95);
		}
	}
	if (!Q_stricmp(cmd, "heartbeat") && SS->nextHeartbeatTime == -9999999) HIT(100);
	if (main_stats[111] > before && argc > 2) HIT(119);
}

static void op(void) {
	server_t *S = S_; serverStatic_t *SS = SS_; client_t *c; int k = rn(140), i, n;
	static byte buf[MAX_MSGLEN]; msg_t m; netadr_t from;
	memset(result[side], 0, sizeof(result[0])); rd_buffer = NULL; rd_flush = NULL; rd_buffersize = 0;
	memset(buf, 0, sizeof(buf)); /* Huff_Decompress reads a little past a short message: the same for both */
	cmd_text.cursize = 0; in_rcon = 0; in_command = 0; maplistkind = rn(5);
	SS->time += rn(6) ? rn(400) : rn(4000); S->time += rn(60);
	msclock[side] += rn(5) ? rn(250) : rn(3) ? rn(900) : rn(2) ? 180 : 600; /* the limits exactly too */
	fsfail = rn(15) == 0; poskind = rn(6); netchan_ok = rn(4) != 0;
	c = &SS->clients[rn(nslots)];
	Cmd_TokenizeString("stale tokens here");
	if (k < 30) {
		int recovery, len; static byte again[MAX_MSGLEN];
		opname = "oob"; oob(&m, buf, &from); rcon_printed = 0; recovery = !strncmp((char *)buf + 4, "rconrecovery", 12);
		len = m.cursize; memcpy(again, buf, len);
		if (rn(4)) CALL(SV_PacketEvent)(from, &m); else CALL(SV_ConnectionlessPacket)(from, &m);
		if (in_rcon && rcon_printed && !errtext[side][0] && rn(2)) {
			/* the same again, at the rate limits exactly */
			msclock[side] += rcon_ok ? 180 - rn(2) : 600 - rn(2);
			memcpy(buf, again, len); m.cursize = len; m.readcount = 0; m.bit = 0;
			rcon_printed = 0;
			CALL(SV_ConnectionlessPacket)(from, &m);
		}
		if (in_rcon && !rcon_printed && !errtext[side][0]) HIT(10);
		if (recovery && !rcon_printed && !errtext[side][0]) HIT(15);
		if (recovery && rcon_printed && !errtext[side][0] && rn(2)) {
			/* another one at the rate limits exactly */
			char line[256];
			int good = rn(2);
			Com_sprintf(line, sizeof(line), "rconrecovery %s again", good ? sv_rconRecoveryPassword->string : "nope");
			msclock[side] += good ? 180 - rn(2) : 600 - rn(2);
			MSG_InitOOB(&m, buf, MAX_MSGLEN);
			MSG_WriteLong(&m, -1);
			memcpy(buf + 4, line, strlen(line) + 1); m.cursize = 4 + (int)strlen(line);
			m.readcount = 0; m.bit = 0;
			rcon_printed = 0;
			CALL(SV_ConnectionlessPacket)(from, &m);
		}
		Com_sprintf(result[side], 256, "%d %d", m.readcount, m.bit);
	} else if (k < 37) {
		opname = "sequenced";
		from = rn(4) ? c->netchan.remoteAddress : address();
		if (rn(3) == 0) { from.port++; if (NET_CompareBaseAdr(from, c->netchan.remoteAddress)) HIT(22); }
		MSG_InitOOB(&m, buf, MAX_MSGLEN); /* the header as clients write it, a byte at a time */
		MSG_WriteLong(&m, rn(9999)); MSG_WriteShort(&m, rn(4) ? c->netchan.qport : rn(4)); MSG_WriteLong(&m, rn(9999));
		if (rn(10) == 0) m.cursize = rn(4);
		m.readcount = 0; m.bit = 0;
		CALL(SV_PacketEvent)(from, &m);
		Com_sprintf(result[side], 256, "%d %d", m.readcount, m.bit);
	} else if (k < 44) {
		char t[1300]; client_t *to = rn(3) ? c : NULL;
		opname = "send";
		n = rn(4) ? rn(80) : 1010 + rn(30); text(t, n);
		if (n > 1022 - 7) HIT(26);
		switch (rn(4)) {
		case 0: CALL(SV_SendServerCommand)(to, "print \"%s\n\"", t); break;
		case 1: CALL(SV_SendServerCommand)(to, "cs %d \"%s\"", rn(1000), t); break;
		case 2: for (i = rn(160); i > 0; i--) CALL(SV_SendServerCommand)(rn(3) ? to : NULL, "chat \"%d %.*s\"", i, rn(40), t); break;
		default: CALL(SV_SendServerCommand)(to, "%s", t); break;
		}
	} else if (k < 47) {
		char t[1300]; opname = "message"; n = rn(4) ? rn(80) : 1000 + rn(60); text(t, n);
		CALL(SV_BroadcastMessageToClient)(rn(3) ? c : NULL, "%s %d", t, rn(9));
	} else if (k < 49) {
		opname = "add"; for (i = rn(140); i > 0; i--) { char t[40]; sprintf(t, "cmd %d", i); CALL(SV_AddServerCommand)(c, t); }
	} else if (k < 53) {
		char t[1300]; opname = "log";
		if (rn(4) == 0) { S->time = 1000 * 60 * (990 + rn(30)) + rn(60000); if (S->time >= 1000 * 60 * 1000) HIT(30); }
		n = rn(4) ? rn(80) : 1000 + rn(60); text(t, n); if (n >= 1016) HIT(29);
		if (var("g_log")[0] && !fsfail) HIT(28);
		if (rn(2)) CALL(SV_LogPrintf)("%s\n", t); else CALL(SV_LogPrintf)("Kill: %d %s", n, t);
	} else if (k < 57) {
		char map[] = "ut4_casa";
		opname = rn(2) ? "load position" : "save position";
		if (opname[0] == 'l') { CALL(SV_LoadPositionFromFile)(c, map); if (c->savedPosition[0] != 0) HIT(31); }
		else { CALL(SV_SavePositionToFile)(c, map); HIT(32); }
		for (i = 0; i < 3; i++) th(&c->savedPosition[i], 4), th(&c->savedPositionAngle[i], 4);
	} else if (k < 61) {
		static const char *const v[] = { "map", "nextmap", "kick", "clientkick", "g_gametype", "reload", "cyclemap", "bogus", "MAP", "exec" };
		static const char *const a[] = { "ut4_casa", "nomap", "0", "3", "9", "-1", "7", "2", "" };
		char line[200]; int e, g;
		opname = "vote";
		sprintf(line, "callvote %s %s", v[rn(10)], rn(5) ? a[rn(9)] : ""); Cmd_TokenizeString(line);
		e = CALL(SV_CallvoteEnabled)(Cmd_Argv(1)); g = CALL(SV_CheckCallvoteArgs)();
		HIT(e ? 34 : 0); HIT(g ? 35 : 36);
		n = rn(MAXC);
		S->configstrings[1005] = rn(2) ? "7" : rn(2) ? "1" : "";
		Com_sprintf(result[side], 256, "%d %d %d %d %d", e, g, CALL(SV_GetClientTeam)(n), CALL(SV_GetMatchState)(), CALL(SV_IsClientGhost)(c));
	} else if (k < 63) {
		char t[1300]; char *r; opname = "expand"; n = rn(4) ? rn(80) : 1000 + rn(200); text(t, n);
		r = CALL(SV_ExpandNewlines)(t); Com_sprintf(result[side], 256, "%d %.200s", (int)strlen(r), r);
	} else if (k < 67) {
		opname = "heartbeat";
		if (rn(3) == 0) SS->nextHeartbeatTime = SS->time + rn(3) - 1;
		if (rn(4)) CALL(SV_MasterHeartbeat)(); else {
			vm_t **vm = side ? &gvm : &ref_gvm, *had = *vm;
			if (rn(3) == 0) *vm = NULL; /* between two maps, which VM_Call wouldn't have */
			CALL(SV_MasterShutdown)();
			*vm = had;
		}
	} else if (k < 70) {
		opname = "pings"; CALL(SV_CalcPings)();
		for (i = 0; i < nslots; i++) { if (SS->clients[i].ping == 0 && SS->clients[i].state == CS_ACTIVE) HIT(41); if (SS->clients[i].ping == 999 && SS->clients[i].state == CS_ACTIVE) HIT(61); }
		HIT(40);
	} else if (k < 73) {
		opname = "timeouts"; CALL(SV_CheckTimeouts)();
	} else if (k < 75) {
		opname = "paused"; i = CALL(SV_CheckPaused)(); HIT(i ? 44 : 45); Com_sprintf(result[side], 256, "%d", i);
	} else if (k < 77) {
		opname = "auto demo"; S->configstrings[1005] = rn(3) ? "7" : rn(2) ? "3" : "5";
		n = ran[side]; CALL(SV_CheckDemoRecording)(); if (ran[side] != n) HIT(46);
	} else if (k < 89) {
		opname = "frame";
		if (rn(20) == 0) sv_killserver->integer = 1;
		if (rn(30) == 0) { SS->time = 0x70000000 - (rn(2) ? 0 : rn(400)); }
		if (rn(30) == 0) { SS->numSnapshotEntities = 1000 + rn(1000); SS->nextSnapshotEntities = 0x7FFFFFFE - SS->numSnapshotEntities - rn(2); }
		if (rn(10) == 0) S->restartTime = S->time + rn(3) - 1;
		if (rn(4) == 0) cvar_modifiedFlags = rnd() & (CVAR_SERVERINFO | CVAR_SYSTEMINFO | CVAR_USERINFO);
		if (sv_fps->integer < 1) HIT(56);
		if (com_timescale->value != 1 && com_timescale->value < 0.01f) HIT(55);
		if (!com_sv_running->integer) HIT(59);
		if (sv_killserver->integer) HIT(49);
		if (SS->time > 0x70000000) HIT(50);
		if (SS->nextSnapshotEntities >= 0x7FFFFFFE - SS->numSnapshotEntities) HIT(51);
		if (cvar_modifiedFlags & CVAR_SERVERINFO) HIT(53);
		if (cvar_modifiedFlags & CVAR_SYSTEMINFO) HIT(54);
		if (S->restartTime && S->time >= S->restartTime) HIT(52);
		if (cl_paused->integer && com_sv_running->integer && !sv_killserver->integer) { for (n = 0, i = 0; i < nslots; i++) n += SS->clients[i].state >= CS_CONNECTED && SS->clients[i].netchan.remoteAddress.type != NA_BOT; if (n <= 1) HIT(58); }
		CALL(SV_Frame)(rn(5) ? rn(120) : rn(2) ? 0 : 600 + rn(400));
		Com_sprintf(result[side], 256, "%d %d %d", S->time, S->timeResidual, cvar_modifiedFlags);
		/* the map starts again in the game, with new times */
		if (SS->time > 0x70000000) SS->time = 100000;
		if (SS->nextSnapshotEntities >= 0x7FFFFFFE - SS->numSnapshotEntities) SS->nextSnapshotEntities = SS->numSnapshotEntities = 0;
	} else if (k < 90) {
		char t[100]; opname = "veto"; sprintf(t, rn(2) ? "veto" : rn(2) ? "VETO now" : rn(2) ? "" : "map x");
		if (!Q_stricmpn(t, "veto", 4)) HIT(57);
		CALL(SV_ParseGameRemoteCommand)(t);
	} else if (k < 92) {
		if (rn(3)) {
			opname = "drdos"; from = address(); if (Sys_IsLANAddress(from)) HIT(64); if (from.type != NA_IP && from.type != NA_LOOPBACK) HIT(6);
			i = CALL(SV_CheckDRDoS)(from); Com_sprintf(result[side], 256, "%d", i);
			/* again from there, at once and at the log's limit exactly */
			if (rn(3) == 0) for (n = 2 + rn(4); n > 0; n--) { SS->time += rn(3) ? 0 : 1000 - rn(2); i = CALL(SV_CheckDRDoS)(from); Q_strcat(result[side], 256, i ? "1" : "0"); }
		} else {
			/* many networks at once */
			int j, nb = 20 + rn(60), base = rn(5);
			opname = "flood";
			for (j = 0; j < nb; j++) {
				char line[40]; netadr_t f; memset(&f, 0, sizeof(f)); f.type = NA_IP; f.ip[0] = 11; f.ip[1] = (byte)((base + j) / 200); f.ip[2] = (byte)((base + j) % 200); f.ip[3] = 7; f.port = 27960;
				sprintf(line, "%s c%d", rn(2) ? "getinfo" : "getstatus", j);
				MSG_InitOOB(&m, buf, MAX_MSGLEN); MSG_WriteLong(&m, -1); memcpy(buf + 4, line, strlen(line)); m.cursize = 4 + (int)strlen(line); m.readcount = 0; m.bit = 0;
				CALL(SV_ConnectionlessPacket)(f, &m);
				if (rn(8) == 0) SS->time += rn(3) ? rn(300) : 1000; /* the log's limit exactly too */
			}
		}
	} else if (k < 96) { opname = "client"; change_client(num(c)); }
	else if (k < 98) { opname = "cvars"; for (n = nslots, change_cvars(); n > nslots; n--) SS_->numClients = nslots = n; }
	else if (k < 99) { opname = "vars"; change_vars(); }
	else if (k < 100) { opname = "level"; S->lastVoteTime = SS->time - rn(1000); S->restartTime = rn(2) ? 0 : S->time + rn(400); SS->nextHeartbeatTime = SS->time + rn(600000) - 300000; }
	else if (k < 130) command(S, SS);
	else if (k < 134) {
		client_t *r = NULL;
		opname = "write demo";
		for (i = 0; i < MAXC && !r; i++) if (SS->clients[(num(c) + i) % MAXC].demo_recording) r = &SS->clients[(num(c) + i) % MAXC];
		if (r) {
			if (rn(6) == 0) { MSG_InitOOB(&m, buf, MAX_MSGLEN); MSG_WriteLong(&m, -1); MSG_WriteByte(&m, 'x'); }
			else { MSG_Init(&m, buf, MAX_MSGLEN); MSG_Bitstream(&m); MSG_WriteLong(&m, rn(1000)); for (i = rn(40); i > 0; i--) MSG_WriteBits(&m, (int)rnd(), 1 + rn(32)); }
			CALL(SVD_WriteDemoFile)(r, &m);
			if (buf[0] != 0xff || buf[1] != 0xff || buf[2] != 0xff || buf[3] != 0xff) HIT(121);
		}
	} else if (k < 136) {
		char names[NCMD * 34]; int before;
		opname = "register";
		ncmds[side] = 0; CALL(sv_ccmds_reset)(); CALL(SV_AddOperatorCommands)(); before = ncmds[side]; CALL(SV_AddOperatorCommands)(); CALL(SV_RemoveOperatorCommands)();
		HIT(128); if (!com_dedicated->integer) HIT(127);
		names[0] = 0; for (i = 0; i < ncmds[side]; i++) { Q_strcat(names, sizeof(names), cmds[side][i].name); Q_strcat(names, sizeof(names), " "); }
		tf("registered %s", names);
		Com_sprintf(result[side], 256, "%d %d", before, ncmds[side]);
	} else {
		opname = "restart state";
		S->restartTime = rn(3) ? 0 : S->time + rn(9000);
		if (rn(2)) S->serverId = (int)rnd();
		sv_maxclients->modified = rn(5) == 0; sv_gametype->modified = rn(5) == 0;
		strcpy(var("g_doWarmup"), rn(3) ? "0" : "1");
		if (rn(3) == 0) for (i = 0; i < MAXC; i++) SS->clients[i].ready = rn(3) == 0;
		if (rn(4) == 0) SS->clients[rn(MAXC)].netchan.remoteAddress.type = NA_BOT;
		if (rn(2)) name(SS->clients[rn(MAXC)].name);
	}
	th(cmd_text.data, cmd_text.cursize);
	if (rd_buffer) { fprintf(stderr, "side %d: still redirected after %s\n", side, opname); abort(); }
}

/* without what lies between its fields */
static void tidy(netadr_t *a) { netadr_t t; memset(&t, 0, sizeof(t)); t.type = a->type; memcpy(t.ip, a->ip, sizeof(t.ip)); t.port = a->port; memcpy(a, &t, sizeof(t)); }

static int compare(char *why, int len, int full) {
	static client_t a, b; int i;
	if (hash[0] != hash[1]) { Com_sprintf(why, len, "%s: the calls differ", opname); return 1; }
	if (strcmp(errtext[0], errtext[1])) { Com_sprintf(why, len, "%s: error '%s' / '%s'", opname, errtext[0], errtext[1]); return 1; }
	if (memcmp(result[0], result[1], sizeof(result[0]))) { Com_sprintf(why, len, "%s: result %s / %s", opname, result[0], result[1]); return 1; }
	if (opened[0] != opened[1]) { Com_sprintf(why, len, "%s: %d / %d files", opname, opened[0], opened[1]); return 1; }
	if (memcmp(cvafter[0], cvafter[1], sizeof(cv))) { for (i = 0; i < NCV && !memcmp(&cvafter[0][i], &cvafter[1][i], sizeof(cvar_t)); i++) {} Com_sprintf(why, len, "%s: cvar %d", opname, i); return 1; }
	if (memcmp(env_after[0], env_after[1], sizeof(env_after[0]))) { Com_sprintf(why, len, "%s: modified flags %d / %d, time_game %d / %d", opname, env_after[0][0], env_after[1][0], env_after[0][1], env_after[1][1]); return 1; }
	if (!full) return 0;
	if (sv.time != ref_sv.time || sv.timeResidual != ref_sv.timeResidual || sv.restartTime != ref_sv.restartTime || sv.lastVoteTime != ref_sv.lastVoteTime
		|| sv.serverId != ref_sv.serverId || sv.state != ref_sv.state || sv.restarting != ref_sv.restarting) { Com_sprintf(why, len, "%s: sv", opname); return 1; }
	if (svs.time != ref_svs.time || svs.nextHeartbeatTime != ref_svs.nextHeartbeatTime || svs.snapFlagServerBit != ref_svs.snapFlagServerBit) { Com_sprintf(why, len, "%s: svs", opname); return 1; }
	tidy(&svs.redirectAddress); tidy(&ref_svs.redirectAddress);
	if (memcmp(&svs.redirectAddress, &ref_svs.redirectAddress, sizeof(netadr_t))) { Com_sprintf(why, len, "%s: redirect address", opname); return 1; }
	for (i = 0; i < MAX_INFO_RECEIPTS; i++) { tidy(&svs.infoReceipts[i].adr); tidy(&ref_svs.infoReceipts[i].adr); }
	if (memcmp(svs.infoReceipts, ref_svs.infoReceipts, sizeof(svs.infoReceipts))) { Com_sprintf(why, len, "%s: info receipts", opname); return 1; }
	if (memcmp(gclients[0], gclients[1], MAXC * sv.gameClientSize)) { Com_sprintf(why, len, "%s: the game's clients", opname); return 1; }
	for (i = 0; i < MAXC; i++) {
		memcpy(&a, &ref_svs.clients[i], sizeof(a)); memcpy(&b, &svs.clients[i], sizeof(b));
		tidy(&a.netchan.remoteAddress); tidy(&b.netchan.remoteAddress);
		a.gentity = (void *)(size_t)(ref_svs.clients[i].gentity ? 1 + ((byte *)ref_svs.clients[i].gentity - gents[0]) / ref_sv.gentitySize : 0);
		b.gentity = (void *)(size_t)(svs.clients[i].gentity ? 1 + ((byte *)svs.clients[i].gentity - gents[1]) / sv.gentitySize : 0);
		if (memcmp(&a, &b, sizeof(a))) {
			size_t o; for (o = 0; ((char *)&a)[o] == ((char *)&b)[o]; o++) {}
			Com_sprintf(why, len, "%s: client %d, byte %d (commands %d, after them %d, frames %d)", opname, i, (int)o, (int)offsetof(client_t, reliableCommands), (int)offsetof(client_t, reliableSequence), (int)offsetof(client_t, frames)); return 1; }
	}
	return 0;
}

/* what holds whatever both sides do */
static int sound(char *why, int len, int injected) {
	int i, j, n;
	for (side = 0; side < 2; side++) {
		if (!injected && errtext[side][0]) { Com_sprintf(why, len, "%s: side %d: error '%s'", opname, side, errtext[side]); return 1; }
		/* no client holds more than it can */
		for (i = 0; i < nslots; i++) {
			client_t *c = &SS_->clients[i];
			if (c->state >= CS_PRIMED && (c->reliableSequence - c->reliableAcknowledge < 0 || c->reliableSequence - c->reliableAcknowledge > MAX_RELIABLE_COMMANDS)) {
				Com_sprintf(why, len, "%s: side %d: client %d holds %d commands", opname, side, i, c->reliableSequence - c->reliableAcknowledge); return 1; }
		}
		/* replies: 3 to a network, MAX_INFO_RECEIPTS in all, in 2 seconds */
		for (i = 0; i < NREPLY && i < nreplies[side]; i++) {
			int t = replies[side][i].time, same = 0, all = 0;
			if (t < 2000) continue;
			for (j = 0; j < NREPLY && j < nreplies[side]; j++) {
				if (replies[side][j].time > t || replies[side][j].time + 2000 <= t) continue;
				if (replies[side][j].lan) continue; /* LAN replies aren't limited */
				all++;
				if (!replies[side][i].lan && !memcmp(replies[side][j].net, replies[side][i].net, 3)) same++;
			}
			if (same > 3 || all > MAX_INFO_RECEIPTS) { Com_sprintf(why, len, "%s: side %d: %d replies to %d.%d.%d.0 and %d in all in 2 seconds", opname, side, same, replies[side][i].net[0], replies[side][i].net[1], replies[side][i].net[2], all); return 1; }
		}
		/* a client recorded holds its file, its own; no other file stays open */
		for (n = 0, i = 0; i < MAXC; i++) {
			client_t *c = &SS_->clients[i]; int f = c->demo_file;
			if (!c->demo_recording) continue;
			if (f <= 0 || f >= MAXF || !files[side][f].used) { Com_sprintf(why, len, "%s: side %d: client %d records to file %d, not open", opname, side, i, f); return 1; }
			for (j = 0; j < i; j++) if (SS_->clients[j].demo_recording && SS_->clients[j].demo_file == f) { Com_sprintf(why, len, "%s: side %d: clients %d and %d record to file %d", opname, side, j, i, f); return 1; }
			n++;
		}
		if (opened[side] != n) { Com_sprintf(why, len, "%s: side %d: %d files open, %d of them demos", opname, side, opened[side], n); return 1; }
	}
	return 0;
}

static void setup(void) {
	server_t *S = S_; serverStatic_t *SS = SS_; int i;
	memset(S, 0, sizeof(*S)); memset(SS, 0, sizeof(*SS)); memset(files[side], 0, sizeof(files[0]));
	opened[side] = 0; nreplies[side] = 0; msclock[side] = 1000 + rn(5000); sysclock[side] = 0; ran[side] = 0;
	if (side) sv_main_reset(); else ref_sv_main_reset();
	S->gentitySize = sizeof(sharedEntity_t) + 64; S->gameClientSize = sizeof(playerState_t) + 64;
	gents[side] = calloc(64, S->gentitySize); gclients[side] = calloc(MAXC, S->gameClientSize); clbuf[side] = calloc(MAXC + 60, sizeof(client_t));
	SS->clients = clbuf[side]; SS->time = rn(4) ? 100000 + rn(100000) : rn(1500); S->time = 5000 + rn(10000); S->state = SS_GAME;
	*(side ? &gvm : &ref_gvm) = (vm_t *)(size_t)(0x1000 + side);
	for (i = 0; i < MAX_CONFIGSTRINGS; i++) S->configstrings[i] = "";
	S->configstrings[CS_SERVERINFO] = "\\sv_hostname\\x\\g_gametype\\4"; S->configstrings[CS_SYSTEMINFO] = "\\sv_pure\\0";
	if (rn(2)) S->configstrings[CS_WARMUP] = "123";
	S->configstrings[1000 + rn(20)] = "a configstring";
	S->checksumFeed = (int)rnd(); S->serverId = rn(100000);
	for (i = rn(20); i > 0; i--) {
		int e = rn(MAX_GENTITIES); entityState_t *b = &S->svEntities[e].baseline;
		b->number = e; b->eType = rn(10); b->modelindex = rn(256); b->frame = rn(50); b->solid = rn(1000);
		b->pos.trBase[0] = (float)(rn(2000) - 1000); b->pos.trBase[1] = (float)rn(300) / 7; b->apos.trBase[1] = (float)rn(360);
		if (rn(4) == 0) { memset(b, 0, sizeof(*b)); b->number = e; } /* the same as nothing, but its number */
	}
	SS_->numClients = nslots = MAXC;
	for (i = 0; i < MAXC; i++) { SS->clients[i].netchan.remoteAddress = address(); SS->clients[i].netchan.qport = 1 + rn(3); name(SS->clients[i].name); change_client(i); }
	ncmds[side] = 0; CALL(sv_ccmds_reset)(); CALL(SV_AddOperatorCommands)();
}
static void teardown(void) { for (side = 0; side < 2; side++) { free(gents[side]); free(gclients[side]); free(clbuf[side]); } }

/* sv_maxclients is only for the next map: before every operation each side finds
 * another wrong number in it, so whatever goes by it does different things */
static int decoy(int i, int n) { unsigned h = (i + 1) * 2654435761u; int d[7] = { n, n - 1, 0, -1, n + 1, 64, 1 << 20 }; return d[((h >> 16) % 7 + (side ? 1 + (h >> 8) % 6 : 0)) % 7]; }
int main_run(unsigned s, int nops, int verb, int often, char *why, int whylen) {
	int i, bad = 0; unsigned long long keep;
	static int inited; if (!inited) { inited = 1; cvars_init(); }
	{ int k; for (k = 0; k < 2; k++) { sprintf(infostrings[k], "\\sv_hostname\\x\\g_gametype\\%d", k); } memset(infostrings[1] + 30, 'i', 900); infostrings[1][28] = '\\'; infostrings[1][29] = 'k'; infostrings[1][30] = '\\'; infostrings[1][1000] = 0; }
	verbose = verb; fail_at = 0; if (getenv("SV_OFTEN")) often = 1;
	side = 0; seed(s ^ 0xaaaa); change_cvars(); change_vars();
	for (side = 0; side < 2; side++) { hash[side] = 1; errtext[side][0] = 0; seed(s); setup(); }
	seed(s ^ 0x5555);
	for (i = 0; i < nops && !bad; i++) {
		unsigned os = rnd(); int inject = rn(25) == 0 ? 1 + rn(30) : 0;
		keep = rs; memcpy(cvsave, cv, sizeof(cv)); nslots_save = nslots; env_save[0] = cvar_modifiedFlags; env_save[1] = time_game;
		for (side = 0; side < 2; side++) {
			memcpy(cv, cvsave, sizeof(cv)); SS_->numClients = nslots = nslots_save; sv_maxclients->integer = decoy(i, nslots); cvar_modifiedFlags = env_save[0]; time_game = env_save[1];
			calls = 0; fail_at = inject; hash[side] = 1; errtext[side][0] = 0;
			seed(os); srand(os);
			if (setjmp(jb) == 0) op();
			*(side ? &gvm : &ref_gvm) = (vm_t *)(size_t)(0x1000 + side); /* an error may have come while it was away */
			sv_maxclients->integer = 0;
			memcpy(cvafter[side], cv, sizeof(cv)); env_after[side][0] = cvar_modifiedFlags; env_after[side][1] = time_game;
			/* files an error left open are closed by the engine */
			if (errtext[side][0]) {
				int f, j; client_t *cl;
				for (f = 1; f < MAXF; f++) {
					if (!files[side][f].used) continue;
					for (j = 0; j < MAXC; j++) { cl = &SS_->clients[j]; if (cl->demo_recording && cl->demo_file == f) break; }
					if (j == MAXC) close_file(f);
				}
				/* a demo cut short as its file closed */
				for (j = 0; j < MAXC; j++) { cl = &SS_->clients[j]; if (cl->demo_recording && (cl->demo_file <= 0 || cl->demo_file >= MAXF || !files[side][cl->demo_file].used)) { cl->demo_recording = qfalse; cl->demo_file = -1; } }
			}
		}
		/* an error ends the server in the game; here it goes on, so what an error
		 * cut short (a drop for too many commands) is done the same for both */
		if (errtext[0][0] || errtext[1][0]) { int j; for (side = 0; side < 2; side++) for (j = 0; j < MAXC; j++) { client_t *c = &SS_->clients[j]; if (c->reliableSequence - c->reliableAcknowledge > MAX_RELIABLE_COMMANDS || c->reliableSequence - c->reliableAcknowledge < 0) c->reliableAcknowledge = c->reliableSequence; } }
		main_stats[0]++; fail_at = 0;
		if (verbose > 1) fprintf(stderr, "op %d: %s%s\n", i, opname, errtext[0][0] ? va(" (error: %s)", errtext[0]) : "");
		bad = compare(why, whylen, often || i % 16 == 15 || i == nops - 1) || sound(why, whylen, !strcmp(errtext[0], "injected"));
		rs = keep;
	}
	teardown();
	return bad ? i : 0;
}
