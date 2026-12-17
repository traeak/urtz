/* Stubs and the scenario driver for src/client/parse_test.zig: the client
 * state for both sides (cl, clc, cls for the Zig, ref_* for the C), the
 * engine calls cl_parse.c and cl_net_chan.c make (each traced into the
 * calling side's digest), a server that writes gamestates, snapshots,
 * server commands and downloads with the engine's MSG_* calls (src/net,
 * linked in), and the random operations run on both sides. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <stddef.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include "../code/client/client.h"

clientActive_t cl, ref_cl;
clientConnection_t clc, ref_clc;
clientStatic_t cls, ref_cls;
int oldsize;

static cvar_t cv_shownet, cv_paused, cv_developer, cv_autorec;
cvar_t *cl_shownet = &cv_shownet;
cvar_t *cl_paused = &cv_paused;
cvar_t *com_developer = &cv_developer;
cvar_t *cl_autoRecordDemo = &cv_autorec;

extern int ref_cl_connectedToPureServer, ref_cl_connectedToCheatServer;
void ref_CL_ParseServerMessage(msg_t *msg);
void ref_CL_SystemInfoChanged(void);
void ref_CL_Netchan_Transmit(netchan_t *chan, msg_t *msg);
void ref_CL_Netchan_TransmitNextFragment(netchan_t *chan);
qboolean ref_CL_Netchan_Process(netchan_t *chan, msg_t *msg);

static int side; /* 0: the C, 1: the Zig */
int parse_stats[8]; /* ops, errors, snapshots, gamestates, download writes, compressed lists, transmits, decoded */
static int verbose;
#define CL (side ? &cl : &ref_cl)
#define CLC (side ? &clc : &ref_clc)
#define CLS (side ? &cls : &ref_cls)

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
static void tf(const char *fmt, ...) {
	char b[8192];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	ts(b);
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
void QDECL Com_Printf(const char *fmt, ...) {
	char b[4096];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	tf("P %s", b);
	if (!side && !strncmp(b, "Pure filelist (", 15)) parse_stats[5]++;
}
void QDECL Com_DPrintf(const char *fmt, ...) {
	char b[4096];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	tf("D %s", b);
}

/* ---- cvars, one table a side ----------------------------------------- */

typedef struct { char name[64]; char value[256]; int flags; } scvar_t;
static scvar_t cvars[2][96];
static int ncvars[2];
static cvar_t dummy_cvar;

static scvar_t *cv_find(const char *n) {
	int i;
	for (i = 0; i < ncvars[side]; i++)
		if (!Q_stricmp(cvars[side][i].name, n)) return &cvars[side][i];
	return NULL;
}
static scvar_t *cv_make(const char *n, const char *v, int flags) {
	scvar_t *s;
	if (ncvars[side] == 96) return NULL;
	s = &cvars[side][ncvars[side]++];
	Q_strncpyz(s->name, n, sizeof(s->name));
	Q_strncpyz(s->value, v, sizeof(s->value));
	s->flags = flags;
	return s;
}
cvar_t *Cvar_Get(const char *name, const char *value, int flags) {
	scvar_t *s;
	tf("Cvar_Get %s %s %d\n", name, value, flags);
	s = cv_find(name);
	if (!s) cv_make(name, value, flags);
	else s->flags |= flags;
	return &dummy_cvar;
}
static void cv_set(const char *name, const char *value) {
	scvar_t *s = cv_find(name);
	if (!s) cv_make(name, value, 0);
	else Q_strncpyz(s->value, value, sizeof(s->value));
}
void Cvar_Set(const char *name, const char *value) {
	tf("Cvar_Set %s %s\n", name, value);
	cv_set(name, value);
}
void Cvar_SetValue(const char *name, float value) {
	char b[64];
	if (value == (int)value) Com_sprintf(b, sizeof(b), "%i", (int)value);
	else Com_sprintf(b, sizeof(b), "%f", value);
	tf("Cvar_SetValue %s %s\n", name, b);
	cv_set(name, b);
}
int Cvar_Flags(const char *name) {
	scvar_t *s = cv_find(name);
	tf("Cvar_Flags %s\n", name);
	return s ? s->flags : CVAR_NONEXISTENT;
}
char *Cvar_VariableString(const char *name) {
	scvar_t *s = cv_find(name);
	tf("Cvar_VariableString %s\n", name);
	return s ? s->value : "";
}
float Cvar_VariableValue(const char *name) {
	scvar_t *s = cv_find(name);
	tf("Cvar_VariableValue %s\n", name);
	return s ? atof(s->value) : 0;
}
void Cvar_SetCheatState(void) { tf("Cvar_SetCheatState\n"); }

static void cvars_reset(void) {
	int s;
	for (s = 0; s < 2; s++) {
		side = s;
		ncvars[s] = 0;
		memset(cvars[s], 0, sizeof(cvars[s]));
		cv_make("fs_game", "", CVAR_INIT | CVAR_SYSTEMINFO);
		cv_make("sv_pure", "0", CVAR_SYSTEMINFO);
		cv_make("sv_cheats", "0", CVAR_SYSTEMINFO | CVAR_ROM);
		cv_make("g_gear", "0", CVAR_SYSTEMINFO);
		cv_make("name", "player", CVAR_USERINFO | CVAR_ARCHIVE);
		cv_make("timescale", "1", CVAR_CHEAT);
		cv_make("cl_paused", "0", CVAR_ROM);
		cv_make("sv_made", "x", CVAR_SERVER_CREATED | CVAR_ROM);
	}
}

/* ---- the rest of the engine ------------------------------------------ */

static int fopen_fail, proc_ret; /* ops, errors, snapshots, gamestates, download writes, compressed lists, transmits, decoded */

void Con_Close(void) { tf("Con_Close\n"); }
void CL_ClearState(void) { tf("CL_ClearState\n"); memset(CL, 0, sizeof(cl)); }
void CL_AddReliableCommand(const char *cmd) {
	clientConnection_t *c = CLC;
	tf("CL_AddReliableCommand %s\n", cmd);
	if (c->reliableSequence - c->reliableAcknowledge > MAX_RELIABLE_COMMANDS)
		Com_Error(ERR_DROP, "Client command overflow");
	c->reliableSequence++;
	Q_strncpyz(c->reliableCommands[c->reliableSequence & (MAX_RELIABLE_COMMANDS - 1)], cmd, MAX_STRING_CHARS);
}
void CL_StopRecord_f(void) { tf("CL_StopRecord_f\n"); CLC->demorecording = qfalse; }
qboolean FS_ConditionalRestart(int feed) { tf("FS_ConditionalRestart %d\n", feed); return qfalse; }
void CL_InitDownloads(void) { tf("CL_InitDownloads\n"); if (!side) parse_stats[3]++; }
void CL_NextDownload(void) { tf("CL_NextDownload\n"); }
void CL_WritePacket(void) { tf("CL_WritePacket\n"); }
void FS_PureServerSetLoadedPaks(const char *sums, const char *names) {
	tf("FS_PureServerSetLoadedPaks\n");
	ts(sums);
	ts(names);
	if (verbose >= 3) fprintf(stderr, "    sums \"%s\"\n    names \"%s\"\n", sums, names);
}
void FS_PureServerSetReferencedPaks(const char *sums, const char *names) {
	tf("FS_PureServerSetReferencedPaks\n");
	ts(sums);
	ts(names);
}
qboolean FS_CheckDirTraversal(const char *d) { tf("FS_CheckDirTraversal %s\n", d); return strstr(d, "..") != NULL; }
fileHandle_t FS_SV_FOpenFileWrite(const char *n) { tf("FS_SV_FOpenFileWrite %s\n", n); return fopen_fail ? 0 : 7; }
int FS_Write(const void *b, int len, fileHandle_t f) { if (!side) parse_stats[4]++; tf("FS_Write %d %d\n", len, f); th(b, len); return len; }
void FS_FCloseFile(fileHandle_t f) { tf("FS_FCloseFile %d\n", f); }
void FS_SV_Rename(const char *a, const char *b) { tf("FS_SV_Rename %s %s\n", a, b); }
void Netchan_Transmit(netchan_t *chan, int len, const byte *d) { if (!side) parse_stats[6]++; tf("Netchan_Transmit %d\n", len); if (len > 0) th(d, len); }
void Netchan_TransmitNextFragment(netchan_t *chan) { tf("Netchan_TransmitNextFragment\n"); }
qboolean Netchan_Process(netchan_t *chan, msg_t *m) {
	int s;
	MSG_BeginReadingOOB(m);
	s = MSG_ReadLong(m);
	tf("Netchan_Process %d\n", s);
	return proc_ret;
}

/* ---- random numbers -------------------------------------------------- */

static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }

