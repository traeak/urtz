/* code/server/sv_ccmds.c, the reference for src/server/main_test.zig, with
 * its names renamed (test/server_ref_names.h). */
#include "server_ref_names.h"
#include "../code/server/sv_ccmds.c"

/* as at the start: the commands not added yet */
void ref_sv_ccmds_reset(void) {
	initialized = qfalse;
}
