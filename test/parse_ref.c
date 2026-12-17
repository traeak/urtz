/* code/client/cl_parse.c and cl_net_chan.c (REF_FILE, one at a time: the
 * client's headers can't be included twice), the reference for
 * src/client/parse_test.zig: their functions and the client state they use
 * (cl, clc, cls) are renamed ref_*, so the Zig (src/client/parse.zig) and
 * the C run side by side in one test binary, each on its own state. */
#define cl ref_cl
#define clc ref_clc
#define cls ref_cls
#define svc_strings ref_svc_strings
#define SHOWNET ref_SHOWNET
#define CL_DeltaEntity ref_CL_DeltaEntity
#define CL_ParsePacketEntities ref_CL_ParsePacketEntities
#define CL_ParseSnapshot ref_CL_ParseSnapshot
#define cl_connectedToPureServer ref_cl_connectedToPureServer
#define cl_connectedToCheatServer ref_cl_connectedToCheatServer
#define TextDecode6Bit ref_TextDecode6Bit
#define CL_ParseCompressedPureList ref_CL_ParseCompressedPureList
#define CL_SystemInfoChanged ref_CL_SystemInfoChanged
#define CL_ParseGamestate ref_CL_ParseGamestate
#define CL_ParseDownload ref_CL_ParseDownload
#define CL_ParseCommandString ref_CL_ParseCommandString
#define CL_ParseServerMessage ref_CL_ParseServerMessage
#define CL_Netchan_TransmitNextFragment ref_CL_Netchan_TransmitNextFragment
#define CL_Netchan_Transmit ref_CL_Netchan_Transmit
#define CL_Netchan_Process ref_CL_Netchan_Process
#define newsize ref_newsize
#include REF_FILE
