//! arm64 backend of the QVM JIT (jit.zig): AAPCS64 (Linux, macOS, Windows).
//!
//! Registers, all callee-saved, so engine calls keep them:
//!   x19  data segment (vm.dataBase)      x20  operand stack (i32 slots)
//!   w21  operand stack index, kept to 0..255
//!   w22  programStack                    x23  native stack limit
//!   x24  jump table                      x29  entry stub frame (errors unwind to it)
//! x0-x3, x9-x16 and s0/s1 are scratch; x18 (the platform register on macOS
//! and Windows) is never touched.  A QVM call is `bl`, with the caller's
//! own return address pushed around it (sp stays 16-byte aligned, so C
//! calls need no realigning); OP_LEAVE is `ret`.
const std = @import("std");
const cast = @import("cast").cast;
const jit = @import("jit.zig");
const Op = @import("types.zig").Op;

const IMAGE = 19;
const OPS = 20;
const SP = 21;
const PS = 22;
const LIMIT = 23;
const TABLE = 24;
const FP = 29;
const LR = 30;
const ZR = 31; // wzr/xzr, or sp, depending on the instruction
const IP0 = 16;

const Cond = enum(u4) { eq, ne, hs, lo, mi, pl, vs, vc, hi, ls, ge, lt, gt, le, al, nv };
fn invert(c: Cond) Cond {
    return @fromBackingInt(@intCast(@backingInt(c) ^ 1));
}

const Label = enum(u32) { exit, err_call, err_jump, err_div, err_overflow };
const n_labels = std.enums.values(Label).len;

/// A `b` or `bl` (26-bit word offset) to an instruction or label.
const Fixup = struct { pos: u32, target: u32 };

