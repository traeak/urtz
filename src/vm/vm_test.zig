//! Differential test: the Zig QVM interpreter (interp.zig) and JIT (jit.zig)
//! against the C interpreter (code/qcommon/vm_interpreted.c, no longer built
//! into the game).  Generates random, valid, stack-balanced QVM programs
//! covering every opcode -- unaligned loads/stores, block copies, forward
//! branches, calls, system calls that write VM memory and re-enter the VM --
//! runs each through all of them and compares the result, the whole data
//! segment and the system-call log.
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const t = @import("types.zig");
const Op = t.Op;
const interp = @import("interp.zig");
const has_jit = builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64;
const jit = if (has_jit) @import("jit.zig") else struct {};

extern fn ref_VM_PrepareInterpreter(vm: *t.Vm, header: *t.Header) void;
extern fn ref_VM_CallInterpreted(vm: *t.Vm, args: [*]const c_int) c_int;
extern fn VM_PrepareInterpreter(vm: *t.Vm, header: *t.Header) void;
extern fn VM_CallInterpreted(vm: *t.Vm, args: [*]const c_int) c_int;

extern fn VM_Compile(vm: *t.Vm, header: *t.Header) void;
extern fn VM_CallCompiled(vm: *t.Vm, args: [*]const c_int) c_int;

test {
    _ = interp;
    _ = jit;
    _ = t;
}

const Ins = struct { op: Op, arg: i32 = 0, label: ?u16 = null };

const DATA_SIZE = 1 << 16; // power of two; the stack is at the top
const LOW = 0x3fff; // stores go below this, away from the stack
const FRAME = 128; // ENTER/LEAVE size: 8 + 4*8 outgoing args, locals at 64..124
const MAX_ARGS = 8;

