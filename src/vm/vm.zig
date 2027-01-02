//! QVM loader and VM table: Zig replacement for code/qcommon/vm.c.
//!
//! Exports the same C ABI (VM_Create, VM_Free, VM_ArgPtr, currentVM, ...).
//! The variadic entry points, VM_Call and VM_DllSyscall, stay in C
//! (code/qcommon/vm_call.c) and call VM_CallArgs here; Zig's support for
//! defining C-variadic functions does not cover every target we build.
//!
//! Not as in the C: a restart refuses a .qvm that isn't the one that was loaded.
//! It keeps the code and the memory of that one, so the C wrote past them if the
//! new one was larger, and ran the old code with the new data if it wasn't.
//!
//! URT_VMTRACE=<file> logs every VM entry and system call (first arguments
//! and result) to compare VM implementations call by call.
const std = @import("std");
const cast = @import("cast").cast;
const t = @import("types.zig");
const vmargs = @import("args.zig");
const Vm = t.Vm;
const options = @import("vm_options");

// ---- engine (C) ---------------------------------------------------------------

const Cvar = extern struct {
    name: ?[*:0]u8,
    string: ?[*:0]u8,
    resetString: ?[*:0]u8,
    latchedString: ?[*:0]u8,
    flags: c_int,
    modified: c_int,
    modificationCount: c_int,
    value: f32,
    integer: c_int,
    next: ?*Cvar,
    hashNext: ?*Cvar,
};
const CVAR_ARCHIVE = 1;
const VMI_NATIVE: c_int = 0;
const VMI_BYTECODE: c_int = 1;
const VMI_COMPILED: c_int = 2;

extern fn Cvar_Get(name: [*:0]const u8, value: [*:0]const u8, flags: c_int) ?*Cvar;
extern fn Cmd_AddCommand(name: [*:0]const u8, f: *const fn () callconv(.c) void) void;
extern fn FS_ReadFile(path: [*:0]const u8, buffer: *?*anyopaque) c_int;
extern fn FS_FreeFile(buffer: ?*anyopaque) void;
extern fn Hunk_MemoryRemaining() c_int;
extern fn COM_Parse(data_p: *?[*:0]u8) [*:0]u8;
extern fn Sys_LoadDll(name: [*:0]const u8, fqpath: [*]u8, entryPoint: *?*anyopaque, systemcalls: *const anyopaque) ?*anyopaque;
extern fn Sys_UnloadDll(handle: ?*anyopaque) void;
extern var com_developer: ?*Cvar;

// vm_call.c
extern fn VM_DllSyscall(arg: isize, ...) callconv(.c) isize;
extern fn VM_CallDll(vm: *Vm, callnum: c_int, args: [*]const c_int) isize;
// jit.zig, when built (-Dqvm-jit)
extern fn VM_Compile(vm: *Vm, header: *t.Header) void;
extern fn VM_CallCompiled(vm: *Vm, args: [*]const c_int) c_int;
// interp.zig
extern fn VM_PrepareInterpreter(vm: *Vm, header: *t.Header) void;
extern fn VM_CallInterpreted(vm: *Vm, args: [*]const c_int) c_int;

const FILE = opaque {};
extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
extern fn fprintf(f: *FILE, fmt: [*:0]const u8, ...) c_int;
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

// ---- state --------------------------------------------------------------------

const MAX_VM = 3;
const STACK_SIZE = 0x20000;

export var currentVM: ?*Vm = null;
export var vm_debugLevel: c_int = 0;
/// Set around VM_Create by who wants to put something right in a .qvm's code
/// before it is compiled
export var vm_codeFix: ?*const fn (code: [*]u8, len: c_int) callconv(.c) void = null;
var lastVM: ?*Vm = null;
var vmTable: [MAX_VM]Vm = std.mem.zeroes([MAX_VM]Vm);

var trace_file: ?*FILE = null;
var trace_syscalls: [MAX_VM]?t.SystemCall = @splat(null);

