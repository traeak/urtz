//! The engine's memory, in Zig (port of the zone and the hunk in
//! code/qcommon/common.c).
//!
//! The zone is for small things that come and go (strings, structures): one
//! block of memory cut into a ring of blocks, each with a header and a mark
//! at its end that tells when something wrote past it.  Strings have a small
//! zone of their own, so that they don't cut up the big one.
//!
//! The hunk is for what a level needs: one block with a stack from either
//! end.  One side takes what stays until the hunk is cleared, the other what
//! is needed for a moment, as files being loaded; when nothing temporary is
//! there the sides can change places, so that memory already touched is used.
//!
//! The same as the C, which src/qcommon/common_test.zig compares against,
//! with these bugs fixed the same way:
//!  - A size below 0, or so near an int's end that a header took it past,
//!    got a block too small for anything or moved the hunk's end back over
//!    what was there.  An error now, as for too much.
//!  - com_hunkMegs and com_zoneMegs from 2048 on went past an int: 4096 was
//!    none at all.  2047 is the most now.
//!  - Com_TouchMemory looked at the wrong end of the hunk's upper side.
//!
//! The C's ZONE_DEBUG and HUNK_DEBUG, which the build never set, and
//! Hunk_Trash, Z_LogHeap and Hunk_Log, which nothing called without them,
//! are left out.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const common = @import("common.zig");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn CL_ShutdownCGame() void;
extern fn CL_ShutdownUI() void;
extern fn SV_ShutdownGameProgs() void;
extern fn CIN_CloseAllVideos() void;
extern fn VM_Clear() void;

/// Sizes that still fit an int with a header and rounding
const max_alloc = std.math.maxInt(c_int) - 256;
const max_megs = 2047;
const meg = 1024 * 1024;
const word = @sizeOf(usize);

// ---- the zone --------------------------------------------------------------

const zone_id: c_int = 0x1d4a11;
/// Less than this left of a block stays with it
const min_fragment = 64;

const Block = extern struct {
    size: c_int, // with the header and what is left over
    tag: c_int, // 0: free
    next: *Block,
    prev: *Block,
    id: c_int, // zone_id

    fn at(b: *align(1) Block, offset: c_int) usize {
        return @intFromPtr(b) +% @as(usize, @bitCast(@as(isize, offset)));
    }
    /// The mark at its end
    fn mark(b: *align(1) Block) *align(1) c_int {
        return @ptrFromInt(b.at(b.size) -% 4);
    }
};

const Zone = extern struct {
    size: c_int, // all of it, with this
    used: c_int,
    list: Block, // the start and the end of the ring
    rover: *Block,

    /// One free block
    fn clear(zone: *Zone, size: c_int) void {
        const b: *Block = @ptrFromInt(@intFromPtr(zone) + @sizeOf(Zone));
        zone.list = .{ .next = b, .prev = b, .tag = 1, .id = 0, .size = 0 };
        zone.rover = b;
        zone.size = size;
        zone.used = 0;
        b.* = .{ .prev = &zone.list, .next = &zone.list, .tag = 0, .id = zone_id, .size = size - @sizeOf(Zone) };
    }
};

var main_zone: *Zone = undefined;
var small_zone: *Zone = undefined;
var zone_total: c_int = 0;

fn zoneOf(tag: c_int) *Zone {
    return if (tag == c.TAG_SMALL) small_zone else main_zone;
}

export fn Z_AvailableMemory() c_int {
    return main_zone.size - main_zone.used;
}

