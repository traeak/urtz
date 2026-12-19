/* Random text into both q_shareds (src/qcommon/q_shared_test.zig): side 0 is
 * the C (ref_*), side 1 the Zig, which the printf-like functions of
 * code/qcommon/q_varargs.c go with.  Each side has its own buffers; what is
 * returned, printed and thrown, and the buffers, must be the same.  What both
 * could get wrong is checked by itself: a text's pointer stays in the text,
 * and nothing is written past a size given. */
#include "../code/qcommon/q_shared.h"
#include <setjmp.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define APIS(X) \
	X(float, Com_Clamp, (float, float, float)) X(char *, COM_SkipPath, (char *)) X(const char *, COM_GetExtension, (const char *)) \
	X(void, COM_StripExtension, (const char *, char *)) X(void, COM_DefaultExtension, (char *, int, const char *)) \
	X(short, ShortSwap, (short)) X(short, ShortNoSwap, (short)) X(int, LongSwap, (int)) X(int, LongNoSwap, (int)) \
	X(qint64, Long64Swap, (qint64)) X(qint64, Long64NoSwap, (qint64)) X(float, FloatSwap, (const float *)) X(float, FloatNoSwap, (const float *)) \
	X(void, COM_BeginParseSession, (const char *)) X(int, COM_GetCurrentParseLine, (void)) X(char *, COM_Parse, (char **)) \
	X(char *, COM_ParseExt, (char **, qboolean)) X(int, COM_Compress, (char *)) X(void, COM_MatchToken, (char **, char *)) \
	X(void, COM_ParseError, (char *, ...)) X(void, COM_ParseWarning, (char *, ...)) \
	X(void, SkipBracedSection, (char **)) X(void, SkipRestOfLine, (char **)) X(void, Parse1DMatrix, (char **, int, float *)) \
	X(void, Parse2DMatrix, (char **, int, int, float *)) X(void, Parse3DMatrix, (char **, int, int, int, float *)) \
	X(int, Q_isprint, (int)) X(int, Q_islower, (int)) X(int, Q_isupper, (int)) X(int, Q_isalpha, (int)) \
	X(char *, Q_strrchr, (const char *, int)) X(char *, Q_strnchr, (const char *, int, int)) X(char *, Q_strnrchr, (const char *, int, int)) \
	X(void, Q_strncpyz, (char *, const char *, int)) X(void, Q_strcat, (char *, int, const char *)) \
	X(int, Q_stricmpn, (const char *, const char *, int)) X(int, Q_strncmp, (const char *, const char *, int)) X(int, Q_stricmp, (const char *, const char *)) \
	X(int, Q_strsub, (const char *, const char *)) X(int, Q_strisub, (const char *, const char *)) X(const char *, Q_stristr, (const char *, const char *)) \
	X(char *, Q_strlwr, (char *)) X(char *, Q_strupr, (char *)) X(int, Q_PrintStrlen, (const char *)) X(char *, Q_CleanDemoStr, (char *)) \
	X(char *, Q_CleanStr, (char *)) X(void, Com_sprintf, (char *, int, const char *, ...)) X(char *, va, (char *, ...)) \
	X(void, Com_TruncateLongString, (char *, const char *)) X(char *, Info_ValueForKey, (const char *, const char *)) \
	X(void, Info_NextPair, (const char **, char *, char *)) X(void, Info_RemoveKey, (char *, const char *)) X(void, Info_RemoveKey_Big, (char *, const char *)) \
	X(qboolean, Info_Validate, (const char *)) X(int, Info_SetValueForKey, (char *, const char *, const char *)) \
	X(int, Info_SetValueForKey_Big, (char *, const char *, const char *)) X(char *, Com_SkipCharset, (char *, char *)) X(char *, Com_SkipTokens, (char *, int, char *))
