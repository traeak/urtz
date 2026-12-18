/* code/client/cl_scrn.c as the reference for src/client/scrn_test.zig:
 * its functions, globals and the client state renamed ref_*, so that the
 * Zig's own (the C names) link beside them. */
#define cl ref_cl
#define clc ref_clc
#define cls ref_cls
#define scr_initialized ref_scr_initialized
#define cl_timegraph ref_cl_timegraph
#define cl_debuggraph ref_cl_debuggraph
#define cl_graphheight ref_cl_graphheight
#define cl_graphscale ref_cl_graphscale
#define cl_graphshift ref_cl_graphshift
#define cl_drawClock ref_cl_drawClock
#define cl_demoBlink ref_cl_demoBlink
#define cl_drawSpree ref_cl_drawSpree
#define SCR_DrawNamedPic ref_SCR_DrawNamedPic
#define SCR_AdjustFrom640 ref_SCR_AdjustFrom640
#define SCR_FillRect ref_SCR_FillRect
#define SCR_DrawPic ref_SCR_DrawPic
#define SCR_DrawSmallChar ref_SCR_DrawSmallChar
#define SCR_DrawStringExt ref_SCR_DrawStringExt
#define SCR_DrawStringExtNoShadow ref_SCR_DrawStringExtNoShadow
#define SCR_DrawBigString ref_SCR_DrawBigString
#define SCR_DrawBigStringColor ref_SCR_DrawBigStringColor
#define SCR_DrawSmallStringExt ref_SCR_DrawSmallStringExt
#define SCR_GetSmallStringWidth ref_SCR_GetSmallStringWidth
#define SCR_GetBigStringWidth ref_SCR_GetBigStringWidth
#define SCR_DrawDemoRecording ref_SCR_DrawDemoRecording
#define SCR_DrawClock ref_SCR_DrawClock
#define SCR_DrawSpree ref_SCR_DrawSpree
#define SCR_DebugGraph ref_SCR_DebugGraph
#define SCR_DrawDebugGraph ref_SCR_DrawDebugGraph
#define SCR_Init ref_SCR_Init
#define SCR_DrawScreenField ref_SCR_DrawScreenField
#define SCR_UpdateScreen ref_SCR_UpdateScreen
#include "../code/client/cl_scrn.c"

void *ref_scrn_values(void) { return values; }
int *ref_scrn_current(void) { return &current; }
