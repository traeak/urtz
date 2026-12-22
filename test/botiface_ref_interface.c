/* the C the Zig replaced (src/botlib/interface.zig), as the reference: its
 * functions and table are its own, the globals (weak here) the library's */
#include <assert.h>
#include <time.h>
#define GetBotLibAPI ref_GetBotLibAPI
#define Sys_MilliSeconds ref_Sys_MilliSeconds
#define ValidClientNumber ref_ValidClientNumber
#define ValidEntityNumber ref_ValidEntityNumber
#define BotLibSetup ref_BotLibSetup
#define BotLibShutdown ref_BotLibShutdown
#define Export_BotLibSetup ref_Export_BotLibSetup
#define Export_BotLibShutdown ref_Export_BotLibShutdown
#define Export_BotLibVarSet ref_Export_BotLibVarSet
#define Export_BotLibVarGet ref_Export_BotLibVarGet
#define Export_BotLibStartFrame ref_Export_BotLibStartFrame
#define Export_BotLibLoadMap ref_Export_BotLibLoadMap
#define Export_BotLibUpdateEntity ref_Export_BotLibUpdateEntity
#define BotExportTest ref_BotExportTest
#define be_botlib_export ref_be_botlib_export
#define botlibsetup ref_botlibsetup
#pragma weak botlibglobals
#pragma weak botimport
#pragma weak bot_developer
#include "../code/botlib/be_interface.c"
