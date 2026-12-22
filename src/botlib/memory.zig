//! The bot library's memory (l_memory.c): blocks from the engine's zone
//! (botimport.GetMemory) and hunk (botimport.HunkAlloc), each with an id in
//! front so that FreeMemory gives back only the zone's.  (The C's
//! MEMORYMANEGER, a list of the blocks with labels, was compiled out: so
//! PrintUsedMemorySize and PrintMemoryLabels print nothing, and
//! MemoryByteSize and DumpMemory don't exist.)
//!
//! Faults of the C, fixed here and in the C (tested in util_test.zig):
//!  - the id was an unsigned long in front of the block: 4 bytes on Windows
//!    and 32-bit, which left every block only 4-aligned (a struct of
//!    pointers or doubles misaligned).  It is kept in 8 now.
//!  - a block the engine didn't give (null) was cleared anyway, and
//!    FreeMemory(NULL) read the id before address 0.
//!  - a size past an int was cut to one for the engine (which takes an
//!    int): 4 GB asked for was a few bytes given, and then 4 GB cleared.
//!    Such a size gets no block now.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

const MEM_ID: c_ulong = 0x12345678;
const HUNK_ID: c_ulong = 0x87654321;
/// the room in front of a block, the id at its end
const HEADER = 8;

fn idOf(block: [*]u8) *align(1) c_ulong {
    return @ptrCast(block - @sizeOf(c_ulong));
}

/// the size for the engine, which takes an int: none past one
fn engineSize(size: c_ulong) ?c_int {
    if (std.math.maxInt(c_int) - HEADER < size) return null;
    return cast(c_int, size + HEADER);
}

fn tagged(ptr: ?*anyopaque, id: c_ulong) ?*anyopaque {
    const p: [*]u8 = @ptrCast(ptr orelse return null);
    idOf(p + HEADER).* = id;
    return p + HEADER;
}

fn cleared(ptr: ?*anyopaque, size: c_ulong) ?*anyopaque {
    const p: [*]u8 = @ptrCast(ptr orelse return null);
    @memset(p[0..size], 0);
    return p;
}

export fn GetMemory(size: c_ulong) ?*anyopaque {
    return tagged(c.botimport.GetMemory.?(engineSize(size) orelse return null), MEM_ID);
}

export fn GetClearedMemory(size: c_ulong) ?*anyopaque {
    return cleared(GetMemory(size), size);
}

export fn GetHunkMemory(size: c_ulong) ?*anyopaque {
    return tagged(c.botimport.HunkAlloc.?(engineSize(size) orelse return null), HUNK_ID);
}

export fn GetClearedHunkMemory(size: c_ulong) ?*anyopaque {
    return cleared(GetHunkMemory(size), size);
}

export fn FreeMemory(ptr: ?*anyopaque) void {
    const p: [*]u8 = @ptrCast(ptr orelse return);
    if (idOf(p).* == MEM_ID) c.botimport.FreeMemory.?(p - HEADER);
}

export fn AvailableMemory() c_int {
    return c.botimport.AvailableMemory.?();
}

export fn PrintUsedMemorySize() void {}

export fn PrintMemoryLabels() void {}