static int rword(void) {
	float f;
	int v;
	switch (rn(6)) {
	case 0: return 0;
	case 1: return rn(16);
	case 2: return rn(2000) - 1000;
	case 3: f = (float)(rn(20000) - 10000) / (1 + rn(8)); memcpy(&v, &f, 4); return v;
	case 4: f = (float)rn(4096); memcpy(&v, &f, 4); return v;
	default: return (int)rnd();
	}
}

static const char textchars[] = "abcdefghijklmnopqrstuvwxyz0123456789 _-.\\\"%;/:@";
static void rstring(char *out, int len, int wild) {
	int i;
	for (i = 0; i < len; i++) {
		if (wild && rn(8) == 0) out[i] = (char)(1 + rn(255));
		else out[i] = textchars[rn(sizeof(textchars) - 1)];
	}
	out[len] = 0;
}

/* ---- the server -------------------------------------------------------- */

#define SMAX 400
typedef struct { int seq, valid, n; int nums[SMAX]; entityState_t es[SMAX]; playerState_t ps; } sframe_t;
static entityState_t sbase[MAX_GENTITIES], world[MAX_GENTITIES];
static int live[MAX_GENTITIES];
static sframe_t sframes[64];
static playerState_t sps;
static int sseq, scmd, stime, sdlblock;
static int force_d = -1, force_crowd; /* for the flood: this delta, and a crowd */

static void mutate(void *p, int words, int keep_first) {
	int *w = p;
	int k = rn(4);
	while (k-- > 0) w[keep_first + rn(words - keep_first)] = rword();
}

static void server_reset(void) {
	int i;
	memset(sbase, 0, sizeof(sbase));
	memset(world, 0, sizeof(world));
	memset(live, 0, sizeof(live));
	memset(sframes, 0, sizeof(sframes));
	memset(&sps, 0, sizeof(sps));
	for (i = 0; i < MAX_GENTITIES - 1; i++) {
		world[i].number = i;
		sbase[i].number = i;
		if (rn(3) == 0) mutate(&sbase[i], sizeof(entityState_t) / 4, 1);
	}
	sseq = 1 + rn(1000);
	scmd = rn(100);
	stime = rn(100000);
	sdlblock = 0;
}

/* the pure list as SV_MakeCompressedPureList writes it */
static const char val2char[] = "\x00 !#%&'()+,-.0123456789;=@[]^_`abcdefghijklmnopqrstuvwxyz{}~";
static int char2val(int ch) {
	int i;
	for (i = 0; i < 60; i++) if (val2char[i] == ch) return i;
	return -1;
}
static int encode6(const char *nam, unsigned char *buf, int blen) {
	static char tmp[80000];
	char *tp = tmp + 1;
	int ol = 0;
	tmp[0] = ' ';
	while (*nam) *(tp++) = (char)tolower(*(nam++));
	*tp = 0;
	tp = tmp;
	while (1) {
		int x;
		char ch = *tp;
		if (ch == ' ' && tp[1] == 'u' && tp[2] == 't' && tp[3] == '4' && tp[4] == '_') { x = 60; tp += 5; }
		else if (ch == ' ' && tp[1] == 'u' && tp[2] == 't' && tp[3] == '_') { x = 61; tp += 4; }
		else if (ch == '_' && tp[1] == 'b' && tp[2] == 'e' && tp[3] == 't' && tp[4] == 'a') { x = 62; tp += 5; }
		else if (ch == 'j' && tp[1] == 'u' && tp[2] == 'm' && tp[3] == 'p' && tp[4] == 's') { x = 63; tp += 5; }
		else { x = char2val((unsigned char)ch); tp++; }
		if (x == -1) x = char2val('~');
		buf[ol++] = (unsigned char)x;
		if (ol == blen) { buf[ol - 1] = 0; return -1; }
		if (!ch) return ol;
	}
}

