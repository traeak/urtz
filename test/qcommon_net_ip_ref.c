/* code/qcommon/net_ip.c renamed ref_*, the reference for
 * src/qcommon/net_ip.zig in src/qcommon/net_ip_test.zig.  Its system calls go
 * to the network made up in test/qcommon_net_ip_stubs.c, as the Zig's do. */
#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <netinet/in.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qcommon.h"
#define NET_Config ref_NET_Config
#define NET_ErrorString ref_NET_ErrorString
#define NET_GetLocalAddress ref_NET_GetLocalAddress
#define NET_IPSocket ref_NET_IPSocket
#define NET_Init ref_NET_Init
#define NET_OpenIP ref_NET_OpenIP
#define NET_OpenSocks ref_NET_OpenSocks
#define NET_Restart ref_NET_Restart
#define NET_Shutdown ref_NET_Shutdown
#define NET_Sleep ref_NET_Sleep
#define Sys_GetPacket ref_Sys_GetPacket
#define Sys_IsLANAddress ref_Sys_IsLANAddress
#define Sys_SendPacket ref_Sys_SendPacket
#define Sys_ShowIP ref_Sys_ShowIP
#define Sys_StringToAdr ref_Sys_StringToAdr
#define socket sim_socket
#define ioctl sim_ioctl
#define close sim_close
#define setsockopt sim_setsockopt
#define bind sim_bind
#define connect sim_connect
#define send sim_send
#define recv sim_recv
#define sendto sim_sendto
#define recvfrom sim_recvfrom
#define select sim_select
#define gethostbyname sim_gethostbyname
#define gethostname sim_gethostname
int sim_socket(int, int, int), sim_ioctl(int, unsigned long, ...), sim_close(int), sim_setsockopt(int, int, int, const void *, socklen_t), sim_select(int, fd_set *, fd_set *, fd_set *, struct timeval *), sim_gethostname(char *, size_t);
int sim_bind(int, const struct sockaddr *, socklen_t), sim_connect(int, const struct sockaddr *, socklen_t);
ssize_t sim_send(int, const void *, size_t, int), sim_recv(int, void *, size_t, int), sim_sendto(int, const void *, size_t, int, const struct sockaddr *, socklen_t), sim_recvfrom(int, void *, size_t, int, struct sockaddr *, socklen_t *);
struct hostent *sim_gethostbyname(const char *);
#include "../code/qcommon/net_ip.c"