fn traceSyscall(args: [*]isize) callconv(.c) isize {
    const vm = currentVM.?;
    const idx = (@intFromPtr(vm) - @intFromPtr(&vmTable)) / @sizeOf(Vm);
    const r = trace_syscalls[idx].?(args);
    _ = fprintf(trace_file.?, "S %s %ld %ld %ld %ld %ld = %ld\n", &vm.name, lo(args[0]), lo(args[1]), lo(args[2]), lo(args[3]), lo(args[4]), lo(r));
    return r;
}
fn lo(v: isize) c_long {
    return @as(i32, @truncate(v));
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch return;
    t.Com_Printf("%s", s.ptr);
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch "VM error";
    t.Com_Error(t.ERR_FATAL, "%s", s.ptr);
}

/// The same, but only the match ends
fn drop(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch "VM error";
    t.Com_Error(t.ERR_DROP, "%s", s.ptr);
}

// ---- API ----------------------------------------------------------------------

export fn VM_Debug(level: c_int) void {
    vm_debugLevel = level;
}

export fn VM_Init() void {
    _ = Cvar_Get("vm_cgame", "2", CVAR_ARCHIVE); // !@# SHIP WITH SET TO 2
    _ = Cvar_Get("vm_game", "2", CVAR_ARCHIVE);
    _ = Cvar_Get("vm_ui", "2", CVAR_ARCHIVE);
    Cmd_AddCommand("vmprofile", vmProfile);
    Cmd_AddCommand("vminfo", vmInfo);
    vmTable = std.mem.zeroes([MAX_VM]Vm);
}

/// Last symbol at or before `value` (a code offset).
fn findSymbol(vm: *Vm, value: c_int) ?*t.Symbol {
    var sym = vm.symbols orelse return null;
    while (sym.next) |n| {
        if (value < n.symValue) break;
        sym = n;
    }
    return sym;
}

fn symName(sym: *t.Symbol) [*:0]u8 {
    return @ptrCast(&sym.symName);
}

/// "name" or "name+offset" for a program counter value.
export fn VM_ValueToSymbol(vm: *Vm, value: c_int) [*:0]const u8 {
    const S = struct {
        var text: [1024]u8 = undefined;
    };
    const sym = findSymbol(vm, value) orelse return "NO SYMBOLS";
    if (value == sym.symValue) return symName(sym);
    return (std.fmt.bufPrintSentinel(&S.text, "{s}+{d}", .{ std.mem.span(symName(sym)), value - sym.symValue }, 0) catch return symName(sym)).ptr;
}

/// For profiling: the symbol behind this value.
export fn VM_ValueToFunctionSymbol(vm: *Vm, value: c_int) *t.Symbol {
    const S = struct {
        var null_sym: t.Symbol = std.mem.zeroes(t.Symbol);
    };
    return findSymbol(vm, value) orelse &S.null_sym;
}

export fn VM_SymbolToValue(vm: *Vm, symbol: [*:0]const u8) c_int {
    var sym = vm.symbols;
    while (sym) |s| : (sym = s.next) {
        if (std.mem.orderZ(u8, symName(s), symbol) == .eq) return s.symValue;
    }
    return 0;
}

fn parseHex(text: [*:0]const u8) c_int {
    var value: c_int = 0;
    for (std.mem.span(text)) |ch| {
        const d: c_int = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => continue,
        };
        value = value *% 16 +% d;
    }
    return value;
}

