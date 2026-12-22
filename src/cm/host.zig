//! Engine services for the collision code (load.zig, query.zig,
//! boxtrace.zig, patchcollide.zig) where it runs outside the engine: in
//! the native qagame module, the QVM shim and their tests.  The engine has
//! its own; this provides the rest of what the collision code calls:
//! cvars (their defaults, so cm_playerCurveClip is 1 as in the engine),
//! developer prints, the map checksum, file reads and the bots' debug
//! polygons.  Each host still provides Com_Error, Com_Printf and Hunk_Alloc,
//! which it has its own reasons to handle (a longjmp, a log, its arena).
//!
//! Files are read from $MAPDIR (default extracted/pk3) into the hunk, or
//! by the host's reader if it installs one (readFile).
const std = @import("std");
const cast = @import("cast").cast;
const query = @import("query.zig");

extern fn Hunk_Alloc(size: c_int, preference: c_int) ?*anyopaque;

/// A host's file reader (FS_ReadFile's contract: the length and the data,
/// or -1); null reads from $MAPDIR.
pub var readFile: ?*const fn (qpath: [*:0]const u8, buffer: *?*anyopaque) c_int = null;

export fn FS_ReadFile(qpath: [*:0]const u8, buffer: *?*anyopaque) c_int {
    if (readFile) |f| return f(qpath, buffer);
    return readFromMapDir(qpath, buffer);
}

/// $MAPDIR/qpath, into the hunk (which holds the map anyway).
pub fn readFromMapDir(qpath: [*:0]const u8, buffer: *?*anyopaque) c_int {
    const alloc = std.heap.page_allocator;
    const mapdir = std.mem.span(std.c.getenv("MAPDIR") orelse "extracted/pk3");
    const full = std.fs.path.join(alloc, &.{ mapdir, std.mem.span(qpath) }) catch return -1;
    defer alloc.free(full);
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const data = std.Io.Dir.cwd().readFileAlloc(threaded.io(), full, alloc, .limited(256 << 20)) catch return -1;
    defer alloc.free(data);
    const buf = Hunk_Alloc(cast(c_int, data.len), 0) orelse return -1;
    @memcpy(@as([*]u8, @ptrCast(buf))[0..data.len], data);
    buffer.* = buf;
    return cast(c_int, data.len);
}

/// Files live in the hunk: nothing to free.
export fn FS_FreeFile(buffer: ?*anyopaque) void {
    _ = buffer;
}

var cvars: [32]query.Cvar = undefined;
var num_cvars: usize = 0;

/// The cvar, made with its default value the first time it is asked for.
export fn Cvar_Get(name: [*:0]const u8, value: [*:0]const u8, flags: c_int) ?*query.Cvar {
    for (cvars[0..num_cvars]) |*v| {
        if (std.mem.orderZ(u8, v.name.?, name) == .eq) return v;
    }
    if (num_cvars == cvars.len) @panic("host: too many cvars");
    const s = std.mem.span(value);
    const v = &cvars[num_cvars];
    v.* = std.mem.zeroes(query.Cvar);
    v.name = @constCast(name);
    v.string = @constCast(value);
    v.resetString = @constCast(value);
    v.flags = flags;
    v.value = std.fmt.parseFloat(f32, s) catch 0;
    v.integer = std.fmt.parseInt(c_int, s, 10) catch cast(c_int, std.math.clamp(@trunc(v.value), -2147483648.0, 2147483520.0));
    num_cvars += 1;
    return v;
}

export fn Com_DPrintf(fmt: [*:0]const u8, ...) void {
    _ = fmt;
}

/// A checksum of the map, for the client's check against the server's
/// (FNV-1a; the engine's is MD4-based).
export fn Com_BlockChecksum(buffer: ?*const anyopaque, length: c_int) c_uint {
    const bytes = @as([*]const u8, @ptrCast(buffer orelse return 0))[0..cast(usize, @max(length, 0))];
    var h: u32 = 2166136261;
    for (bytes) |b| {
        h ^= b;
        h *%= 16777619;
    }
    return h;
}

/// No bots out here.
export fn BotDrawDebugPolygons(drawPoly: ?*const anyopaque, value: c_int) void {
    _ = .{ drawPoly, value };
}