/* fills cs[0..PURE_COMPRESS_NUMCS) with the 7-bit text of a pure list of
   n paks (names and checksums returned for reference); returns 0 if it
   doesn't fit */
static int pure_raw; /* make_pure: arbitrary 6-bit symbols, and data cut short */
static int make_pure(char cs[PURE_COMPRESS_NUMCS][1025], int n) {
	static unsigned char buf[PURE_COMPRESS_BUFFER];
	static char names[70000];
	static const char *pieces[] = { "ut4_", "ut_", "_beta", "jumps", "zpak", "q3ut4", "abc", "-x", "~" };
	msg_t msg;
	int i, j, bl, sh, shl, ol, csnr, l;
	char tmp[1025];

	memset(cs, 0, PURE_COMPRESS_NUMCS * 1025);
	l = n;
	for (i = 0; i < n * 4; i++) buf[2 + i] = (unsigned char)rnd();
	bl = n * 4;
	buf[0] = l & 255;
	buf[1] = (l >> 8) & 255;
	names[0] = 0;
	if (n >= 1000) {
		/* " ut4_" is one symbol: room for checksums past the sums buffer */
		int nl = 0;
		for (i = 0; i < n; i++) { memcpy(names + nl, i ? " ut4_" : "ut4_", i ? 5 : 4); nl += i ? 5 : 4; }
		names[nl] = 0;
	} else {
		int huge = rn(12) == 0; /* one name that decodes past the names buffer */
		int nl = 0;
		for (i = 0; i < n; i++) {
			char nm[64];
			nm[0] = 0;
			for (j = 1 + rn(3); j > 0; j--) Q_strcat(nm, sizeof(nm), pieces[rn(9)]);
			if (rn(10) == 0) Q_strcat(nm, sizeof(nm), "QX!");
			if (i) names[nl++] = ' ';
			strcpy(names + nl, nm);
			nl += strlen(nm);
			if (huge && i == 0) {
				for (j = 5000 + rn(3000); j > 0 && nl < (int)sizeof(names) - 100; j--) { memcpy(names + nl, "jumps", 5); nl += 5; }
				names[nl] = 0;
			}
		}
	}
	memset(&msg, 0, sizeof(msg));
	msg.cursize = 2 + bl;
	if (pure_raw) {
		/* symbols out of range, a 0 first, no terminator, nothing at all */
		int len = rn(4) ? rn(200) : 0;
		for (i = 0; i < len; i++) buf[msg.cursize + i] = rn(30) ? rn(64) : 64 + rn(192);
		if (len && rn(4) == 0) buf[msg.cursize] = 0;
		if (len && rn(3) == 0) buf[msg.cursize + len - 1] = 0;
		i = len;
	} else {
		i = encode6(names, buf + msg.cursize, sizeof(buf) - msg.cursize);
		if (i < 0) return 0;
	}
	msg.cursize += i;
	msg.maxsize = sizeof(buf);
	msg.data = buf;
	if (i) Huff_Compress(&msg, 2 + bl);
	bl = msg.cursize;
	if (pure_raw && rn(3) == 0) bl -= rn(4 < bl ? 4 : bl);

	csnr = sh = shl = ol = 0;
#define PUT(ch) do { tmp[ol++] = (char)(ch); if (ol == sizeof(tmp) - 1) { tmp[ol] = 0; if (csnr == PURE_COMPRESS_NUMCS) return 0; strcpy(cs[csnr++], tmp); ol = 0; } } while (0)
	for (i = 0; i < bl; i++) {
		sh = (sh << 8) | buf[i];
		shl += 8;
		while (shl >= 7) {
			int v;
			shl -= 7;
			v = (sh >> shl) & 127;
			if (v == 0 || v == '"' || v == '%' || v == '@') { PUT('@'); PUT(v + 1); }
			else PUT(v);
		}
	}
	if (shl > 0) {
		int v = (sh << (7 - shl)) & 127;
		if (v == 0 || v == '"' || v == '%' || v == '@') { PUT('@'); PUT(v + 1); }
		else PUT(v);
	}
	if (ol) {
		if (csnr == PURE_COMPRESS_NUMCS) return 0;
		tmp[ol] = 0;
		strcpy(cs[csnr], tmp);
	}
#undef PUT
	return 1;
}

static void info_add(char *info, int size, const char *k, const char *v) {
	Q_strcat(info, size, "\\");
	Q_strcat(info, size, k);
	Q_strcat(info, size, "\\");
	Q_strcat(info, size, v);
}

static void make_systeminfo(char *info, int size, int *compressed) {
	char v[512];
	int i;
	info[0] = 0;
	info_add(info, size, "sv_serverid", va("%d", rn(3) ? rn(100000) : (int)rnd()));
	if (rn(3)) info_add(info, size, "sv_cheats", rn(2) ? "1" : "0");
	*compressed = rn(3) == 0;
	if (*compressed) {
		info_add(info, size, "sv_paks", "*");
		info_add(info, size, "sv_pakNames", "*");
	} else if (rn(2)) {
		info_add(info, size, "sv_paks", va("%d %d %d", (int)rnd(), (int)rnd(), (int)rnd()));
		info_add(info, size, "sv_pakNames", "zpak000 zpak001 ut4_abbey");
	}
	if (rn(2)) {
		info_add(info, size, "sv_referencedPaks", va("%d %d", (int)rnd(), (int)rnd()));
		info_add(info, size, "sv_referencedPakNames", "q3ut4/zpak000 q3ut4/ut4_abbey");
	}
	switch (rn(5)) {
	case 0: info_add(info, size, "fs_game", "q3ut4"); break;
	case 1: info_add(info, size, "fs_game", "../evil"); break;
	case 2: info_add(info, size, "fs_game", ""); break;
	}
	if (rn(2)) info_add(info, size, "sv_pure", rn(2) ? "1" : "0");
	for (i = rn(6); i > 0; i--) {
		static const char *keys[] = { "name", "timescale", "g_gear", "sv_made", "newvar1", "newvar2", "cl_paused", "FS_GAME" };
		rstring(v, rn(rn(10) ? 20 : 400), 0);
		/* no separators inside a value */
		{ char *p; for (p = v; *p; p++) if (*p == '\\') *p = '/'; }
		info_add(info, size, keys[rn(8)], v);
	}
}

