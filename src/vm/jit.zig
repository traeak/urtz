//! QVM JIT: compiles a .qvm to native code at load time.  Replaces
//! code/qcommon/vm_x86_64.c (x86-64 System V only, no longer built) with
//! backends for x86-64 (System V and Windows) and arm64 (Linux, macOS,
//! Windows): jit_x64.zig and jit_a64.zig.  Exports VM_Compile /
//! VM_CallCompiled.  On x86-64 a program of the shape compilers make
//! (flow.zig) gets faster code, from jit_x64_fast.zig.
//!
//! The generated code does what the interpreter (interp.zig) does, store for
//! store, so the data segment after a call is identical (the differential
//! test compares it); the same hardening applies:
//!   * every data access is masked into the data segment;
//!   * the operand stack is a ring indexed by a byte (256 slots, plus
//!     spare ones so no access needs to wrap), so it can't overrun memory;
//!   * OP_CALL / OP_JUMP targets are checked against the instruction count,
//!     branch targets at compile time; integer division by zero and
//!     INT_MIN / -1 are errors, OP_CVFI of NaN / out of range gives INT_MIN;
//!   * QVM calls are native calls, and each checks the native stack against a
//!     limit (128 KiB below where the VM was entered), so runaway recursion
//!     is an error, not a crash.
//! Not bounded, as in the interpreter: loops (a QVM can hang), and what the
//! engine's system calls do with the pointers and lengths they are given.
//!
//! Errors found by generated code don't longjmp from inside it: it unwinds
//! to the entry stub, which returns an error code that VM_CallCompiled
//! raises.  Engine errors inside a system call do longjmp through generated
//! frames; on Windows com_varargs.c's setjmp is built without SEH unwinding for
//! that (build.zig: __USE_MINGW_SETJMP_NON_SEH).
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const t = @import("types.zig");
const Vm = t.Vm;
const Op = t.Op;

pub const backend = switch (builtin.cpu.arch) {
    .x86_64 => @import("jit_x64.zig"),
    .aarch64 => @import("jit_a64.zig"),
    else => @compileError("no QVM JIT for this architecture"),
};

const flow = @import("flow.zig");
const fast = if (builtin.cpu.arch == .x86_64) @import("jit_x64_fast.zig") else struct {};

extern var vm_debugLevel: c_int;

/// For the tests: compile everything as if flow.zig refused it, and how many
/// programs got the faster code.
pub var refuse_all = false;
pub var n_fast: u32 = 0;

/// Operand stack slots: a 256-entry ring plus spare slots for the small
/// positive offsets generated code adds to the ring index.
pub const OPSTACK_SLOTS = 256 + 32;
/// How far below its entry the generated code may take the native stack.
pub const NATIVE_STACK_LIMIT = 128 * 1024;

/// Status codes the entry stub returns: 0..255 is the final operand stack
/// index (1 when all is well), these are errors.
pub const Status = enum(u32) {
    bad_call = 256,
    bad_jump = 257,
    div = 258,
    overflow = 259,
};

/// The decoded program, as the backends see it.
pub const Program = struct {
    ops: []Op,
    args: []i32, // operand; branch targets are instruction numbers
    /// What OP_CALL stores at programStack: the interpreter's pc after the
    /// call, i.e. the code offset of the next instruction.
    ret_pc: []i32,
    count: u32,
    data_mask: u32,
    vm: *Vm,
};

/// Signature of the entry stub at the start of the generated code; `table`
/// is the jump table (native address of every instruction), which ends the
/// code block.
pub const Entry = *const fn (image: [*]u8, opstack: [*]i32, ps: i32, table: [*]const u64) callconv(.c) u32;

// ---- helpers the generated code calls ------------------------------------

