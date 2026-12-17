/* Stubs and the scenario driver for src/client/keys_test.zig: the client
 * state for both sides (cl, clc, cls for the Zig, ref_* for the C), the
 * cvars a side (behind pointers each side has its own of), the engine calls
 * cl_keys.c and cl_console.c make (each traced into the calling side's
 * digest; prints go on into the side's own CL_ConsolePrint, as the
 * engine's do), a file system a side (q3history, condump's files, the
 * bindings), an allocator that knows whose every CopyString and clipboard
 * is, and the random operations both sides run: key and char events from
 * every catcher and state, the edit fields, prints, the commands with good
 * and bad arguments, the key API, q3history written and corrupted, and the
 * console drawn and scrolled. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <stddef.h>
#include <math.h>
#include <ctype.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include "../code/client/client.h"

clientActive_t cl, ref_cl;
clientConnection_t clc, ref_clc;
clientStatic_t cls, ref_cls;
vm_t *uivm, *cgvm;
refexport_t re;
int cvar_modifiedFlags, ref_cvar_modifiedFlags;

/* the C's (test/keys_ref.c); the Zig's are the headers' names */
extern qkey_t ref_keys[MAX_KEYS];
extern int ref_anykeydown;
extern field_t ref_historyEditLines[COMMAND_HISTORY], ref_g_consoleField, ref_chatField;
extern int nextHistoryLine, historyLine, ref_nextHistoryLine, ref_historyLine;
extern qboolean ref_chat_team, ref_key_overstrikeMode;
extern int ref_chat_playerNum;
extern int g_console_field_width, ref_g_console_field_width;
extern int con_width, con_marginX, con_marginY, con_paddingX, con_paddingY;
extern int ref_con_width, ref_con_marginX, ref_con_marginY, ref_con_paddingX, ref_con_paddingY;
extern float opacityMult, targetOpacityMult, ref_opacityMult, ref_targetOpacityMult;
extern cvar_t *con_bgAlpha, *con_notifytime, *ref_con_bgAlpha, *ref_con_notifytime;
char *ref_keys_save_buffer(void);
int *ref_keys_save_size(void);
int ref_con_size(void);
extern unsigned char ref_con[];
/* the Zig's (src/client/keys_test.zig) */
char *zig_keys_save_buffer(void);
int *zig_keys_save_size(void);
int zig_con_size(void);
unsigned char *zig_con(void);

int Key_StringToKeynum(char *str);
void ref_CL_KeyEvent(int key, qboolean down, unsigned time);
void ref_CL_CharEvent(int key);
void ref_CL_InitKeyCommands(void);
void ref_CL_ConsolePrint(char *txt);
void ref_CL_LoadConsoleHistory(void);
void ref_CL_SaveConsoleHistory(void);
void ref_Con_Init(void);
void ref_Con_ToggleConsole_f(void);
void ref_Con_Clear_f(void);
void ref_Con_CheckResize(void);
void ref_Con_ClearNotify(void);
void ref_Con_DrawNotify(void);
void ref_Con_DrawConsole(void);
void ref_Con_RunConsole(void);
void ref_Con_PageUp(void);
void ref_Con_PageDown(void);
void ref_Con_Top(void);
void ref_Con_Bottom(void);
void ref_Con_Close(void);
void ref_Field_Draw(field_t *edit, int x, int y, int width, qboolean showCursor);
void ref_Field_BigDraw(field_t *edit, int x, int y, int width, qboolean showCursor);
void ref_Field_KeyDownEvent(field_t *edit, int key);
void ref_Field_CharEvent(field_t *edit, int ch);
qboolean ref_Key_GetOverstrikeMode(void);
void ref_Key_SetOverstrikeMode(qboolean state);
qboolean ref_Key_IsDown(int keynum);
int ref_Key_StringToKeynum(char *str);
char *ref_Key_KeynumToString(int keynum);
void ref_Key_SetBinding(int keynum, const char *binding);
char *ref_Key_GetBinding(int keynum);
int ref_Key_GetKey(const char *binding);
void ref_Key_ClearStates(void);
void ref_Key_WriteBindings(fileHandle_t f);
void ref_Key_KeynameCompletion(void (*callback)(const char *s));

#define CALL(f, ...) (side ? f(__VA_ARGS__) : ref_##f(__VA_ARGS__))
#define G(x) (side ? &x : &ref_##x)

/* the cvars the files read, a set a side */
cvar_t *cl_altTab, *ref_cl_altTab;
cvar_t *cl_noprint, *ref_cl_noprint;
cvar_t *cl_conXOffset, *ref_cl_conXOffset;
cvar_t *com_cl_running, *ref_com_cl_running;
static cvar_t *bgalpha_p[2], *notifytime_p[2], *other_p[2][5];
static const struct { const char *name, *def; cvar_t **p[2]; } cvdef[] = {
	{ "cl_altTab", "1", { &ref_cl_altTab, &cl_altTab } },
	{ "cl_noprint", "0", { &ref_cl_noprint, &cl_noprint } },
	{ "cl_conXOffset", "0", { &ref_cl_conXOffset, &cl_conXOffset } },
	{ "com_cl_running", "1", { &ref_com_cl_running, &com_cl_running } },
	{ "con_bgAlpha", "96", { &bgalpha_p[0], &bgalpha_p[1] } },
	{ "con_notifytime", "3", { &notifytime_p[0], &notifytime_p[1] } },
	{ "r_fullscreen", "0", { &other_p[0][0], &other_p[1][0] } },
	{ "r_minimize", "0", { &other_p[0][1], &other_p[1][1] } },
	{ "com_cameraMode", "0", { &other_p[0][2], &other_p[1][2] } },
	{ "nextdemo", "", { &other_p[0][3], &other_p[1][3] } },
	{ "ui_modversion", "4.3", { &other_p[0][4], &other_p[1][4] } },
};
#define NCV ((int)(sizeof(cvdef) / sizeof(cvdef[0])))

static int side; /* 0: the C, 1: the Zig */
int keys_stats[16];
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
/* what the C's calls and prints must have included somewhere: the paths */
static const char *marks[] = {
	"probable corrupt history", "P Couldn't read q3history", "P Couldn't write q3history", "P Dumped console text",
	"P ERROR: couldn't open", "P Usage: condump", "is unbound, use controls", "isn't a valid key", "is not bound",
	"\" = \"", "P bind <key>", "P unbind <key>", "Cbuf clear\n", "Cbuf cmd say ", "Reliable tell ", "Reliable say_team \"",
	"Reliable say \"", "Field_AutoComplete", "VM_Call ui key 3 1", "VM_Call ui key 3 -", "VM_Call ui menu", "VM_Call cgame key", "VM_Call cgame event",
	"VM_Call cgame crosshair", "VM_Call cgame attacker", "CL_DownloadMenu",
	"CL_Disconnect_f", "CL_StartDemoLoop", "SCR_UpdateScreen", "Cvar_SetValue r_fullscreen", "Cvar_SetValue r_minimize",
	"Cvar_Set nextdemo", "SCR_DrawBigString", "SCR_FillRect", "SetColor NULL", "SCR_DrawSmallChar", "Clipboard NULL",
	"Clipboard \"", "Z_Free", "FS_Printf", "keyname TAB", "SCR_DrawSmallStringExt", "Cbuf -", "Com_RealTime", "SCR_AdjustFrom640",
	"P ]", "S_StopAllSounds", "FS_Read short", "FS_Write short",
};
#define NMARKS ((int)(sizeof(marks) / sizeof(marks[0])))
static int mark_hits[NMARKS];
static void tf(const char *fmt, ...) {
	static char b[20000];
	va_list ap;
	int i;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	ts(b);
	if (!side) for (i = 0; i < NMARKS; i++) if (strstr(b, marks[i])) mark_hits[i]++;
	if (verbose >= 2) fprintf(stderr, "  [%s] %.300s%s", side ? "zig" : "C", b, strlen(b) > 300 ? "...\n" : "");
}
static void tfloats(const float *f, int n) {
	unsigned u;
	int i;
	for (i = 0; i < n; i++) {
		memcpy(&u, &f[i], 4);
		tf(" %08x", u);
	}
}

