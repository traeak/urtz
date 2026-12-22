/* What src/botlib/chat_test.zig needs over test/botai_ref.c: the time of the
 * AAS, the commands the bots give as clients, and the shared globals. */
#include "../code/qcommon/q_shared.h"
#include "../code/botlib/botlib.h"
#include "../code/botlib/be_interface.h"

void u_log(const char *fmt, ...);

static float now;
float AAS_Time(void) { return now; }
void t_time(float t) { now = t; }

static void command(int client, char *text) { u_log("command %d: %s\n", client, text); }
void t_start(int maxclients)
{
	botimport.BotClientCommand = command;
	botlibglobals.maxclients = maxclients;
}
