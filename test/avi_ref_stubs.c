/* Stubs and the scenario driver for src/client/avi_test.zig: a file system
 * a side that can run out of room, refuse to open and lose the index; an
 * allocator that knows every block; Com_Error as the engine has it (a drop
 * disconnects, which closes the recording: an error in there ends the
 * game); and the random operations both sides run.  Past comparing the two,
 * every finished file is read back as an AVI (the sizes, the index's every
 * entry, the lengths in the headers), and with no recording no file may be
 * open and no block held. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <limits.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include "../code/client/client.h"
#include "../code/client/snd_local.h"

clientStatic_t cls;
refexport_t re;
dma_t dma;
static cvar_t cv_rate, cv_jpeg;
cvar_t *cl_aviFrameRate = &cv_rate, *cl_aviMotionJpeg = &cv_jpeg;

qboolean ref_CL_OpenAVIForWriting(const char *filename);
void ref_CL_TakeVideoFrame(void);
void ref_CL_WriteAVIVideoFrame(const byte *imageBuffer, int size);
void ref_CL_WriteAVIAudioFrame(const byte *pcmBuffer, int size);
qboolean ref_CL_CloseAVI(void);
qboolean ref_CL_VideoRecording(void);
void *ref_avi_data(void);
int ref_avi_data_size(void), ref_avi_buffers_at(void), ref_avi_filesize_at(void);
int *ref_avi_pcm(void);
void *zig_avi_data(void);
int zig_avi_data_size(void);
int *zig_avi_pcm(void);

#define CALL(f, ...) (side ? f(__VA_ARGS__) : ref_##f(__VA_ARGS__))

static int side; /* 0: the C, 1: the Zig */
int avi_stats[16];
static int verbose;
static char bad[256]; /* what no side may do */
#define BAD(...) do { if (!bad[0]) { int n_ = snprintf(bad, sizeof(bad), "%s: ", side ? "Zig" : "C"); snprintf(bad + n_, sizeof(bad) - n_, __VA_ARGS__); } } while (0)

static unsigned long long trace[2];
static void th(const void *p, size_t n) {
	const unsigned char *b = p;
	unsigned long long h = trace[side];
	size_t i;
	for (i = 0; i < n; i++) { h ^= b[i]; h *= 0x100000001b3ULL; }
	trace[side] = h;
}
static const char *marks[] = {
	"must be >= 1", "is not a divisor", "bit/", "overflow -- truncating", "Wrote ", "Com_Error 1 Failed to write",
	"openw failed 0", "openw failed 1", "openr failed", "openr empty", "next file", "sound goes on", "index past the buffer", "read back with sound",
	"read back without sound", "read back jpeg", "read back raw", "long name", "close in the drop", "odd video",
	"odd sound", "write failed in open", "write failed in close", "write failed in a frame", "sound left over",
	"malloc failed 0", "malloc failed 1", "Not enough memory",
};
#define NMARKS ((int)(sizeof(marks) / sizeof(marks[0])))
static int mark_hits[NMARKS];
static void tr(const char *fmt, ...) {
	static char b[9000];
	va_list ap;
	int i;
	va_start(ap, fmt);
	vsnprintf(b, sizeof(b), fmt, ap);
	va_end(ap);
	th(b, strlen(b) + 1);
	if (!side) for (i = 0; i < NMARKS; i++) if (strstr(b, marks[i])) mark_hits[i]++;
	if (verbose >= 3) fprintf(stderr, "  %d: %s\n", side, b);
}

static unsigned rng;
static unsigned rnd(void) { rng = rng * 1103515245u + 12345u; return (rng >> 8) & 0xffffff; }
static int pick(int n) { return n <= 0 ? 0 : (int)(rnd() % (unsigned)n); }

/* ---- what goes wrong in this operation, the same for both ---------------- */
static int fail_write, fail_openw, fail_openr; /* the nth from now, 0: none */
static int fail_malloc, mallocs;
static int writes, openws;
static int initsound;
static const char *doing;

