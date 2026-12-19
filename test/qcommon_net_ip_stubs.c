/* Both sides of the sockets (src/qcommon/net_ip_test.zig): side 0 is the C
 * (ref_*), side 1 the Zig.  The network is made up here: every call can fail,
 * a SOCKS server answers, rightly or not and in parts, packets come from
 * anywhere.  Nothing goes to the real one.  What both call, with which bytes,
 * print and return must be the same, and no socket stay open. */
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <netinet/in.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <unistd.h>

#define APIS(X) X(NET_Init) X(NET_Shutdown) X(NET_Restart) X(NET_Config) X(NET_Sleep) X(Sys_SendPacket) X(Sys_StringToAdr) X(Sys_IsLANAddress) X(Sys_ShowIP) X(Sys_GetPacket)
qboolean Sys_GetPacket(netadr_t *net_from, msg_t *net_message);
#define DECL(n) extern __typeof__(n) ref_##n;
APIS(DECL)
#define FIELD(n) __typeof__(n) *n;
typedef struct { APIS(FIELD) } api_t;
#define REFI(n) ref_##n,
#define ZIGI(n) n,
static const api_t apis[2] = { { APIS(REFI) }, { APIS(ZIGI) } };
static int side, verbose;
#define A (&apis[side])

#define STATS(X) X(OPS, "operations") X(OPENED, "sockets bound") X(NOSOCK, "no socket") X(NOIOCTL, "ioctl failed") X(NOOPT, "setsockopt failed") X(NOBIND, "bind failed") X(NOPORT, "no port free") X(ZERO, "socket 0") X(BIGFD, "socket not in a set") \
	X(IFACE, "one address to listen on") X(NOIFACE, "address not found") X(NOCONNECT, "no connection to the SOCKS server") X(DENIED, "denied") X(BADRESP, "bad response") X(NOTV4, "relay not IPv4") X(AUTH, "user name sent") \
	X(LONGNAME, "user name too long") X(PARTS, "answer in parts") X(NOAUTH, "authentication failed") X(RECVERR, "recv failed") X(SENDERR, "send failed") X(GOT, "packets received") X(GOTRELAY, "packets from the relay") X(BADRELAY, "bad ones from the relay") \
	X(NONE, "no packet") X(GETERR, "recvfrom failed") X(OVERSIZE, "oversize") X(SENT, "packets sent") X(SENTRELAY, "packets to the relay") X(TOOMANY, "too long for the relay") X(BROADCAST, "broadcasts") X(SILENT, "errors not told") X(SENDFAIL, "sendto failed") \
	X(BADTYPE, "bad address type") X(CLOSED, "used while closed") X(LAN, "on the LAN") X(NOTLAN, "not on the LAN") X(LOCAL, "near a local address") X(IPS, "more than 16 addresses") X(NAME, "name looked up") X(NONAME, "name not found") \
	X(SLEEP, "slept") X(FOREVER, "slept without an end") X(PENDING, "woken for a packet held back") X(NOSLEEP, "slept without a socket") X(CHANGED, "cvar changed") X(NOUDP, "net_noudp") X(STOPSOCKS, "relay no longer used")
#define SENUM(a, b) H_##a,
#define SNAME(a, b) b,
enum { STATS(SENUM) NH };
int ni_stats[160];
static const char *snames[NH] = { STATS(SNAME) };
const char *ni_stat_name(int i) { return i < NH ? snames[i] : 0; }
#define HIT(i) do { if (!side) ni_stats[H_##i]++; } while (0)

static unsigned long long rs, hash[2];
static unsigned rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (unsigned)(rs >> 32); }
static int rn(int n) { return (int)(rnd() % (unsigned)n); }
static jmp_buf jb;
static char bad[300];
static void bads(const char *s) { if (!bad[0]) snprintf(bad, sizeof(bad), "%s: %s", side ? "Zig" : "C", s); }
static void th(const void *p, size_t n) { const unsigned char *b = p; unsigned long long h = hash[side]; while (n-- > 0) h = (h ^ *b++) * 1099511628211ull; hash[side] = h; }
static void notef(const char *fmt, ...) { static char b[9000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); th(b, strlen(b) + 1); if (verbose > 2) fprintf(stderr, "  %d %016llx %.300s%s", side, hash[side], b, strchr(b, '\n') ? "" : "\n"); }
void QDECL Com_Printf(const char *fmt, ...) { static char b[9000]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof(b), fmt, ap); va_end(ap); notef("print %s", b);
#define SEE(t, i) if (strstr(b, t)) HIT(i);
	SEE("Couldn't allocate", NOPORT) SEE("listening on all", NOIFACE) SEE("denied", DENIED) SEE("bad response", BADRESP) SEE("not IPV4", NOTV4) SEE("too long", LONGNAME) SEE("tion failed", NOAUTH) SEE("NET_GetPacket", GETERR) SEE("Oversize", OVERSIZE) SEE("too many", TOOMANY) SEE("NET_SendPacket: ", SENDFAIL) }