/// vm/<name>.map, developer only.
fn loadSymbols(vm: *Vm) void {
    const dev = com_developer orelse return;
    if (dev.integer == 0) return;

    var name = vm.nameSlice();
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| name = name[0..dot];
    var path_buf: [t.MAX_QPATH]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "vm/{s}.map", .{name}, 0) catch return;
    var file: ?*anyopaque = null;
    _ = FS_ReadFile(path, &file);
    const mapfile = file orelse {
        print("Couldn't load symbol file: {s}\n", .{path});
        return;
    };

    const n_instructions = vm.instructionPointersLength >> 2;
    var text: ?[*:0]u8 = @ptrCast(mapfile);
    var prev: *?*t.Symbol = &vm.symbols;
    var count: c_int = 0;
    while (true) {
        var token = COM_Parse(&text);
        if (token[0] == 0) break;
        if (parseHex(token) != 0) {
            _ = COM_Parse(&text);
            _ = COM_Parse(&text);
            continue; // only load code segment values
        }
        token = COM_Parse(&text);
        if (token[0] == 0) {
            print("WARNING: incomplete line at end of file\n", .{});
            break;
        }
        var value = parseHex(token);
        token = COM_Parse(&text);
        if (token[0] == 0) {
            print("WARNING: incomplete line at end of file\n", .{});
            break;
        }
        const chars = std.mem.len(token);
        const sym: *t.Symbol = @ptrCast(@alignCast(t.Hunk_Alloc(cast(c_int, @sizeOf(t.Symbol) + chars), t.h_high).?));
        prev.* = sym;
        prev = &sym.next;
        sym.next = null;
        // convert value from an instruction number to a code offset
        if (0 <= value and value < n_instructions) value = vm.instructionPointers.?[cast(usize, value)];
        sym.symValue = value;
        sym.profileCount = 0;
        @memcpy(symName(sym)[0 .. chars + 1], token[0 .. chars + 1]);
        count += 1;
    }
    vm.numSymbols = count;
    print("{d} symbols parsed from {s}\n", .{ count, path });
    FS_FreeFile(mapfile);
}

/// Which file each was made of: a restart keeps its code and its memory, which
/// only fit that one
const Made = struct { len: c_int = -1, hash: u64 = 0 };
var made: [MAX_VM]Made = @splat(.{});

fn indexOf(vm: *const Vm) usize {
    return (@intFromPtr(vm) - @intFromPtr(&vmTable)) / @sizeOf(Vm);
}

/// Load vm/<name>.qvm and (re)initialise the data segment.
fn loadQvm(vm: *Vm, alloc: bool) ?*t.Header {
    var path_buf: [t.MAX_QPATH]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "vm/{s}.qvm", .{vm.nameSlice()}, 0) catch "vm/?.qvm";
    print("Loading vm file {s}...\n", .{path});
    var file: ?*anyopaque = null;
    const len = FS_ReadFile(path, &file);
    const header: *t.Header = @ptrCast(@alignCast(file orelse {
        print("Failed.\n", .{});
        VM_Free(vm);
        return null;
    }));
    const now: Made = .{ .len = len, .hash = std.hash.Wyhash.hash(0, @as([*]const u8, @ptrCast(header))[0..cast(usize, len)]) };
    if (alloc) {
        made[indexOf(vm)] = now;
    } else if (!std.meta.eql(now, made[indexOf(vm)])) {
        FS_FreeFile(header);
        VM_Free(vm);
        drop("{s} has changed since the map was loaded. Load the map again to use it.\n", .{path});
    }
    const words: [*]c_int = @ptrCast(header);

    const magic = std.mem.littleToNative(c_int, header.vmMagic);
    if (magic == t.VM_MAGIC_VER2) {
        print("...which has vmMagic VM_MAGIC_VER2\n", .{});
        for (0..@sizeOf(t.Header) / 4) |n| words[n] = std.mem.littleToNative(c_int, words[n]);
        if (header.jtrgLength < 0 or header.bssLength < 0 or header.dataLength < 0 or header.litLength < 0 or header.codeLength <= 0) {
            VM_Free(vm);
            fatal("{s} has bad header", .{path});
        }
    } else if (magic == t.VM_MAGIC) {
        // the 1.32b header has no jtrgLength
        for (0..@sizeOf(t.Header) / 4 - 1) |n| words[n] = std.mem.littleToNative(c_int, words[n]);
        if (header.bssLength < 0 or header.dataLength < 0 or header.litLength < 0 or header.codeLength <= 0) {
            VM_Free(vm);
            fatal("{s} has bad header", .{path});
        }
    } else {
        VM_Free(vm);
        fatal("{s} does not have a recognisable magic number in its header", .{path});
    }

    // round up to the next power of 2 so all data operations can be masked
    const total = header.dataLength + header.litLength + header.bssLength;
    var shift: u5 = 0;
    while ((@as(c_int, 1) << shift) < total) shift += 1;
    const data_len: c_int = @as(c_int, 1) << shift;

    // +4: an unaligned 2/4-byte access at the last masked address stays
    // inside the allocation (interp.zig)
    if (alloc) {
        vm.dataBase = @ptrCast(t.Hunk_Alloc(data_len + 4, t.h_high).?);
        vm.dataMask = data_len - 1;
    } else {
        @memset(vm.dataBase.?[0..cast(usize, data_len + 4)], 0);
    }

    const file_bytes: [*]const u8 = @ptrCast(header);
    const init_len: usize = cast(usize, header.dataLength + header.litLength);
    const data_off: usize = cast(usize, header.dataOffset);
    @memcpy(vm.dataBase.?[0..init_len], file_bytes[data_off..][0..init_len]);
    swapWords(vm.dataBase.?, cast(usize, header.dataLength));

    if (header.vmMagic == t.VM_MAGIC_VER2) {
        vm.numJumpTableTargets = header.jtrgLength >> 2;
        print("Loading {d} jump table targets\n", .{vm.numJumpTableTargets});
        const jlen: usize = cast(usize, header.jtrgLength);
        if (alloc) {
            vm.jumpTableTargets = @ptrCast(t.Hunk_Alloc(header.jtrgLength, t.h_high).?);
        } else {
            @memset(vm.jumpTableTargets.?[0..jlen], 0);
        }
        @memcpy(vm.jumpTableTargets.?[0..jlen], file_bytes[data_off + init_len ..][0..jlen]);
        swapWords(vm.jumpTableTargets.?, jlen);
    }
    return header;
}

