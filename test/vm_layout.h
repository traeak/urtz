/* vm_t as C has it, for src/vm/types.zig's test */
#include <stddef.h>
const size_t urt_vm_layout[24] = {
	offsetof(vm_t, programStack), offsetof(vm_t, systemCall), offsetof(vm_t, name), offsetof(vm_t, dllHandle),
	offsetof(vm_t, entryPoint), offsetof(vm_t, destroy), offsetof(vm_t, currentlyInterpreting), offsetof(vm_t, compiled),
	offsetof(vm_t, codeBase), offsetof(vm_t, codeLength), offsetof(vm_t, instructionPointers), offsetof(vm_t, instructionPointersLength),
	offsetof(vm_t, dataBase), offsetof(vm_t, dataMask), offsetof(vm_t, stackBottom), offsetof(vm_t, numSymbols),
	offsetof(vm_t, symbols), offsetof(vm_t, callLevel), offsetof(vm_t, breakFunction), offsetof(vm_t, breakCount),
	offsetof(vm_t, fqpath), offsetof(vm_t, jumpTableTargets), offsetof(vm_t, numJumpTableTargets), sizeof(vm_t),
};
