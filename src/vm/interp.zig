//! QVM bytecode interpreter: Zig replacement for code/qcommon/vm_interpreted.c.
//!
//! Exports VM_PrepareInterpreter / VM_CallInterpreted with the C ABI and the
//! same observable behaviour as the C version (code/qcommon/vm_interpreted.c is
//! the differential reference), with these deliberate differences, none of
//! which a valid QVM can see:
//!   * every data access is masked into the data segment, including the
//!     programStack-relative ones (frame, OP_ARG, syscall args) the C left
//!     unchecked, and the operand stack is a 256-slot ring (cgame/ui QVMs
//!     come from servers).  Not everything a hostile QVM could do is
//!     checked: code that runs off the end of its code segment, and the
//!     engine's system calls themselves (pointer + length arguments);
//!   * branch, OP_JUMP and OP_CALL targets are checked against the
//!     instruction count (the C checked OP_CALL against the byte length),
//!     as is the return address reloaded after a system call;
//!   * integer division by zero and INT_MIN / -1 raise ERR_DROP instead of
//!     SIGFPE; OP_CVFI of NaN / out-of-range gives INT_MIN like x86;
//!     shift counts use their low 5 bits like x86.
//! Engine errors (Com_Error) longjmp out of here, so nothing on this path
//! uses `defer` or holds resources.
const std = @import("std");
const cast = @import("cast").cast;
const t = @import("types.zig");
const Vm = t.Vm;
const Op = t.Op;

extern var vm_debugLevel: c_int;

/// Code offset of the most recent system (trap) call, so the trace log can
/// tie a trap back to a line of the QVM disassembly.  Only meaningful
/// while the interpreter is inside a trap.
pub var last_syscall_pc: u32 = 0;

/// C-callable reader for `last_syscall_pc`, handed to the shim through
/// `qvm_engine.read_pc_hook` so the shim does not have to import this
/// module (and thereby drag the interpreter's externs into tools that
/// only run the native side).
pub fn lastSyscallPc() callconv(.c) u32 {
    return last_syscall_pc;
}

/// When set, every system call prints `TRAP <num> pc=<hex>` to stderr.
/// Lets a trap seen in the oracle trace be tied back to a specific line of
/// the QVM disassembly without polluting the compared trace itself.
pub var trace_syscalls: bool = false;

/// Debug aid: when this matches the pc of a system call, dump the raw arg
/// words and the vec3 each arg points at.  Trace operand identity should
/// be read off the machine, not inferred from disassembly text -- this is
/// what settles which struct field a given ARG slot actually carries.
/// Set with QVMREC_ARGPC=0x<hex>.
pub var dump_args_pc: u32 = 0xFFFF_FFFF;

/// Debug aid: when a call targets the function starting at this
/// instruction index, print `CALL <instr> from pc=<hex>` to stderr, tying a
/// helper back to the disassembly line that invoked it (the callee rarely
/// issues its own distinguishing traps).  Set with QVMREC_CALL=<decimal>.
pub var trace_call_instr: u32 = 0xFFFF_FFFF;

/// Fire `enter_fn()` once per OP_CALL whose target entry equals
/// `enter_instr`.  Used to snapshot VM state at a function's entry,
/// before it mutates anything.
pub var enter_instr: u32 = 0xFFFF_FFFF;
pub var dbg_calls: u32 = 0;
pub var enter_fn: ?*const fn () void = null;
/// Instruction index of the OP_CALL that most recently fired enter_fn.
pub var last_enter_caller_pc: u32 = 0;

