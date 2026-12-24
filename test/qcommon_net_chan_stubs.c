/* The engine around the network channel (src/qcommon/net_chan_test.zig): the
 * socket, the packet delay, cvars and the VMs' memory, which answer at random
 * but the same for both sides and note every call.  Side 0 is the C (ref_*),
 * side 1 the Zig.  MSG_* and the Huffman coding are the engine's own
 * (src/net/msg.zig).  What each side sends is caught, and given back to its
 * own channels: in order, again, out of order, cut short, damaged, or made
 * up to be hostile. */
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include <setjmp.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

void NET_SendLoopPacket(netsrc_t sock, int length, const void *data, netadr_t to);
#define APIS(X) \
	X(void, Netchan_Init, (int)) X(void, Netchan_Setup, (netsrc_t, netchan_t *, netadr_t, int)) \
	X(void, Netchan_TransmitNextFragment, (netchan_t *)) X(void, Netchan_Transmit, (netchan_t *, int, const byte *)) \
	X(qboolean, Netchan_Process, (netchan_t *, msg_t *)) X(qboolean, NET_CompareBaseAdr, (netadr_t, netadr_t)) \
	X(const char *, NET_AdrToString, (netadr_t)) X(qboolean, NET_CompareAdr, (netadr_t, netadr_t)) \
	X(qboolean, NET_IsLocalAddress, (netadr_t)) X(qboolean, NET_GetLoopPacket, (netsrc_t, netadr_t *, msg_t *)) \
	X(void, NET_SendLoopPacket, (netsrc_t, int, const void *, netadr_t)) X(void, NET_FlushPacketQueue, (void)) \
	X(void, NET_VMSendPacket, (intptr_t *)) X(void, NET_SendPacket, (netsrc_t, int, const void *, netadr_t)) \
	X(void, NET_OutOfBandData, (netsrc_t, netadr_t, byte *, int)) X(qboolean, NET_StringToAdr, (const char *, netadr_t *))
#define DECL(r, n, a) r ref_##n a;
APIS(DECL)
void QDECL ref_NET_OutOfBandPrint(netsrc_t sock, netadr_t adr, const char *format, ...);
#define FIELD(r, n, a) r (*n) a;
typedef struct { APIS(FIELD) void (QDECL *OOBPrint)(netsrc_t, netadr_t, const char *, ...); } api_t;
#define REFI(r, n, a) ref_##n,
#define ZIGI(r, n, a) n,
static const api_t apis[2] = { { APIS(REFI) ref_NET_OutOfBandPrint }, { APIS(ZIGI) NET_OutOfBandPrint } };
void ref_net_chan_reset(void); void net_chan_zig_reset(void);
const unsigned char *ref_net_chan_loop(int sock, int slot, int *get, int *send, int *len);
const unsigned char *net_chan_zig_loop(int sock, int slot, int *get, int *send, int *len);

static int side, verbose;
#define A (&apis[side])
int nc_stats[64];
static const char *stat_names[64] = { "operations", "sent whole", "fragment sent", "last fragment of 0 bytes", "fragments sent to the end",
	"out of order", "dropped packets", "fragment missed", "fragment length below 0", "fragment past the packet", "fragments past the buffer",
	"message past msg (by the sequence number only)", "message put together", "packet read", "showpackets", "loopback: too long to send",
	"loopback: too long to read", "loopback: ring overrun", "loopback read", "address: loopback", "address: bot", "address: ip", "address: bad",
	"bad address type", "packet delayed (client)", "packet delayed (server)", "packet to the socket", "packet to a bot or nowhere",
	"out-of-band data", "out-of-band data too long", "VM packet", "VM packet refused", "address: localhost", "address with a port",
	"address unresolved", "address 255.255.255.255", "message sent and read whole", "Netchan_Transmit refused", "fragment past msg exactly",
	"out-of-band print", "round trip of fragments", "round trip of a whole number of fragments", "round trip of 16381-16384",
	"message past msg (directed)", "fragments to the end of the buffer",
	"fragments out of order", "finished after a later message", "lost to a later message", "after a stray fragment", 0 };
