/* Random numbers into both q_maths (src/qcommon/q_math_test.zig): side 0 is
 * the C (ref_*), side 1 the Zig.  Each call gets a block of 64 floats, with
 * its vectors anywhere in it, so also over each other, and afterwards the
 * blocks and the results must be the same bits (any NaN is the same as any
 * other: which one comes out is up to the compiler). */
#include "../code/qcommon/q_shared.h"
#include <stdint.h>
#include <stdio.h>

typedef vec3_t *axis_t;
#define VOIDS(X) \
	X(ByteToDir, (int b, vec3_t d)) X(RotatePointAroundVector, (vec3_t d, const vec3_t dir, const vec3_t p, float deg)) \
	X(RotateAroundDirection, (axis_t a, float yaw)) X(vectoangles, (const vec3_t v, vec3_t a)) X(AnglesToAxis, (const vec3_t v, axis_t a)) \
	X(AxisClear, (axis_t a)) X(AxisCopy, (axis_t a, axis_t b)) X(ProjectPointOnPlane, (vec3_t d, const vec3_t p, const vec3_t n)) \
	X(MakeNormalVectors, (const vec3_t f, vec3_t r, vec3_t u)) X(VectorRotate, (vec3_t in, axis_t m, vec3_t out)) \
	X(AnglesSubtract, (vec3_t a, vec3_t b, vec3_t c)) X(SetPlaneSignbits, (struct cplane_s *p)) X(ClearBounds, (vec3_t a, vec3_t b)) \
	X(AddPointToBounds, (const vec3_t v, vec3_t a, vec3_t b)) X(_VectorMA, (const vec3_t a, float s, const vec3_t b, vec3_t c)) \
	X(_VectorSubtract, (const vec3_t a, const vec3_t b, vec3_t c)) X(_VectorAdd, (const vec3_t a, const vec3_t b, vec3_t c)) \
	X(_VectorCopy, (const vec3_t a, vec3_t b)) X(_VectorScale, (const vec3_t a, float s, vec3_t b)) X(Vector4Scale, (const vec4_t a, float s, vec4_t b)) \
	X(MatrixMultiply, (float a[3][3], float b[3][3], float c[3][3])) X(AngleVectors, (const vec3_t a, vec3_t f, vec3_t r, vec3_t u)) \
	X(PerpendicularVector, (vec3_t d, const vec3_t s))
#define FLOATS(X) \
	X(Q_random, (int *s)) X(Q_crandom, (int *s)) X(NormalizeColor, (const vec3_t a, vec3_t b)) X(Q_rsqrt, (float f)) X(Q_fabs, (float f)) \
	X(LerpAngle, (float a, float b, float f)) X(AngleSubtract, (float a, float b)) X(AngleMod, (float a)) X(AngleNormalize360, (float a)) \
	X(AngleNormalize180, (float a)) X(AngleDelta, (float a, float b)) X(RadiusFromBounds, (const vec3_t a, const vec3_t b)) \
	X(VectorNormalize, (vec3_t v)) X(VectorNormalize2, (const vec3_t v, vec3_t o)) X(_DotProduct, (const vec3_t a, const vec3_t b))
#define INTS(X) \
	X(Q_rand, (int *s)) X(ClampChar, (int i)) X(ClampShort, (int i)) X(DirToByte, (vec3_t d)) X(ColorBytes3, (float r, float g, float b)) \
	X(ColorBytes4, (float r, float g, float b, float a)) X(PlaneFromPoints, (vec4_t p, const vec3_t a, const vec3_t b, const vec3_t c)) \
	X(BoxOnPlaneSide, (vec3_t a, vec3_t b, struct cplane_s *p)) X(BoundsIntersect, (const vec3_t a, const vec3_t b, const vec3_t c, const vec3_t d)) \
	X(BoundsIntersectSphere, (const vec3_t a, const vec3_t b, const vec3_t o, vec_t r)) \
	X(BoundsIntersectPoint, (const vec3_t a, const vec3_t b, const vec3_t o)) X(Q_log2, (int v)) X(Q_isnan, (float f))