const Gen = struct {
    r: std.Random,
    code: std.ArrayList(Ins) = .empty,
    labels: std.ArrayList(?u32) = .empty,
    gpa: std.mem.Allocator,
    func2_label: u16 = 0,
    allow_calls: bool = true,
    loop_depth: u8 = 0,

    fn emit(g: *Gen, op: Op, arg: i32) !void {
        try g.code.append(g.gpa, .{ .op = op, .arg = arg });
    }
    fn newLabel(g: *Gen) !u16 {
        try g.labels.append(g.gpa, null);
        return cast(u16, g.labels.items.len - 1);
    }
    fn place(g: *Gen, l: u16) void {
        g.labels.items[l] = cast(u32, g.code.items.len);
    }

    fn constant(g: *Gen) i32 {
        const specials = [_]i32{ 0, 1, -1, 2, 31, 32, 255, 256, 65535, std.math.minInt(i32), std.math.maxInt(i32), 0x3f800000, @bitCast(@as(f32, -2.5)), 0x7fc00000, 0x7f800000 };
        return switch (g.r.uintLessThan(u8, 4)) {
            0 => specials[g.r.uintLessThan(usize, specials.len)],
            1 => g.r.intRangeAtMost(i32, -100, 100),
            2 => @bitCast(cast(f32, g.r.intRangeAtMost(i32, -1000, 1000)) / 7.0),
            else => g.r.int(i32),
        };
    }

    /// Code that pushes exactly one value.
    fn expr(g: *Gen, depth: u32) anyerror!void {
        const leaf = depth == 0 or g.r.uintLessThan(u8, 4) == 0;
        if (leaf) {
            switch (g.r.uintLessThan(u8, 4)) {
                0, 1 => try g.emit(.@"const", g.constant()),
                2 => {
                    try g.emit(.local, 64 + 4 * g.r.intRangeAtMost(i32, 0, 15));
                    try g.emit(.load4, 0);
                },
                else => {
                    try g.emit(.@"const", g.r.intRangeAtMost(i32, 0, DATA_SIZE + 8)); // any address, masked
                    try g.emit(([_]Op{ .load1, .load2, .load4 })[g.r.uintLessThan(usize, 3)], 0);
                },
            }
            return;
        }
        switch (g.r.uintLessThan(u8, 10)) {
            0 => {
                try g.expr(depth - 1);
                // (no OP_CVFI here: float -> int of NaN or out-of-range values
                // is undefined in the C reference; see the cvfi test)
                const ops = [_]Op{ .negi, .bcom, .sex8, .sex16, .negf, .cvif, .load1, .load2, .load4 };
                try g.emit(ops[g.r.uintLessThan(usize, ops.len)], 0);
            },
            1, 2, 3 => {
                try g.expr(depth - 1);
                try g.expr(depth - 1);
                // (float arithmetic only on finite values, below: which NaN's
                // bits an operation on two NaNs returns is unspecified -- it
                // changes with operand order, so with the optimiser)
                const ops = [_]Op{ .add, .sub, .muli, .mulu, .band, .bor, .bxor };
                try g.emit(ops[g.r.uintLessThan(usize, ops.len)], 0);
            },
            4 => { // shift, count 0..31
                try g.expr(depth - 1);
                try g.expr(depth - 1);
                try g.emit(.@"const", 31);
                try g.emit(.band, 0);
                try g.emit(([_]Op{ .lsh, .rshi, .rshu })[g.r.uintLessThan(usize, 3)], 0);
            },
            5 => { // division by +-2..255 (never 0 or -1)
                try g.expr(depth - 1);
                try g.expr(depth - 1);
                try g.emit(.@"const", 255);
                try g.emit(.band, 0);
                try g.emit(.@"const", 2);
                try g.emit(.bor, 0);
                if (g.r.boolean()) try g.emit(.negi, 0);
                try g.emit(([_]Op{ .divi, .modi, .divu, .modu })[g.r.uintLessThan(usize, 4)], 0);
            },
            6 => if (g.allow_calls) {
                // call func2 with arguments
                const n = g.r.uintLessThan(u8, 4);
                for (0..n) |a| {
                    try g.expr(depth - 1);
                    try g.emit(.arg, 8 + 4 * cast(i32, a));
                }
                try g.code.append(g.gpa, .{ .op = .@"const", .label = g.func2_label });
                if (g.r.boolean()) { // a computed target
                    try g.emit(.@"const", 0);
                    try g.emit(.add, 0);
                }
                try g.emit(.call, 0);
            } else try g.emit(.@"const", g.constant()),
            7 => { // system call 0..3
                const n = g.r.uintLessThan(u8, MAX_ARGS);
                for (0..n) |a| {
                    try g.expr(depth - 1);
                    try g.emit(.arg, 8 + 4 * cast(i32, a));
                }
                try g.emit(.@"const", -1 - @as(i32, g.r.uintLessThan(u8, 4)));
                if (g.r.boolean()) { // a computed number
                    try g.emit(.@"const", 0);
                    try g.emit(.bor, 0);
                }
                try g.emit(.call, 0);
            },
            8 => { // a function argument (vmMain's args / func2's)
                try g.emit(.local, FRAME + 8 + 4 * g.r.intRangeAtMost(i32, 0, 3));
                try g.emit(.load4, 0);
            },
            else => { // float maths on 15-bit ints (finite, never NaN), maybe back to int
                try g.expr(depth - 1);
                try g.emit(.@"const", 0x7fff);
                try g.emit(.band, 0);
                try g.emit(.cvif, 0);
                if (g.r.boolean()) try g.emit(.negf, 0);
                try g.expr(depth - 1);
                try g.emit(.@"const", 0x7fff);
                try g.emit(.band, 0);
                try g.emit(.@"const", 1);
                try g.emit(.bor, 0); // nonzero: no 0/0
                try g.emit(.cvif, 0);
                try g.emit(([_]Op{ .addf, .mulf, .subf, .divf })[g.r.uintLessThan(usize, 4)], 0);
                if (g.r.boolean()) {
                    try g.emit(.@"const", @bitCast(@as(f32, 0.37)));
                    try g.emit(.mulf, 0);
                }
                // in range for OP_CVFI (|x| < 2^31); else keep the float bits
                if (g.r.uintLessThan(u8, 4) != 0) try g.emit(.cvfi, 0);
            },
        }
    }

    /// Stack-balanced code.
    fn stmts(g: *Gen, n: u32) anyerror!void {
        var k: u32 = 0;
        while (k < n) : (k += 1) {
            switch (g.r.uintLessThan(u8, 9)) {
                0, 1 => { // global store, unaligned allowed
                    try g.emit(.@"const", g.r.intRangeAtMost(i32, 0, LOW));
                    try g.expr(3);
                    try g.emit(([_]Op{ .store1, .store2, .store4 })[g.r.uintLessThan(usize, 3)], 0);
                },
                2 => {
                    try g.emit(.local, 64 + 4 * g.r.intRangeAtMost(i32, 0, 15));
                    try g.expr(3);
                    try g.emit(.store4, 0);
                },
                3 => {
                    try g.emit(.@"const", g.r.intRangeAtMost(i32, 0, LOW));
                    try g.emit(.@"const", g.r.intRangeAtMost(i32, 0, LOW));
                    try g.emit(.block_copy, g.r.intRangeAtMost(i32, 0, 70));
                },
                4 => {
                    try g.expr(4);
                    try g.emit(.pop, 0);
                },
                5 => { // conditional forward branch over the next statements
                    const l = try g.newLabel();
                    try g.expr(2);
                    try g.expr(2);
                    const ops = [_]Op{ .eq, .ne, .lti, .lei, .gti, .gei, .ltu, .leu, .gtu, .geu, .eqf, .nef, .ltf, .lef, .gtf, .gef };
                    try g.code.append(g.gpa, .{ .op = ops[g.r.uintLessThan(usize, ops.len)], .label = l });
                    try g.stmts(g.r.uintLessThan(u32, 3));
                    g.place(l);
                },
                6 => { // unconditional jump over a statement
                    const l = try g.newLabel();
                    try g.code.append(g.gpa, .{ .op = .@"const", .label = l });
                    try g.emit(.jump, 0);
                    try g.stmts(1);
                    g.place(l);
                },
                7 => switch (g.r.uintLessThan(u8, 3)) {
                    0 => {
                        try g.emit(.push, 0);
                        try g.emit(.pop, 0);
                        try g.emit(.@"break", 0);
                        try g.emit(.ignore, 0);
                    },
                    1 => if (g.loop_depth < 2) { // loop 1..3 times: a backward branch
                        // counter in the frame's spare words (40..63), which
                        // nothing else in the program writes
                        const counter = 44 + 4 * @as(i32, g.loop_depth);
                        try g.emit(.local, counter);
                        try g.emit(.@"const", g.r.intRangeAtMost(i32, 1, 3));
                        try g.emit(.store4, 0);
                        const top = try g.newLabel();
                        g.place(top);
                        g.loop_depth += 1;
                        try g.stmts(g.r.uintLessThan(u32, 3) + 1);
                        g.loop_depth -= 1;
                        try g.emit(.local, counter);
                        try g.emit(.local, counter);
                        try g.emit(.load4, 0);
                        try g.emit(.@"const", 1);
                        try g.emit(.sub, 0);
                        try g.emit(.store4, 0);
                        try g.emit(.local, counter);
                        try g.emit(.load4, 0);
                        try g.emit(.@"const", 0);
                        try g.code.append(g.gpa, .{ .op = .gti, .label = top });
                    },
                    else => { // computed jump to one of two statements
                        const la = try g.newLabel();
                        const lb = try g.newLabel();
                        try g.code.append(g.gpa, .{ .op = .@"const", .label = la });
                        try g.expr(2);
                        try g.emit(.@"const", 1);
                        try g.emit(.band, 0);
                        try g.code.append(g.gpa, .{ .op = .@"const", .label = lb });
                        try g.code.append(g.gpa, .{ .op = .@"const", .label = la });
                        try g.emit(.sub, 0);
                        try g.emit(.muli, 0);
                        try g.emit(.add, 0);
                        try g.emit(.jump, 0);
                        g.place(la);
                        try g.stmts(1);
                        g.place(lb);
                        try g.stmts(1);
                    },
                },
                else => {
                    try g.expr(4);
                    try g.emit(.pop, 0);
                },
            }
        }
    }

    fn function(g: *Gen, n: u32) !void {
        try g.emit(.enter, FRAME);
        try g.stmts(n);
        try g.expr(3);
        try g.emit(.leave, FRAME);
    }

    /// vmMain at instruction 0, then func2 (which makes no calls).
    fn program(g: *Gen) !void {
        g.func2_label = try g.newLabel();
        try g.function(g.r.uintLessThan(u32, 25) + 1);
        g.place(g.func2_label);
        g.allow_calls = false;
        try g.function(g.r.uintLessThan(u32, 8) + 1);
    }

    /// Encode as a .qvm image (header + code + data).
    fn encode(g: *Gen, data: []const u8) ![]align(4) u8 {
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(g.gpa);
        for (g.code.items) |ins| {
            try code.append(g.gpa, @backingInt(ins.op));
            const v: i32 = if (ins.label) |l| cast(i32, g.labels.items[l].?) else ins.arg;
            switch (ins.op.operandSize()) {
                4 => try code.appendSlice(g.gpa, std.mem.asBytes(&std.mem.nativeToLittle(i32, v))),
                1 => try code.append(g.gpa, cast(u8, v)),
                else => {},
            }
        }
        const hdr_len = @sizeOf(t.Header);
        const img = try g.gpa.alignedAlloc(u8, .@"4", hdr_len + code.items.len + data.len);
        const h: *t.Header = @ptrCast(img.ptr);
        h.* = .{
            .vmMagic = t.VM_MAGIC_VER2,
            .instructionCount = cast(c_int, g.code.items.len),
            .codeOffset = hdr_len,
            .codeLength = cast(c_int, code.items.len),
            .dataOffset = cast(c_int, hdr_len + code.items.len),
            .dataLength = cast(c_int, data.len),
            .litLength = 0,
            .bssLength = 0,
            .jtrgLength = 0,
        };
        @memcpy(img[hdr_len..][0..code.items.len], code.items);
        @memcpy(img[hdr_len + code.items.len ..], data);
        return img;
    }
};

