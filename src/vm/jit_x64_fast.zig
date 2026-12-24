//! x86-64 code for the QVM programs flow.zig accepts, which all compiled
//! ones are: values stay in registers between instructions, constants and
//! addresses go into the instructions that use them, and what lies in the
//! frame ENTER checked is accessed without a mask. The others get
//! jit_x64.zig's code, whose registers, entry and error exits this shares.
//!
//! What differs in the registers:
//!   * rbx, the operand stack's index, stands still in a function: value
//!     number i (from 1) belongs in slot i, and is there only when it has
//!     to be: where paths meet, over a call, or when registers run out;
//!   * a function returns its value in eax;
//!   * rax, rcx, rdx, xmm0 and xmm1 are scratch; `ints` and `floats` hold
//!     values. No value stays in a register over a call.
//! The data segment gets every store, in order, that the interpreter makes.
const std = @import("std");
const cast = @import("cast").cast;
const jit = @import("jit.zig");
const flow = @import("flow.zig");
const x64 = @import("jit_x64.zig");
const Op = @import("types.zig").Op;
const R = x64.R;
const A = x64.A;
const Mem = x64.Mem;
const Asm = x64.Asm;
const slot = x64.slot;

/// Registers that hold values: ones a C function may change, so nothing has
/// to be saved on entry.
const ints: []const R = if (x64.win64) &.{ .r8, .r9, .r10, .r11 } else &.{ .rsi, .rdi, .r8, .r9, .r10, .r11 };
const floats: []const u4 = if (x64.win64) &.{ 2, 3, 4, 5 } else &.{ 2, 3, 4, 5, 6, 7, 8, 9 };

/// Where a value of the operand stack is.
const Val = union(enum) {
    /// In the operand stack's slot of that number.
    slot: u8,
    imm: i32,
    /// programStack plus this.
    local: i32,
    int: R,
    float: u4,
};

/// Targets past the instructions and labels: a literal, a jump table.
const LITERAL = 1 << 30;
const TABLE = 1 << 31;