inline fn ld32(image: [*]u8, mask: u32, addr: i32) i32 {
    const p: *align(1) const i32 = @ptrCast(image + (@as(u32, @bitCast(addr)) & mask));
    return p.*;
}
inline fn st32(image: [*]u8, mask: u32, addr: i32, v: i32) void {
    const p: *align(1) i32 = @ptrCast(image + (@as(u32, @bitCast(addr)) & mask));
    p.* = v;
}

/// OP_CALL of a negative address: system call -1 - num, as the interpreter
/// does it.  `ps` is the caller's programStack.
pub fn syscall(vm: *Vm, ps: i32, num: i32) callconv(.c) i32 {
    const image = vm.dataBase.?;
    const mask: u32 = @bitCast(vm.dataMask);
    const saved_level = vm.callLevel;
    // save the stack to allow recursive VM entry
    vm.programStack = ps -% 4;
    st32(image, mask, ps +% 4, -1 -% num);
    // the VM's stack holds 32-bit ints; system calls take intptr_t
    var argarr: [16]isize = undefined;
    for (&argarr, 0..) |*a, j| a.* = ld32(image, mask, ps +% 4 +% cast(i32, j) * 4);
    const r: i32 = @truncate(vm.systemCall.?(&argarr));
    vm.callLevel = saved_level;
    return r;
}

/// OP_BLOCK_COPY, clipped to the data segment like the interpreter's.
pub fn blockCopy(vm: *Vm, dest: i32, src: i32, count: i32) callconv(.c) void {
    const image = vm.dataBase.?;
    const m: i32 = vm.dataMask;
    const srci: i32 = src & m;
    const desti: i32 = dest & m;
    var n: i32 = count;
    n = ((srci +% n) & m) - srci;
    n = ((desti +% n) & m) - desti;
    if (0 < n) {
        const len: usize = cast(usize, n);
        @memmove(image[cast(usize, desti)..][0..len], image[cast(usize, srci)..][0..len]);
    }
}

// ---- executable memory ---------------------------------------------------------

const posix = std.posix;
const is_windows = builtin.os.tag == .windows;
const is_darwin = builtin.os.tag.isDarwin();

const win = struct {
    const MEM_COMMIT = 0x1000;
    const MEM_RESERVE = 0x2000;
    const MEM_RELEASE = 0x8000;
    const PAGE_READWRITE = 0x04;
    const PAGE_EXECUTE_READ = 0x20;
    extern "kernel32" fn VirtualAlloc(addr: ?*anyopaque, size: usize, typ: u32, protect: u32) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn VirtualProtect(addr: *anyopaque, size: usize, new: u32, old: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn VirtualFree(addr: *anyopaque, size: usize, typ: u32) callconv(.winapi) c_int;
    extern "kernel32" fn FlushInstructionCache(process: ?*anyopaque, addr: *const anyopaque, size: usize) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) ?*anyopaque;
};

const c = struct {
    extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) *anyopaque;
    extern "c" fn mprotect(addr: *anyopaque, len: usize, prot: c_int) c_int;
    extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;
    extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
    extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;
    extern "c" fn __clear_cache(start: *anyopaque, end: *anyopaque) void;
};
const PROT_READ = 1;
const PROT_WRITE = 2;
const PROT_EXEC = 4;
const MAP_PRIVATE = 2;
const MAP_ANON: c_int = if (is_darwin) 0x1000 else 0x20;
const MAP_JIT: c_int = 0x800; // macOS

/// Apple Silicon: code pages are MAP_JIT and switch per thread between
/// writable and executable; elsewhere they are written, then made RX.
const darwin_jit = is_darwin and builtin.cpu.arch == .aarch64;

