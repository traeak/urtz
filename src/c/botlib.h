/* The bot library's headers, translated for src/botlib (see build.zig): its
 * script parser's types (script_t, token_t, source_t, define_t) and the AAS
 * world (aasworld, its areas, clusters, portals and routing caches) laid out
 * as the bot library's C, which keeps using them, has them.  In the order
 * be_aas_route.c has them. */
#include "../../code/qcommon/q_shared.h"
#include "../../code/botlib/l_utils.h"
#include "../../code/botlib/l_memory.h"
#include "../../code/botlib/l_log.h"
#include "../../code/botlib/l_crc.h"
#include "../../code/botlib/l_libvar.h"
#include "../../code/botlib/l_script.h"
#include "../../code/botlib/l_precomp.h"
#include "../../code/botlib/l_struct.h"
#include "../../code/botlib/aasfile.h"
#include "../../code/botlib/botlib.h"
#include "../../code/botlib/be_aas.h"
#include "../../code/botlib/be_aas_funcs.h"
#include "../../code/botlib/be_interface.h"
#include "../../code/botlib/be_aas_def.h"
#include "../../code/botlib/be_ai_weight.h"
#include "../../code/botlib/be_ai_weap.h"
#include "../../code/botlib/be_ai_gen.h"
#include "../../code/botlib/be_ai_char.h"
#include "../../code/botlib/be_ai_goal.h"
#include "../../code/botlib/be_ai_move.h"
#include "../../code/botlib/be_ea.h"
#include "../../code/botlib/be_ai_chat.h"