/* a write that went short or nowhere, a read that went short, a history
   that wouldn't load: a file a side saved whole must load */
static int io_bad[2], unread[2];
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
/* as the engine's: into the console (the side's) */
void QDECL Com_Printf(const char *fmt, ...) {
	static char b[20000];
	char c[20000];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	tf("P %s", b);
	if (strstr(b, "Couldn't read q3history") || strstr(b, "probable corrupt")) unread[side] = 1;
	strcpy(c, b);
	CALL(CL_ConsolePrint, c);
}
void QDECL Com_DPrintf(const char *fmt, ...) {
	char b[9000];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	tf("D %s", b);
	if (strstr(b, "probable corrupt")) unread[side] = 1;
}

/* what the engine returns: the same on both sides while their calls are */
static int rv(void) { return (int)(trace[side] >> 23); }

/* ---- memory: whose every block is --------------------------------------- */

#define NALLOC 8192
static struct { char *p; int side; } allocs[NALLOC];
static int live[2];
static char allocbad[2][160];
static char *track(size_t n) {
	int i;
	char *p = malloc(n);
	for (i = 0; i < NALLOC; i++)
		if (!allocs[i].p) {
			allocs[i].p = p;
			allocs[i].side = side;
			live[side]++;
			return p;
		}
	fprintf(stderr, "keys_test: out of tracked blocks\n");
	abort();
}
char *CopyString(const char *in) {
	char *p = track(strlen(in) + 1);
	tf("CopyString %s\n", in);
	strcpy(p, in);
	return p;
}
void Z_Free(void *p) {
	int i;
	tf("Z_Free\n");
	for (i = 0; i < NALLOC; i++)
		if (allocs[i].p == p) {
			if (allocs[i].side != side) snprintf(allocbad[side], sizeof(allocbad[side]), "freed the other side's block");
			free(p);
			allocs[i].p = NULL;
			live[allocs[i].side]--;
			return;
		}
	snprintf(allocbad[side], sizeof(allocbad[side]), "freed a block it hadn't (%p)", p);
}
static void allocs_reset(void) {
	int i;
	for (i = 0; i < NALLOC; i++) if (allocs[i].p) { free(allocs[i].p); allocs[i].p = NULL; }
	live[0] = live[1] = 0;
}

/* the clipboard: the same for both, each its own copy */
static char clip[3000];
static int clip_null;
char *Sys_GetClipboardData(void) {
	char *p;
	if (clip_null) { tf("Clipboard NULL\n"); return NULL; }
	tf("Clipboard \"%s\"\n", clip);
	p = track(strlen(clip) + 1);
	strcpy(p, clip);
	return p;
}

/* ---- cvars ------------------------------------------------------------ */