/* what the header doesn't give the ints' types of */
#define DV(n, a) void ref_##n a;
#define DF(n, a) float ref_##n a;
VOIDS(DV) FLOATS(DF)
int ref_Q_rand(int *s); signed char ref_ClampChar(int i); signed short ref_ClampShort(int i); int ref_DirToByte(vec3_t d);
unsigned ref_ColorBytes3(float r, float g, float b); unsigned ref_ColorBytes4(float r, float g, float b, float a);
qboolean ref_PlaneFromPoints(vec4_t p, const vec3_t a, const vec3_t b, const vec3_t c);
int ref_BoxOnPlaneSide(vec3_t a, vec3_t b, struct cplane_s *p);
qboolean ref_BoundsIntersect(const vec3_t a, const vec3_t b, const vec3_t c, const vec3_t d);
qboolean ref_BoundsIntersectSphere(const vec3_t a, const vec3_t b, const vec3_t o, vec_t r);
qboolean ref_BoundsIntersectPoint(const vec3_t a, const vec3_t b, const vec3_t o);
int ref_Q_log2(int v); int ref_Q_isnan(float f);

#define EN(n, a) K_##n,
enum { VOIDS(EN) FLOATS(EN) INTS(EN) NK };
#define NM(n, a) #n,
static const char *names[] = { VOIDS(NM) FLOATS(NM) INTS(NM) };
const char *qm_name(int i) { return i < NK ? names[i] : 0; }
/* calls, and calls whose result (or block) had a finite number that isn't 0 */
int qm_calls[64], qm_real[64];
/* the special cases that must come up */
enum { S_AXIAL, S_SLANTED, S_BADSIGN, S_FAR, S_TURNS, S_NOINT, S_OVER, S_NULL, S_FRONT, S_BEHIND, S_BOTH, S_NOAREA, NS };
static const char *snames[NS] = { "plane along an axis", "plane slanted", "plane's signbits above 7", "angles far apart", "angles turns apart",
	"float no int holds", "vectors over each other", "null vectors", "box in front", "box behind", "box on both sides", "triangle without area" };
int qm_special[16];
const char *qm_special_name(int i) { return i < NS ? snames[i] : 0; }

static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return (int)(rnd() % (unsigned)n); }
static float fbits(unsigned u) { float f; memcpy(&f, &u, 4); return f; }
static unsigned bits(float f) { unsigned u; memcpy(&u, &f, 4); return u; }

static float rf(int kind) {
	static const float sp[] = { 0, -0.0f, 1, -1, 0.5f, 90, -90, 180, -180, 360, -360, 270, 99999, 1e30f, -1e30f, 3e38f, 1e-40f, 255, 256,
		368640, -368640, 368641, 1.1796e7f, 11796480 /* 2^31 steps */, -11796480, 2147483648.0f, -2147483648.0f, 1e9f };
	switch (kind) {
	case 0: return fbits(rnd());	/* any: NaNs, infinities, denormals */
	case 1: return sp[rn(sizeof(sp) / sizeof(sp[0]))];
	case 2: return rn(8) ? (float)(rn(2001) - 1000) / 1000 : fbits(0x7f800000u | (unsigned)rn(2) << 31);
	case 3: return (float)rn(9) - 4;
	case 4: return ((float)rnd() / 4294967296.0f - 0.5f) * 2;
	case 5: return ((float)rnd() / 4294967296.0f - 0.5f) * 8192;
	default: return ((float)rnd() / 4294967296.0f - 0.5f) * 1440;
	}
}

static float block[2][64];
static int nan_same(unsigned a, unsigned b) { return a == b || ((a & 0x7fffffff) > 0x7f800000 && (b & 0x7fffffff) > 0x7f800000); }
extern vec3_t ref_vec3_origin, ref_axisDefault[3], ref_bytedirs[NUMVERTEXNORMALS];
extern vec4_t ref_colorBlack, ref_colorRed, ref_colorGreen, ref_colorBlue, ref_colorYellow, ref_colorMagenta, ref_colorCyan, ref_colorWhite,
	ref_colorLtGrey, ref_colorMdGrey, ref_colorDkGrey, ref_g_color_table[10];
