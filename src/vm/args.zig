//! Checked pointer arguments for the engine's system-call handlers
//! (cl_cgame.c, cl_ui.c, sv_game.c).  A QVM passes pointers as offsets
//! into its data segment.  VM_ArgPtr masks such an offset into the segment
//! but can't know how far the engine will read or write from it.  These
//! take that extent too and raise ERR_DROP when it leaves the segment:
//!
//!   VM_ArgBlock(call, addr, len)          len bytes
//!   VM_ArgArray(call, addr, count, size)  count * size bytes
//!   VM_ArgString(call, addr)              a NUL-terminated string
//!   VM_ArgStringN(call, addr, n)          a string read by strncpy(.., n)
//!
//! `call` is the system-call number, for the message.  Address 0 is NULL,
//! as with VM_ArgPtr: many handlers take optional pointers.  A native
//! module (dll) passes real pointers, which are returned unchecked.
const std = @import("std");
const t = @import("types.zig");
const Vm = t.Vm;

/// The segment's size; the masked offsets are below it.
fn segment(vm: *const Vm) usize {
    return @as(usize, @intCast(vm.dataMask)) + 1;
}

fn offset(vm: *const Vm, addr: isize) usize {
    return @as(usize, @bitCast(addr)) & @as(usize, @intCast(vm.dataMask));
}

fn fail(vm: *const Vm, call: isize, what: [*:0]const u8, addr: isize, len: isize) noreturn {
    t.Com_Error(t.ERR_DROP, "%s: system call %d passed %s at 0x%x (%lld bytes) outside its data segment (%u bytes)", @as([*:0]const u8, @ptrCast(&vm.name)), @as(c_int, @truncate(call)), what, @as(c_uint, @truncate(@as(usize, @bitCast(addr)))), @as(c_longlong, len), @as(c_uint, @intCast(segment(vm))));
}

/// [addr, addr + len) within the data segment, or ERR_DROP.
pub fn block(vm: *Vm, call: isize, addr: isize, len: isize) ?*anyopaque {
    if (addr == 0) return null;
    if (vm.entryPoint != null) return @ptrFromInt(@as(usize, @bitCast(addr)));
    const off = offset(vm, addr);
    if (len < 0 or segment(vm) - off < @as(usize, @intCast(len))) fail(vm, call, "a block", addr, len);
    return vm.dataBase.? + off;
}

/// count elements of size bytes.
pub fn array(vm: *Vm, call: isize, addr: isize, count: isize, size: isize) ?*anyopaque {
    if (addr == 0) return null;
    if (vm.entryPoint != null) return @ptrFromInt(@as(usize, @bitCast(addr)));
    if (count < 0 or size < 0) fail(vm, call, "an array", addr, count);
    const len = std.math.mul(isize, count, size) catch fail(vm, call, "an array", addr, count);
    return block(vm, call, addr, len);
}

/// A string with its NUL inside the segment.
pub fn string(vm: *Vm, call: isize, addr: isize) ?[*:0]const u8 {
    if (addr == 0) return null;
    if (vm.entryPoint != null) return @ptrFromInt(@as(usize, @bitCast(addr)));
    const off = offset(vm, addr);
    const rest = vm.dataBase.?[off..segment(vm)];
    if (std.mem.indexOfScalar(u8, rest, 0) == null) fail(vm, call, "a string", addr, @intCast(rest.len));
    return @ptrCast(rest.ptr);
}

/// strncpy's source: a NUL or n bytes, whichever comes first, inside the
/// segment.
pub fn stringN(vm: *Vm, call: isize, addr: isize, n: isize) ?[*]const u8 {
    if (addr == 0) return null;
    if (vm.entryPoint != null) return @ptrFromInt(@as(usize, @bitCast(addr)));
    if (n < 0) fail(vm, call, "a string", addr, n);
    const off = offset(vm, addr);
    const rest = vm.dataBase.?[off..segment(vm)];
    if (rest.len < @as(usize, @intCast(n)) and std.mem.indexOfScalar(u8, rest, 0) == null) fail(vm, call, "a string", addr, n);
    return rest.ptr;
}

/// Bytes from addr to the segment's end, for a handler that writes a
/// string of unknown length in place (bounded by the callee).
pub fn room(vm: *Vm, call: isize, addr: isize) c_int {
    if (vm.entryPoint != null) return std.math.maxInt(c_int);
    if (addr == 0) fail(vm, call, "a string", addr, 0);
    return std.math.cast(c_int, segment(vm) - offset(vm, addr)) orelse std.math.maxInt(c_int);
}