/* ---- the file system ------------------------------------------------------ */
#define NF 8
#define NH 8
typedef struct { char name[5000]; byte *d; int len, cap, used, faked; } vfile_t;
static vfile_t files[2][NF];
static struct { int file, pos, open, wr; } hs[2][NH];
static int newest[2];

static vfile_t *lookup(const char *name) {
	int i;
	for (i = 0; i < NF; i++) if (files[side][i].used && !strcmp(files[side][i].name, name)) return &files[side][i];
	return NULL;
}
static int newhandle(vfile_t *f, int wr) {
	int i;
	for (i = 1; i < NH; i++) if (!hs[side][i].open) {
		hs[side][i].open = 1; hs[side][i].pos = 0; hs[side][i].wr = wr;
		hs[side][i].file = (int)(f - files[side]);
		return i;
	}
	BAD("out of handles");
	return 0;
}
static vfile_t *byhandle(int h) {
	if (h <= 0 || h >= NH || !hs[side][h].open) { BAD("handle %d isn't open", h); return NULL; }
	return &files[side][hs[side][h].file];
}
static int ishandleopen(vfile_t *f) {
	int i;
	for (i = 1; i < NH; i++) if (hs[side][i].open && hs[side][i].file == (int)(f - files[side])) return 1;
	return 0;
}
fileHandle_t FS_FOpenFileWrite(const char *name) {
	vfile_t *f;
	int i;
	openws++;
	tr("FS_FOpenFileWrite %s", name);
	if (fail_openw && openws == fail_openw) { tr("openw failed %d", openws - 1); return 0; }
	f = lookup(name);
	if (!f) {
		/* an old one's place, when all are taken */
		for (i = 0; i < NF && files[side][i].used; i++) ;
		if (i == NF) for (i = 0; i < NF && ishandleopen(&files[side][i]); i++) ;
		f = &files[side][i];
		Q_strncpyz(f->name, name, sizeof(f->name));
		f->used = 1;
	}
	f->len = 0;
	f->faked = 0;
	if (!strstr(name, ".index.dat")) newest[side] = (int)(f - files[side]);
	return newhandle(f, 1);
}
int FS_FOpenFileRead(const char *name, fileHandle_t *h, qboolean unique) {
	vfile_t *f = lookup(name);
	tr("FS_FOpenFileRead %s %d", name, unique);
	if (!f && !fail_openr) BAD("%.60s isn't there", name);
	if (fail_openr == 2 && f) { tr("openr empty"); *h = newhandle(f, 0); return 0; }
	if (fail_openr || !f) { tr("openr failed"); *h = 0; return -1; }
	*h = newhandle(f, 0);
	return f->len;
}
int FS_Write(const void *data, int len, fileHandle_t h) {
	vfile_t *f = byhandle(h);
	int pos;
	writes++;
	tr("FS_Write %d %d", len, h);
	if (!f) return 0;
	if (len < 0) { BAD("writes %d bytes", len); return len; }
	if (len == 0) return 0;
	if (!hs[side][h].wr) BAD("writes a file open to read");
	/* a full disk stays full */
	if (fail_write && writes >= fail_write) { tr("write failed in %s", doing); return 0; }
	th(data, len);
	pos = hs[side][h].pos;
	if (pos + len > f->cap) { f->cap = (pos + len) * 2; f->d = realloc(f->d, f->cap); }
	if (pos > f->len) memset(f->d + f->len, 0, pos - f->len);
	memcpy(f->d + pos, data, len);
	hs[side][h].pos = pos + len;
	if (pos + len > f->len) f->len = pos + len;
	return len;
}
int FS_Read(void *data, int len, fileHandle_t h) {
	vfile_t *f = byhandle(h);
	int n;
	tr("FS_Read %d %d", len, h);
	if (!f) return 0;
	n = f->len - hs[side][h].pos;
	if (n > len) n = len;
	if (n < len) BAD("reads past the index's end");
	memcpy(data, f->d + hs[side][h].pos, n);
	hs[side][h].pos += n;
	if (hs[side][h].pos > 2048) tr("index past the buffer");
	return n;
}
int FS_Seek(fileHandle_t h, long offset, int origin) {
	tr("FS_Seek %d %ld %d", h, offset, origin);
	if (byhandle(h)) hs[side][h].pos = (int)offset;
	return 0;
}
void FS_FCloseFile(fileHandle_t h) {
	tr("FS_FCloseFile %d", h);
	if (byhandle(h)) hs[side][h].open = 0;
}
void FS_HomeRemove(const char *name) {
	vfile_t *f = lookup(name);
	tr("FS_HomeRemove %s", name);
	if (!f) BAD("removes a file that isn't there");
	else if (ishandleopen(f)) BAD("removes an open file");
	else f->used = 0;
}

