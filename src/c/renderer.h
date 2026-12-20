/* The renderer's headers, translated for the Zig that uses its state (tr, ri,
 * rhi and the cvars; src/render/image.zig, see build.zig).  Translated with
 * the client's own defines, so the structs have the renderer's layout. */
#include "../../code/renderer/tr_local.h"
#include "../../code/renderer/tr_gpu.h"	/* src/render/rhi.zig */

/* the platform layer (src/platform/video.zig) */
void GLimp_SetGamma( unsigned char red[256], unsigned char green[256], unsigned char blue[256] );