// ---- running ------------------------------------------------------------------

const Impl = struct {
    name: []const u8,
    prepare: *const fn (*t.Vm, *t.Header) callconv(.c) void,
    call: *const fn (*t.Vm, [*]const c_int) callconv(.c) c_int,
};
/// impls[0] is the reference.
const impls = [_]Impl{
    .{ .name = "C interpreter", .prepare = ref_VM_PrepareInterpreter, .call = ref_VM_CallInterpreted },
    .{ .name = "Zig interpreter", .prepare = VM_PrepareInterpreter, .call = VM_CallInterpreted },
} ++ if (has_jit) [_]Impl{.{ .name = "JIT", .prepare = VM_Compile, .call = VM_CallCompiled }} else [_]Impl{};

var cur_vm: *t.Vm = undefined;
var cur_impl: Impl = undefined;
var cur_log: *std.ArrayList([6]i64) = undefined;
var log_gpa: std.mem.Allocator = undefined;
var reentry: u32 = 0;

fn syscall(args: [*]isize) callconv(.c) isize {
    const vm = cur_vm;
    var h: u32 = 2166136261;
    for (args[0 .. MAX_ARGS + 1]) |a| h = (h ^ @as(u32, @truncate(@as(usize, @bitCast(a))))) *% 16777619;
    var r: isize = @as(i32, @bitCast(h));
    switch (args[0]) {
        1 => { // write VM memory
            const p: *align(1) i32 = @ptrCast(vm.dataBase.? + (@as(u32, @truncate(@as(usize, @bitCast(args[1])))) & LOW));
            p.* = @truncate(args[2]);
        },
        2 => if (reentry < 1) { // re-enter the VM
            reentry += 1;
            var a = [_]c_int{ 7, @truncate(args[1]), @truncate(args[2]), 0, 0, 0, 0, 0, 0, 0, 0 };
            r = cur_impl.call(vm, &a);
            reentry -= 1;
        },
        3 => r = @as(isize, 1) << 40 | 5, // wider than 32 bits: truncated by the VM
        4 => t.Com_Error(t.ERR_DROP, "error in a system call"), // longjmps out of the VM
        else => {},
    }
    cur_log.append(log_gpa, .{ args[0], args[1], args[2], args[3], args[4], r }) catch @panic("oom");
    return r;
}