static cvar_t cvs[2][16];
static char cvstr[2][16][64];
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
static int cv_need(const char *name) {
	int i = cv_index(name);
	if (i < 0) Com_Error(ERR_FATAL, "no cvar %s here", name);
	return i;
}
void Cvar_Set(const char *name, const char *value) {
	tf("Cvar_Set %s %s\n", name, value);
	cv_put(side, cv_need(name), value);
}
void Cvar_SetValue(const char *name, float value) {
	char b[64];
	unsigned u;
	memcpy(&u, &value, 4);
	tf("Cvar_SetValue %s %08x\n", name, u);
	snprintf(b, sizeof(b), "%g", value);
	cv_put(side, cv_need(name), b);
}
cvar_t *Cvar_Get(const char *name, const char *value, int flags) {
	tf("Cvar_Get %s %s %d\n", name, value, flags);
	return &cvs[side][cv_need(name)];
}
float Cvar_VariableValue(const char *name) {
	tf("Cvar_VariableValue %s\n", name);
	return cvs[side][cv_need(name)].value;
}
int Cvar_VariableIntegerValue(const char *name) {
	tf("Cvar_VariableIntegerValue %s\n", name);
	return cvs[side][cv_need(name)].integer;
}
char *Cvar_VariableString(const char *name) {
	tf("Cvar_VariableString %s\n", name);
	return cvstr[side][cv_need(name)];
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

/* ---- commands --------------------------------------------------------- */

static int targc;
static char targv[8][1400];
int Cmd_Argc(void) { return targc; }
char *Cmd_Argv(int arg) {
	if ((unsigned)arg >= (unsigned)targc) return "";
	return targv[arg];
}
static struct { char name[32]; xcommand_t f; } cmds[2][32];
static int ncmds[2];
void Cmd_AddCommand(const char *name, xcommand_t f) {
	int i;
	tf("Cmd_AddCommand %s\n", name);
	for (i = 0; i < ncmds[side]; i++) if (!strcmp(cmds[side][i].name, name)) break;
	if (i == ncmds[side]) {
		if (i == 32) return;
		ncmds[side]++;
		Q_strncpyz(cmds[side][i].name, name, sizeof(cmds[side][i].name));
	}
	cmds[side][i].f = f;
}
void Cbuf_AddText(const char *text) { tf("Cbuf %s|\n", text); }
void CL_AddReliableCommand(const char *cmd) { tf("Reliable %s|\n", cmd); }

/* ---- files, a set a side ------------------------------------------------ */

#define NFILES 6
#define FSCAP 70000
static struct { char name[64]; int used, len; unsigned char data[FSCAP]; } files[2][NFILES];
static struct { int file, pos, open; } handles[2][8];
static int fs_find(const char *name) {
	int i;
	for (i = 0; i < NFILES; i++) if (files[side][i].used && !strcmp(files[side][i].name, name)) return i;
	return -1;
}
static int fs_handle(int file) {
	int h;
	for (h = 1; h < 8; h++)
		if (!handles[side][h].open) {
			handles[side][h].open = 1;
			handles[side][h].file = file;
			handles[side][h].pos = 0;
			return h;
		}
	return 0;
}
static int fs_open(fileHandle_t f) { return 0 < f && f < 8 && handles[side][f].open; }
int FS_FOpenFileRead(const char *name, fileHandle_t *f, qboolean unique) {
	int i = fs_find(name);
	tf("FS_FOpenFileRead %s %d\n", name, unique);
	*f = 0;
	if (i < 0) return -1;
	*f = fs_handle(i);
	if (!*f) return -1;
	return files[side][i].len;
}
fileHandle_t FS_FOpenFileWrite(const char *name) {
	int i = fs_find(name), h;
	tf("FS_FOpenFileWrite %s\n", name);
	if ((rv() & 15) == 0) { io_bad[side] = 1; return 0; }
	if (i < 0) {
		for (i = 0; i < NFILES; i++) if (!files[side][i].used) break;
		if (i == NFILES) return 0;
		files[side][i].used = 1;
		Q_strncpyz(files[side][i].name, name, sizeof(files[side][i].name));
	}
	files[side][i].len = 0;
	h = fs_handle(i);
	return h;
}
int FS_Read(void *buffer, int len, fileHandle_t f) {
	int n;
	tf("FS_Read %d %d\n", len, f);
	if (!fs_open(f)) return 0;
	n = files[side][handles[side][f].file].len - handles[side][f].pos;
	if (len < n) n = len;
	if (n < 0) n = 0;
	if (0 < n && (rv() & 31) == 0) { n--; tf("FS_Read short\n"); io_bad[side] = 1; }
	memcpy(buffer, files[side][handles[side][f].file].data + handles[side][f].pos, n);
	handles[side][f].pos += n;
	return n;
}
static int fs_append(fileHandle_t f, const void *p, int n) {
	int i;
	if (!fs_open(f)) return 0;
	i = handles[side][f].file;
	if (FSCAP - files[side][i].len < n) n = FSCAP - files[side][i].len;
	memcpy(files[side][i].data + files[side][i].len, p, n);
	files[side][i].len += n;
	return n;
}
int FS_Write(const void *buffer, int len, fileHandle_t f) {
	tf("FS_Write %d %d\n", len, f);
	th(buffer, len < 0 ? 0 : len);
	if (0 < len && (rv() & 31) == 0) { tf("FS_Write short\n"); len--; io_bad[side] = 1; }
	return fs_append(f, buffer, len);
}
void QDECL FS_Printf(fileHandle_t f, const char *fmt, ...) {
	static char b[20000];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	tf("FS_Printf %d %s", f, b);
	fs_append(f, b, (int)strlen(b));
}
void FS_FCloseFile(fileHandle_t f) {
	tf("FS_FCloseFile %d\n", f);
	if (fs_open(f)) handles[side][f].open = 0;
}
/* a file put the same on both sides (len < 0: none) */
static void fs_put(const char *name, const void *data, int len) {
	int s, i, save = side;
	for (s = 0; s < 2; s++) {
		side = s;
		i = fs_find(name);
		if (len < 0) { if (i >= 0) files[s][i].used = 0; continue; }
		if (i < 0) {
			for (i = 0; i < NFILES; i++) if (!files[s][i].used) break;
			if (i == NFILES) i = NFILES - 1;
			files[s][i].used = 1;
			Q_strncpyz(files[s][i].name, name, sizeof(files[s][i].name));
		}
		memcpy(files[s][i].data, data, len);
		files[s][i].len = len;
	}
	side = save;
}

/* ---- the rest of the engine ------------------------------------------ */

void Field_Clear(field_t *edit) {
	memset(edit->buffer, 0, MAX_EDIT_LINE);
	edit->cursor = 0;
	edit->scroll = 0;
}
void Field_AutoComplete(field_t *edit) {
	tf("Field_AutoComplete %d %d %d %s\n", edit->cursor, edit->scroll, edit->widthInChars, edit->buffer);
	if (edit->buffer[0] && strlen(edit->buffer) < MAX_EDIT_LINE - 2) strcat(edit->buffer, "_ ");
	edit->cursor = strlen(edit->buffer);
}
static vm_t *const fakeui = (vm_t *)&uivm, *const fakecg = (vm_t *)&cgvm;
intptr_t QDECL VM_Call(vm_t *vm, int callnum, ...) {
	va_list ap;
	int a = 0, b = 0, n = 0, r;
	if (vm == fakeui) n = callnum == UI_KEY_EVENT ? 2 : callnum == UI_SET_ACTIVE_MENU ? 1 : 0;
	else if (vm == fakecg) n = callnum == CG_KEY_EVENT ? 2 : callnum == CG_EVENT_HANDLING ? 1 : 0;
	va_start(ap, callnum);
	if (n >= 1) a = va_arg(ap, int);
	if (n >= 2) b = va_arg(ap, int);
	va_end(ap);
	tf("VM_Call %s %s %d %d %d\n", vm == fakeui ? "ui" : vm == fakecg ? "cgame" : vm ? "?" : "NULL",
		vm == fakeui ? (callnum == UI_KEY_EVENT ? "key" : callnum == UI_SET_ACTIVE_MENU ? "menu" : "?")
		: callnum == CG_KEY_EVENT ? "key" : callnum == CG_EVENT_HANDLING ? "event" : callnum == CG_CROSSHAIR_PLAYER ? "crosshair" : callnum == CG_LAST_ATTACKER ? "attacker" : "?",
		callnum, a, b);
	r = rv();
	switch (r & 3) {
	case 0: return (r >> 2) % 80 - 8;
	case 1: return ((intptr_t)(r >> 2) << 32) | (r & 60);
	default: return (r >> 2) & 31;
	}
}
void CL_Disconnect_f(void) { tf("CL_Disconnect_f\n"); }
void S_StopAllSounds(void) { tf("S_StopAllSounds\n"); }
void SCR_UpdateScreen(void) { tf("SCR_UpdateScreen\n"); }
void CL_StartDemoLoop(void) { tf("CL_StartDemoLoop\n"); }
void CL_DownloadMenu(int key) { tf("CL_DownloadMenu %d\n", key); }
static qtime_t now;
int Com_RealTime(qtime_t *qtime) {
	tf("Com_RealTime\n");
	*qtime = now;
	return 1234567;
}
static float adj_scale, adj_bias;
void SCR_AdjustFrom640(float *x, float *y, float *w, float *h) {
	tf("SCR_AdjustFrom640 %d %d %d %d\n", !!x, !!y, !!w, !!h);
	if (x) *x = *x * adj_scale + adj_bias;
	if (y) *y = *y * adj_scale;
	if (w) *w = *w * adj_scale;
	if (h) *h = *h * adj_scale;
}
void SCR_FillRect(float x, float y, float width, float height, const float *color) {
	float f[4] = { x, y, width, height };
	tf("SCR_FillRect");
	tfloats(f, 4);
	tfloats(color, 4);
	tf("\n");
}
void SCR_DrawBigString(int x, int y, const char *s, float alpha) {
	tf("SCR_DrawBigString %d %d %s", x, y, s);
	tfloats(&alpha, 1);
	tf("\n");
}
void SCR_DrawSmallStringExt(int x, int y, const char *string, float *setColor, qboolean forceColor) {
	tf("SCR_DrawSmallStringExt %d %d %s %d", x, y, string, forceColor);
	tfloats(setColor, 4);
	tf("\n");
}
void SCR_DrawSmallChar(int x, int y, int ch) { tf("SCR_DrawSmallChar %d %d %d\n", x, y, ch); }
void SCR_DrawStringExt(int x, int y, float size, const char *string, float *setColor, qboolean forceColor) {
	tf("SCR_DrawStringExt %d %d %s\n", x, y, string);
}
static void set_color(const float *rgba) {
	if (!rgba) { tf("SetColor NULL\n"); return; }
	tf("SetColor");
	tfloats(rgba, 4);
	tf("\n");
}
static void keyname_cb(const char *s) { tf("keyname %s\n", s); }
static int pick(int n);
/* every name, kept a side */
static char names[2][300][32];
static int nnames[2];
static void name_cb(const char *s) {
	if (nnames[side] < 300) Q_strncpyz(names[side][nnames[side]++], s, 32);
}
/* every key's name and every name's key, the same both sides */
static int sweep(char *why, int whylen) {
	int k, s;
	char a[64], b[64], v[40];
	for (k = -2; k < MAX_KEYS + 2; k++) {
		side = 0; Q_strncpyz(a, ref_Key_KeynumToString(k), sizeof(a));
		side = 1; Q_strncpyz(b, Key_KeynumToString(k), sizeof(b));
		if (strcmp(a, b)) { snprintf(why, whylen, "key %d's name: C \"%s\", Zig \"%s\"", k, a, b); return 1; }
	}
	for (s = 0; s < 2; s++) { side = s; nnames[s] = 0; CALL(Key_KeynameCompletion, name_cb); }
	if (nnames[0] != nnames[1]) { snprintf(why, whylen, "%d and %d key names", nnames[0], nnames[1]); return 1; }
	for (k = 0; k < nnames[0]; k++) {
		int i, x, y;
		if (strcmp(names[0][k], names[1][k])) { snprintf(why, whylen, "key name %d: \"%s\" and \"%s\"", k, names[0][k], names[1][k]); return 1; }
		/* the name, its lowercase and every case at random */
		for (i = 0; i < 3; i++) {
			int j;
			Q_strncpyz(v, names[0][k], sizeof(v));
			for (j = 0; v[j]; j++) if (i == 1 || (i == 2 && pick(2))) v[j] = tolower((unsigned char)v[j]);
			side = 0; x = ref_Key_StringToKeynum(v);
			side = 1; y = Key_StringToKeynum(v);
			if (x != y) { snprintf(why, whylen, "\"%s\" is key %d in the C, %d in the Zig", v, x, y); return 1; }
		}
	}
	return 0;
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
/* a character of text: mostly letters, now and then anything */
static char gch(void) {
	switch (pick(16)) {
	case 0: return (char)(128 + pick(128));
	case 1: return ' ';
	case 2: return ';';
	case 3: return (char)(1 + pick(31));
	case 4: return '^';
	case 5: return '"';
	default: return (char)('a' + pick(26));
	}
}
static void gtext(char *b, int max) {
	int n = pick(4) ? pick(30) : pick(max), i;
	for (i = 0; i < n && i < max - 1; i++) b[i] = gch();
	b[i] = 0;
}
static const int special_keys[] = {
	K_TAB, K_ENTER, K_ESCAPE, K_SPACE, K_BACKSPACE, K_UPARROW, K_DOWNARROW, K_LEFTARROW, K_RIGHTARROW,
	K_ALT, K_CTRL, K_SHIFT, K_INS, K_DEL, K_PGDN, K_PGUP, K_HOME, K_END, K_KP_INS, K_KP_ENTER,
	K_KP_UPARROW, K_KP_DOWNARROW, K_KP_NUMLOCK, K_MWHEELUP, K_MWHEELDOWN, K_MOUSE1, K_F1, '`', '~',
	'l', 'p', 'n', 'P', 'N', '0', '5', '9', 'a', 0, 127, 128,
};
#define NSPECIAL ((int)(sizeof(special_keys) / sizeof(special_keys[0])))
static int gkey(void) {
	switch (pick(20)) {
	case 0: case 1: case 2: case 3: case 4: case 5: return 32 + pick(95);
	case 6: return 128 + pick(128);
	case 7: case 8: return 200 + pick(MAX_KEYS - 200);
	case 9: return pick(2) ? -1 - pick(3) : MAX_KEYS + pick(3);
	case 10: return gint();
	default: return special_keys[pick(NSPECIAL)];
	}
}
static int gchar(void) {
	switch (pick(14)) {
	case 0: return 1 + pick(31);
	case 1: { static const int c[] = { 1, 3, 5, 8, 22 }; return c[pick(5)]; }
	case 2: return 127;
	case 3: return 128 + pick(128);
	case 4: return pick(2) ? -pick(200) : 256 + pick(70000);
	case 5: return pick(2) ? '`' : '~';
	default: return 32 + pick(95);
	}
}
static const char *const keyname_list[] = {
	"TAB", "enter", "ESCAPE", "SPACE", "MOUSE1", "MWHEELUP", "F1", "kp_enter", "SEMICOLON", "ctrl", "SHIFT", "Alt",
	"UPARROW", "PGUP", "HOME", "END", "INS", "DEL", "AUX16", "JOY1", "nonsense", "", "0x1f", "0xff", "0xzz", "0x123",
	"0xA0", "0x9f", "0xf9", "0x0a", "0xa0", "0x90", "a", "Z", ";", "\"", "\xe9", "\x80", "\xff", "0", "x", "MOUSE5", "PAUSE", "WORLD_95",
};
#define NKEYNAMES ((int)(sizeof(keyname_list) / sizeof(keyname_list[0])))
static void gbinding(char *b, int cap) {
	int n, i;
	switch (pick(15)) {
	case 0: strcpy(b, "+attack"); break;
	case 1: strcpy(b, "+forward;+speed"); break;
	case 2: strcpy(b, "weapnext"); break;
	case 3: strcpy(b, "+a; say hi ;+b"); break;
	case 4: strcpy(b, ""); break;
	case 5: strcpy(b, " ; ;+c;"); break;
	case 6: strcpy(b, "+"); break;
	case 7: strcpy(b, "+x\xe9\xff;y"); break;
	case 10: /* one command past the 1024 a command has */
		n = 1024 + pick(cap - 1030);
		b[0] = '+';
		for (i = 1; i < n; i++) b[i] = 'a' + pick(26);
		if (pick(2)) { b[n - 2] = ';'; b[n - 1] = 'z'; }
		b[n] = 0;
		break;
	case 8: case 9: /* past the 1024 of the commands */
		n = 900 + pick(cap - 950);
		b[0] = '+';
		for (i = 1; i < n; i++) b[i] = pick(200) ? 'a' + pick(26) : ';';
		b[n] = 0;
		break;
	default: gtext(b, cap < 200 ? cap : 200); if (pick(2)) b[0] = '+'; break;
	}
}

/* q3history: written as the engine would, then now and then broken */
static char hist[1400];
static int gen_history(void) {
	int len = 0, lines = pick(3) ? pick(8) : pick(45), i, j, n;
	char t[400];
	if (!pick(12)) return -1; /* none */
	hist[0] = 0;
	for (i = 0; i < lines && len < 1300; i++) {
		int cur, scr;
		n = pick(5) ? pick(30) : pick(300);
		for (j = 0; j < n; j++) t[j] = pick(10) ? 'a' + pick(26) : gch();
		t[n] = 0;
		n = strlen(t);
		cur = pick(6) ? pick(n + 1) : gint();
		scr = pick(6) ? pick(cur < 0 ? 1 : cur + 1) : gint();
		switch (pick(16)) {
		case 0: len += snprintf(hist + len, sizeof(hist) - len, "%d %d %d %s ", cur, scr, n + pick(5) - 2, t); break;
		case 1: len += snprintf(hist + len, sizeof(hist) - len, "%d %d %d %s ", cur, scr, gint(), t); break;
		case 2: len += snprintf(hist + len, sizeof(hist) - len, "\"%d\" %d %d %s ", cur, scr, n, t); break;
		case 3: len += snprintf(hist + len, sizeof(hist) - len, "%d %d", cur, scr); break;
		case 4: len += snprintf(hist + len, sizeof(hist) - len, "// c\n%d %d %d %s ", cur, scr, n, t); break;
		default: len += snprintf(hist + len, sizeof(hist) - len, "%d %d %d %s ", cur, scr, n, t); break;
		}
		if (len > (int)sizeof(hist) - 1) len = sizeof(hist) - 1;
	}
	if (!pick(6)) len += snprintf(hist + len, sizeof(hist) - len, "1 0 \"5");
	if (len > (int)sizeof(hist) - 1) len = sizeof(hist) - 1;
	switch (pick(8)) {
	case 0: if (len > 0) len = pick(len + 1); break;
	case 1: while (len < 1020 + pick(8) && len < (int)sizeof(hist)) hist[len++] = pick(3) ? 'q' : ' '; break;
	default: break;
	}
	return len;
}

enum { OP_INIT, OP_KEY, OP_CHAR, OP_PRINT, OP_CMD, OP_API, OP_HIST, OP_CON, OP_DRAW, OP_STATE, OP_FIELD, OP_BURST, NOPS };
static const char *opname[] = { "init", "key", "char", "print", "command", "key api", "history", "console", "draw", "state", "field", "burst" };
static int opkind, a1, a2, a3, a4;
static char sarg[3000];
static const char *cmdname;
static const char *const cmdnames[] = {
	"bind", "bind", "bind", "unbind", "unbindall", "bindlist", "toggleconsole", "messagemode", "messagemode", "messagemode", "messagemode2",
	"messagemode3", "messagemode4", "clear", "condump", "nothing",
};
#define NCMDNAMES ((int)(sizeof(cmdnames) / sizeof(cmdnames[0])))
static long rets[2];
static char retstr[2][3000];
static field_t scratch[2];

static void state_change(void) {
	int f = pick(23), v = gint(), k = pick(64), s, full = pick(2) ? 255 : 200 + pick(55);
	a1 = f;
	switch (f) {
	case 0:
		clip_null = !pick(4);
		gtext(clip, pick(3) ? 60 : sizeof(clip));
		if (!pick(3)) { /* a line's worth, or more */
			int n = 240 + pick(40), j;
			for (j = 0; j < n; j++) clip[j] = 'a' + pick(26);
			clip[n] = 0;
		}
		if (!pick(5)) clip[pick(sizeof(clip) / 2)] = 0;
		break;
	case 1: {
		static const float sc[] = { 1, 1.5f, 2, 0.5f, 0 };
		static const float bi[] = { 0, 80, 240, -3.5f, 1e30f };
		adj_scale = sc[pick(5)];
		adj_bias = pick(8) ? bi[pick(5)] : NAN;
		break;
	}
	case 2: now.tm_hour = pick(24); now.tm_min = pick(60); now.tm_sec = pick(60); break;
	}
	for (s = 0; s < 2; s++) {
		clientActive_t *a = s ? &cl : &ref_cl;
		clientConnection_t *n = s ? &clc : &ref_clc;
		clientStatic_t *t = s ? &cls : &ref_cls;
		switch (f) {
		case 3: t->state = (connstate_t)(k % (CA_CINEMATIC + 1)); break;
		case 4: case 5: t->keyCatchers = k & (KEYCATCH_CONSOLE | KEYCATCH_UI | KEYCATCH_MESSAGE | KEYCATCH_CGAME | KEYCATCH_RADIO); if (!(k & 3)) t->keyCatchers = 0; break;
		case 6: t->realtime += k & 1 ? v : k * 300; break;
		case 7: t->realFrametime = k & 1 ? v : k; break;
		case 8: {
			static const int w[][2] = { { 640, 480 }, { 1920, 1080 }, { 320, 240 }, { 0, 0 }, { 800, 600 }, { 2560, 1440 } };
			if (k & 1) { t->glconfig.vidWidth = w[k % 6][0]; t->glconfig.vidHeight = w[k % 6][1]; }
			else { t->glconfig.vidWidth = v; t->glconfig.vidHeight = v ^ k; }
			break;
		}
		case 9: n->demoplaying = (k & 7) == 0; break;
		case 10: n->dlquerying = (k & 7) == 0; break;
		case 11: a->snap.ps.pm_type = k & 1 ? PM_INTERMISSION : k % 8; break;
		case 12: if (!s) { uivm = k & 7 ? fakeui : NULL; cgvm = k & 6 ? fakecg : NULL; } break;
		/* (cl_main makes it the screen's width in characters, less 2) */
		case 13: *(s ? &g_console_field_width : &ref_g_console_field_width) = k & 1 ? 78 : k & 2 ? (320 + k * 120) / SMALLCHAR_WIDTH - 2 : k & 7; break;
		case 14: t->state = CA_DISCONNECTED; t->keyCatchers = k & 1 ? KEYCATCH_CONSOLE : 0; break;
		case 15: t->state = CA_ACTIVE; t->keyCatchers = (k & 3) == 0 ? KEYCATCH_MESSAGE : k & 4 ? KEYCATCH_CONSOLE : 0; break;
		case 16: { /* a console line typed to (near) the end, as by hand or paste */
			field_t *e = s ? &g_consoleField : &ref_g_consoleField;
			int j;
			Field_Clear(e);
			for (j = 0; j < full; j++) e->buffer[j] = (char)('a' + (j * 7 + k) % 26);
			if (k & 1) e->buffer[0] = '/';
			e->cursor = k & 2 ? full : (k * 5) % full;
			e->scroll = e->cursor - e->widthInChars + 1 < 0 ? 0 : e->cursor - e->widthInChars + 1;
			break;
		}
		default: break;
		}
	}
	if (17 <= f) {
		static const char *const vals[] = { "0", "1", "-1", "50", "100", "101", "96", "3", "0.001", "1e30", "nan", "-5", "2147483647", "abc", "" };
		int i = pick(NCV);
		const char *val = vals[pick((int)(sizeof(vals) / sizeof(vals[0])))];
		a2 = i;
		for (s = 0; s < 2; s++) cv_put(s, i, val);
	}
}

static void gen_op(void) {
	int r = pick(100), i;
	a1 = a2 = a3 = a4 = 0;
	cmdname = NULL;
	if (r < 1) opkind = OP_INIT;
	else if (r < 28) opkind = OP_KEY;
	else if (r < 42) opkind = OP_CHAR;
	else if (r < 50) opkind = OP_PRINT;
	else if (r < 60) opkind = OP_CMD;
	else if (r < 68) opkind = OP_API;
	else if (r < 72) opkind = OP_HIST;
	else if (r < 78) opkind = OP_CON;
	else if (r < 83) opkind = OP_DRAW;
	else if (r < 93) opkind = OP_STATE;
	else if (r < 97) opkind = OP_FIELD;
	else opkind = OP_BURST;
	switch (opkind) {
	case OP_KEY: a1 = gkey(); a2 = pick(5) < 3; a3 = pick(4) ? pick(100000) : gint(); break;
	case OP_CHAR: a1 = gchar(); break;
	case OP_PRINT:
		sarg[0] = 0;
		if (!pick(8)) strcpy(sarg, "[skipnotify]");
		a1 = pick(4) ? pick(1200) : 0; /* (time passes between prints) */
		if (!pick(8)) { /* two words, the second to the line's very end */
			int w = 1 + pick(150), l = strlen(sarg);
			sarg[l++] = '\n';
			for (i = 0; i < w; i++) sarg[l++] = 'a' + pick(26);
			sarg[l++] = ' ';
			for (i = 0; i < 159 - w + pick(3) - 1; i++) sarg[l++] = 'b';
			sarg[l++] = ' ';
			sarg[l++] = 'c';
			sarg[l] = 0;
			break;
		}
		{
			int n = pick(5) ? pick(80) : pick(900), l = strlen(sarg);
			for (i = 0; i < n; i++) {
				int c = pick(20);
				sarg[l++] = c == 0 ? '\n' : c == 1 ? '\r' : c == 2 ? '^' : c == 3 ? (char)('0' + pick(10)) : c == 4 ? (char)(128 + pick(128)) : c == 5 ? ' ' : (char)('a' + pick(26));
			}
			if (pick(2)) sarg[l++] = '\n';
			sarg[l] = 0;
		}
		break;
	case OP_CMD:
		cmdname = cmdnames[pick(NCMDNAMES)];
		strcpy(targv[0], cmdname);
		targc = 1 + pick(4);
		if (!pick(6)) targc = 4 + pick(4);
		strcpy(targv[1], keyname_list[pick(NKEYNAMES)]);
		if (!strcmp(cmdname, "condump")) strcpy(targv[1], pick(2) ? "condump.txt" : "c2.txt");
		for (i = 2; i < targc; i++) {
			if (pick(3)) gbinding(targv[i], 1300);
			else gtext(targv[i], 20);
		}
		break;
	case OP_API:
		a1 = pick(15);
		a2 = pick(3) ? gkey() : pick(MAX_KEYS);
		if (pick(3)) gbinding(sarg, 3000); else strcpy(sarg, keyname_list[pick(NKEYNAMES)]);
		break;
	case OP_HIST: a1 = pick(3); if (a1 == 0) a2 = gen_history(); break;
	case OP_CON: a1 = pick(15); break;
	case OP_BURST: a1 = pick(6); break;
	case OP_DRAW: a1 = pick(6); a2 = pick(3) ? pick(640) : gint(); a3 = pick(3) ? pick(480) : gint(); a4 = pick(3) ? pick(700) - 20 : gint(); break;
	case OP_FIELD:
		a1 = pick(5);
		a2 = a1 == 0 ? (pick(3) ? pick(100) : pick(300)) : a1 == 1 ? gkey() : gchar();
		break;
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

static void ret_str(const char *s) {
	if (!s) { strcpy(retstr[side], "(null)"); return; }
	Q_strncpyz(retstr[side], s, sizeof(retstr[side]));
}

static void run_op(void) {
	field_t *sf = &scratch[side];
	rets[side] = -12345;
	retstr[side][0] = 0;
	switch (opkind) {
	case OP_INIT:
		CALL(Con_Init);
		CALL(CL_InitKeyCommands);
		break;
	case OP_KEY: CALL(CL_KeyEvent, a1, a2, (unsigned)a3); break;
	case OP_CHAR: CALL(CL_CharEvent, a1); break;
	case OP_PRINT: Com_Printf("%s", sarg); break;
	case OP_CMD: run_cmd(); break;
	case OP_API: {
		char *p;
		switch (a1) {
		case 0: CALL(Key_SetBinding, a2, sarg); break;
		case 1: ret_str(CALL(Key_GetBinding, a2)); break;
		case 2: rets[side] = CALL(Key_GetKey, pick(8) ? sarg : NULL); break;
		case 3: rets[side] = CALL(Key_IsDown, a2); break;
		case 4: ret_str(CALL(Key_KeynumToString, pick(2) ? a2 : gint())); break;
		case 5: rets[side] = CALL(Key_StringToKeynum, pick(10) ? sarg : NULL); break;
		case 6: {
			fileHandle_t f = FS_FOpenFileWrite("q3config.cfg");
			CALL(Key_WriteBindings, f);
			FS_FCloseFile(f);
			break;
		}
		case 7: CALL(Key_KeynameCompletion, keyname_cb); break;
		case 8: rets[side] = CALL(Key_GetOverstrikeMode); break;
		case 9: CALL(Key_SetOverstrikeMode, a2 & 1); break;
		case 10: CALL(Key_ClearStates); break;
		case 11: p = CALL(Key_GetBinding, a2); if (p && *p) rets[side] = CALL(Key_GetKey, p); break;
		case 12: { /* a key just pressed, 0 among them */
			int k = pick(3) ? a2 : 0;
			CALL(CL_KeyEvent, k, qtrue, 5);
			rets[side] = CALL(Key_IsDown, k) * 2 + CALL(Key_IsDown, k + 1);
			break;
		}
		default: CALL(Key_SetBinding, a2, sarg); break;
		}
		break;
	}
	case OP_HIST:
		switch (a1) {
		case 0: CALL(CL_LoadConsoleHistory); break;
		case 1: /* (only after a line went in: with none it took line -1, then went round for ever) */
			if (!pick(4)) { /* four long lines typed out, their entries 1023 bytes in all */
				field_t *h = side ? historyEditLines : ref_historyEditLines;
				int j, k, len[4] = { 243, 243, 243, 242 };
				if (pick(2)) { len[0] += 1; len[3] -= 1; }
				for (j = 0; j < COMMAND_HISTORY; j++) Field_Clear(&h[j]);
				for (j = 0; j < 4; j++) {
					for (k = 0; k < len[j]; k++) h[j].buffer[k] = 'a' + (j + k) % 26;
					h[j].cursor = len[j];
					h[j].scroll = len[j] - 77;
				}
				*G(nextHistoryLine) = *G(historyLine) = 4;
			}
			if (0 < *G(nextHistoryLine)) {
				int lines = 0, j;
				field_t *h = side ? historyEditLines : ref_historyEditLines;
				for (j = 0; j < COMMAND_HISTORY; j++) if (h[j].buffer[0]) lines++;
				io_bad[side] = unread[side] = 0;
				CALL(CL_SaveConsoleHistory);
				if (pick(2)) { /* and back: what was saved whole loads */
					CALL(CL_LoadConsoleHistory);
					if (lines && !io_bad[side] && (unread[side] || !*G(nextHistoryLine)))
						snprintf(allocbad[side], sizeof(allocbad[side]), "saved q3history (%d bytes) didn't load", *(side ? zig_keys_save_size() : ref_keys_save_size()));
				}
			}
			break;
		default: CALL(CL_LoadConsoleHistory); break;
		}
		break;
	case OP_CON:
		switch (a1) {
		case 0: CALL(Con_PageUp); break;
		case 1: CALL(Con_PageDown); break;
		case 2: CALL(Con_Top); break;
		case 3: CALL(Con_Bottom); break;
		case 4: CALL(Con_Close); break;
		case 5: CALL(Con_ClearNotify); break;
		case 6: CALL(Con_CheckResize); break;
		case 7: CALL(Con_ToggleConsole_f); break;
		case 8: CALL(Con_Clear_f); break;
		case 9: case 13: case 14: CALL(Con_DrawNotify); break;
		case 10: CALL(Con_RunConsole); break;
		default: CALL(Con_RunConsole); CALL(Con_DrawConsole); break;
		}
		break;
	case OP_DRAW:
		switch (a1) {
		case 0: CALL(Field_Draw, G(g_consoleField), a2, a3, a4, pick(4) != 0); break;
		case 1: CALL(Field_BigDraw, G(chatField), a2, a3, a4, pick(4) != 0); break;
		case 2: CALL(Field_Draw, sf, a2, a3, a4, pick(4) != 0); break;
		case 3: CALL(Field_BigDraw, sf, a2, a3, a4, pick(4) != 0); break;
		default: CALL(Con_RunConsole); CALL(Con_DrawConsole); break;
		}
		break;
	case OP_BURST: {
		int n, j;
		switch (a1) {
		case 0: /* up the history, and down */
			n = pick(3) ? 1 + pick(4) : pick(40);
			for (j = 0; j < n; j++) { CALL(CL_KeyEvent, K_UPARROW, qtrue, j); CALL(CL_KeyEvent, K_UPARROW, qfalse, j); }
			n = pick(5);
			for (j = 0; j < n; j++) { CALL(CL_KeyEvent, K_DOWNARROW, qtrue, j); CALL(CL_KeyEvent, K_DOWNARROW, qfalse, j); }
			break;
		case 1: /* paged up past the top, and down */
			n = pick(130);
			for (j = 0; j < n; j++) CALL(Con_PageUp);
			n = pick(3) ? 0 : pick(130);
			for (j = 0; j < n; j++) CALL(Con_PageDown);
			break;
		case 2: /* typed, rubbed out, drawn */
			n = pick(100);
			for (j = 0; j < n; j++) CALL(Field_CharEvent, sf, 'a' + pick(26));
			n = pick(12);
			for (j = 0; j < n; j++) CALL(Field_CharEvent, sf, 'h' - 'a' + 1);
			CALL(Field_Draw, sf, 0, 0, pick(800), qtrue);
			break;
		case 4: /* more lines than the history keeps, and all the way up */
			n = 33 + pick(8);
			for (j = 0; j < n; j++) {
				CALL(CL_CharEvent, 'a' + j % 26);
				CALL(CL_KeyEvent, K_ENTER, qtrue, j);
				CALL(CL_KeyEvent, K_ENTER, qfalse, j);
			}
			n = 31 + pick(6);
			for (j = 0; j < n; j++) { CALL(CL_KeyEvent, K_UPARROW, qtrue, j); CALL(CL_KeyEvent, K_UPARROW, qfalse, j); }
			break;
		default: /* lines entered at the console */
			n = 1 + pick(pick(3) ? 3 : 40);
			for (j = 0; j < n; j++) {
				int k, len = pick(3) ? pick(20) : pick(260);
				for (k = 0; k < len; k++) CALL(CL_CharEvent, 'a' + pick(26));
				CALL(CL_KeyEvent, K_ENTER, qtrue, j);
				CALL(CL_KeyEvent, K_ENTER, qfalse, j);
			}
			break;
		}
		break;
	}
	case OP_FIELD:
		switch (a1) {
		case 0:
			Field_Clear(sf);
			sf->widthInChars = a2;
			if (pick(2)) { /* what an earlier line left past the end */
				int j, end = pick(200);
				for (j = 0; j < MAX_EDIT_LINE - 1; j++) sf->buffer[j] = 'a' + pick(26);
				sf->buffer[end] = 0;
				sf->cursor = pick(end + 1);
			}
			break;
		case 1: CALL(Field_KeyDownEvent, sf, a2); break;
		default: CALL(Field_CharEvent, sf, a2); break;
		}
		break;
	default: break;
	}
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
	int s;
	allocs_reset();
	memset(&cl, 0, sizeof(cl)); memset(&ref_cl, 0, sizeof(ref_cl));
	memset(&clc, 0, sizeof(clc)); memset(&ref_clc, 0, sizeof(ref_clc));
	memset(&cls, 0, sizeof(cls)); memset(&ref_cls, 0, sizeof(ref_cls));
	memset(keys, 0, sizeof(keys)); memset(ref_keys, 0, sizeof(ref_keys));
	memset(historyEditLines, 0, sizeof(historyEditLines)); memset(ref_historyEditLines, 0, sizeof(ref_historyEditLines));
	memset(&g_consoleField, 0, sizeof(field_t)); memset(&ref_g_consoleField, 0, sizeof(field_t));
	memset(&chatField, 0, sizeof(field_t)); memset(&ref_chatField, 0, sizeof(field_t));
	memset(scratch, 0, sizeof(scratch));
	scratch[0].widthInChars = scratch[1].widthInChars = 20;
	memset(zig_con(), 0, zig_con_size()); memset(ref_con, 0, ref_con_size());
	memset(zig_keys_save_buffer(), 0, 1025); memset(ref_keys_save_buffer(), 0, 1025);
	*zig_keys_save_size() = *ref_keys_save_size() = 0;
	anykeydown = ref_anykeydown = 0;
	nextHistoryLine = historyLine = ref_nextHistoryLine = ref_historyLine = 0;
	chat_team = ref_chat_team = 0;
	chat_playerNum = ref_chat_playerNum = 0;
	key_overstrikeMode = ref_key_overstrikeMode = 0;
	g_console_field_width = ref_g_console_field_width = 78;
	con_width = ref_con_width = SCREEN_WIDTH;
	con_marginX = con_marginY = con_paddingX = con_paddingY = 0;
	ref_con_marginX = ref_con_marginY = ref_con_paddingX = ref_con_paddingY = 0;
	opacityMult = targetOpacityMult = ref_opacityMult = ref_targetOpacityMult = 1;
	con_bgAlpha = con_notifytime = ref_con_bgAlpha = ref_con_notifytime = NULL;
	cvar_modifiedFlags = ref_cvar_modifiedFlags = 0;
	cvars_reset();
	memset(files, 0, sizeof(files));
	memset(handles, 0, sizeof(handles));
	for (s = 0; s < 2; s++) ncmds[s] = 0;
	uivm = fakeui;
	cgvm = fakecg;
	re.SetColor = set_color;
	clip_null = 0;
	strcpy(clip, "pasted");
	adj_scale = 1;
	adj_bias = 0;
	now.tm_hour = 12; now.tm_min = 34; now.tm_sec = 56;
	for (s = 0; s < 2; s++) {
		clientStatic_t *t = s ? &cls : &ref_cls;
		t->state = CA_DISCONNECTED;
		t->realtime = 1000 + pick(100000);
		t->realFrametime = 16;
		t->glconfig.vidWidth = 1024;
		t->glconfig.vidHeight = 768;
	}
	ref_cls.realtime = cls.realtime;
	{
		int len = gen_history();
		if (len >= 0) fs_put("q3history", hist, len);
	}
}

static int bound(int s) {
	int i, n = 0;
	qkey_t *k = s ? keys : ref_keys;
	for (i = 0; i < MAX_KEYS; i++) if (k[i].binding) n++;
	return n;
}

int keys_run(unsigned seed, int nops, int verb, char *why, int whylen) {
	int i, s, b;
	long d;
	rs = 0x853c49e6748fea9bULL ^ ((unsigned long long)seed << 17) ^ seed;
	rnd();
	verbose = verb;
	if (zig_con_size() != ref_con_size()) {
		snprintf(why, whylen, "console_t is %d bytes in the C, %d in the Zig", ref_con_size(), zig_con_size());
		return 1;
	}
	state_reset();
	if (seed % 8 == 1 && sweep(why, whylen)) return 1;
	for (i = 0; i < nops; i++) {
		if (i == 0) opkind = OP_INIT; else gen_op();
		if (i == 1 && !pick(4)) { /* condump before anything printed */
			opkind = OP_CMD;
			cmdname = "condump";
			targc = 2;
			strcpy(targv[0], cmdname);
			strcpy(targv[1], "condump.txt");
		}
		/* changes made once, for both sides */
		if (opkind == OP_STATE) state_change();
		if (opkind == OP_PRINT) { ref_cls.realtime += a1; cls.realtime += a1; }
		if (opkind == OP_HIST && a1 == 0) {
			if (a2 < 0) fs_put("q3history", "", -1); else fs_put("q3history", hist, a2);
		}
		if (verbose >= 2) fprintf(stderr, " op %d %s %s %d %d %d %d\n", i, opname[opkind], cmdname ? cmdname : "", a1, a2, a3, a4);
		for (s = 0; s < 2; s++) {
			unsigned long long save = rs;
			side = s;
			trace[s] = 0xcbf29ce484222325ULL ^ (unsigned)i;
			errs[s] = 0;
			errmsg[s][0] = 0;
			allocbad[s][0] = 0;
			if (!setjmp(env)) run_op();
			if (s == 0) rs = save; /* (the ops that pick as they go pick the same) */
		}
		if (verbose >= 3)
			fprintf(stderr, "  console line: cursor %d scroll %d width %d len %d; chat: %d %d %d %d\n", ref_g_consoleField.cursor, ref_g_consoleField.scroll,
				ref_g_consoleField.widthInChars, (int)strlen(ref_g_consoleField.buffer), ref_chatField.cursor, ref_chatField.scroll, ref_chatField.widthInChars, (int)strlen(ref_chatField.buffer));
		keys_stats[0]++;
		if (errs[0]) keys_stats[1]++;
		keys_stats[2 + opkind]++;

#define FAIL(...) do { snprintf(why, whylen, __VA_ARGS__); return i + 1; } while (0)
		for (s = 0; s < 2; s++) if (allocbad[s][0]) FAIL("%s: the %s %s", opname[opkind], s ? "Zig" : "C", allocbad[s]);
		if (errs[0] != errs[1] || strcmp(errmsg[0], errmsg[1]))
			FAIL("%s: error C %d \"%s\", Zig %d \"%s\"", opname[opkind], errs[0], errmsg[0], errs[1], errmsg[1]);
		if (trace[0] != trace[1]) FAIL("%s: the calls and prints differ (KEYS_VERBOSE=2 to see them)", opname[opkind]);
		if (rets[0] != rets[1]) FAIL("%s: returned %ld and %ld", opname[opkind], rets[0], rets[1]);
		if (strcmp(retstr[0], retstr[1])) FAIL("%s: returned \"%.60s\" and \"%.60s\"", opname[opkind], retstr[0], retstr[1]);
		for (s = 0; s < 2; s++)
			if (live[s] != bound(s)) FAIL("%s: the %s holds %d blocks for %d bindings", opname[opkind], s ? "Zig" : "C", live[s], bound(s));
		for (b = 0; b < MAX_KEYS; b++) {
			if (ref_keys[b].down != keys[b].down || ref_keys[b].repeats != keys[b].repeats) FAIL("%s: key %d's state differs", opname[opkind], b);
			if (!ref_keys[b].binding != !keys[b].binding || (keys[b].binding && strcmp(ref_keys[b].binding, keys[b].binding)))
				FAIL("%s: key %d's binding differs", opname[opkind], b);
		}
		if (ref_anykeydown != anykeydown) FAIL("%s: anykeydown %d and %d", opname[opkind], ref_anykeydown, anykeydown);
		if (ref_key_overstrikeMode != key_overstrikeMode) FAIL("%s: overstrike differs", opname[opkind]);
		if (ref_chat_team != chat_team || ref_chat_playerNum != chat_playerNum) FAIL("%s: chat_team or chat_playerNum differs", opname[opkind]);
		if (ref_nextHistoryLine != nextHistoryLine || ref_historyLine != historyLine) FAIL("%s: history lines %d %d and %d %d", opname[opkind], ref_nextHistoryLine, ref_historyLine, nextHistoryLine, historyLine);
		if ((d = diff_range(&ref_g_consoleField, &g_consoleField, 0, sizeof(field_t))) >= 0) FAIL("%s: g_consoleField differs at byte %ld", opname[opkind], d);
		if ((d = diff_range(&ref_chatField, &chatField, 0, sizeof(field_t))) >= 0) FAIL("%s: chatField differs at byte %ld", opname[opkind], d);
		if ((d = diff_range(&scratch[0], &scratch[1], 0, sizeof(field_t))) >= 0) FAIL("%s: the scratch field differs at byte %ld", opname[opkind], d);
		if ((d = diff_range(ref_historyEditLines, historyEditLines, 0, sizeof(historyEditLines))) >= 0) FAIL("%s: historyEditLines differs at byte %ld (line %ld)", opname[opkind], d, d / (long)sizeof(field_t));
		if ((d = diff_range(ref_con, zig_con(), 0, ref_con_size())) >= 0) FAIL("%s: con differs at byte %ld", opname[opkind], d);
		if ((d = diff_range(ref_keys_save_buffer(), zig_keys_save_buffer(), 0, 1025)) >= 0) FAIL("%s: consoleSaveBuffer differs at byte %ld", opname[opkind], d);
		if (*ref_keys_save_size() != *zig_keys_save_size()) FAIL("%s: consoleSaveBufferSize %d and %d", opname[opkind], *ref_keys_save_size(), *zig_keys_save_size());
		if (ref_con_width != con_width || ref_con_marginX != con_marginX || ref_con_marginY != con_marginY || ref_con_paddingX != con_paddingX || ref_con_paddingY != con_paddingY)
			FAIL("%s: the console's margins differ", opname[opkind]);
		if (memcmp(&ref_opacityMult, &opacityMult, 4) || memcmp(&ref_targetOpacityMult, &targetOpacityMult, 4)) FAIL("%s: the opacity differs", opname[opkind]);
		if (ref_g_console_field_width != g_console_field_width) FAIL("%s: g_console_field_width differs", opname[opkind]);
		if ((ref_con_bgAlpha ? ref_con_bgAlpha - cvs[0] : -1) != (con_bgAlpha ? con_bgAlpha - cvs[1] : -1)) FAIL("%s: con_bgAlpha points elsewhere", opname[opkind]);
		if ((ref_con_notifytime ? ref_con_notifytime - cvs[0] : -1) != (con_notifytime ? con_notifytime - cvs[1] : -1)) FAIL("%s: con_notifytime points elsewhere", opname[opkind]);
		if ((d = diff_range(&ref_cl, &cl, 0, sizeof(cl))) >= 0) FAIL("%s: cl differs at byte %ld", opname[opkind], d);
		if ((d = diff_range(&ref_clc, &clc, 0, sizeof(clc))) >= 0) FAIL("%s: clc differs at byte %ld", opname[opkind], d);
		if ((d = diff_range(&ref_cls, &cls, 0, sizeof(cls))) >= 0) FAIL("%s: cls differs at byte %ld", opname[opkind], d);
		if (ref_cvar_modifiedFlags != cvar_modifiedFlags) FAIL("%s: cvar_modifiedFlags differs", opname[opkind]);
		for (b = 0; b < NCV; b++)
			if (strcmp(cvstr[0][b], cvstr[1][b]) || cvs[0][b].modificationCount != cvs[1][b].modificationCount)
				FAIL("%s: cvar %s differs", opname[opkind], cvdef[b].name);
		if (ncmds[0] != ncmds[1]) FAIL("%s: %d and %d commands", opname[opkind], ncmds[0], ncmds[1]);
		for (b = 0; b < ncmds[0]; b++) if (strcmp(cmds[0][b].name, cmds[1][b].name)) FAIL("%s: command %d differs", opname[opkind], b);
		for (b = 0; b < NFILES; b++)
			if (files[0][b].used != files[1][b].used || strcmp(files[0][b].name, files[1][b].name) || files[0][b].len != files[1][b].len ||
				memcmp(files[0][b].data, files[1][b].data, files[0][b].len))
				FAIL("%s: file %s differs", opname[opkind], files[0][b].name);
		if (memcmp(handles[0], handles[1], sizeof(handles[0]))) FAIL("%s: the open files differ", opname[opkind]);
#undef FAIL
	}
	return 0;
}

/* the paths no scenario took, or NULL */
const char *keys_unmarked(void) {
	static char b[2000];
	int i;
	b[0] = 0;
	for (i = 0; i < NMARKS; i++)
		if (!mark_hits[i]) {
			if (b[0]) Q_strcat(b, sizeof(b), "\", \"");
			Q_strcat(b, sizeof(b), marks[i]);
		}
	return b[0] ? b : NULL;
}