/// Hardware-style watchpoint for the data segment: every OP_STORE4 whose
/// target lands in [watch_addr, watch_addr + watch_len) prints pc and
/// old/new words to stderr.  Used to replay ps.velocity / ps.origin
/// writes opcode by opcode (mandolin f39 clip/accelerate chain).
/// Current harness clock (ms) mirrored by the driver so watchpoint lines
/// can be attributed to a frame without interleaving the trap stream.
pub var frame_ms: i64 = -1;
/// When non-negative, every store4 executing at this pc dumps the enclosing
/// frame's locals and the QVM globals window (mechanism RE aid).
pub var watch_pc_dump: i32 = -1;
/// Upper local-slot bound for QVMREC_WPC frame dumps.  Frames can be far larger than the
/// 108-byte default window (the death camera's routine has a 344-byte frame), so the span is
/// configurable; widening it only prints more, it never changes execution.
pub var watch_dump_hi: i32 = 168;
pub var watch_gib_probe: bool = false;
pub var break_probe: bool = false;
var brk_scan_done: bool = false;
pub var dump_all_breakable: bool = false;
pub var watch_addr: i32 = 0;
pub var watch_len: i32 = 0;
/// Optional sink for watchpoint hits.  The stderr print cannot be attributed to a position in
/// the trap stream (its `frame_ms` mirror records where *within* a frame a store happened, not
/// which frame: on the `fire` run the stamps step 150,100,150,100,100,200 in an 800 ms cycle),
/// so pairing RNG writes with the traps that consumed them was impossible.  A driver that sets
/// this gets the same values in stream order, which makes "which draws precede this G_TRACE" a
/// lookup instead of an inference.
pub var watch_sink: ?*const fn (ms: i64, pc: u32, addr: u32, old: u32, new: u32) void = null;
/// When true every OP_STORE4 prints pc+addr (write-histogram forensics).
pub var store_trace_on: bool = false;
/// Stream-ordered counterpart of `store_trace_on`.  The stdout form cannot answer "which stores
/// built this trap's arguments", because the trap log and the store log go to two different files
/// and neither carries a frame marker - a window chosen on a guessed frame boundary yields tens of
/// thousands of apparently-clean records that simply missed the event.  A driver that routes stores
/// into the same stream as the traps gets ordering for free, which is what makes the shot's vector
/// writes findable at all.
pub var store_sink: ?*const fn (pc: u32, addr: u32, value: i32) void = null;
/// Optional pc window for `store_sink` (hi == 0 disables the filter).  Once the owning function of
/// a shot is known, this is what makes a whole-run trace affordable: 70k records per frame becomes a
/// few dozen, so the per-shot locals can be read out of one recording instead of one recording per
/// shot.  The stdout trace stays unfiltered - it is used for histograms, where the pc is the point.
pub var store_pc_lo: u32 = 0;
pub var store_pc_hi: u32 = 0;
/// Block-copy counterpart.  `VectorCopy` lowers to `OP_BLOCK_COPY`, so a store-only trace cannot see
/// a vec3 being moved at all - which is exactly how the shot's aim vector stayed invisible: the
/// spread sample writes were visible, the 12-byte copy feeding them was not.  Same pc window as
/// `store_pc_lo/hi`, because the point is to watch one function's copies across a whole run.
pub var blk_sink: ?*const fn (pc: u32, dst: u32, src: u32, len: u32, w0: u32, w1: u32, w2: u32) void = null;