void QDECL Com_DPrintf(const char *fmt, ...) { (void)fmt; }
void QDECL Com_Error(int code, const char *fmt, ...) { HIT(BADTYPE); notef("error %d %s", code, fmt); longjmp(jb, 1); }
const char *NET_AdrToString(netadr_t a) { static char s[64]; snprintf(s, 64, "%d %d.%d.%d.%d:%d", a.type, a.ip[0], a.ip[1], a.ip[2], a.ip[3], a.port); return s; }
static cvar_t dedicated; cvar_t *com_dedicated = &dedicated;
static int pending; int NetSim_MsUntilNext(void) { return pending; }

static struct { cvar_t c; char name[32], str[400]; } cv[2][16]; static int ncv[2];
static int findcv(const char *n) { int i; for (i = 0; i < ncv[side]; i++) if (!strcmp(cv[side][i].name, n)) return i; return -1; }
static void setcv(int i, const char *v) { cvar_t *c = &cv[side][i].c; Q_strncpyz(cv[side][i].str, v, 400); c->string = cv[side][i].str; c->value = atof(v); c->integer = atoi(v); c->modified = qtrue; }
cvar_t *Cvar_Get(const char *n, const char *v, int flags) { int i = findcv(n); notef("cvar %s=%s %d", n, v, flags); if (i < 0) { i = ncv[side]++; Q_strncpyz(cv[side][i].name, n, 32); setcv(i, v); cv[side][i].c.modified = qfalse; } return &cv[side][i].c; }
void Cvar_SetValue(const char *n, float f) { char s[40]; snprintf(s, 40, f == (int)f ? "%.0f" : "%f", f); notef("cvar_set %s=%s", n, s); setcv(findcv(n), s); }

/* ---- the network ------------------------------------------------------------------- */
#define NFD 1100
static unsigned char fds[2][NFD]; /* 1 UDP, 2 TCP */ static int fdbase, trouble;
static unsigned char queue[2][64]; static int queued[2], nsent[2]; static struct sockaddr_in relay[2];
static unsigned char localip[2][4];	/* one found last */
static int came;	/* the last packet's length */
static int fail(int e, int often) { if (!trouble || rn(often)) return 0; errno = e; return 1; }
static void use(int fd, int kind) { if (fd < 0 || fd >= NFD || fds[side][fd] != kind) bads("a call with a socket that isn't open"); }
int sim_socket(int d, int t, int p) { int i; notef("socket %d %d %d", d, t, p); if (fail(rn(2) ? EMFILE : EAFNOSUPPORT, 12)) { HIT(NOSOCK); return -1; } for (i = fdbase; fds[side][i]; i++); if (!i) HIT(ZERO); if (i >= 1024) HIT(BIGFD); fds[side][i] = t == SOCK_DGRAM ? 1 : 2; return i; }
int sim_close(int fd) { notef("close %d", fd); if (fd < 0 || fd >= NFD || !fds[side][fd]) bads("close of what isn't open"); else fds[side][fd] = 0; return 0; }
int sim_ioctl(int fd, unsigned long r, ...) { va_list ap; int *on; va_start(ap, r); on = va_arg(ap, int *); va_end(ap); use(fd, 1); notef("ioctl %d %lx %d", fd, r, *on); if (r != FIONBIO) bads("not FIONBIO"); if (fail(EINVAL, 15)) { HIT(NOIOCTL); return -1; } return 0; }
int sim_setsockopt(int fd, int l, int o, const void *v, socklen_t n) { use(fd, 1); notef("setsockopt %d %d %d %d %d", fd, l, o, *(int *)v, n); if (fail(ENOPROTOOPT, 15)) { HIT(NOOPT); return -1; } return 0; }
static void adr(const struct sockaddr *a, socklen_t n) { notef("address %d", n); th(a, n); }
int sim_bind(int fd, const struct sockaddr *a, socklen_t n) { use(fd, 1); notef("bind %d", fd); adr(a, n); if (((struct sockaddr_in *)a)->sin_addr.s_addr) HIT(IFACE); if (fail(EADDRINUSE, trouble > 1 ? 1 : 3)) { HIT(NOBIND); return -1; } HIT(OPENED); return 0; }
int sim_connect(int fd, const struct sockaddr *a, socklen_t n) { use(fd, 2); notef("connect %d", fd); adr(a, n); queued[side] = 0; if (fail(ECONNREFUSED, 8)) { HIT(NOCONNECT); return -1; } return 0; }
ssize_t sim_send(int fd, const void *p, size_t n, int fl) {	/* the SOCKS server answers */
	const unsigned char *b = p; unsigned char *q = queue[side]; int m = 2; use(fd, 2); notef("send %d %d %d", fd, (int)n, fl); th(p, n); if (fail(EPIPE, 15)) { HIT(SENDERR); return -1; }
	if (b[0] == 1) { HIT(AUTH); q[0] = 1; q[1] = fail(0, 6) ? 1 : 0; }
	else if (n == 10) { q[0] = 5; q[1] = 0; q[2] = 0; q[3] = 1; *(unsigned *)(q + 4) = rnd(); *(unsigned short *)(q + 8) = rnd(); if (fail(0, 8)) q[1] = 1 + rn(8); if (fail(0, 8)) q[3] = 3 + rn(2); m = 10;
		memset(&relay[side], 0, 16); relay[side].sin_family = AF_INET; memcpy(&relay[side].sin_addr, q + 4, 4); memcpy(&relay[side].sin_port, q + 8, 2); }
	else { q[0] = 5; q[1] = n == 4 ? (rn(3) ? 2 : 0) : rn(8) ? 0 : 2; if (fail(0, 8)) q[1] = 255; }
	if (fail(0, 12)) q[0] = rnd(); if (fail(0, 8)) m = rn(m + 1); queued[side] = m; return n; }