const Result = struct {
    ret: [3]c_int,
    data: []u8,
    log: std.ArrayList([6]i64),
    programStack: c_int,
};

fn run(gpa: std.mem.Allocator, impl: Impl, img: []align(4) u8) !Result {
    const h: *t.Header = @ptrCast(img.ptr);
    const vm = try gpa.create(t.Vm);
    defer gpa.destroy(vm);
    vm.* = std.mem.zeroes(t.Vm);
    @memcpy(vm.name[0..4], "test");
    vm.systemCall = syscall;
    const data = try gpa.alloc(u8, DATA_SIZE + 4);
    @memset(data, 0);
    const dl: usize = cast(usize, h.dataLength);
    @memcpy(data[0..dl], img[cast(usize, h.dataOffset)..][0..dl]);
    vm.dataBase = data.ptr;
    vm.dataMask = DATA_SIZE - 1;
    const ips = try gpa.alloc(c_int, cast(usize, h.instructionCount));
    defer gpa.free(ips);
    vm.instructionPointers = ips.ptr;
    vm.instructionPointersLength = h.instructionCount * 4;
    vm.codeLength = h.codeLength;
    vm.programStack = DATA_SIZE;
    vm.stackBottom = DATA_SIZE - 0x2000;
    vm.compiled = 1;
    impl.prepare(vm, h);
    try std.testing.expect(vm.compiled == 1); // (the JIT didn't fall back)
    // the JIT's code has a destructor; the interpreters' is from the
    // Hunk_Alloc stub, calloc
    defer if (vm.destroy) |d| d(vm) else std.c.free(vm.codeBase);

    var res: Result = .{ .ret = undefined, .data = data, .log = .empty, .programStack = 0 };
    cur_vm = vm;
    cur_impl = impl;
    cur_log = &res.log;
    log_gpa = gpa;
    for (0..3) |n| {
        var a = [_]c_int{ cast(c_int, n), 11, -22, 33, 44, 55, 66, 77, 88, 99, 0 };
        res.ret[n] = impl.call(vm, &a);
    }
    res.programStack = vm.programStack;
    return res;
}

