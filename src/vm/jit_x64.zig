//! x86-64 backend of the QVM JIT (jit.zig): System V (Linux, macOS) and
//! Windows x64 calling conventions.
//!
//! Registers, all callee-saved in both conventions, so engine calls keep them:
//!   r12  data segment (vm.dataBase)      r13  operand stack (i32 slots)
//!   rbx  operand stack index: only bl changes, so it wraps at 256
//!   r14d programStack                    r15  native stack limit
//!   rbp  entry stub frame (errors unwind to it)
//! rax, rcx, rdx, r11 and xmm0/xmm1 are scratch.  A QVM call is a native
//! call; OP_LEAVE is `ret`.
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const jit = @import("jit.zig");
const Op = @import("types.zig").Op;

pub const win64 = builtin.os.tag == .windows;

pub const R = enum(u4) { rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi, r8, r9, r10, r11, r12, r13, r14, r15 };
/// Integer argument registers of the C calling convention.
pub const A = if (win64) [4]R{ .rcx, .rdx, .r8, .r9 } else [4]R{ .rdi, .rsi, .rdx, .rcx };

pub const Mem = struct { base: R, index: ?R = null, scale: u2 = 0, disp: i32 = 0 };

/// Operand stack slot `k` relative to the index in bl.
pub fn slot(k: i32) Mem {
    return .{ .base = .r13, .index = .rbx, .scale = 2, .disp = 4 * k };
}
/// The data segment at offset `r` (already masked).
fn data(r: R) Mem {
    return .{ .base = .r12, .index = r };
}

pub const Cond = enum(u8) { o, no, b, ae, e, ne, be, a, s, ns, p, np, l, ge, le, g };

/// Branch/call targets: instructions 0..count-1, then these.
pub const Label = enum(u32) { exit, err_call, err_jump, err_div, err_overflow, ccall };
pub const n_labels = std.enums.values(Label).len;