const Gen = struct {
    a: Asm,
    p: *const jit.Program,
    f: *const flow.Flow,
    vals: [flow.MAX_DEPTH + 1]Val = undefined,
    depth: u8 = 0,
    ints_used: std.EnumSet(R) = .empty,
    floats_used: u16 = 0,
    /// What ENTER took, in the function being compiled.
    frame: i32 = 0,
    literals: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    /// The functions (their ENTER) that have computed jumps.
    tables: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,

    // ---- values ----

    fn push(g: *Gen, v: Val) void {
        g.depth += 1;
        g.vals[g.depth] = v;
    }
    /// The top value; its register, if any, stays taken until `free`.
    fn pop(g: *Gen) Val {
        g.depth -= 1;
        return g.vals[g.depth + 1];
    }
    fn free(g: *Gen, v: Val) void {
        switch (v) {
            .int => |r| g.ints_used.remove(r),
            .float => |x| g.floats_used &= ~(@as(u16, 1) << x),
            else => {},
        }
    }

    /// Put value `i` in its slot. Changes no flags; rax for a local.
    fn spill(g: *Gen, i: u8) !void {
        const v = g.vals[i];
        switch (v) {
            .slot => return,
            .imm => |k| try g.a.storeImm(slot(i), k),
            .local => |d| {
                try g.a.lea(.rax, .{ .base = .r14, .disp = d });
                try g.a.store(slot(i), .rax);
            },
            .int => |r| try g.a.store(slot(i), r),
            .float => |x| try g.a.sse(0x11, x, slot(i)),
        }
        g.free(v);
        g.vals[i] = .{ .slot = i };
    }
    /// Everything to the slots: where another path may arrive or leave.
    fn spillAll(g: *Gen) !void {
        for (1..@as(usize, g.depth) + 1) |i| try g.spill(cast(u8, i));
    }
    /// What is in registers to the slots, for a call.
    fn spillRegisters(g: *Gen) !void {
        for (1..@as(usize, g.depth) + 1) |i| switch (g.vals[i]) {
            .int, .float => try g.spill(cast(u8, i)),
            else => {},
        };
    }

    fn newInt(g: *Gen) !R {
        while (true) {
            for (ints) |r| if (!g.ints_used.contains(r)) {
                g.ints_used.insert(r);
                return r;
            };
            // the value used last goes to its slot
            for (1..@as(usize, g.depth) + 1) |i| if (g.vals[i] == .int) {
                try g.spill(cast(u8, i));
                break;
            } else continue;
        }
    }
    fn newFloat(g: *Gen) !u4 {
        while (true) {
            for (floats) |x| if (g.floats_used & @as(u16, 1) << x == 0) {
                g.floats_used |= @as(u16, 1) << x;
                return x;
            };
            for (1..@as(usize, g.depth) + 1) |i| if (g.vals[i] == .float) {
                try g.spill(cast(u8, i));
                break;
            } else continue;
        }
    }

    /// The value in `r`.
    fn intTo(g: *Gen, v: Val, r: R) !void {
        switch (v) {
            .slot => |i| try g.a.load(r, slot(i)),
            .imm => |k| if (k == 0) try g.a.rr(null, false, &.{0x31}, @backingInt(r), @backingInt(r)) else try g.a.movImm(r, k),
            .local => |d| try g.a.lea(r, .{ .base = .r14, .disp = d }),
            .int => |s| if (s != r) try g.a.mov(r, s),
            .float => |x| try g.a.rr(0x66, false, &.{ 0x0F, 0x7E }, x, @backingInt(r)), // movd r, x
        }
    }
    /// The value in some register, to be read: its own, or else `scratch`.
    fn readInt(g: *Gen, v: Val, scratch: R) !R {
        if (v == .int) return v.int;
        try g.intTo(v, scratch);
        return scratch;
    }
    /// The value in a register that may be changed.
    fn ownInt(g: *Gen, v: Val) !R {
        if (v == .int) return v.int;
        const r = try g.newInt();
        try g.intTo(v, r);
        g.free(v);
        return r;
    }

    /// op x, float value (in a register, a slot, or a literal).
    fn sse(g: *Gen, pfx: ?u8, op: u8, x: u4, v: Val) !void {
        switch (v) {
            .slot => |i| try g.a.mem(pfx, false, &.{ 0x0F, op }, x, slot(i)),
            .imm => |k| try g.sseLiteral(pfx, op, x, @bitCast(k)),
            .local, .int => {
                const r = try g.readInt(v, .rax);
                try g.a.rr(0x66, false, &.{ 0x0F, 0x6E }, 1, @backingInt(r)); // movd xmm1, r
                try g.a.rr(pfx, false, &.{ 0x0F, op }, x, 1);
            },
            .float => |y| try g.a.rr(pfx, false, &.{ 0x0F, op }, x, y),
        }
    }
    fn sseLiteral(g: *Gen, pfx: ?u8, op: u8, x: u4, bits: u32) !void {
        const entry = try g.literals.getOrPut(g.a.gpa, bits);
        if (pfx) |b| try g.a.byte(b);
        try g.a.rex(false, x, 0, 0);
        try g.a.bytes(&.{ 0x0F, op, @as(u8, x & 7) << 3 | 5 }); // [rip + rel32]
        try g.a.rel32(LITERAL | cast(u32, entry.index));
    }
    /// The value in `x`.
    fn floatTo(g: *Gen, v: Val, x: u4) !void {
        switch (v) {
            .imm => |k| if (k == 0) try g.a.rr(null, false, &.{ 0x0F, 0x57 }, x, x) else try g.sse(0xF3, 0x10, x, v),
            .local, .int => {
                const r = try g.readInt(v, .rax);
                try g.a.rr(0x66, false, &.{ 0x0F, 0x6E }, x, @backingInt(r));
            },
            .float => |y| if (x != y) try g.a.rr(null, false, &.{ 0x0F, 0x28 }, x, y), // movaps
            .slot => try g.sse(0xF3, 0x10, x, v),
        }
    }
    fn readFloat(g: *Gen, v: Val, scratch: u4) !u4 {
        if (v == .float) return v.float;
        try g.floatTo(v, scratch);
        return scratch;
    }
    fn ownFloat(g: *Gen, v: Val) !u4 {
        if (v == .float) return v.float;
        const x = try g.newFloat();
        try g.floatTo(v, x);
        g.free(v);
        return x;
    }

    /// The data segment at an address, for `size` bytes. Changes the
    /// value's register, or uses rax.
    fn at(g: *Gen, v: Val, size: i32) !Mem {
        const mask = g.p.data_mask;
        switch (v) {
            .imm => |k| return .{ .base = .r12, .disp = @bitCast(@as(u32, @bitCast(k)) & mask) },
            .local => |d| if (0 <= d and @as(i64, d) + size <= @as(i64, g.frame) + flow.CALLER)
                return .{ .base = .r12, .index = .r14, .disp = d },
            else => {},
        }
        const r = try g.readInt(v, .rax);
        try g.a.mask(r, mask);
        return .{ .base = .r12, .index = r };
    }

    // ---- instructions ----

    /// Group 1 operation with a constant: add 0, or 1, and 4, sub 5, xor 6,
    /// cmp 7.
    fn opImm(g: *Gen, ext: u4, r: R, k: i32) !void {
        if (-128 <= k and k <= 127) {
            try g.a.rr(null, false, &.{0x83}, ext, @backingInt(r));
            try g.a.byte(@bitCast(cast(i8, k)));
        } else {
            try g.a.rr(null, false, &.{0x81}, ext, @backingInt(r));
            try g.a.imm32(k);
        }
    }
    /// op r, value: `opc` is the form with a memory operand on the right.
    fn opInt(g: *Gen, opc: u8, r: R, v: Val) !void {
        if (v == .slot) return g.a.mem(null, false, &.{opc}, @backingInt(r), slot(v.slot));
        const s = try g.readInt(v, .rcx);
        try g.a.rr(null, false, &.{opc}, @backingInt(r), @backingInt(s));
    }
    /// movzx/movsx r32, r8 or r16 (a REX prefix makes any register's low
    /// byte reachable).
    fn extend(g: *Gen, opc: u8, dst: R, src: R) !void {
        const d: u4 = @backingInt(dst);
        const s: u4 = @backingInt(src);
        try g.a.bytes(&.{ 0x40 | @as(u8, d >> 3) << 2 | @as(u8, s >> 3), 0x0F, opc, 0xC0 | @as(u8, d & 7) << 3 | @as(u8, s & 7) });
    }

    fn store(g: *Gen, m: Mem, v: Val, size: u8) !void {
        switch (v) {
            .imm => |k| switch (size) {
                1 => {
                    try g.a.mem(null, false, &.{0xC6}, 0, m);
                    try g.a.byte(@truncate(@as(u32, @bitCast(k))));
                },
                2 => {
                    try g.a.mem(0x66, false, &.{0xC7}, 0, m);
                    try g.a.bytes(&std.mem.toBytes(std.mem.nativeToLittle(u16, @truncate(@as(u32, @bitCast(k))))));
                },
                else => try g.a.storeImm(m, k),
            },
            .float => |x| if (size == 4) return g.a.sse(0x11, x, m) else {
                try g.intTo(v, .rcx);
                try g.storeRegister(m, .rcx, size);
            },
            else => try g.storeRegister(m, try g.readInt(v, .rcx), size),
        }
    }
    fn storeRegister(g: *Gen, m: Mem, r: R, size: u8) !void {
        std.debug.assert(m.base == .r12); // its REX prefix makes any register's low byte reachable
        switch (size) {
            1 => try g.a.mem(null, false, &.{0x88}, @backingInt(r), m),
            2 => try g.a.mem(0x66, false, &.{0x89}, @backingInt(r), m),
            else => try g.a.store(m, r),
        }
    }

    fn call(g: *Gen, ret_pc: i32) !void {
        const to = g.pop();
        const ret: Mem = .{ .base = .r12, .index = .r14 };
        if (to == .imm and to.imm < 0) {
            try g.spillRegisters();
            try g.a.storeImm(ret, ret_pc);
            try g.a.movImm(A[2], to.imm);
            try g.syscall();
        } else if (to == .imm and to.imm < g.p.count and g.p.ops[cast(usize, to.imm)] == .enter) {
            try g.spillRegisters();
            try g.a.storeImm(ret, ret_pc);
            try g.checkStack();
            try g.a.spAdd(cast(i8, g.depth));
            try g.a.call(cast(u32, to.imm));
            try g.a.spAdd(-cast(i8, g.depth));
        } else {
            try g.intTo(to, .rax);
            g.free(to);
            try g.spillRegisters();
            try g.a.storeImm(ret, ret_pc);
            try g.a.rr(null, false, &.{0x85}, 0, 0); // test eax, eax
            const to_vm = try g.a.jcc8(.ns);
            try g.a.mov(A[2], .rax);
            try g.syscall();
            const done = try g.a.jcc8(null);
            g.a.here(to_vm);
            try g.a.cmpImm(.rax, cast(i32, g.p.count));
            try g.a.jcc(.ae, g.a.label(.err_call));
            try g.checkStack();
            try g.a.spAdd(cast(i8, g.depth));
            try g.a.bytes(&.{ 0x48, 0x8D, 0x0D }); // lea rcx, [rip + table]
            try g.a.table_refs.append(g.a.gpa, g.a.pos());
            try g.a.imm32(0);
            try g.a.mem(null, false, &.{0xFF}, 2, .{ .base = .rcx, .index = .rax, .scale = 3 }); // call [rcx + rax*8]
            try g.a.spAdd(-cast(i8, g.depth));
            g.a.here(done);
        }
        const r = try g.newInt();
        try g.a.mov(r, .rax);
        g.push(.{ .int = r });
    }
    /// syscall(vm, ps, num), with num in place.
    fn syscall(g: *Gen) !void {
        try g.a.mov(A[1], .r14);
        try g.a.movImm64(A[0], @intFromPtr(g.p.vm));
        try g.a.ccall(@intFromPtr(&jit.syscall));
    }
    fn checkStack(g: *Gen) !void {
        try g.a.rr(null, true, &.{0x3B}, @backingInt(R.rsp), @backingInt(R.r15)); // cmp rsp, r15
        try g.a.jcc(.b, g.a.label(.err_overflow));
    }

    fn jump(g: *Gen, n: usize) !void {
        const to = g.pop();
        if (to == .imm) {
            const ok = g.f.lands(g.p, n, to.imm, g.depth) and (g.depth == 0 or g.f.target[cast(usize, to.imm)]);
            if (!ok) return g.a.jmp(g.a.label(.err_jump));
            try g.spillAll();
            return g.a.jmp(cast(u32, to.imm));
        }
        defer g.free(to);
        // (only a jump that is itself branched to: no compiler makes one)
        if (g.depth != 0) return g.a.jmp(g.a.label(.err_jump));
        const enter = g.f.func[n];
        const table = try g.tables.getOrPut(g.a.gpa, enter);
        try g.intTo(to, .rax);
        if (enter != 0) try g.opImm(5, .rax, cast(i32, enter)); // sub
        try g.a.cmpImm(.rax, cast(i32, g.f.end[enter] - enter));
        try g.a.jcc(.ae, g.a.label(.err_jump));
        try g.a.bytes(&.{ 0x48, 0x8D, 0x0D }); // lea rcx, [rip + table]
        try g.a.rel32(TABLE | cast(u32, table.index));
        try g.a.mem(null, true, &.{0x63}, 0, .{ .base = .rcx, .index = .rax, .scale = 2 }); // movsxd rax, [rcx + rax*4]
        try g.a.rr(null, true, &.{0x01}, 1, 0); // add rax, rcx
        try g.a.bytes(&.{ 0xFF, 0xE0 }); // jmp rax
    }

    fn branch(g: *Gen, op: Op, to: u32) !void {
        const b = g.pop();
        const a = g.pop();
        try g.spillAll();
        const r = try g.readInt(a, .rax);
        if (b == .imm) {
            if (b.imm == 0) try g.a.rr(null, false, &.{0x85}, @backingInt(r), @backingInt(r)) // test
            else try g.opImm(7, r, b.imm);
        } else try g.opInt(0x3B, r, b);
        g.free(a);
        g.free(b);
        try g.a.jcc(switch (op) {
            .eq => .e,
            .ne => .ne,
            .lti => .l,
            .lei => .le,
            .gti => .g,
            .gei => .ge,
            .ltu => .b,
            .leu => .be,
            .gtu => .a,
            else => .ae,
        }, to);
    }
    fn branchFloat(g: *Gen, op: Op, to: u32) !void {
        var b = g.pop();
        var a = g.pop();
        try g.spillAll();
        // ucomiss: unordered sets ZF, PF and CF, so ja and jae are false for
        // a NaN; a < b is b > a
        if (op == .ltf or op == .lef) std.mem.swap(Val, &a, &b);
        const x = try g.readFloat(a, 0);
        try g.sse(null, 0x2E, x, b);
        g.free(a);
        g.free(b);
        switch (op) {
            .eqf => {
                const skip = try g.a.jcc8(.p);
                try g.a.jcc(.e, to);
                g.a.here(skip);
            },
            .nef => {
                try g.a.jcc(.p, to);
                try g.a.jcc(.ne, to);
            },
            .ltf, .gtf => try g.a.jcc(.a, to),
            else => try g.a.jcc(.ae, to),
        }
    }

    fn load(g: *Gen, op: Op, as_float: bool) !void {
        const v = g.pop();
        const m = try g.at(v, switch (op) {
            .load1 => 1,
            .load2 => 2,
            else => 4,
        });
        if (as_float) {
            const x = try g.newFloat();
            try g.a.sse(0x10, x, m);
            g.free(v);
            return g.push(.{ .float = x });
        }
        const r = if (v == .int) v.int else try g.newInt();
        switch (op) {
            .load1 => try g.a.mem(null, false, &.{ 0x0F, 0xB6 }, @backingInt(r), m), // movzx
            .load2 => try g.a.mem(null, false, &.{ 0x0F, 0xB7 }, @backingInt(r), m),
            else => try g.a.load(r, m),
        }
        if (v != .int) g.free(v);
        g.push(.{ .int = r });
    }

    fn arithmetic(g: *Gen, op: Op) !void {
        var b = g.pop();
        var a = g.pop();
        if (op != .sub and a == .imm) std.mem.swap(Val, &a, &b);
        if (b == .imm and (op == .add or op == .sub)) {
            const k = if (op == .add) b.imm else 0 -% b.imm;
            if (a == .imm) return g.push(.{ .imm = a.imm +% k });
            if (a == .local) return g.push(.{ .local = a.local +% k });
        }
        const r = try g.ownInt(a);
        const ext: u4, const opc: u8 = switch (op) {
            .add => .{ 0, 0x03 },
            .sub => .{ 5, 0x2B },
            .band => .{ 4, 0x23 },
            .bor => .{ 1, 0x0B },
            else => .{ 6, 0x33 },
        };
        if (b == .imm) {
            if (b.imm != 0 or op == .band) try g.opImm(ext, r, b.imm);
        } else try g.opInt(opc, r, b);
        g.free(b);
        g.push(.{ .int = r });
    }
    fn multiply(g: *Gen) !void {
        var b = g.pop();
        var a = g.pop();
        if (a == .imm) std.mem.swap(Val, &a, &b);
        const r = try g.ownInt(a);
        if (b == .imm) {
            try g.a.rr(null, false, &.{0x69}, @backingInt(r), @backingInt(r)); // imul r, r, imm32
            try g.a.imm32(b.imm);
        } else if (b == .slot) {
            try g.a.mem(null, false, &.{ 0x0F, 0xAF }, @backingInt(r), slot(b.slot));
        } else {
            const s = try g.readInt(b, .rcx);
            try g.a.rr(null, false, &.{ 0x0F, 0xAF }, @backingInt(r), @backingInt(s));
        }
        g.free(b);
        g.push(.{ .int = r });
    }
    fn shift(g: *Gen, op: Op) !void {
        const b = g.pop();
        const a = g.pop();
        const ext: u4 = switch (op) {
            .lsh => 4,
            .rshu => 5,
            else => 7,
        };
        const r = try g.ownInt(a);
        if (b == .imm) {
            try g.a.rr(null, false, &.{0xC1}, ext, @backingInt(r));
            try g.a.byte(cast(u8, b.imm & 31)); // (as the processor does)
        } else {
            try g.intTo(b, .rcx);
            try g.a.rr(null, false, &.{0xD3}, ext, @backingInt(r));
        }
        g.free(b);
        g.push(.{ .int = r });
    }
    fn divide(g: *Gen, op: Op) !void {
        const b = g.pop();
        const a = g.pop();
        const signed = op == .divi or op == .modi;
        try g.intTo(b, .rcx);
        try g.intTo(a, .rax);
        g.free(a);
        g.free(b);
        if (b != .imm or b.imm == 0) {
            try g.a.rr(null, false, &.{0x85}, 1, 1); // test ecx, ecx
            try g.a.jcc(.e, g.a.label(.err_div));
        }
        if (signed) {
            if (b != .imm or b.imm == -1) {
                try g.a.cmpImm(.rcx, -1);
                const ok = try g.a.jcc8(.ne);
                try g.a.cmpImm(.rax, std.math.minInt(i32));
                try g.a.jcc(.e, g.a.label(.err_div));
                g.a.here(ok);
            }
            try g.a.byte(0x99); // cdq
            try g.a.rr(null, false, &.{0xF7}, 7, 1); // idiv ecx
        } else {
            try g.a.bytes(&.{ 0x31, 0xD2 }); // xor edx, edx
            try g.a.rr(null, false, &.{0xF7}, 6, 1); // div ecx
        }
        const r = try g.newInt();
        try g.a.mov(r, if (op == .divi or op == .divu) .rax else .rdx);
        g.push(.{ .int = r });
    }
    fn arithmeticFloat(g: *Gen, op: Op) !void {
        const b = g.pop();
        const a = g.pop();
        const x = try g.ownFloat(a);
        try g.sse(0xF3, switch (op) {
            .addf => 0x58,
            .subf => 0x5C,
            .mulf => 0x59,
            else => 0x5E,
        }, x, b);
        g.free(b);
        g.push(.{ .float = x });
    }

    fn blockCopy(g: *Gen, count: i32) !void {
        const src = g.pop();
        const dst = g.pop();
        try g.spillRegisters();
        try g.intTo(dst, .rax); // (neither is an argument's register)
        try g.intTo(src, .r10);
        g.free(dst);
        g.free(src);
        try g.a.mov(A[1], .rax);
        try g.a.mov(A[2], .r10);
        try g.a.movImm(A[3], count);
        try g.a.movImm64(A[0], @intFromPtr(g.p.vm));
        try g.a.ccall(@intFromPtr(&jit.blockCopy));
    }

    fn instruction(g: *Gen, n: usize) !void {
        const op = g.p.ops[n];
        const arg = g.p.args[n];
        switch (op) {
            .undef, .ignore => {},
            .@"break" => {
                try g.a.movImm64(.rax, @intFromPtr(&g.p.vm.breakCount));
                try g.a.mem(null, false, &.{0xFF}, 0, .{ .base = .rax }); // inc dword [rax]
            },
            .enter => {
                g.frame = arg;
                if (arg != 0) try g.opImm(5, .r14, arg);
                // the frame and the caller's words above it are in the data
                // segment (below it, programStack is a huge unsigned number)
                try g.a.cmpImm(.r14, cast(i32, @as(i64, g.p.data_mask) + 1 - arg - flow.CALLER));
                try g.a.jcc(.a, g.a.label(.err_overflow));
            },
            .leave => {
                const v = g.pop();
                try g.intTo(v, .rax);
                g.free(v);
                if (arg != 0) try g.opImm(0, .r14, arg);
                try g.a.byte(0xC3); // ret
            },
            .call => try g.call(g.p.ret_pc[n]),
            .push => g.push(.{ .imm = 0 }), // (any value: nothing was returned)
            .pop => g.free(g.pop()),
            .@"const" => g.push(.{ .imm = arg }),
            .local => g.push(.{ .local = arg }),
            .jump => try g.jump(n),
            .eq, .ne, .lti, .lei, .gti, .gei, .ltu, .leu, .gtu, .geu => try g.branch(op, cast(u32, arg)),
            .eqf, .nef, .ltf, .lef, .gtf, .gef => try g.branchFloat(op, cast(u32, arg)),
            .load1, .load2, .load4 => try g.load(op, g.f.float[n]),
            .store1, .store2, .store4, .arg => {
                const v = g.pop();
                const to: Val = if (op == .arg) .{ .local = arg } else g.pop();
                const size: u8 = switch (op) {
                    .store1 => 1,
                    .store2 => 2,
                    else => 4,
                };
                try g.store(try g.at(to, size), v, size);
                g.free(to);
                g.free(v);
            },
            .block_copy => try g.blockCopy(arg),
            .sex8, .sex16 => {
                const r = try g.ownInt(g.pop());
                try g.extend(if (op == .sex8) 0xBE else 0xBF, r, r);
                g.push(.{ .int = r });
            },
            .negi, .bcom => {
                const r = try g.ownInt(g.pop());
                try g.a.rr(null, false, &.{0xF7}, if (op == .negi) 3 else 2, @backingInt(r));
                g.push(.{ .int = r });
            },
            .add, .sub, .band, .bor, .bxor => try g.arithmetic(op),
            .muli, .mulu => try g.multiply(),
            .lsh, .rshi, .rshu => try g.shift(op),
            .divi, .modi, .divu, .modu => try g.divide(op),
            .negf => {
                const x = try g.ownFloat(g.pop());
                try g.sseLiteral(0xF3, 0x10, 0, 1 << 31);
                try g.a.rr(null, false, &.{ 0x0F, 0x57 }, x, 0); // xorps
                g.push(.{ .float = x });
            },
            .addf, .subf, .mulf, .divf => try g.arithmeticFloat(op),
            .cvif => {
                const v = g.pop();
                const r = try g.readInt(v, .rax);
                const x = try g.newFloat();
                try g.a.rr(null, false, &.{ 0x0F, 0x57 }, x, x); // (cvtsi2ss waits for x's old value)
                try g.a.rr(0xF3, false, &.{ 0x0F, 0x2A }, x, @backingInt(r));
                g.free(v);
                g.push(.{ .float = x });
            },
            .cvfi => {
                // cvttss2si: NaN and out of range give INT_MIN
                const v = g.pop();
                const x = try g.readFloat(v, 0);
                const r = try g.newInt();
                try g.a.rr(0xF3, false, &.{ 0x0F, 0x2C }, @backingInt(r), x);
                g.free(v);
                g.push(.{ .int = r });
            },
            _ => {}, // unknown opcodes are no-ops, as in the interpreter
        }
    }
};