export fn Z_Free(ptr: ?*anyopaque) void {
    if (ptr == null) Com_Error(c.ERR_DROP, "Z_Free: NULL pointer");

    const found: *align(1) Block = @ptrFromInt(@intFromPtr(ptr) -% @sizeOf(Block));
    if (found.id != zone_id) Com_Error(c.ERR_FATAL, "Z_Free: freed a pointer without ZONEID");
    if (found.tag == 0) Com_Error(c.ERR_FATAL, "Z_Free: freed a freed pointer");
    // CopyString's
    if (found.tag == c.TAG_STATIC) return;
    if (found.mark().* != zone_id) Com_Error(c.ERR_FATAL, "Z_Free: memory block wrote past end");

    var block: *Block = @alignCast(found);
    const zone = zoneOf(block.tag);
    zone.used -= block.size;
    // something that should cause problems if it's still used
    const bytes: [*]u8 = @ptrCast(ptr);
    @memset(bytes[0..cast(usize, block.size - @sizeOf(Block))], 0xaa);

    block.tag = 0;
    const before = block.prev;
    if (before.tag == 0) {
        before.size += block.size;
        before.next = block.next;
        before.next.prev = before;
        block = before;
    }
    zone.rover = block;
    const after = block.next;
    if (after.tag == 0) {
        block.size += after.size;
        block.next = after.next;
        block.next.prev = block;
    }
}

/// All blocks of a tag
export fn Z_FreeTags(tag: c_int) void {
    const zone = zoneOf(tag);
    // the rover, as Z_Free leaves it on the free block it made
    zone.rover = zone.list.next;
    while (true) {
        if (zone.rover.tag == tag) {
            Z_Free(@ptrFromInt(@intFromPtr(zone.rover) + @sizeOf(Block)));
        } else {
            zone.rover = zone.rover.next;
        }
        if (zone.rover == &zone.list) break;
    }
}

/// Not cleared
export fn Z_TagMalloc(size_in: c_int, tag: c_int) ?*anyopaque {
    if (tag == 0) Com_Error(c.ERR_FATAL, "Z_TagMalloc: tried to use a 0 tag");
    if (size_in < 0 or max_alloc < size_in) Com_Error(c.ERR_DROP, "Z_TagMalloc: bad size %i", size_in);
    const zone = zoneOf(tag);

    const size: c_int = std.mem.alignForward(c_int, size_in + @sizeOf(Block) + 4, word);

    // the first free block from the rover on that is big enough
    var base = zone.rover;
    const start = base.prev;
    var rover = base;
    while (true) {
        if (rover == start) {
            Com_Error(c.ERR_FATAL, "Z_Malloc: failed on allocation of %i bytes from the %s zone", size, @as([*:0]const u8, if (zone == small_zone) "small" else "main"));
        }
        const taken = rover.tag != 0;
        rover = rover.next;
        if (taken) base = rover;
        if (base.tag == 0 and size <= base.size) break;
    }

    const extra = base.size - size;
    if (min_fragment < extra) {
        const new: *Block = @ptrFromInt(base.at(size));
        new.* = .{ .size = extra, .tag = 0, .prev = base, .id = zone_id, .next = base.next };
        new.next.prev = new;
        base.next = new;
        base.size = size;
    }

    base.tag = tag;
    base.id = zone_id;
    zone.rover = base.next;
    zone.used += base.size;
    base.mark().* = zone_id;
    return @ptrFromInt(@intFromPtr(base) + @sizeOf(Block));
}

/// Cleared
export fn Z_Malloc(size: c_int) ?*anyopaque {
    const buf = Z_TagMalloc(size, c.TAG_GENERAL);
    @memset(@as([*]u8, @ptrCast(buf))[0..cast(usize, size)], 0);
    return buf;
}

/// From the small zone, not cleared
export fn S_Malloc(size: c_int) ?*anyopaque {
    return Z_TagMalloc(size, c.TAG_SMALL);
}

/// That the main zone's blocks still fit together
export fn Z_CheckHeap() void {
    var b = main_zone.list.next;
    while (b.next != &main_zone.list) : (b = b.next) {
        if (b.at(b.size) != @intFromPtr(b.next)) Com_Error(c.ERR_FATAL, "Z_CheckHeap: block size does not touch the next block\n");
        if (b.next.prev != b) Com_Error(c.ERR_FATAL, "Z_CheckHeap: next block doesn't have proper back link\n");
        if (b.tag == 0 and b.next.tag == 0) Com_Error(c.ERR_FATAL, "Z_CheckHeap: two consecutive free blocks\n");
    }
}