pub const Asm = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    fixups: std.ArrayList(struct { pos: u32, target: u32 }) = .empty,
    table_refs: std.ArrayList(u32) = .empty,
    count: u32,

    pub fn byte(a: *Asm, v: u8) !void {
        try a.buf.append(a.gpa, v);
    }
    pub fn bytes(a: *Asm, v: []const u8) !void {
        try a.buf.appendSlice(a.gpa, v);
    }
    pub fn imm32(a: *Asm, v: i32) !void {
        try a.bytes(&std.mem.toBytes(std.mem.nativeToLittle(i32, v)));
    }
    pub fn imm64(a: *Asm, v: u64) !void {
        try a.bytes(&std.mem.toBytes(std.mem.nativeToLittle(u64, v)));
    }
    pub fn pos(a: *Asm) u32 {
        return cast(u32, a.buf.items.len);
    }

    pub fn rex(a: *Asm, w: bool, reg: u4, index: u4, base: u4) !void {
        const v: u8 = 0x40 | @as(u8, @intFromBool(w)) << 3 | @as(u8, reg >> 3) << 2 | @as(u8, index >> 3) << 1 | @as(u8, base >> 3);
        if (v != 0x40) try a.byte(v);
    }
    /// [prefix] [REX] opcode ModRM(+SIB, disp) with a memory operand.
    pub fn mem(a: *Asm, pfx: ?u8, w: bool, op: []const u8, reg: u4, m: Mem) !void {
        if (pfx) |p| try a.byte(p);
        const b: u4 = @backingInt(m.base);
        const x: u4 = if (m.index) |i| @backingInt(i) else 0;
        try a.rex(w, reg, x, b);
        try a.bytes(op);
        const need_sib = m.index != null or (b & 7) == 4;
        const mod: u8 = if (m.disp == 0 and (b & 7) != 5) 0 else if (-128 <= m.disp and m.disp <= 127) 1 else 2;
        try a.byte(mod << 6 | @as(u8, reg & 7) << 3 | (if (need_sib) 4 else @as(u8, b & 7)));
        if (need_sib) try a.byte(@as(u8, m.scale) << 6 | @as(u8, if (m.index) |i| @backingInt(i) & 7 else 4) << 3 | @as(u8, b & 7));
        if (mod == 1) try a.byte(@bitCast(cast(i8, m.disp))) else if (mod == 2) try a.imm32(m.disp);
    }
    /// [prefix] [REX] opcode ModRM with a register operand (rm).
    pub fn rr(a: *Asm, pfx: ?u8, w: bool, op: []const u8, reg: u4, rm: u4) !void {
        if (pfx) |p| try a.byte(p);
        try a.rex(w, reg, 0, rm);
        try a.bytes(op);
        try a.byte(0xC0 | @as(u8, reg & 7) << 3 | @as(u8, rm & 7));
    }

    // -- instructions --
    pub fn load(a: *Asm, r: R, m: Mem) !void { // mov r32, m32
        try a.mem(null, false, &.{0x8B}, @backingInt(r), m);
    }
    pub fn store(a: *Asm, m: Mem, r: R) !void { // mov m32, r32
        try a.mem(null, false, &.{0x89}, @backingInt(r), m);
    }
    pub fn storeImm(a: *Asm, m: Mem, v: i32) !void { // mov m32, imm32
        try a.mem(null, false, &.{0xC7}, 0, m);
        try a.imm32(v);
    }
    pub fn movImm(a: *Asm, r: R, v: i32) !void { // mov r32, imm32
        try a.rex(false, 0, 0, @backingInt(r));
        try a.byte(0xB8 + @as(u8, @backingInt(r) & 7));
        try a.imm32(v);
    }
    pub fn movImm64(a: *Asm, r: R, v: u64) !void { // mov r64, imm64
        try a.rex(true, 0, 0, @backingInt(r));
        try a.byte(0xB8 + @as(u8, @backingInt(r) & 7));
        try a.imm64(v);
    }
    pub fn mov(a: *Asm, dst: R, src: R) !void { // mov r32, r32
        try a.rr(null, false, &.{0x89}, @backingInt(src), @backingInt(dst));
    }
    pub fn lea(a: *Asm, r: R, m: Mem) !void { // lea r32, m
        try a.mem(null, false, &.{0x8D}, @backingInt(r), m);
    }
    pub fn andImm(a: *Asm, r: R, v: u32) !void { // and r32, imm32
        try a.rr(null, false, &.{0x81}, 4, @backingInt(r));
        try a.imm32(@bitCast(v));
    }
    pub fn cmpImm(a: *Asm, r: R, v: i32) !void { // cmp r32, imm32
        try a.rr(null, false, &.{0x81}, 7, @backingInt(r));
        try a.imm32(v);
    }
    /// add/sub bl, n: move the operand stack index.
    pub fn spAdd(a: *Asm, n: i8) !void {
        if (0 < n) try a.bytes(&.{ 0x80, 0xC3, cast(u8, n) }) else if (n < 0) try a.bytes(&.{ 0x80, 0xEB, cast(u8, -@as(i16, n)) });
    }
    pub fn push(a: *Asm, v: union(enum) { imm: i32, reg: R }) !void {
        try a.spAdd(1);
        switch (v) {
            .imm => |i| try a.storeImm(slot(0), i),
            .reg => |r| try a.store(slot(0), r),
        }
    }
    /// r = r & dataMask: r is now an offset into the data segment.
    pub fn mask(a: *Asm, r: R, m: u32) !void {
        try a.andImm(r, m);
    }

    pub fn rel32(a: *Asm, target: u32) !void {
        try a.fixups.append(a.gpa, .{ .pos = a.pos(), .target = target });
        try a.imm32(0);
    }
    pub fn label(a: *Asm, l: Label) u32 {
        return a.count + @backingInt(l);
    }
    pub fn jmp(a: *Asm, target: u32) !void {
        try a.byte(0xE9);
        try a.rel32(target);
    }
    pub fn jcc(a: *Asm, cc: Cond, target: u32) !void {
        try a.bytes(&.{ 0x0F, 0x80 + @backingInt(cc) });
        try a.rel32(target);
    }
    pub fn call(a: *Asm, target: u32) !void {
        try a.byte(0xE8);
        try a.rel32(target);
    }
    /// Short forward jump, patched by `here`.
    pub fn jcc8(a: *Asm, cc: ?Cond) !u32 {
        try a.byte(if (cc) |x| 0x70 + @backingInt(x) else 0xEB);
        try a.byte(0);
        return a.pos();
    }
    pub fn here(a: *Asm, from: u32) void {
        a.buf.items[from - 1] = cast(u8, a.pos() - from);
        std.debug.assert(a.pos() - from <= 127); // rel8
    }
    /// Call a C function: rax = fn, its arguments already in A[...].
    pub fn ccall(a: *Asm, f: usize) !void {
        try a.movImm64(.rax, f);
        try a.call(a.label(.ccall));
    }
    pub fn sse(a: *Asm, op: u8, x: u4, m: Mem) !void { // F3 0F op xmm, m32
        try a.mem(0xF3, false, &.{ 0x0F, op }, x, m);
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

/// The start of the entry stub: fn (image, opstack, ps) callconv(.c) u32.
pub fn enterStub(a: *Asm) !void {
    // pushes + 8 leave rsp 16-aligned; rbp marks the frame errors unwind to
    for ([_]u8{ 0x55, 0x53, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57 }) |b| try a.byte(b); // push rbp rbx r12 r13 r14 r15
    try a.bytes(&.{ 0x48, 0x83, 0xEC, 0x08 }); // sub rsp, 8
    try a.bytes(&.{ 0x48, 0x89, 0xE5 }); // mov rbp, rsp
    try a.rr(null, true, &.{0x89}, @backingInt(A[0]), @backingInt(R.r12)); // mov r12, A0
    try a.rr(null, true, &.{0x89}, @backingInt(A[1]), @backingInt(R.r13)); // mov r13, A1
    try a.mov(.r14, A[2]);
    try a.bytes(&.{ 0x31, 0xDB }); // xor ebx, ebx
    try a.mem(null, true, &.{0x8D}, @backingInt(R.r15), .{ .base = .rsp, .disp = -jit.NATIVE_STACK_LIMIT }); // lea r15, [rsp - limit]
}

/// Its end, which errors jump to: returns eax.
pub fn exitStub(a: *Asm, offs: []u32) !void {
    offs[a.label(.exit)] = a.pos();
    try a.bytes(&.{ 0x48, 0x89, 0xEC }); // mov rsp, rbp
    try a.bytes(&.{ 0x48, 0x83, 0xC4, 0x08 }); // add rsp, 8
    for ([_]u8{ 0x41, 0x5F, 0x41, 0x5E, 0x41, 0x5D, 0x41, 0x5C, 0x5B, 0x5D, 0xC3 }) |b| try a.byte(b); // pop r15 r14 r13 r12 rbx rbp; ret
}

/// The error exits, and the way to call C.
pub fn sharedStubs(a: *Asm, offs: []u32) !void {
    inline for (.{ .{ Label.err_call, jit.Status.bad_call }, .{ Label.err_jump, jit.Status.bad_jump }, .{ Label.err_div, jit.Status.div }, .{ Label.err_overflow, jit.Status.overflow } }) |e| {
        offs[a.label(e[0])] = a.pos();
        try a.movImm(.rax, cast(i32, @backingInt(e[1])));
        try a.jmp(a.label(.exit));
    }
    // C call with rax = function: realign the stack (QVM calls leave it
    // anywhere) and, on Windows, give the callee its 32 bytes of home space
    offs[a.label(.ccall)] = a.pos();
    const frame: u8 = if (win64) 48 else 16;
    const save: i32 = if (win64) 32 else 0;
    try a.bytes(&.{ 0x49, 0x89, 0xE3 }); // mov r11, rsp
    try a.bytes(&.{ 0x48, 0x83, 0xE4, 0xF0 }); // and rsp, -16
    try a.bytes(&.{ 0x48, 0x83, 0xEC, frame }); // sub rsp, frame
    try a.mem(null, true, &.{0x89}, @backingInt(R.r11), .{ .base = .rsp, .disp = save }); // mov [rsp+save], r11
    try a.bytes(&.{ 0xFF, 0xD0 }); // call rax
    try a.mem(null, true, &.{0x8B}, @backingInt(R.rsp), .{ .base = .rsp, .disp = save }); // mov rsp, [rsp+save]
    try a.byte(0xC3);
}

/// Compile with every check, assuming nothing of the program: for those
/// flow.zig doesn't accept (jit_x64_fast.zig has the others).
pub fn compile(gpa: std.mem.Allocator, p: *const jit.Program) !Output {
    var a: Asm = .{ .gpa = gpa, .count = p.count };
    defer a.buf.deinit(gpa);
    defer a.fixups.deinit(gpa);
    defer a.table_refs.deinit(gpa);
    const offs = try gpa.alloc(u32, p.count + n_labels);
    defer gpa.free(offs);

    try enterStub(&a);
    try a.call(0); // vmMain
    try a.mov(.rax, .rbx);
    try exitStub(&a, offs);

    // ---- the program ----
    const mask = p.data_mask;
    const vm_addr = @intFromPtr(p.vm);
    for (p.ops, p.args, p.ret_pc, 0..) |op, arg, ret_pc, n| {
        offs[n] = a.pos();
        switch (op) {
            .undef, .ignore => {},
            .@"break" => {
                try a.movImm64(.rax, @intFromPtr(&p.vm.breakCount));
                try a.mem(null, false, &.{0xFF}, 0, .{ .base = .rax }); // inc dword [rax]
            },
            .enter => {
                try a.rr(null, false, &.{0x81}, 5, @backingInt(R.r14)); // sub r14d, imm32
                try a.imm32(arg);
            },
            .leave => {
                try a.rr(null, false, &.{0x81}, 0, @backingInt(R.r14)); // add r14d, imm32
                try a.imm32(arg);
                try a.byte(0xC3); // ret
            },
            .call => {
                try a.load(.rax, slot(0));
                try a.spAdd(-1);
                // save the return pc as the interpreter does
                try a.mov(.rcx, .r14);
                try a.mask(.rcx, mask);
                try a.storeImm(data(.rcx), ret_pc);
                try a.rr(null, false, &.{0x85}, 0, 0); // test eax, eax
                const to_vm = try a.jcc8(.ns);
                // system call: syscall(vm, ps, num), result pushed
                try a.mov(A[2], .rax);
                try a.mov(A[1], .r14);
                try a.movImm64(A[0], vm_addr);
                try a.ccall(@intFromPtr(&jit.syscall));
                try a.spAdd(1);
                try a.store(slot(0), .rax);
                const done = try a.jcc8(null);
                a.here(to_vm);
                try a.cmpImm(.rax, cast(i32, p.count));
                try a.jcc(.ae, a.label(.err_call));
                try a.rr(null, true, &.{0x3B}, @backingInt(R.rsp), @backingInt(R.r15)); // cmp rsp, r15
                try a.jcc(.b, a.label(.err_overflow));
                try a.bytes(&.{ 0x48, 0x8D, 0x0D }); // lea rcx, [rip + table]
                try a.table_refs.append(gpa, a.pos());
                try a.imm32(0);
                try a.mem(null, false, &.{0xFF}, 2, .{ .base = .rcx, .index = .rax, .scale = 3 }); // call [rcx + rax*8]
                a.here(done);
            },
            .push => try a.spAdd(1),
            .pop => try a.spAdd(-1),
            .@"const" => try a.push(.{ .imm = arg }),
            .local => {
                try a.lea(.rax, .{ .base = .r14, .disp = arg });
                try a.push(.{ .reg = .rax });
            },
            .jump => {
                try a.load(.rax, slot(0));
                try a.spAdd(-1);
                try a.cmpImm(.rax, cast(i32, p.count));
                try a.jcc(.ae, a.label(.err_jump));
                try a.bytes(&.{ 0x48, 0x8D, 0x0D }); // lea rcx, [rip + table]
                try a.table_refs.append(gpa, a.pos());
                try a.imm32(0);
                try a.mem(null, false, &.{0xFF}, 4, .{ .base = .rcx, .index = .rax, .scale = 3 }); // jmp [rcx + rax*8]
            },
            .eq, .ne, .lti, .lei, .gti, .gei, .ltu, .leu, .gtu, .geu => {
                try a.spAdd(-2);
                try a.load(.rax, slot(1));
                try a.mem(null, false, &.{0x3B}, 0, slot(2)); // cmp eax, r0
                const cc: Cond = switch (op) {
                    .eq => .e,
                    .ne => .ne,
                    .lti => .l,
                    .lei => .le,
                    .gti => .g,
                    .gei => .ge,
                    .ltu => .b,
                    .leu => .be,
                    .gtu => .a,
                    .geu => .ae,
                    else => unreachable,
                };
                try a.jcc(cc, cast(u32, arg));
            },
            .eqf, .nef, .ltf, .lef, .gtf, .gef => {
                // r1 in xmm0, r0 in xmm1; ucomiss: unordered sets ZF, PF, CF,
                // so ja/jae are false for NaN, as Zig's < <= > >= are
                try a.spAdd(-2);
                try a.sse(0x10, 0, slot(1));
                try a.sse(0x10, 1, slot(2));
                const swap = op == .ltf or op == .lef; // r1 < r0  <=>  r0 > r1
                try a.rr(null, false, &.{ 0x0F, 0x2E }, if (swap) 1 else 0, if (swap) 0 else 1); // ucomiss
                switch (op) {
                    .eqf => {
                        const skip = try a.jcc8(.p);
                        try a.jcc(.e, cast(u32, arg));
                        a.here(skip);
                    },
                    .nef => {
                        try a.jcc(.p, cast(u32, arg));
                        try a.jcc(.ne, cast(u32, arg));
                    },
                    .ltf, .gtf => try a.jcc(.a, cast(u32, arg)),
                    .lef, .gef => try a.jcc(.ae, cast(u32, arg)),
                    else => unreachable,
                }
            },
            .load1, .load2, .load4 => {
                try a.load(.rax, slot(0));
                try a.mask(.rax, mask);
                switch (op) {
                    .load1 => try a.mem(null, false, &.{ 0x0F, 0xB6 }, 0, data(.rax)), // movzx eax, byte
                    .load2 => try a.mem(null, false, &.{ 0x0F, 0xB7 }, 0, data(.rax)), // movzx eax, word
                    else => try a.load(.rax, data(.rax)),
                }
                try a.store(slot(0), .rax);
            },
            .store1, .store2, .store4 => {
                try a.spAdd(-2);
                try a.load(.rcx, slot(1)); // address
                try a.load(.rax, slot(2)); // value
                try a.mask(.rcx, mask);
                switch (op) {
                    .store1 => try a.mem(null, false, &.{0x88}, 0, data(.rcx)),
                    .store2 => try a.mem(0x66, false, &.{0x89}, 0, data(.rcx)),
                    else => try a.store(data(.rcx), .rax),
                }
            },
            .arg => {
                try a.load(.rax, slot(0));
                try a.spAdd(-1);
                try a.lea(.rcx, .{ .base = .r14, .disp = arg });
                try a.mask(.rcx, mask);
                try a.store(data(.rcx), .rax);
            },
            .block_copy => {
                try a.spAdd(-2);
                try a.load(A[1], slot(1)); // dest
                try a.load(A[2], slot(2)); // src
                try a.movImm(A[3], arg);
                try a.movImm64(A[0], vm_addr);
                try a.ccall(@intFromPtr(&jit.blockCopy));
            },
            .sex8, .sex16 => {
                try a.mem(null, false, &.{ 0x0F, if (op == .sex8) 0xBE else 0xBF }, 0, slot(0)); // movsx eax, byte/word
                try a.store(slot(0), .rax);
            },
            .negi => try a.mem(null, false, &.{0xF7}, 3, slot(0)), // neg dword
            .bcom => try a.mem(null, false, &.{0xF7}, 2, slot(0)), // not dword
            .add, .sub, .band, .bor, .bxor => {
                try a.spAdd(-1);
                try a.load(.rax, slot(1));
                const opc: u8 = switch (op) {
                    .add => 0x01,
                    .sub => 0x29,
                    .band => 0x21,
                    .bor => 0x09,
                    else => 0x31,
                };
                try a.mem(null, false, &.{opc}, 0, slot(0)); // op [r1], r0
            },
            .muli, .mulu => {
                try a.spAdd(-1);
                try a.load(.rax, slot(0));
                try a.mem(null, false, &.{ 0x0F, 0xAF }, 0, slot(1)); // imul eax, r0
                try a.store(slot(0), .rax);
            },
            .lsh, .rshi, .rshu => {
                try a.spAdd(-1);
                try a.load(.rcx, slot(1));
                const ext: u4 = switch (op) {
                    .lsh => 4,
                    .rshu => 5,
                    else => 7,
                };
                try a.mem(null, false, &.{0xD3}, ext, slot(0)); // shift dword [r1], cl
            },
            .divi, .modi, .divu, .modu => {
                try a.spAdd(-1);
                try a.load(.rcx, slot(1));
                try a.load(.rax, slot(0));
                try a.rr(null, false, &.{0x85}, 1, 1); // test ecx, ecx
                try a.jcc(.e, a.label(.err_div));
                if (op == .divi or op == .modi) {
                    try a.cmpImm(.rcx, -1);
                    const ok = try a.jcc8(.ne);
                    try a.cmpImm(.rax, std.math.minInt(i32));
                    try a.jcc(.e, a.label(.err_div));
                    a.here(ok);
                    try a.byte(0x99); // cdq
                    try a.rr(null, false, &.{0xF7}, 7, 1); // idiv ecx
                } else {
                    try a.bytes(&.{ 0x31, 0xD2 }); // xor edx, edx
                    try a.rr(null, false, &.{0xF7}, 6, 1); // div ecx
                }
                try a.store(slot(0), if (op == .divi or op == .divu) .rax else .rdx);
            },
            .negf => {
                try a.mem(null, false, &.{0x81}, 6, slot(0)); // xor dword, 0x80000000
                try a.imm32(std.math.minInt(i32));
            },
            .addf, .subf, .mulf, .divf => {
                try a.spAdd(-1);
                try a.sse(0x10, 0, slot(0));
                const opc: u8 = switch (op) {
                    .addf => 0x58,
                    .subf => 0x5C,
                    .mulf => 0x59,
                    else => 0x5E,
                };
                try a.sse(opc, 0, slot(1));
                try a.mem(0xF3, false, &.{ 0x0F, 0x11 }, 0, slot(0)); // movss [r1], xmm0
            },
            .cvif => {
                try a.sse(0x2A, 0, slot(0)); // cvtsi2ss xmm0, dword
                try a.mem(0xF3, false, &.{ 0x0F, 0x11 }, 0, slot(0));
            },
            .cvfi => {
                // cvttss2si: NaN and out of range give INT_MIN, as the interpreter
                try a.sse(0x2C, 0, slot(0));
                try a.store(slot(0), .rax);
            },
            _ => {}, // unknown opcodes are no-ops, as in the interpreter
        }
    }

    try sharedStubs(&a, offs);

    for (a.fixups.items) |fx| {
        const rel: i64 = @as(i64, offs[fx.target]) - (@as(i64, fx.pos) + 4);
        std.mem.writeInt(i32, a.buf.items[fx.pos..][0..4], cast(i32, rel), .little);
    }
    return .{
        .code = try a.buf.toOwnedSlice(gpa),
        .offsets = try gpa.dupe(u32, offs[0..p.count]),
        .table_refs = try a.table_refs.toOwnedSlice(gpa),
    };
}

/// Point the RIP-relative table references at the table, now that the code
/// has its final layout (code at 0, table at `table_off`).
pub fn linkTable(mem: [*]u8, code_len: usize, table_off: usize, refs: []const u32) void {
    _ = code_len;
    for (refs) |r| {
        const rel: i64 = cast(i64, table_off) - (@as(i64, r) + 4);
        std.mem.writeInt(i32, mem[r..][0..4], cast(i32, rel), .little);
    }
}
