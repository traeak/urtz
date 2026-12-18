/* code/qcommon/cvar.c renamed ref_* (test/qcommon_cmd_ref_names.h), the
 * reference for src/qcommon/cvar.zig in src/qcommon/cmd_test.zig. */
#include "qcommon_cmd_ref_names.h"
#include "../code/qcommon/cvar.c"

void ref_cvar_reset(void) {
	cvar_vars = NULL;
	cvar_cheats = NULL;
	cvar_modifiedFlags = 0;
	Com_Memset(cvar_indexes, 0, sizeof(cvar_indexes));
	cvar_numIndexes = 0;
	Com_Memset(hashTable, 0, sizeof(hashTable));
}