const char *nc_stat_name(int i) { return i < 64 ? stat_names[i] : 0; }
#define HIT(i) do { if (!side) nc_stats[i]++; } while (0)

static unsigned long long rs;
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return n > 0 ? (int)(rnd() % (unsigned)n) : 0; }
static void seed(unsigned s) { int i; rs = s * 0x9E3779B97F4A7C15ull + 0x1234567; for (i = 0; i < 4; i++) rnd(); }

static unsigned long long hash[2];
static jmp_buf jb;
static char errtext[2][256], bad[2][256];
static void th(const void *p, size_t n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
static void note(const char *what) {
	th(what, strlen(what) + 1);
	if (verbose > 2) fprintf(stderr, "  %d %016llx %.200s%s", side, hash[side], what, strchr(what, '\n') ? "" : "\n");
}
static void notef(const char *fmt, ...) { static char b[40000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); note(b); }
/* an address by its fields: its padding is nobody's */
static void tha(const netadr_t *a) { th(&a->type, 4); th(a->ip, 4); th(&a->port, 2); }
static void boom(const char *s) { Q_strncpyz(errtext[side], s, sizeof(errtext[0])); longjmp(jb, 1); }
static void bads(const char *s) { if (!bad[side][0]) Q_strncpyz(bad[side], s, sizeof(bad[0])); }

static void seen(const char *f) {
	static const struct { const char *s; int i; } t[] = {
		{ "Out of order packet", 5 }, { "Dropped %i packets", 6 }, { "Dropped a message fragment", 7 }, { "illegal fragment length", -1 },
		{ "> msg->maxsize", 11 }, { " recv ", 14 }, { " send ", 14 }, { "dropped a packet of", 15 }, { "Oversize packet from loopback", 16 },
		{ "bad address type", 23 } };
	int i;
	for (i = 0; i < (int)(sizeof(t) / sizeof(t[0])); i++) if (t[i].i >= 0 && strstr(f, t[i].s)) HIT(t[i].i);
}
#define FMT(b) char b[40000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap)
void QDECL Com_Printf(const char *fmt, ...) { FMT(b); seen(fmt); notef("print %s", b); }
void QDECL Com_DPrintf(const char *fmt, ...) { FMT(b); notef("dprint %s", b); }
void QDECL Com_Error(int code, const char *fmt, ...) {
	FMT(b);
	if (strstr(b, "Netchan_Transmit: length")) HIT(37);
	if (strstr(b, "NET_OutOfBandData: length")) HIT(29);
	if (strstr(b, "NET_SENDPACKET: bad")) HIT(31);
	note("ERROR"); th(&code, 4); note(b); boom(b); abort();
}

/* ---- cvars: one table, as the engine's ----------------------------------- */
static cvar_t cvars[16]; static char cvnames[16][32]; static int ncvars;
cvar_t *Cvar_Get(const char *name, const char *value, int flags) {
	int i;
	notef("cvar %s %s %d", name, value, flags);
	for (i = 0; i < ncvars; i++) if (!strcmp(cvnames[i], name)) return &cvars[i];
	Q_strncpyz(cvnames[ncvars], name, 32); cvars[ncvars].name = cvnames[ncvars]; cvars[ncvars].integer = atoi(value);
	return &cvars[ncvars++];
}
static cvar_t cld, clj, svd, svj, shownet;
cvar_t *cl_shownet = &shownet;
cvar_t *cl_packetdelay = &cld, *cl_packetjitter = &clj, *sv_packetdelay = &svd, *sv_packetjitter = &svj;
static cvar_t *cvar(const char *name) { int i; for (i = 0; i < ncvars; i++) if (!strcmp(cvnames[i], name)) return &cvars[i]; return NULL; }

/* ---- what is sent: caught, for each side ---------------------------------- */
#define NPK 96
#define PKMAX 40000
static struct { int len; netadr_t to; int sock; byte data[PKMAX]; } pk[2][NPK];
static int npk[2];
static void caught(const char *how, int length, const void *data, netadr_t to, int sock) {
	notef("%s %d to %d %d.%d.%d.%d:%d", how, length, to.type, to.ip[0], to.ip[1], to.ip[2], to.ip[3], to.port);
	if (length < 0 || PKMAX < length) { bads("sent a packet of a length past belief"); return; }
	th(data, length);
	if (npk[side] < NPK) { int n = npk[side]++; pk[side][n].len = length; pk[side][n].to = to; pk[side][n].sock = sock; memcpy(pk[side][n].data, data, length); }
}
static int cur_sock;
void Sys_SendPacket(int length, const void *data, netadr_t to) { HIT(26); caught("sys", length, data, to, cur_sock); }
void NetSim_Queue(int length, const void *data, const netadr_t *to, int delayMs, int jitterMs) {
	HIT(cur_sock == NS_CLIENT ? 24 : 25); notef("delay %d %d", delayMs, jitterMs); caught("queue", length, data, *to, cur_sock);
}
void NetSim_Flush(void) { note("flush"); }
int NetSim_Hold(int length, const void *data, const netadr_t *to) { return 0; }
qboolean Sys_StringToAdr(const char *s, netadr_t *a) {
	int b[4];
	notef("resolve %s", s);
	memset(a, 0, sizeof(*a));
	if (!strcmp(s, "host")) { a->type = NA_IP; a->ip[0] = 10; a->ip[3] = 1; return qtrue; }
	if (sscanf(s, "%d.%d.%d.%d", &b[0], &b[1], &b[2], &b[3]) == 4) {
		int i; a->type = NA_IP; for (i = 0; i < 4; i++) a->ip[i] = (byte)b[i]; return qtrue;
	}
	return qfalse;
}

/* ---- the VMs' memory ------------------------------------------------------- */
static byte vmmem[2][4096];
static const char *vmstrings[] = { "1.2.3.4:27961", "localhost", "bad", "host", "255.255.255.255:5" };
void *VM_ArgBlock(intptr_t call, intptr_t addr, intptr_t len) {
	notef("vm block %d %d %d", (int)call, (int)addr, (int)len);
	if (addr < 0 || len < 0 || (intptr_t)sizeof(vmmem[0]) < addr + len) Com_Error(ERR_DROP, "VM block out of range");
	return vmmem[side] + addr;
}
char *VM_ArgString(intptr_t call, intptr_t addr) {
	notef("vm string %d %d", (int)call, (int)addr);
	return (char *)vmstrings[(unsigned)addr % 5];
}

/* ---- the channels ------------------------------------------------------- */
#define NCH 4
static netchan_t chans[2][NCH];
#define MSGMAX (MAX_MSGLEN + 4)
static byte msgbuf[2][MSGMAX + 64];
static byte payload[MAX_MSGLEN + 16];
static int pick_len(void) {
	static const int l[] = { 0, 1, 1299, 1300, 1301, 2599, 2600, 2601, 15600, 16384, 16385, -1, 3900, 1298 };
	return rn(3) ? rn(3) ? rn(1400) : rn(MAX_MSGLEN + 1) : l[rn(14)];
}
static netadr_t pick_adr(void) {
	netadr_t a; static const byte ips[][4] = { { 1, 2, 3, 4 }, { 1, 2, 3, 5 }, { 10, 0, 0, 1 }, { 255, 255, 255, 255 } };
	memset(&a, 0, sizeof(a));
	a.type = rn(8) ? NA_IP : rn(6);
	memcpy(a.ip, ips[rn(4)], 4);
	a.port = rn(3) ? 27960 : rn(65536);
	return a;
}
/* a msg for a packet, as the socket gives it: cut to maxsize; after maxsize,
 * a mark that must stay */
static void make_msg(msg_t *m, const byte *data, int len, int maxsize) {
	memset(m, 0, sizeof(*m));
	memset(msgbuf[side], 0xab, sizeof(msgbuf[0]));
	if (MSGMAX < maxsize) maxsize = MSGMAX;
	if (maxsize < len) len = maxsize;
	memcpy(msgbuf[side], data, len);
	m->data = msgbuf[side]; m->maxsize = maxsize; m->cursize = len;
}
static void check_msg(const msg_t *m) {
	int i;
	for (i = m->maxsize; i < (int)sizeof(msgbuf[0]); i++) if (msgbuf[side][i] != 0xab) { bads("wrote past msg->maxsize"); break; }
}
static void note_msg(const char *what, int r, const msg_t *m) {
	notef("%s %d cursize %d readcount %d bit %d", what, r, m->cursize, m->readcount, m->bit);
	if (r && 0 <= m->cursize && m->cursize <= m->maxsize) th(m->data, m->cursize);
}
static int pick_max(int len) {
	switch (rn(8)) {
	case 0: return len + 4 + rn(3) - 1;
	case 1: return 1 + rn(MAX_MSGLEN);
	case 2: return len;
	default: return MAX_MSGLEN;
	}
}
static void process(netchan_t *ch, const byte *data, int len, int maxsize) {
	msg_t m; int r;
	make_msg(&m, data, len, maxsize);
	r = A->Netchan_Process(ch, &m);
	if (r) HIT(13);
	note_msg("process", r, &m); notef("dropped %d", ch->dropped);
	check_msg(&m);
}

/* ---- the operations ------------------------------------------------------- */
static void op_send_and_read(void) {	/* end to end: a message, in fragments, read whole at the other end */
	int a = rn(NCH), b = (a + 1 + rn(NCH - 1)) % NCH, len = pick_len(), i, first = npk[side], n = 0, clean;
	netchan_t *s = &chans[side][a], *r = &chans[side][b];
	if (len < 0) len = 0; if (MAX_MSGLEN < len) len = MAX_MSGLEN;
	for (i = 0; i < len; i++) payload[i] = (byte)rnd();
	r->sock = s->sock ^ 1;
	s->remoteAddress.type = NA_IP;
	cur_sock = s->sock;
	/* the one before goes out first, as the engine sends it */
	while (s->unsentFragments && n++ < 20) A->Netchan_TransmitNextFragment(s);
	if (NPK - 30 < npk[side]) npk[side] = 0;	/* room for all of it */
	/* not put together with what the receiver has of another of the same number */
	clean = r->fragmentSequence < s->outgoingSequence || 32 <= r->fragmentSequence - s->outgoingSequence || (r->fragmentSequence == s->outgoingSequence && r->fragmentsHere == 0);
	first = npk[side]; n = 0;
	A->Netchan_Transmit(s, len, payload);
	while (s->unsentFragments && n++ < 20) A->Netchan_TransmitNextFragment(s);
	if (n) HIT(4);
	for (i = first; i < npk[side]; i++) {
		msg_t m; int rr;
		make_msg(&m, pk[side][i].data, pk[side][i].len, rn(2) ? MAX_MSGLEN : MSGMAX);
		rr = A->Netchan_Process(r, &m);
		note_msg("read", rr, &m);
		check_msg(&m);
		if (rr && clean) {
			if (m.cursize - m.readcount != len || memcmp(m.data + m.readcount, payload, len)) {
				char t[200]; snprintf(t, sizeof(t), "the message read isn't the one sent: %d read, %d sent, packet %d of %d..%d, chan %d->%d", m.cursize - m.readcount, len, i, first, npk[side], a, b); bads(t); }
			else {
				HIT(36);
				if (1300 <= len) HIT(40);
				if (1300 <= len && len % 1300 == 0) HIT(41);
				if (16381 <= len) HIT(42);
			}
		}
	}
	npk[side] = first;
}
static void op_deliver(void) {
	int i, len, j = rn(NCH);
	byte d[PKMAX];
	if (!npk[side]) return;
	i = rn(npk[side]);
	len = pk[side][i].len;
	memcpy(d, pk[side][i].data, len);
	switch (rn(6)) {
	case 0: if (4 < len) d[4 + rn(len - 4)] ^= 1 << rn(8); break;
	case 1: len = rn(len + 1); break;
	default: break;
	}
	process(&chans[side][j], d, len, pick_max(len));
	if (rn(3) == 0) npk[side] = 0;
}
static void op_hostile(void) {	/* a header made up */
	byte d[1500]; msg_t m; netchan_t *ch = &chans[side][rn(NCH)];
	int seq, start, flen, len = 0, body = rn(1450), i;
	static const int lens[] = { 0, 1300, 1299, 1301, -1, 32767, -32768, 16384, 16380, 100 };
	seq = rn(3) ? ch->incomingSequence + 1 + rn(3) - 1 : (int)rnd();
	if (rn(4)) seq |= 1u << 31;
	start = rn(3) ? 1300 * rn(13) : lens[rn(10)];
	flen = rn(2) ? lens[rn(10)] : body - rn(3);
	MSG_InitOOB(&m, d, sizeof(d));
	MSG_WriteLong(&m, seq);
	if (ch->sock == NS_SERVER) MSG_WriteShort(&m, rn(65536));
	if (rn(8)) { MSG_WriteShort(&m, start); if (rn(8)) MSG_WriteShort(&m, flen); }
	for (i = 0; i < body && m.cursize < (int)sizeof(d); i++) MSG_WriteByte(&m, rnd());
	len = m.cursize;
	if (flen < 0) HIT(8);
	{	/* what the channel will see, for the stats */
		int max = pick_max(ch->fragmentLength + (flen > 0 ? flen : 0)), cut = len < max ? len : max, sq = seq & ~(1u << 31);
		int hdr = 4 + (ch->sock == NS_SERVER ? 2 : 0) + 4;
		if ((seq & (1u << 31)) && ch->incomingSequence < sq && ch->fragmentSequence <= sq && 0 <= start && start % 1300 == 0 && 0 <= flen && cut < hdr + flen && hdr <= cut) HIT(9);
		process(ch, d, len, max);
	}
}
/* a message in fragments and a small one after it, which come in any order and
 * some twice: each is read once and whole; the first is lost when the small one
 * is there before the rest of it, unless the channel finishes late ones */
static void op_shuffle(void) {
	int a = rn(NCH), b = (a + 1 + rn(NCH - 1)) % NCH, len = 1300 + rn(MAX_MSGLEN - 1300 + 1), i, n = 0, first, order[64], k, frags, seen = 0, late = rn(2);
	int big = 0, small = 0, smallat = -1, before = 0, done = 0, inorder = 1, want, seq;
	netchan_t *s = &chans[side][a], *r = &chans[side][b];
	netadr_t to = pick_adr();
	to.type = NA_IP;
	if (rn(4) == 0) len = 1300 * (1 + rn(12));
	for (i = 0; i < len; i++) payload[i] = (byte)rnd();
	A->Netchan_Setup(NS_SERVER, s, to, 1); A->Netchan_Setup(NS_CLIENT, r, to, 1);
	r->lateFragments = late;
	if (rn(4) == 0) { r->fragmentSequence = 40 + rn(1000); r->fragmentsHere = 1 + rn(4); HIT(48); }	/* a stray one far ahead */
	cur_sock = s->sock;
	if (NPK - 30 < npk[side]) npk[side] = 0;
	first = npk[side];
	seq = s->outgoingSequence;
	A->Netchan_Transmit(s, len, payload);
	while (s->unsentFragments && n++ < 20) A->Netchan_TransmitNextFragment(s);
	frags = npk[side] - first;
	A->Netchan_Transmit(s, 10, (const byte *)"smallsmall");
	n = frags + 1;
	for (i = 0; i < n; i++) order[i] = i;
	for (i = n - 1; 0 < i; i--) { int j = rn(i + 1), t = order[i]; order[i] = order[j]; order[j] = t; }
	if (rn(2)) {	/* the small one last, or near it */
		for (i = 0; order[i] != frags; i++) ;
		k = n - 1 - rn(2); order[i] = order[k]; order[k] = frags;
	}
	for (i = 0; i < n; i++) {
		int twice = rn(4) == 0;
		if (order[i] == frags) { smallat = i; before = seen; } else { if (order[i] != seen) inorder = 0; seen++; }
		if (seen == frags && order[i] != frags) done = i;
		do {
			msg_t m; int rr, l;
			make_msg(&m, pk[side][first + order[i]].data, pk[side][first + order[i]].len, MSGMAX);
			rr = A->Netchan_Process(r, &m);
			note_msg("shuffled", rr, &m); check_msg(&m);
			if (!rr) continue;
			l = m.cursize - m.readcount;
			if (order[i] == frags) { small++; if (l != 10 || memcmp(m.data + m.readcount, "smallsmall", 10)) bads("the small message isn't the one sent"); }
			else {
				big++;
				if (l != len || memcmp(m.data + m.readcount, payload, len)) bads("the message put together isn't the one sent");
				if (LittleLong(*(int *)m.data) != seq) bads("the message put together has another number");
			}
		} while (twice--);
	}
	want = done < smallat || (late && before);
	if (small != 1) bads("the small message wasn't read once");
	if (big != want) bads("the message in fragments was lost, or read again");
	if (r->incomingSequence != seq + 1) bads("the channel isn't at the last message");
	if (!inorder && big) HIT(45);
	if (big && smallat < done) HIT(46);
	if (!big) HIT(47);
	npk[side] = first;
}
/* a whole message of fragments, made up: to the end of the fragment buffer,
 * past it, and to the end of msg and past it */
static void op_big(void) {
	static const int lasts[] = { 0, 700, 783, 784, 785, 1300, 1299 };
	netchan_t *ch = &chans[side][rn(NCH)];
	int seq = ch->incomingSequence + 1, k, n = 12, last = lasts[rn(7)], total, max, r = 0, eff = 0;
	byte d[1500]; msg_t m;
	int clean = ch->fragmentSequence < seq || 32 <= ch->fragmentSequence - seq || (ch->fragmentSequence == seq && ch->fragmentsHere == 0);
	if (rn(4) == 0) n = rn(12);
	total = n * 1300 + last;
	switch (rn(3)) { case 0: max = total + 3; break; case 1: max = total + 4; break; default: max = MSGMAX; }
	for (k = 0; k <= n; k++) {
		int flen = k < n ? 1300 : last, i, mx = k < n ? MSGMAX : max;
		MSG_InitOOB(&m, d, sizeof(d));
		MSG_WriteLong(&m, seq | (1u << 31));
		if (ch->sock == NS_SERVER) MSG_WriteShort(&m, rn(65536));
		MSG_WriteShort(&m, k * 1300); MSG_WriteShort(&m, flen);
		for (i = 0; i < flen; i++) MSG_WriteByte(&m, rnd());
		{ msg_t mm; int len = m.cursize; byte copy[1500]; memcpy(copy, d, len);
			eff = mx < len ? len : mx;
			if (MSGMAX < eff) eff = MSGMAX;
			make_msg(&mm, copy, len, eff);
			r = A->Netchan_Process(ch, &mm);
			note_msg("big", r, &mm); check_msg(&mm);
			if (k == n && r && mm.cursize != total + 4) bads("the message put together is the wrong length"); }
	}
	if (MAX_MSGLEN < total) { HIT(10); if (r) bads("took fragments past the buffer"); }
	else if (total == MAX_MSGLEN) HIT(44);
	if (total <= MAX_MSGLEN && last < 1300 && eff == total + 3) { HIT(38); HIT(43); if (r) bads("took a message past msg"); }
	if (clean && total <= MAX_MSGLEN && last < 1300 && total + 4 <= eff && !r) bads("a whole message wasn't read");
	if (r) HIT(12);
}
static void op_adr(void) {
	netadr_t a = pick_adr(), b = rn(3) ? a : pick_adr();
	if (rn(3) == 0) b.port ^= 1;
	notef("base %d full %d local %d", A->NET_CompareBaseAdr(a, b), A->NET_CompareAdr(a, b), A->NET_IsLocalAddress(a));
	note(A->NET_AdrToString(a));
	HIT(a.type == NA_LOOPBACK ? 19 : a.type == NA_BOT ? 20 : a.type == NA_IP ? 21 : 22);
}
static void op_loop(void) {
	int s = rn(2), i, n;
	switch (rn(3)) {
	case 0: case 1: {
		static const int l[] = { 0, 4, 1400, 1401, 16384, 16385, -1, 9000 };
		int len = rn(2) ? rn(1500) : l[rn(8)];
		for (i = 0; i < 16; i++) payload[i] = (byte)rnd();
		n = rn(3) ? 1 : 18;
		if (n == 18) HIT(17);
		for (i = 0; i < n; i++) A->NET_SendLoopPacket(s, len, payload, pick_adr());
		break; }
	default:
		n = 1 + rn(20);
		for (i = 0; i < n; i++) {
			msg_t m; netadr_t from; int r, max = rn(4) ? MAX_MSGLEN : 1 + rn(3000);
			make_msg(&m, (const byte *)"", 0, max);
			memset(&from, 0x5a, sizeof(from));
			r = A->NET_GetLoopPacket(s, &from, &m);
			note_msg("loop", r, &m); tha(&from); check_msg(&m);
			if (!r) break;
			HIT(18);
		}
	}
}
static void op_send(void) {
	netadr_t a = pick_adr(); int len = rn(1500), sock = rn(2);
	cld.integer = rn(3) == 0; clj.integer = rn(4) == 0; svd.integer = rn(3) == 0; svj.integer = rn(4) == 0;
	memset(payload, rn(2) ? 0xff : 0x01, 8);
	cur_sock = sock;
	if (a.type == NA_BOT || a.type == NA_BAD) HIT(27);
	switch (rn(4)) {
	case 0: A->NET_SendPacket(sock, len < 4 ? 4 : len, payload, a); break;
	case 1: { char s[20000]; int l = rn(3) ? rn(200) : 16370 + rn(30); memset(s, 'p', l); s[l] = 0; A->OOBPrint(sock, a, "%s %d", s, l); HIT(39); break; }
	case 2: { static const int l[] = { 0, 10, 1000, 16384, 16385, -1 }; int n = l[rn(6)]; HIT(28); A->NET_OutOfBandData(sock, a, payload, n); break; }
	default: A->NET_FlushPacketQueue(); break;
	}
}
static void op_string(void) {
	static const char *s[] = { "localhost", "localhost:27961", "1.2.3.4", "1.2.3.4:27961", "1.2.3.4:99999", "host:-1", "bad", "255.255.255.255",
		"", ":5", "1.2.3.4:", "host:0", "LOCALHOST", "host:65536" };
	netadr_t a; int r; char lng[3000];
	const char *t = s[rn(14)];
	if (rn(20) == 0) { memset(lng, '1', 2999); lng[2999] = 0; memcpy(lng, "1.2.3.4:", 8); t = lng; }
	memset(&a, 0x5a, sizeof(a));
	r = A->NET_StringToAdr(t, &a);
	notef("adr %d", r); tha(&a);
	if (!strcmp(t, "localhost")) HIT(32); else if (strchr(t, ':') && r) HIT(33);
	if (!r) HIT(34);
	if (strstr(t, "255.255")) HIT(35);
}
static void op_vm(void) {
	static const intptr_t socks[] = { 0, 1, 2, -1 }, lens[] = { -1, 0, 3, 4, 1400, 1401, 100 };
	intptr_t args[5];
	args[0] = 7; args[1] = socks[rn(4)]; args[2] = lens[rn(7)]; args[3] = rn(2) ? 16 : 4000; args[4] = rn(5);
	memset(vmmem[side], 0xff, 8);
	cur_sock = (int)args[1];
	HIT(30);
	A->NET_VMSendPacket(args);
}

static void reset(void) {
	int s, i;
	ref_net_chan_reset(); net_chan_zig_reset();
	ncvars = 0; memset(cvars, 0, sizeof(cvars));
	cld.integer = clj.integer = svd.integer = svj.integer = 0;
	memset(payload, 0, sizeof(payload)); memset(vmmem, 0, sizeof(vmmem));
	for (s = 0; s < 2; s++) { npk[s] = 0; memset(chans[s], 0, sizeof(chans[s])); }
	for (side = 0; side < 2; side++) {
		unsigned long long r = rs;
		A->Netchan_Init(rn(100000));
		for (i = 0; i < NCH; i++) { rs = r + i; A->Netchan_Setup(i & 1, &chans[side][i], pick_adr(), rn(65536)); chans[side][i].remoteAddress.type = NA_IP; }
		rs = r;
	}
	for (i = 0; i < 8; i++) rnd();
	side = 0;
}
static const char *compare(void) {
	int i, s, j;
	for (i = 0; i < NCH; i++) {
		netadr_t *x = &chans[0][i].remoteAddress, *y = &chans[1][i].remoteAddress;
		if (x->type != y->type || memcmp(x->ip, y->ip, 4) || x->port != y->port) return "a channel's address";
		memcpy(x, y, sizeof(*x));	/* the padding too, for the rest */
		if (memcmp(&chans[0][i], &chans[1][i], sizeof(netchan_t))) return "a channel";
	}
	if (npk[0] != npk[1]) return "the number of packets sent";
	for (s = 0; s < 2; s++) for (j = 0; j < 16; j++) {
		int g0, s0, l0, g1, s1, l1;
		const unsigned char *d0 = ref_net_chan_loop(s, j, &g0, &s0, &l0), *d1 = net_chan_zig_loop(s, j, &g1, &s1, &l1);
		if (g0 != g1 || s0 != s1) return "the loopback's place";
		if (l0 != l1 || (0 < l0 && l0 <= MAX_MSGLEN && memcmp(d0, d1, l0))) return "a loopback packet";
	}
	return NULL;
}

int nc_run(unsigned seed_, int nops, int verbose_, char *why, int whylen) {
	int i, s;
	verbose = verbose_;
	seed(seed_);
	hash[0] = hash[1] = 0; bad[0][0] = bad[1][0] = 0;
	reset();
	for (i = 0; i < nops; i++) {
		int k = rn(100);
		unsigned long long save;
		const char *e;
		cvar_t *sp = cvar("showpackets"), *sd = cvar("showdrop"), *qp = cvar("net_qport");
		if (sp) sp->integer = rn(6) == 0; if (sd) sd->integer = rn(4) == 0; if (qp && rn(10) == 0) qp->integer = rn(70000) - 2000;
		save = rs;
		nc_stats[0]++;
		for (s = 0; s < 2; s++) {
			side = s; rs = save; errtext[s][0] = 0; cur_sock = 0;
			if (verbose > 1) fprintf(stderr, "op %d side %d kind %d\n", i, s, k);
			if (!setjmp(jb)) {
				if (k < 15) { netchan_t *ch = &chans[s][rn(NCH)]; int len = pick_len(), n, j;
					for (j = 0; j < len && j < MAX_MSGLEN + 16; j++) payload[j] = (byte)rnd();
					cur_sock = ch->sock;
					A->Netchan_Transmit(ch, len, payload);
					if (ch->unsentFragments) HIT(2); else HIT(1);
					n = rn(3) ? 30 : rn(3);
					for (j = 0; j < n && ch->unsentFragments; j++) {
						int last = ch->unsentLength - ch->unsentFragmentStart == 0;
						A->Netchan_TransmitNextFragment(ch);
						if (last) HIT(3);
					}
				}
				else if (k < 25) op_send_and_read();
				else if (k < 30) op_shuffle();
				else if (k < 42) op_deliver();
				else if (k < 57) op_hostile();
				else if (k < 60) op_big();
				else if (k < 67) op_adr();
				else if (k < 77) op_loop();
				else if (k < 85) op_send();
				else if (k < 91) op_string();
				else if (k < 95) op_vm();
				else if (k < 97) { netchan_t *ch = &chans[s][rn(NCH)]; cur_sock = ch->sock; A->Netchan_Setup(rn(2), ch, pick_adr(), rn(65536)); }
				else { netchan_t *ch = &chans[s][rn(NCH)]; cur_sock = ch->sock; if (ch->unsentFragments || rn(4) == 0) A->Netchan_TransmitNextFragment(ch); }
			}
		}
		side = 0;
		if (strcmp(errtext[0], errtext[1])) { snprintf(why, whylen, "errors: '%s' vs '%s'", errtext[0], errtext[1]); return i + 1; }
		if (hash[0] != hash[1]) { snprintf(why, whylen, "the calls differ"); return i + 1; }
		if ((e = compare())) { snprintf(why, whylen, "%s", e); return i + 1; }
		if (bad[0][0] || bad[1][0]) { snprintf(why, whylen, "C: %s; Zig: %s", bad[0], bad[1]); return i + 1; }
	}
	return 0;
}