/* ---- the allocator -------------------------------------------------------- */
#define NB 8
static struct { byte *p; int n; } blocks[2][NB];
static int blockof(const void *p) {
	int i;
	for (i = 0; i < NB; i++) if (p && blocks[side][i].p == p) return i;
	return -1;
}
void *avi_malloc(size_t size) {
	int i;
	tr("malloc %d", (int)size);
	if (++mallocs == fail_malloc) { tr("malloc failed %d", mallocs - 1); return NULL; }
	for (i = 0; i < NB && blocks[side][i].p; i++) ;
	if (i == NB) { BAD("out of blocks"); return calloc(1, size); }
	blocks[side][i].p = calloc(1, size ? size : 1);
	blocks[side][i].n = size;
	return blocks[side][i].p;
}
void avi_free(void *p) {
	int i = blockof(p);
	tr("free %d", i);
	if (i < 0) { BAD("frees what isn't allocated"); return; }
	free(blocks[side][i].p);
	blocks[side][i].p = NULL;
}

/* ---- the engine ----------------------------------------------------------- */
static jmp_buf errjmp;
static int errors;

void QDECL Com_Printf(const char *fmt, ...) {
	static char b[9000];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_Printf %s", b);
}
void QDECL Com_Error(int level, const char *fmt, ...) {
	char b[1024];
	va_list ap;
	va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap);
	tr("Com_Error %d %s", level, b);
	avi_stats[1]++;
	if (errors++) BAD("a recursive error");
	else if (CALL(CL_VideoRecording)) { tr("CL_Disconnect closes"); CALL(CL_CloseAVI); }
	else tr("close in the drop not needed");
	longjmp(errjmp, 1);
}
int Cvar_VariableIntegerValue(const char *name) {
	tr("Cvar_VariableIntegerValue %s", name);
	return initsound;
}

/* the renderer hands the frame back in the buffer it was given */
static byte noise[70000];
static int frame_size, frame_at;
static void rs_take(int w, int h, byte *cb, byte *eb, qboolean jpeg) {
	int c = blockof(cb), e = blockof(eb), n;
	tr("TakeVideoFrame %d %d %d %d %d", w, h, c, e, jpeg);
	if (c < 0 || e < 0 || c == e) { BAD("the renderer got no buffers"); return; }
	n = blocks[side][e].n;
	if (n > frame_size) n = frame_size;
	memcpy(eb, noise + frame_at, n);
	CALL(CL_WriteAVIVideoFrame, eb, n);
}