test "cvfi of NaN and out-of-range values gives INT_MIN, like x86" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { f32, i32 }{
        .{ std.math.nan(f32), std.math.minInt(i32) },
        .{ std.math.inf(f32), std.math.minInt(i32) },
        .{ -std.math.inf(f32), std.math.minInt(i32) },
        .{ 3e9, std.math.minInt(i32) },
        .{ -3e9, std.math.minInt(i32) },
        .{ -2147483648.0, std.math.minInt(i32) },
        .{ 2147483520.0, 2147483520 },
        .{ -7.9, -7 },
    };
    for (cases) |c| {
        var g: Gen = .{ .r = undefined, .gpa = gpa };
        defer g.code.deinit(gpa);
        defer g.labels.deinit(gpa);
        try g.emit(.enter, FRAME);
        try g.emit(.@"const", @bitCast(c[0]));
        try g.emit(.cvfi, 0);
        try g.emit(.leave, FRAME);
        const img = try g.encode(&.{});
        defer gpa.free(img);
        for (impls[1..]) |impl| {
            var r = try run(gpa, impl, img);
            defer gpa.free(r.data);
            defer r.log.deinit(gpa);
            errdefer std.debug.print("{s}: cvfi({e})\n", .{ impl.name, c[0] });
            try std.testing.expectEqual(c[1], r.ret[0]);
        }
    }
}

test "Zig QVM interpreter and JIT match the C interpreter on random programs" {
    const gpa = std.testing.allocator;
    var n_ins: usize = 0;
    for (0..2500) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var g: Gen = .{ .r = prng.random(), .gpa = gpa };
        defer g.code.deinit(gpa);
        defer g.labels.deinit(gpa);
        try g.program();
        n_ins += g.code.items.len;
        var data: [256]u8 = undefined;
        g.r.bytes(&data);
        const img = try g.encode(&data);
        defer gpa.free(img);

        var a = try run(gpa, impls[0], img);
        defer gpa.free(a.data);
        defer a.log.deinit(gpa);
        for (impls[1..]) |impl| {
            var b = try run(gpa, impl, img);
            defer gpa.free(b.data);
            defer b.log.deinit(gpa);

            errdefer std.debug.print("{s}, seed {d}: {d} instructions\n", .{ impl.name, seed, g.code.items.len });
            try std.testing.expectEqualSlices(c_int, &a.ret, &b.ret);
            try std.testing.expectEqual(a.programStack, b.programStack);
            try std.testing.expectEqual(a.log.items.len, b.log.items.len);
            for (a.log.items, b.log.items) |x, y| try std.testing.expectEqualSlices(i64, &x, &y);
            try std.testing.expectEqualSlices(u8, a.data, b.data);
        }
    }
    try std.testing.expect(100_000 < n_ins);
}

// ---- errors ---------------------------------------------------------------------

extern fn test_catch(f: *const fn (*t.Vm, [*]const c_int) callconv(.c) c_int, vm: *t.Vm, args: [*]const c_int, err: *?[*:0]const u8) c_int;