/// Locate a field whose address is not otherwise observable from the trap stream, by scanning
/// the data segment for a value the harness already knows: pass the bit pattern of, say, the
/// player's origin.y (696.0, unchanged for the whole `fire` run) and it prints every matching
/// address plus that address's neighbourhood rendered as floats. Reading the neighbourhood is
/// what identifies the struct — origin sitting next to velocity, and viewangles at whatever
/// offset URT's playerState_t actually puts them at — instead of guessing the layout or
/// remembering an offset that may belong to a different build.
pub export fn VM_LocateAndDump(vm: *Vm, want: i32, back: i32, fwd: i32) void {
    const image = vm.dataBase.?;
    const mask: u32 = @bitCast(vm.dataMask);
    var a: i32 = 0;
    var hits: usize = 0;
    while (a < 0x200000) : (a += 4) {
        if (ld32(image, mask, a) != want) continue;
        hits += 1;
        std.debug.print("HIT addr={x} ({d})\n", .{ @as(u32, @bitCast(a)), a });
        // Offsets are taken modulo the hit so every printed word is a real 4-byte field of the
        // struct rather than a half-word straddling two of them; with an arbitrary `back` the
        // raw loop phase prints things like 0x43bc, which is the top half of 376.0 and reads as
        // a mystery integer.
        var o: i32 = -back + @mod(-back, 4);
        while (o <= fwd) : (o += 4) {
            const w: u32 = @bitCast(ld32(image, mask, a +% o));
            const fv: f32 = @bitCast(w);
            // Everything is printed, zeros included: for an idle player most of the struct IS
            // zero, and "runs of zeros around here" is what distinguishes padding from a field
            // that merely holds a small value.  The float column is blanked when the bits are
            // not a plausible float so an integer field does not read as a tiny number.
            const sane = fv == fv and @abs(fv) < 1.0e7 and @abs(fv) > 1.0e-6;
            if (sane) {
                std.debug.print("   {d:>5}: {x:>10} {d:>14.5}\n", .{ o, w, fv });
            } else {
                std.debug.print("   {d:>5}: {x:>10}   (int {d})\n", .{ o, w, @as(i32, @bitCast(w)) });
            }
        }
        if (hits >= 24) break;
    }
    std.debug.print("LOCATE done: {d} hits\n", .{hits});
}

fn dumpSyscallArgs(image: [*]u8, mask: u32, pc: u32, args: *const [16]isize) void {
    std.debug.print("  [syscall pc={x} args", .{pc});
    for (0..8) |j| {
        const w: u32 = @bitCast(@as(i32, @truncate(args[j])));
        std.debug.print(" {x}", .{w});
    }
    std.debug.print("]\n", .{});
    for (0..8) |j| {
        const a: i32 = @truncate(args[j]);
        if (a <= 0) continue;
        const v0: f32 = @bitCast(ld32(image, mask, a));
        const v1: f32 = @bitCast(ld32(image, mask, a +% 4));
        const v2: f32 = @bitCast(ld32(image, mask, a +% 8));
        std.debug.print("    arg[{d}] = {x} -> ({d:.4},{d:.4},{d:.4})  ints=({d},{d},{d})\n", .{
            j,
            @as(u32, @bitCast(a)),
            v0,
            v1,
            v2,
            @as(i32, @bitCast(ld32(image, mask, a))),
            @as(i32, @bitCast(ld32(image, mask, a +% 4))),
            @as(i32, @bitCast(ld32(image, mask, a +% 8))),
        });
    }
}

/// Translate the bytecode into one i32 per code byte: the opcode at each
/// instruction start, its operand in the next slot, branch operands turned
/// into code offsets.  Instruction numbers -> code offsets go to
/// vm.instructionPointers.
export fn VM_PrepareInterpreter(vm: *Vm, header: *t.Header) void {
    const code_len: usize = cast(usize, header.codeLength);
    const count: usize = cast(usize, header.instructionCount);
    const code: [*]const u8 = @as([*]const u8, @ptrCast(header)) + cast(usize, header.codeOffset);
    const out: [*]i32 = @ptrCast(@alignCast(t.Hunk_Alloc(vm.codeLength * 4, t.h_high).?));
    vm.codeBase = @ptrCast(out);
    const ips = vm.instructionPointers.?;

    var pc: usize = 0;
    for (0..count) |n| {
        if (code_len <= pc) t.Com_Error(t.ERR_FATAL, "VM_PrepareInterpreter: pc > header->codeLength");
        ips[n] = cast(c_int, pc);
        const op: Op = @fromBackingInt(cast(u8, code[pc]));
        out[pc] = code[pc];
        pc += 1;
        switch (op.operandSize()) {
            4 => {
                if (code_len < pc + 4) t.Com_Error(t.ERR_FATAL, "VM_PrepareInterpreter: pc > header->codeLength");
                out[pc] = std.mem.readInt(i32, code[pc..][0..4], .little);
                pc += 4;
            },
            1 => {
                if (code_len < pc + 1) t.Com_Error(t.ERR_FATAL, "VM_PrepareInterpreter: pc > header->codeLength");
                out[pc] = code[pc];
                pc += 1;
            },
            else => {},
        }
    }

    pc = 0;
    for (0..count) |_| {
        const op: Op = @fromBackingInt(cast(u8, code[pc]));
        pc += 1;
        if (op.isBranch()) {
            const target = out[pc];
            if (target < 0 or count <= target) t.Com_Error(t.ERR_DROP, "VM_PrepareInterpreter: branch target out of range");
            out[pc] = ips[cast(usize, target)];
        }
        pc += op.operandSize();
    }
}

