/* Engine stubs for the pk3 differential test (src/fs/pk3_test.zig): the
   allocator code/qcommon/unzip.c uses. */
#include <stdlib.h>

void *Z_Malloc( int size ) { return calloc( 1, size ); }
void *Z_MallocDebug( int size, char *label, char *file, int line ) {
	(void)label; (void)file; (void)line;
	return calloc( 1, size );
}
void Z_Free( void *ptr ) { free( ptr ); }
