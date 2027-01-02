/* The engine for src/vm/restart_test.zig: one file, and a hunk whose allocations have
   something behind them that must stay as it is. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <setjmp.h>
#include "../code/qcommon/vm_local.h"
#include "vm_layout.h"

static jmp_buf *catch_frame;
static char last_error[256];
void Com_Error( int level, const char *fmt, ... ) {
	va_list ap; va_start( ap, fmt ); vsnprintf( last_error, sizeof last_error, fmt, ap ); va_end( ap );
	if ( catch_frame ) longjmp( *catch_frame, 1 );
	fprintf( stderr, "Com_Error(%d): %s\n", level, last_error ); abort();
}
void Com_Printf( const char *fmt, ... ) { (void)fmt; }

vm_t *VM_Restart( vm_t *vm );
vm_t *test_restart( vm_t *vm, const char **error ) {
	jmp_buf buf; vm_t *r;
	catch_frame = &buf;
	if ( setjmp( buf ) ) { catch_frame = NULL; *error = last_error; return NULL; }
	r = VM_Restart( vm );
	catch_frame = NULL; *error = NULL; return r;
}

static const unsigned char *file; static int file_len, open_files;
void test_file( const unsigned char *bytes, int len ) { file = bytes; file_len = len; }
int test_open_files( void ) { return open_files; }
/* (the symbols' .map isn't there) */
int FS_ReadFile( const char *name, void **to ) {
	*to = NULL;
	if ( !file || !strstr( name, ".qvm" ) ) return -1;
	*to = calloc( 1, file_len + 1 ); memcpy( *to, file, file_len ); open_files++;
	return file_len;
}
void FS_FreeFile( void *f ) { free( f ); open_files--; }

/* room enough behind each that a wrong write harms nothing else here */
#define BEHIND 65536
static struct { unsigned char *at; int size; } hunk[256]; static int hunks;
void *Hunk_Alloc( int size, ha_pref pref ) {
	unsigned char *p = calloc( 1, size + BEHIND ); (void)pref;
	if ( hunks == 256 ) abort();
	memset( p + size, 0xa5, BEHIND ); hunk[hunks].at = p; hunk[hunks++].size = size;
	return p;
}
int Hunk_MemoryRemaining( void ) { return 1 << 28; }
int test_overrun( void ) {
	int i, k, n = 0;
	for ( i = 0; i < hunks; i++ ) for ( k = 0; k < BEHIND; k++ ) if ( hunk[i].at[hunk[i].size + k] != 0xa5 ) { n++; break; }
	return n;
}

cvar_t *com_developer;
cvar_t *Cvar_Get( const char *n, const char *v, int f ) { (void)n; (void)v; (void)f; return NULL; }
void Cmd_AddCommand( const char *n, xcommand_t f ) { (void)n; (void)f; }
char *COM_Parse( char **p ) { (void)p; return ""; }
void *Sys_LoadDll( const char *n, char *q, intptr_t (**e)( int, ... ), intptr_t (*s)( intptr_t, ... ) ) { (void)n; (void)q; (void)e; (void)s; return NULL; }
void Sys_UnloadDll( void *h ) { (void)h; }
intptr_t VM_DllSyscall( intptr_t a, ... ) { (void)a; return 0; }
intptr_t VM_CallDll( vm_t *vm, int n, const int *a ) { (void)vm; (void)n; (void)a; return 0; }