static const char *check_tables(void) {
#define TT(n) if (memcmp(ref_##n, n, sizeof(ref_##n))) return #n;
	TT(vec3_origin) TT(axisDefault) TT(bytedirs) TT(colorBlack) TT(colorRed) TT(colorGreen) TT(colorBlue) TT(colorYellow) TT(colorMagenta)
	TT(colorCyan) TT(colorWhite) TT(colorLtGrey) TT(colorMdGrey) TT(colorDkGrey) TT(g_color_table)
	return 0;
}

#define CALL(n) (side ? n : ref_##n)
static unsigned call(int side, int k, const int *o, const float *f, const int *n) {
	float *b = block[side];
#define P(i) (b + o[i])
#define M(i) ((axis_t)(b + o[i]))
#define PL(i) ((struct cplane_s *)(b + o[i]))
#define NUL(i) (n[2] & (1 << (i)) ? NULL : P(i))
#define V(name, args) case K_##name: CALL(name) args; return 0;
#define F(name, args) case K_##name: return bits(CALL(name) args);
#define I(name, args) case K_##name: return (unsigned)(CALL(name) args);
	switch (k) {
	V(ByteToDir, (n[0] % 200 - 20, P(0))) V(RotatePointAroundVector, (P(0), P(1), P(2), f[0])) V(RotateAroundDirection, (M(0), f[0]))
	V(vectoangles, (P(0), P(1))) V(AnglesToAxis, (P(0), M(1))) V(AxisClear, (M(0))) V(AxisCopy, (M(0), M(1)))
	V(ProjectPointOnPlane, (P(0), P(1), P(2))) V(MakeNormalVectors, (P(0), P(1), P(2))) V(VectorRotate, (P(0), M(1), P(2)))
	V(AnglesSubtract, (P(0), P(1), P(2))) V(SetPlaneSignbits, (PL(0))) V(ClearBounds, (P(0), P(1))) V(AddPointToBounds, (P(0), P(1), P(2)))
	V(_VectorMA, (P(0), f[0], P(1), P(2))) V(_VectorSubtract, (P(0), P(1), P(2))) V(_VectorAdd, (P(0), P(1), P(2))) V(_VectorCopy, (P(0), P(1)))
	V(_VectorScale, (P(0), f[0], P(1))) V(Vector4Scale, (P(0), f[0], P(1))) V(MatrixMultiply, (M(0), M(1), M(2)))
	V(AngleVectors, (P(3), NUL(0), NUL(1), NUL(2))) V(PerpendicularVector, (P(0), P(1)))
	F(Q_random, ((int *)P(0))) F(Q_crandom, ((int *)P(0))) F(NormalizeColor, (P(0), P(1))) F(Q_rsqrt, (f[0])) F(Q_fabs, (f[0]))
	F(LerpAngle, (f[0], f[1], f[2])) F(AngleSubtract, (f[0], f[1])) F(AngleMod, (f[0])) F(AngleNormalize360, (f[0])) F(AngleNormalize180, (f[0]))
	F(AngleDelta, (f[0], f[1])) F(RadiusFromBounds, (P(0), P(1))) F(VectorNormalize, (P(0))) F(VectorNormalize2, (P(0), P(1))) F(_DotProduct, (P(0), P(1)))
	I(Q_rand, ((int *)P(0))) I(ClampChar, (n[0])) I(ClampShort, (n[0])) I(DirToByte, (NUL(0))) I(ColorBytes3, (f[0], f[1], f[2]))
	I(ColorBytes4, (f[0], f[1], f[2], f[3])) I(PlaneFromPoints, (P(0), P(1), P(2), P(3))) I(BoxOnPlaneSide, (P(0), P(1), PL(2)))
	I(BoundsIntersect, (P(0), P(1), P(2), P(3))) I(BoundsIntersectSphere, (P(0), P(1), P(2), f[0])) I(BoundsIntersectPoint, (P(0), P(1), P(2)))
	I(Q_log2, (n[0])) I(Q_isnan, (f[0]))
	}
	return 0;
}