/// Run vmMain(0) of a program built by `build` with `impl`, catching
/// Com_Error; returns its message, or null.
fn runCatching(gpa: std.mem.Allocator, impl: Impl, build: *const fn (*Gen) anyerror!void) !?[]const u8 {
    var g: Gen = .{ .r = undefined, .gpa = gpa };
    defer g.code.deinit(gpa);
    defer g.labels.deinit(gpa);
    try build(&g);
    const img = try g.encode(&.{});
    defer gpa.free(img);
    const h: *t.Header = @ptrCast(img.ptr);
    const vm = try gpa.create(t.Vm);
    defer gpa.destroy(vm);
    vm.* = std.mem.zeroes(t.Vm);
    vm.systemCall = syscall;
    const data = try gpa.alloc(u8, DATA_SIZE + 4);
    defer gpa.free(data);
    @memset(data, 0);
    vm.dataBase = data.ptr;
    vm.dataMask = DATA_SIZE - 1;
    const ips = try gpa.alloc(c_int, cast(usize, h.instructionCount));
    defer gpa.free(ips);
    vm.instructionPointers = ips.ptr;
    vm.instructionPointersLength = h.instructionCount * 4;
    vm.codeLength = h.codeLength;
    vm.programStack = DATA_SIZE;
    vm.compiled = 1;
    impl.prepare(vm, h);
    defer if (vm.destroy) |d| d(vm) else std.c.free(vm.codeBase);
    var log: std.ArrayList([6]i64) = .empty;
    defer log.deinit(gpa);
    cur_vm = vm;
    cur_impl = impl;
    cur_log = &log;
    log_gpa = gpa;
    reentry = 0; // (a longjmp skips the handler's decrement)
    var err: ?[*:0]const u8 = null;
    var a: [11]c_int = @splat(0);
    _ = test_catch(impl.call, vm, &a, &err);
    // after an error the engine restarts the VM; check this one still runs
    vm.programStack = DATA_SIZE;
    a[0] = 1;
    var err2: ?[*:0]const u8 = null;
    _ = test_catch(impl.call, vm, &a, &err2);
    if (err2) |e| std.debug.print("second call: {s}\n", .{e});
    return if (err) |e| std.mem.span(e) else null;
}

const programs = struct {
    /// vmMain(0) makes system call 4, which raises an error; vmMain(1) returns.
    fn syscallError(g: *Gen) !void {
        const ret = try g.newLabel();
        try g.emit(.enter, FRAME);
        try g.emit(.local, FRAME + 8);
        try g.emit(.load4, 0);
        try g.emit(.@"const", 0);
        try g.code.append(g.gpa, .{ .op = .ne, .label = ret });
        try g.emit(.@"const", -5);
        try g.emit(.call, 0);
        try g.emit(.pop, 0);
        g.place(ret);
        try g.emit(.@"const", 1);
        try g.emit(.leave, FRAME);
    }
    /// The same from a VM re-entered through system call 2 (vmMain(7)).
    fn nestedSyscallError(g: *Gen) !void {
        const inner = try g.newLabel();
        const ret = try g.newLabel();
        try g.emit(.enter, FRAME);
        try g.emit(.local, FRAME + 8);
        try g.emit(.load4, 0);
        try g.emit(.@"const", 7);
        try g.code.append(g.gpa, .{ .op = .eq, .label = inner });
        try g.emit(.local, FRAME + 8);
        try g.emit(.load4, 0);
        try g.emit(.@"const", 0);
        try g.code.append(g.gpa, .{ .op = .ne, .label = ret });
        try g.emit(.@"const", -3); // re-enter
        try g.emit(.call, 0);
        try g.emit(.pop, 0);
        try g.code.append(g.gpa, .{ .op = .@"const", .label = ret });
        try g.emit(.jump, 0);
        g.place(inner);
        try g.emit(.@"const", -5);
        try g.emit(.call, 0);
        try g.emit(.pop, 0);
        g.place(ret);
        try g.emit(.@"const", 1);
        try g.emit(.leave, FRAME);
    }
    fn prologue(g: *Gen) !void {
        try g.emit(.enter, FRAME);
        try g.emit(.local, FRAME + 8);
        try g.emit(.load4, 0);
        try g.emit(.@"const", 0);
        try g.code.append(g.gpa, .{ .op = .ne, .label = 0 });
    }
    fn epilogue(g: *Gen) !void {
        g.place(0);
        try g.emit(.@"const", 1);
        try g.emit(.leave, FRAME);
    }
    fn badCall(g: *Gen) !void {
        _ = try g.newLabel();
        try prologue(g);
        try g.emit(.@"const", 1 << 20);
        try g.emit(.call, 0);
        try g.emit(.pop, 0);
        try epilogue(g);
    }
    fn badJump(g: *Gen) !void {
        _ = try g.newLabel();
        try prologue(g);
        try g.emit(.@"const", 1 << 20);
        try g.emit(.jump, 0);
        try epilogue(g);
    }
    fn divZero(g: *Gen) !void {
        _ = try g.newLabel();
        try prologue(g);
        try g.emit(.@"const", 1);
        try g.emit(.@"const", 0);
        try g.emit(.divi, 0);
        try g.emit(.pop, 0);
        try epilogue(g);
    }
    fn divOverflow(g: *Gen) !void {
        _ = try g.newLabel();
        try prologue(g);
        try g.emit(.@"const", std.math.minInt(i32));
        try g.emit(.@"const", -1);
        try g.emit(.modi, 0);
        try g.emit(.pop, 0);
        try epilogue(g);
    }
    /// vmMain(0) calls itself forever.
    fn recurse(g: *Gen) !void {
        _ = try g.newLabel();
        try prologue(g);
        try g.emit(.@"const", 0);
        try g.emit(.call, 0);
        try g.emit(.pop, 0);
        try epilogue(g);
    }
};