static void write_gamestate(msg_t *m) {
	static char info[BIG_INFO_STRING];
	static char big[BIG_INFO_STRING];
	char pure[PURE_COMPRESS_NUMCS][1025];
	int i, n, compressed, used;

	MSG_WriteByte(m, svc_gamestate);
	MSG_WriteLong(m, rn(8) ? ++scmd : scmd - rn(5));

	/* serverinfo */
	info[0] = 0;
	if (rn(4)) info_add(info, sizeof(info), "g_gametype", va("%d", rn(12)));
	if (rn(4)) info_add(info, sizeof(info), "g_walljumps", va("%d", rn(10)));
	if (rn(4)) info_add(info, sizeof(info), "sv_allowDownload", va("%d", rn(3)));
	if (rn(3)) {
		rstring(big, rn(4) ? 20 : 300, 0);
		{ char *p; for (p = big; *p; p++) if (*p == '\\') *p = '/'; }
		info_add(info, sizeof(info), "sv_dlURL", big);
	}
	if (rn(4)) info_add(info, sizeof(info), "mapname", rn(10) ? "ut4_abbey" : "ut4_a_very_long_map_name_that_goes_on_and_on_and_on_past_sixty_four_characters");
	MSG_WriteByte(m, svc_configstring);
	MSG_WriteShort(m, CS_SERVERINFO);
	MSG_WriteBigString(m, info);
	used = 1 + strlen(info) + 1;

	make_systeminfo(info, sizeof(info), &compressed);
	MSG_WriteByte(m, svc_configstring);
	MSG_WriteShort(m, CS_SYSTEMINFO);
	MSG_WriteBigString(m, info);

	used += strlen(info) + 1;
	pure_raw = rn(4) == 0;
	if (compressed && make_pure(pure, pure_raw ? 1 + rn(60) : rn(4) ? 1 + rn(60) : rn(3) ? 1 + rn(400) : 1000 + rn(900))) {
		for (i = 0; i < PURE_COMPRESS_NUMCS; i++) {
			if (!pure[i][0] && rn(4)) continue;
			MSG_WriteByte(m, svc_configstring);
			MSG_WriteShort(m, MAX_CONFIGSTRINGS - PURE_COMPRESS_NUMCS + i);
			MSG_WriteBigString(m, pure[i]);
			used += strlen(pure[i]) + 1;
		}
	}
	pure_raw = 0;

	for (n = rn(8) ? rn(10) : -3; n != 0; n += n < 0 ? 1 : -1) {
		/* n < 0: a few huge ones, past MAX_GAMESTATE_CHARS together */
		int len = n < 0 ? 5000 + rn(BIG_INFO_STRING - 5001) : rn(10) ? rn(100) : rn(4) ? rn(1500) : rn(BIG_INFO_STRING - 1);
		rstring(big, len, 0);
		MSG_WriteByte(m, svc_configstring);
		MSG_WriteShort(m, rn(30) ? 2 + rn(MAX_CONFIGSTRINGS - 2 - PURE_COMPRESS_NUMCS) : rn(3) ? -1 - rn(5) : MAX_CONFIGSTRINGS + rn(5));
		MSG_WriteBigString(m, big);
		used += len + 1;
	}
	if (rn(6) == 0) {
		/* up to MAX_GAMESTATE_CHARS exactly, or one past */
		int len = MAX_GAMESTATE_CHARS - used - 1 + rn(2);
		if (0 <= len && len < BIG_INFO_STRING - 1) {
			rstring(big, len, 0);
			MSG_WriteByte(m, svc_configstring);
			MSG_WriteShort(m, 2 + rn(100));
			MSG_WriteBigString(m, big);
		}
	}
	for (n = rn(20); n > 0; n--) {
		entityState_t nullstate;
		int num = rn(MAX_GENTITIES - 1);
		memset(&nullstate, 0, sizeof(nullstate));
		MSG_WriteByte(m, svc_baseline);
		MSG_WriteDeltaEntity(m, &nullstate, &sbase[num], qtrue);
	}
	MSG_WriteByte(m, svc_EOF);
	MSG_WriteLong(m, rn(64));
	MSG_WriteLong(m, (int)rnd());
	memset(sframes, 0, sizeof(sframes));
}