int qm_run(unsigned seed, int nops, int verbose, char *why, int whylen) {
	int i, j, op; const char *t;
	rs = seed * 0x9E3779B97F4A7C15ull + 0x1234567; for (i = 0; i < 4; i++) rnd();
	if ((t = check_tables())) { snprintf(why, whylen, "the table %s", t); return 1; }
	for (op = 0; op < nops; op++) {
		int k = rn(NK), kind = rn(10), o[4], n[3]; float f[4], before[64]; unsigned r[2];
		for (i = 0; i < 64; i++) before[i] = rf(kind < 8 ? kind : rn(7));
		for (i = 0; i < 4; i++) { f[i] = rf(kind < 8 ? kind : rn(7)); o[i] = rn(4) ? i * 12 : rn(55); }
		if (rn(4) == 0) for (i = 0; i < 3; i++) {	/* of length 1, as most are */
			float *v = before + o[i], l = v[0] * v[0] + v[1] * v[1] + v[2] * v[2]; if (l > 1e-6f && l < 1e12f) { l = (float)sqrt(l); v[0] /= l; v[1] /= l; v[2] /= l; } }
		if (rn(10) == 0) f[1] = f[0] + 360 * (rn(9) - 4);
		n[0] = rn(2) ? (int)rnd() : rn(600) - 300; n[1] = 0; n[2] = rn(8);
		if (k == K_BoxOnPlaneSide) {
			struct cplane_s *p = (struct cplane_s *)(before + o[2]);
			if (rn(3)) { for (i = 0; i < 3; i++) if (before[o[0] + i] > before[o[1] + i]) { float x = before[o[0] + i]; before[o[0] + i] = before[o[1] + i]; before[o[1] + i] = x; } }
			p->type = rn(5); p->signbits = rn(8) ? (p->normal[0] < 0) | (p->normal[1] < 0) << 1 | (p->normal[2] < 0) << 2 : rn(12);
			if (rn(4) == 0) p->dist = p->type < 3 ? before[o[rn(2)] + p->type] : p->dist / 100;
			qm_special[p->type < 3 ? S_AXIAL : S_SLANTED]++; if (p->type > 2 && p->signbits > 7) qm_special[S_BADSIGN]++;
		}
		if (k == K_AngleSubtract) { float d = fabs(f[0] - f[1]); if (!(d <= 368640)) qm_special[S_FAR]++; else if (d > 540) qm_special[S_TURNS]++; }
		if ((k == K_AngleMod || k == K_ColorBytes4) && !(fabs(f[0]) < 8e6)) qm_special[S_NOINT]++;
		if (abs(o[0] - o[1]) < 3) qm_special[S_OVER]++;
		if (k == K_AngleVectors && n[2]) qm_special[S_NULL]++;
		if (verbose > 1) fprintf(stderr, "op %d %s\n", op, names[k]);
		memcpy(block[0], before, sizeof(before)); memcpy(block[1], before, sizeof(before));
		for (i = 0; i < 2; i++) r[i] = call(i, k, o, f, n);
		qm_calls[k]++;
		if (k == K_BoxOnPlaneSide && r[0]) qm_special[r[0] == 1 ? S_FRONT : r[0] == 2 ? S_BEHIND : S_BOTH]++;
		if (k == K_PlaneFromPoints && !r[0]) qm_special[S_NOAREA]++;
		if (r[0] && (k >= K_Q_rand || (r[0] & 0x7f800000) != 0x7f800000)) qm_real[k]++;
		else if (memcmp(block[0], before, sizeof(before))) qm_real[k]++;
		if (k < K_Q_rand && k >= K_Q_random ? !nan_same(r[0], r[1]) : r[0] != r[1]) {
			snprintf(why, whylen, "%s gives %08x, not %08x", names[k], r[1], r[0]); return op + 1; }
		for (j = 0; j < 64; j++) if (!nan_same(bits(block[0][j]), bits(block[1][j]))) {
			snprintf(why, whylen, "%s leaves %08x, not %08x, at %d (%d %d %d %d)", names[k], bits(block[1][j]), bits(block[0][j]), j, o[0], o[1], o[2], o[3]);
			return op + 1; }
	}
	return 0;
}