/* ---- a finished file, read back ------------------------------------------- */
static int get4(const byte *p) { return (int)(p[0] | p[1] << 8 | p[2] << 16 | (unsigned)p[3] << 24); }
static int get2(const byte *p) { return p[0] | p[1] << 8; }
static void readback(void) {
	vfile_t *f = &files[side][newest[side]];
	const byte *d = f->d, *idx;
	int audio, list, movi, i, n, video = 0, biggest = 0;
	int sound = 0, vframes = 0, at;
	if (f->faked) return;
	if (f->len < 224 || memcmp(d, "RIFF", 4) || memcmp(d + 8, "AVI LIST", 8)) { BAD("no AVI"); return; }
	if (get4(d + 4) != f->len - 8) { BAD("RIFF says %d, the file has %d", get4(d + 4), f->len); return; }
	audio = get4(d + 24 + 8 + 24) == 2;
	list = 20 + get4(d + 16);
	if (memcmp(d + list, "LIST", 4) || memcmp(d + list + 8, "movi", 4)) { BAD("no movi"); return; }
	movi = get4(d + list + 4);
	idx = d + list + 8 + movi;
	if (idx + 8 > d + f->len || memcmp(idx, "idx1", 4)) { BAD("no index after movi"); return; }
	n = get4(idx + 4) / 16;
	if (idx + 8 + n * 16 != d + f->len) { BAD("the index has another length"); return; }
	at = 4;
	for (i = 0; i < n; i++) {
		const byte *e = idx + 8 + i * 16, *k = d + list + 8 + get4(e + 8);
		int len = get4(e + 12);
		if (get4(e + 8) != at) { BAD("entry %d is at %d, not %d", i, get4(e + 8), at); return; }
		if (memcmp(e, k, 4) || get4(k + 4) != len) { BAD("entry %d isn't the chunk's", i); return; }
		at += 8 + ((len + 1) & ~1);
		if (!memcmp(e, "00dc", 4)) { video++; if (len > biggest) biggest = len; if (get4(e + 4) != 16) BAD("no keyframe"); }
		else { sound += len; if (len & 1) tr("odd sound"); }
	}
	if (at != movi) { BAD("movi says %d, its chunks %d", movi, at); return; }
	/* avih at 24, the video's strh at 100 */
	vframes = get4(d + 24 + 8 + 16);
	if (memcmp(d + 24, "avih", 4) || vframes != video) { BAD("avih says %d frames of %d", vframes, video); return; }
	if (get4(d + 24 + 8 + 28) != biggest) { BAD("the largest frame is %d, not %d", biggest, get4(d + 24 + 8 + 28)); return; }
	if (memcmp(d + 100, "strh", 4) || memcmp(d + 108, "vids", 4) || get4(d + 108 + 32) != video) { BAD("the video's strh"); return; }
	if (audio) {
		const byte *a = d + 96 + get4(d + 92); /* past the video's LIST */
		if (memcmp(a, "LIST", 4) || memcmp(a + 12, "strh", 4) || memcmp(a + 20, "auds", 4)) { BAD("no sound's strh"); return; }
		if (get4(a + 20 + 32) != sound / 4) { BAD("the sound is %d samples, its header says %d", sound / 4, get4(a + 20 + 32)); return; }
		if (get2(a + 76 + 8 + 2) != 2) { BAD("the sound's strf"); return; }
	} else if (sound) BAD("sound without its stream");
	tr("read back with%s sound", audio ? "" : "out");
	tr("read back %s", memcmp(d + 112, "MJPG", 4) ? "raw" : "jpeg");
	if (!side) avi_stats[3]++;
}

/* ---- the operations ------------------------------------------------------- */
enum { OP_OPEN, OP_CLOSE, OP_TAKE, OP_VIDEO, OP_SOUND, OP_RECORDING, OP_LIMIT };
static char op_name[700];
static int op_size, op_at;

