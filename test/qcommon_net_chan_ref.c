/* code/qcommon/net_chan.c renamed ref_*, the reference for
 * src/qcommon/net_chan.zig in src/qcommon/net_chan_test.zig. */
#define showpackets ref_showpackets
#define showdrop ref_showdrop
#define qport ref_qport
#define loopbacks ref_loopbacks
#define Netchan_Init ref_Netchan_Init
#define Netchan_Setup ref_Netchan_Setup
#define Netchan_TransmitNextFragment ref_Netchan_TransmitNextFragment
#define Netchan_Transmit ref_Netchan_Transmit
#define Netchan_Process ref_Netchan_Process
#define NET_CompareBaseAdr ref_NET_CompareBaseAdr
#define NET_AdrToString ref_NET_AdrToString
#define NET_CompareAdr ref_NET_CompareAdr
#define NET_IsLocalAddress ref_NET_IsLocalAddress
#define NET_GetLoopPacket ref_NET_GetLoopPacket
#define NET_SendLoopPacket ref_NET_SendLoopPacket
#define NET_FlushPacketQueue ref_NET_FlushPacketQueue
#define NET_VMSendPacket ref_NET_VMSendPacket
#define NET_SendPacket ref_NET_SendPacket
#define NET_OutOfBandPrint ref_NET_OutOfBandPrint
#define NET_OutOfBandData ref_NET_OutOfBandData
#define NET_StringToAdr ref_NET_StringToAdr
#include "../code/qcommon/net_chan.c"

void ref_net_chan_reset(void) {
	Com_Memset(loopbacks, 0, sizeof(loopbacks));
}
const unsigned char *ref_net_chan_loop(int sock, int slot, int *get, int *send, int *len) {
	loopback_t *l = &loopbacks[sock];
	*get = l->get; *send = l->send; *len = l->msgs[slot].datalen;
	return l->msgs[slot].data;
}