fn swapWords(p: [*]u8, len: usize) void {
    if (@import("builtin").cpu.arch.endian() == .little) return;
    var n: usize = 0;
    while (n + 4 <= len) : (n += 4) {
        const w: *align(1) c_int = @ptrCast(p + n);
        w.* = std.mem.littleToNative(c_int, w.*);
    }
}

/// Reload the data but leave everything else in place, so a server can
/// map_restart without changing memory allocation.
export fn VM_Restart(vm: *Vm) ?*Vm {
    // DLLs can't be restarted in place
    if (vm.dllHandle != null) {
        var name: [t.MAX_QPATH]u8 = vm.name;
        var syscalls = vm.systemCall.?;
        if (syscalls == traceSyscall) syscalls = trace_syscalls[indexOf(vm)].?;
        VM_Free(vm);
        return VM_Create(@ptrCast(&name), syscalls, VMI_NATIVE);
    }
    print("VM_Restart()\n", .{});
    const header = loadQvm(vm, false) orelse {
        t.Com_Error(t.ERR_DROP, "VM_Restart failed.\n");
    };
    FS_FreeFile(header);
    return vm;
}

/// Load `module` as a native library (VMI_NATIVE) or a .qvm, compiled when
/// the JIT is built and asked for, interpreted otherwise.
export fn VM_Create(module: ?[*:0]const u8, systemCalls: ?t.SystemCall, interpret_in: c_int) ?*Vm {
    const mod = module orelse t.Com_Error(t.ERR_FATAL, "VM_Create: bad parms");
    const syscalls = systemCalls orelse t.Com_Error(t.ERR_FATAL, "VM_Create: bad parms");
    if (mod[0] == 0) t.Com_Error(t.ERR_FATAL, "VM_Create: bad parms");
    var interpret = interpret_in;

    const remaining = Hunk_MemoryRemaining();
    const mod_s = std.mem.span(mod);

    // see if we already have the VM
    for (&vmTable) |*v| {
        if (std.ascii.eqlIgnoreCase(v.nameSlice(), mod_s)) return v;
    }
    // find a free one
    const idx = for (&vmTable, 0..) |*v, n| {
        if (v.name[0] == 0) break n;
    } else t.Com_Error(t.ERR_FATAL, "VM_Create: no free vm_t");
    const vm = &vmTable[idx];

    const n = @min(mod_s.len, vm.name.len - 1);
    @memcpy(vm.name[0..n], mod_s[0..n]);
    vm.name[n] = 0;
    vm.systemCall = syscalls;
    if (getenv("URT_VMTRACE")) |path| {
        if (trace_file == null) trace_file = fopen(path, "w");
        if (trace_file != null) {
            trace_syscalls[idx] = syscalls;
            vm.systemCall = traceSyscall;
        }
    }

    if (interpret == VMI_NATIVE) {
        // try to load as a system dll
        print("Loading dll file {s}.\n", .{vm.nameSlice()});
        vm.dllHandle = Sys_LoadDll(mod, &vm.fqpath, &vm.entryPoint, @ptrCast(&VM_DllSyscall));
        if (vm.dllHandle != null) return vm;
        print("Failed to load dll, looking for qvm.\n", .{});
        interpret = VMI_COMPILED;
    }

    const header = loadQvm(vm, true) orelse return null;
    if (vm_codeFix) |fix| fix(@as([*]u8, @ptrCast(header)) + cast(usize, header.codeOffset), header.codeLength);

    // jump targets, filled in by the compile/prepare functions
    vm.instructionPointersLength = header.instructionCount * 4;
    vm.instructionPointers = @ptrCast(@alignCast(t.Hunk_Alloc(vm.instructionPointersLength, t.h_high).?));
    vm.codeLength = header.codeLength;

    vm.compiled = 0;
    if (VMI_COMPILED <= interpret) {
        if (options.qvm_jit) {
            vm.compiled = 1;
            VM_Compile(vm, header);
        } else {
            print("Architecture doesn't have a bytecode compiler, using interpreter\n", .{});
        }
    }
    // VM_Compile may have reset vm.compiled if compilation failed
    if (vm.compiled == 0) VM_PrepareInterpreter(vm, header);

    FS_FreeFile(header);
    loadSymbols(vm);

    // the stack is implicitly at the end of the image
    vm.programStack = vm.dataMask + 1;
    vm.stackBottom = vm.programStack - STACK_SIZE;

    print("{s} loaded in {d} bytes on the hunk\n", .{ mod_s, remaining - Hunk_MemoryRemaining() });
    return vm;
}