pub fn compile(gpa: std.mem.Allocator, p: *const jit.Program, f: *const flow.Flow) !x64.Output {
    var g: Gen = .{ .a = .{ .gpa = gpa, .count = p.count }, .p = p, .f = f };
    const a = &g.a;
    defer a.buf.deinit(gpa);
    defer a.fixups.deinit(gpa);
    defer a.table_refs.deinit(gpa);
    defer g.literals.deinit(gpa);
    defer g.tables.deinit(gpa);
    const offs = try gpa.alloc(u32, p.count + x64.n_labels);
    defer gpa.free(offs);

    try x64.enterStub(a);
    try a.call(0); // vmMain
    try a.store(slot(1), .rax);
    try a.movImm(.rax, 1); // one value on the operand stack
    try x64.exitStub(a, offs);

    for (0..p.count) |n| {
        std.debug.assert(g.depth == f.depth[n]);
        if (f.target[n]) try g.spillAll();
        offs[n] = a.pos();
        try g.instruction(n);
    }
    try x64.sharedStubs(a, offs);

    // literals, then the jump tables: where each instruction of the
    // function is, from the table's start
    while (a.pos() % 4 != 0) try a.byte(0xCC);
    const literals = a.pos();
    for (g.literals.keys()) |bits| try a.imm32(@bitCast(bits));
    const tables = try gpa.alloc(u32, g.tables.count());
    defer gpa.free(tables);
    for (g.tables.keys(), tables) |enter, *at| {
        at.* = a.pos();
        for (enter..f.end[enter]) |n| {
            const to = if (p.ops[n] != .enter and f.depth[n] == 0) offs[n] else offs[a.label(.err_jump)];
            try a.imm32(cast(i32, @as(i64, to) - at.*));
        }
    }
    for (a.fixups.items) |fx| {
        const to = if (fx.target & TABLE != 0) tables[fx.target & ~@as(u32, TABLE)] else if (fx.target & LITERAL != 0) literals + 4 * (fx.target & ~@as(u32, LITERAL)) else offs[fx.target];
        std.mem.writeInt(i32, a.buf.items[fx.pos..][0..4], cast(i32, @as(i64, to) - (@as(i64, fx.pos) + 4)), .little);
    }

    // a computed call may only go to an ENTER
    const entries = try gpa.alloc(u32, p.count);
    errdefer gpa.free(entries);
    for (entries, p.ops, offs[0..p.count]) |*e, op, at| e.* = if (op == .enter) at else offs[a.label(.err_call)];
    const code = try a.buf.toOwnedSlice(gpa);
    errdefer gpa.free(code);
    return .{ .code = code, .offsets = entries, .table_refs = try a.table_refs.toOwnedSlice(gpa) };
}