static void write_snapshot(msg_t *m) {
	sframe_t *f = &sframes[sseq & 63], *from = NULL;
	int i, d, len, oldi, newi;

	/* the world moves on */
	for (i = rn(12); i > 0; i--) {
		int num = rn(MAX_GENTITIES - 1);
		if (rn(3) == 0) live[num] = !live[num];
		else mutate(&world[num], sizeof(entityState_t) / 4, 1);
	}
	if (force_crowd || rn(10) == 0) {
		/* a crowd, to run around parseEntities */
		for (i = 0; i < SMAX; i++) live[rn(MAX_GENTITIES - 1)] = 1;
	} else if (rn(3) == 0) {
		/* and gone again (by most of them) */
		for (i = 0; i < 3 * SMAX; i++) live[rn(MAX_GENTITIES - 1)] = 0;
	}
	mutate(&sps, sizeof(sps) / 4, 0);

	f->seq = sseq;
	f->valid = 1;
	f->n = 0;
	for (i = 0; i < MAX_GENTITIES - 1 && f->n < SMAX; i++) {
		if (!live[i]) continue;
		f->nums[f->n] = i;
		f->es[f->n] = world[i];
		f->n++;
	}
	f->ps = sps;

	switch (rn(10)) {
	case 0: case 1: d = 0; break;
	case 2: d = 1 + rn(rn(2) ? 12 : 40); break;
	case 3: d = 1 + rn(255); break;
	default: d = 1 + rn(3);
	}
	if (force_d >= 0) d = force_d;
	if (d) {
		sframe_t *o = &sframes[(sseq - d) & 63];
		if (o->valid && o->seq == sseq - d) from = o;
		else if (rn(3)) d = 0;
	}

	MSG_WriteByte(m, svc_snapshot);
	stime += 50;
	MSG_WriteLong(m, stime);
	MSG_WriteByte(m, d);
	MSG_WriteByte(m, rn(8));
	len = rn(30) ? rn(MAX_MAP_AREA_BYTES + 1) : MAX_MAP_AREA_BYTES + 1 + rn(200);
	MSG_WriteByte(m, len);
	for (i = 0; i < len && i < 40; i++) MSG_WriteByte(m, rn(256));
	MSG_WriteDeltaPlayerstate(m, from ? &from->ps : NULL, &f->ps);

	oldi = newi = 0;
	while (newi < f->n || (from && oldi < from->n)) {
		int newnum = newi < f->n ? f->nums[newi] : 99999;
		int oldnum = from && oldi < from->n ? from->nums[oldi] : 99999;
		if (newnum == oldnum) {
			MSG_WriteDeltaEntity(m, &from->es[oldi], &f->es[newi], qfalse);
			oldi++;
			newi++;
		} else if (newnum < oldnum) {
			MSG_WriteDeltaEntity(m, &sbase[newnum], &f->es[newi], qtrue);
			newi++;
		} else {
			MSG_WriteDeltaEntity(m, &from->es[oldi], NULL, qtrue);
			oldi++;
		}
	}
	if (rn(40) == 0) {
		/* out of order */
		MSG_WriteBits(m, rn(MAX_GENTITIES - 1), GENTITYNUM_BITS);
		MSG_WriteDeltaEntity(m, &sbase[0], &world[rn(MAX_GENTITIES - 1)], qtrue);
	}
	MSG_WriteBits(m, MAX_GENTITIES - 1, GENTITYNUM_BITS);
}

static void write_download(msg_t *m) {
	unsigned char data[MAX_MSGLEN];
	int block = rn(6) ? sdlblock : rn(4) ? sdlblock - 1 : rn(70000) - 2;
	int size, i;

	MSG_WriteByte(m, svc_download);
	MSG_WriteShort(m, block);
	if ((block & 0xffff) == 0) {
		if (rn(8)) MSG_WriteLong(m, rn(100000));
		else {
			MSG_WriteLong(m, -1 - rn(3));
			MSG_WriteString(m, rn(2) ? "File not found" : "%s%s%n bad %d");
		}
	}
	switch (rn(12)) {
	case 0: size = 0; break;
	case 1: size = -1 - rn(100); break;
	case 2: size = rn(2) ? MAX_MSGLEN - 1 + rn(3) : MAX_MSGLEN + 1 + rn(100); break;
	default: size = rn(rn(4) ? 1000 : MAX_MSGLEN);
	}
	MSG_WriteShort(m, size);
	for (i = 0; i < size && i < 1200; i++) data[i] = (unsigned char)rnd();
	if (size > 0) MSG_WriteData(m, data, size < 1200 ? size : 1200);
	if (block == sdlblock) sdlblock++;
}

static void write_command(msg_t *m) {
	char s[1400];
	int seq = rn(6) ? ++scmd : rn(2) ? scmd - rn(130) : (int)rnd();
	rstring(s, rn(10) ? rn(60) : rn(1300), 1);
	MSG_WriteByte(m, svc_serverCommand);
	MSG_WriteLong(m, seq);
	MSG_WriteString(m, s);
}

static int server_message(byte *data, int maxsize) {
	msg_t m;
	int n, i;
	MSG_Init(&m, data, maxsize);
	MSG_Bitstream(&m);
	MSG_WriteLong(&m, rn(5) ? ref_clc.reliableSequence - rn(4) : rn(2) ? ref_clc.reliableSequence - MAX_RELIABLE_COMMANDS - 1 + rn(3) : (int)rnd());
	for (n = 1 + rn(4); n > 0; n--) {
		int k = rn(100);
		if (k < 40) write_snapshot(&m);
		else if (k < 62) write_command(&m);
		else if (k < 74) write_download(&m);
		else if (k < 84) write_gamestate(&m);
		else if (k < 92) MSG_WriteByte(&m, svc_nop);
		else if (k < 95) MSG_WriteByte(&m, rn(2) ? svc_bad : rn(2) ? svc_configstring : 9 + rn(247));
		else MSG_WriteByte(&m, svc_baseline);
	}
	if (rn(20)) MSG_WriteByte(&m, svc_EOF);
	if (m.overflowed) return 0;
	/* damage */
	if (rn(4) == 0) {
		for (i = 1 + rn(6); i > 0; i--) if (m.cursize) data[rn(m.cursize)] ^= 1 << rn(8);
	}
	if (rn(20) == 0 && m.cursize) m.cursize = rn(m.cursize);
	return m.cursize;
}

/* ---- operations ------------------------------------------------------- */

typedef struct {
	int kind;
	int len;
	int a, b, c, d;
	byte data[4 * MAX_MSGLEN]; /* bigger than the client's buffer: gamestates past MAX_GAMESTATE_CHARS */
	char str[1100];
} op_t;

static op_t op;
static byte buf[2][4 * MAX_MSGLEN];
static msg_t msgs[2];
static int rets[2];

enum { OP_MESSAGE, OP_TRANSMIT, OP_PROCESS, OP_FRAGMENT, OP_SYSTEMINFO, OP_SHOWNET, OP_DEMO, OP_DOWNLOAD,
	OP_FOPEN, OP_PACKETS, OP_RELIABLE, OP_STRINGS, OP_PUREDAMAGE, OP_SEQJUMP, OP_FLOOD, OP_KINDS };

