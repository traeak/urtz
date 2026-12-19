/* The server's headers, translated for the Zig that uses the server's state
 * (src/server; see build.zig): sv, svs and the clients have the layout the
 * server's C gives them. */
#include "../../code/server/server.h"
/* the bot library the game's system calls go to (src/server/game.zig) */
#include "../../code/botlib/botlib.h"
#include "../../code/botlib/be_aas.h"
#include "../../code/botlib/be_ai_chat.h"
#include "../../code/botlib/be_ai_goal.h"
#include "../../code/botlib/be_ai_move.h"
#include "../../code/botlib/be_ai_weap.h"