int COM_GetCurrentParseLine(void); int ref_COM_GetCurrentParseLine(void);
#define DECL(r, n, a) r ref_##n a;
APIS(DECL)
void Info_RemoveKey_Big(char *, const char *); int Info_SetValueForKey_Big(char *, const char *, const char *);
int Q_strncmp(const char *, const char *, int); int Q_islower(int);
char *Com_SkipCharset(char *, char *); char *Com_SkipTokens(char *, int, char *);
const char *Q_stristr(const char *, const char *); float FloatSwap(const float *); float FloatNoSwap(const float *); short ShortNoSwap(short); int LongNoSwap(int);
qint64 Long64Swap(qint64); qint64 Long64NoSwap(qint64);
char *Q_strrchr(const char *, int); char *Q_strnchr(const char *, int, int); char *Q_strnrchr(const char *, int, int);
#define FIELD(r, n, a) r (*n) a;
typedef struct { APIS(FIELD) } api_t;
#define REFI(r, n, a) ref_##n,
#define ZIGI(r, n, a) n,
static const api_t apis[2] = { { APIS(REFI) }, { APIS(ZIGI) } };

static int side, verbose;
#define A (&apis[side])
enum { H_OPS, H_PARSE, H_END, H_OPENQUOTE, H_LONGTOKEN, H_LINEBREAK, H_RESTEND, H_RESTNULL, H_BRACED, H_MATRIX, H_MISMATCH, H_COMPRESSED, H_COMPNULL,
	H_DEFEXT, H_DEFEMPTY, H_HASEXT, H_INPLACE, H_CUT, H_PAD, H_NULLERR, H_CATFULL, H_CMPNULL, H_CMPEQ, H_CMPHIGH, H_FOUND, H_TRUNC, H_VALUE, H_PREV,
	H_NOVALUE, H_OVERSIZE, H_REMOVED, H_BIGSET, H_TOOLONG, H_BADCHAR, H_NULLVALUE, H_VALID, H_INVALID, H_SKIPTOK, H_SKIPSHORT, H_LONGNAME, H_ALIAS, H_WHOLEMATRIX, NH };
int qt_stats[64];
static const char *snames[NH] = { "operations", "tokens", "text's end", "quote never closed", "token of 1023 and more", "token on another line",
	"rest of the last line", "rest of a line of no text", "braces skipped", "matrix read", "token that doesn't match", "text made shorter", "no text to compress",
	"extension put on", "extension on an empty name", "name with an extension", "in place", "copy cut", "copy padded", "copy of nothing", "cat to a full string",
	"compare with null", "compared equal", "compared with a character from 128", "substring found", "middle cut out", "value found", "value before kept",
	"no such key", "info string too long to take", "key removed", "set in an info string past 1024", "info string full", "character that can't be", "null value",
	"valid info string", "invalid info string", "tokens skipped", "fewer tokens than to skip", "session name too long", "value set from the string itself",
	"whole matrix read" };
const char *qt_stat_name(int i) { return i < NH ? snames[i] : 0; }
#define HIT(i) do { if (!side) qt_stats[i]++; } while (0)

