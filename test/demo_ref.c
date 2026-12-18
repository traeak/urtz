/* code/client/cl_demo.c as the reference for src/client/demo_test.zig: its
 * functions and the client state renamed ref_*, so that the Zig's own (the C
 * names) link beside them. */
#define cl ref_cl
#define clc ref_clc
#define cls ref_cls
#define CL_WriteDemoMessage ref_CL_WriteDemoMessage
#define CL_StopRecord_f ref_CL_StopRecord_f
#define CL_Record_f ref_CL_Record_f
#define CL_ReadDemoMessage ref_CL_ReadDemoMessage
#define CL_PlayDemo_f ref_CL_PlayDemo_f
#define CL_StartDemoLoop ref_CL_StartDemoLoop
#define CL_NextDemo ref_CL_NextDemo
#include "../code/client/cl_demo.c"