/* the flood: messages in a row, each a crowd's snapshot */
static byte flood[16][4 * MAX_MSGLEN];
static int flood_len[16], flood_seq[16], nflood;

static void gen_op(void) {
	int k = rn(100);
	memset(&op, 0, sizeof(op) - sizeof(op.data) - sizeof(op.str));
	if (k < 55) op.kind = OP_MESSAGE;
	else if (k < 61) op.kind = OP_TRANSMIT;
	else if (k < 67) op.kind = OP_PROCESS;
	else if (k < 68) op.kind = OP_FRAGMENT;
	else if (k < 73) op.kind = OP_SYSTEMINFO;
	else if (k < 76) op.kind = OP_SHOWNET;
	else if (k < 78) op.kind = OP_DEMO;
	else if (k < 82) op.kind = OP_DOWNLOAD;
	else if (k < 83) op.kind = OP_FOPEN;
	else if (k < 87) op.kind = OP_PACKETS;
	else if (k < 89) op.kind = OP_RELIABLE;
	else if (k < 94) op.kind = OP_STRINGS;
	else if (k < 97) op.kind = OP_PUREDAMAGE;
	else if (k < 99) op.kind = OP_SEQJUMP;
	else op.kind = OP_FLOOD;

	switch (op.kind) {
	case OP_MESSAGE:
		sseq += rn(8) ? 1 : 1 + rn(4);
		op.a = sseq;
		op.len = server_message(op.data, sizeof(op.data));
		break;
	case OP_TRANSMIT: {
		msg_t m;
		int i;
		MSG_Init(&m, op.data, MAX_MSGLEN);
		MSG_Bitstream(&m);
		if (rn(6)) {
			MSG_WriteLong(&m, rn(100000));
			MSG_WriteLong(&m, sseq - rn(3));
			MSG_WriteLong(&m, rn(4) ? scmd - rn(3) : (int)rnd());
		}
		for (i = rn(rn(4) ? 40 : 600); i > 0; i--) MSG_WriteByte(&m, rn(256));
		op.len = m.cursize;
		if (op.len > MAX_MSGLEN) op.len = MAX_MSGLEN;
		if (rn(30) == 0) op.len = MAX_MSGLEN; /* full: the clc_EOF overflows */
		break;
	}
	case OP_PROCESS: {
		int i;
		op.len = rn(10) ? rn(300) : rn(8);
		for (i = 0; i < op.len; i++) op.data[i] = (byte)rnd();
		op.a = rn(5) != 0;	/* Netchan_Process accepts it */
		op.b = rn(3) == 0;	/* and then parse it */
		break;
	}
	case OP_SYSTEMINFO: {
		int compressed;
		make_systeminfo(op.str, sizeof(op.str), &compressed);
		op.a = rn(4) == 0; /* also new pure configstrings */
		break;
	}
	case OP_SHOWNET: op.a = rn(3) ? 0 : rn(4); break;
	case OP_DEMO: op.a = rn(2); op.b = rn(2); op.c = rn(2); op.d = rn(2); break;
	case OP_DOWNLOAD: op.a = rn(4); sdlblock = 0; break;
	case OP_FOPEN: op.a = rn(3) == 0; break;
	case OP_PACKETS: op.a = (int)rnd(); op.b = rn(1000); op.c = rn(2) ? (int)rnd() : rn(100000); break;
	case OP_RELIABLE: op.a = rn(4) ? rn(3) : rn(300); op.b = (int)rnd(); break;
	case OP_STRINGS: op.a = rn(MAX_RELIABLE_COMMANDS); op.b = rn(2); rstring(op.str, rn(10) ? rn(40) : rn(1023), 1); break;
	case OP_PUREDAMAGE: op.a = rn(PURE_COMPRESS_NUMCS); rstring(op.str, rn(10) ? rn(200) : rn(1023), 0); break;
	case OP_FLOOD: {
		int j;
		nflood = 6 + rn(10);
		force_crowd = 1;
		for (j = 0; j < nflood; j++) {
			msg_t m;
			sseq++;
			flood_seq[j] = sseq;
			MSG_Init(&m, flood[j], sizeof(flood[j]));
			MSG_Bitstream(&m);
			MSG_WriteLong(&m, ref_clc.reliableSequence);
			force_d = j == 0 ? 0 : j < nflood - 1 ? 1 : 1 + rn(j);
			write_snapshot(&m);
			MSG_WriteByte(&m, svc_EOF);
			flood_len[j] = m.overflowed ? 0 : m.cursize;
		}
		force_crowd = 0;
		force_d = -1;
		break;
	}
	case OP_SEQJUMP:
		switch (rn(4)) {
		case 0: sseq += 1000 + rn(100000); break;
		case 1: sseq = 0x7fffffff - rn(10); break;
		case 2: sseq = (int)0x80000000 + rn(10); break;
		default: sseq -= rn(100);
		}
		break;
	}
}

/* sets configstring i on this side as CL_ConfigstringModified does */
static void set_cs(int i, const char *s) {
	gameState_t *gs = &CL->gameState;
	int len = strlen(s);
	if (len + 1 + gs->dataCount > MAX_GAMESTATE_CHARS) return;
	gs->stringOffsets[i] = gs->dataCount;
	memcpy(gs->stringData + gs->dataCount, s, len + 1);
	gs->dataCount += len + 1;
}

