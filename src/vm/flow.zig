//! What a QVM program does with its operand stack, for a JIT that keeps
//! values in registers. Only programs of the shape compilers make are
//! accepted; the others run on the translator that assumes nothing.
//!
//! Accepted means, for every way through the program:
//!   * it is a row of functions: ENTER f ... LEAVE f, and none runs on into
//!     the next one;
//!   * branches, and jumps to a constant, stay in their function, and the
//!     operand stack is as deep where they land as where they leave;
//!   * the depth at every instruction is known, and small.
//! Calls that land on anything but an ENTER, and computed jumps out of the
//! function or to where the stack isn't empty, are errors when they happen.
//! So programStack stays what the function's ENTER made it, and an address
//! in the frame that ENTER checked needs no check of its own.
const std = @import("std");
const cast = @import("cast").cast;
const jit = @import("jit.zig");
const Op = @import("types.zig").Op;

/// The deepest operand stack accepted (jit.zig's spare slots allow it).
pub const MAX_DEPTH = 30;
/// Bytes above a frame that are the caller's: the return address, the
/// caller's programStack, and the arguments.
pub const CALLER = 48;

pub const Flow = struct {
    /// Operand stack depth before each instruction.
    depth: []u8,
    /// Branched to, or jumped to by a constant.
    target: []bool,
    /// A load whose value is used as a float.
    float: []bool,
    /// The function (its ENTER) of each instruction.
    func: []u32,
    /// By its ENTER: the instruction after the function's last.
    end: []u32,

    /// Whether instruction `n` may go to `to` with `depth` values on the
    /// stack: in the same function, not its ENTER, and as deep there.
    pub fn lands(f: *const Flow, p: *const jit.Program, n: usize, to: i32, depth: u8) bool {
        if (to < 0 or p.count <= to) return false;
        const at = cast(usize, to);
        return f.func[at] == f.func[n] and p.ops[at] != .enter and f.depth[at] == depth;
    }

    pub fn deinit(f: *Flow, gpa: std.mem.Allocator) void {
        gpa.free(f.depth);
        gpa.free(f.target);
        gpa.free(f.float);
        gpa.free(f.func);
        gpa.free(f.end);
    }
};

/// How many values an instruction takes off the stack, and puts on it.
fn effect(op: Op) struct { u8, u8 } {
    return switch (op) {
        .push, .@"const", .local => .{ 0, 1 },
        .pop, .jump, .leave, .arg => .{ 1, 0 },
        .call, .load1, .load2, .load4, .sex8, .sex16, .negi, .bcom, .negf, .cvif, .cvfi => .{ 1, 1 },
        .add, .sub, .divi, .divu, .modi, .modu, .muli, .mulu, .band, .bor, .bxor, .lsh, .rshi, .rshu, .addf, .subf, .divf, .mulf => .{ 2, 1 },
        .store1, .store2, .store4, .block_copy => .{ 2, 0 },
        else => if (op.isBranch()) .{ 2, 0 } else .{ 0, 0 },
    };
}

fn takesFloats(op: Op) bool {
    return switch (op) {
        .eqf, .nef, .ltf, .lef, .gtf, .gef, .addf, .subf, .divf, .mulf, .negf, .cvfi => true,
        else => false,
    };
}

/// The program's flow, or null when it isn't of the accepted shape.
pub fn analyze(gpa: std.mem.Allocator, p: *const jit.Program) !?Flow {
    const n_ops: usize = p.count;
    if (n_ops == 0 or p.ops[0] != .enter or 1 << 30 < p.data_mask) return null;
    var f: Flow = .{ .depth = &.{}, .target = &.{}, .float = &.{}, .func = &.{}, .end = &.{} };
    var keep = false;
    defer if (!keep) f.deinit(gpa);
    f.depth = try gpa.alloc(u8, n_ops);
    f.target = try gpa.alloc(bool, n_ops);
    @memset(f.target, false);
    f.float = try gpa.alloc(bool, n_ops);
    @memset(f.float, false);
    f.func = try gpa.alloc(u32, n_ops);
    f.end = try gpa.alloc(u32, n_ops);

    // the functions, and the depths along the instructions
    var depth: u8 = 0;
    var enter: u32 = 0;
    var makers: [MAX_DEPTH + 1]usize = undefined; // what made each value
    for (p.ops, p.args, 0..) |op, arg, n| {
        if (op == .enter) {
            if (n != 0) {
                if (p.ops[n - 1] != .leave and p.ops[n - 1] != .jump) return null;
                f.end[enter] = cast(u32, n);
            }
            if (depth != 0 or arg < 0 or p.data_mask < @as(i64, arg) + CALLER) return null;
            enter = cast(u32, n);
        }
        f.func[n] = enter;
        f.depth[n] = depth;
        const takes, const makes = effect(op);
        if (depth < takes) return null;
        if (takesFloats(op)) for (makers[depth - takes + 1 .. depth + 1]) |m| {
            if (p.ops[m] == .load4) f.float[m] = true;
        };
        depth = depth - takes + makes;
        if (MAX_DEPTH < depth) return null;
        if (makes == 1) makers[depth] = n;
        if (op == .leave and (depth != 0 or arg != p.args[enter])) return null;
    }
    const last = p.ops[n_ops - 1];
    if (last != .leave and last != .jump) return null;
    f.end[enter] = cast(u32, n_ops);

    // where branches and jumps land
    for (p.ops, p.args, 0..) |op, arg, n| {
        if (op.isBranch()) {
            if (!f.lands(p, n, arg, f.depth[n] - 2)) return null;
            f.target[cast(usize, arg)] = true;
        } else if (op == .jump) {
            const after = f.depth[n] - 1;
            if (p.ops[n - 1] == .@"const" and !f.target[n]) {
                const to = p.args[n - 1];
                // (one out of the function is an error when it runs)
                if (f.lands(p, n, to, after)) f.target[cast(usize, to)] = true else if (after != 0) return null;
            } else if (after != 0) return null;
        }
    }
    keep = true;
    return f;
}