ssize_t sim_recv(int fd, void *p, size_t n, int fl) { int k; use(fd, 2); notef("recv %d %d %d", fd, (int)n, fl); if (fail(ECONNRESET, 15)) { HIT(RECVERR); return -1; } k = queued[side] < (int)n ? queued[side] : (int)n; if (k > 1 && rn(3) == 0) { k = 1 + rn(k - 1); HIT(PARTS); } memcpy(p, queue[side], k); memmove(queue[side], queue[side] + k, 64 - k); queued[side] -= k; return k; }
ssize_t sim_sendto(int fd, const void *p, size_t n, int fl, const struct sockaddr *a, socklen_t l) {
	static const int e[] = { EAGAIN, EADDRNOTAVAIL, ENETUNREACH, EMSGSIZE }; int k; use(fd, 1); notef("sendto %d %ld %d", fd, (long)n, fl); adr(a, l); nsent[side]++;
	if (n > 100000) { errno = EMSGSIZE; return -1; } th(p, n); if (trouble && rn(4) == 0) { k = rn(4); if (k < 1) HIT(SILENT); errno = e[k]; return -1; } if (!memcmp(a, &relay[side], 16)) HIT(SENTRELAY); else HIT(SENT); return n; }
ssize_t sim_recvfrom(int fd, void *p, size_t max, int fl, struct sockaddr *a, socklen_t *l) {
	unsigned char *b = p; struct sockaddr_in *s = (void *)a; int i, n = rn(3) ? rn(60) : rn(20000); came = -1; use(fd, 1); notef("recvfrom %d %d %d %d", fd, (int)max, fl, *l);
	if (rn(6) == 0) { HIT(NONE); errno = rn(3) ? EAGAIN : ECONNRESET; return -1; } if (rn(12) == 0) { errno = rn(2) ? EBADF : EMSGSIZE; return -1; }
	if (n > (int)max) n = max; for (i = 0; i < n; i++) b[i] = rnd(); memset(s, 0, 16); s->sin_family = AF_INET; s->sin_addr.s_addr = rnd(); s->sin_port = rnd(); *l = 16;
	for (i = 0; i < 8; i++) s->sin_zero[i] = rn(2) ? 0 : 7;
	if (rn(3)) { s->sin_addr = relay[side].sin_addr; s->sin_port = relay[side].sin_port; if (rn(12) == 0) s->sin_port++; if (rn(12) == 0) s->sin_addr.s_addr++; if (n >= 4 && rn(5)) { b[0] = b[1] = b[2] = 0; b[3] = 1; if (rn(8) == 0) b[rn(4)] ^= 1; } if (rn(10) == 0 && n > 11) n = 8 + rn(4); }
	if (rn(20) == 0) s->sin_family = AF_INET6;
	return came = n; }