static void run_op(void) {
	clientActive_t *a = CL;
	clientConnection_t *c = CLC;
	msg_t *m = &msgs[side];

	memcpy(buf[side], op.data, sizeof(op.data));
	MSG_Init(m, buf[side], sizeof(buf[side]));
	m->cursize = op.len;
	rets[side] = -1;

	switch (op.kind) {
	case OP_MESSAGE:
		c->serverMessageSequence = op.a;
		if (side) CL_ParseServerMessage(m);
		else ref_CL_ParseServerMessage(m);
		break;
	case OP_TRANSMIT:
		m->maxsize = MAX_MSGLEN;
		m->bit = op.len * 8;
		if (side) CL_Netchan_Transmit(&c->netchan, m);
		else ref_CL_Netchan_Transmit(&c->netchan, m);
		break;
	case OP_PROCESS:
		proc_ret = op.a;
		rets[side] = side ? CL_Netchan_Process(&c->netchan, m) : ref_CL_Netchan_Process(&c->netchan, m);
		if (!side && rets[side]) parse_stats[7]++;
		if (rets[side] && op.b) {
			c->serverMessageSequence = LittleLong(*(int *)m->data);
			if (side) CL_ParseServerMessage(m);
			else ref_CL_ParseServerMessage(m);
		}
		break;
	case OP_FRAGMENT:
		if (side) CL_Netchan_TransmitNextFragment(&c->netchan);
		else ref_CL_Netchan_TransmitNextFragment(&c->netchan);
		break;
	case OP_SYSTEMINFO:
		set_cs(CS_SYSTEMINFO, op.str);
		if (op.a) {
			char pure[PURE_COMPRESS_NUMCS][1025];
			int i;
			unsigned long long save = rs;
			rs = 0x9e3779b97f4a7c15ULL ^ (unsigned)op.len ^ (unsigned)op.str[3];
			pure_raw = op.str[5] & 1;
			if (make_pure(pure, 1 + (op.str[1] & 63)))
				for (i = 0; i < PURE_COMPRESS_NUMCS; i++) set_cs(MAX_CONFIGSTRINGS - PURE_COMPRESS_NUMCS + i, pure[i]);
			rs = save;
			pure_raw = 0;
		}
		if (side) CL_SystemInfoChanged();
		else ref_CL_SystemInfoChanged();
		break;
	case OP_SHOWNET: cv_shownet.integer = op.a; break;
	case OP_DEMO: c->demoplaying = op.a; c->demorecording = op.b; cv_autorec.integer = op.c; c->demowaiting = op.d; break;
	case OP_DOWNLOAD:
		if (op.a) {
			Q_strncpyz(c->downloadTempName, "q3ut4/maps/x.pk3.tmp", sizeof(c->downloadTempName));
			Q_strncpyz(c->downloadName, "q3ut4/maps/x.pk3", sizeof(c->downloadName));
		} else {
			c->downloadTempName[0] = 0;
		}
		c->downloadBlock = 0;
		c->downloadCount = 0;
		c->download = 0;
		break;
	case OP_FOPEN: fopen_fail = op.a; break;
	case OP_PACKETS: {
		int i;
		unsigned long long save = rs;
		rs = (unsigned long long)(unsigned)op.a * 2654435761ULL + 1;
		c->netchan.outgoingSequence = op.a & 0xffff;
		CLS->realtime = op.c;
		for (i = 0; i < PACKET_BACKUP; i++) {
			a->outPackets[i].p_serverTime = stime - rn(3000);
			a->outPackets[i].p_realtime = op.c - rn(op.b + 1);
		}
		rs = save;
		break;
	}
	case OP_RELIABLE:
		c->reliableSequence += op.a;
		c->challenge = op.b;
		break;
	case OP_STRINGS:
		Q_strncpyz(op.b ? c->serverCommands[op.a] : c->reliableCommands[op.a], op.str, MAX_STRING_CHARS);
		break;
	case OP_PUREDAMAGE:
		set_cs(MAX_CONFIGSTRINGS - PURE_COMPRESS_NUMCS + op.a, op.str);
		break;
	case OP_FLOOD: {
		int j;
		for (j = 0; j < nflood; j++) {
			msg_t fm;
			MSG_Init(&fm, flood[j], sizeof(flood[j]));
			fm.cursize = flood_len[j];
			c->serverMessageSequence = flood_seq[j];
			if (side) CL_ParseServerMessage(&fm);
			else ref_CL_ParseServerMessage(&fm);
		}
		break;
	}
	}
}

static const char *opname[] = { "message", "transmit", "process", "fragment", "systeminfo", "shownet", "demo",
	"download", "fopen", "packets", "reliable", "strings", "puredamage", "seqjump", "flood" };


/* memcmp(a, b, n) != 0, a word at a time: memcmp becomes bcmp here, and
   the test links compiler_rt's, a byte at a time (it was most of the time) */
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

/* the first byte of [off, off + n) that differs, or -1 */
static int diff_range(const void *x, const void *y, size_t off, size_t n) {
	const unsigned char *a = x, *b = y;
	size_t i;
	if (!differs(a + off, b + off, n)) return -1;
	for (i = off; i < off + n; i++) if (a[i] != b[i]) return (int)i;
	return -1;
}

static int first_diff(const void *x, const void *y, size_t n) {
	const unsigned char *a = x, *b = y;
	size_t i;
	if (!differs(a, b, n)) return -1;
	for (i = 0; i < n; i++) if (a[i] != b[i]) return (int)i;
	return -1;
}