export fn VM_Free(vm: *Vm) void {
    if (vm.destroy) |d| d(vm);
    if (vm.dllHandle != null) Sys_UnloadDll(vm.dllHandle);
    vm.* = std.mem.zeroes(Vm); // the hunk frees the rest
    currentVM = null;
    lastVM = null;
}

export fn VM_Clear() void {
    for (&vmTable) |*vm| {
        // (the hunk is being cleared, but compiled code isn't on it)
        if (vm.destroy) |d| d(vm);
        if (vm.dllHandle != null) Sys_UnloadDll(vm.dllHandle);
        vm.* = std.mem.zeroes(Vm);
    }
    currentVM = null;
    lastVM = null;
}

fn argPtr(vm: *Vm, v: isize) ?*anyopaque {
    // a native module has no data segment (dataBase 0): its arguments are
    // real pointers
    const base = @intFromPtr(vm.dataBase);
    const off: usize = if (vm.entryPoint != null) @bitCast(v) else @as(usize, @bitCast(v)) & cast(usize, vm.dataMask);
    return @ptrFromInt(base +% off);
}

export fn VM_ArgPtr(intValue: isize) ?*anyopaque {
    if (intValue == 0) return null;
    // currentVM is missing on reconnect
    const vm = currentVM orelse return null;
    return argPtr(vm, intValue);
}

export fn VM_ExplicitArgPtr(vm: *Vm, intValue: isize) ?*anyopaque {
    if (intValue == 0) return null;
    if (currentVM == null) return null; // as the C did
    return argPtr(vm, intValue);
}

// checked arguments for the system-call handlers: see args.zig
export fn VM_ArgBlock(call: isize, addr: isize, len: isize) ?*anyopaque {
    return vmargs.block(currentVM orelse return null, call, addr, len);
}

export fn VM_ArgArray(call: isize, addr: isize, count: isize, size: isize) ?*anyopaque {
    return vmargs.array(currentVM orelse return null, call, addr, count, size);
}

export fn VM_ArgString(call: isize, addr: isize) ?[*:0]const u8 {
    return vmargs.string(currentVM orelse return null, call, addr);
}

export fn VM_ArgStringN(call: isize, addr: isize, n: isize) ?[*]const u8 {
    return vmargs.stringN(currentVM orelse return null, call, addr, n);
}

export fn VM_ArgRoom(call: isize, addr: isize) c_int {
    return vmargs.room(currentVM orelse return std.math.maxInt(c_int), call, addr);
}

