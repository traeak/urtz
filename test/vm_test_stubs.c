/* Engine stubs for the QVM differential test (src/vm/vm_test.zig):
   just enough for code/qcommon/vm_interpreted.c, plus vm_t's layout. */
#include <stddef.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <stdarg.h>
#include <setjmp.h>
#include "../code/qcommon/vm_local.h"

int vm_debugLevel;
void VM_Debug( int level ) { vm_debugLevel = level; }
const char *VM_ValueToSymbol( vm_t *vm, int value ) { (void)vm; (void)value; return "?"; }
void Com_Printf( const char *fmt, ... ) { (void)fmt; }

/* Com_Error longjmps to the innermost test_catch, as the engine's does to
   its abort frame (through JIT frames, when raised in a system call: on
   Windows this file is built with the engine's non-SEH setjmp), and
   aborts outside one. */
static jmp_buf *catch_frame;
static char last_error[256];
void Com_Error( int level, const char *fmt, ... ) {
	va_list ap; va_start( ap, fmt ); vsnprintf( last_error, sizeof last_error, fmt, ap ); va_end( ap );
	if ( catch_frame ) longjmp( *catch_frame, 1 );
	fprintf( stderr, "Com_Error(%d): %s\n", level, last_error ); abort();
}
/* Run fn(vm, args); *error is the Com_Error message if it raised one, else NULL. */
int test_catch( int (*fn)( vm_t *, int * ), vm_t *vm, int *args, const char **error ) {
	jmp_buf buf, *volatile saved = catch_frame;
	catch_frame = &buf;
	if ( setjmp( buf ) ) { catch_frame = saved; *error = last_error; return 0; }
	int r = fn( vm, args );
	catch_frame = saved; *error = NULL; return r;
}
void *Hunk_Alloc( int size, ha_pref pref ) { (void)pref; return calloc( 1, size ); }

const size_t urt_vm_layout[24] = {
	offsetof(vm_t, programStack), offsetof(vm_t, systemCall), offsetof(vm_t, name), offsetof(vm_t, dllHandle),
	offsetof(vm_t, entryPoint), offsetof(vm_t, destroy), offsetof(vm_t, currentlyInterpreting), offsetof(vm_t, compiled),
	offsetof(vm_t, codeBase), offsetof(vm_t, codeLength), offsetof(vm_t, instructionPointers), offsetof(vm_t, instructionPointersLength),
	offsetof(vm_t, dataBase), offsetof(vm_t, dataMask), offsetof(vm_t, stackBottom), offsetof(vm_t, numSymbols),
	offsetof(vm_t, symbols), offsetof(vm_t, callLevel), offsetof(vm_t, breakFunction), offsetof(vm_t, breakCount),
	offsetof(vm_t, fqpath), offsetof(vm_t, jumpTableTargets), offsetof(vm_t, numJumpTableTargets), sizeof(vm_t),
};