int parse_run(unsigned seed, int nops, int verb, char *why, int whylen) {
	int i, s;
	rs = 0x853c49e6748fea9bULL ^ ((unsigned long long)seed << 17) ^ seed;
	rnd();
	verbose = verb;
	memset(&cl, 0, sizeof(cl));
	memset(&ref_cl, 0, sizeof(cl));
	memset(&clc, 0, sizeof(clc));
	memset(&ref_clc, 0, sizeof(clc));
	memset(&cls, 0, sizeof(cls));
	memset(&ref_cls, 0, sizeof(cls));
	memset(&cv_shownet, 0, sizeof(cvar_t));
	memset(&cv_paused, 0, sizeof(cvar_t));
	memset(&cv_developer, 0, sizeof(cvar_t));
	memset(&cv_autorec, 0, sizeof(cvar_t));
	ref_cl_connectedToPureServer = cl_connectedToPureServer = 0;
	ref_cl_connectedToCheatServer = cl_connectedToCheatServer = 0;
	cvars_reset();
	server_reset();
	fopen_fail = 0;
	ref_clc.reliableSequence = clc.reliableSequence = rn(1000);
	ref_clc.reliableAcknowledge = clc.reliableAcknowledge = ref_clc.reliableSequence;

	for (i = 0; i < nops; i++) {
		int snapnum = ref_cl.snap.messageNum;
		int pe = cl.parseEntitiesNum, k;
		gen_op();
		if (verbose >= 2) fprintf(stderr, " op %d %s len %d\n", i, opname[op.kind], op.len);
		for (s = 0; s < 2; s++) {
			side = s;
			trace[s] = 0xcbf29ce484222325ULL;
			errs[s] = 0;
			errmsg[s][0] = 0;
			cv_paused.modified = 1;
			if (!setjmp(env)) run_op();
			trace[s] ^= (unsigned long long)cv_paused.modified << 40;
		}
		parse_stats[0]++;
		if (errs[0]) parse_stats[1]++;
		if (ref_cl.snap.messageNum != snapnum) parse_stats[2]++;

#define FAIL(...) do { snprintf(why, whylen, __VA_ARGS__); return i + 1; } while (0)
		if (errs[0] != errs[1] || strcmp(errmsg[0], errmsg[1]))
			FAIL("%s: error C %d \"%s\", Zig %d \"%s\"", opname[op.kind], errs[0], errmsg[0], errs[1], errmsg[1]);
		if (trace[0] != trace[1]) FAIL("%s: the calls and prints differ (PARSE_VERBOSE=2 to see them)", opname[op.kind]);
		/* all of cl and clc every 8th operation and at the end; in between,
		   all but the entity and command rings, and of those what this
		   operation could have written (comparing a megabyte a side each
		   time was most of the test's time) */
		if (i % 8 == 7 || i == nops - 1) {
			if ((s = first_diff(&ref_cl, &cl, sizeof(cl))) >= 0) FAIL("%s: cl differs at byte %d", opname[op.kind], s);
			if ((s = first_diff(&ref_clc, &clc, sizeof(clc))) >= 0) FAIL("%s: clc differs at byte %d", opname[op.kind], s);
		} else {
			if ((s = diff_range(&ref_cl, &cl, 0, offsetof(clientActive_t, entityBaselines))) >= 0 ||
				(s = diff_range(&ref_cl, &cl, offsetof(clientActive_t, spreeCount), sizeof(cl) - offsetof(clientActive_t, spreeCount))) >= 0)
				FAIL("%s: cl differs at byte %d", opname[op.kind], s);
			for (k = pe; k != cl.parseEntitiesNum && k - pe <= MAX_PARSE_ENTITIES; k++) {
				size_t at = offsetof(clientActive_t, parseEntities) + (size_t)(k & (MAX_PARSE_ENTITIES - 1)) * sizeof(entityState_t);
				if ((s = diff_range(&ref_cl, &cl, at, sizeof(entityState_t))) >= 0) FAIL("%s: cl differs at byte %d", opname[op.kind], s);
			}
			if ((s = diff_range(&ref_clc, &clc, 0, offsetof(clientConnection_t, reliableCommands))) >= 0 ||
				(s = diff_range(&ref_clc, &clc, offsetof(clientConnection_t, serverMessageSequence),
					offsetof(clientConnection_t, serverCommands) - offsetof(clientConnection_t, serverMessageSequence))) >= 0 ||
				(s = diff_range(&ref_clc, &clc, offsetof(clientConnection_t, download), sizeof(clc) - offsetof(clientConnection_t, download))) >= 0 ||
				(s = diff_range(&ref_clc, &clc, offsetof(clientConnection_t, reliableCommands) + (size_t)(clc.reliableSequence & (MAX_RELIABLE_COMMANDS - 1)) * MAX_STRING_CHARS, MAX_STRING_CHARS)) >= 0 ||
				(s = diff_range(&ref_clc, &clc, offsetof(clientConnection_t, serverCommands) + (size_t)(clc.serverCommandSequence & (MAX_RELIABLE_COMMANDS - 1)) * MAX_STRING_CHARS, MAX_STRING_CHARS)) >= 0)
				FAIL("%s: clc differs at byte %d", opname[op.kind], s);
		}
		if ((s = first_diff(&ref_cls, &cls, sizeof(cls))) >= 0) FAIL("%s: cls differs at byte %d", opname[op.kind], s);
		if (ref_cl_connectedToPureServer != cl_connectedToPureServer || ref_cl_connectedToCheatServer != cl_connectedToCheatServer)
			FAIL("%s: cl_connectedTo* differ", opname[op.kind]);
		if (ncvars[0] != ncvars[1] || differs((const unsigned char *)cvars[0], (const unsigned char *)cvars[1], sizeof(cvars[0]))) FAIL("%s: the cvars differ", opname[op.kind]);
		if (rets[0] != rets[1]) FAIL("%s: returned %d and %d", opname[op.kind], rets[0], rets[1]);
		if (msgs[0].cursize != msgs[1].cursize || msgs[0].readcount != msgs[1].readcount || msgs[0].bit != msgs[1].bit ||
			msgs[0].oob != msgs[1].oob || msgs[0].overflowed != msgs[1].overflowed)
			FAIL("%s: msg_t differs", opname[op.kind]);
		if ((s = first_diff(buf[0], buf[1], op.len + 64 < (int)sizeof(buf[0]) ? op.len + 64 : sizeof(buf[0]))) >= 0) FAIL("%s: message data differs at %d", opname[op.kind], s);
#undef FAIL
	}
	return 0;
}

/* the layout of the client state, for the Zig's translation of client.h */
size_t parse_layout(int i) {
	switch (i) {
	case 0: return sizeof(clientActive_t);
	case 1: return sizeof(clientConnection_t);
	case 2: return sizeof(clientStatic_t);
	case 3: return offsetof(clientActive_t, parseEntities);
	case 4: return offsetof(clientConnection_t, netchan);
	case 5: return offsetof(clientConnection_t, downloadTempName);
	case 6: return offsetof(clientConnection_t, g_gametype);
	case 7: return offsetof(clientStatic_t, realtime);
	case 8: return sizeof(clSnapshot_t);
	case 9: return sizeof(msg_t);
	case 10: return offsetof(clientActive_t, outPackets);
	case 11: return offsetof(clientConnection_t, demoplaying);
	}
	return 0;
}