/// Writable memory for `size` bytes of code, later passed to `finish`.
fn allocExec(size: usize) ?[*]u8 {
    if (is_windows) return win.VirtualAlloc(null, size, win.MEM_COMMIT | win.MEM_RESERVE, win.PAGE_READWRITE);
    const flags = MAP_PRIVATE | MAP_ANON | (if (darwin_jit) MAP_JIT else 0);
    const prot = PROT_READ | PROT_WRITE | (if (darwin_jit) PROT_EXEC else 0);
    const p = c.mmap(null, size, prot, flags, -1, 0);
    if (@intFromPtr(p) == std.math.maxInt(usize)) return null; // MAP_FAILED
    if (darwin_jit) c.pthread_jit_write_protect_np(0);
    return @ptrCast(p);
}

/// Make written code executable (and only that).
fn finishExec(p: [*]u8, size: usize) bool {
    if (is_windows) {
        var old: u32 = 0;
        if (win.VirtualProtect(p, size, win.PAGE_EXECUTE_READ, &old) == 0) return false;
        _ = win.FlushInstructionCache(win.GetCurrentProcess(), p, size);
        return true;
    }
    if (darwin_jit) {
        c.pthread_jit_write_protect_np(1);
        c.sys_icache_invalidate(p, size);
        return true;
    }
    if (builtin.cpu.arch == .aarch64) c.__clear_cache(p, p + size);
    return c.mprotect(p, size, PROT_READ | PROT_EXEC) == 0;
}

fn freeExec(p: [*]u8, size: usize) void {
    if (is_windows) {
        _ = win.VirtualFree(p, 0, win.MEM_RELEASE);
    } else _ = c.munmap(p, size);
}

/// vm.destroy: free the code.  (vm.codeLength is its size.)
fn destroy(vm: *Vm) callconv(.c) void {
    if (vm.codeBase) |p| freeExec(p, cast(usize, vm.codeLength));
    vm.codeBase = null;
    vm.destroy = null;
}

// ---- compiling -------------------------------------------------------------------

/// Compile the QVM.  On failure (out of memory) vm.compiled is reset to 0
/// and the loader falls back to the interpreter; invalid bytecode is an
/// error, as in VM_PrepareInterpreter.
export fn VM_Compile(vm: *Vm, header: *t.Header) void {
    compile(vm, header) catch |e| {
        t.Com_Printf("VM_Compile: %s, using the interpreter\n", @errorName(e).ptr);
        vm.compiled = 0;
    };
}

fn compile(vm: *Vm, header: *t.Header) !void {
    const gpa = std.heap.c_allocator;
    const code_len: usize = cast(usize, header.codeLength);
    const count: usize = cast(usize, header.instructionCount);
    const code: [*]const u8 = @as([*]const u8, @ptrCast(header)) + cast(usize, header.codeOffset);

    const ops = try gpa.alloc(Op, count);
    defer gpa.free(ops);
    const args = try gpa.alloc(i32, count);
    defer gpa.free(args);
    const ret_pc = try gpa.alloc(i32, count);
    defer gpa.free(ret_pc);

    // decode and validate, as VM_PrepareInterpreter does
    var pc: usize = 0;
    for (0..count) |n| {
        if (code_len <= pc) t.Com_Error(t.ERR_FATAL, "VM_Compile: pc > header->codeLength");
        const op: Op = @fromBackingInt(code[pc]);
        pc += 1;
        ops[n] = op;
        args[n] = 0;
        switch (op.operandSize()) {
            4 => {
                if (code_len < pc + 4) t.Com_Error(t.ERR_FATAL, "VM_Compile: pc > header->codeLength");
                args[n] = std.mem.readInt(i32, code[pc..][0..4], .little);
                pc += 4;
            },
            1 => {
                if (code_len < pc + 1) t.Com_Error(t.ERR_FATAL, "VM_Compile: pc > header->codeLength");
                args[n] = code[pc];
                pc += 1;
            },
            else => {},
        }
        ret_pc[n] = cast(i32, pc);
        if (op.isBranch() and (args[n] < 0 or count <= args[n]))
            t.Com_Error(t.ERR_DROP, "VM_Compile: branch target out of range");
    }

    const prog: Program = .{
        .ops = ops,
        .args = args,
        .ret_pc = ret_pc,
        .count = cast(u32, count),
        .data_mask = @bitCast(vm.dataMask),
        .vm = vm,
    };
    var out = try translate(gpa, &prog);
    defer out.deinit(gpa);

    // code, then the jump table: native address of every instruction
    const table_off = std.mem.alignForward(usize, out.code.len, 8);
    const size = table_off + count * 8;
    const mem = allocExec(size) orelse return error.OutOfMemory;
    errdefer freeExec(mem, size);
    @memcpy(mem[0..out.code.len], out.code);
    backend.linkTable(mem, out.code.len, table_off, out.table_refs);
    const table: [*]align(1) u64 = @ptrCast(mem + table_off);
    const ips = vm.instructionPointers.?;
    for (out.offsets[0..count], 0..) |o, n| {
        table[n] = @intFromPtr(mem) + o;
        ips[n] = cast(c_int, o);
    }
    if (!finishExec(mem, size)) return error.OutOfMemory;
    vm.codeBase = mem;
    vm.codeLength = cast(c_int, size);
    vm.destroy = destroy;
    if (vm_debugLevel != 0) t.Com_Printf("VM file %s compiled to %i bytes of code\n", &vm.name, cast(c_int, size));
}