const Asm = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    fixups: std.ArrayList(Fixup) = .empty,
    count: u32,

    fn ins(a: *Asm, v: u32) !void {
        try a.buf.appendSlice(a.gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, v)));
    }
    fn pos(a: *Asm) u32 {
        return cast(u32, a.buf.items.len);
    }
    fn label(a: *Asm, l: Label) u32 {
        return a.count + @backingInt(l);
    }

    // -- constants --
    fn movImm32(a: *Asm, rd: u5, v: i32) !void {
        const u: u32 = @bitCast(v);
        const lo: u32 = u & 0xffff;
        const hi: u32 = u >> 16;
        if (hi == 0) return a.ins(0x52800000 | lo << 5 | rd); // movz
        if (hi == 0xffff and lo != 0) return a.ins(0x12800000 | (~lo & 0xffff) << 5 | rd); // movn
        if (lo == 0) return a.ins(0x52800000 | 1 << 21 | hi << 5 | rd); // movz lsl 16
        try a.ins(0x52800000 | lo << 5 | rd);
        try a.ins(0x72800000 | 1 << 21 | hi << 5 | rd); // movk lsl 16
    }
    fn movImm64(a: *Asm, rd: u5, v: u64) !void {
        try a.ins(0xD2800000 | @as(u32, @truncate(v & 0xffff)) << 5 | rd); // movz
        for (1..4) |hw| {
            const part: u32 = @as(u16, @truncate(v >> @intCast(16 * hw)));
            if (part != 0) try a.ins(0xF2800000 | cast(u32, hw) << 21 | part << 5 | rd); // movk
        }
    }
    /// rd = rn + v (32-bit), w15 as scratch for large values.
    fn addImm(a: *Asm, rd: u5, rn: u5, v: i32) !void {
        if (0 <= v and v < 4096) return a.ins(0x11000000 | cast(u32, v) << 10 | @as(u32, rn) << 5 | rd);
        if (v < 0 and -4096 < v) return a.ins(0x51000000 | cast(u32, -v) << 10 | @as(u32, rn) << 5 | rd);
        try a.movImm32(15, v);
        try a.ins(0x0B000000 | 15 << 16 | @as(u32, rn) << 5 | rd); // add rd, rn, w15
    }
    /// cmp wn, #v (unsigned v), w15 as scratch for large values.
    fn cmpImm(a: *Asm, rn: u5, v: u32) !void {
        if (v < 4096) return a.ins(0x71000000 | v << 10 | @as(u32, rn) << 5 | ZR);
        try a.movImm32(15, @bitCast(v));
        try a.ins(0x6B000000 | 15 << 16 | @as(u32, rn) << 5 | ZR);
    }
    /// and wd, wn, #(2^bits - 1)
    fn andLow(a: *Asm, rd: u5, rn: u5, bits: u6) !void {
        try a.ins(0x12000000 | @as(u32, bits - 1) << 10 | @as(u32, rn) << 5 | rd);
    }

    // -- operand stack --
    fn spAdd(a: *Asm, n: i32) !void {
        if (n == 0) return;
        try a.addImm(SP, SP, n);
        try a.andLow(SP, SP, 8);
    }
    /// ldr/str wt, [x20, w21, uxtw #2]: the top slot
    fn ldTop(a: *Asm, rt: u5) !void {
        try a.ins(0xB8600800 | @as(u32, SP) << 16 | 0b010 << 13 | 1 << 12 | @as(u32, OPS) << 5 | rt);
    }
    fn stTop(a: *Asm, rt: u5) !void {
        try a.ins(0xB8200800 | @as(u32, SP) << 16 | 0b010 << 13 | 1 << 12 | @as(u32, OPS) << 5 | rt);
    }
    /// x9 = address of the top slot, for ld/stSlot (slots at small positive
    /// offsets from it, never wrapped: the ring has spare slots).
    fn slotBase(a: *Asm) !void {
        try a.ins(0x8B200000 | @as(u32, SP) << 16 | 0b010 << 13 | 2 << 10 | @as(u32, OPS) << 5 | 9); // add x9, x20, w21, uxtw #2
    }
    fn ldSlot(a: *Asm, rt: u5, k: u32) !void { // ldr wt, [x9, #4k]
        try a.ins(0xB9400000 | k << 10 | 9 << 5 | @as(u32, rt));
    }
    fn stSlot(a: *Asm, rt: u5, k: u32) !void {
        try a.ins(0xB9000000 | k << 10 | 9 << 5 | @as(u32, rt));
    }
    fn ldSlotF(a: *Asm, st: u5, k: u32) !void { // ldr st, [x9, #4k]
        try a.ins(0xBD400000 | k << 10 | 9 << 5 | @as(u32, st));
    }
    fn stSlotF(a: *Asm, st: u5, k: u32) !void {
        try a.ins(0xBD000000 | k << 10 | 9 << 5 | @as(u32, st));
    }
    fn push(a: *Asm, rt: u5) !void {
        try a.spAdd(1);
        try a.stTop(rt);
    }

    // -- data segment: [x19, wm, uxtw] --
    fn dataOp(a: *Asm, base_op: u32, rt: u5, rm: u5) !void {
        try a.ins(base_op | @as(u32, rm) << 16 | 0b010 << 13 | @as(u32, IMAGE) << 5 | rt);
    }

    // -- branches --
    fn b(a: *Asm, target: u32) !void {
        try a.fixups.append(a.gpa, .{ .pos = a.pos(), .target = target });
        try a.ins(0x14000000);
    }
    fn bl(a: *Asm, target: u32) !void {
        try a.fixups.append(a.gpa, .{ .pos = a.pos(), .target = target });
        try a.ins(0x94000000);
    }
    /// Conditional branch anywhere: b.<!cond> over a `b` (b.cond reaches
    /// only 1 MiB).
    fn bcond(a: *Asm, c: Cond, target: u32) !void {
        try a.ins(0x54000000 | 2 << 5 | @as(u32, @backingInt(invert(c))));
        try a.b(target);
    }
    /// Short forward branch, patched by `here`.
    fn bcondShort(a: *Asm, c: Cond) !u32 {
        const p = a.pos();
        try a.ins(0x54000000 | @as(u32, @backingInt(c)));
        return p;
    }
    fn bShort(a: *Asm) !u32 {
        const p = a.pos();
        try a.ins(0x14000000);
        return p;
    }
    fn tbzShort(a: *Asm, rt: u5, bit: u5) !u32 { // tbz wt, #bit, .
        const p = a.pos();
        try a.ins(0x36000000 | @as(u32, bit) << 19 | rt);
        return p;
    }
    fn here(a: *Asm, from: u32) void {
        const words: u32 = (a.pos() - from) / 4;
        var v = std.mem.readInt(u32, a.buf.items[from..][0..4], .little);
        if (v & 0xFC000000 == 0x14000000) v |= words // b
        else if (v & 0x7E000000 == 0x36000000) v |= (words & 0x3FFF) << 5 // tbz/tbnz
        else v |= (words & 0x7FFFF) << 5; // b.cond
        std.mem.writeInt(u32, a.buf.items[from..][0..4], v, .little);
    }
    /// Call a C function with its arguments in x0..x3.
    fn ccall(a: *Asm, f: usize) !void {
        try a.movImm64(IP0, f);
        try a.ins(0xF81F0FFE); // str x30, [sp, #-16]!
        try a.ins(0xD63F0000 | @as(u32, IP0) << 5); // blr x16
        try a.ins(0xF84107FE); // ldr x30, [sp], #16
    }
};

