/* code/qcommon/cmd.c renamed ref_* (test/qcommon_cmd_ref_names.h), the
 * reference for src/qcommon/cmd.zig in src/qcommon/cmd_test.zig. */
#include "qcommon_cmd_ref_names.h"
#include "../code/qcommon/cmd.c"

/* back to how it starts, between scenarios (the blocks are the test's) */
void ref_cmd_reset(void) {
	cmd_functions = NULL;
	cmd_argc = 0;
	cmd_cmd[0] = 0;
	cmd_wait = 0;
	cmd_text.data = NULL;
	cmd_text.maxsize = 0;
	cmd_text.cursize = 0;
}
void ref_cmd_state(unsigned char **data, int *size, int *max, int *wait) {
	*data = cmd_text_buf; *size = cmd_text.cursize; *max = cmd_text.maxsize; *wait = cmd_wait;
}
