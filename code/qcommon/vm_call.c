/*
The C-variadic half of the QVM layer (the rest is src/vm/vm.zig): VM_Call
and VM_DllSyscall unpack their arguments here, because Zig cannot define
C-variadic functions on every target this engine builds for.

Copyright (C) 1999-2005 Id Software, Inc.  GPL v2 or later (see LICENSE).
*/
#include "vm_local.h"

intptr_t VM_CallArgs( vm_t *vm, int callnum, const int *args );	// vm.zig

/*
Call vmMain(callnum, ...) in a QVM or native module.  Takes up to 10 int
arguments after callnum; the extra va_args read are thrown away.
*/
intptr_t QDECL VM_Call( vm_t *vm, int callnum, ... ) {
	int		args[10];
	int		i;
	va_list	ap;

	va_start( ap, callnum );
	for ( i = 0; i < 10; i++ ) {
		args[i] = va_arg( ap, int );
	}
	va_end( ap );
	return VM_CallArgs( vm, callnum, args );
}

// vm.zig calls a native module's entry point through here
intptr_t VM_CallDll( vm_t *vm, int callnum, const int *a ) {
	return vm->entryPoint( callnum, a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8], a[9] );
}

/*
Native modules call this for engine services.  Gathers the arguments into
an array, as QVM system calls get them (15 after the call number; the
extra ones are thrown away).
*/
intptr_t QDECL VM_DllSyscall( intptr_t arg, ... ) {
	intptr_t	args[16];
	int			i;
	va_list		ap;

	args[0] = arg;
	va_start( ap, arg );
	for ( i = 1; i < 16; i++ ) {
		args[i] = va_arg( ap, intptr_t );
	}
	va_end( ap );
	return currentVM->systemCall( args );
}