static int run_op(int op) {
	byte *data = side ? zig_avi_data() : ref_avi_data();
	int *size = (int *)(data + ref_avi_filesize_at());
	int *pcm = side ? zig_avi_pcm() : ref_avi_pcm();
	int r = 0;
	writes = openws = errors = mallocs = 0;
	if (setjmp(errjmp)) { if (CALL(CL_VideoRecording)) BAD("still recording after a failed write"); return -1; }
	switch (op) {
	case OP_OPEN:
		doing = "open";
		if (!CALL(CL_VideoRecording) && *pcm) tr("sound left over");
		r = CALL(CL_OpenAVIForWriting, op_name);
		if (r && strlen(op_name) > 70) tr("long name");
		if (r && *pcm) BAD("begins with %d bytes of old sound", *pcm);
		break;
	case OP_CLOSE:
		doing = "close";
		r = CALL(CL_CloseAVI);
		if (r) readback();
		break;
	case OP_TAKE: doing = "a frame"; CALL(CL_TakeVideoFrame); break;
	case OP_VIDEO:
		doing = "a frame";
		if (op_size & 1 && CALL(CL_VideoRecording)) tr("odd video");
		CALL(CL_WriteAVIVideoFrame, noise + op_at, op_size);
		break;
	case OP_SOUND: doing = "a frame"; CALL(CL_WriteAVIAudioFrame, noise + op_at, op_size); break;
	case OP_RECORDING: r = CALL(CL_VideoRecording); break;
	case OP_LIMIT: /* as if it were about 2 GB already */
		if (!CALL(CL_VideoRecording)) break;
		files[side][newest[side]].faked = 1;
		*size = INT_MAX - op_size;
		doing = "a frame";
		{
			int before = openws, kept = *pcm;
			if (op_at & 1) CALL(CL_WriteAVIVideoFrame, noise, 100);
			else CALL(CL_WriteAVIAudioFrame, noise, 100);
			if (openws > before) {
				tr("next file");
				if (*pcm != kept) BAD("the next file begins with %d bytes of sound, not %d", *pcm, kept);
				if (kept) tr("sound goes on");
			}
		}
		break;
	}
	return r;
}

static int differs(char *why, int whylen) {
	int at = ref_avi_buffers_at(), i;
	byte *z = zig_avi_data(), *r = ref_avi_data();
	if (trace[0] != trace[1]) { snprintf(why, whylen, "the calls differ"); return 1; }
	if (CL_VideoRecording() != ref_CL_VideoRecording()) { snprintf(why, whylen, "only one is recording"); return 1; }
	/* given up or closed, the state is only cleared by the next open */
	if (CL_VideoRecording() && memcmp(z, r, at)) {
		for (i = 0; z[i] == r[i]; i++) ;
		snprintf(why, whylen, "the recording's state differs at byte %d", i);
		return 1;
	}
	for (i = 0; i < 2; i++) {
		int b[2];
		for (side = 0; side < 2; side++) b[side] = blockof(((void **)((side ? z : r) + at))[i]);
		if (b[0] != b[1]) { snprintf(why, whylen, "buffer %d is block %d and %d", i, b[0], b[1]); return 1; }
	}
	if (*zig_avi_pcm() != *ref_avi_pcm()) { snprintf(why, whylen, "the sound kept differs"); return 1; }
	return 0;
}
static int samefiles(char *why, int whylen) {
	int i;
	for (i = 0; i < NF; i++) {
		vfile_t *a = &files[0][i], *b = &files[1][i];
		if (a->used != b->used || (a->used && (strcmp(a->name, b->name) || a->len != b->len || (a->len && memcmp(a->d, b->d, a->len))))) {
			snprintf(why, whylen, "file %d (%.60s) differs", i, a->name);
			return 0;
		}
	}
	return 1;
}

static void reset(void) {
	int i;
	for (side = 0; side < 2; side++) {
		for (i = 0; i < NF; i++) files[side][i].used = files[side][i].len = 0;
		for (i = 0; i < NB; i++) { free(blocks[side][i].p); blocks[side][i].p = NULL; }
		memset(hs[side], 0, sizeof(hs[side]));
	}
	memset(zig_avi_data(), 0, zig_avi_data_size());
	memset(ref_avi_data(), 0, ref_avi_data_size());
	*zig_avi_pcm() = *ref_avi_pcm() = 0;
	trace[0] = trace[1] = 0;
	bad[0] = 0;
}

