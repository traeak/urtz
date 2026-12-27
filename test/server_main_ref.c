/* code/server/sv_main.c, the reference for src/server/main_test.zig, with
 * its names renamed (test/server_ref_names.h).  (Without a game it doesn't
 * call one, as main.zig.) */
#include "server_ref_names.h"
#include "../code/server/sv_main.c"

/* what lasts from one call to the next, as at the start */
void ref_sv_main_reset(void) {
	Com_Memset(sv_masterAdr, 0, sizeof(sv_masterAdr));
	sv_rconRecoveryLastTime = 0;
	sv_rconLastTime = 0;
	sv_drdosGlobalLogTime = 0;
	sv_drdosSpecificLogTime = 0;
}