/// A block that is never freed, for the strings there are most of
const Static = extern struct {
    b: Block,
    mem: [2]u8,

    fn of(char: u8) Static {
        return .{
            .b = .{ .size = @sizeOf(Static), .tag = c.TAG_STATIC, .next = undefined, .prev = undefined, .id = zone_id },
            .mem = .{ char, 0 },
        };
    }
};
var empty_string: Static = .of(0);
var number_string: [10]Static = blk: {
    var all: [10]Static = undefined;
    for (&all, '0'..) |*s, char| s.* = .of(char);
    break :blk all;
};

/// Never write over what it gives: it may be everyone's
export fn CopyString(in: [*:0]const u8) [*c]u8 {
    if (in[0] == 0) return &empty_string.mem;
    if (in[1] == 0 and std.ascii.isDigit(in[0])) return &number_string[in[0] - '0'].mem;
    const text = std.mem.span(in);
    const out: [*]u8 = @ptrCast(S_Malloc(cast(c_int, @min(text.len + 1, std.math.maxInt(c_int)))));
    @memcpy(out[0 .. text.len + 1], in[0 .. text.len + 1]);
    return out;
}

pub fn initSmallZone() void {
    const size = 512 * 1024;
    small_zone = @ptrCast(@alignCast(c.calloc(size, 1) orelse
        Com_Error(c.ERR_FATAL, "Small zone data failed to allocate %1.1f megs", @as(f64, size) / meg)));
    small_zone.clear(size);
}

/// (Before the config or the command line are read, so that com_zoneMegs has
/// its default.)
pub fn initZone() void {
    const cv = c.Cvar_Get("com_zoneMegs", "32", c.CVAR_LATCH | c.CVAR_ARCHIVE);
    zone_total = std.math.clamp(cv.*.integer, 32, max_megs) * meg;
    main_zone = @ptrCast(@alignCast(c.calloc(cast(usize, zone_total), 1) orelse
        Com_Error(c.ERR_FATAL, "Zone data failed to allocate %i megs", @divTrunc(zone_total, meg))));
    main_zone.clear(zone_total);
}

// ---- the hunk --------------------------------------------------------------

const hunk_magic: c_int = @bitCast(@as(c_uint, 0x89537892));
const hunk_free_magic: c_int = @bitCast(@as(c_uint, 0x89537893));

const Header = extern struct { magic: c_int, size: c_int };
/// How far in from its end each side is used
const Side = struct {
    mark: c_int = 0,
    permanent: c_int = 0,
    temp: c_int = 0,
    temp_highwater: c_int = 0,
};

var low: Side = .{};
var high: Side = .{};
var permanent: *Side = &low;
var temp: *Side = &high;
var data: ?[*]u8 = null;
var total: c_int = 0;

fn at(offset: c_int) [*]u8 {
    return data.? + cast(usize, offset);
}

pub fn initHunk() void {
    // the files loaded until now came from the zone and must be gone
    if (c.FS_LoadStack() != 0) Com_Error(c.ERR_FATAL, "Hunk initialization failed. File system load stack not zero");

    const cv = c.Cvar_Get("com_hunkMegs", "512", c.CVAR_LATCH | c.CVAR_ARCHIVE);
    const dedicated = common.com_dedicated != null and common.com_dedicated.*.integer != 0;
    const least: c_int = if (dedicated) 96 else 512;
    total = std.math.clamp(cv.*.integer, least, max_megs) * meg;
    if (cv.*.integer < least) {
        Com_Printf(if (dedicated)
            "Minimum com_hunkMegs for a dedicated server is %i, allocating %i megs.\n"
        else
            "Minimum com_hunkMegs is %i, allocating %i megs.\n", least, @divTrunc(total, meg));
    }

    const got = c.calloc(cast(usize, total) + 31, 1) orelse
        Com_Error(c.ERR_FATAL, "Hunk data failed to allocate %i megs", @divTrunc(total, meg));
    data = @ptrFromInt(std.mem.alignForward(usize, @intFromPtr(got), 32));
    Hunk_Clear();

    c.Cmd_AddCommand("meminfo", &Com_Meminfo_f);
}

