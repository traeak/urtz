/* The client's headers, translated for the Zig that uses the client's state
 * (src/client/parse.zig, cinematic.zig, src/sound/mixer.zig; see build.zig).
 * Translated with the client's own defines, so the structs (cl, clc, cls)
 * have the client's layout. */
#include "../../code/client/client.h"

/* the renderer's (tr_init.c): the card's limits */
extern glconfig_t glConfig;
