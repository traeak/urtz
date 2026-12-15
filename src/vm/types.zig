//! QVM types shared with the C engine: `vm_t` (code/qcommon/vm_local.h),
//! `vmHeader_t` (qfiles.h) and the opcodes.  `Vm` must keep vm_t's exact
//! layout: the rest of the engine uses the C struct.  test/vm_layout.c + the test below check every offset.
const std = @import("std");

pub const MAX_QPATH = 64;

pub const SystemCall = *const fn (args: [*]isize) callconv(.c) isize;

pub const Symbol = extern struct {
    next: ?*Symbol,
    symValue: c_int,
    profileCount: c_int,
    symName: [1]u8, // variable sized, NUL-terminated
};

pub const Vm = extern struct {
    // offsets 0 and 8 are used by the JIT (VM_OFFSET_PROGRAM_STACK/SYSTEM_CALL)
    programStack: c_int,
    systemCall: ?SystemCall,

    name: [MAX_QPATH]u8,

    // native (dll) modules
    dllHandle: ?*anyopaque,
    entryPoint: ?*anyopaque, // intptr_t (*)(int callNum, ...), called from vm_call.c
    destroy: ?*const fn (self: *Vm) callconv(.c) void,

    currentlyInterpreting: c_int,

    compiled: c_int,
    codeBase: ?[*]u8,
    codeLength: c_int,

    instructionPointers: ?[*]c_int,
    instructionPointersLength: c_int,

    dataBase: ?[*]u8,
    dataMask: c_int,

    stackBottom: c_int,

    numSymbols: c_int,
    symbols: ?*Symbol,

    callLevel: c_int,
    breakFunction: c_int,
    breakCount: c_int,

    fqpath: [MAX_QPATH + 1]u8,

    jumpTableTargets: ?[*]u8,
    numJumpTableTargets: c_int,

    pub fn nameSlice(vm: *const Vm) []const u8 {
        return std.mem.sliceTo(&vm.name, 0);
    }
};

pub const VM_MAGIC: c_int = 0x12721444;
pub const VM_MAGIC_VER2: c_int = 0x12721445;

pub const Header = extern struct {
    vmMagic: c_int,
    instructionCount: c_int,
    codeOffset: c_int,
    codeLength: c_int,
    dataOffset: c_int,
    dataLength: c_int,
    litLength: c_int,
    bssLength: c_int,
    jtrgLength: c_int, // VM_MAGIC_VER2 only
};

pub const Op = enum(u8) {
    undef,
    ignore,
    @"break",
    enter,
    leave,
    call,
    push,
    pop,
    @"const",
    local,
    jump,
    eq,
    ne,
    lti,
    lei,
    gti,
    gei,
    ltu,
    leu,
    gtu,
    geu,
    eqf,
    nef,
    ltf,
    lef,
    gtf,
    gef,
    load1,
    load2,
    load4,
    store1,
    store2,
    store4,
    arg,
    block_copy,
    sex8,
    sex16,
    negi,
    add,
    sub,
    divi,
    divu,
    modi,
    modu,
    muli,
    mulu,
    band,
    bor,
    bxor,
    bcom,
    lsh,
    rshi,
    rshu,
    negf,
    addf,
    subf,
    divf,
    mulf,
    cvif,
    cvfi,
    _,

    /// Bytes of operand following the opcode in a .qvm.
    pub fn operandSize(op: Op) usize {
        return switch (op) {
            .enter, .@"const", .local, .leave, .eq, .ne, .lti, .lei, .gti, .gei, .ltu, .leu, .gtu, .geu, .eqf, .nef, .ltf, .lef, .gtf, .gef, .block_copy => 4,
            .arg => 1,
            else => 0,
        };
    }

    pub fn isBranch(op: Op) bool {
        return @backingInt(op) >= @backingInt(Op.eq) and @backingInt(op) <= @backingInt(Op.gef);
    }
};

// ---- engine (C) -------------------------------------------------------------

pub const ERR_FATAL: c_int = 0;
pub const ERR_DROP: c_int = 1;
pub const h_high: c_int = 0;

pub extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
/// longjmps out (or exits): never returns.  Callers keep no `defer` or
/// allocator state on the stack across it.
pub extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
pub extern fn Hunk_Alloc(size: c_int, pref: c_int) ?*anyopaque;

test "Vm layout matches vm_t" {
    const ref = struct {
        extern const urt_vm_layout: [24]usize;
    };
    const fields = [_][]const u8{
        "programStack", "systemCall",       "name",                  "dllHandle",
        "entryPoint",   "destroy",          "currentlyInterpreting", "compiled",
        "codeBase",     "codeLength",       "instructionPointers",   "instructionPointersLength",
        "dataBase",     "dataMask",         "stackBottom",           "numSymbols",
        "symbols",      "callLevel",        "breakFunction",         "breakCount",
        "fqpath",       "jumpTableTargets", "numJumpTableTargets",
    };
    inline for (fields, 0..) |f, i| {
        try std.testing.expectEqual(ref.urt_vm_layout[i], @offsetOf(Vm, f));
    }
    try std.testing.expectEqual(ref.urt_vm_layout[23], @sizeOf(Vm));
}
