/* code/client/cl_keys.c, renamed (test/keys_ref.h) */
#include "keys_ref.h"
#include "../code/client/cl_keys.c"

/* what the file keeps to itself */
char *ref_keys_save_buffer(void) { return consoleSaveBuffer; }
int *ref_keys_save_size(void) { return &consoleSaveBufferSize; }
