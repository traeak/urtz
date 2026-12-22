/* The client's headers, translated for the Zig that uses the client's state
 * (src/client/parse.zig, cgame.zig, cinematic.zig, src/sound/mixer.zig; see
 * build.zig).  Translated with the client's own defines, so the structs
 * (cl, clc, cls) have the client's layout. */
#include "../../code/client/client.h"
#include "../../code/botlib/botlib.h"

/* the renderer's (src/render/init.zig): the card's limits */
extern glconfig_t glConfig;
/* the bot library, whose script parser cgame and ui use (sv_game.c) */
extern botlib_export_t *botlib_export;
