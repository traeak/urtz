//! The QVM layer: loader and VM table (vm.zig), the bytecode interpreter
//! (interp.zig) and the JIT (jit.zig, x86-64 and arm64).  The variadic
//! VM_Call / VM_DllSyscall are C (code/qcommon/vm_call.c).
comptime {
    _ = @import("vm.zig");
    _ = @import("interp.zig");
    if (@import("vm_options").qvm_jit) _ = @import("jit.zig");
}