const MAX_STACK = 256;

inline fn ld32(image: [*]u8, mask: u32, addr: i32) i32 {
    const p: *align(1) const i32 = @ptrCast(image + (@as(u32, @bitCast(addr)) & mask));
    return p.*;
}
inline fn st32(image: [*]u8, mask: u32, addr: i32, v: i32) void {
    const p: *align(1) i32 = @ptrCast(image + (@as(u32, @bitCast(addr)) & mask));
    p.* = v;
}
inline fn fetch(code: [*]const i32, pc: *u32) Op {
    const op: Op = @fromBackingInt(cast(u8, @as(u8, @truncate(@as(u32, @bitCast(code[pc.*]))))));
    pc.* += 1;
    return op;
}
inline fn f(v: i32) f32 {
    return @bitCast(v);
}
inline fn i(v: f32) i32 {
    return @bitCast(v);
}
inline fn u(v: i32) u32 {
    return @bitCast(v);
}
inline fn sh(v: i32) u5 {
    return @truncate(@as(u32, @bitCast(v)));
}

/// Run vmMain(args[0], args[1..10]) and return its result.  May be entered
/// recursively through a system call.
export fn VM_CallInterpreted(vm: *Vm, args: [*]const c_int) c_int {
    vm.currentlyInterpreting = 1;

    const stack_on_entry = vm.programStack;
    var ps: i32 = stack_on_entry;

    const image = vm.dataBase.?;
    const mask: u32 = @bitCast(vm.dataMask);
    const code: [*]const i32 = @ptrCast(@alignCast(vm.codeBase.?));
    const code_len: u32 = cast(u32, vm.codeLength);
    const ips = vm.instructionPointers.?;
    const n_instr: u32 = cast(u32, @divTrunc(vm.instructionPointersLength, 4));

    // Operand stack: a ring indexed by u8, so stray pushes/pops can only
    // scramble values, never memory.  `sp` is the top; C's &stack[1] on exit
    // is sp == 1.
    var stack: [MAX_STACK]i32 = @splat(0);
    var sp: u8 = 0;

    ps -%= 48;
    var k: i32 = 9;
    while (0 <= k) : (k -= 1) st32(image, mask, ps +% 8 +% k * 4, args[cast(usize, k)]);
    st32(image, mask, ps +% 4, 0); // return stack
    st32(image, mask, ps, -1); // terminates the loop on return

    vm.callLevel = 0;
    vm_debugLevel = 0; // VM_Debug(0)

    // Threaded dispatch: `inline else` gives every opcode its own copy of
    // the loop tail, so each ends in its own indirect jump to the next.
    var pc: u32 = 0;
    sw: switch (fetch(code, &pc)) {
        // OP_UNDEF, OP_IGNORE and unknown opcodes are no-ops, as in the C
        _ => continue :sw fetch(code, &pc),
        inline else => |op| {
            const r0 = stack[sp];
            const r1 = stack[sp -% 1];
            switch (op) {
                .@"break" => vm.breakCount += 1,
                .@"const" => {
                    sp +%= 1;
                    stack[sp] = code[pc];
                    pc += 4;
                },
                .local => {
                    sp +%= 1;
                    stack[sp] = code[pc] +% ps;
                    pc += 4;
                },
                .load4 => stack[sp] = ld32(image, mask, r0),
                .load2 => {
                    const p: *align(1) const u16 = @ptrCast(image + (u(r0) & mask));
                    stack[sp] = p.*;
                },
                .load1 => stack[sp] = image[u(r0) & mask],
                // UrT's QVMs make unaligned 2/4-byte accesses; the data segment
                // has 4 spare bytes past dataMask for one straddling the end.
                .store4 => {
                    if (store_trace_on) {
                        std.debug.print("WS {x} {x} {x}\n", .{ pc, r1, r0 });
                        if (store_sink) |sink| {
                            const p: u32 = @intCast(pc);
                            if (store_pc_hi == 0 or (p >= store_pc_lo and p < store_pc_hi)) {
                                sink(p, @intCast(r1), r0);
                            }
                        }
                    }
                    if (watch_pc_dump == pc) {
                        std.debug.print("WPD ms={d} ps={x} addr={x} val={d:.5}", .{ frame_ms, ps, r1, @as(f32, @bitCast(r0)) });
                        var xi: i32 = 0;
                        while (xi < 4) : (xi += 1) {
                            const xw = ld32(image, mask, 0x5234 +% xi * 4);
                            std.debug.print(" x{d}={x}", .{ xi, xw });
                        }
                        std.debug.print(" locals:", .{});
                        std.debug.print(" INTS", .{});
                        var qi: i32 = 60;
                        while (qi <= watch_dump_hi) : (qi += 4) {
                            const a = ps +% @as(i32, @intCast(qi));
                            std.debug.print(" {d}={x}", .{ qi, ld32(image, mask, a) });
                        }
                        var oi: i32 = 60;
                        while (oi <= watch_dump_hi) : (oi += 4) {
                            const a = ps +% @as(i32, @intCast(oi));
                            std.debug.print(" {d}:{d:.4}", .{ oi, @as(f32, @bitCast(ld32(image, mask, a))) });
                        }
                        std.debug.print("\n  glo:", .{});
                        var vi: i32 = 0x18cb8;
                        while (vi <= 0x18cd0) : (vi += 4) std.debug.print(" ps{x}:{d:.4}", .{ vi, @as(f32, @bitCast(ld32(image, mask, vi))) });
                        var gi: i32 = 0x2166c80;
                        while (gi <= 0x2166cd4) : (gi += 4) std.debug.print(" {x}:{d:.4}", .{ gi, @as(f32, @bitCast(ld32(image, mask, gi))) });
                        std.debug.print("\n", .{});
                        // gib-predicate probe: at the func243645 draw site, local80
                        // holds the gentity ptr; print the gate fields +536/+684/+760.
                        if (watch_gib_probe) {
                            const ep = ld32(image, mask, ps +% 80);
                            const eu = @as(u32, @bitCast(ep));
                            const base: u32 = 34091368;
                            if (eu >= base and eu < base +% 880 * 700) {
                                const ei = (eu - base) / @as(u32, 880);
                                const f536 = ld32(image, mask, ep +% 536);
                                const f684 = ld32(image, mask, ep +% 684);
                                const f760 = ld32(image, mask, ep +% 760);
                                var sb: [48]u8 = undefined;
                                var sn: usize = 0;
                                while (sn < 40) : (sn += 1) {
                                    const ch = image[(@as(u32, @bitCast(f536)) +% @as(u32, @intCast(sn))) & mask];
                                    if (ch == 0) break;
                                    sb[sn] = ch;
                                }
                                std.debug.print("GIB ent={d} +684={d} +760={d} +536='{s}'\n", .{ ei, f684, f760, sb[0..sn] });
                            }
                        }
                        if (watch_gib_probe) {
                            // scan at every draw; union downstream
                            // Find a gentity pointer among locals, print its classname.
                            var li: i32 = 0;
                            var found = false;
                            const base: u32 = 34091368;
                            while (li <= 640 and !found) : (li += 4) {
                                const ep = ld32(image, mask, ps +% li);
                                const eu = @as(u32, @bitCast(ep));
                                if (eu >= base and eu < base +% 880 * 700) {
                                    const ei = (eu - base) / @as(u32, 880);
                                    const f536 = ld32(image, mask, ep +% 536);
                                    var cn: [40]u8 = undefined;
                                    var cl: usize = 0;
                                    const su = @as(u32, @bitCast(f536));
                                    if (su < mask) {
                                        while (cl < 39) : (cl += 1) {
                                            const ch = image[(su +% @as(u32, @intCast(cl))) & mask];
                                            if (ch == 0) break;
                                            cn[cl] = ch;
                                        }
                                    }
                                    if (cl > 3 and su > 1000) {
                                        std.debug.print("DRAWLI local={d} ent={d} cls='{s}'\n", .{ li, ei, cn[0..cl] });
                                        found = true;
                                    }
                                }
                            }
                        }
                    }
                    if (watch_len > 0 and r1 >= watch_addr and r1 < watch_addr +% watch_len) {
                        const old_word: u32 = @bitCast(ld32(image, mask, r1));
                        const new_word: u32 = @bitCast(r0);
                        std.debug.print("W ms={d} pc={x} addr={x} {x} -> {x}\n", .{ frame_ms, pc, r1, old_word, new_word });
                        if (watch_sink) |sink| sink(frame_ms, pc, @bitCast(r1), old_word, new_word);
                    }
                    st32(image, mask, r1, r0);
                    sp -%= 2;
                },
                .store2 => {
                    const p: *align(1) u16 = @ptrCast(image + (u(r1) & mask));
                    p.* = @truncate(u(r0));
                    sp -%= 2;
                },
                .store1 => {
                    image[u(r1) & mask] = @truncate(u(r0));
                    sp -%= 2;
                },
                .arg => {
                    // single byte offset from programStack
                    st32(image, mask, code[pc] +% ps, r0);
                    sp -%= 1;
                    pc += 1;
                },
                .block_copy => {
                    if (store_trace_on) {
                        if (blk_sink) |sink| {
                            const p: u32 = @intCast(pc);
                            if (store_pc_hi == 0 or (p >= store_pc_lo and p < store_pc_hi)) {
                                const bm: i32 = vm.dataMask;
                                const bs: i32 = r0 & bm;
                                const bd: i32 = r1 & bm;
                                const bl: i32 = code[pc];
                                var bw: [3]u32 = .{ 0, 0, 0 };
                                var bi: usize = 0;
                                while (bi < 3 and @as(i32, @intCast(bi)) * 4 < bl) : (bi += 1) {
                                    bw[bi] = @bitCast(ld32(image, @bitCast(vm.dataMask), bs +% @as(i32, @intCast(bi)) * 4));
                                }
                                sink(p, @intCast(bd), @intCast(bs), @intCast(bl), bw[0], bw[1], bw[2]);
                            }
                        }
                    }
                    if (watch_len > 0) {
                        const s0 = r0 & vm.dataMask;
                        const e0 = (r0 +% (code[pc] -% 1)) & vm.dataMask;
                        if (e0 >= watch_addr and s0 < watch_addr +% watch_len) {
                            std.debug.print("WB pc={x} addr={x}..{x}\n", .{ pc, s0, e0 });
                        }
                    }
                    const m: i32 = vm.dataMask;
                    const srci: i32 = r0 & m;
                    const desti: i32 = r1 & m;
                    var n: i32 = code[pc];
                    n = ((srci +% n) & m) - srci;
                    n = ((desti +% n) & m) - desti;
                    if (0 < n) {
                        const len: usize = cast(usize, n);
                        const s: usize = cast(usize, srci);
                        const d: usize = cast(usize, desti);
                        @memmove(image[d..][0..len], image[s..][0..len]);
                    }
                    pc += 4;
                    sp -%= 2;
                },
                .call => {
                    // save current program counter
                    st32(image, mask, ps, cast(i32, pc));
                    sp -%= 1;
                    if (r0 < 0) {
                        // Record where the trap was issued from, so the
                        // trace log can be tied back to a line of the
                        // QVM disassembly.
                        last_syscall_pc = pc;
                        if (trace_syscalls) std.debug.print("TRAP {d} pc={x}\n", .{ -1 - r0, pc });
                        // system call: save the stack to allow recursive VM entry
                        const saved_level = vm.callLevel;
                        vm.programStack = ps -% 4;
                        st32(image, mask, ps +% 4, -1 - r0);
                        // the VM's stack holds 32-bit ints; system calls take intptr_t
                        var argarr: [16]isize = undefined;
                        for (&argarr, 0..) |*a, j| a.* = ld32(image, mask, ps +% 4 +% cast(i32, j) * 4);
                        if (dump_args_pc == pc) dumpSyscallArgs(image, mask, pc, &argarr);
                        const r: i32 = @truncate(vm.systemCall.?(&argarr));
                        sp +%= 1;
                        stack[sp] = r;
                        const ret = ld32(image, mask, ps);
                        if (code_len <= u(ret)) t.Com_Error(t.ERR_DROP, "VM program counter out of range after system call");
                        pc = cast(u32, ret);
                        vm.callLevel = saved_level;
                    } else if (code_len <= u(r0) or n_instr <= u(r0)) {
                        t.Com_Error(t.ERR_DROP, "VM program counter out of range in OP_CALL");
                    } else {
                        if (dbg_calls > 0) {
                            dbg_calls -= 1;
                            std.debug.print("call r0={d} ips={d}\n", .{ r0, u(ips[cast(usize, r0)]) });
                        }
                        if (trace_call_instr == u(r0)) {
                            // NOTE: this window is the *caller's* frame, printed at
                            // OP_CALL with the caller's ps.  OP_ENTER moves ps, so these
                            // words are not what the callee sees through OP_ARG: they
                            // identify a function by what its caller has live, which is
                            // useful, but they are not an argument list.  For callee
                            // state use QVMREC_WPC on a store that only executes on the
                            // path of interest.
                            std.debug.print("CALL {d} ms={d} from pc={x} ps={x}", .{ r0, frame_ms, pc, @as(u32, @bitCast(ps)) });
                            var ka: i32 = 4;
                            while (ka <= 32) : (ka += 4) {
                                const w: u32 = @bitCast(ld32(image, mask, ps +% ka));
                                std.debug.print(" +{d}:{x}", .{ ka, w });
                            }
                            std.debug.print("\n", .{});
                        }
                        if (break_probe and u(r0) == 243645) {
                            const ep = ld32(image, mask, ps +% 0);
                            const eu = @as(u32, @bitCast(ep));
                            const base: u32 = 34091368;
                            if (eu >= base and eu < base +% 880 * 700) {
                                const ei = (eu - base) / @as(u32, 880);
                                const f684 = ld32(image, mask, ep +% 684);
                                const f760 = ld32(image, mask, ep +% 760);
                                const drawn = (f760 <= 4 and f684 > 11);
                                std.debug.print("BRK ent={d} +684={d} +760={d} draw={d}\n", .{ ei, f684, f760, @intFromBool(drawn) });
                            }
                        }
                        if (enter_instr == u(r0)) {
                            last_enter_caller_pc = pc;
                            if (enter_fn) |ef| ef();
                        }
                        pc = cast(u32, ips[cast(usize, r0)]);
                    }
                },
                // push and pop are only needed for discarded or bad function return values
                .push => sp +%= 1,
                .pop => sp -%= 1,
                .enter => {
                    ps -%= code[pc];
                    pc += 4;
                },
                .leave => {
                    ps +%= code[pc];
                    const ret = ld32(image, mask, ps);
                    if (ret == -1) break :sw; // leaving the VM
                    if (code_len <= u(ret)) t.Com_Error(t.ERR_DROP, "VM program counter out of range in OP_LEAVE");
                    pc = cast(u32, ret);
                },

                .jump => {
                    if (n_instr <= u(r0)) t.Com_Error(t.ERR_DROP, "VM program counter out of range in OP_JUMP");
                    pc = cast(u32, ips[cast(usize, r0)]);
                    sp -%= 1;
                },
                inline .eq, .ne, .lti, .lei, .gti, .gei, .ltu, .leu, .gtu, .geu, .eqf, .nef, .ltf, .lef, .gtf, .gef => |o| {
                    sp -%= 2;
                    const taken = switch (o) {
                        .eq => r1 == r0,
                        .ne => r1 != r0,
                        .lti => r1 < r0,
                        .lei => r1 <= r0,
                        .gti => r0 < r1,
                        .gei => r0 <= r1,
                        .ltu => u(r1) < u(r0),
                        .leu => u(r1) <= u(r0),
                        .gtu => u(r0) < u(r1),
                        .geu => u(r0) <= u(r1),
                        .eqf => f(r1) == f(r0),
                        .nef => f(r1) != f(r0),
                        .ltf => f(r1) < f(r0),
                        .lef => f(r1) <= f(r0),
                        .gtf => f(r0) < f(r1),
                        .gef => f(r0) <= f(r1),
                        else => unreachable,
                    };
                    // targets were translated to code offsets (and checked) in Prepare
                    pc = if (taken) cast(u32, code[pc]) else pc + 4;
                },

                .negi => stack[sp] = 0 -% r0,
                inline .add, .sub, .muli, .mulu, .band, .bor, .bxor, .lsh, .rshi, .rshu, .addf, .subf, .divf, .mulf => |o| {
                    sp -%= 1;
                    stack[sp] = switch (o) {
                        .add => r1 +% r0,
                        .sub => r1 -% r0,
                        .muli, .mulu => r1 *% r0,
                        .band => r1 & r0,
                        .bor => r1 | r0,
                        .bxor => r1 ^ r0,
                        .lsh => r1 << sh(r0),
                        .rshi => r1 >> sh(r0),
                        .rshu => @bitCast(u(r1) >> sh(r0)),
                        .addf => i(f(r1) + f(r0)),
                        .subf => i(f(r1) - f(r0)),
                        .divf => i(f(r1) / f(r0)),
                        .mulf => i(f(r1) * f(r0)),
                        else => unreachable,
                    };
                },
                inline .divi, .modi => |o| {
                    if (r0 == 0 or (r0 == -1 and r1 == std.math.minInt(i32)))
                        t.Com_Error(t.ERR_DROP, "VM integer division error");
                    sp -%= 1;
                    stack[sp] = if (o == .divi) @divTrunc(r1, r0) else @rem(r1, r0);
                },
                inline .divu, .modu => |o| {
                    if (r0 == 0) t.Com_Error(t.ERR_DROP, "VM integer division error");
                    sp -%= 1;
                    stack[sp] = @bitCast(if (o == .divu) u(r1) / u(r0) else u(r1) % u(r0));
                },
                .bcom => stack[sp] = ~r0,
                .negf => stack[sp] = i(-f(r0)),
                .cvif => stack[sp] = i(cast(f32, r0)),
                .cvfi => {
                    const x = f(r0);
                    // x86 cvttss2si: NaN and out-of-range give INT_MIN
                    stack[sp] = if (-2147483648.0 <= x and x < 2147483648.0) cast(i32, x) else std.math.minInt(i32);
                },
                .sex8 => stack[sp] = @as(i8, @truncate(r0)),
                .sex16 => stack[sp] = @as(i16, @truncate(r0)),
                .undef, .ignore => {},
                _ => unreachable, // handled by the outer prong
            }
            continue :sw fetch(code, &pc);
        },
    }

    vm.currentlyInterpreting = 0;
    if (sp != 1) t.Com_Error(t.ERR_DROP, "Interpreter error: opStack = %ld", @as(c_long, sp));
    vm.programStack = stack_on_entry;
    return stack[sp];
}