int sim_select(int n, fd_set *r, fd_set *w, fd_set *x, struct timeval *t) { int i; notef("select %d %d %d %ld %ld", n, w != 0, x != 0, t ? (long)t->tv_sec : -1l, t ? (long)t->tv_usec : -1l); HIT(SLEEP); if (!r) HIT(NOSLEEP); else for (i = 0; i < FD_SETSIZE; i++) if (FD_ISSET(i, r)) { notef("waits for %d", i); use(i, 1); if (i >= n) bads("select doesn't look at the socket"); } return 0; }
struct hostent *sim_gethostbyname(const char *s) {
	static struct hostent h; static char ip[40][4], *list[41], *al[4], an[3][10]; int i, n = rn(4) ? 1 + rn(3) : rn(40); notef("find %s", s);
	if (!*s || strstr(s, "unknown") || fail(0, 15)) { HIT(NONAME); return 0; } HIT(NAME); if (!n) n = 1; if (n > 16) HIT(IPS); for (i = 0; i < n; i++) { *(unsigned *)ip[i] = rnd(); if (rn(2)) { static const unsigned char edge[] = { 127, 128, 191, 192, 0, 255 }; ip[i][0] = edge[rn(6)]; } list[i] = ip[i]; } memcpy(localip[side], ip[rn(n)], 4); list[n] = 0;
	n = rn(4); for (i = 0; i < n; i++) { sprintf(an[i], "alias%d", i); al[i] = an[i]; } al[n] = 0; h.h_name = "made.up"; h.h_aliases = al; h.h_addrtype = fail(0, 10) ? AF_INET6 : AF_INET; h.h_length = 4; h.h_addr_list = list; return &h; }
int sim_gethostname(char *p, size_t n) { notef("hostname %d", (int)n); if (fail(EFAULT, 10)) return -1; strcpy(p, "thismachine"); return 0; }

/* ---- the operations -------------------------------------------------------------------- */
static void change(void) {
	static const char *const c[][6] = { { "net_noudp", "0", "0", "0", "1", "0" }, { "net_socksEnabled", "1", "0", "1", "1", "1" }, { "net_socksServer", "socks.example", "10.0.0.5", "unknown.example", "socks.example", "" }, { "net_socksPort", "1080", "0", "70000", "9050", "-1" },
		{ "net_socksUsername", "", "me", "", "U", "U" }, { "net_socksPassword", "", "secret", "", "P", "" }, { "net_ip", "localhost", "192.168.1.2", "unknown.example", "", "my.example" }, { "net_port", "27960", "-1", "65535", "0", "30000" } };
	int k = rn(8), j = 1 + rn(5), i, n; char l[400]; const char *v = c[k][j]; if (k == 1 && rn(2)) j = 1; if (*v == 'U' || *v == 'P') { n = rn(3) ? 200 + rn(56) : 250 + rn(100); for (i = 0; i < n; i++) l[i] = 'a' + i % 26; l[n] = 0; v = l; }
	if ((i = findcv(c[k][0])) < 0) return; if (k == 0 && *v == '1') HIT(NOUDP); HIT(CHANGED); if (k == 1 && *v == '0' && cv[side][i].c.integer) HIT(STOPSOCKS); setcv(i, v); notef("change %s %s", c[k][0], v); if (rn(4)) A->NET_Restart(); }