/// A string returned by vmMain (GAME_CLIENT_CONNECT's denial message).
export fn VM_ExplicitArgString(vm: *Vm, addr: isize) ?[*:0]const u8 {
    if (currentVM == null) return null; // as VM_ExplicitArgPtr
    return vmargs.string(vm, -1, addr);
}

/// VM_Call's body (vm_call.c unpacks the varargs): run vmMain(callnum, args[0..10]).
export fn VM_CallArgs(vm_in: ?*Vm, callnum: c_int, args: [*]const c_int) isize {
    const vm = vm_in orelse t.Com_Error(t.ERR_FATAL, "VM_Call with NULL vm");
    const old = currentVM;
    currentVM = vm;
    lastVM = vm;
    if (vm_debugLevel != 0) print("VM_Call( {d} )\n", .{callnum});

    var r: isize = undefined;
    if (vm.entryPoint != null) {
        r = VM_CallDll(vm, callnum, args);
    } else {
        var a: [11]c_int = undefined;
        a[0] = callnum;
        @memcpy(a[1..], args[0..10]);
        r = if (options.qvm_jit and vm.compiled != 0) VM_CallCompiled(vm, &a) else VM_CallInterpreted(vm, &a);
    }
    if (trace_file) |f| _ = fprintf(f, "C %s %d = %ld\n", &vm.name, callnum, lo(r));
    if (old != null) currentVM = old;
    return r;
}

// ---- console commands -----------------------------------------------------------

fn vmProfile() callconv(.c) void {
    const vm = lastVM orelse return;
    if (vm.numSymbols == 0) return;
    const gpa = std.heap.c_allocator;
    const sorted = gpa.alloc(*t.Symbol, cast(usize, vm.numSymbols)) catch return;
    defer gpa.free(sorted);
    var total: f64 = 0;
    var sym = vm.symbols;
    for (sorted) |*s| {
        s.* = sym.?;
        total += cast(f64, s.*.profileCount);
        sym = s.*.next;
    }
    std.sort.pdq(*t.Symbol, sorted, {}, struct {
        fn lt(_: void, a: *t.Symbol, b: *t.Symbol) bool {
            return a.profileCount < b.profileCount;
        }
    }.lt);
    for (sorted) |s| {
        const perc: c_int = if (0 < total) cast(c_int, 100.0 * cast(f64, s.profileCount) / total) else 0;
        print("{d:>2}% {d:>9} {s}\n", .{ @as(u32, @bitCast(perc)), @as(u32, @bitCast(s.profileCount)), std.mem.span(symName(s)) });
        s.profileCount = 0;
    }
    print("    {d:>9.0} total\n", .{total});
}

fn vmInfo() callconv(.c) void {
    print("Registered virtual machines:\n", .{});
    for (&vmTable) |*vm| {
        if (vm.name[0] == 0) break;
        print("{s} : ", .{vm.nameSlice()});
        if (vm.dllHandle != null) {
            print("native\n", .{});
            continue;
        }
        print("{s}\n", .{if (vm.compiled != 0) "compiled on load" else "interpreted"});
        // (unsigned: Zig prints a '+' on padded signed integers)
        print("    code length : {d:>7}\n", .{@as(u32, @bitCast(vm.codeLength))});
        print("    table length: {d:>7}\n", .{@as(u32, @bitCast(vm.instructionPointersLength))});
        print("    data length : {d:>7}\n", .{@as(u32, @bitCast(vm.dataMask + 1))});
    }
}

/// Debugging aid for VM implementations: append a system call to syscalls.log.
export fn VM_LogSyscalls(args: [*]c_int) void {
    const S = struct {
        var callnum: c_int = 0;
        var f: ?*FILE = null;
    };
    if (S.f == null) S.f = fopen("syscalls.log", "w");
    const f = S.f orelse return;
    S.callnum += 1;
    const base: [*]c_int = @ptrCast(@alignCast(currentVM.?.dataBase.?));
    _ = fprintf(f, "%i: %p (%i) = %i %i %i %i\n", S.callnum, @as(?*anyopaque, @ptrFromInt(cast(usize, @intFromPtr(args) - @intFromPtr(base)) / 4)), args[0], args[1], args[2], args[3], args[4]);
}