static unsigned long long rs, hash[2];
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return (int)(rnd() % (unsigned)n); }
static jmp_buf jb;
static char errtext[2][256], bad[256];
static void th(const void *p, size_t n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
static void note(const char *what) { th(what, strlen(what) + 1); if (verbose > 2) fprintf(stderr, "  %d %016llx %.300s\n", side, hash[side], what); }
static void noten(const char *what, int n) { char b[64]; snprintf(b, sizeof(b), "%s %d", what, n); note(b); }
static void bads(const char *s) { if (!bad[0]) snprintf(bad, sizeof(bad), "%s: %s", side ? "Zig" : "C", s); }
void QDECL Com_Printf(const char *fmt, ...) {
	static char b[40000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	if (strstr(b, "length exceeded")) HIT(H_TOOLONG); if (strstr(b, "Can't use keys")) HIT(H_BADCHAR); note(b);
}
void QDECL Com_Error(int code, const char *fmt, ...) {
	va_list ap; va_start(ap, fmt); vsnprintf(errtext[side], sizeof(errtext[0]), fmt, ap); va_end(ap);
	if (strstr(errtext[side], "oversize")) HIT(H_OVERSIZE); if (strstr(errtext[side], "MatchToken")) HIT(H_MISMATCH);
	if (strstr(errtext[side], "Q_strncpyz")) HIT(H_NULLERR); if (strstr(errtext[side], "already overflowed")) HIT(H_CATFULL);
	th(&code, 4); note(errtext[side]); longjmp(jb, 1);
}

#define BUF 20000
static char b1[2][BUF], b2[2][BUF], b3[2][BUF], info[2][9000], big[2][9000];
/* text in b, with a character before and some after that must not be looked at */
static char *text(char *b, int max, const char *alphabet) {
	int i, n = rn(4) ? rn(max < 40 ? max + 1 : 40) : rn(max + 1), l = strlen(alphabet);
	b[0] = "./a"[rn(3)];
	for (i = 0; i < n; i++) b[1 + i] = alphabet[rn(l)];
	b[1 + n] = 0;
	memcpy(b + n + 2, "./ \"{x\\\\y\n)", 12);
	return b + 1;
}
static const char code[] = "{}()/*\"\\ \n\n\t\r ab1-.;//  \x80\xff\xe9", words[] = "aAbBcCzZ^^0123789_ -./\x80\xc1\xe1\xff\x01", paths[] = "aab/b..c", pairs[] = "\\\\\\abA=; \"\x7f\xe9";
static void where(const char *what, const char *base, const char *p) {
	if (p && (p < base || base + strlen(base) < p)) bads("a pointer out of the text");
	noten(what, p ? (int)(p - base) : -1);
}
static void whole(const char *b, int n) { th(b, n); }

/* a whole matrix: every number must end up in its place */
static void op_matrix(void) {
	int z = 1 + rn(3), y = 1 + rn(4), x = 1 + rn(4), dims = 1 + rn(3), i, j, k; float m[64]; char *t = b1[side] + 1, *p = t;
	b1[side][0] = 'x'; memset(m, 0, sizeof(m));
	if (dims < 3) z = 1; if (dims < 2) y = 1;
	if (dims > 2) p += sprintf(p, "( ");
	for (i = 0; i < z; i++) {
		if (dims > 1) p += sprintf(p, "( ");
		for (j = 0; j < y; j++) { p += sprintf(p, "( "); for (k = 0; k < x; k++) p += sprintf(p, "%d.%d ", rn(2001) - 1000, rn(1000)); p += sprintf(p, ")%s", rn(2) ? "\n" : " "); }
		if (dims > 1) p += sprintf(p, ") ");
	}
	if (dims > 2) p += sprintf(p, ") ");
	strcpy(p, "next"); p = t;
	if (dims > 2) A->Parse3DMatrix(&p, z, y, x, m); else if (dims > 1) A->Parse2DMatrix(&p, y, x, m); else A->Parse1DMatrix(&p, x, m);
	HIT(H_WHOLEMATRIX); whole((char *)m, sizeof(m)); where("after", t, p); note(A->COM_Parse(&p));
}
static void op_parse(void) {
	static const char *bits[] = { "{ ", " }", "( 1 2.5 -3 )", "((1 2)(3 4))", "( ( ( 1 ) ) )", "\"quoted text\"", "/* c */", "// c\n", "word ", "\n" };
	char *t, *p, *tok; int i, n = 1 + rn(60); float m[64];
	if (rn(2)) t = text(b1[side], 4000, code);
	else {
		int k = rn(30), l = 1; t = b1[side] + 1; *t = 0; b1[side][0] = 'x';
		while (k-- > 0) { const char *x = bits[rn(10)]; strcpy(b1[side] + l, x); l += strlen(x); }
		strcpy(b1[side] + l + 1, "past the end } )");
	}
	if (rn(20) == 0) { int l = 1000 + rn(60); i = rn(2); if (i) t[0] = '"'; memset(t + i, 'q', l); t[i + l] = 0; if (rn(2)) strcpy(t + i + l, "\" x"); }
	p = t;
	if (rn(10) == 0) {
		strcpy(b2[side], "a/file");
		if (rn(8) == 0) { HIT(H_LONGNAME); memset(b2[side], 'n', 1500); b2[side][1500] = 0; }
		A->COM_BeginParseSession(b2[side]);
	}
	memset(m, 0, sizeof(m));
	while (n-- > 0) {
		char *was = p; int x = 1 + rn(3), y = 1 + rn(3);
		switch (rn(12)) {
		case 0: if (!p) HIT(H_RESTNULL); else if (!strchr(p, '\n')) HIT(H_RESTEND); A->SkipRestOfLine(&p); note("rest"); break;
		case 1: A->SkipBracedSection(&p); HIT(H_BRACED); break;
		case 2: if (rn(4)) break; A->COM_ParseError("%s %d", "oops", 5); A->COM_ParseWarning("%s", "hm"); break;
		case 3: if (p && *p == '(' && rn(2)) { int z = 1 + rn(2);
			if (p[1] == '1' || p[1] == ' ') A->Parse1DMatrix(&p, x, m); else if (rn(2)) A->Parse2DMatrix(&p, y, x, m); else A->Parse3DMatrix(&p, z, y, x, m);
			HIT(H_MATRIX); whole((char *)m, sizeof(m)); } break;
		case 4: if (rn(8) == 0) { A->COM_MatchToken(&p, "{"); } break;
		default: {
			int lb = rn(3) != 0;
			tok = lb && rn(2) ? A->COM_Parse(&p) : A->COM_ParseExt(&p, lb);
			HIT(H_PARSE); note(tok); if (strlen(tok) == 1023) HIT(H_LONGTOKEN);
			if (!p) HIT(H_END); else if (!tok[0] && !lb && was) HIT(H_LINEBREAK);
			if (p && p != was && !*p && strchr(was, '"') && p[-1] != '"') HIT(H_OPENQUOTE); }
		}
		where("at", t, p); noten("line", A->COM_GetCurrentParseLine());
	}
}
static void op_compress(void) {
	char *t = text(b1[side], 6000, code); int l = strlen(t), r;
	if (rn(30) == 0) { HIT(H_COMPNULL); noten("null", A->COM_Compress(NULL)); return; }
	r = A->COM_Compress(t); noten("compress", r); note(t); if ((int)strlen(t) != r) bads("not the length"); if (r < l) HIT(H_COMPRESSED);
}
static void op_paths(void) {
	char *t = text(b1[side], 90, paths), *u;
	static const char *const xs[] = { "", ".cfg", ".a_long_extension" };
	switch (rn(4)) {
	case 0: where("path", t, A->COM_SkipPath(t)); break;
	case 1: if (rn(20) == 0) t = NULL; note(A->COM_GetExtension(t)); break;
	case 2: u = b2[side]; if (rn(2)) { HIT(H_INPLACE); u = t; } A->COM_StripExtension(t, u); note(u); break;
	default: { const char *x = xs[rn(3)]; int max = rn(3) ? 128 : 1 + rn(80), l = strlen(t); if (rn(8) == 0) t[0] = 0, l = 0;
		if (!l) HIT(H_DEFEMPTY);
		A->COM_DefaultExtension(t, max, x); note(t); if ((int)strlen(t) == l && *x) HIT(H_HASEXT); else HIT(H_DEFEXT); whole(t, 128); }
	}
}
static void op_copy(void) {
	char *t = text(b1[side], 300, words), *d = b2[side]; int size = rn(3) ? 1 + rn(60) : rn(400), l = 0;
	memset(d, 0x55, 1000);
	switch (rn(3)) {
	case 0: if (rn(30) == 0) size = -rn(3); if (rn(30) == 0) t = NULL; if (rn(60) == 0) d = NULL;
		A->Q_strncpyz(d, t, size); note(d); if ((int)strlen(t) >= size) HIT(H_CUT); else if ((int)strlen(t) < size - 1) HIT(H_PAD);
		break;
	case 1: l = rn(size + 3); memset(d, 'd', l); d[l] = 0; A->Q_strcat(d, size, t); note(d); if ((int)(l + strlen(t)) >= size) HIT(H_CUT); break;
	default: size = 64; if (rn(4) == 0) { l = 62 + rn(5); memset(t, 't', l); t[l] = 0; l = 0; } if ((int)strlen(t) > 64) HIT(H_TRUNC);
		A->Com_TruncateLongString(d, t); note(d);
	}
	whole(d, 1000);
	if (size <= l) size = l + 1;	/* what was there before */
	for (l = size; l < 1000; l++) if (d[l] != 0x55) { bads("wrote past the size"); break; }
}
static void op_strings(void) {
	char *t = text(b1[side], 200, words), *u = text(b2[side], rn(2) ? 4 : 200, words); int n = rn(2) ? rn(20) : rn(5) ? 99999 : -1, r, ch = rn(4) ? (unsigned char)words[rn(strlen(words))] : rn(600) - 300;
	if (rn(3) == 0) { strcpy(u, t); if (*u && rn(2)) u[rn(strlen(u))] ^= 0x20; }
	else if (rn(3) == 0 && *t) { int at = rn(strlen(t)); snprintf(u, 1 + 1 + rn(6), "%s", t + at); if (rn(2) && *u) u[0] ^= 0x20; }
	switch (rn(9)) {
	case 0: where("rchr", t, A->Q_strrchr(t, ch)); where("rchr0", t, A->Q_strrchr(t, 0)); break;
	case 1: n = rn(4); ch = rn(2) ? ch : (signed char)ch; where("nchr", t, A->Q_strnchr(t, ch, n)); where("nrchr", t, A->Q_strnrchr(t, ch, n));
		noten("null", A->Q_strnchr(NULL, ch, n) || A->Q_strnrchr(NULL, ch, n)); break;
	case 2: { const char *x = t, *y = u; if (rn(15) == 0) x = NULL; if (rn(15) == 0) y = NULL; if (!x || !y) HIT(H_CMPNULL);
		else if (strpbrk(x, "\x80\xc1\xe1\xff")) HIT(H_CMPHIGH);
		r = A->Q_stricmpn(x, y, n); noten("icmpn", r); if (!r && x && y && *x) HIT(H_CMPEQ); noten("icmp", A->Q_stricmp(x, y)); if (x && y) noten("ncmp", A->Q_strncmp(x, y, n)); break; }
	case 3: { const char *x = rn(15) ? t : NULL, *y = rn(15) ? u : NULL; r = A->Q_strsub(x, y); noten("sub", r); if (r) HIT(H_FOUND); noten("isub", A->Q_strisub(x, y)); break; }
	case 4: where("istr", t, A->Q_stristr(t, u)); break;
	case 5: if (rn(2)) A->Q_strlwr(t); else A->Q_strupr(t); note(t); break;
	case 6: noten("len", A->Q_PrintStrlen(rn(10) ? t : NULL)); note(A->Q_CleanStr(t)); break;
	case 7: note(A->Q_CleanDemoStr(t)); break;
	default: { float f, g; qint64 q; int v = rn(3) ? rn(300) - 20 : (int)rnd(); memcpy(&f, &v, 4); for (r = 0; r < 8; r++) ((byte *)&q)[r] = rnd();
		noten("is", A->Q_isprint(v) | A->Q_islower(v) << 1 | A->Q_isupper(v) << 2 | A->Q_isalpha(v) << 3);
		noten("s", A->ShortSwap(v)); noten("s", A->ShortNoSwap(v)); noten("l", A->LongSwap(v)); noten("l", A->LongNoSwap(v));
		q = A->Long64Swap(q); th(&q, 8); q = A->Long64NoSwap(q); th(&q, 8);
		v = rnd(); memcpy(&f, &v, 4); g = A->FloatSwap(&f); th(&g, 4); g = A->FloatNoSwap(&f); th(&g, 4);
		f = rn(8) ? (float)(rn(21) - 10) : -0.0f; g = A->Com_Clamp(rn(9) - 6, rn(9) - 2, f); th(&g, 4); f = 0; g = A->Com_Clamp(-1, 1, f / f); noten("nan", g != g); }
	}
	note(t);
}
static const char *key(void) { static const char *k[] = { "a", "A", "b", "ab", "name", "", "zz", "a\\b", "x;", "q\"" }; return k[rn(rn(4) ? 7 : 10)]; }
static void op_info(void) {
	int isbig = rn(2), lim = isbig ? 8192 : 1024, r, l, was; char *s = isbig ? big[side] : info[side]; const char *k = key(), *v; char *p;
	was = strlen(s);
	switch (rn(8)) {
	case 0: if (rn(4)) break;	/* from nothing, or from anything */
		s[0] = 0; if (rn(3) == 0) { p = text(b1[side], lim + 8, pairs); strcpy(s, p); }
		else if (rn(3) == 0) { l = lim - 2 + rn(4); memset(s, 'v', l); memcpy(s, "\\k\\", 3); s[l] = 0; }
		return;	/* may be too long on purpose */
	case 1: case 2: {
		char keep[9000];
		v = A->Info_ValueForKey(rn(40) ? s : NULL, rn(40) ? k : NULL); note(v); HIT(*v ? H_VALUE : H_NOVALUE); strcpy(keep, v);
		p = (char *)A->Info_ValueForKey(rn(2) ? s : "\\b\\other\\name\\more", key()); note(p); if (strcmp(v, keep)) bads("the value before wasn't kept"); if (*v && *p) HIT(H_PREV);
		break; }
	case 3: { const char *h = s; int n = 0; while (*h && n++ < 50) { A->Info_NextPair(&h, b2[side], b3[side]); note(b2[side]); note(b3[side]); where("next", s, h); } break; }
	case 4: l = strlen(s); if (isbig) A->Info_RemoveKey_Big(s, k); else A->Info_RemoveKey(s, k); if ((int)strlen(s) < l) HIT(H_REMOVED); break;
	case 5: r = A->Info_Validate(s); noten("valid", r); HIT(r ? H_VALID : H_INVALID); break;
	default:
		if (rn(3) == 0) { l = rn(isbig ? 2000 : 400); memset(b2[side], 'v', l); b2[side][l] = 0; v = b2[side]; }
		else if (rn(20) == 0) { v = NULL; HIT(H_NULLVALUE); }
		else if (rn(6) == 0) { v = A->Info_ValueForKey(s, key()); HIT(H_ALIAS); }
		else v = key();
		if (rn(2)) { static char kk[2][16]; snprintf(kk[side], 16, "k%d", rn(40)); k = kk[side]; }
		l = strlen(s); r = isbig ? A->Info_SetValueForKey_Big(s, k, v) : A->Info_SetValueForKey(s, k, v); noten("set", r); if (l >= 1024 && !r) HIT(H_BIGSET);
	}
	l = strlen(s); if (l >= lim && l > was) bads("an info string made too long");
}
static void op_skip(void) {
	char *t = text(b1[side], 60, "ab  ,\x80"), *r; int n = rn(5) - 1; static char *seps[] = { " ", " ,", "", "\x80" }; char *sep = seps[rn(4)];
	where("set", t, A->Com_SkipCharset(t, sep)); noten("null", A->Com_SkipCharset(NULL, sep) != NULL);
	r = A->Com_SkipTokens(t, n, sep); where("skip", t, r); HIT(r != t ? H_SKIPTOK : H_SKIPSHORT);
}

int qt_run(unsigned seed, int nops, int verbose_, char *why, int whylen) {
	int op;
	verbose = verbose_; rs = seed * 0x9E3779B97F4A7C15ull + 0x1234567; for (op = 0; op < 4; op++) rnd();
	hash[0] = hash[1] = 0; bad[0] = 0; memset(info, 0, sizeof(info)); memset(big, 0, sizeof(big));
	ref_COM_BeginParseSession("start"); COM_BeginParseSession("start");
	for (op = 0; op < nops; op++) {
		int k = rn(100); unsigned long long save = rs, end[2];
		for (side = 0; side < 2; side++) {
			rs = save; errtext[side][0] = 0;
			if (verbose > 1) fprintf(stderr, "op %d side %d kind %d\n", op, side, k);
			if (!setjmp(jb)) {
				if (k < 2) op_matrix(); else if (k < 25) op_parse(); else if (k < 30) op_compress(); else if (k < 40) op_paths(); else if (k < 50) op_copy();
				else if (k < 68) op_strings(); else if (k < 95) op_info(); else op_skip();
			}
			end[side] = rs;
		}
		side = 0; qt_stats[H_OPS]++;
		if (strcmp(errtext[0], errtext[1])) { snprintf(why, whylen, "errors: '%s' vs '%s'", errtext[0], errtext[1]); return op + 1; }
		if (hash[0] != hash[1] || end[0] != end[1]) { snprintf(why, whylen, "the results differ (kind %d)", k); return op + 1; }
		if (strcmp(info[0], info[1]) || strcmp(big[0], big[1])) { snprintf(why, whylen, "an info string"); return op + 1; }
		if (bad[0]) { snprintf(why, whylen, "%s", bad); return op + 1; }
	}
	return 0;
}
