//! What the cgame's and the ui's system calls share (src/client/cgame.zig,
//! ui.zig): the arguments a VM passes, checked against its memory (VMB,
//! VMS and the like, src/vm/args.zig), and C's conversions.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");

pub const Args = [*c]isize;

/// Sys_Milliseconds: a function, but on Windows a pointer to one, which
/// translate-c would define rather than refer to
pub const milliseconds = if (@import("builtin").os.tag == .windows) struct {
    extern var Sys_Milliseconds: ?*const fn () callconv(.c) c_int;
    fn get() c_int {
        return Sys_Milliseconds.?();
    }
}.get else c.Sys_Milliseconds;

/// An unsigned result (a qboolean, an e_status) as the call's result, as C
/// converts it: on a 32-bit target, its bits
pub fn uret(v: c_uint) isize {
    return if (@bitSizeOf(isize) == 32) @bitCast(v) else v;
}

/// C's (int) of a float on x86-64 (cvttss2si): out of range or NaN is
/// INT_MIN, where Zig's @intFromFloat would be undefined.
pub fn toInt(f: f32) c_int {
    if (f != f or !(-2147483648.0 <= f and f < 2147483648.0)) return std.math.minInt(c_int);
    return cast(c_int, f);
}

/// C's (unsigned) of a float on x86-64, as clang does it: through a
/// 64-bit cvttss2si, NaN and out of range giving 0.
pub fn toUint(f: f32) c_uint {
    if (f != f or !(-9223372036854775808.0 <= f and f < 9223372036854775808.0)) return 0;
    const v: i64 = cast(i64, f);
    return @truncate(@as(u64, @bitCast(v)));
}

pub fn int(a: Args, n: usize) c_int {
    return @truncate(a[n]);
}

pub fn uint(a: Args, n: usize) c_uint {
    return @bitCast(int(a, n));
}

/// VMF: a float's bits in the low half of the argument
pub fn flt(a: Args, n: usize) f32 {
    const bits: u32 = @truncate(@as(usize, @bitCast(a[n])));
    return @bitCast(bits);
}

/// A VM pointer for C: UrT's QVMs pass unaligned ones, and C takes them.
pub fn ptr(comptime T: type, p: ?*anyopaque) [*c]T {
    @setRuntimeSafety(false);
    return @ptrCast(@alignCast(p));
}

/// VMB: len bytes at argument n, checked against the VM's memory
pub fn block(a: Args, n: usize, len: isize) ?*anyopaque {
    return c.VM_ArgBlock(a[0], a[n], len);
}

/// VMT: one T
pub fn typed(comptime T: type, a: Args, n: usize) [*c]T {
    return ptr(T, block(a, n, @sizeOf(T)));
}

/// VMT for what this file writes itself
pub fn mine(comptime T: type, a: Args, n: usize) *align(1) T {
    return @ptrCast(block(a, n, @sizeOf(T)).?);
}

/// VMV: a vec3_t
pub fn vec(a: Args, n: usize) [*c]f32 {
    return ptr(f32, block(a, n, @sizeOf(c.vec3_t)));
}

/// VMN: count Ts
pub fn array(comptime T: type, a: Args, n: usize, count: isize) [*c]T {
    return ptr(T, c.VM_ArgArray(a[0], a[n], count, @sizeOf(T)));
}

/// VMS: a string
pub fn str(a: Args, n: usize) [*c]u8 {
    return c.VM_ArgString(a[0], a[n]);
}

/// a length for memset and the like (VM_ArgBlock has checked it)
pub fn size(n: isize) usize {
    return @bitCast(n);
}

/// FloatAsInt: a float's bits as the call's result
pub fn floatAsInt(f: f64) isize {
    return @as(i32, @bitCast(cast(f32, f)));
}