test "errors raised in and by the VM" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { *const fn (*Gen) anyerror!void, []const u8, bool }{
        .{ programs.syscallError, "error in a system call", false },
        .{ programs.nestedSyscallError, "error in a system call", false },
        .{ programs.badCall, "VM program counter out of range in OP_CALL", false },
        .{ programs.badJump, "VM program counter out of range in OP_JUMP", false },
        .{ programs.divZero, "VM integer division error", false },
        .{ programs.divOverflow, "VM integer division error", false },
        // the interpreter doesn't bound recursion (its stack wraps)
        .{ programs.recurse, "VM call stack overflow", true },
    };
    // (not the C interpreter: it crashes on these, SIGFPE for the divisions)
    for (impls[1..]) |impl| for (cases) |c| {
        if (c[2] and !std.mem.eql(u8, impl.name, "JIT")) continue;
        const err = try runCatching(gpa, impl, c[0]);
        errdefer std.debug.print("{s}: expected \"{s}\", got \"{?s}\"\n", .{ impl.name, c[1], err });
        try std.testing.expect(err != null);
        try std.testing.expectEqualStrings(c[1], err.?);
    };
}

// ---- checked system-call arguments (args.zig) ----

const vmargs = @import("args.zig");

/// The check test_catch runs: op 0 block(a1, a2), 1 array(a1, a2, a3),
/// 2 string(a1), 3 stringN(a1, a2), 4 room(a1).  Returns the offset of the
/// pointer from dataBase (-1 for NULL), or room's result.
var arg_op: u8 = 0;
fn argCheck(vm: *t.Vm, a: [*]const c_int) callconv(.c) c_int {
    const base = @intFromPtr(vm.dataBase.?);
    const p: ?*const anyopaque = switch (arg_op) {
        0 => vmargs.block(vm, 7, a[1], a[2]),
        1 => vmargs.array(vm, 7, a[1], a[2], a[3]),
        2 => vmargs.string(vm, 7, a[1]),
        3 => vmargs.stringN(vm, 7, a[1], a[2]),
        else => return vmargs.room(vm, 7, a[1]),
    };
    return if (p) |q| cast(c_int, @intFromPtr(q) - base) else -1;
}

/// The offset the check returns, or null when it raised ERR_DROP.
fn checkArg(vm: *t.Vm, op: u8, a1: c_int, a2: c_int, a3: c_int) ?c_int {
    arg_op = op;
    var a = [_]c_int{ 0, a1, a2, a3 };
    var err: ?[*:0]const u8 = null;
    const r = test_catch(argCheck, vm, &a, &err);
    if (err) |e| {
        std.testing.expect(std.mem.indexOf(u8, std.mem.span(e), "system call 7 passed") != null) catch @panic("message");
        return null;
    }
    return r;
}