export fn Hunk_MemoryRemaining() c_int {
    return total - (@max(low.permanent, low.temp) + @max(high.permanent, high.temp));
}

/// What is there now stays at Hunk_ClearToMark: the server's, once a level
/// is loaded
export fn Hunk_SetMark() void {
    low.mark = low.permanent;
    high.mark = high.permanent;
}

/// The client's is gone, before vid_restart or snd_restart
export fn Hunk_ClearToMark() void {
    for ([_]*Side{ &low, &high }) |s| {
        s.permanent = s.mark;
        s.temp = s.mark;
    }
}

export fn Hunk_CheckMark() c.qboolean {
    return @intFromBool(low.mark != 0 or high.mark != 0);
}

/// All of it, before a new map
export fn Hunk_Clear() void {
    if (!common.dedicatedBuild()) {
        CL_ShutdownCGame();
        CL_ShutdownUI();
    }
    SV_ShutdownGameProgs();
    if (!common.dedicatedBuild()) CIN_CloseAllVideos();

    low = .{};
    high = .{};
    permanent = &low;
    temp = &high;

    Com_Printf("Hunk_Clear: reset the hunk ok\n");
    VM_Clear();
}

/// What stays goes on the side with more touched but unused memory
fn swapBanks() void {
    if (temp.temp != temp.permanent) return;
    if (permanent.temp_highwater - permanent.permanent < temp.temp_highwater - temp.permanent) {
        std.mem.swap(*Side, &permanent, &temp);
    }
}

/// Memory until the hunk is cleared
export fn Hunk_Alloc(size_in: c_int, preference: c.ha_pref) ?*anyopaque {
    if (data == null) Com_Error(c.ERR_FATAL, "Hunk_Alloc: Hunk memory system not initialized");

    // no choice while anything temporary is there
    const there = temp.temp != temp.permanent or
        (preference == c.h_low and permanent == &low) or (preference == c.h_high and permanent == &high);
    if (!there) swapBanks();

    var size = size_in;
    if (0 <= size and size <= max_alloc) size = std.mem.alignForward(c_int, size, 32);
    if (size < 0 or total - low.temp - high.temp < size) {
        Com_Error(c.ERR_DROP, "Hunk_Alloc failed on %i - you must raise the value of the cvar com_hunkmegs and restart your game.", size);
    }

    const start = permanent.permanent;
    permanent.permanent += size;
    permanent.temp = permanent.permanent;
    const buf = at(if (permanent == &low) start else total - permanent.permanent);
    @memset(buf[0..cast(usize, size)], 0);
    return buf;
}

/// Memory for a moment, as for a file being loaded.  Not cleared.
export fn Hunk_AllocateTempMemory(size_in: c_int) ?*anyopaque {
    // the first config files, before there is a hunk
    if (data == null) return Z_Malloc(size_in);

    swapBanks();
    var size = size_in;
    if (0 <= size and size <= max_alloc) size = std.mem.alignForward(c_int, size, word) + @sizeOf(Header);
    if (size < 0 or total - temp.temp - permanent.permanent < size) {
        Com_Error(c.ERR_DROP, "Hunk_AllocateTempMemory: failed on %i", size);
    }

    const start = temp.temp;
    temp.temp += size;
    temp.temp_highwater = @max(temp.temp_highwater, temp.temp);
    const buf = at(if (temp == &low) start else total - temp.temp);
    const header: *align(1) Header = @ptrCast(buf);
    header.* = .{ .magic = hunk_magic, .size = size };
    return buf + @sizeOf(Header);
}

/// The last one first, or it stays until Hunk_ClearTempMemory
export fn Hunk_FreeTempMemory(buf: ?*anyopaque) void {
    if (data == null) return Z_Free(buf);

    const header: *align(1) Header = @ptrFromInt(@intFromPtr(buf) -% @sizeOf(Header));
    if (header.magic != hunk_magic) Com_Error(c.ERR_FATAL, "Hunk_FreeTempMemory: bad magic");
    header.magic = hunk_free_magic;

    const last = if (temp == &low) temp.temp -% header.size else total - temp.temp;
    if (@intFromPtr(header) == @intFromPtr(data.?) +% @as(usize, @bitCast(@as(isize, last)))) {
        temp.temp -= header.size;
    } else {
        Com_Printf("Hunk_FreeTempMemory: not the final block\n");
    }
}