static void operation(void) {
	int i, n, k = rn(100), before = nsent[side]; netadr_t a; static unsigned char data[2][70100];
	memset(&a, 0, sizeof(a)); trouble = rn(3) == 0; if (trouble && rn(12) == 0) trouble = 2; dedicated.integer = rn(5) != 0; pending = rn(3) ? -1 : rn(80);
	if (k < 3) A->NET_Init(); else if (k < 6) A->NET_Shutdown(); else if (k < 9) A->NET_Config(rn(4) != 0); else if (k < 18) change();
	else if (k < 45) { int max = rn(6) ? MAX_MSGLEN : rn(64); unsigned char *d = malloc(max ? max : 1); msg_t m; memset(&m, 0, sizeof(m)); m.data = d; m.maxsize = max; m.cursize = 777; m.readcount = 5; came = -1; i = A->Sys_GetPacket(&a, &m); notef("got %d: %d %d from %s", i, m.cursize, m.readcount, NET_AdrToString(a)); if (i) { HIT(GOT); if (m.cursize == came - 10) HIT(GOTRELAY); if (m.cursize < 0 || m.cursize > max) bads("more than there was room for"); else th(d, m.cursize); } else if (came >= 0 && came < max) HIT(BADRELAY); free(d); }
	else if (k < 70) { n = rn(4) ? rn(1400) : rn(12) ? rn(17000) : 65520 + rn(40); if (rn(40) == 0) n = -1 - rn(9); a.type = rn(4) ? NA_IP : rn(12) ? NA_BROADCAST : (netadrtype_t)rn(4); *(unsigned *)a.ip = rnd(); a.port = rnd(); if (a.type == NA_BROADCAST) HIT(BROADCAST); for (i = 0; i < n; i++) data[side][i] = i * 7 + n;
		{ unsigned char *d = malloc(n > 0 ? n : 1); memcpy(d, data[side], n > 0 ? n : 0); if (!setjmp(jb)) A->Sys_SendPacket(n, d, a); free(d); } if (nsent[side] == before) HIT(CLOSED); }
	else if (k < 78) { static const char *const s[] = { "1.2.3.4", "host.example", "unknown.example", "300.1.1.1", "9lives", "", "255.255.255.255", "0", "/x" }; a.type = NA_BAD; a.port = 9; i = A->Sys_StringToAdr(s[rn(9)], &a); notef("address %d %s", i, NET_AdrToString(a)); }
	else if (k < 88) { static const unsigned char ip[][4] = { { 10, 1, 2, 3 }, { 172, 16, 0, 1 }, { 172, 31, 9, 9 }, { 172, 32, 0, 1 }, { 172, 15, 0, 1 }, { 192, 168, 4, 4 }, { 192, 169, 4, 4 }, { 127, 0, 0, 1 }, { 127, 0, 0, 2 }, { 11, 0, 0, 1 } };
		a.type = rn(6) ? NA_IP : (netadrtype_t)rn(5); memcpy(a.ip, ip[rn(10)], 4); if (rn(2)) { HIT(LOCAL); memcpy(a.ip, localip[side], 4); a.ip[rn(4)] ^= rn(3) ? 1 << rn(8) : 0; } i = A->Sys_IsLANAddress(a); notef("lan %d", i); if (i) HIT(LAN); else HIT(NOTLAN); }
	else if (k < 91) A->Sys_ShowIP(); else { n = rn(5) ? rn(70) : rn(2) ? -1 : rn(100000); if (dedicated.integer) { if (n < 0) HIT(FOREVER); if (pending >= 0 && (n < 0 || pending < n)) HIT(PENDING); } A->NET_Sleep(n); notef("slept"); }
}
static int opened(void) { int i, n = 0; for (i = 0; i < NFD; i++) n += fds[side][i] != 0; return n; }

static int scenario(unsigned seed, int nops, int verbose_, char *why, int whylen) {
	static unsigned long long save, end[2]; int op, i; verbose = verbose_; rs = seed * 0x9E3779B97F4A7C15ull + 0x1234567; for (i = 0; i < 4; i++) rnd();
	fdbase = rn(4) == 0 ? 0 : rn(4) == 0 ? 1020 + rn(8) : 3 + rn(100);
	for (op = -1; op <= nops; op++) {
		save = rs;
		for (side = 0; side < 2; side++) {
			rs = save; if (verbose > 1) fprintf(stderr, "op %d side %d\n", op, side); trouble = 0; dedicated.integer = 1; pending = -1;
			if (op < 0) A->NET_Init(); else if (op == nops) { A->NET_Shutdown(); if (opened()) bads("a socket is still open"); } else operation();
			end[side] = rs;
		}
		side = 0; ni_stats[H_OPS]++;
		if (bad[0]) { snprintf(why, whylen, "%s", bad); return op + 2; }
		if (hash[0] != hash[1]) { snprintf(why, whylen, "the calls or results differ"); return op + 2; }
		if (end[0] != end[1]) { snprintf(why, whylen, "random numbers used"); return op + 2; }
	}
	return 0;
}
int ni_run(unsigned seed, int nops, int verbose_, char *why, int whylen) {
	static struct shared { int r, done, stats[160]; char why[512]; } *s; int st = 0; pid_t pid;
	if (!s && (s = mmap(0, sizeof(*s), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0)) == MAP_FAILED) { s = 0; snprintf(why, whylen, "no shared memory"); return 1; }
	memset(s, 0, sizeof(*s)); fflush(0);
	if ((pid = fork()) == 0) { s->r = scenario(seed, nops, verbose_, s->why, sizeof(s->why)); memcpy(s->stats, ni_stats, sizeof(ni_stats)); s->done = 1; _exit(0); }
	if (pid < 0 || waitpid(pid, &st, 0) != pid) { snprintf(why, whylen, "no process for the scenario"); return 1; }
	if (!s->done) { snprintf(why, whylen, "the scenario crashed (status %#x)", st); return 1; }
	memcpy(ni_stats, s->stats, sizeof(ni_stats)); snprintf(why, whylen, "%s", s->why); return s->r;
}