test "checked system-call arguments stay inside the data segment" {
    const gpa = std.testing.allocator;
    const data = try gpa.alloc(u8, DATA_SIZE + 4);
    defer gpa.free(data);
    @memset(data, 'x');
    var vm = std.mem.zeroes(t.Vm);
    @memcpy(vm.name[0..4], "test");
    vm.dataBase = data.ptr;
    vm.dataMask = DATA_SIZE - 1;
    const end: c_int = DATA_SIZE;
    const ex = std.testing.expectEqual;

    // blocks: up to the end of the segment, not a byte past it
    for ([_]c_int{ 1, 4, 12, 56, 4096, DATA_SIZE - 1 }) |len| {
        try ex(@as(?c_int, end - len), checkArg(&vm, 0, end - len, len, 0));
        if (1 < len) try ex(@as(?c_int, null), checkArg(&vm, 0, end - len + 1, len, 0)); // (end itself wraps to 0)
    }
    try ex(@as(?c_int, 0), checkArg(&vm, 0, end, 0, 0)); // (masked to 0)
    try ex(@as(?c_int, 4), checkArg(&vm, 0, 4, DATA_SIZE - 4, 0));
    try ex(@as(?c_int, null), checkArg(&vm, 0, 4, DATA_SIZE - 3, 0));
    try ex(@as(?c_int, null), checkArg(&vm, 0, 1, DATA_SIZE, 0));
    try ex(@as(?c_int, null), checkArg(&vm, 0, 16, -1, 0)); // negative lengths
    try ex(@as(?c_int, null), checkArg(&vm, 0, 16, std.math.minInt(c_int), 0));
    try ex(@as(?c_int, -1), checkArg(&vm, 0, 0, 1 << 30, 0)); // NULL stays NULL
    // the address is masked into the segment, as VM_ArgPtr does
    try ex(@as(?c_int, 5), checkArg(&vm, 0, DATA_SIZE + 5, 8, 0));
    try ex(@as(?c_int, end - 8), checkArg(&vm, 0, -8, 8, 0));
    try ex(@as(?c_int, null), checkArg(&vm, 0, -8, 9, 0));

    // arrays: count * size, without overflow
    try ex(@as(?c_int, end - 120), checkArg(&vm, 1, end - 120, 10, 12));
    try ex(@as(?c_int, null), checkArg(&vm, 1, end - 120, 11, 12));
    try ex(@as(?c_int, null), checkArg(&vm, 1, 64, -1, 12));
    try ex(@as(?c_int, null), checkArg(&vm, 1, 64, -1, -12)); // (a positive product)
    try ex(@as(?c_int, null), checkArg(&vm, 1, 64, 1 << 30, 1 << 30));
    try ex(@as(?c_int, null), checkArg(&vm, 1, 64, std.math.minInt(c_int), std.math.minInt(c_int)));
    try ex(@as(?c_int, 64), checkArg(&vm, 1, 64, 0, 1 << 30));

    // strings: the NUL must be inside the segment
    data[DATA_SIZE - 1] = 0;
    try ex(@as(?c_int, end - 10), checkArg(&vm, 2, end - 10, 0, 0));
    try ex(@as(?c_int, end - 1), checkArg(&vm, 2, end - 1, 0, 0));
    data[DATA_SIZE - 1] = 'x'; // (data[DATA_SIZE] is 'x' too: the pad isn't the segment)
    try ex(@as(?c_int, null), checkArg(&vm, 2, end - 10, 0, 0));
    data[100] = 0;
    try ex(@as(?c_int, 50), checkArg(&vm, 2, 50, 0, 0));
    // strncpy's source: n bytes, or up to a NUL
    try ex(@as(?c_int, end - 10), checkArg(&vm, 3, end - 10, 10, 0));
    try ex(@as(?c_int, null), checkArg(&vm, 3, end - 10, 11, 0));
    try ex(@as(?c_int, 50), checkArg(&vm, 3, 50, 1 << 20, 0));
    try ex(@as(?c_int, null), checkArg(&vm, 3, 50, -1, 0));
    // room: bytes to the end
    try ex(@as(?c_int, 10), checkArg(&vm, 4, end - 10, 0, 0));
    try ex(@as(?c_int, DATA_SIZE - 1), checkArg(&vm, 4, 1, 0, 0));
    try ex(@as(?c_int, null), checkArg(&vm, 4, 0, 0, 0));

    // a native module passes real pointers through unchecked
    var dummy: u8 = 0;
    vm.entryPoint = &dummy;
    const raw: isize = @bitCast(@intFromPtr(data.ptr) + DATA_SIZE * 2);
    try std.testing.expectEqual(@as(usize, @bitCast(raw)), @intFromPtr(vmargs.block(&vm, 7, raw, 1 << 20).?));
    try std.testing.expectEqual(@as(usize, @bitCast(raw)), @intFromPtr(vmargs.string(&vm, 7, raw).?));
}