fn translate(gpa: std.mem.Allocator, prog: *const Program) !backend.Output {
    if (builtin.cpu.arch == .x86_64 and !refuse_all) {
        if (try flow.analyze(gpa, prog)) |found| {
            var f = found;
            defer f.deinit(gpa);
            n_fast += 1;
            return fast.compile(gpa, prog, &f);
        }
        t.Com_Printf("VM file %s has an unusual shape: it gets slower code\n", &prog.vm.name);
    }
    return backend.compile(gpa, prog);
}

/// Run vmMain(args[0], args[1..10]) and return its result.  May be entered
/// recursively through a system call.
export fn VM_CallCompiled(vm: *Vm, args: [*]const c_int) c_int {
    const image = vm.dataBase.?;
    const mask: u32 = @bitCast(vm.dataMask);
    const stack_on_entry = vm.programStack;

    // the frame vmMain is called with, as the interpreter sets it up
    const ps = stack_on_entry -% 48;
    var k: i32 = 9;
    while (0 <= k) : (k -= 1) st32(image, mask, ps +% 8 +% k * 4, args[cast(usize, k)]);
    st32(image, mask, ps +% 4, 0); // return stack
    st32(image, mask, ps, -1);

    vm.callLevel = 0;
    vm_debugLevel = 0; // VM_Debug(0)

    var opstack: [OPSTACK_SLOTS]i32 = @splat(0);
    const entry: Entry = @ptrCast(@alignCast(vm.codeBase.?)); // (page-aligned)
    const table_len: usize = cast(usize, vm.instructionPointersLength) / 4 * 8;
    const table: [*]const u64 = @ptrCast(@alignCast(vm.codeBase.? + cast(usize, vm.codeLength) - table_len));
    const r = entry(image, &opstack, ps, table);
    switch (r) {
        0...255 => {},
        @backingInt(Status.bad_call) => t.Com_Error(t.ERR_DROP, "VM program counter out of range in OP_CALL"),
        @backingInt(Status.bad_jump) => t.Com_Error(t.ERR_DROP, "VM program counter out of range in OP_JUMP"),
        @backingInt(Status.div) => t.Com_Error(t.ERR_DROP, "VM integer division error"),
        @backingInt(Status.overflow) => t.Com_Error(t.ERR_DROP, "VM call stack overflow"),
        else => t.Com_Error(t.ERR_DROP, "VM_CallCompiled: bad status %u", r),
    }
    if (r != 1) t.Com_Error(t.ERR_DROP, "Compiled VM error: opStack = %u", r);
    vm.programStack = stack_on_entry;
    return opstack[1];
}