export fn Hunk_ClearTempMemory() void {
    if (data != null) temp.temp = temp.permanent;
}

// ---- looking at it ---------------------------------------------------------

/// The meminfo command; with any argument, every block
fn Com_Meminfo_f() callconv(.c) void {
    var bytes: c_int = 0;
    var blocks: c_int = 0;
    var botlib: c_int = 0;
    var renderer: c_int = 0;
    var b = main_zone.list.next;
    while (true) : (b = b.next) {
        if (c.Cmd_Argc() != 1) Com_Printf("block:%p    size:%7i    tag:%3i\n", b, b.size, b.tag);
        if (b.tag != 0) {
            bytes += b.size;
            blocks += 1;
            if (b.tag == c.TAG_BOTLIB) botlib += b.size;
            if (b.tag == c.TAG_RENDERER) renderer += b.size;
        }
        if (b.next == &main_zone.list) break;
        if (b.at(b.size) != @intFromPtr(b.next)) Com_Printf("ERROR: block size does not touch the next block\n");
        if (b.next.prev != b) Com_Printf("ERROR: next block doesn't have proper back link\n");
        if (b.tag == 0 and b.next.tag == 0) Com_Printf("ERROR: two consecutive free blocks\n");
    }

    var small_bytes: c_int = 0;
    b = small_zone.list.next;
    while (b != &small_zone.list) : (b = b.next) {
        if (b.tag != 0) small_bytes += b.size;
    }

    Com_Printf("%8i bytes total hunk\n", total);
    Com_Printf("%8i bytes total zone\n", zone_total);
    Com_Printf("\n");
    for ([_]*Side{ &low, &high }, [_][*:0]const u8{ "low", "high" }) |s, name| {
        Com_Printf("%8i %s mark\n", s.mark, name);
        Com_Printf("%8i %s permanent\n", s.permanent, name);
        if (s.temp != s.permanent) Com_Printf("%8i %s temp\n", s.temp, name);
        Com_Printf("%8i %s tempHighwater\n", s.temp_highwater, name);
        Com_Printf("\n");
    }
    Com_Printf("%8i total hunk in use\n", low.permanent + high.permanent);
    const unused: c_int = @max(low.temp_highwater - low.permanent, 0) + @max(high.temp_highwater - high.permanent, 0);
    Com_Printf("%8i unused highwater\n", unused);
    Com_Printf("\n");
    Com_Printf("%8i bytes in %i zone blocks\n", bytes, blocks);
    Com_Printf("        %8i bytes in dynamic botlib\n", botlib);
    Com_Printf("        %8i bytes in dynamic renderer\n", renderer);
    Com_Printf("        %8i bytes in dynamic other\n", bytes - (botlib + renderer));
    Com_Printf("        %8i bytes in small Zone memory\n", small_bytes);
}

/// One word of each page
fn touch(bytes: []const u8) void {
    var i: usize = 0;
    while (i + 4 <= bytes.len) : (i += 256) std.mem.doNotOptimizeAway(@as(*const volatile u8, &bytes[i]).*);
}

/// Reads all that is in use, so that it is paged in
export fn Com_TouchMemory() void {
    Z_CheckHeap();
    const start = common.milliseconds();
    if (data != null) {
        touch(at(0)[0..cast(usize, low.permanent)]);
        touch(at(total - high.permanent)[0..cast(usize, high.permanent)]);
    }
    var b = main_zone.list.next;
    while (b != &main_zone.list) : (b = b.next) {
        if (b.tag != 0) touch(@as([*]const u8, @ptrCast(b))[0..cast(usize, b.size)]);
    }
    Com_Printf("Com_TouchMemory: %i msec\n", common.milliseconds() -% start);
}