int avi_run(unsigned seed, int nops, int verb, char *why, int whylen) {
	static const int rates[] = { 22050, 44100, 48000, 11025, 8000, 0 };
	static const int fps[] = { 25, 30, 60, 24, 125, 1, 3, 50, 1000, 44100 };
	int o, i, calm;
	verbose = verb;
	rng = seed;
	if (zig_avi_data_size() != ref_avi_data_size()) { snprintf(why, whylen, "the state's sizes differ"); return 1; }
	for (i = 0; i < (int)sizeof(noise); i++) noise[i] = (byte)rnd();
	reset();
	re.TakeVideoFrame = rs_take;
	calm = pick(2); /* long recordings where nothing goes wrong */
	for (o = 0; o < nops; o++) {
		int k = pick(calm ? 400 : 100), op, r[2];
		op = k < 8 ? OP_OPEN : k < 11 ? OP_CLOSE : k < 13 ? OP_LIMIT : k < 16 ? OP_RECORDING : k % 3 == 0 ? OP_TAKE : k % 3 == 1 ? OP_VIDEO : OP_SOUND;
		if (o == nops - 1) op = OP_CLOSE;
		fail_write = !pick(calm ? 3000 : 60) ? 1 + pick(6) : 0;
		if (!calm && op <= OP_CLOSE && !pick(4)) fail_write = 1 + pick(6);
		fail_openw = !pick(8) ? 1 + pick(2) : 0;
		fail_malloc = !pick(12) ? 1 + pick(2) : 0;
		fail_openr = !pick(10) ? 1 + pick(2) : 0; /* 2: it's there, but empty */
		frame_size = pick(9000);
		frame_at = pick(60000);
		op_size = op == OP_LIMIT ? pick(3) ? pick(400) : pick(20000) : pick(5) ? pick(2000) : op == OP_VIDEO ? pick(9000) : pick(50000);
		if (op == OP_SOUND && pick(4)) op_size &= ~3;
		if (op == OP_SOUND && !pick(8)) op_size = 44100 - *ref_avi_pcm(); /* the capture buffer just full */
		op_at = pick(15000);
		if (op == OP_OPEN) {
			/* what the recording is made from; a change during one mustn't matter */
			cls.glconfig.vidWidth = pick(10) ? 1 + pick(80) : 1920;
			cls.glconfig.vidHeight = pick(10) ? 1 + pick(60) : 1080;
			cv_rate.integer = pick(12) ? fps[pick(10)] : pick(3) - 2;
			cv_jpeg.integer = pick(3);
			initsound = !!pick(6);
			dma.speed = rates[pick(6)];
			dma.channels = pick(8) ? 2 : pick(3);
			dma.samplebits = pick(8) ? 16 : 8 * pick(5);
			i = pick(3) ? pick(12) : 40 + pick(600);
			strcpy(op_name, "videos/");
			memset(op_name + 7, 'a' + pick(3), i);
			strcpy(op_name + 7 + i, ".avi");
		}
		if (verbose >= 2) fprintf(stderr, "op %d: %d size %d\n", o, op, op_size);
		for (side = 0; side < 2; side++) {
			r[side] = run_op(op);
			if (!CALL(CL_VideoRecording)) {
				for (i = 0; i < NB; i++) if (blocks[side][i].p) BAD("leaks a block of %d", blocks[side][i].n);
				for (i = 1; i < NH; i++) if (hs[side][i].open) BAD("leaves %.60s open", files[side][hs[side][i].file].name);
			}
			if (bad[0]) { snprintf(why, whylen, "%s", bad); return o + 1; }
		}
		avi_stats[0]++;
		if (op == OP_VIDEO || op == OP_TAKE) avi_stats[2]++;
		if (op == OP_SOUND) avi_stats[4]++;
		if (r[0] != r[1]) { snprintf(why, whylen, "returned %d and %d", r[0], r[1]); return o + 1; }
		if (differs(why, whylen)) return o + 1;
		if ((op == OP_CLOSE || r[0] < 0) && !samefiles(why, whylen)) return o + 1;
	}
	return samefiles(why, whylen) ? 0 : nops;
}

const char *avi_unmarked(void) {
	static char b[4096];
	int i;
	b[0] = 0;
	for (i = 0; i < NMARKS; i++) if (!mark_hits[i]) {
		if (b[0]) Q_strcat(b, sizeof(b), "\", \"");
		Q_strcat(b, sizeof(b), marks[i]);
	}
	return b[0] ? b : NULL;
}