pub const Output = struct {
    code: []u8,
    offsets: []u32,
    table_refs: []u32,
    pub fn deinit(o: *Output, gpa: std.mem.Allocator) void {
        gpa.free(o.code);
        gpa.free(o.offsets);
        gpa.free(o.table_refs);
    }
};

pub fn compile(gpa: std.mem.Allocator, p: *const jit.Program) !Output {
    // the data mask must be 2^k - 1 for `and` with an immediate (it is:
    // vm.zig rounds the data segment up to a power of two)
    const mask = p.data_mask;
    if (mask == 0 or mask & (mask +% 1) != 0) return error.UnsupportedDataMask;
    const mask_bits: u6 = @intCast(@popCount(mask));

    var a: Asm = .{ .gpa = gpa, .count = p.count };
    defer a.buf.deinit(gpa);
    defer a.fixups.deinit(gpa);
    const offs = try gpa.alloc(u32, p.count + n_labels);
    defer gpa.free(offs);

    // ---- entry stub: fn (image, opstack, ps, table) callconv(.c) u32 ----
    try a.ins(0xA9BA7BFD); // stp x29, x30, [sp, #-96]!
    try a.ins(0xA90153F3); // stp x19, x20, [sp, #16]
    try a.ins(0xA9025BF5); // stp x21, x22, [sp, #32]
    try a.ins(0xA90363F7); // stp x23, x24, [sp, #48]
    try a.ins(0x910003FD); // mov x29, sp
    try a.ins(0xAA0003F3); // mov x19, x0
    try a.ins(0xAA0103F4); // mov x20, x1
    try a.ins(0x2A0203F6); // mov w22, w2
    try a.ins(0xAA0303F8); // mov x24, x3
    try a.ins(0x52800015); // mov w21, #0
    comptime std.debug.assert(jit.NATIVE_STACK_LIMIT % 4096 == 0 and jit.NATIVE_STACK_LIMIT / 4096 < 4096);
    try a.ins(0xD1400000 | (jit.NATIVE_STACK_LIMIT / 4096) << 10 | ZR << 5 | LIMIT); // sub x23, sp, #limit
    try a.bl(0); // vmMain
    try a.ins(0x2A1503E0); // mov w0, w21
    offs[a.label(.exit)] = a.pos();
    try a.ins(0x910003BF); // mov sp, x29
    try a.ins(0xA94363F7); // ldp x23, x24, [sp, #48]
    try a.ins(0xA9425BF5); // ldp x21, x22, [sp, #32]
    try a.ins(0xA94153F3); // ldp x19, x20, [sp, #16]
    try a.ins(0xA8C67BFD); // ldp x29, x30, [sp], #96
    try a.ins(0xD65F03C0); // ret

    // ---- the program ----
    const vm_addr = @intFromPtr(p.vm);
    for (p.ops, p.args, p.ret_pc, 0..) |op, arg, ret_pc, n| {
        offs[n] = a.pos();
        switch (op) {
            .undef, .ignore => {},
            .@"break" => {
                try a.movImm64(9, @intFromPtr(&p.vm.breakCount));
                try a.ins(0xB940012A); // ldr w10, [x9]
                try a.ins(0x1100054A); // add w10, w10, #1
                try a.ins(0xB900012A); // str w10, [x9]
            },
            .enter => try a.addImm(PS, PS, -%arg),
            .leave => {
                try a.addImm(PS, PS, arg);
                try a.ins(0xD65F03C0); // ret
            },
            .call => {
                try a.ldTop(0);
                try a.spAdd(-1);
                // save the return pc as the interpreter does
                try a.andLow(9, PS, mask_bits);
                try a.movImm32(10, ret_pc);
                try a.dataOp(0xB8200800, 10, 9); // str w10, [x19, w9, uxtw]
                const to_vm = try a.tbzShort(0, 31);
                // system call: syscall(vm, ps, num), result pushed
                try a.ins(0x2A0003E2); // mov w2, w0
                try a.ins(0x2A1603E1); // mov w1, w22
                try a.movImm64(0, vm_addr);
                try a.ccall(@intFromPtr(&jit.syscall));
                try a.push(0);
                const done = try a.bShort();
                a.here(to_vm);
                try a.cmpImm(0, p.count);
                try a.bcond(.hs, a.label(.err_call));
                try a.ins(0x910003E9); // mov x9, sp
                try a.ins(0xEB17013F); // cmp x9, x23
                try a.bcond(.lo, a.label(.err_overflow));
                try a.ins(0xF8605B10); // ldr x16, [x24, w0, uxtw #3]
                try a.ins(0xF81F0FFE); // str x30, [sp, #-16]!
                try a.ins(0xD63F0200); // blr x16
                try a.ins(0xF84107FE); // ldr x30, [sp], #16
                a.here(done);
            },
            .push => try a.spAdd(1),
            .pop => try a.spAdd(-1),
            .@"const" => {
                try a.movImm32(0, arg);
                try a.push(0);
            },
            .local => {
                try a.addImm(0, PS, arg);
                try a.push(0);
            },
            .jump => {
                try a.ldTop(0);
                try a.spAdd(-1);
                try a.cmpImm(0, p.count);
                try a.bcond(.hs, a.label(.err_jump));
                try a.ins(0xF8605B10); // ldr x16, [x24, w0, uxtw #3]
                try a.ins(0xD61F0200); // br x16
            },
            .eq, .ne, .lti, .lei, .gti, .gei, .ltu, .leu, .gtu, .geu => {
                try a.spAdd(-2);
                try a.slotBase();
                try a.ldSlot(1, 1);
                try a.ldSlot(0, 2);
                try a.ins(0x6B00003F); // cmp w1, w0
                const c: Cond = switch (op) {
                    .eq => .eq,
                    .ne => .ne,
                    .lti => .lt,
                    .lei => .le,
                    .gti => .gt,
                    .gei => .ge,
                    .ltu => .lo,
                    .leu => .ls,
                    .gtu => .hi,
                    else => .hs,
                };
                try a.bcond(c, cast(u32, arg));
            },
            .eqf, .nef, .ltf, .lef, .gtf, .gef => {
                // fcmp: unordered is NZCV=0011, so mi/ls/gt/ge/eq are false
                // for NaN and ne true, as Zig's comparisons
                try a.spAdd(-2);
                try a.slotBase();
                try a.ldSlotF(1, 1);
                try a.ldSlotF(0, 2);
                try a.ins(0x1E202020); // fcmp s1, s0
                const c: Cond = switch (op) {
                    .eqf => .eq,
                    .nef => .ne,
                    .ltf => .mi,
                    .lef => .ls,
                    .gtf => .gt,
                    else => .ge,
                };
                try a.bcond(c, cast(u32, arg));
            },
            .load1, .load2, .load4 => {
                try a.ldTop(0);
                try a.andLow(0, 0, mask_bits);
                try a.dataOp(switch (op) {
                    .load1 => 0x38600800, // ldrb
                    .load2 => 0x78600800, // ldrh
                    else => 0xB8600800, // ldr
                }, 0, 0);
                try a.stTop(0);
            },
            .store1, .store2, .store4 => {
                try a.spAdd(-2);
                try a.slotBase();
                try a.ldSlot(1, 1); // address
                try a.ldSlot(0, 2); // value
                try a.andLow(1, 1, mask_bits);
                try a.dataOp(switch (op) {
                    .store1 => 0x38200800, // strb
                    .store2 => 0x78200800, // strh
                    else => 0xB8200800, // str
                }, 0, 1);
            },
            .arg => {
                try a.ldTop(0);
                try a.spAdd(-1);
                try a.addImm(1, PS, arg);
                try a.andLow(1, 1, mask_bits);
                try a.dataOp(0xB8200800, 0, 1);
            },
            .block_copy => {
                try a.spAdd(-2);
                try a.slotBase();
                try a.ldSlot(1, 1); // dest
                try a.ldSlot(2, 2); // src
                try a.movImm32(3, arg);
                try a.movImm64(0, vm_addr);
                try a.ccall(@intFromPtr(&jit.blockCopy));
            },
            .sex8, .sex16, .negi, .bcom, .negf => {
                try a.ldTop(0);
                try a.ins(switch (op) {
                    .sex8 => 0x13001C00, // sxtb w0, w0
                    .sex16 => 0x13003C00, // sxth w0, w0
                    .negi => 0x4B0003E0, // neg w0, w0
                    .bcom => 0x2A2003E0, // mvn w0, w0
                    else => 0x52010000, // eor w0, w0, #0x80000000
                });
                try a.stTop(0);
            },
            .add, .sub, .band, .bor, .bxor, .muli, .mulu, .lsh, .rshi, .rshu => {
                try a.spAdd(-1);
                try a.slotBase();
                try a.ldSlot(1, 0); // r1
                try a.ldSlot(0, 1); // r0
                try a.ins(@as(u32, switch (op) {
                    .add => 0x0B000000,
                    .sub => 0x4B000000,
                    .band => 0x0A000000,
                    .bor => 0x2A000000,
                    .bxor => 0x4A000000,
                    .muli, .mulu => 0x1B007C00, // madd w1, w1, w0, wzr
                    .lsh => 0x1AC02000, // count mod 32, as x86
                    .rshu => 0x1AC02400,
                    else => 0x1AC02800, // asr
                }) | 0 << 16 | 1 << 5 | 1); // w1 = w1 op w0
                try a.stSlot(1, 0);
            },
            .divi, .modi, .divu, .modu => {
                try a.spAdd(-1);
                try a.slotBase();
                try a.ldSlot(1, 0); // r1
                try a.ldSlot(0, 1); // r0
                // sdiv/udiv don't trap: check as the interpreter does
                try a.cmpImm(0, 0);
                try a.bcond(.eq, a.label(.err_div));
                const signed = op == .divi or op == .modi;
                if (signed) {
                    try a.ins(0x3100041F); // cmn w0, #1
                    const ok = try a.bcondShort(.ne);
                    try a.movImm32(2, std.math.minInt(i32));
                    try a.ins(0x6B02003F); // cmp w1, w2
                    try a.bcond(.eq, a.label(.err_div));
                    a.here(ok);
                }
                try a.ins(@as(u32, if (signed) 0x1AC00C22 else 0x1AC00822) | 0 << 16); // [su]div w2, w1, w0
                if (op == .modi or op == .modu) try a.ins(0x1B008441); // msub w1, w2, w0, w1
                try a.stSlot(if (op == .divi or op == .divu) 2 else 1, 0);
            },
            .addf, .subf, .mulf, .divf => {
                try a.spAdd(-1);
                try a.slotBase();
                try a.ldSlotF(1, 0);
                try a.ldSlotF(0, 1);
                try a.ins(@as(u32, switch (op) {
                    .addf => 0x1E202800,
                    .subf => 0x1E203800,
                    .mulf => 0x1E200800,
                    else => 0x1E201800,
                }) | 0 << 16 | 1 << 5 | 1); // s1 = s1 op s0
                try a.stSlotF(1, 0);
            },
            .cvif => {
                try a.ldTop(0);
                try a.ins(0x1E220000); // scvtf s0, w0
                try a.ins(0x1E260000); // fmov w0, s0
                try a.stTop(0);
            },
            .cvfi => {
                // fcvtzs saturates and gives 0 for NaN; the interpreter (x86's
                // cvttss2si) gives INT_MIN for both
                try a.ldTop(0);
                try a.ins(0x1E270000); // fmov s0, w0
                try a.ins(0x1E380000); // fcvtzs w0, s0
                try a.ins(0x1E202000); // fcmp s0, s0
                try a.movImm32(1, std.math.minInt(i32));
                try a.ins(0x1A806020); // csel w0, w1, w0, vs
                try a.movImm32(2, std.math.maxInt(i32));
                try a.ins(0x6B02001F); // cmp w0, w2
                try a.ins(0x1A800020); // csel w0, w1, w0, eq
                try a.stTop(0);
            },
            _ => {}, // unknown opcodes are no-ops, as in the interpreter
        }
    }

    // ---- error stubs ----
    inline for (.{ .{ Label.err_call, jit.Status.bad_call }, .{ Label.err_jump, jit.Status.bad_jump }, .{ Label.err_div, jit.Status.div }, .{ Label.err_overflow, jit.Status.overflow } }) |e| {
        offs[a.label(e[0])] = a.pos();
        try a.movImm32(0, cast(i32, @backingInt(e[1])));
        try a.b(a.label(.exit));
    }

    for (a.fixups.items) |fx| {
        const rel: i64 = @divExact(@as(i64, offs[fx.target]) - @as(i64, fx.pos), 4);
        if (1 << 25 <= rel or rel < -(1 << 25)) return error.CodeTooLarge; // 128 MiB
        const v = std.mem.readInt(u32, a.buf.items[fx.pos..][0..4], .little);
        std.mem.writeInt(u32, a.buf.items[fx.pos..][0..4], v | (@as(u32, @truncate(@as(u64, @bitCast(rel)))) & 0x3FFFFFF), .little);
    }
    return .{
        .code = try a.buf.toOwnedSlice(gpa),
        .offsets = try gpa.dupe(u32, offs[0..p.count]),
        .table_refs = &.{},
    };
}

/// The table address comes in as an argument: nothing to link.
pub fn linkTable(mem: [*]u8, code_len: usize, table_off: usize, refs: []const u32) void {
    _ = .{ mem, code_len, table_off, refs };
}

test "arm64 encodings match the assembler" {
    // reference: these instructions assembled by `zig cc -target aarch64`
    const ref = [_]u32{
        0xA9BA7BFD, 0xA90153F3, 0xA9025BF5, 0xA90363F7, 0x910003FD, 0xAA0003F3, 0xAA0103F4, 0x2A0203F6,
        0xAA0303F8, 0x52800015, 0xD14083F7, 0x2A1503E0, 0x910003BF, 0xA94363F7, 0xA9425BF5, 0xA94153F3,
        0xA8C67BFD, 0xD65F03C0, 0xB940012A, 0x1100054A, 0xB900012A, 0x2A0003E2, 0x2A1603E1, 0xF81F0FFE,
        0xD63F0200, 0xF84107FE, 0x910003E9, 0xEB17013F, 0xF8605B10, 0xD61F0200, 0x6B00003F, 0x1E202020,
        0x13001C00, 0x13003C00, 0x4B0003E0, 0x2A2003E0, 0x52010000, 0x0B000021, 0x4B000021, 0x0A000021,
        0x2A000021, 0x4A000021, 0x1B007C21, 0x1AC02021, 0x1AC02421, 0x1AC02821, 0x3100041F, 0x6B02003F,
        0x1AC00C22, 0x1AC00822, 0x1B008441, 0x1E202821, 0x1E203821, 0x1E200821, 0x1E201821, 0x1E220000,
        0x1E260000, 0x1E270000, 0x1E380000, 0x1E202000, 0x1A806020, 0x6B02001F, 0x1A800020, 0xB8755A80,
        0xB8355A80, 0x8B354A89, 0xB9400521, 0xB9000921, 0xBD400521, 0xBD000121, 0x38604A60, 0x78604A60,
        0xB8604A60, 0x38214A60, 0x78214A60, 0xB8214A60, 0x12001EB5, 0x12003EC9, 0x110006B5, 0x51000AB5,
        0x0B0F02C0, 0x7101901F, 0x6B0F001F, 0x52824680, 0x12824680, 0x52B00000, 0x72A24680, 0xD2824680,
        0xF2AACF00, 0xF2D35780, 0xF2FBDE00,
    };
    const gpa = std.testing.allocator;
    var a: Asm = .{ .gpa = gpa, .count = 0 };
    defer a.buf.deinit(gpa);
    defer a.fixups.deinit(gpa);
    // the same instructions, as compile() emits them
    for ([_]u32{ 0xA9BA7BFD, 0xA90153F3, 0xA9025BF5, 0xA90363F7, 0x910003FD, 0xAA0003F3, 0xAA0103F4, 0x2A0203F6, 0xAA0303F8, 0x52800015 }) |w| try a.ins(w);
    try a.ins(0xD1400000 | (jit.NATIVE_STACK_LIMIT / 4096) << 10 | ZR << 5 | LIMIT);
    for ([_]u32{ 0x2A1503E0, 0x910003BF, 0xA94363F7, 0xA9425BF5, 0xA94153F3, 0xA8C67BFD, 0xD65F03C0, 0xB940012A, 0x1100054A, 0xB900012A, 0x2A0003E2, 0x2A1603E1, 0xF81F0FFE, 0xD63F0000 | @as(u32, IP0) << 5, 0xF84107FE, 0x910003E9, 0xEB17013F, 0xF8605B10, 0xD61F0200, 0x6B00003F, 0x1E202020, 0x13001C00, 0x13003C00, 0x4B0003E0, 0x2A2003E0, 0x52010000 }) |w| try a.ins(w);
    for ([_]u32{ 0x0B000000, 0x4B000000, 0x0A000000, 0x2A000000, 0x4A000000, 0x1B007C00, 0x1AC02000, 0x1AC02400, 0x1AC02800 }) |w| try a.ins(w | 0 << 16 | 1 << 5 | 1);
    for ([_]u32{ 0x3100041F, 0x6B02003F, 0x1AC00C22, 0x1AC00822, 0x1B008441 }) |w| try a.ins(w);
    for ([_]u32{ 0x1E202800, 0x1E203800, 0x1E200800, 0x1E201800 }) |w| try a.ins(w | 0 << 16 | 1 << 5 | 1);
    for ([_]u32{ 0x1E220000, 0x1E260000, 0x1E270000, 0x1E380000, 0x1E202000, 0x1A806020, 0x6B02001F, 0x1A800020 }) |w| try a.ins(w);
    try a.ldTop(0);
    try a.stTop(0);
    try a.slotBase();
    try a.ldSlot(1, 1);
    try a.stSlot(1, 2);
    try a.ldSlotF(1, 1);
    try a.stSlotF(1, 0);
    try a.dataOp(0x38600800, 0, 0);
    try a.dataOp(0x78600800, 0, 0);
    try a.dataOp(0xB8600800, 0, 0);
    try a.dataOp(0x38200800, 0, 1);
    try a.dataOp(0x78200800, 0, 1);
    try a.dataOp(0xB8200800, 0, 1);
    try a.andLow(SP, SP, 8);
    try a.andLow(9, PS, 16);
    try a.addImm(SP, SP, 1);
    try a.addImm(SP, SP, -2);
    try a.ins(0x0B000000 | 15 << 16 | @as(u32, PS) << 5 | 0); // addImm's large form
    try a.cmpImm(0, 100);
    try a.ins(0x6B000000 | 15 << 16 | 0 << 5 | ZR); // cmpImm's large form
    try a.movImm32(0, 0x1234);
    try a.movImm32(0, @bitCast(@as(u32, 0xFFFFEDCB)));
    try a.movImm32(0, std.math.minInt(i32));
    try a.ins(0x72800000 | 1 << 21 | 0x1234 << 5 | 0); // movImm32's movk
    try a.movImm64(0, 0xdef0_9abc_5678_1234);
    const got: []align(1) const u32 = std.mem.bytesAsSlice(u32, a.buf.items);
    try std.testing.expectEqual(ref.len, got.len);
    for (ref, got, 0..) |r, g, i| {
        errdefer std.debug.print("instruction {d}: assembler {x:0>8}, JIT {x:0>8}\n", .{ i, r, g });
        try std.testing.expectEqual(r, g);
    }
}
